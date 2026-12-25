import AppKit
import SwiftUI

/// Whether the microphone's card is up. A right click on the microphone opens and closes it; a click
/// anywhere else, or on the card itself, closes it, and still does what it was for.
@MainActor @Observable final class VoiceCardState {
    private(set) var shown = false
    @ObservationIgnored private var monitor: Any?

    func toggle() { shown ? close() : open() }

    func open() {
        guard !shown else { return }
        withAnimation(Self.reducesMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.34, bounce: 0.22)) { shown = true }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            self?.clicked(event)
            return event
        }
    }

    /// A click anywhere in the app while the card is up: off it, the card closes.
    func clicked(_ event: NSEvent) {
        if !VoiceCardRegion.holds(event) { close() }
    }

    func close() {
        guard shown else { return }
        withAnimation(.easeIn(duration: 0.16)) { shown = false }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// The card's place, and the microphone's: a click there is about voice control itself, so it neither
/// closes the card nor counts as your taking over from it (`UserInputWatch`). On the microphone it
/// also takes the right click, a Control-click included; every other click goes to what is under it.
struct VoiceCardRegion: NSViewRepresentable {
    var rightClicked: (() -> Void)?

    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) { view.rightClicked = rightClicked }

    /// Whether a mouse event is in one of them.
    @MainActor static func holds(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return false }
        return holds(event.locationInWindow, in: window)
    }

    @MainActor static func holds(_ point: NSPoint, in window: NSWindow) -> Bool {
        RegionView.all.allObjects.contains { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.contains($0.convert(point, from: nil)) }
    }

    final class RegionView: NSView {
        static let all = NSHashTable<RegionView>.weakObjects()
        var rightClicked: (() -> Void)?

        override init(frame: NSRect) {
            super.init(frame: frame)
            Self.all.add(self)
        }
        required init?(coder: NSCoder) { nil }

        static func isRightClick(_ event: NSEvent?) -> Bool {
            guard let event else { return false }
            return event.type == .rightMouseDown || event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            rightClicked != nil && Self.isRightClick(NSApp.currentEvent) ? super.hitTest(point) : nil
        }
        override func rightMouseDown(with event: NSEvent) { rightClicked?() }
        override func mouseDown(with event: NSEvent) { if Self.isRightClick(event) { rightClicked?() } }
    }
}

extension View {
    /// Floats the microphone's card at the foot of this view, the sidebar, over its lists and within its sides.
    func voiceCard(_ voice: VoiceControl?, _ state: VoiceCardState) -> some View { modifier(VoiceCardOverlay(voice: voice, state: state)) }
}

private struct VoiceCardOverlay: ViewModifier {
    let voice: VoiceControl?
    let state: VoiceCardState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let voice, state.shown {
                VoiceCard(voice: voice)
                    .onTapGesture { if voice.enabled && !voice.call.showsTranscript { state.close() } }
                    .background(VoiceCardRegion())
                    .padding(.horizontal, 8)
                    .padding(.bottom, VoiceFooterButton.height + 4)
                    // It grows out of the microphone, at the footer's end, and goes back into it.
                    .transition(reduceMotion ? .opacity
                                : .scale(scale: 0.8, anchor: .bottomTrailing).combined(with: .offset(y: 10)).combined(with: .opacity))
            }
        }
        .onChange(of: state.shown) { _, shown in
            if !shown { voice?.call.showTranscript(false) }
        }
        .onChange(of: voice?.permissionHelp) { _, count in
            if let count, count > 0 { state.open() }
        }
        .onChange(of: voice?.desktop.failed) { _, failed in
            if failed == true, voice?.liveControl == true { state.open() }
        }
    }
}

