import AppKit

/// Settings → Voice: switching voice control, its key, and how it works.
@MainActor enum VoiceSettings {
    static func sections(_ voice: VoiceControl, registry: ShortcutRegistry = .shared) -> [FormSection] {
        func option(_ title: String, _ about: String, _ key: String, on standard: Bool = true, identifier: String? = nil, turned: @escaping (Bool) -> Void = { _ in }) -> (row: FormRow, read: () -> Void) {
            let control = PreferenceSwitch.make(key, standard: standard, label: title, identifier: identifier, turned: turned)
            return (FormRow(title, about: about, [control]), { control.isOn = PreferenceSwitch.isOn(key, standard: standard) })
        }
        let title = String(localized: "Voice control")
        let on = SwitchButton(label: title, identifier: VoiceControl.settingsIdentifier, turned: { _ in })
        on.turned = { [weak voice, weak on] in
            voice?.switchListening($0)
            if let voice { on?.isOn = voice.enabled }
        }
        let first = FormRow(title, about: " ", [on])
        let live = option(String(localized: "Live Voice Control"),
                          String(localized: "Start a live call when you turn on voice. If pictures are enabled, share the display under the pointer when you ask about it."),
                          VoiceControl.liveKey, identifier: "settings-voice-live")
        let others = option(String(localized: "Control other apps"),
                            String(localized: "With Accessibility access, say “Desktop, click Save” or “Desktop, type hello” to control the front app during a live call."),
                            VoiceMacControl.key, on: false, identifier: VoiceMacControl.identifier) { if $0 { _ = VoiceMacControl.trusted(prompt: true) } }
        let button = option(String(localized: "Show the voice button"),
                            String(localized: "Beside Settings at the foot of the sidebar. Hidden, it still shows while voice control is on, so you always see when the app listens."),
                            VoiceControl.buttonKey)
        let links = VoicePrivacyList()
        let section = FormSection(String(localized: "Voice control"), rows: [first, live.row, others.row, links])
        let hint = String(localized: "Turns voice control on or off from anywhere in the app. Click it, then press the new combination; Delete clears it.")
        weak var said: FormRow?
        let keys = ShortcutsSettings.controls(.voiceControl, registry: registry, identifier: "settings-voice-shortcut", in: section) { said?.about = $0 ?? hint }
        said = section.add(FormRow(String(localized: "Keyboard shortcut"), about: hint, keys))
        section.add(button.row)

        let fast = option(String(localized: "Fast answers"),
                          String(localized: "Asks Astra on Codex's fast tier: about half a second sooner each phrase, and it uses more of your ChatGPT plan's allowance."), VoiceControl.fastKey)
        let model = FormSection(String(localized: "Model"), rows: [
            FormRow(String(localized: "Heard by GPT-6.3 Astra, through Codex"),
                    about: String(localized: "Voice control needs the Codex CLI, signed in with ChatGPT, and a Codex that offers GPT-6.3 Astra. Each phrase is recorded, checked by macOS to be a voice, and only then sent; one conversation stays open while it listens.")),
            fast.row])
        let pictures = option(String(localized: "Send pictures when asked"),
                              String(localized: "Links, pictures and choices in a terminal or chat are clicked by name. For anything else, Astra may ask for a picture of the terminals and chats on screen, sent to OpenAI with all they show. Off, none is sent."),
                              VoicePictures.key, identifier: "settings-voice-pictures")
        let speak = option(String(localized: "Speak replies with ChatGPT Voice"),
                           String(localized: "While voice control is on, Codex reads pointer replies aloud using your ChatGPT plan. Typed and dictated text stays silent."),
                           VoiceControl.speakerKey, identifier: "settings-voice-speaker")
        let pointer = option(String(localized: "Move the real pointer"),
                             String(localized: "Before each action your pointer glides to what is about to be clicked or typed into, with a caption under it, and is yours again where it stops. Off, the AI draws a pointer of its own and yours stays put."),
                             FakeCursor.realPointerKey)

        let read = { [weak section, weak voice] in
            guard let voice else { return }
            on.isOn = voice.enabled
            first.about = PreferenceSwitch.isOn(VoiceControl.liveKey, standard: true) ? String(localized: "Stream your microphone to Codex for conversation and app actions until you hang up.")
                : String(localized: "While on, the microphone is listened to all the time, and each phrase you say is sent to GPT-6.3 Astra with what is on screen.")
            [live, others, button, fast, pictures, speak, pointer].forEach { $0.read() }
            section?.hide(links, !links.refresh(voice))
        }
        section.follow(read)
        section.hear(UserDefaults.didChangeNotification, read)
        section.hear(NSApplication.didBecomeActiveNotification, read)
        return [section, model, FormSection(String(localized: "Terminal and chat"), rows: [pictures.row]), FormSection(String(localized: "Pointer"), rows: [speak.row, pointer.row])]
    }
}
