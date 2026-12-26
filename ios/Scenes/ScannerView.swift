import AVFoundation
import SwiftUI
import VisionKit

/// The camera, until it reads a Mac's pairing code.
struct ScannerView: View {
    let found: (PairingLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false
    /// Whether the person allows the camera; nil until they are asked.
    @State private var allowed: Bool?

    static var supported: Bool { DataScannerViewController.isSupported }

    var body: some View {
        NavigationStack {
            Group {
                if allowed == nil {
                    Color.clear
                } else if failed || !DataScannerViewController.isAvailable {
                    ContentUnavailableView("The camera isn’t available", systemImage: "camera",
                                           description: Text("Allow the camera for Cascade in the Settings app, or type the code your Mac shows."))
                } else {
                    Scanner(found: { found($0); dismiss() }, failed: { failed = true }).ignoresSafeArea(edges: .bottom)
                }
            }
            .task { allowed = await AVCaptureDevice.requestAccess(for: .video) }
            .navigationTitle("Scan the Mac’s QR Code").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: (PairingLink) -> Void
    let failed: () -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .accurate, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() } catch { Task { failed() } }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) { scanner.stopScanning() }
    func makeCoordinator() -> Coordinator { Coordinator(found: found, failed: failed) }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private var found: ((PairingLink) -> Void)?
        private let failed: () -> Void
        init(found: @escaping (PairingLink) -> Void, failed: @escaping () -> Void) { self.found = found; self.failed = failed }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            failed()
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in added {
                guard let link = code.payloadStringValue.flatMap(PairingLink.init), let found else { continue }
                self.found = nil
                scanner.stopScanning()
                found(link)
            }
        }
    }
}
