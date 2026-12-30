import AppKit

/// The plan-usage block, a row of the tray's menu: one bar per allowance window (Session, Weekly, each scoped model).
/// Each bar is drawn the way the Task Hub tray drew it — a grey track, the agent's accent
/// fill, faint gridmarks, and a green pace notch where the fill would sit on an even spend.
/// The tray is the only place it is shown, so it opens nothing. The tray tells it when to look again (`show`).
final class UsagePanel: NSView {
    private let shell: ShellStore
    private let column = ColumnStack(spacing: 14, insets: NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14))
    static let textWidth = TrayMenuController.usageWidth - 28

    init(shell: ShellStore) {
        self.shell = shell
        super.init(frame: .zero)
        column.pin(to: self)
        widthAnchor.constraint(equalToConstant: TrayMenuController.usageWidth).isActive = true
        show()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(now: Date = Date()) {
        column.removeAll()
        // Each agent's own accent.
        let accent = AgentDrivers.driver(for: shell.usageAgent).sidebarTint
        if shell.usageLoading && shell.usage == nil {
            let wheel = NSProgressIndicator()
            wheel.style = .spinning
            wheel.controlSize = .small
            wheel.startAnimation(nil)
            column.add(NSStackView.bar([wheel, NSTextField.line(String(localized: "Loading usage…"))]))
        }
        if let error = shell.usageError { column.add(words(error, font: .preferredFont(forTextStyle: .caption1), color: .systemOrange)) }
        let agent = shell.usage?.usage(of: shell.usageAgent), limits = shell.usage?.limits(of: shell.usageAgent)
        let accounts = shell.accountUsage(for: shell.usageAgent)
        if let accounts {
            column.add(AccountUsageTable(accounts))
            if let limits {
                column.add(NSView.rule())
                column.add(NSTextField.line(limits.fromSessionLog ? String(localized: "Session log") : String(localized: "Default login"), font: .systemFont(ofSize: 12, weight: .semibold)))
            }
        }
        if let session = limits?.session {
            column.add(UsageBar(title: String(localized: "Session"), window: session, duration: UsageWindowMath.session, countsSessions: false, accent: accent, now: now))
        }
        if let weekly = limits?.weekly {
            column.add(UsageBar(title: String(localized: "Weekly"), window: weekly, duration: UsageWindowMath.week, countsSessions: limits?.session != nil, accent: accent, now: now))
        }
        for window in limits?.scoped ?? [] {
            column.add(UsageBar(title: String(localized: "\(window.label ?? String(localized: "Model")) weekly"), window: window, duration: UsageWindowMath.week,
                                countsSessions: false, accent: accent, now: now))
        }
        if let agent {
            if accounts != nil {
                column.add(NSView.rule())
                column.add(NSTextField.line(String(localized: "All accounts"), font: .systemFont(ofSize: 12, weight: .semibold)))
            }
            stats(agent, accent)
        }
        if accounts == nil && agent == nil && limits == nil && !shell.usageLoading {
            column.add(words(String(localized: "Usage is unavailable"), font: .preferredFont(forTextStyle: .callout), color: .secondaryLabelColor))
        }
    }

    private func words(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField.note(text, font: font, color: color)
        label.preferredMaxLayoutWidth = Self.textWidth
        return label
    }

    /// Under the bars: today's and the month's cost and tokens, the month as a bar chart of daily
    /// cost with its ceiling labelled, and the model that cost the most.
    private func stats(_ agent: UsageSnapshot.Agent, _ accent: NSColor) {
        let history = agent.history ?? [], block = ColumnStack(spacing: 8)
        func pair(_ first: (String, String), _ second: (String, String)) -> NSView {
            let row = NSStackView(views: [first, second].map { label, value in
                let part = ColumnStack(spacing: 1)
                part.add(NSTextField.line(label, font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
                part.add(NSTextField.line(value, font: .monospacedDigitSystemFont(ofSize: 13, weight: .medium)))
                return part
            })
            row.spacing = 16
            row.distribution = .fillEqually
            return row
        }
        block.add(pair((String(localized: "Today"), UsageStats.money(agent.cost)),
                       (String(localized: "30d cost"), UsageStats.money(history.isEmpty ? agent.cost : history.reduce(0) { $0 + $1.cost }))))
        block.add(pair((String(localized: "Latest tokens"), UsageStats.compact(agent.tokens)),
                       (String(localized: "30d tokens"), UsageStats.compact(history.isEmpty ? agent.tokens : history.reduce(0) { $0 + $1.tokens }))), after: 10)
        if history.count > 1 {
            let chart = UsageChart(history, accent: accent), peak = NSTextField.line(UsageStats.money(chart.peak, whole: true),
                                                                                     font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular), color: .secondaryLabelColor)
            peak.alignment = .right
            block.add(peak, after: 2)
            block.add(chart, after: 10)
        }
        if let model = agent.topModel {
            block.add(NSTextField.line(String(localized: "Top model: \(model)"), font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
        }
        column.add(block)
    }
}

enum UsageWindowMath {
    static let session: TimeInterval = 5 * 3600
    static let week: TimeInterval = 7 * 86400

    /// "2h 07m", "4d 1h", "12m"; nil once the reset has passed.
    static func until(_ resetsAt: String?, now: Date) -> String? {
        guard let resetsAt, let reset = backendTimestamp(resetsAt) else { return nil }
        let minutes = Int(reset.timeIntervalSince(now) / 60)
        guard minutes > 0 else { return nil }
        let d = minutes / 1440, h = (minutes % 1440) / 60, m = minutes % 60
        if d > 0 { return String(localized: "\(d)d \(h)h") }
        if h > 0 { return String(localized: "\(h)h \(String(format: "%02d", m))m") }
        return String(localized: "\(m)m")
    }
}

/// One quota window: what is used, and when it resets.
private final class UsageBar: ColumnStack {
    private let window_: UsageSnapshot.Window
    /// The weekly bar's: the caption says how many more sessions fit before it resets.
    private let countsSessions: Bool

    init(title: String, window: UsageSnapshot.Window, duration: TimeInterval, countsSessions: Bool, accent: NSColor, now: Date) {
        window_ = window
        self.countsSessions = countsSessions
        super.init(spacing: 4)
        let left = window.remaining, pace = window.paceRemaining(duration: duration, now: now)
        let name = NSTextField.line(String(localized: "\(title) \(Int(left.rounded()))% left"), font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium))
        let resets = UsageWindowMath.until(window.resetsAt, now: now).map {
            NSTextField.line(String(localized: "Resets in \($0)"), font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular), color: .secondaryLabelColor)
        }
        let head = NSStackView.bar([name], resets.map { [$0] } ?? [])
        head.alignment = .firstBaseline
        add(head)
        add(UsageTrack(left: left, pace: pace, accent: accent)).heightAnchor.constraint(equalToConstant: 6).isActive = true
        let caption = caption(left: left, pace: pace, now: now)
        if !caption.isEmpty {
            let words = NSTextField.note(caption, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
            words.preferredMaxLayoutWidth = UsagePanel.textWidth
            add(words)
        }
    }

    /// "36% in reserve · Lasts until reset", or "12% over pace · Runs out before reset". The
    /// weekly bar adds how many session windows remain before its reset. (The API measures the
    /// session and weekly windows against different caps, so "sessions left" is not computable.)
    private func caption(left: Double, pace: Double?, now: Date) -> String {
        var parts: [String] = []
        if let pace {
            let reserve = Int((left - pace).rounded())
            parts.append(reserve >= 0 ? String(localized: "\(reserve)% in reserve") : String(localized: "\(-reserve)% over pace"))
            parts.append(reserve >= 0 ? String(localized: "At this pace, lasts until reset") : String(localized: "At this pace, runs out before reset"))
        }
        if countsSessions {
            if let resetsAt = window_.resetsAt, let reset = backendTimestamp(resetsAt), reset > now {
                parts.append(String(localized: "5-hour periods until reset: \(Int((reset.timeIntervalSince(now) / UsageWindowMath.session).rounded(.up)))"))
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// How usage is written.
enum UsageStats {
    static func money(_ value: Double, whole: Bool = false) -> String {
        // Narrow, so locales outside the US show "$" rather than "US$".
        value.formatted(.currency(code: "USD").presentation(.narrow).precision(.fractionLength(whole ? 0 : 2)))
    }
    static func compact(_ value: Double) -> String {
        let units: [(Double, String)] = [(1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "K")]
        for (scale, suffix) in units where value >= scale {
            let scaled = value / scale
            return scaled.formatted(.number.precision(.fractionLength(scaled < 10 ? 1 : 0))) + suffix
        }
        return value.formatted(.number.precision(.fractionLength(0)))
    }
}

/// The month's daily cost, a bar a day.
private final class UsageChart: NSView {
    let peak: Double
    private let history: [UsageSnapshot.Day], accent: NSColor
    /// A tooltip's words are held by whoever set it.
    private let tips: [NSString]

    init(_ history: [UsageSnapshot.Day], accent: NSColor) {
        self.history = history
        self.accent = accent.withAlphaComponent(0.85)
        peak = max(history.map(\.cost).max() ?? 0, 0.01)
        tips = history.map { String(localized: "\($0.date): \(UsageStats.money($0.cost)) · \(UsageStats.compact($0.tokens)) tokens") as NSString }
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: 56).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "Daily cost, last \(history.count) days, peak \(UsageStats.money(peak))"))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func bar(_ index: Int) -> NSRect {
        let gap: CGFloat = 3, wide = (bounds.width - gap * CGFloat(history.count - 1)) / CGFloat(history.count)
        return NSRect(x: CGFloat(index) * (wide + gap), y: 0, width: wide, height: max(2, 56 * history[index].cost / peak))
    }
    override func layout() {
        super.layout()
        removeAllToolTips()
        for index in history.indices { addToolTip(NSRect(x: bar(index).minX, y: 0, width: bar(index).width, height: bounds.height), owner: tips[index], userData: nil) }
    }
    override func draw(_ dirty: NSRect) {
        accent.setFill()
        for index in history.indices { NSBezierPath(roundedRect: bar(index), xRadius: 1.5, yRadius: 1.5).fill() }
    }
}

/// The quota bar itself, as the tray draws it: track, fill, gridmarks at the quarters, then the green
/// pace notch on top.
private final class UsageTrack: NSView {
    private let left: Double, pace: Double?, accent: NSColor

    init(left: Double, pace: Double?, accent: NSColor) {
        (self.left, self.pace, self.accent) = (left, pace, accent)
        super.init(frame: .zero)
        // Its own layer: what is cut out of the bar shows the menu's material, not a hole in it.
        wantsLayer = true
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirty: NSRect) {
        let width = bounds.width, tall = bounds.height
        func band(_ x: CGFloat, _ wide: CGFloat) -> NSRect { NSRect(x: x, y: 0, width: wide, height: tall) }
        NSBezierPath(roundedRect: bounds, xRadius: tall / 2, yRadius: tall / 2).addClip()
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        bounds.fill()
        accent.setFill()
        NSBezierPath(roundedRect: band(0, (width * left / 100).rounded()), xRadius: tall / 2, yRadius: tall / 2).fill()
        // Gridmarks and the notch's halo are cut out of the bar, not painted over it, so
        // the menu's own material shows through whatever theme it is drawn on.
        for mark in [25.0, 50.0, 75.0] { band((width * mark / 100).rounded() - 1, 2).fill(using: .clear) }
        guard let pace else { return }
        let x = (width * pace / 100).rounded()
        band(x - 3.5, 7).fill(using: .clear)
        SidebarPalette.success.setFill()
        band(x - 1.5, 3).fill()
    }
}
