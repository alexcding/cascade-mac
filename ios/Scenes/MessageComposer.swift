import SwiftUI

extension ComposerTool {

    var title: String {
        switch self {
        case .commands: "Commands"
        case .mention: "Mention a file"
        case .code: "Code block"
        case .clear: "Clear draft"
        }
    }

    var symbol: String {
        switch self {
        case .commands: "command"
        case .mention: "at"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .clear: "trash"
        }
    }

    static func available(draft: String) -> [Self] {
        allCases.filter {
            switch $0 {
            case .commands: draft.isEmpty
            case .mention: true
            // Little use on a phone's keyboard.
            case .code: false
            case .clear: !draft.isEmpty
            }
        }
    }
}

struct ComposerTools: View {
    let draft: String
    let select: (ComposerTool) -> Void

    var body: some View {
        ForEach(ComposerTool.available(draft: draft), id: \.self) { tool in
            Button(tool.title, systemImage: tool.symbol, role: tool == .clear ? .destructive : nil) {
                select(tool)
            }
        }
    }
}

/// Grows as the user types.
struct MessageComposer: View {
    @Bindable var model: ComposerViewModel
    /// Its agent is in a turn.
    let working: Bool
    /// An iPhone went back to the list, with this task still picked.
    let listed: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var width
    @FocusState private var focused: Bool
    @State private var source: FileSource?
    @State private var adding = false
    /// One row of words.
    @ScaledMetric(relativeTo: .body) private var row: CGFloat = 22
    /// One of the commands or files offered.
    @ScaledMetric(relativeTo: .callout) private var suggested: CGFloat = 60

