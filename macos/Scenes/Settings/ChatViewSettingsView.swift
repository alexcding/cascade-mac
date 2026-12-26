import SwiftUI

/// Whether chats are drawn by the shared chat view (`ChatTranscript`) or by their page alone, as they are until this is on.
struct ChatViewSettingsView: View {
    @AppStorage(ChatTranscript.settingKey) private var on = false

    var body: some View {
        if ChatTranscript.available {
            Section("Chat") {
                SettingsRow(title: String(localized: "New chat view"),
                            caption: String(localized: "Draws conversations natively, for smoother scrolling. You cannot edit, revert or fork from a message in it yet, and VoiceOver cannot read it. Applies to chats you open from now on.")) {
                    Toggle("New chat view", isOn: $on).labelsHidden().accessibilityIdentifier("settings-native-chat-view")
                }
            }
        }
    }
}
