import AppKit

/// The Rename prompt's name field with Generate beside it: Generate asks the session's agent CLI
/// for a name from what the session is about now and puts it in the field, selected, for the
/// person to keep, edit or cancel. Nothing is saved until Rename is pressed.
@MainActor final class SessionNameGenerator: NSObject {
    let view: NSView
    private let field: NSTextField
    private let button: NSButton
    private let spinner = NSProgressIndicator()
    private let note = NSTextField(labelWithString: "")
    private let suggest: () async throws -> String
    private var task: Task<Void, Never>?

    init(field: NSTextField, suggest: @escaping () async throws -> String) {
        self.field = field
        self.suggest = suggest
        button = NSButton(title: String(localized: "Generate"), target: nil, action: nil)
        let stack = NSStackView()
        view = stack
        super.init()

        button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.target = self
        button.action = #selector(generate)
        button.toolTip = String(localized: "Name the task from its conversation, branch and changes, written by its agent")
        button.setAccessibilityIdentifier("rename-session-generate")

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byTruncatingTail
        note.isHidden = true
        note.setAccessibilityIdentifier("rename-session-generate-note")

        let row = NSStackView(views: [field, spinner, button])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 270).isActive = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.addArrangedSubview(row)
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
        stack.frame = NSRect(x: 0, y: 0, width: 390, height: 44)
    }

    /// The prompt was answered: a name still on its way is not wanted.
    func cancel() {
        task?.cancel()
        task = nil
    }

    @objc private func generate() {
        guard task == nil else { return }
        button.isEnabled = false
        spinner.startAnimation(nil)
        show(String(localized: "Asking the agent for a name…"))
        let asked = field.stringValue
        task = Task { [weak self] in
            guard let self else { return }
            let outcome: Result<String, Error>
            do { outcome = .success(try await suggest()) } catch { outcome = .failure(error) }
            guard !Task.isCancelled else { return }
            task = nil
            button.isEnabled = true
            spinner.stopAnimation(nil)
            switch outcome {
            case .success(let name) where field.stringValue != asked:
                // Typed over while the agent thought: what was typed stays, the name is offered.
                show(String(localized: "Suggested: \(name)"))
            case .success(let name):
                field.stringValue = name
                show(nil)
                field.window?.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            case .failure(let error):
                show(error.localizedDescription)
            }
        }
    }

    private func show(_ text: String?) {
        note.stringValue = text ?? ""
        note.toolTip = text
        note.isHidden = text == nil
    }
}
