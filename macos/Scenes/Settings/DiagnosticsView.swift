import AppKit

/// Settings → System → Database.
@MainActor enum DiagnosticsSettings {
    static func section(_ model: DiagnosticsViewModel) -> FormSection {
        let quiet = Theme.palette.textSecondary.nsColor
        let spinner = NSProgressIndicator.small(), refresh = PressButton(String(localized: "Refresh")) { [weak model] in model?.refresh() }.named("diagnostics-refresh")
        let problem = NSTextField.problem(), stale = NSTextField.row(String(localized: "Showing the last successful read."), color: quiet)
        let counts = NSTextField.row().named("diagnostics-counts"), calls = NSTextField.row(), usage = GroupCard(String(localized: "GitHub CLI · since backend startup"), [calls])
        for label in [counts, calls] { label.isSelectable = true }
        let none = NSTextField.row(String(localized: "No projects configured."), color: quiet), updated = NSTextField.caption()
        let waiting = PaneNote(symbol: "externaldrive", title: String(localized: "Waiting for backend"), hint: "")
        waiting.color = nil
        waiting.heightAnchor.constraint(equalToConstant: 120).isActive = true
        let note = NSTextField.caption(String(localized: "Reads the saved snapshots. Refreshing this inspector does not run GitHub or Jira commands."))
        let projects = LiveRows<DiagnosticsViewModel.ProjectRow> { _ in
            let repository = NSTextField.row(color: quiet, selectable: true), card = GroupCard("", [repository], strong: true)
            let caches = LiveRows<DiagnosticsViewModel.CacheRow> { _ in
                let title = NSTextField.line(font: .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)), count = NSTextField.line(), synced = NSTextField.line(color: quiet), problem = NSTextField.problem()
                title.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
                title.setContentCompressionResistancePriority(.required, for: .horizontal)
                count.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                let line = NSStackView.bar([title, count], [synced]), stack = NSStackView(views: [line, problem])
                stack.orientation = .vertical
                stack.alignment = .leading
                stack.spacing = 3
                stack.detachesHiddenViews = true
                line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                return LiveRow(view: stack) { cache in
                    title.stringValue = cache.title
                    count.stringValue = cache.count
                    synced.stringValue = cache.lastSync
                    problem.stringValue = cache.error ?? ""
                    problem.isHidden = cache.error == nil
                }
            }
            return LiveRow(view: card) { [weak card] project in
                card?.title.stringValue = project.name
                repository.stringValue = project.repository
                let lines = caches.views(project.caches)
                for (cache, line) in zip(project.caches, lines) { line.setAccessibilityIdentifier("diagnostics-cache-\(project.id)-\(cache.id)") }
                card?.set([repository] + lines)
            }
        }
        let section = FormSection(String(localized: "Database"), trailing: [spinner, refresh])
        section.follow { [weak section] in
            spinner.turn(model.loading)
            refresh.isEnabled = !model.loading
            var next: [NSView] = [note]
            if let error = model.error {
                problem.stringValue = error
                next += model.snapshot == nil ? [problem] : [problem, stale]
            }
            if let snapshot = model.snapshot {
                let gh = snapshot.ghStats
                counts.say([String(localized: "Projects: \(snapshot.counts.projects)"), String(localized: "PR–Jira links: \(snapshot.counts.links)"),
                                      String(localized: "Recent events: \(snapshot.counts.events) (up to 1,000)")])
                calls.say([String(localized: "Calls: \(gh.calls) · Errors: \(gh.errors)"), String(localized: "Average: \(gh.avgMs) ms · Maximum: \(gh.maxMs) ms"),
                                     String(localized: "Active refreshes: \(gh.inflight) · Combined requests: \(gh.coalesced)")])
                next += [counts, usage] + (model.projects.isEmpty ? [none] : projects.views(model.projects))
                if let date = model.updatedAt {
                    updated.stringValue = String(localized: "Inspector updated \(date.formatted(date: .abbreviated, time: .standard))")
                    next.append(updated)
                }
            } else if !model.loading && model.error == nil { next.append(waiting) }
            section?.set(next)
        }
        return section
    }
}

private extension NSTextField {
    /// Lines a little apart.
    func say(_ lines: [String]) {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        attributedStringValue = NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
    }
}

/// A named group inside a card.
private final class GroupCard: NSStackView {
    let title: NSTextField
    private let face = PaintedView(.quinarySystemFill)
    private let lines = NSStackView()

    init(_ name: String, _ views: [NSView], strong: Bool = false) {
        title = .line(name, font: .systemFont(ofSize: strong ? NSFont.systemFontSize : NSFont.smallSystemFontSize, weight: strong ? .semibold : .regular))
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        face.radius = 6
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 10
        lines.translatesAutoresizingMaskIntoConstraints = false
        face.addSubview(lines)
        [title, face].forEach(addArrangedSubview)
        NSLayoutConstraint.activate([face.widthAnchor.constraint(equalTo: widthAnchor), lines.leadingAnchor.constraint(equalTo: face.leadingAnchor, constant: 6), lines.trailingAnchor.constraint(equalTo: face.trailingAnchor, constant: -6),
                                     lines.topAnchor.constraint(equalTo: face.topAnchor, constant: 6), lines.bottomAnchor.constraint(equalTo: face.bottomAnchor, constant: -6)])
        set(views)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func set(_ next: [NSView]) {
        guard !next.elementsEqual(lines.arrangedSubviews, by: ===) else { return }
        lines.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for view in next {
            lines.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: lines.widthAnchor).isActive = true
        }
    }
}
