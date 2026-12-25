import AppKit
import SwiftUI

/// Voice control's switch, at the footer's end beside Settings. Off, a circular waveform.
/// Starting, a spinner. Listening in phrase mode, a light blue mic with a level meter, so it is plain
/// the app hears; it pulses while the model reads a phrase. Then for a moment a check when something
/// was done, or a dash when nothing was. A failure is a crossed-out microphone whose tooltip says why;
/// what to say instead of a phrase nothing could be done for is said under the AI's pointer
/// (`FakeCursor.say`). A click only switches it; a right click opens its card (`VoiceCard`).
struct VoiceFooterButton: View {
    let voice: VoiceControl
    let card: VoiceCardState
    /// The footer's height, which the card floats above.
    static let height: CGFloat = 42

    private var help: String {
        let agent = voice.agent.title
        return switch voice.status {
        case .off: String(localized: "Turn On Voice Control (\(agent))")
        case .starting: String(localized: "Starting \(agent) for voice control…")
        case .thinking: String(localized: "\(agent) is reading what you said…")
        case .listening, .speaking:
            if !voice.tasks.open.isEmpty {
                String(localized: "Voice control is on (\(agent)). Working on its own: \(voice.tasks.open.map(\.title).joined(separator: "; ")). Say “stop” to end it.")
            } else if let last = voice.lastCommand { String(localized: "Voice control is on (\(agent)). Last: \(last)") }
            else { String(localized: "Voice control is on (\(agent)). Ask a question or say what to do.") }
        case .failed(let reason): reason
        }
    }

