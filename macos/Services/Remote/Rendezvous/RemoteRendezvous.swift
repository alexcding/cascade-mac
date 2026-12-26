import CloudKit
import Foundation

// How a paired device and its Mac find each other from different networks (docs/remote/08-anywhere.md):
// the device leaves an offer in the person's private iCloud database, the Mac answers it, and the two
// then connect to each other directly. Compiled into both apps. iCloud carries addresses, an invitation's
// token, which only asks to be let in, and the news that an agent finished or asks: no key, no name,
// nothing of what a session says.

/// What a device asks its Mac to meet it with. Made and checked by the Rust transport (`punch::Offer`),
/// whose proof covers every field: carried as it is.
struct RemoteOffer: Codable, Equatable, Sendable {
    let id: String
    let host: String
    let candidates: [String]
    let expires: UInt64
    let proof: String

    /// With a minute for clocks that differ, as the backend allows (`Offer::current`), which decides.
    var standing: Bool { Date(timeIntervalSince1970: TimeInterval(expires) + 60) > .now }
}

/// Where the Mac may be reached for one offer.
struct RemoteAnswer: Codable, Equatable, Sendable {
    let candidates: [String]
}

/// The iCloud zone a Mac is met at: one for the devices of its owner's Apple Account, and one for
/// each person invited, shared with that person alone.
struct RemotePlace: Codable, Hashable, Sendable {
    let zone: String
    /// The Apple Account the zone is in, as CloudKit names it to an invited person; nil in one's own.
    var owner: String?

    static func own(_ host: String) -> Self { .init(zone: "remote-\(host.prefix(32))") }
    /// Named for the Mac too: one account's Macs share a database, and each clears only its own.
    static func guest(_ id: String, of host: String) -> Self { .init(zone: guests(host) + id) }
    static func guests(_ host: String) -> String { "invite-\(host.prefix(16))-" }
}

/// What an invited person's device is told: which Mac, and what to ask it with. The token only
/// asks to be let in, once, and the person at the Mac decides.
struct RemoteInvitation: Codable, Equatable, Sendable {
    let id: String
    let host: String
    let name: String
    /// Where the Mac is on its own network.
    let address: String
    let token: String
    let expires: Int
}

/// An offer, and the place it was left at, where its answer goes.
struct LeftOffer: Equatable, Sendable {
    let offer: RemoteOffer
    let place: RemotePlace
}

protocol RendezvousStoring: Sendable {
    /// The Mac makes its place to be met at, and is told by a push of what is left there. Answers
    /// the invitations it has a place for.
    func prepare(host: String) async throws -> Set<String>
    /// The offers left for the Mac since the last time it asked, at every place it has.
    func offers(host: String) async throws -> [LeftOffer]
    func reply(_ answer: RemoteAnswer, to left: LeftOffer) async throws
    /// Makes a place shared with whoever opens the link first, and answers the link.
    func invite(_ invitation: RemoteInvitation) async throws -> URL
    /// Takes an invited person's place away, and their access to it.
    func remove(guest id: String, host: String) async throws
    /// The name of the person who took up an invitation, when iCloud tells it.
    func guest(_ id: String, host: String) async -> String?

    func leave(_ left: LeftOffer) async throws
    func answer(to left: LeftOffer) async throws -> RemoteAnswer?
    /// Takes an offer and its answer away. What is left behind the Mac clears later.
    func clear(_ left: LeftOffer) async
}

/// What a paired device that is not looking is told: an agent of `task` finished, or waits for an answer.
struct RemoteNews: Codable, Equatable, Sendable {
    let task: String
    let asks: Bool
    var at = Date.now
}

/// Notifications (docs/remote/08-anywhere.md): the Mac leaves its news at the places its devices are met,
/// and iCloud tells them by a push that says no more than which of the two it is.
protocol NewsCarrying: Sendable {
    /// `clients` name the places as the backend does: an invitation's id, or anything else for one's own.
    func tell(_ news: RemoteNews, clients: [String], host: String) async throws
    /// Has iCloud tell this Apple Account's devices of the news left at `place`.
    func subscribe(to place: RemotePlace) async throws
    /// The latest news left at `place`.
    func latest(at place: RemotePlace) async -> RemoteNews?
}

