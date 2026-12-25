import SwiftUI

/// Settings → Voice: switching voice control, its key, and how it works.
/// Sections for the Settings window's grouped form.
struct VoiceSettingsSection: View {
    var registry: ShortcutRegistry = .shared
    @Environment(VoiceControl.self) private var voice
    @AppStorage(VoiceControl.liveKey) private var live = true
    @AppStorage(VoiceMacControl.key) private var otherApps = false
    @AppStorage(VoiceControl.buttonKey) private var showsButton = true
    @AppStorage(VoiceControl.fastKey) private var fast = true
    @AppStorage(VoiceControl.speakerKey) private var speakReplies = true
    @AppStorage(FakeCursor.realPointerKey) private var realPointer = true
    @AppStorage(VoicePictures.key) private var pictures = true
    @State private var rejection: String?

    private let command = ShellCommand.voiceControl

    var body: some View {
        Section("Voice control") {
            SettingsRow(title: String(localized: "Voice control"),
                        caption: live ? String(localized: "Stream your microphone to Codex for conversation and app actions until you hang up.")
                            : String(localized: "While on, the microphone is listened to all the time, and each phrase you say is sent to GPT-6.3 Astra with what is on screen.")) {
                Toggle("", isOn: Binding(get: { voice.enabled }, set: { voice.switchListening($0) }))
                    .labelsHidden().toggleStyle(.switch)
                    .accessibilityIdentifier(VoiceControl.settingsIdentifier)
            }
            SettingsRow(title: String(localized: "Live Voice Control"),
                        caption: String(localized: "Start a live call when you turn on voice. If pictures are enabled, share the display under the pointer when you ask about it.")) {
                Toggle("", isOn: $live).labelsHidden().toggleStyle(.switch)
                    .accessibilityIdentifier("settings-voice-live")
            }
            SettingsRow(title: String(localized: "Control other apps"),
                        caption: String(localized: "With Accessibility access, say “Desktop, click Save” or “Desktop, type hello” to control the front app during a live call.")) {
                Toggle("", isOn: $otherApps).labelsHidden().toggleStyle(.switch)
                    .accessibilityIdentifier(VoiceMacControl.identifier)
                    .onChange(of: otherApps) { _, enabled in
                        if enabled { _ = VoiceMacControl.trusted(prompt: true) }
                    }
            }
            .modifier(VoicePrivacyLinks(voice: voice))
            SettingsRow(title: String(localized: "Keyboard shortcut"),
                        caption: rejection ?? String(localized: "Turns voice control on or off from anywhere in the app. Click it, then press the new combination; Delete clears it.")) {
                HStack(spacing: 6) {
                    if registry.isCustom(command) {
                        Button("Restore Default", systemImage: "arrow.uturn.backward") { rejection = registry.reset(command) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help(command.defaultShortcut.map { String(localized: "Restore \($0.title)") } ?? String(localized: "Remove shortcut"))
                    }
                    ShortcutRecorder(shortcut: Binding(get: { registry.shortcut(for: command) },
                                                       set: { registry.assign($0, to: command) }),
                                     placeholder: String(localized: "None"),
                                     conflict: { registry.conflict($0, for: command) ?? ShortcutsSettingsView.presetConflict($0) },
                                     rejected: { rejection = $0 })
                        .accessibilityIdentifier("settings-voice-shortcut")
                }
            }
            SettingsRow(title: String(localized: "Show the voice button"),
                        caption: String(localized: "Beside Settings at the foot of the sidebar; right-click it to see what it heard and did. Hidden, it still shows while voice control is on, so you always see when the app listens.")) {
                Toggle("", isOn: $showsButton).labelsHidden().toggleStyle(.switch)
            }
        }
        Section("Model") {
            SettingsRow(title: String(localized: "Heard by GPT-6.3 Astra, through Codex"),
                        caption: String(localized: "Voice control needs the Codex CLI, signed in with ChatGPT, and a Codex that offers GPT-6.3 Astra. Each phrase is recorded, checked by macOS to be a voice, and only then sent; one conversation stays open while it listens.")) {
                EmptyView()
            }
            SettingsRow(title: String(localized: "Fast answers"),
                        caption: String(localized: "Asks Astra on Codex's fast tier: about half a second sooner each phrase, and it uses more of your ChatGPT plan's allowance.")) {
                Toggle("", isOn: $fast).labelsHidden().toggleStyle(.switch)
            }
        }
        Section("Terminal and chat") {
            SettingsRow(title: String(localized: "Send pictures when asked"),
                        caption: String(localized: "Links, pictures and choices in a terminal or chat are clicked by name. For anything else, Astra may ask for a picture of the terminals and chats on screen, sent to OpenAI with all they show. Off, none is sent.")) {
                Toggle("", isOn: $pictures).labelsHidden().toggleStyle(.switch)
                    .accessibilityIdentifier("settings-voice-pictures")
            }
        }
        Section("Pointer") {
            SettingsRow(title: String(localized: "Speak replies with ChatGPT Voice"),
                        caption: String(localized: "While voice control is on, Codex reads pointer replies aloud using your ChatGPT plan. Typed and dictated text stays silent.")) {
                Toggle("", isOn: $speakReplies).labelsHidden().toggleStyle(.switch)
                    .accessibilityIdentifier("settings-voice-speaker")
            }
            SettingsRow(title: String(localized: "Move the real pointer"),
                        caption: String(localized: "Before each action your pointer glides to what is about to be clicked or typed into, with a caption under it, and is yours again where it stops. Off, the AI draws a pointer of its own and yours stays put.")) {
                Toggle("", isOn: $realPointer).labelsHidden().toggleStyle(.switch)
            }
        }
    }
}
