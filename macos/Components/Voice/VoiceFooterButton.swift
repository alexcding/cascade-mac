import AppKit
import SwiftUI

/// Voice control's switch, at the footer's end beside Settings. Off, a microphone. Starting, a
/// spinner. Listening, a level meter that moves with the microphone, so it is plain the app hears.
/// While the model reads a phrase, a pulsing ellipsis; then for a moment a check when something was
/// done, or a dash when nothing was. A failure is a crossed-out microphone whose tooltip says why;
/// what to say instead of a phrase nothing could be done for is said under the AI's pointer
/// (`FakeCursor.say`). The only window the button opens is the debug panel.
struct VoiceFooterButton: View {
    let voice: VoiceControl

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
            voice.toggle(showing: VoiceDebugPanel.shared.show)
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
        .contextMenu {
            Button("Show Debug Panel") { VoiceDebugPanel.shared.show(voice) }
        }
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
                    VoiceMeterMic(voice: voice)
                case .failed:
                    Image(systemName: "mic.slash").font(.system(size: 13)).foregroundStyle(Theme.danger)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: voice.outcome)
    }
}

/// The microphone, filled from the bottom up as loud as the microphone hears: it rises and falls
/// with the voice, never quite empty while listening. While the model reads a phrase the fill
/// pulses on its own, so it is plain something is going on.
private struct VoiceMeterMic: View {
    let voice: VoiceControl
    @State private var fill: CGFloat = 0
    @State private var pulsing = false
    private let size: CGFloat = 18

    var body: some View {
        let thinking = voice.status == .thinking
        ZStack {
            Image(systemName: "mic")
                .foregroundStyle(Theme.accent.opacity(0.45))
            Image(systemName: "mic.fill")
                .foregroundStyle(Theme.accent)
                .mask(alignment: .bottom) {
                    Rectangle().frame(height: size * (thinking ? (pulsing ? 0.9 : 0.3) : max(0.12, fill)))
                }
        }
        .font(.system(size: 14))
        .frame(width: size, height: size)
        .onChange(of: voice.level) { _, level in
            withAnimation(.easeOut(duration: 0.1)) { fill = CGFloat(level) }
        }
        .onChange(of: thinking, initial: true) { _, thinking in
            if thinking {
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { pulsing = true }
            } else {
                withAnimation(.default) { pulsing = false }
            }
        }
    }
}
