import SwiftUI

/// Voice control's part of Settings → General: what it needs, and how it works.
struct VoiceSettingsSection: View {
    @AppStorage(VoiceControl.fastKey) private var fast = true
    @AppStorage(FakeCursor.realPointerKey) private var realPointer = true

    var body: some View {
        Section("Voice control") {
            SettingsRow(title: String(localized: "Heard by GPT-6.3 Astra, through Codex"),
                        caption: String(localized: "Voice control needs the Codex CLI, signed in with ChatGPT, and a Codex that offers GPT-6.3 Astra. While the microphone button beside Settings is on, each phrase you say is recorded, checked by macOS to be a voice, and sent to Astra with what is on screen; one conversation stays open while it listens. Clicking the button also opens its debug panel.")) {
                EmptyView()
            }
            SettingsRow(title: String(localized: "Fast answers"),
                        caption: String(localized: "Asks Astra on Codex's fast tier: about half a second sooner each phrase, and it uses more of your ChatGPT plan's allowance.")) {
                Toggle("", isOn: $fast).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow(title: String(localized: "Move the real pointer"),
                        caption: String(localized: "Before each action your pointer glides to what is about to be clicked or typed into, with a caption under it, and is yours again where it stops. Off, the AI draws a pointer of its own and yours stays put.")) {
                Toggle("", isOn: $realPointer).labelsHidden().toggleStyle(.switch)
            }
        }
    }
}