    private func matches(_ suggestions: ComposerSuggestions, word: ComposerSuggestions.Word) -> some View {
        HStack(alignment: .top) {
            if suggestions.loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 40)
            } else if suggestions.items.isEmpty {
                Text(suggestions.notice ?? "No matches").font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions.items) { item in
                            Button {
                                model.insert(item, for: word)
                            } label: {
                                // A command goes by its name alone, as it is typed.
                                HStack {
                                    if item.kind != .command { Image(systemName: item.symbol).frame(width: 26).foregroundStyle(.secondary) }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title).font(item.kind == .command ? .callout.monospaced() : .callout)
                                        if !item.detail.isEmpty {
                                            Text(item.detail).font(.footnote).foregroundStyle(.secondary)
                                        }
                                    }.lineLimit(1).truncationMode(item.kind == .command ? .tail : .middle)
                                }.frame(maxWidth: .infinity, minHeight: suggested, alignment: .leading).contentShape(Rectangle())
                            }
                        }
                    }
                }.frame(height: min(4.5, CGFloat(suggestions.items.count)) * suggested).scrollBounceBehavior(.basedOnSize)
            }
            Button { model.dismissed = word } label: {
                Image(systemName: "xmark").frame(width: 40, height: 40)
            }.accessibilityLabel("Hide suggestions")
        }
        .buttonStyle(.plain).padding(.leading, 16).padding(5)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 8) {
                if model.sync.reviewing {
                    Button("Use reviewed draft") { model.reviewed() }.font(.footnote)
                }
                if model.conflict != nil {
                    VStack {
                        Text("The Mac has another draft.")
                        HStack {
                            Button("Keep this draft") { model.resolveConflict(keepingThis: true) }
                            Button("Use Mac draft") { model.resolveConflict(keepingThis: false) }
                        }
                    }.font(.footnote)
                }
                if let why = model.files.lazy.compactMap({ if case .failed(let why) = $0.state { why } else { nil } }).first {
                    Text(why).font(.footnote).foregroundStyle(.secondary)
                }
                if let failure = model.voice.failure {
                    HStack {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                        Button("Dismiss") { model.voice.failure = nil }.font(.footnote)
                    }
                }
                if !model.voice.active, let word = model.word, word != model.dismissed, model.suggestions.current == word {
                    matches(model.suggestions, word: word)
                }
                card
            }
        }
        .task(id: phase == .active && model.syncs) {
            if phase == .active { await model.synchronize() }
        }
        .task(id: phase) { if phase == .active { await model.agent.watch() } }
        .onDisappear { if listed { model.covered() } else { model.left() } }
        .onChange(of: phase) { _, phase in model.moved(to: phase) }
        .onChange(of: model.sending) { _, sending in if sending { model.voice.cancel(); adding = false } }
        .onChange(of: model.requestedTool, initial: true) { model.takeRequestedTool() }
        .onChange(of: focused) {
            model.focused = focused
            if model.voice.active { model.dictatesInline = focused }
        }
        .onChange(of: model.focused) { focused = model.focused }
        .task(id: model.pendingTool) { await model.applyPendingTool() }
        .task(id: model.word) { await model.suggest() }
        // Outside the glass above, which would run together with it.
        .overlay(alignment: .bottomLeading) {
            PlusMenu(open: adding, draft: model.draft, takesFiles: model.filesLeft > 0, pick: { source = $0 }, apply: model.apply) { adding = false }
                .animation(PlusMenu.motion(adding), value: adding)
        }
        .modifier(FilePicking(source: $source, most: model.filesLeft, add: model.attach))
        .frame(maxWidth: 760)
        .padding(.horizontal, 16).padding(.top, 6)
        .padding(.bottom, foot)
        // On the whole of it: the box's place moves as its height does, and its foot stays where it is over the keyboard.
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: open)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: model.voice.active)
    }

    /// What is left under the box: some over the keyboard, and about a row over the screen's edge. An iPhone's home indicator
    /// has most of that already.
    private var foot: CGFloat { focused ? 16 : UIDevice.current.userInterfaceIdiom == .pad ? row : 8 }

    /// The words are over the buttons, and grow, while the cursor is in them or they are being said.
    private var open: Bool { model.voice.active || focused }

    /// One row with little room in it.
    private var brief: Bool { !open && width == .compact }

    /// The agent can be stopped, with nothing written to send it instead.
    private var halts: Bool { working && model.agent.readout?.stops == true && !model.voice.active && !model.sending && !model.written }

    /// Nothing written and nothing going on: what the box is for stands in its middle.
    private var resting: Bool { brief && !model.voice.active && !model.sending && !model.written && !halts }

    /// One row at rest. With the cursor in it the words are over a row of buttons. While it listens, as Claude's does: the
    /// words as they are heard, in grey, over a cross, the voice, stop and send. The keyboard stays as it was.
    private var card: some View {
        VStack(spacing: 0) {
            if !model.files.isEmpty { FileStrip(files: model.files, retry: model.retry, remove: model.remove).transition(.opacity) }
            row(listens: model.voice.active)
        }
        .buttonStyle(.plain).padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: open ? 22 : 27))
        // All of it, where it is blank too, which a finger went through to the chat.
        .contentShape(.rect(cornerRadius: open ? 22 : 27))
        .gesture(SwipeDown(on: focused) { focused = false })
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: model.files.map(\.id))
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: model.sending || model.written)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: halts)
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: model.voice.phase == .finishing)
    }

    private func row(listens: Bool) -> some View {
        MessageBoxLayout(open: open) {
            // The same field while it listens, so the cursor stays where it was and the words come in there.
            TextField("Message", text: $model.text, selection: $model.cursor,
                      prompt: Text(listens ? "Listening…" : "Send a message").foregroundStyle(Color.primary.opacity(0.54)), axis: .vertical)
                .lineLimit(open ? 1...6 : 1...1).textFieldStyle(.plain).font(.body).focused($focused)
                .multilineTextAlignment(resting ? .center : .leading)
                .padding(.vertical, 7).padding(.leading, open ? 12 : resting ? 8 : 4).padding(.trailing, 8).frame(minHeight: 36)
                // The keyboard has nothing to suggest for words that are said.
                .foregroundStyle(Color(uiColor: listens ? .secondaryLabel : .label)).autocorrectionDisabled(listens)
                .background { if listens { Following(place: model.spokenEnd) } }
            HStack(spacing: 0) {
                if listens {
                    Button { model.voice.cancel() } label: { round("xmark") }.accessibilityLabel("Cancel").transition(Self.turn(-45))
                } else {
                    Button { adding = true } label: {
                        Image(systemName: "plus").font(.system(size: 24.5)).frame(width: 38, height: 38).contentShape(.rect)
                    }
                    .accessibilityLabel("Message options").disabled(model.sending || model.pendingTool != nil).transition(Self.turn(45))
                    // In one row on a phone there is the message alone.
                    if model.agent.known, !brief {
                        AgentButton(agent: model.agent) { model.switchAgent(to: $0) }.transition(.opacity)
                    }
                }
            }
            ZStack { if listens { voice } }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: listens ? 8 : 4) {
                ZStack {
                    if listens { stop.transition(Self.swap) } else {
                        Button { model.dictate() } label: { Image(systemName: "mic").font(.system(size: 22.5)).frame(width: 38, height: 38).contentShape(.rect) }
                            .accessibilityLabel("Dictate with paired Mac").disabled(!model.canDictate).transition(Self.swap)
                    }
                }
                if listens || model.sending || model.written { submit.transition(Self.swap) } else if halts { halt.transition(Self.swap) }
            }
        }
    }

    private static let swap = AnyTransition.opacity.combined(with: .scale(scale: 0.7))

    /// The plus turns into the cross, and back.
    private static func turn(_ degrees: Double) -> AnyTransition {
        .opacity.combined(with: .modifier(active: Turned(degrees: degrees), identity: Turned(degrees: 0)))
    }
    private struct Turned: ViewModifier {
        let degrees: Double
        func body(content: Content) -> some View { content.rotationEffect(.degrees(degrees)) }
    }

    private func round(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).frame(width: 38, height: 38)
            .background(Color(uiColor: .tertiarySystemFill), in: .circle).contentShape(.circle)
    }

    /// The voice as it is said.
    private var voice: some View {
        ZStack {
            if model.voice.phase == .finishing {
                Text("Transcribing").font(.body).foregroundStyle(.secondary).lineLimit(1).transition(.opacity)
            } else {
                VoiceWave(capture: model.voice)
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.combined(with: .offset(x: 48))))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 10)
        .accessibilityElement(children: .ignore).accessibilityLabel("Dictation").accessibilityValue(model.voice.status)
        .transition(.opacity)
    }

    /// Stops and keeps the words in the box. It turns until they are written, unless they are to be sent.
    private var stop: some View {
        let writing = model.voice.phase == .finishing && !model.voice.shouldSend
        return Button { model.voice.finish() } label: {
            round("stop.fill").opacity(writing ? 0 : 1)
                .overlay { if writing { Turning().foregroundStyle(.secondary).frame(width: 38, height: 38).background(Color(uiColor: .tertiarySystemFill), in: .circle) } }
        }
        .accessibilityLabel("Stop and edit").disabled(model.voice.phase != .listening && !writing)
    }

    /// Stops the agent.
    private var halt: some View {
        Button { model.stop() } label: {
            ZStack {
                Circle().fill(Color.composerButton).padding(0.65)
                if model.stopping { Turning().foregroundStyle(Color.onComposerButton) } else {
                    Image(systemName: "stop.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.onComposerButton)
                }
            }.frame(width: 38, height: 38)
        }
        .accessibilityLabel("Stop agent").allowsHitTesting(!model.stopping)
    }

    /// While it listens, it stops and sends what was said; pressed while the last words are written, it sends them too.
    private var submit: some View {
        let voice = model.voice, listens = voice.active
        let works = model.sending || voice.phase == .finishing && voice.shouldSend
        let ready = listens ? voice.phase == .listening || voice.phase == .finishing && voice.sendable && !voice.shouldSend : model.canSend
        return Button { if listens { voice.finish(send: true) } else { model.send() } } label: {
            ZStack {
                Circle().fill(Color.composerButton.opacity(ready || works ? 1 : 0.35)).padding(0.65)
                if works {
                    Turning().foregroundStyle(Color.onComposerButton)
                } else {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(Color.onComposerButton)
                }
            }.frame(width: 38, height: 38)
        }
        .accessibilityLabel(listens ? "Stop and send" : "Send message").disabled(!ready && !works).allowsHitTesting(ready)
    }
}

