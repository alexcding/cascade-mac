import AppKit

/// Settings → General → Notifications.
@MainActor enum NotificationSettings {
    static func section(_ model: SettingsViewModel, shell: ShellStore) -> FormSection {
        let sound = ChoiceButton<String>(label: String(localized: "Review sound"), identifier: "settings-review-sound", quiet: true) { [weak shell] in shell?.setReviewSound($0) }
        let play = GlyphButton("play.fill", size: 12, weight: .regular, side: 20, label: String(localized: "Preview Sound"), identifier: "settings-preview-sound") { [weak shell] in
            if let shell { shell.notifications.previewSound(shell.reviewSound) }
        }
        play.toolTip = String(localized: "Preview")
        play.contentTintColor = .secondaryLabelColor
        let notify = SwitchButton(label: String(localized: "Activity notifications"), identifier: "settings-activity-notify") { [weak shell] in shell?.setActivityNotify($0) }
        let enable = PressButton(String(localized: "Enable Notifications")) { [weak shell] in shell?.notifications.enable() }
        let permission = FormRow(String(localized: "Permission"), about: " ", [enable])
        let failures = [NSTextField.problem(), .problem()]
        let section = FormSection(String(localized: "Notifications"), rows: [
            FormRow(String(localized: "Review sound"), [sound, play]), FormRow(String(localized: "Activity notifications"), [notify]), permission] + failures)
        section.follow { [weak section] in
            let chosen = shell.reviewSound, notifications = shell.notifications
            var sounds = [(value: "system", title: String(localized: "Glass (default)")), (value: "off", title: String(localized: "None"))] + model.sounds.map { (value: $0.path, title: $0.name) }
            if !sounds.contains(where: { $0.value == chosen }) { sounds.append((chosen, URL(fileURLWithPath: chosen).deletingPathExtension().lastPathComponent)) }
            sound.show(sounds, selection: chosen)
            play.isEnabled = chosen != "off"
            notify.isOn = shell.activityNotify
            section?.hide(permission, notifications.permission == .authorized)
            permission.about = notifications.permission == .denied ? String(localized: "Allow Cascade in System Settings → Notifications.") : notifications.permission.label
            enable.isHidden = notifications.permission != .notDetermined
            enable.isEnabled = notifications.canEnable
            section?.say(failures[0], notifications.error)
            section?.say(failures[1], notifications.actionError)
        }
        return section
    }
}
