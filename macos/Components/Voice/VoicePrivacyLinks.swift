import AVFoundation
import SwiftUI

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

struct VoicePrivacyLinks: ViewModifier {
    let voice: VoiceControl
    @AppStorage(VoiceMacControl.key) private var otherApps = false
    @AppStorage(VoicePictures.key) private var pictures = true
    @State private var panes: [VoicePrivacyPane] = []

    private func refresh() {
        panes = VoicePrivacyPane.missing(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio),
            otherApps: otherApps, trusted: VoiceMacControl.trusted(),
            needsDisplay: pictures && !voice.desktop.choosing && voice.desktop.selection == nil,
            screenAccess: CGPreflightScreenCaptureAccess())
    }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: refresh)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
            .onChange(of: otherApps) { refresh() }
            .onChange(of: pictures) { refresh() }
            .onChange(of: voice.desktop.choosing) { refresh() }
            .onChange(of: voice.desktop.selection) { refresh() }
            .onChange(of: voice.permissionHelp) { refresh() }

        if !panes.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Open Privacy Settings").font(.caption).foregroundStyle(.secondary)
                ForEach(panes, id: \.self) { pane in
                    Button { NSWorkspace.shared.open(pane.url) } label: {
                        Label(pane.title, systemImage: "arrow.up.right.square")
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier(pane.identifier)
                }
            }
        }
    }
}