/// What voice control hears and did last, on glass over the microphone: how loud it hears, the last
/// phrase with what came of it, the two before, what it works on by itself, and the tokens it has used.
/// Switched off, only that it is.
struct VoiceCard: View {
    @AppStorage(VoicePictures.key) private var sendPictures = true
    let voice: VoiceControl
    nonisolated static let identifier = "voice-card"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(status).font(.system(size: 13, weight: .semibold)).foregroundStyle(failed ? Theme.danger : .primary)
                    .lineLimit(failed ? 4 : 1)
                Spacer(minLength: 0)
                if voice.enabled, !voice.liveControl, !failed { VoiceLevelBars(voice: voice) }
            }
            .modifier(VoicePrivacyLinks(voice: voice))
            if voice.call.showsTranscript { VoiceTranscript(call: voice.call) }
            if voice.enabled { activity }
            if voice.call.active || !voice.enabled { callControls }
            if !voice.call.active, voice.tasks.isEmpty, !voice.prefersLive {
                Divider()
                Text("Stream your microphone to Codex for conversation and app actions until you hang up.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button { voice.startLiveControl() } label: {
                    Label("Live Voice Control", systemImage: "cursorarrow.rays")
                }
                .disabled(voice.status == .thinking || voice.status == .speaking || voice.status == .starting)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Voice Control"))
        .accessibilityIdentifier(Self.identifier)
    }

    @ViewBuilder private var callControls: some View {
        if voice.call.active {
            if voice.liveControl, voice.call.state == .connected, sendPictures {
                Divider()
                if voice.desktop.selection != nil {
                    Label("Screen shared on request", systemImage: "rectangle.inset.filled.on.rectangle")
                        .font(.system(size: 12, weight: .medium))
                    Button("Stop Sharing") { voice.desktop.stop() }
                } else if voice.desktop.choosing {
                    Button("Cancel") { voice.desktop.stop() }
                } else {
                    Text("Choose a window or display. Codex gets one image each time you ask about your screen.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button { voice.desktop.choose() } label: {
                        Label("Share Screen…", systemImage: "rectangle.on.rectangle")
                    }
                    if voice.desktop.failed {
                        Text("Couldn’t read the shared screen.").foregroundStyle(Theme.danger).font(.caption)
                    }
                }
            }
            Button(role: .destructive) { voice.call.end() } label: {
                Label("End Codex Call", systemImage: "phone.down.fill")
            }
        } else {
            Text("Start a separate voice chat with Codex. Your screen and project stay private.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { voice.startCall() } label: {
                Label("Talk to Codex", systemImage: "waveform")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder private var activity: some View {
        if case .failed(let message) = voice.speaker.state {
            Label(message, systemImage: "speaker.slash").foregroundStyle(Theme.danger).font(.caption).lineLimit(3)
        }
        if !voice.call.showsTranscript, let last = voice.exchanges.last {
            line(last, size: 14, weight: .semibold, lines: 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, -4)
        } else if !voice.call.showsTranscript {
            Text("Ask a question or say what to do.").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        if !voice.call.showsTranscript {
            ForEach(voice.exchanges.dropLast().reversed()) { line($0, size: 12, weight: .medium, lines: 1) }
        }
        if !voice.tasks.open.isEmpty {
            Divider()
            ForEach(voice.tasks.open) { task in
                HStack(spacing: 8) {
                    Text(task.title).font(.system(size: 12, weight: .medium)).lineLimit(2).help(task.title)
                    Spacer(minLength: 0)
                    Button("Stop") { voice.stopTask(task.id) }.controlSize(.small)
                }
            }
        }
        // Voice control's own, since it was switched on: the plan's share counts every use of Codex.
        if !voice.liveControl, voice.tally.totalTokens > 0 {
            Divider()
            VStack(spacing: 4) {
                usage(String(localized: "Voice usage"), String(localized: "\(UsageStats.compact(Double(voice.tally.totalTokens))) tokens"))
                usage(String(localized: "At this rate"), String(localized: "\(UsageStats.compact(voice.tally.perHour())) an hour"))
            }
        }
    }

    private func usage(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).fontWeight(.semibold)
        }
        .font(.system(size: 12)).lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private var failed: Bool {
        if case .failed = voice.call.state { return true }
        if case .failed = voice.status { return true }
        return false
    }

    private var status: String {
        if voice.call.isMuted { return String(localized: "Microphone muted") }
        if voice.liveControl, voice.call.state == .connecting { return String(localized: "Connecting…") }
        if voice.liveControl, voice.status == .listening { return String(localized: "Live Voice Control") }
        return switch voice.status {
        case .off:
            switch voice.call.state {
            case .idle: String(localized: "Voice control is off")
            case .connecting: String(localized: "Connecting…")
            case .connected: String(localized: "Connected")
            case .failed(let reason): reason
            }
        case .starting: String(localized: "Starting…")
        case .listening, .speaking: String(localized: "Listening")
        case .thinking: String(localized: "Thinking")
        case .failed(let reason): reason
        }
    }

    private func line(_ exchange: VoiceControl.Exchange, size: CGFloat, weight: Font.Weight, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(exchange.title).font(.system(size: size, weight: weight)).lineLimit(lines)
                // With no words heard, the title is why it failed.
                .foregroundStyle(exchange.heard.isEmpty && exchange.state == .failed ? Theme.danger : .primary)
            if !exchange.detail.isEmpty {
                Text(exchange.detail).font(.system(size: 12)).lineLimit(lines).foregroundStyle(color(exchange.state))
            }
        }
        .help([exchange.title, exchange.detail].filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }

    private func color(_ state: VoiceControl.Exchange.State) -> Color {
        switch state {
        case .done: Theme.success
        case .failed: Theme.danger
        case .doing, .nothing: .secondary
        }
    }
}

/// A temporary view of completed turns. Speech is plain text, including any links or Markdown.
private struct VoiceTranscript: View {
    let call: CodexCall

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if call.transcript.isEmpty {
                        Text("Waiting for speech…").foregroundStyle(.secondary)
                    }
                    ForEach(call.transcript) { line in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: line.isUser ? String(localized: "You") : "ChatGPT")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(line.isUser ? Theme.textSecondary : Theme.accent)
                            Text(verbatim: line.text).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                        .id(line.id)
                    }
                }
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(height: 180)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            .privacySensitive()
            .onChange(of: call.transcript.last?.id) { _, id in
                if let id { reader.scrollTo(id, anchor: .bottom) }
            }
        }
    }
}

/// The microphone's level as a few bars, each its own share of it. A view of its own, so a level
/// told many times a second redraws the bars alone.
private struct VoiceLevelBars: View {
    let voice: VoiceControl
    private static let shares: [CGFloat] = [0.35, 0.55, 0.85, 0.65, 1, 0.5, 0.75, 0.4]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.shares.indices, id: \.self) { index in
                Capsule().fill(Theme.accent).frame(width: 3, height: 3 + 15 * CGFloat(voice.level) * Self.shares[index])
            }
        }
        .frame(height: 18)
        .animation(.easeOut(duration: 0.1), value: voice.level)
        .accessibilityHidden(true)
    }
}