/// An arc that goes round while something is waited for, as ChatGPT's.
private struct Turning: View {
    var body: some View {
        TimelineView(.animation) { time in
            Circle().trim(from: 0.08, to: 0.8).stroke(style: .init(lineWidth: 2, lineCap: .round))
                .mask { AngularGradient(colors: [.clear, .black], center: .center, startAngle: .degrees(20), endAngle: .degrees(290)).padding(-2) }
                .rotationEffect(.degrees(time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) * 400))
        }
        .frame(width: 17, height: 17)
    }
}

/// A row of dots that moves off to the left as time goes by. What was said comes in at the right, darker, and the louder the taller.
private struct VoiceWave: View {
    let capture: DictationCapture
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let dot: CGFloat = 3, step: CGFloat = 6, tall: CGFloat = 26
    /// Of the recorder's bars, for each dot: five dots a second.
    private static let bars = 4

    var body: some View {
        let wave = capture.wave
        TimelineView(.animation(paused: reduceMotion || capture.phase != .listening)) { time in
            Canvas { context, size in
                // Bars that came at once are shown one after the other, as they were said.
                let said = Double(wave.said) - (reduceMotion ? 0 : wave.behind(at: time.date))
                let now = said / Double(Self.bars), first = wave.said - wave.bars.count
                var at = Int(now.rounded(.down))
                while true {
                    let x = size.width - Self.dot - CGFloat(now - Double(at)) * Self.step
                    guard x > -Self.dot else { break }
                    let heard = (at * Self.bars..<(at + 1) * Self.bars).filter { $0 >= first && Double($0) < said }
                    let level = heard.map { CGFloat(wave.bars[$0 - first]) }.max() ?? 0
                    // A quiet room stays a row of dots.
                    let height = Self.dot + level * level * (min(Self.tall, size.height) - Self.dot)
                    context.fill(Path(roundedRect: CGRect(x: x, y: (size.height - height) / 2, width: Self.dot, height: height), cornerRadius: Self.dot / 2),
                                 with: heard.isEmpty ? .style(.tertiary) : .style(.secondary))
                    at -= 1
                }
            }
        }
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                                   .init(color: .black, location: 0.97), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
        }
    }
}

