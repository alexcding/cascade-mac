import CoreImage.CIFilterBuiltins
import SwiftUI

/// `text` as a QR code. Always black on white with its quiet margin, whatever the theme: a camera reads it.
struct QRCode: View {
    private let image: CGImage?

    init(text: String) {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        // A pairing link is long: more correction makes its squares too small to read off a screen.
        filter.correctionLevel = "L"
        image = filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
    }

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .interpolation(.none).resizable().aspectRatio(contentMode: .fit)
                .padding(10).background(.white, in: .rect(cornerRadius: 8))
                .accessibilityElement()
        }
    }
}
