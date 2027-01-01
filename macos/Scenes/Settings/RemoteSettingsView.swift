import AppKit
import Observation

/// Settings → Remote (`RemoteSettingsViewModel`). Two halves: this Mac as a host other Macs pair
/// with and read, then the Macs this one paired with, and the ones nearby it could.
@MainActor enum RemoteSettings {
    static func sections(_ model: RemoteSettingsViewModel) -> [FormSection] {
        [host(model), clients(model), peers(model), .problem({ model.error })]
    }

    // MARK: - This Mac

    private static func host(_ model: RemoteSettingsViewModel) -> FormSection {
        let titles = [String(localized: "Allow other Macs to connect"), String(localized: "Prevent this Mac from sleeping"), String(localized: "Connect from anywhere")]
        let allow = SwitchButton(label: titles[0], identifier: "settings-remote-enabled", turned: { _ in })
        allow.turned = { [weak model, weak allow] value in Task { await model?.setEnabled(value); if let model { allow?.isOn = model.enabled } } }
        let awake = SwitchButton(label: titles[1], identifier: "settings-remote-keep-awake") { [weak model] in model?.setKeepsAwake($0) }
        let screenTitle = String(localized: "Keep the screen on too")
        let screen = SwitchButton(label: screenTitle, identifier: "settings-remote-keep-screen-on") { [weak model] in model?.setKeepsScreenOn($0) }
        let anywhere = SwitchButton(label: titles[2], identifier: "settings-remote-anywhere") { [weak model] in model?.setAnywhere($0) }
        let shareTitle = String(localized: "Share this Mac’s screen")
        let shareScreen = SwitchButton(label: shareTitle, identifier: DesktopShare.switchIdentifier) { [weak model] in model?.setSharesScreen($0) }
        let shareRow = FormRow(shareTitle, about: String(localized: "Paired devices can see this Mac’s screen in Remote Access, and once Cascade may control the computer, use its mouse and keyboard as you would."), [shareScreen])
        let allowRow = FormRow(titles[0], about: String(localized: "Paired devices can work in sessions, view task tabs and interact with signed-in web pages, read chats, browse folders and create projects."), [allow])
        let awakeRow = FormRow(titles[1], about: String(localized: "Keeps it reachable while you are away, on battery too. Closing the lid still puts it to sleep."), [awake])
        let screenRow = FormRow(screenTitle, about: String(localized: "This Mac does not lock by itself while the screen is on, so anyone near it can use it."), [screen])
        let anywhereRow = FormRow(titles[2], about: " ", [anywhere])

        // Pairing: a button, or while a code is out, the code twice over.
        let show = PressButton(String(localized: "Show Code")) { [weak model] in Task { await model?.openPairing() } }.named("settings-remote-open-pairing")
        let pair = FormRow(String(localized: "Pair a device"), about: String(localized: "Shows a QR code for an iPhone or iPad, and a code to type on another Mac, for five minutes."), [show])
        let picture = QRCode(side: 190, label: String(localized: "Pairing QR code"))
        let phone = FormRow(String(localized: "iPhone or iPad"), about: String(localized: "Point its camera at this code. It is let in at once, so show it to nobody else."), [picture])
        let code = NSTextField.line(font: .monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .regular)).named("settings-remote-code")
        code.isSelectable = true
        code.setContentCompressionResistancePriority(.required, for: .horizontal)
        let left = NSTextField.line(font: .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular), color: Theme.palette.textSecondary.nsColor)
        left.setContentCompressionResistancePriority(.required, for: .horizontal)
        let done = PressButton(String(localized: "Done")) { [weak model] in Task { await model?.closePairing() } }
        let mac = FormRow(String(localized: "Another Mac"), about: " ", [code, left, done])
        let ticker = Ticker { [weak model] in
            guard let model, let closes = model.pairingCloses else { return }
            let seconds = max(0, Int(closes.timeIntervalSinceNow))
            left.stringValue = String(format: "%d:%02d", seconds / 60, seconds % 60)
            if seconds == 0 { model.pairingExpired() }
        }

        // Invitations.
        let inviting = NSProgressIndicator.small()
        let copy = PressButton(String(localized: "Copy Link")) { [weak model] in
            guard let link = model?.invitationLink else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link.absoluteString, forType: .string)
        }
        let share = PressButton(String(localized: "Share…"), press: {})
        share.press = { [weak model, weak share] in
            guard let link = model?.invitationLink, let share else { return }
            NSSharingServicePicker(items: [link]).show(relativeTo: share.bounds, of: share, preferredEdge: .minY)
        }
        let invite = PressButton(String(localized: "Invite…")) { [weak model] in Task { await model?.invite() } }.named("settings-remote-invite")
        let inviteRow = FormRow(String(localized: "Invite someone"), about: " ", [inviting, copy, share, invite])
        let invitations = LiveRows<RemoteInvitationState> { invitation in
            let cancel = PressButton(String(localized: "Cancel Invitation")) { [weak model] in
                guard let model, let invitation = model.invitations.first(where: { $0.id == invitation.id }) else { return }
                Task { await model.cancel(invitation) }
            }.destructive()
            let row = FormRow("", about: " ", [cancel])
            return LiveRow(view: row) { [weak row] invitation in
                row?.title.stringValue = invitation.asking ?? String(localized: "Invitation not used yet")
                row?.about = invitation.asking == nil
                    ? String(localized: "Ends \(Date(timeIntervalSince1970: TimeInterval(invitation.expires)).formatted(.relative(presentation: .named)))")
                    : String(localized: "Wants to connect")
            }
        }
        let app = NSStackView.bar([MobileAppLink.button()])

        let section = FormSection(String(localized: "This Mac"))
        section.follow { [weak section] in
            allow.isOn = model.enabled
            allow.isEnabled = !model.saving && model.status != nil
            awake.isOn = model.keepsAwake
            screen.isOn = model.keepsScreenOn
            shareScreen.isOn = model.sharesScreen
            anywhere.isOn = model.anywhere
            var next: [NSView] = [allowRow]
            if model.enabled {
                next.append(awakeRow)
                if model.keepsAwake { next.append(screenRow) }
                next.append(shareRow)
                if let digits = model.pairingCode, model.pairingCloses != nil {
                    if let link = model.pairingLink { picture.text = link; next.append(phone) }
                    code.stringValue = digits.prefix(3) + " " + digits.suffix(3)
                    mac.about = [String(localized: "Type it on the other Mac, in Settings → Remote. Tries left: \(model.attemptsLeft)."),
                                 model.address.map { String(localized: "Address: \($0)") }].compactMap(\.self).joined(separator: "\n")
                    next.append(mac)
                } else { next.append(pair) }
                if let meeting = model.meeting {
                    anywhereRow.about = meeting.problem ?? String(localized: "A paired iPhone or iPad on another network finds this Mac through iCloud, then connects to it directly. It needs your Apple Account or an invitation, and this Mac must be awake.")
                    next.append(anywhereRow)
                    if model.anywhere {
                        let link = model.invitationLink
                        inviteRow.about = !meeting.canInvite ? String(localized: "This version of Cascade can’t make invitation links.")
                            : link == nil ? String(localized: "Makes a link for the iPhone or iPad of someone with another Apple Account. It works once, for three days, and this Mac asks you before their device gets in.")
                            : String(localized: "Send this link to one person. This Mac asks you when their device wants to connect.")
                        inviting.turn(model.inviting)
                        copy.isHidden = link == nil
                        share.isHidden = link == nil
                        invite.isHidden = link != nil
                        invite.isEnabled = !model.inviting && meeting.canInvite
                        next += [inviteRow] + invitations.views(model.invitations)
                    }
                }
            }
            section?.set(next + [app])
            ticker.isOn = model.enabled && model.pairingCloses != nil
        }
        return section
    }

    // MARK: - The others

    private static func clients(_ model: RemoteSettingsViewModel) -> FormSection {
        let rows = LiveRows<RemoteClient> { client in
            let remove = PressButton(String(localized: "Remove")) { [weak model] in
                guard let model, let client = model.clients.first(where: { $0.id == client.id }) else { return }
                Task { await model.revoke(client) }
            }.destructive()
            let row = FormRow("", about: " ", [remove])
            return LiveRow(view: row) { [weak row] client in
                row?.title.stringValue = client.label
                row?.about = lastSeen(client)
            }
        }
        let section = FormSection(String(localized: "Macs that can see this Mac"))
        section.follow { [weak section] in
            section?.set(rows.views(model.clients))
            section?.isHidden = model.clients.isEmpty
        }
        return section
    }

    /// What is being typed to pair with a Mac, while the page is open.
    @Observable final class Entry {
        static let manual = "manual"
        /// The nearby Mac a code is being typed for, by id, or `manual` for an address typed.
        var mac: String?
        var address = ""
        var code = ""
    }

    private static func peers(_ model: RemoteSettingsViewModel) -> FormSection {
        let entry = Entry(), line = PairingLine(model: model, entry: entry), problem = NSTextField.problem()
        /// The row's control: Pair… opens the entry under it, Cancel closes it.
        func toggle(_ mac: String) -> (button: PressButton, read: () -> Void) {
            let button = PressButton("") { entry.code = entry.mac == mac ? entry.code : ""; entry.mac = entry.mac == mac ? nil : mac }
            return (button, {
                button.title = entry.mac == mac ? String(localized: "Cancel") : String(localized: "Pair…")
                button.isEnabled = !model.pairing
            })
        }
        let paired = LiveRows<RemotePeer> { peer in
            let forget = PressButton(String(localized: "Forget")) { [weak model] in
                guard let model, let peer = model.peers.first(where: { $0.id == peer.id }) else { return }
                Task { await model.forget(peer) }
            }.destructive()
            let row = FormRow("", about: " ", [forget])
            return LiveRow(view: row) { [weak row] peer in
                row?.title.stringValue = peer.name
                row?.about = reach(peer)
            }
        }
        struct Nearby: Identifiable { let id: String, name: String }
        let nearby = LiveRows<Nearby> { mac in
            let pair = toggle(mac.id), row = FormRow("", about: String(localized: "Nearby, not paired"), [pair.button])
            return LiveRow(view: row) { [weak row] mac in
                row?.title.stringValue = mac.name
                pair.read()
            }
        }
        let byAddress = toggle(Entry.manual)
        let manual = FormRow(String(localized: "Pair by address"), about: String(localized: "For a Mac this one cannot find: its name or IP address and the port it shows."), [byAddress.button])
        let footer = NSTextField.caption(String(localized: "Their sessions show in the sidebar, each Mac in a section of its own. A Mac that is not answering is looked for while this page is open."))
        let section = FormSection(String(localized: "Macs this Mac shows"), footer: footer)
        section.follow { [weak section] in
            var next = paired.views(model.peers)
            for (sighting, row) in zip(model.nearby, nearby.views(model.nearby.map { Nearby(id: $0.id, name: $0.name) })) {
                next.append(row)
                if entry.mac == sighting.id { line.typed = false; line.address = sighting.address; next.append(line) }
            }
            byAddress.read()
            next.append(manual)
            if entry.mac == Entry.manual { line.typed = true; line.address = entry.address; next.append(line) }
            problem.stringValue = model.pairError ?? ""
            if model.pairError != nil { next.append(problem) }
            line.read()
            section?.set(next)
        }
        return section
    }

    private static func reach(_ peer: RemotePeer) -> String {
        switch peer.reach {
        case .online: String(localized: "Connected")
        case .connecting: String(localized: "Connecting…")
        case .offline: String(localized: "Not answering")
        case .revoked: String(localized: "This Mac was removed there. Forget it and pair again.")
        case .changed: String(localized: "Its identity changed. Forget it and pair again.")
        }
    }
    private static func lastSeen(_ client: RemoteClient) -> String {
        guard let seen = client.lastSeenAt.flatMap({ try? Date($0, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }) else {
            return String(localized: "Paired, not connected since")
        }
        return String(localized: "Last connected \(seen.formatted(.relative(presentation: .named)))")
    }
}

