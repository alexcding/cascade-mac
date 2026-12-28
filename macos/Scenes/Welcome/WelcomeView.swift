import AppKit

/// The first-run welcome sheet. Every page can be skipped: nothing here is required to open the
/// app, and Settings → Integrations offers the same controls afterwards.
@MainActor final class WelcomeController: NSViewController {
    private let model: WelcomeViewModel
    private let cancel: () -> Void
    private var observing: [Observing] = []
    private var page: (kind: WelcomeViewModel.Page, view: NSView)?
    /// A fixed panel, the size of a system setup assistant: it never grows with the window.
    static let size = NSSize(width: 620, height: 580)

    init(model: WelcomeViewModel, cancel: @escaping () -> Void) {
        self.model = model
        self.cancel = cancel
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }

    override func loadView() {
        let holder = NSView(), line = PaintedView(.separatorColor), footer = footer()
        let view = NSView(frame: NSRect(origin: .zero, size: Self.size))
        for part in [holder, line, footer] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
            NSLayoutConstraint.activate([part.leadingAnchor.constraint(equalTo: view.leadingAnchor), part.trailingAnchor.constraint(equalTo: view.trailingAnchor)])
        }
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: Self.size.width), view.heightAnchor.constraint(equalToConstant: Self.size.height),
            holder.topAnchor.constraint(equalTo: view.topAnchor), line.topAnchor.constraint(equalTo: holder.bottomAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            footer.topAnchor.constraint(equalTo: line.bottomAnchor), footer.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        self.view = view
        observing.append(Observing(reading: { [model] in model.page }) { [weak self, weak holder] in
            guard let self, let holder, page?.kind != $0 else { return }
            page?.view.removeFromSuperview()
            let next = make($0)
            page = ($0, next)
            next.fill(holder)
        })
    }
    /// Escape, on the last page too, which has no Skip Setup.
    override func cancelOperation(_ sender: Any?) { if !model.busy { cancel() } }

    private func footer() -> NSView {
        let back = PressButton(String(localized: "Back")) { [weak model] in model?.back() }.named("welcome-back")
        let skip = PressButton(String(localized: "Skip Setup"), press: cancel).named("welcome-skip")
        skip.keyEquivalent = "\u{1b}"
        let next = PressButton("") { [weak model] in if let model { model.isLast ? model.finish() : model.next() } }
        next.keyEquivalent = "\r"
        let dots = WelcomeViewModel.Page.allCases.map { page in
            let dot = PaintedView()
            dot.radius = 3
            NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6)])
            return (page, dot)
        }
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.detachesHiddenViews = true
        row.edgeInsets = NSEdgeInsets(top: 14, left: 20, bottom: 14, right: 20)
        let marks = NSStackView(views: dots.map(\.1))
        marks.spacing = 6
        let gaps = [NSView(), NSView()]
        for gap in gaps { gap.setContentHuggingPriority(.init(1), for: .horizontal) }
        [back, gaps[0], marks, gaps[1], skip, next].forEach(row.addArrangedSubview)
        gaps[0].widthAnchor.constraint(equalTo: gaps[1].widthAnchor).isActive = true
        observing.append(Observing { [model] in
            back.isHidden = model.isFirst
            skip.isHidden = model.isLast
            skip.isEnabled = !model.busy
            next.title = model.isLast ? String(localized: "Done") : String(localized: "Continue")
            next.describe(next.title, identifier: "welcome-continue")
            next.isEnabled = !(model.isLast && model.busy)
            for (page, dot) in dots { dot.color = page == model.page ? Theme.palette.accent.nsColor : Theme.palette.border.nsColor }
        })
        return row
    }

    private func make(_ page: WelcomeViewModel.Page) -> NSView {
        switch page {
        case .welcome: WelcomePages.intro()
        case .tools: WelcomePages.tools(model)
        case .hooks: WelcomePages.hooks(model)
        case .done: WelcomeDonePage(model: model)
        }
    }
}

