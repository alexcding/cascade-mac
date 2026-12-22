import AppKit
import SwiftUI

/// Voice control's switch, at the footer's end beside Settings. Off, a hollow grey microphone.
/// Starting, a spinner. Listening, the same one with its capsule filled; while someone talks its capsule is
/// a level meter, so it is plain the app hears, and it pulses while the model reads a phrase. Then for a
/// moment a check when something was done, or a dash when nothing was. A failure is a crossed-out
/// microphone whose tooltip says why;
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
            else { String(localized: "Voice control is on (\(agent)). Say what to show or do.") }
        case .failed(let reason): reason
        }
    }

    @AppStorage(VoiceControl.buttonKey) private var showsButton = true

    var body: some View {
        // Hidden in Settings, it still shows while voice control is on: listening is never unseen.
        if showsButton || voice.enabled { button }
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
        .help(help)
        .overlay(VoiceCardRegion(rightClicked: card.toggle))
        // For VoiceOver and the keyboard, which have no right click here.
        .accessibilityAction(named: Text("Show Details")) { card.toggle() }
        .accessibilityLabel(Text("Voice Control"))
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
                    .font(.system(size: 14))
                    .foregroundStyle(outcome == .acted ? Theme.accent : Color(nsColor: SidebarPalette.text2))
                    .transition(.scale.combined(with: .opacity))
            } else {
                switch voice.status {
                case .off:
                    Image(systemName: "mic").font(.system(size: 13)).foregroundStyle(Color(nsColor: SidebarPalette.text2))
                case .starting:
                    ProgressView().controlSize(.mini)
                case .listening, .speaking, .thinking:
                    VoiceMeterMic(status: voice.status, level: voice.level)
                case .failed:
                    Image(systemName: "mic.slash").font(.system(size: 13)).foregroundStyle(Theme.danger)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: voice.outcome)
    }
}

/// The microphone while voice control is on: the same one as when it is off, its capsule full; while someone
/// talks the capsule fills from the bottom up as loud as the microphone hears, never quite empty. While the model reads a phrase the
/// fill pulses on its own, so it is plain something is going on.
struct VoiceMeterMic: View {
    let status: VoiceControl.Status
    let level: Float
    @State private var pulsing = false
    private let size: CGFloat = 18
    /// Where the symbol's capsule is in that square, measured: only it is filled, never the stand.
    private let capsule = CGRect(x: 6.2, y: 1.9, width: 5.6, height: 9.3)

    private var fill: CGFloat {
        switch status {
        case .speaking: max(0.12, min(1, CGFloat(level)))
        case .thinking: pulsing ? 0.9 : 0.3
        default: 1
        }
    }

    var body: some View {
        let thinking = status == .thinking
        ZStack {
            Image(systemName: "mic")
                .foregroundStyle(Color(nsColor: SidebarPalette.text2))
            Image(systemName: "mic.fill")
                .foregroundStyle(Color(nsColor: SidebarPalette.text2))
                .frame(width: size, height: size)
                .mask(alignment: .topLeading) {
                    Rectangle()
                        .frame(width: capsule.width, height: capsule.height * fill)
                        .frame(height: capsule.height, alignment: .bottom)
                        .offset(x: capsule.minX, y: capsule.minY)
                }
        }
        .font(.system(size: 13))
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