/// A swipe down on the message box, which puts the keyboard away. Words that scroll in the box do so first.
private struct SwipeDown: UIGestureRecognizerRepresentable {
    let on: Bool
    let action: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer, let view = pan.view else { return false }
            let speed = pan.velocity(in: view)
            guard speed.y > 0, speed.y > abs(speed.x) * 1.5 else { return false }
            var under = view.hitTest(pan.location(in: view), with: nil)
            while let now = under, now !== view {
                if let words = now as? UIScrollView, words.contentOffset.y > 1 - words.adjustedContentInset.top { return false }
                under = now.superview
            }
            return true
        }
        /// The words' own scrolling, which has nowhere to go; not a finger that moves the cursor or selects.
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other === (other.view as? UIScrollView)?.panGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }
    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) { pan.isEnabled = on }
    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        if pan.state == .began { action() }
    }
}

/// Keeps the words last heard in sight in a box that is full: the field follows only what is typed.
private struct Following: UIViewRepresentable {
    let place: Int
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) {
        // Once the field has the words, and their height.
        DispatchQueue.main.async { [place] in
            var above = view.superview, field: UITextView?
            while field == nil, let now = above { field = Self.field(in: now); above = now.superview }
            field?.scrollRangeToVisible(NSRange(location: place, length: 0))
        }
    }
    private static func field(in view: UIView) -> UITextView? {
        view as? UITextView ?? view.subviews.lazy.compactMap(field).first
    }
}

/// The field, the buttons before it, the voice between those and the ones after it: in one row, or the field over the others when `open`. One layout
/// for both, so the field stays the same view and keeps its cursor.
struct MessageBoxLayout: Layout {
    let open: Bool
    /// Between the words and the buttons under them.
    private static let gap: CGFloat = 2

    private func measure(_ width: CGFloat, _ parts: Subviews) -> (field: CGSize, lead: CGSize, tail: CGSize) {
        let lead = parts[1].sizeThatFits(.unspecified), tail = parts[3].sizeThatFits(.unspecified)
        let room = max(0, open ? width : width - lead.width - tail.width)
        return (CGSize(width: room, height: parts[0].sizeThatFits(.init(width: room, height: nil)).height), lead, tail)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 0)).width
        let (field, lead, tail) = measure(width, subviews)
        let buttons = max(lead.height, tail.height)
        return CGSize(width: width, height: open ? field.height + Self.gap + buttons : max(field.height, buttons))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (field, lead, tail) = measure(bounds.width, subviews)
        let row = open ? bounds.maxY - max(lead.height, tail.height) / 2 : bounds.midY
        subviews[0].place(at: open ? bounds.origin : CGPoint(x: bounds.minX + lead.width, y: row), anchor: open ? .topLeading : .leading, proposal: .init(field))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: row), anchor: .leading, proposal: .init(lead))
        subviews[2].place(at: CGPoint(x: bounds.minX + lead.width, y: row), anchor: .leading,
                          proposal: .init(width: max(0, bounds.width - lead.width - tail.width), height: max(lead.height, tail.height)))
        subviews[3].place(at: CGPoint(x: bounds.maxX, y: row), anchor: .trailing, proposal: .init(tail))
    }
}

extension Color {
    /// The main buttons, Send and the sidebar's New: black, or white in the dark, and what is drawn on them.
    static let composerButton = Color(uiColor: .label)
    static let onComposerButton = Color(uiColor: .systemBackground)
}