/// A page's title block, shared so the four pages open at the same height: the page's picture
/// on a tinted stage, then its title and one sentence.
private final class WelcomeHeader: NSStackView {
    let title: NSTextField
    init(_ words: String, _ sentence: String, hero: NSView) {
        title = .line(words, font: .systemFont(ofSize: 20, weight: .semibold))
        super.init(frame: .zero)
        let stage = PaintedView(Theme.palette.accentBackground.nsColor), subtitle = NSTextField.row(sentence, color: Theme.palette.textSecondary.nsColor)
        stage.setAccessibilityElement(false)
        stage.setAccessibilityChildren([])
        hero.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(hero)
        subtitle.alignment = .center
        orientation = .vertical
        spacing = 8
        edgeInsets.bottom = 8
        [stage, title, subtitle].forEach(addArrangedSubview)
        setCustomSpacing(20, after: stage)
        NSLayoutConstraint.activate([stage.widthAnchor.constraint(equalTo: widthAnchor), stage.heightAnchor.constraint(equalToConstant: 116),
                                     hero.centerXAnchor.constraint(equalTo: stage.centerXAnchor), hero.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
                                     subtitle.widthAnchor.constraint(equalTo: widthAnchor, constant: -96)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// The title block, what the page is about, and what stands at its foot. Longer than the panel, it scrolls.
private class WelcomePage: NSView {
    init(_ header: WelcomeHeader, _ body: NSView, inset: CGFloat, foot: [NSView]) {
        super.init(frame: .zero)
        let scroll = NSScrollView(), page = FlippedView(), feet = NSStackView(views: foot)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = page
        scroll.fill(self)
        feet.orientation = .vertical
        feet.spacing = 6
        for part in [page, header, body, feet] { part.translatesAutoresizingMaskIntoConstraints = false }
        for part in [header, body, feet] { page.addSubview(part) }
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: clip.leadingAnchor), page.trailingAnchor.constraint(equalTo: clip.trailingAnchor), page.topAnchor.constraint(equalTo: clip.topAnchor),
            page.heightAnchor.constraint(greaterThanOrEqualTo: clip.heightAnchor),
            header.topAnchor.constraint(equalTo: page.topAnchor), header.leadingAnchor.constraint(equalTo: page.leadingAnchor), header.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 20), body.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: inset), body.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -inset),
            feet.topAnchor.constraint(greaterThanOrEqualTo: body.bottomAnchor, constant: 10), feet.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 20), feet.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -20)])
        let low = feet.bottomAnchor.constraint(equalTo: page.bottomAnchor, constant: -18)
        low.isActive = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor private enum WelcomePages {
    static func symbol(_ name: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, tint: NSColor = Theme.palette.accent.nsColor) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil)!)
        view.symbolConfiguration = .init(pointSize: size, weight: weight)
        view.contentTintColor = tint
        view.setAccessibilityElement(false)
        return view
    }
    /// The app's own icon, as the Dock shows it.
    private static func icon(_ size: CGFloat = 84) -> NSImageView {
        let view = NSImageView(image: NSApplication.shared.applicationIconImage)
        view.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([view.widthAnchor.constraint(equalToConstant: size), view.heightAnchor.constraint(equalToConstant: size)])
        return view
    }
    /// A small terminal window, drawn rather than shipped: it follows the palette in both themes.
    private static func terminal(_ lines: [String]) -> NSView {
        let card = PaintedView(.windowBackgroundColor), line = PaintedView(.separatorColor), quiet = Theme.palette.border.nsColor
        card.radius = 8
        card.border = quiet
        let lights = NSStackView(views: (0..<3).map { _ in
            let light = PaintedView(quiet)
            light.radius = 3.5
            NSLayoutConstraint.activate([light.widthAnchor.constraint(equalToConstant: 7), light.heightAnchor.constraint(equalToConstant: 7)])
            return light
        })
        lights.spacing = 5
        let font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let words = NSStackView(views: lines.map { NSStackView.bar([NSTextField.line("$", font: font, color: Theme.palette.accent.nsColor), NSTextField.line($0, font: font, color: Theme.palette.textSecondary.nsColor)], spacing: 6) })
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 4
        for part in [lights, line, words] { part.translatesAutoresizingMaskIntoConstraints = false; card.addSubview(part) }
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 190), lights.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 9), lights.topAnchor.constraint(equalTo: card.topAnchor, constant: 7),
            line.topAnchor.constraint(equalTo: lights.bottomAnchor, constant: 7), line.heightAnchor.constraint(equalToConstant: 1), line.leadingAnchor.constraint(equalTo: card.leadingAnchor), line.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            words.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 8), words.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            words.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10), words.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)])
        return card
    }

    static func intro() -> NSView {
        let points = NSStackView(views: [
            point("terminal", String(localized: "Use the tools you already know"), String(localized: "Use your installed tools and existing sign-ins. Choose Shell only to work without an agent.")),
            point("arrow.triangle.branch", String(localized: "One session per worktree"), String(localized: "Each session has its own Git worktree and terminal. Start from a branch name, pull request, or Jira ticket.")),
            point("bell", String(localized: "See which session needs you"), String(localized: "Agent hooks update the sidebar and notify you when a session needs attention."))])
        points.orientation = .vertical
        points.alignment = .leading
        points.spacing = 18
        for point in points.arrangedSubviews { point.widthAnchor.constraint(equalTo: points.widthAnchor).isActive = true }
        let note = NSTextField.row(String(localized: "Set up your tools and agent hooks. You can skip setup and return later."), font: .systemFont(ofSize: 12), color: Theme.palette.textTertiary.nsColor)
        note.alignment = .center
        return WelcomePage(WelcomeHeader(String(localized: "Welcome to Cascade"), String(localized: "Your pull requests, tickets, and coding agents in one workspace."), hero: icon()), points, inset: 56, foot: [MobileAppLink.button(), note])
    }
    private static func point(_ name: String, _ title: String, _ detail: String) -> NSView {
        let icon = symbol(name, 17), words = NSStackView(views: [NSTextField.row(title, font: .systemFont(ofSize: 13, weight: .semibold)), NSTextField.row(detail, font: .systemFont(ofSize: 12), color: Theme.palette.textSecondary.nsColor)])
        icon.widthAnchor.constraint(equalToConstant: 26).isActive = true
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 3
        let row = NSStackView(views: [icon, words])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 14
        return row
    }

    /// Settings' own cards under the title block, so what a user learns here is where they find it later.
    private static func form(_ header: WelcomeHeader, _ sections: [FormSection]) -> NSView {
        let page = NSView(), form = GroupedForm(sections)
        for part in [header, form] {
            part.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(part)
            NSLayoutConstraint.activate([part.leadingAnchor.constraint(equalTo: page.leadingAnchor), part.trailingAnchor.constraint(equalTo: page.trailingAnchor)])
        }
        NSLayoutConstraint.activate([header.topAnchor.constraint(equalTo: page.topAnchor), form.topAnchor.constraint(equalTo: header.bottomAnchor), form.bottomAnchor.constraint(equalTo: page.bottomAnchor)])
        return page
    }
    static func tools(_ model: WelcomeViewModel) -> NSView {
        form(WelcomeHeader(String(localized: "Check your tools"), String(localized: "Install the tools you need, then click Refresh. GitHub and Jira features require their command-line tools. Agents are optional."),
                           hero: terminal(["claude --version", "gh auth login", "acli jira auth login"])), [CLISettings.tools(model.clis)])
    }

    /// Hooks and the status line are both entries Cascade merges into an agent's configuration, so
    /// the status line sits under Claude Code's hook rather than on a page of its own.
    static func hooks(_ model: WelcomeViewModel) -> NSView {
        // An agent's turn ending, arriving at the app.
        let app = icon(64), bell = symbol("bell.badge.fill", 15), disc = PaintedView(.windowBackgroundColor)
        disc.radius = 13
        for (view, holder) in [(disc as NSView, app as NSView), (bell, disc)] { view.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(view) }
        NSLayoutConstraint.activate([disc.widthAnchor.constraint(equalToConstant: 26), disc.heightAnchor.constraint(equalToConstant: 26), disc.trailingAnchor.constraint(equalTo: app.trailingAnchor, constant: 8), disc.topAnchor.constraint(equalTo: app.topAnchor, constant: -6),
                                     bell.centerXAnchor.constraint(equalTo: disc.centerXAnchor), bell.centerYAnchor.constraint(equalTo: disc.centerYAnchor)])
        let hero = NSStackView(views: [terminal([AgentDrivers.primary.cli, "turn finished"]), symbol("arrow.right", 20, .medium), app])
        hero.spacing = 18
        let sections = ManagedCLI.allCases.filter(\.supportsHooks).map { cli in
            let missing = NSTextField.caption(String(localized: "Install \(cli.title) first. You can add its hooks later in Settings → Integrations."))
            let section = FormSection(cli.title, rows: [missing])
            section.add(CLISettings.hookRow(cli, model.clis, title: String(localized: "Turn hooks"), names: "welcome-", canChange: { model.canChangeHook(cli) }, in: section))
            if cli.agent?.takesStatusLine == true {
                section.add(CLISettings.statusLineRow(model.clis, title: String(localized: "Context status line"), names: "welcome-", canChange: { model.canChangeStatusLine }, in: section))
                section.add(CLISettings.statusLineNote)
            }
            section.follow { [weak section] in section?.hide(missing, model.present(cli) != false) }
            return section
        }
        return form(WelcomeHeader(String(localized: "Install agent hooks"), String(localized: "Hooks report when an agent starts and finishes a turn. Installing or removing hooks preserves your other configuration."), hero: hero),
                    sections + [.problem({ model.clis.hookError })])
    }
}