    @AppStorage(VoiceControl.buttonKey) private var showsButton = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var glyphTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.55).combined(with: .opacity)
    }

    // Collapse the auxiliary controls onto the centre of the trailing waveform.
    private var controlsTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .scale(scale: 0.08, anchor: .trailing)
            .combined(with: .offset(x: Self.height / 2))
            .combined(with: .opacity)
    }

    var body: some View {
        HStack(spacing: 0) {
            if voice.call.active {
                callControls.transition(controlsTransition)
            }
            ZStack {
                if voice.call.active {
                    endButton.transition(glyphTransition)
                } else if showsButton || voice.enabled {
                    button.transition(glyphTransition)
                }
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.32, bounce: 0.12),
                   value: voice.call.active)
    }

    private var callControls: some View {
        HStack(spacing: 0) {
            callButton(voice.call.showsTranscript ? "captions.bubble.fill" : "captions.bubble",
                       title: voice.call.showsTranscript ? String(localized: "Hide transcript") : String(localized: "Show transcript"),
                       highlighted: voice.call.showsTranscript, identifier: "voice-call-transcript") {
                let show = !voice.call.showsTranscript
                voice.call.showTranscript(show)
                if show { card.open() } else { card.close() }
            }
            if voice.desktop.selection != nil {
                Button { voice.desktop.stop() } label: {
                    Image(systemName: "rectangle.inset.filled.on.rectangle")
                        .foregroundStyle(Theme.accent)
                        .frame(width: 26, height: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .transition(glyphTransition)
                .help("Stop Sharing")
                .accessibilityLabel(Text("Stop Sharing"))
            }
            callButton(voice.call.isMuted ? "mic.slash.fill" : "mic.fill",
                       title: voice.call.isMuted ? String(localized: "Unmute microphone") : String(localized: "Mute microphone"),
                       highlighted: voice.call.isMuted, identifier: "voice-call-microphone", highlight: Theme.danger) {
                voice.call.toggleMute()
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.14) : .smooth(duration: 0.22),
                   value: voice.desktop.selection != nil)
    }

    private var endButton: some View {
        Button { voice.call.end() } label: {
            Image(systemName: "phone.down.fill")
                .foregroundStyle(Theme.danger)
                .symbolEffect(.pulse, isActive: voice.call.state == .connecting)
                .frame(width: 42, height: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("End Codex Call")
        .accessibilityLabel(Text("End Codex Call"))
        .accessibilityValue(voice.call.state == .connecting ? Text("Connecting…") : Text("Connected"))
        .overlay(VoiceCardRegion(rightClicked: card.toggle))
    }

    private func callButton(_ symbol: String, title: String, highlighted: Bool, identifier: String,
                            highlight: Color = Theme.accent, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(highlighted ? highlight : Color(nsColor: SidebarPalette.text2))
                .frame(width: 24, height: 24)
                .background(highlighted ? highlight.opacity(0.12) : .clear, in: Circle())
                .frame(width: 30, height: Self.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(title)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier(identifier)
        .overlay(VoiceCardRegion())
    }

    private var button: some View {
        Button {
            voice.toggle()
        } label: {
            VoiceGlyph(voice: voice)
                .frame(width: 30, height: 30)
                // While it works on its own, how many things it works on, so nothing it does is a surprise.
                .overlay(alignment: .topTrailing) {
                    if voice.enabled, !voice.tasks.open.isEmpty {
                        Text(voice.tasks.open.count, format: .number)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(minWidth: 13, minHeight: 13)
                            .background(Circle().fill(Theme.accent))
                            .offset(x: 3, y: -1)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A footer button, as Settings beside it: never takes the keyboard focus, so no focus ring.
        .focusable(false)
        .focusEffectDisabled()
        .help(voice.enabled ? help : help + "\n" + String(localized: "Right-click to talk to Codex."))
        .overlay(VoiceCardRegion(rightClicked: card.toggle))
        // For VoiceOver and the keyboard, which have no right click here.
        .accessibilityAction(named: Text("Show Details")) { card.toggle() }
        .accessibilityLabel(Text("Voice Control"))
        .accessibilityIdentifier(VoiceControl.footerIdentifier)
        .accessibilityValue(Text(voice.enabled ? (voice.tasks.open.isEmpty ? "On" : "On, \(voice.tasks.open.count) tasks") : "Off"))
    }
}

/// The button's face, by what voice control is doing.
private struct VoiceGlyph: View {
    let voice: VoiceControl

    var body: some View {
        Group {
            if let outcome = voice.outcome, voice.status != .off {
                Image(systemName: outcome == .acted ? "checkmark.circle.fill" : "minus.circle")
                    .font(.system(size: SidebarMetrics.nameSize))
                    .foregroundStyle(outcome == .acted ? Theme.accent : Color(nsColor: SidebarPalette.text2))
                    .transition(.scale.combined(with: .opacity))
            } else {
                switch voice.status {
                case .off:
                    VoiceStartGlyph()
                        .fill(Color(nsColor: SidebarPalette.text), style: FillStyle(eoFill: true))
                        .frame(width: 22, height: 22)
                case .starting:
                    ProgressView().controlSize(.mini)
                case .listening, .speaking, .thinking:
                    VoiceMeterMic(status: voice.status, level: voice.level)
                case .failed:
                    Image(systemName: "mic.slash").font(.system(size: SidebarMetrics.nameSize)).foregroundStyle(Theme.danger)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: voice.outcome)
    }
}

/// The five rounded bars are cut out of the disc so they follow the sidebar material.
private struct VoiceStartGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(ellipseIn: rect)
        let unit = rect.width / 28
        for (i, height) in [6, 14, 10, 12, 6].enumerated() {
            let h = CGFloat(height) * unit
            let x = rect.midX + CGFloat(i - 2) * 3.5 * unit
            path.addRoundedRect(in: CGRect(x: x - unit, y: rect.midY - h / 2, width: 2 * unit, height: h),
                                cornerSize: CGSize(width: unit, height: unit))
        }
        return path
    }
}

/// The microphone while voice control is on: the same one in light blue, its capsule filled from the
/// bottom up as loud as the microphone hears, and empty in silence. While the model reads a phrase the
/// fill pulses on its own, so it is plain something is going on.
struct VoiceMeterMic: View {
    let status: VoiceControl.Status
    let level: Float
    @State private var pulsing = false
    private let size: CGFloat = 18
    /// Where the symbol's capsule is in that square, measured: only it is filled, never the stand.
    private let capsule = CGRect(x: 6.3, y: 1.6, width: 5.9, height: 10)

    private var fill: CGFloat {
        switch status {
        case .thinking: pulsing ? 0.9 : 0.3
        default: max(0, min(1, CGFloat(level)))
        }
    }

    var body: some View {
        let thinking = status == .thinking
        ZStack {
            Image(systemName: "mic")
                .foregroundStyle(Theme.accentLight)
            Image(systemName: "mic.fill")
                .foregroundStyle(Theme.accentLight)
                .frame(width: size, height: size)
                .mask(alignment: .topLeading) {
                    Rectangle()
                        .frame(width: capsule.width, height: capsule.height * fill)
                        .frame(height: capsule.height, alignment: .bottom)
                        .offset(x: capsule.minX, y: capsule.minY)
                }
        }
        .font(.system(size: SidebarMetrics.nameSize))
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.1), value: level)
        .animation(.easeOut(duration: 0.2), value: status)
        .onChange(of: thinking, initial: true) { _, thinking in
            if thinking {
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { pulsing = true }
            } else {
                withAnimation(.default) { pulsing = false }
            }
        }
    }
}
