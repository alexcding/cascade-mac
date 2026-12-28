import AppKit

/// Settings → General → Startup. Development builds cannot register a login item, so the group is hidden rather than shown
/// disabled with an explanation, unless a stale registration still needs to be removable.
@MainActor enum LoginItemSettings {
    static func section(_ model: LoginItemViewModel) -> FormSection {
        let launch = SwitchButton(label: String(localized: "Launch at login"), identifier: "settings-launch-at-login") { [weak model] in model?.setEnabled($0) }
        let status = NSTextField.row(color: Theme.palette.textSecondary.nsColor).named("settings-login-item-status")
        let spinner = NSProgressIndicator.small(), changing = NSStackView.bar([spinner, NSTextField.line(String(localized: "Updating login item…"))])
        let reason = NSTextField.caption(), problem = NSTextField.problem()
        let open = PressButton(String(localized: "Open Login Items Settings")) { [weak model] in model?.openSystemSettings() }, approval = NSStackView.bar([open])
        let section = FormSection(String(localized: "Startup"), rows: [FormRow(String(localized: "Launch at login"), [launch]), status, changing, reason, approval, problem])
        section.follow { [weak section] in
            let state = model.state
            section?.isHidden = state.map { $0.registrationUnavailableReason != nil && !$0.registered } ?? false
            launch.isOn = model.registered
            launch.isEnabled = model.canToggle
            section?.say(status, model.statusText)
            section?.hide(changing, !model.changing)
            spinner.turn(model.changing)
            section?.say(reason, state?.registrationUnavailableReason)
            section?.hide(approval, !model.needsApproval)
            open.isEnabled = model.canOpenSystemSettings
            section?.say(problem, model.error)
        }
        return section
    }
}
