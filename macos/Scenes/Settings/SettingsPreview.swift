import AppKit

/// The sample at the top of Terminal and Text Editor. It opens in the appearance the app is in,
/// so it shows what the surface shows now; the switch looks at the other appearance's theme
/// without changing a setting.
final class SettingsPreview: NSView {
    struct Sample {
        let text: NSAttributedString
        let background: NSColor
        var swatches: [NSColor] = []
    }
    /// Reads the models: what it reads is followed.
    private let sample: (_ dark: Bool) -> Sample
    private let face = PaintedView()
    private let text = NSTextField.row()
    private let swatches = NSStackView()
    private let looks = NSSegmentedControl(images: ["sun.max", "moon"].map { NSImage(systemSymbolName: $0, accessibilityDescription: nil)! }, trackingMode: .selectOne, target: nil, action: nil)
    private var chosen: Bool?
    private var observing: Observing?

    static func section(_ name: String, label: String, sample: @escaping (_ dark: Bool) -> Sample) -> FormSection {
        FormSection(String(localized: "Preview"), rows: [SettingsPreview(name, label: label, sample: sample)])
    }

    private init(_ name: String, label: String, sample: @escaping (_ dark: Bool) -> Sample) {
        self.sample = sample
        super.init(frame: .zero)
        text.setAccessibilityLabel(label)
        text.setAccessibilityIdentifier("settings-\(name)-preview")
        swatches.orientation = .horizontal
        swatches.spacing = 3
        swatches.setAccessibilityElement(false)
        looks.target = self
        looks.action = #selector(look)
        looks.toolTip = String(localized: "Preview the light or the dark theme")
        for (index, title) in [String(localized: "Light"), String(localized: "Dark")].enumerated() { looks.setToolTip(title, forSegment: index) }
        for element in [looks, looks.cell].compactMap({ $0 as? any NSAccessibilityProtocol }) {
            element.setAccessibilityLabel(String(localized: "Preview appearance"))
            element.setAccessibilityIdentifier("settings-\(name)-preview-appearance")
        }
        let stack = NSStackView(views: [text, swatches])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.detachesHiddenViews = true
        for (view, holder) in [(face as NSView, self as NSView), (stack, face), (looks, face)] { view.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(view) }
        NSLayoutConstraint.activate([
            face.leadingAnchor.constraint(equalTo: leadingAnchor), face.trailingAnchor.constraint(equalTo: trailingAnchor), face.topAnchor.constraint(equalTo: topAnchor), face.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: face.leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: face.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: face.topAnchor, constant: 12), stack.bottomAnchor.constraint(equalTo: face.bottomAnchor, constant: -12),
            looks.trailingAnchor.constraint(equalTo: face.trailingAnchor, constant: -8), looks.topAnchor.constraint(equalTo: face.topAnchor, constant: 8)])
        observing = Observing { [weak self] in self?.draw() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); draw() }
    @objc private func look() { chosen = looks.selectedSegment == 1; draw() }
    private func draw() {
        let dark = chosen ?? effectiveAppearance.isDark, shown = sample(dark)
        looks.selectedSegment = dark ? 1 : 0
        face.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        face.color = shown.background
        text.attributedStringValue = shown.text
        swatches.isHidden = shown.swatches.isEmpty
        swatches.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for color in shown.swatches {
            let swatch = PaintedView(color)
            swatch.radius = 3
            NSLayoutConstraint.activate([swatch.widthAnchor.constraint(equalToConstant: 16), swatch.heightAnchor.constraint(equalToConstant: 10)])
            swatches.addArrangedSubview(swatch)
        }
    }

    /// Lines of coloured pieces, in a font.
    static func text<Ink>(_ lines: [[(String, Ink)]], font: NSFont, color: (Ink) -> NSColor) -> NSAttributedString {
        let result = NSMutableAttributedString(), paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = font.pointSize * 0.2
        for (index, line) in lines.enumerated() {
            for (words, ink) in line { result.append(NSAttributedString(string: words, attributes: [.foregroundColor: color(ink)])) }
            if index < lines.count - 1 { result.append(NSAttributedString(string: "\n")) }
        }
        result.addAttributes([.font: font, .paragraphStyle: paragraph], range: NSRange(location: 0, length: result.length))
        return result
    }
}

extension CodeFont {
    /// The font a settings sample is drawn in.
    func sampleFont(_ weight: NSFont.Weight = .regular) -> NSFont {
        let system = NSFont.monospacedSystemFont(ofSize: CGFloat(size), weight: weight)
        guard !family.isEmpty else { return system }
        // AppKit's own scale of weights, in which 5 is regular.
        let step = weight >= .bold ? 9 : weight >= .semibold ? 8 : weight >= .medium ? 6 : 5
        return NSFontManager.shared.font(withFamily: family, traits: [], weight: step, size: CGFloat(size)) ?? NSFont(name: family, size: CGFloat(size)) ?? system
    }
}