/// An invitation taken up, and the place to answer it at.
struct RemoteInvite: Equatable, Sendable {
    let invitation: RemoteInvitation
    let place: RemotePlace
}

struct RendezvousError: LocalizedError, Equatable {
    let message: String
    /// Seconds until it is worth trying again, of a failure that passes by itself.
    var retry: TimeInterval?
    var errorDescription: String? { message }
}

/// The person's private CloudKit database, and for an invited one the zones shared with them.
///
/// Make it only in a build that has the iCloud entitlement (`RemoteCloud.container`): `CKContainer`
/// traps without one.
actor CloudRendezvous: RendezvousStoring, NewsCarrying {
    static let recordType = "RemoteSignal"
    /// A type for each kind of news: a subscription to a shared database tells them apart by nothing else.
    static func newsType(asks: Bool) -> String { asks ? "RemoteAsk" : "RemoteFinish" }
    private static let payload = "payload"
    private static let invitation = "invitation"
    /// Leftovers of a device that went away are cleared once they are this old.
    private static let leftover: TimeInterval = 600

    private let container: CKContainer
    private let database: CKDatabase
    /// Where each zone was last read to, and the zones the Mac reads.
    private var tokens: [String: CKServerChangeToken] = [:]
    private var guests: Set<String> = []
    /// The offers and answers in the Mac's zones and when each was left: the feed tells of each once only.
    private var kept: [CKRecord.ID: Date] = [:]

    init(container: String) {
        self.container = CKContainer(identifier: container)
        database = self.container.privateCloudDatabase
    }

    static func zone(_ place: RemotePlace) -> CKRecordZone.ID {
        .init(zoneName: place.zone, ownerName: place.owner ?? CKCurrentUserDefaultName)
    }

    private static func offerID(_ left: LeftOffer) -> CKRecord.ID { .init(recordName: "offer-\(left.offer.id)", zoneID: zone(left.place)) }
    private static func answerID(_ left: LeftOffer) -> CKRecord.ID { .init(recordName: "answer-\(left.offer.id)", zoneID: zone(left.place)) }
    private func database(_ place: RemotePlace) -> CKDatabase { place.owner == nil ? database : container.sharedCloudDatabase }

    func prepare(host: String) async throws -> Set<String> {
        try await explained {
            _ = try await database.save(CKRecordZone(zoneID: Self.zone(.own(host))))
            // The whole database's: the zones shared with invited people too.
            let subscription = CKDatabaseSubscription(subscriptionID: "offers")
            let info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true
            subscription.notificationInfo = info
            subscription.recordType = Self.recordType
            _ = try await database.save(subscription)
            let prefix = RemotePlace.guests(host)
            guests = Set(try await database.allRecordZones().map(\.zoneID.zoneName).filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
            return guests
        }
    }

    func invite(_ invitation: RemoteInvitation) async throws -> URL {
        try await explained {
            let place = RemotePlace.guest(invitation.id, of: invitation.host)
            let zone = Self.zone(place)
            _ = try await database.save(CKRecordZone(zoneID: zone))
            let share = CKShare(recordZoneID: zone)
            share[CKShare.SystemFieldKey.title] = invitation.name
            share.publicPermission = .none
            // Whoever opens the link first, and nobody after.
            let person = CKShare.Participant.oneTimeURLParticipant()
            person.permission = .readWrite
            share.addParticipant(person)
            let record = try Self.record(.init(recordName: Self.invitation, zoneID: zone), invitation)
            let saved = try await database.modifyRecords(saving: [share, record], deleting: [], atomically: true).saveResults
            _ = try saved[record.recordID]?.get()
            guard let link = (try saved[share.recordID]?.get() as? CKShare)?.oneTimeURL(for: person.participantID) else {
                throw RendezvousError(message: String(localized: "iCloud can’t be reached. Check the connection and try again."))
            }
            guests.insert(invitation.id)
            return link
        }
    }

    func remove(guest id: String, host: String) async throws {
        try await explained {
            let zone = Self.zone(.guest(id, of: host))
            do { _ = try await database.deleteRecordZone(withID: zone) } catch let error as CKError where Self.missing(error) {}
            guests.remove(id)
            tokens[zone.zoneName] = nil
            kept = kept.filter { $0.key.zoneID.zoneName != zone.zoneName }
        }
    }

    func guest(_ id: String, host: String) async -> String? {
        let share = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: Self.zone(.guest(id, of: host)))
        guard let share = try? await database.record(for: share) as? CKShare,
              let person = share.participants.first(where: { $0.role != .owner }) else { return nil }
        let name = person.userIdentity.nameComponents.map { PersonNameComponentsFormatter.localizedString(from: $0, style: .default) }
        return [name, person.userIdentity.lookupInfo?.emailAddress].compactMap(\.self).first { !$0.isEmpty }
    }

    /// Takes up the invitation a link opened, on the invited person's device.
    func accept(_ link: CKShare.Metadata) async throws -> RemoteInvite {
        try await explained {
            if link.participantStatus != .accepted { _ = try await container.accept(link) }
            let zone = link.share.recordID.zoneID
            let record = try await container.sharedCloudDatabase.record(for: .init(recordName: Self.invitation, zoneID: zone))
            guard let invitation: RemoteInvitation = Self.read(record) else {
                throw RendezvousError(message: String(localized: "This invitation can’t be read. Ask for a new one."))
            }
            return RemoteInvite(invitation: invitation, place: .init(zone: zone.zoneName, owner: zone.ownerName))
        }
    }

    func offers(host: String) async throws -> [LeftOffer] {
        var found = try await offers(at: .own(host), host: host)
        for id in guests {
            // One place gone or unreadable holds up no other.
            found += (try? await offers(at: .guest(id, of: host), host: host)) ?? []
        }
        return found
    }

    private func offers(at place: RemotePlace, host: String) async throws -> [LeftOffer] {
        try await explained {
            var found: [LeftOffer] = []
            var more = true
            let key = place.zone
            // Kept once all was read: what a later part's failure loses is read again.
            var token = tokens[key]
            while more {
                let changes: (modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, any Error>],
                              deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool)
                do {
                    changes = try await database.recordZoneChanges(inZoneWith: Self.zone(place), since: token)
                } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                    token = nil
                    continue
                }
                for (id, result) in changes.modificationResultsByID {
                    guard let record = try? result.get().record else { continue }
                    if Self.passing(id) { kept[id] = record.creationDate ?? .now }
                    if let offer: RemoteOffer = Self.read(record), id.recordName == "offer-\(offer.id)", offer.host == host, offer.standing {
                        found.append(LeftOffer(offer: offer, place: place))
                    }
                }
                for gone in changes.deletions { kept[gone.recordID] = nil }
                token = changes.changeToken
                more = changes.moreComing
            }
            tokens[key] = token
            let old = kept.filter { $0.key.zoneID.zoneName == key && $0.value.timeIntervalSinceNow < -Self.leftover }.map(\.key)
            if !old.isEmpty, (try? await database.modifyRecords(saving: [], deleting: old, atomically: false)) != nil {
                for id in old { kept[id] = nil }
            }
            return found
        }
    }

    /// An offer or an answer, not a share or an invitation, which stay.
    private static func passing(_ id: CKRecord.ID) -> Bool { id.recordName.hasPrefix("offer-") || id.recordName.hasPrefix("answer-") }

    func reply(_ answer: RemoteAnswer, to left: LeftOffer) async throws {
        try await explained { _ = try await database.save(Self.record(Self.answerID(left), answer)) }
    }

    func leave(_ left: LeftOffer) async throws {
        do {
            _ = try await database(left.place).save(Self.record(Self.offerID(left), left.offer))
        } catch let error as CKError where Self.missing(error) {
            throw RendezvousError(message: Self.unmet(left.place))
        } catch { throw Self.explain(error) }
    }

    func answer(to left: LeftOffer) async throws -> RemoteAnswer? {
        do { return Self.read(try await database(left.place).record(for: Self.answerID(left))) }
        catch let error as CKError where error.code == .unknownItem { return nil }
        catch { throw Self.explain(error) }
    }

    func clear(_ left: LeftOffer) async {
        _ = try? await database(left.place).modifyRecords(saving: [], deleting: [Self.offerID(left), Self.answerID(left)], atomically: false)
    }

    /// One record of each kind at a place, written over: a device wants the latest, and none piles up.
    private static func newsID(asks: Bool, at place: RemotePlace) -> CKRecord.ID {
        .init(recordName: asks ? "news-asks" : "news-finished", zoneID: zone(place))
    }

    func tell(_ news: RemoteNews, clients: [String], host: String) async throws {
        try await explained {
            var failure: (any Error)?
            for place in Set(clients.map { guests.contains($0) ? RemotePlace.guest($0, of: host) : .own(host) }) {
                let record = try Self.record(Self.newsID(asks: news.asks, at: place), news, type: Self.newsType(asks: news.asks))
                // One place gone holds the news from no other.
                do {
                    let saved = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys).saveResults
                    _ = try saved[record.recordID]?.get()
                } catch { failure = error }
            }
            if let failure { throw failure }
        }
    }

    func subscribe(to place: RemotePlace) async throws {
        do {
            for asks in [true, false] {
                let type = Self.newsType(asks: asks)
                let subscription: CKSubscription
                if place.owner == nil {
                    let one = CKRecordZoneSubscription(zoneID: Self.zone(place), subscriptionID: "\(type)-\(place.zone)")
                    one.recordType = type
                    subscription = one
                } else {
                    // Of another account's zones only all can be subscribed to.
                    let all = CKDatabaseSubscription(subscriptionID: type)
                    all.recordType = type
                    subscription = all
                }
                let info = CKSubscription.NotificationInfo()
                info.alertBody = asks ? String(localized: "An agent needs your answer.") : String(localized: "An agent finished.")
                info.soundName = "default"
                subscription.notificationInfo = info
                _ = try await database(place).save(subscription)
            }
        } catch let error as CKError where Self.missing(error) {
            throw RendezvousError(message: Self.unmet(place))
        } catch { throw Self.explain(error) }
    }

    func latest(at place: RemotePlace) async -> RemoteNews? {
        let ids = [true, false].map { Self.newsID(asks: $0, at: place) }
        let found = (try? await database(place).records(for: ids)) ?? [:]
        return found.values.compactMap { (try? $0.get()).flatMap { Self.read($0) as RemoteNews? } }.max { $0.at < $1.at }
    }

    private static func record(_ id: CKRecord.ID, _ value: some Encodable, type: String = recordType) throws -> CKRecord {
        let record = CKRecord(recordType: type, recordID: id)
        record.encryptedValues[payload] = try JSONEncoder().encode(value)
        return record
    }

    private static func read<Value: Decodable>(_ record: CKRecord) -> Value? {
        (record.encryptedValues[payload] as? Data).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    private static func unmet(_ place: RemotePlace) -> String {
        guard place.owner == nil else { return String(localized: "This Mac’s owner removed this device. Ask for a new invitation.") }
        return String(localized: "This Mac can’t be reached through iCloud yet. On the Mac, update Cascade, sign in to the same Apple Account and turn on Settings → Remote → Connect from anywhere. If the Mac isn’t yours, ask its owner for an invitation.")
    }

    private static func missing(_ error: CKError) -> Bool {
        [.zoneNotFound, .userDeletedZone, .unknownItem].contains(error.code)
    }

    private func explained<Value>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() } catch { throw Self.explain(error) }
    }

    private static func explain(_ error: any Error) -> any Error {
        guard let error = error as? CKError else { return error }
        switch error.code {
        case .notAuthenticated:
            return RendezvousError(message: String(localized: "Sign in to iCloud to connect from other networks."))
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy, .serverResponseLost, .accountTemporarilyUnavailable:
            return RendezvousError(message: String(localized: "iCloud can’t be reached. Check the connection and try again."), retry: error.retryAfterSeconds ?? 0)
        case .quotaExceeded:
            return RendezvousError(message: String(localized: "Your iCloud storage is full."))
        default: return error
        }
    }
}
