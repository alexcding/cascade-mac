import AppKit
import AVFoundation

/// These buttons only open a pane. Permission changes stay in System Settings.
enum VoicePrivacyPane: String, CaseIterable {
    case microphone, accessibility, screen

    var url: URL {
        switch self {
        case .microphone: NativeMicrophoneAccessService.privacyPane
        case .accessibility: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .screen: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        }
    }

    var title: String {
        switch self {
        case .microphone: String(localized: "Microphone")
        case .accessibility: String(localized: "Accessibility")
        case .screen: String(localized: "Screen Recording (optional)")
        }
    }

    var identifier: String { "voice-privacy-" + rawValue }

    static func missing(microphone: AVAuthorizationStatus, otherApps: Bool, trusted: @autoclosure () -> Bool,
                        needsDisplay: Bool, screenAccess: @autoclosure () -> Bool) -> [Self] {
        var panes: [Self] = []
        // First use has a system prompt. Restrictions imposed by policy cannot be changed here.
        if microphone == .denied { panes.append(.microphone) }
        if otherApps && !trusted() { panes.append(.accessibility) }
        if needsDisplay && !screenAccess() { panes.append(.screen) }
        return panes
    }
}

extension VoicePrivacyPane {
    /// What is missing now, for what is switched on.
    @MainActor static func missing(for voice: VoiceControl) -> [Self] {
        let choosing = voice.desktop.choosing, selection = voice.desktop.selection
        // Asked again each time help is.
        _ = voice.permissionHelp
        return missing(microphone: AVCaptureDevice.authorizationStatus(for: .audio), otherApps: UserDefaults.standard.bool(forKey: VoiceMacControl.key),
                       trusted: VoiceMacControl.trusted(), needsDisplay: PreferenceSwitch.isOn(VoicePictures.key, standard: true) && !choosing && selection == nil,
                       screenAccess: CGPreflightScreenCaptureAccess())
    }
}

/// A link to each pane of System Settings where something voice control needs is refused.
final class VoicePrivacyList: NSStackView {
    private let links = VoicePrivacyPane.allCases.map { ($0, LinkButton($0.title, symbol: "arrow.up.right.square", to: $0.url, identifier: $0.identifier)) }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        detachesHiddenViews = true
        addArrangedSubview(NSTextField.caption(String(localized: "Open Privacy Settings"), color: .secondaryLabelColor))
        links.forEach { addArrangedSubview($1) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Whether there is anything to link to.
    @discardableResult func refresh(_ voice: VoiceControl) -> Bool {
        let panes = VoicePrivacyPane.missing(for: voice)
        for (pane, link) in links { link.isHidden = !panes.contains(pane) }
        return !panes.isEmpty
    }
}