private final class WelcomeDonePage: WelcomePage {
    private var observing: Observing?
    init(model: WelcomeViewModel) {
        let picture = WelcomePages.symbol("checklist", 58), left = NSStackView()
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 8
        let header = WelcomeHeader(" ", String(localized: "You can finish setup later in Settings → Integrations."), hero: picture)
        let notes = [NSTextField.row(String(localized: "Add a project from the sidebar to start your first session.")),
                     .row(String(localized: "All setup options are available in Settings → Integrations."), font: .systemFont(ofSize: 12), color: Theme.palette.textTertiary.nsColor)]
        for note in notes { note.alignment = .center }
        super.init(header, left, inset: 72, foot: notes)
        observing = Observing {
            let remaining = model.remaining, ready = remaining.isEmpty
            header.title.stringValue = ready ? String(localized: "Ready to start") : String(localized: "Optional setup remaining")
            picture.image = NSImage(systemSymbolName: ready ? "checkmark.seal.fill" : "checklist", accessibilityDescription: nil)
            picture.contentTintColor = ready ? Theme.palette.success.nsColor : Theme.palette.accent.nsColor
            left.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for item in remaining {
                let quiet = Theme.palette.textSecondary.nsColor
                left.addArrangedSubview(NSStackView.bar([WelcomePages.symbol("circle", 13, tint: quiet), NSTextField.line(item, color: quiet)], spacing: 6))
            }
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
}
