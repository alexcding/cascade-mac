import SwiftUI

/// Voice control's own items in the View menu, under its switch (`ShellCommand.voiceControl`). They are the
/// person's alone, so they are no commands: voice and `cascade-control` are never offered them.
struct VoiceMenuItems: View {
    let voice: VoiceControl

    var body: some View {
        Button("Talk to Codex") { voice.startCall() }
            .disabled(voice.enabled || voice.call.active)
        Button("Stop All Voice Tasks") { voice.stopAllTasks() }
            .disabled(voice.tasks.open.isEmpty)
    }
}
