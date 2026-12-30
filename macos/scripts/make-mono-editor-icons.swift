import AppKit
import CoreGraphics

// Makes a one-colour mark (black, in alpha) from each editor's app-icon tile, keeping only the logo itself, for `EditorIcon`,
// which draws it as a template image. Look at each one after a change: the rule per editor picks what is the mark.
//   swift macos/scripts/make-mono-editor-icons.swift macos/Resources/ProviderImages macos/Resources/ProviderImages
let source = CommandLine.arguments[1], out = CommandLine.arguments[2]
enum Rule { case saturation, light, dark, black, colourOrDark }
let rules: [String: Rule] = ["vscode": .saturation, "cursor": .light, "zed": .light, "windsurf": .dark,
                             "intellij": .black, "webstorm": .black, "android": .colourOrDark]
for (name, rule) in rules {
    let image = NSImage(contentsOfFile: "\(source)/\(name).png")!
    var rect = CGRect(x: 0, y: 0, width: 128, height: 128)
    let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)!
    let w = 128, h = 128
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    var alpha = [Double](repeating: 0, count: w * h)
    for i in 0..<(w * h) {
        let a = Double(px[i*4+3]) / 255
        guard a > 0.01 else { continue }
        let r = Double(px[i*4]) / 255 / a, g = Double(px[i*4+1]) / 255 / a, b = Double(px[i*4+2]) / 255 / a
        let mx = max(r, g, b), mn = min(r, g, b), lum = 0.2126*r + 0.7152*g + 0.0722*b
        let sat = mx > 0 ? (mx - mn) / mx : 0
        func ramp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(1, max(0, (v - lo) / (hi - lo))) }
        var v: Double
        switch rule {
        case .saturation: v = ramp(sat, 0.25, 0.6)
        case .light: v = ramp(lum, 0.18, 0.75)
        case .dark: v = ramp(1 - lum, 0.25, 0.7)
        case .black: v = ramp(1 - lum, 0.7, 0.9) * (1 - ramp(sat, 0.15, 0.35))
        case .colourOrDark: v = max(ramp(sat, 0.25, 0.6), ramp(1 - lum, 0.5, 0.8))
        }
        alpha[i] = v * a
    }
    // Crop to the mark, then centre it in a square with a little room.
    var minX = w, minY = h, maxX = 0, maxY = 0
    for y in 0..<h { for x in 0..<w where alpha[y*w+x] > 0.15 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) } }
    let side = Double(max(maxX - minX + 1, maxY - minY + 1)), size = 128
    let scale = Double(size) * 0.92 / side
    var outPx = [UInt8](repeating: 0, count: size * size * 4)
    for y in 0..<size { for x in 0..<size {
        let sx = Double(minX) + (Double(x) - (Double(size) - Double(maxX - minX + 1) * scale) / 2) / scale
        let sy = Double(minY) + (Double(y) - (Double(size) - Double(maxY - minY + 1) * scale) / 2) / scale
        let ix = Int(sx), iy = Int(sy)
        guard ix >= 0, iy >= 0, ix < w, iy < h else { continue }
        outPx[(y*size+x)*4+3] = UInt8(min(255, alpha[iy*w+ix] * 255))
    } }
    let outCtx = CGContext(data: &outPx, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let rep = NSBitmapImageRep(cgImage: outCtx.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name)-mono.png"))
    print(name, minX, minY, maxX, maxY)
}
