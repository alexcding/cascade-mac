import Foundation
import Observation

/// One in-memory reading for Settings, the model picker and the usage views.
/// Reading cswap can prompt for Keychain access, so only a button starts a read.
@MainActor @Observable final class AgentAccountUsage {
    let provider: AccountProvider
    private(set) var selection: SessionAccount
    var savedAccounts: [(value: SessionAccount, title: String)] {
        rows.map { (.saved($0.selector), $0.summary) }
    }
    func choose(_ account: SessionAccount) {
        if case .saved = account, !savedAccounts.contains(where: { $0.value == account }) { return }
        guard account != .unavailable else { return }
        provider.store(account, in: defaults)
        if accounts != nil { provider.rememberOwners(owners, in: defaults) }
        selection = account
    }

    struct Row: Equatable {
        let selector: String
        let owner: String
        let title: String
        let active: Bool
        let session: Int?
        let week: Int?

        var summary: String {
            let short = session.map { String(localized: "5h \($0)% left") }
            let weekly = week.map { String(localized: "7d \($0)% left") }
            return [title, short, weekly].compactMap { $0 }.joined(separator: " · ")
        }
    }

    struct Snapshot: Equatable {
        let rows: [Row]
        let checked: Date?
        let loading: Bool
        let error: String?
    }
    var snapshot: Snapshot { Snapshot(rows: rows, checked: checked, loading: loading, error: error) }

    private let defaults: UserDefaults
    @ObservationIgnored var service: (any CLISettingsService)?
    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var enabled: Bool
    private(set) var loading = false
    private(set) var error: String?
    private(set) var checked: Date?
    private(set) var accounts: [SwapAccount]?
    var rows: [Row] { choices(accounts ?? []) }
    private var owners: [String: String] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0.selector, $0.owner) })
    }

    init(_ provider: AccountProvider, defaults: UserDefaults) {
        self.provider = provider
        selection = provider.read(defaults)
        self.defaults = defaults
        enabled = provider.pickerNames(in: defaults) != nil
    }

    func setEnabled(_ value: Bool) {
        guard !value || !rows.isEmpty else { return }
        enabled = value
        provider.setPicker(value ? rows.map(\.selector) : nil, in: defaults)
        if value { provider.rememberOwners(owners, in: defaults) }
    }

    /// Slot numbers change hands. For a shared email only an unambiguous alias is safe.
    private func choices(_ accounts: [SwapAccount]) -> [Row] {
        let byEmail = Dictionary(grouping: accounts, by: { $0.email.lowercased() })
        let aliases = Dictionary(grouping: accounts.compactMap(\.alias), by: { $0.lowercased() })
        let now = Date()
        func left(_ used: Double?, reset: String?) -> Int? {
            // cswap retains the last percentage after its window has ended.
            if let reset, let end = backendTimestamp(reset), end <= now { return nil }
            return used.map { Int(max(0, min(100, 100 - $0)).rounded()) }
        }
        return accounts.compactMap { account in
            let unique = account.emailAmbiguous != true && byEmail[account.email.lowercased()]?.count == 1
            let alias = account.alias.flatMap { name -> String? in
                let key = name.lowercased()
                guard aliases[key]?.count == 1, byEmail[key] == nil, SessionAccount.valid(name) else { return nil }
                return name
            }
            let email = unique && SessionAccount.valid(account.email) ? account.email : nil
            // xswap also matches disabled entries by email, so prefer a distinct alias.
            let name = provider == .codex ? alias ?? email : email ?? alias
            guard let name, provider != .codex || name.lowercased() != "default" else { return nil }
            let title = [account.alias, account.email].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return Row(selector: name, owner: account.owner ?? account.email.lowercased(), title: title, active: account.active == true,
                       session: left(account.fiveHour, reset: account.fiveHourReset),
                       week: left(account.sevenDay, reset: account.sevenDayReset))
        }
    }

    func refresh() {
        guard let service, task == nil else { return }
        loading = true
        error = nil
        task = Task {
            defer { if !Task.isCancelled { loading = false; task = nil } }
            do {
                let list = try await service.swapAccounts(provider)
                guard !Task.isCancelled else { return }
                accounts = list
                provider.reconcile(owners, in: defaults)
                selection = provider.read(defaults)
                checked = Date()
                if enabled { provider.setPicker(rows.map(\.selector), in: defaults) }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                if !enabled { clear() }
            }
        }
    }

    private func clear() {
        accounts = nil
        checked = nil
    }

    /// When shared, closing Settings leaves the reading available to the other views.
    func cancel(disconnecting: Bool) -> Task<Void, Never>? {
        guard disconnecting || !enabled else { return nil }
        if disconnecting { service = nil }
        let current = task
        current?.cancel()
        task = nil
        loading = false
        error = nil
        clear()
        return current
    }
}
