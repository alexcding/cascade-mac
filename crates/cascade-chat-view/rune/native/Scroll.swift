// Compile against each revision's own Swift bridge and load its release dylib.
import AppKit

@MainActor final class Page: SharedView {
    var leftEnd = false
    init() {
        #if GPUI
        super.init { $0.open }
        #else
        super.init { library, _, _ in library.create() }
        #endif
    }
    override func told(_ what: UInt8, _ value: String) {
        if what == 3, value == "0" { leftEnd = true }
    }
}

@main @MainActor final class Scroll {
    let page = Page()
    let window = NSWindow(contentRect: NSRect(x: 12, y: 20, width: 920, height: 738),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    var step = 0
    var start = 0.0, cpu = 0.0
    var memory: [Double] = []

    static func main() {
        setlinebuf(stdout)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        ChatLibrary.path = CommandLine.arguments[1]
        monitor()
        let bench = Scroll()
        Task { try! await bench.run() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 35) {
            print("No complete sample. Check window visibility.", bench.step, bench.window.occlusionState)
            exit(1)
        }
        app.run()
    }

    func run() async throws {
        for _ in 0..<500 where page.view == nil { try await Task.sleep(for: .milliseconds(10)) }
        let view = page.view!
        window.isReleasedWhenClosed = false
        window.contentView!.addSubview(view)
        view.frame = window.contentView!.bounds
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.orderFrontRegardless()
        page.hostChanged()
        page.sightChanged()
        let lib = page.library!
        lib.look(page.id, false, 0xffffff, 14)
        lib.cover(page.id, 0, 120)
        print("viewport",view.bounds.size,"scale",window.backingScaleFactor)
        try await Task.sleep(for: .seconds(1))
        print("empty",footprint())
        let reply = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)
        var messages = [[String:String]]()
        for i in 0..<60 {
            messages.append(["id":"q\(i)","role":"user","text":"Question number \(i) about something?"])
            messages.append(["id":"a\(i)","role":"assistant","text":reply])
        }
        let data = try JSONSerialization.data(withJSONObject:["thread":["id":"abc","messages":messages,"activities":[],"session":["status":"ready"]]])
        let rows = await ChatRows.shared.load(String(decoding:data,as:UTF8.self),revision:"1",of:"abc")!
        lib.show(page.id, rows.take()!, true)
        page.hostChanged()
        try await Task.sleep(for: .seconds(2))
        print("loaded",footprint())
        window.orderFrontRegardless()
        let link = window.screen!.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
    }

    @objc func tick(_ link: CADisplayLink) {
        if step == 0 { start = CACurrentMediaTime(); cpu = cpuMs() }
        if step == 600 {
            link.invalidate()
            let end = CACurrentMediaTime()
            print("wall",end-start,"cpu_ms",cpuMs()-cpu)
            memory.sort()
            print("scroll_median",memory[300],"scroll_max",memory.last!)
            precondition(page.leftEnd)
            Task {
                try! await Task.sleep(for: .seconds(4))
                reportFrames(start, end)
                print("idle",footprint())
                page.close()
                window.close()
                exit(0)
            }
            return
        }
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                            wheel1: step / 150 % 2 == 0 ? 40 : -40, wheel2: 0, wheel3: 0)!
        let mid = window.convertPoint(toScreen: NSPoint(x:460,y:369))
        wheel.location = CGPoint(x:mid.x,y:NSScreen.screens.first!.frame.height-mid.y)
        page.view!.scrollWheel(with: NSEvent(cgEvent:wheel)!)
        memory.append(footprint())
        step += 1
    }
}
