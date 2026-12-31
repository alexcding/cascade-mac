import AppKit

/// Settings → Test Runners (`TestRunnerSettingsViewModel`): where Run Tests runs, and the Macs it can.
@MainActor enum TestRunnerSettings {
    static func sections(_ model: TestRunnerSettingsViewModel) -> [FormSection] {
        [local(model), runners(model), pairing(model)]
    }

    private static func local(_ model: TestRunnerSettingsViewModel) -> FormSection {
        let picker = ChoiceButton<String>(label: String(localized: "Default runner"), identifier: "test-runner-default", quiet: true) { model.selection = $0 }
        let link = PressButton(String(localized: "Download Mac Build Tools")) {
            NSWorkspace.shared.open(URL(string: "https://github.com/alexcding/mac-test-relay/releases/latest")!)
        }
        let section = FormSection(rows: [
            FormRow(String(localized: "Default runner"), about: String(localized: "Run Tests in the workspace build menu uses this runner. A remote runner receives a snapshot of your project."), [picker]),
            FormRow(String(localized: "Mac Build Tools"), about: String(localized: "Install on both Macs for remote tests. The current public release is called TestRelay."), [link])
        ])
        section.follow {
            picker.show([("", String(localized: "This Mac"))] + model.aliases.map { ($0, $0) }, selection: model.selection)
            picker.isEnabled = !model.busy
        }
        return section
    }

    private static func runners(_ model: TestRunnerSettingsViewModel) -> FormSection {
        let find = PressButton(String(localized: "Find Runners")) { Task { await model.discover() } }
        let search = FormRow(String(localized: "Nearby and saved Macs"), about: String(localized: "Enable Remote Access on the runner, then search on the same network."), [find])
        let none = NSTextField.note(String(localized: "No runners found."))
        let section = FormSection(String(localized: "Network runners"), rows: [search])
        let rows = LiveRows<TestRunnerDiscovery.Host> { [weak section] host in
            guard let alias = host.alias else {
                return LiveRow(view: FormRow(host.address, [NSTextField.note(String(localized: "Unpaired"))])) { _ in }
            }
            let forget = PressButton(String(localized: "Forget…")) { confirmForgetting(alias, model, in: section?.window) }
            let row = FormRow(alias, about: " ", [forget])
            return LiveRow(view: row) { host in
                row.about = "\(host.address) · " + (host.nearby ? String(localized: "Nearby") : String(localized: "Saved"))
            }
        }
        section.follow { [weak section] in
            find.isEnabled = !model.busy
            section?.set([search] + (model.searched && model.hosts.isEmpty ? [none] : []) + rows.views(model.hosts))
        }
        return section
    }

    private static func pairing(_ model: TestRunnerSettingsViewModel) -> FormSection {
        let name = NSTextField(), invitation = NSSecureTextField(), status = NSTextField.note()
        name.placeholderString = String(localized: "e.g. mini")
        invitation.placeholderString = String(localized: "Paste private invitation")
        let pair = PressButton(String(localized: "Pair")) {
            Task {
                // An invitation works once, so it is not kept whatever comes of it.
                let secret = invitation.stringValue
                if TestRunnerDiscovery.validAlias(name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) { invitation.stringValue = "" }
                if await model.pair(name: name.stringValue, invitation: secret) { name.stringValue = "" }
            }
        }
        let section = FormSection(String(localized: "Pair a Mac"), footer: NSTextField.note(String(localized: "On the other Mac, open Test Runner → Remote Access → Paired Macs → New invitation.")), rows: [
            FormRow(String(localized: "Runner name"), [name], wide: true),
            FormRow(String(localized: "Invitation"), [invitation], wide: true),
            NSStackView.bar([status], [pair])
        ])
        section.follow {
            status.stringValue = model.status
            pair.isEnabled = !model.busy
        }
        return section
    }

    private static func confirmForgetting(_ alias: String, _ model: TestRunnerSettingsViewModel, in window: NSWindow?) {
        guard !model.busy, let window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Forget \(alias)?")
        alert.informativeText = String(localized: "You’ll need a new invitation to reconnect. Revoke access on the other Mac separately.")
        alert.addButton(withTitle: String(localized: "Forget"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { Task { await model.forget(alias) } }
        }
    }
}
