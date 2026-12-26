import AppKit
// cmp ref.png mine.png out.png [y0 y1 in pt]: side by side + difference, and the ink rows of each
let a = CommandLine.arguments
func load(_ p: String) -> (Int, Int, [UInt8]) {
    let i = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: p)))!.cgImage!
    var d = [UInt8](repeating: 0, count: i.width * i.height * 4)
    let c = CGContext(data: &d, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: i.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height)); return (i.width, i.height, d)
}
let (w1, h1, r) = load(a[1]), (w2, h2, m) = load(a[2]); let w = min(w1, w2), h = min(h1, h2)
print("sizes", w1, h1, w2, h2)
func at(_ d: [UInt8], _ W: Int, _ x: Int, _ y: Int) -> (Int, Int, Int) { let i = (y * W + x) * 4; return (Int(d[i]), Int(d[i+1]), Int(d[i+2])) }
func dist(_ p: (Int, Int, Int), _ q: (Int, Int, Int)) -> Int { max(abs(p.0 - q.0), abs(p.1 - q.1), abs(p.2 - q.2)) }
func bands(_ d: [UInt8], _ W: Int) -> [(Double, Double, Double, Double)] {
    let bg = at(d, W, 4, h / 2); var out: [(Double, Double, Double, Double)] = [], s = -1, lo = w, hi = 0
    for y in 0...h { var ink = false; if y < h { for x in 0..<w where dist(at(d, W, x, y), bg) > 24 { ink = true; lo = min(lo, x); hi = max(hi, x) } }
        if ink { if s < 0 { s = y } } else if s >= 0 { out.append((Double(s) / 2, Double(y) / 2, Double(lo) / 2, Double(hi + 1) / 2)); s = -1; lo = w; hi = 0 } }
    return out }
let y0 = a.count > 5 ? Int(Double(a[4])! * 2) : 0, y1 = a.count > 5 ? min(h, Int(Double(a[5])! * 2)) : h
let A = bands(r, w1), B = bands(m, w2)
func f(_ b: (Double, Double, Double, Double)) -> String { String(format: "y %6.1f-%6.1f x %5.1f-%5.1f", b.0, b.1, b.2, b.3) }
var used = Set<Int>()
for p in A { let c = B.indices.filter { !used.contains($0) && abs(B[$0].0 - p.0) < 9 }.min { abs(B[$0].0 - p.0) + abs(B[$0].2 - p.2) / 4 < abs(B[$1].0 - p.0) + abs(B[$1].2 - p.2) / 4 }
  if let c { used.insert(c); let q = B[c]; print(f(p), " | ", f(q), String(format: "  dy %+.1f %+.1f  dx %+.1f %+.1f", q.0 - p.0, q.1 - p.1, q.2 - p.2, q.3 - p.3)) } else { print(f(p), " |  -") } }
for i in B.indices where !used.contains(i) { print("-  | ", f(B[i])) }
var o = [UInt8](repeating: 255, count: w * 3 * (y1 - y0) * 4), sum = 0, big = 0
for y in y0..<y1 { for x in 0..<w { let p = at(r, w1, x, y), q = at(m, w2, x, y), k = dist(p, q); sum += k; if k > 40 { big += 1 }
    for (n, v) in [p, q, (255 - k, 255 - k, 255 - k)].enumerated() { let i = ((y - y0) * w * 3 + n * w + x) * 4; o[i] = UInt8(v.0); o[i+1] = UInt8(v.1); o[i+2] = UInt8(v.2) } } }
print("mean difference", String(format: "%.3f", Double(sum) / Double(w * (y1 - y0))), "pixels off by >40:", String(format: "%.3f%%", 100 * Double(big) / Double(w * (y1 - y0))))
let c = CGContext(data: &o, width: w * 3, height: y1 - y0, bitsPerComponent: 8, bytesPerRow: w * 12, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[3]))