/// The code (and for a typed Mac its address) on a line of its own under its row: in the row's
/// control column the fields and buttons do not fit the window and are cut off.
private final class PairingLine: NSStackView {
    var typed = false
    var address = ""
    private let model: RemoteSettingsViewModel
    private let entry: RemoteSettings.Entry
    private let place: LineField
    private let code: LineField
    private let gap = NSView()
    private let spinner = NSProgressIndicator.small()
    private let pair = PressButton(String(localized: "Pair"), press: {})

    init(model: RemoteSettingsViewModel, entry: RemoteSettings.Entry) {
        self.model = model
        self.entry = entry
        place = LineField("mac-mini.local:52000", label: String(localized: "Address"), identifier: "settings-remote-address") { entry.address = $0 }
        code = LineField("123456", label: String(localized: "Code"), identifier: "settings-remote-code-entry") { entry.code = $0 }
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 8
        detachesHiddenViews = true
        code.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        code.widthAnchor.constraint(equalToConstant: 90).isActive = true
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        [place, code, gap, spinner, pair].forEach(addArrangedSubview)
        pair.press = { [unowned self] in submit() }
        code.submitted = { [unowned self] in if pair.isEnabled && !model.pairing { submit() } }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func read() {
        place.isHidden = !typed
        gap.isHidden = typed
        place.text = entry.address
        code.text = entry.code
        spinner.turn(model.pairing)
        pair.isHidden = model.pairing
        pair.isEnabled = entry.code.filter(\.isNumber).count == 6 && !address.trimmingCharacters(in: .whitespaces).isEmpty
    }
    private func submit() {
        Task { [model, entry, address] in
            if await model.pair(address: address, code: entry.code) { entry.mac = nil; entry.code = ""; entry.address = "" }
        }
    }
}

/// Runs a closure now and each second, while it is on.
@MainActor private final class Ticker {
    private let tick: () -> Void
    private var timer: Timer?
    var isOn: Bool {
        get { timer != nil }
        set {
            if newValue { tick() }
            guard newValue != isOn else { return }
            timer?.invalidate()
            timer = newValue ? .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } } : nil
        }
    }
    init(_ tick: @escaping () -> Void) { self.tick = tick }
    isolated deinit { timer?.invalidate() }
}
