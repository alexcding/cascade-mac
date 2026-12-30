import AppKit

/// Settings → Notifications: what is told on this Mac, its sound, the Dock's badge, and the paired devices told too.
@MainActor enum NotificationSettings {
    static func sections(_ model: SettingsViewModel, shell: ShellStore) -> [FormSection] {
        [kinds(model, shell: shell), dock(shell), devices(model.remote), .problem({ shell.settingsError })]
    }

    private static func kinds(_ model: SettingsViewModel, shell: ShellStore) -> FormSection {
        func toggle(_ kind: NotificationKinds.Kind, _ title: String, about: String) -> (row: FormRow, read: () -> Void) {
            let button = SwitchButton(label: title, identifier: "settings-notify-\(kind.rawValue)") { [weak shell] in shell?.setNotify(kind, $0) }
            return (FormRow(title, about: about, [button]), { button.isOn = shell.notifyKinds[kind] })
        }
        let done = toggle(.agentDone, String(localized: "Agent finished"), about: String(localized: "A session’s agent ended its turn while you were elsewhere."))
        let asks = toggle(.agentAsks, String(localized: "Agent needs input"), about: String(localized: "A session’s agent waits for an approval or an answer."))
        let reviews = toggle(.reviews, String(localized: "Review requested"), about: String(localized: "Someone asked for your review on a pull request."))
        let sound = ChoiceButton<String>(label: String(localized: "Review sound"), identifier: "settings-review-sound", quiet: true) { [weak shell] in shell?.setReviewSound($0) }
        let play = GlyphButton("play.fill", size: 12, weight: .regular, side: 20, label: String(localized: "Preview Sound"), identifier: "settings-preview-sound") { [weak shell] in
            if let shell { shell.notifications.previewSound(shell.reviewSound) }
        }
        play.toolTip = String(localized: "Preview")
        play.contentTintColor = .secondaryLabelColor
        let soundRow = FormRow(String(localized: "Review sound"), [sound, play])
        let notify = SwitchButton(label: String(localized: "Activity notifications"), identifier: "settings-activity-notify") { [weak shell] in shell?.setActivityNotify($0) }
        let activity = FormRow(String(localized: "Activity notifications"), about: String(localized: "Pull requests opened, merged or closed, Jira moves and automations."), [notify])
        let enable = PressButton(String(localized: "Enable Notifications")) { [weak shell] in shell?.notifications.enable() }
        let permission = FormRow(String(localized: "Permission"), about: " ", [enable])
        let failures = [NSTextField.problem(), .problem()]
        let section = FormSection(String(localized: "Notify me when"), rows: [done.row, asks.row, reviews.row, soundRow, activity, permission] + failures)
        section.follow { [weak section] in
            let chosen = shell.reviewSound, notifications = shell.notifications
            for read in [done.read, asks.read, reviews.read] { read() }
            var sounds = [(value: "system", title: String(localized: "Glass (default)")), (value: "off", title: String(localized: "None"))] + model.sounds.map { (value: $0.path, title: $0.name) }
            if !sounds.contains(where: { $0.value == chosen }) { sounds.append((chosen, URL(fileURLWithPath: chosen).deletingPathExtension().lastPathComponent)) }
            sound.show(sounds, selection: chosen)
            play.isEnabled = chosen != "off"
            section?.hide(soundRow, !shell.notifyKinds.reviews)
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

    private static func dock(_ shell: ShellStore) -> FormSection {
        let title = String(localized: "Badge app icon")
        let badge = SwitchButton(label: title, identifier: "settings-notify-dockBadge") { [weak shell] in shell?.setNotify(.dockBadge, $0) }
        let section = FormSection(String(localized: "Dock"), rows: [
            FormRow(title, about: String(localized: "A red count of the sessions that finished unseen or wait for input."), [badge])])
        section.follow { badge.isOn = shell.notifyKinds.dockBadge }
        return section
    }

    /// Each paired device, with whether it is pushed what an agent does: the switch the device has in its own Settings, from here.
    private static func devices(_ model: RemoteSettingsViewModel) -> FormSection {
        let rows = LiveRows<RemoteClient> { client in
            let push = SwitchButton(label: String(localized: "Push notifications"), identifier: "settings-notify-device-\(client.id)") { _ in }
            push.turned = { [weak model, weak push] on in
                guard let model, let client = model.clients.first(where: { $0.id == client.id }) else { return }
                Task { await model.setNotified(client, on); push?.isOn = model.clients.first { $0.id == client.id }?.notified == true }
            }
            let row = FormRow("", about: " ", [push])
            return LiveRow(view: row) { [weak row, weak push, weak model] client in
                row?.title.stringValue = client.label
                row?.about = client.notified == true ? String(localized: "Told when an agent finishes or needs input, as chosen above.")
                    : String(localized: "Not told.")
                push?.isOn = client.notified == true
                push?.isEnabled = model?.notifying.contains(client.id) != true
            }
        }
        let footer = NSTextField.note(String(localized: "The device must allow notifications in its own Settings too. Either switch turns them on or off."),
                                      font: .preferredFont(forTextStyle: .subheadline), color: .secondaryLabelColor)
        let section = FormSection(String(localized: "Paired devices"), footer: footer)
        section.follow { [weak section] in
            section?.set(rows.views(model.clients))
            section?.isHidden = model.clients.isEmpty
        }
        return section
    }
}
