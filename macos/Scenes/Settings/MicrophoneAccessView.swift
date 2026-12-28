import AppKit

/// Settings → General → Microphone.
@MainActor enum MicrophoneSettings {
    static func section(_ model: MicrophoneAccessViewModel) -> FormSection {
        let spinner = NSProgressIndicator.small(), tag = StatusTag(identifier: "settings-microphone-pill")
        let allow = PressButton(String(localized: "Allow Microphone")) { [weak model] in model?.requestAccess() }.named("settings-microphone-request")
        let open = PressButton(String(localized: "Open Privacy Settings")) { [weak model] in model?.openSystemSettings() }.named("settings-microphone-open")
        let status = NSTextField.caption().named("settings-microphone-status")
        let section = FormSection(String(localized: "Microphone"), rows: [
            FormRow(String(localized: "Microphone access"), about: String(localized: "Voice input in terminal sessions and agents runs under Cascade's permission."), [spinner, allow, open, tag]), status])
        section.follow { [weak section] in
            spinner.turn(model.loading || model.requesting)
            allow.isHidden = !model.canRequest
            open.isHidden = model.canRequest || !model.canOpenSystemSettings
            tag.isHidden = model.canRequest || model.canOpenSystemSettings || model.status == nil
            if let status = model.status { tag.show(words(status), tone: status == .authorized ? .success : .neutral) }
            // The pill already says "Allowed"; the explanatory line is only for states that need action.
            section?.say(status, model.authorized ? nil : model.statusText)
        }
        return section
    }
    private static func words(_ status: MicrophoneAccessStatus) -> String {
        switch status {
        case .authorized: String(localized: "Allowed")
        case .denied: String(localized: "Denied")
        case .restricted: String(localized: "Restricted")
        case .notDetermined: String(localized: "Not requested")
        }
    }
}
