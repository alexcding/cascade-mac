import AppKit
import Carbon.HIToolbox
@preconcurrency import ApplicationServices

/// One explicit action in the final user transcript. Never interpret labels, pictures,
/// delegated model text or a previous answer as commands.
enum VoiceMacCommand: Equatable, Sendable {
    case activate(String), press(String), focus(String), insert(String), scroll(down: Bool)
    case clickHere, key(VoiceMacKey), incomplete, differentApp

    /// A named app is a constraint on the target, never an instruction to silently
    /// switch windows. The original turn's PID is checked again before acting.
    static func parse(_ phrase: String, previousReply: String? = nil,
                      frontApp: @autoclosure () -> String? = nil,
                      running: (String) -> Bool = { _ in false }) -> Self? {
        let words = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(?i:(?:(?:hey )?(?:cascade|codex)|please)[,， ]+)+"#, with: "", options: .regularExpression)
        let desktop = #"^(?:(?i:desktop)[\s,.:，。：—-]+|桌面[\s,.:，。：—-]*)"#
        let device = #"^(?:(?i:(?:use (?:the |your )?)?(?:mouse|keyboard))[\s,.:，。：—-]+(?i:to )?|(?:使用|用)?(?:鼠标|鼠標|滑鼠|键盘|鍵盤)[\s,.:，。：—-]*)"#
        let request: String
        let explicitDesktop: Bool
        var keyboard = false
        if let start = words.range(of: desktop, options: .regularExpression) {
            request = String(words[start.upperBound...])
            explicitDesktop = true
        } else if let start = words.range(of: device, options: .regularExpression) {
            keyboard = words[start].range(of: #"(?i:keyboard)|键盘|鍵盤"#, options: .regularExpression) != nil
            request = String(words[start.upperBound...])
            explicitDesktop = false
        } else if let match = words.firstMatch(of: /^(?i:in) ([^,，:\n]{1,80}?)(?:[,，:]\s*|\s+)((?i:(?:please )?(?:click|press|scroll|focus|type|dictate))\b.*)$/) {
            let name = match.1.trimmingCharacters(in: .whitespaces)
            guard frontApp()?.localizedCaseInsensitiveCompare(name) == .orderedSame else { return .differentApp }
            request = String(match.2)
            explicitDesktop = false
        } else {
            // Preserve Cascade's own session/tab switching unless an exact running app was named.
            guard let verb = words.range(of: #"^(?:(?i:switch to )|切换到|切換到)"#, options: .regularExpression) else { return nil }
            let name = words[verb.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " .。!！"))
            return !name.isEmpty && running(name) ? .activate(name) : nil
        }
        let action = request.replacingOccurrences(of: #"^(?:(?i:please) |请|請|帮我|幫我)"#, with: "", options: .regularExpression)
        let parsed = parseAction(action, previousReply: previousReply)
        if keyboard {
            switch parsed {
            case .key, .insert: return parsed
            default: return .incomplete
            }
        }
        return parsed ?? (explicitDesktop ? nil : .incomplete)
    }

    private static func parseAction(_ request: String, previousReply: String?) -> Self? {
        let punctuation = CharacterSet(charactersIn: " .。!！")
        let clean = request.trimmingCharacters(in: punctuation)
        let lower = clean.lowercased()
        switch lower {
        case "click here", "click under the pointer", "点击这里", "點擊這裡": return .clickHere
        case "scroll down", "向下滚动", "往下滚", "向下捲動": return .scroll(down: true)
        case "scroll up", "向上滚动", "往上滚", "向上捲動": return .scroll(down: false)
        case "type that", "type that here", "把刚才的回答写进去", "把剛才的回答寫進去":
            guard let previousReply, !previousReply.isEmpty else { return .incomplete }
            return .insert(previousReply)
        default: break
        }
        if let verb = lower.range(of: #"^(?:press |hit |按下|按)"#, options: .regularExpression) {
            let name = lower[verb.upperBound...].trimmingCharacters(in: .whitespaces)
            if let key = VoiceMacKey.parse(name) { return .key(key) }
            // An unsupported chord must not become a click on a similarly named button.
            if !lower.hasPrefix("press ") || name.range(of: #"^(?:command|cmd|control|ctrl|shift|option|alt|⌘|⇧|⌥|⌃)"#, options: .regularExpression) != nil {
                return .incomplete
            }
        }
        let verbs: [(String, (String) -> Self)] = [
            ("switch to", Self.activate), ("切换到", Self.activate), ("切換到", Self.activate),
            ("click", Self.press), ("press", Self.press), ("点击", Self.press), ("點擊", Self.press),
            ("focus", Self.focus), ("聚焦", Self.focus),
            ("type", Self.insert), ("dictate", Self.insert), ("输入", Self.insert), ("輸入", Self.insert)
        ]
        for (verb, action) in verbs {
            let english = verb.first?.isASCII == true
            guard lower.hasPrefix(verb) else { continue }
            if lower == verb { return .incomplete }
            let rest = request.dropFirst(verb.count)
            guard !english || rest.first?.isWhitespace == true else { continue }
            let text = rest.trimmingCharacters(in: .whitespaces)
            if case .insert = action(text) { return text.isEmpty ? .incomplete : .insert(text) }
            let label = text.trimmingCharacters(in: punctuation)
            return label.isEmpty ? .incomplete : action(label)
        }
        return nil
    }
}

/// Only a single navigation shortcut or an explicitly spoken Return. Text uses
/// Accessibility insertion, so it can never supply keys or submit on its own.
enum VoiceMacKey: Equatable, Sendable {
    case tab, backTab, escape, left, right, up, down, selectAll, find, location, enter

    static func parse(_ name: String) -> Self? {
        switch name.lowercased().replacingOccurrences(of: #"[\s+]+"#, with: "", options: .regularExpression) {
        case "tab", "制表键", "定位鍵": .tab
        case "shifttab", "⇧tab": .backTab
        case "esc", "escape", "退出键": .escape
        case "left", "leftarrow", "左箭头", "左方向键": .left
        case "right", "rightarrow", "右箭头", "右方向键": .right
        case "up", "uparrow", "上箭头", "上方向键": .up
        case "down", "downarrow", "下箭头", "下方向键": .down
        case "commanda", "cmda", "⌘a": .selectAll
        case "commandf", "cmdf", "⌘f": .find
        case "commandl", "cmdl", "⌘l": .location
        case "enter", "return", "回车", "回车键", "返回鍵": .enter
        default: nil
        }
    }

    var stroke: (code: Int, flags: CGEventFlags) {
        switch self {
        case .tab: (kVK_Tab, [])
        case .backTab: (kVK_Tab, .maskShift)
        case .escape: (kVK_Escape, [])
        case .left: (kVK_LeftArrow, [])
        case .right: (kVK_RightArrow, [])
        case .up: (kVK_UpArrow, [])
        case .down: (kVK_DownArrow, [])
        case .selectAll: (kVK_ANSI_A, .maskCommand)
        case .find: (kVK_ANSI_F, .maskCommand)
        case .location: (kVK_ANSI_L, .maskCommand)
        case .enter: (kVK_Return, [])
        }
    }

    func send(to pid: pid_t) -> Bool {
        let (code, flags) = stroke
        guard !IsSecureEventInputEnabled(),
              CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskShift, .maskControl, .maskAlternate]).isEmpty,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }
}

@MainActor enum VoiceMacControl {
    static let key = "voiceControlOtherApps"
    static let identifier = "settings-voice-other-apps"

    static func runningApps(named name: String) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.localizedName?.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
    }

    /// Accessibility uses Quartz coordinates, including negative positions on other displays.
    static func appKitFrame(_ rect: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
    }

    static func point(at rect: CGRect, active: @MainActor () -> Bool) async -> Bool {
        guard let primary = NSScreen.screens.first else { return false }
        let frame = appKitFrame(rect, primaryTop: primary.frame.maxY)
        guard NSScreen.screens.contains(where: { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else { return false }
        await FakeCursor.shared.click(at: frame, saying: String(localized: "Click"), whileActive: active)
        return active()
    }

    static func trusted(prompt: Bool = false) -> Bool {
        var options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt as Any]
        #if compiler(>=6.4.4)
        if #available(macOS 27.3, *) {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = kAXTrustedCheckTargetAllApplications
        }
        #endif
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    static func perform(_ command: VoiceMacCommand, frontmost: pid_t?, pointer: CGPoint?,
                        needsPermission: @MainActor () -> Void,
                        active: @escaping @MainActor @Sendable () -> Bool) async -> String {
        guard active() else { return "Stopped because you took over." }
        guard trusted() else {
            needsPermission()
            return "Open Accessibility from Cascade’s voice card and allow Cascade in System Settings."
        }
        let workspace = NSWorkspace.shared
        guard let frontmost, let app = workspace.frontmostApplication, app.processIdentifier == frontmost else {
            return "The front app changed. Please try again."
        }
        if case .activate(let name) = command {
            let matches = runningApps(named: name)
            guard matches.count == 1, let target = matches.first else { return "Name one running app to switch to." }
            guard active() else { return "Stopped because you took over." }
            return target.isActive || target.activate() ? "Switched apps." : "Could not switch apps."
        }
        guard app.activationPolicy == .regular, frontmost != getpid(), let bundle = app.bundleIdentifier,
              !["com.apple.systempreferences", "com.apple.Passwords", "com.apple.keychainaccess",
                "com.apple.SecurityAgent", "com.apple.loginwindow"].contains(bundle) else {
            return "Switch to a different app before giving that desktop command."
        }
        return await MacAccessibility().perform(command, pid: frontmost, pointer: pointer, active: {
            active() && trusted() && app.isActive && workspace.frontmostApplication == app
        }, point: { rect in
            await point(at: rect) { active() && app.isActive }
        })
    }
}

/// Keep synchronous cross-process calls off the main thread. The tree exists only
/// for this action, never goes to a model and never includes the contents of fields.
private actor MacAccessibility {
    private let deadline = ContinuousClock.now + .seconds(2)
    private var inTime: Bool { !Task.isCancelled && ContinuousClock.now < deadline }

    private func value<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        guard inTime else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result as? T
    }

    private func element(_ parent: AXUIElement, _ key: String) -> AXUIElement? {
        guard let item: CFTypeRef = value(parent, key), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
        return (item as! AXUIElement)
    }

    private func frame(_ target: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position: CFTypeRef = value(target, kAXPositionAttribute),
              let extent: CFTypeRef = value(target, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(extent as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// A point only identifies a control. Never click a raw pixel or a different
    /// app underneath it. Labels and images can be children of the real button.
    private func button(at point: CGPoint, app: AXUIElement) -> AXUIElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        for _ in 0..<6 {
            guard let node = hit, let role: String = value(node, kAXRoleAttribute) else { break }
            if Self.pressable.contains(role) { return node }
            guard [kAXStaticTextRole, kAXImageRole, kAXGroupRole].contains(role) else { break }
            hit = element(node, kAXParentAttribute)
        }
        return nil
    }

    private static let pressable = [kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
                                    kAXMenuButtonRole, "AXLink", "AXTab"]

    private func editable(_ target: AXUIElement) -> Bool {
        guard let role: String = value(target, kAXRoleAttribute),
              [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) else { return false }
        let subrole: String? = value(target, kAXSubroleAttribute)
        return subrole != kAXSecureTextFieldSubrole
    }

    private func acceptsReturn(_ target: AXUIElement) -> Bool {
        guard editable(target) else { return false }
        return [kAXSelectedTextAttribute, kAXValueAttribute].contains { key in
            var writable: DarwinBoolean = false
            return inTime && AXUIElementIsAttributeSettable(target, key as CFString, &writable) == .success && writable.boolValue
        }
    }

    // One round trip per node. Never request AXValue (the contents of an editor).
    // Unsupported attributes have placeholders, so the order of the slots is fixed.
    private func attributes(_ node: AXUIElement, children: Bool) -> [Any]? {
        var keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
        if children { keys += [kAXVisibleChildrenAttribute, kAXChildrenAttribute] }
        var values: CFArray?
        guard inTime, AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &values) == .success,
              let entries = values as? [Any], entries.count == keys.count else { return nil }
        return entries
    }

    private func matches(_ entries: [Any], _ name: String, field: Bool) -> Bool {
        guard let role = entries[0] as? String else { return false }
        if field {
            guard [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role),
                  entries[1] as? String != kAXSecureTextFieldSubrole else { return false }
        } else if !Self.pressable.contains(role) { return false }
        return entries[2...4].contains { ($0 as? String)?.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    /// Incomplete and ambiguous searches both fail closed.
    private func named(_ name: String, field: Bool, in window: AXUIElement) -> AXUIElement? {
        var pending = [window], seen = Set<AXUIElement>()
        var match: AXUIElement?
        while let node = pending.popLast() {
            guard inTime, seen.count < 600 else { return nil }
            guard seen.insert(node).inserted else { continue }
            guard let entries = attributes(node, children: true) else { return nil }
            if matches(entries, name, field: field) {
                guard match == nil else { return nil }
                match = node
            }
            let children = entries[5] as? [AXUIElement] ?? entries[6] as? [AXUIElement] ?? []
            guard children.count + pending.count <= 600 else { return nil }
            pending += children
        }
        return match
    }

    private func scrollTarget(from focus: AXUIElement?, window: AXUIElement) -> AXUIElement? {
        var parent = focus
        for _ in 0..<32 {
            guard inTime, let node = parent, !CFEqual(node, window) else { break }
            if value(node, kAXRoleAttribute) == kAXScrollAreaRole { return node }
            parent = element(node, kAXParentAttribute)
        }
        return nil
    }

    private func scroll(_ area: AXUIElement, down: Bool, active: @MainActor @Sendable () -> Bool) async -> AXError {
        // AppKit scrollers have a normalized value and often omit the range.
        // A scroll area may advertise page actions even when they are unsupported.
        var writable: DarwinBoolean = false
        if let bar = element(area, kAXVerticalScrollBarAttribute),
           AXUIElementIsAttributeSettable(bar, kAXValueAttribute as CFString, &writable) == .success,
           writable.boolValue, let current: Double = value(bar, kAXValueAttribute) {
            let low: Double = value(bar, kAXMinValueAttribute) ?? 0
            let high: Double = value(bar, kAXMaxValueAttribute) ?? 1
            guard inTime, low < high, current >= low, current <= high else { return .failure }
            let step = (high - low) / 10
            let next = min(high, max(low, current + (down ? step : -step)))
            guard await active() else { return .failure }
            return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
        }
        guard inTime, await active() else { return .failure }
        return AXUIElementPerformAction(area, (down ? "AXScrollDownByPage" : "AXScrollUpByPage") as CFString)
    }

    func perform(_ command: VoiceMacCommand, pid: pid_t, pointer: CGPoint?, active: @MainActor @Sendable () -> Bool,
                 point: @MainActor @Sendable (CGRect) async -> Bool) async -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window = element(app, kAXFocusedWindowAttribute),
              let subrole: String = value(window, kAXSubroleAttribute), subrole == kAXStandardWindowSubrole,
              value(window, kAXModalAttribute) != true else { return "Choose a regular window first." }
        let focus = element(app, kAXFocusedUIElementAttribute)
        let target: AXUIElement
        switch command {
        case .activate, .incomplete, .differentApp: return "Please give a complete desktop command."
        case .clickHere:
            guard let pointer, CGEvent(source: nil)?.location == pointer, let found = button(at: pointer, app: app) else {
                return "Point to a button or link, then say Mouse, click here."
            }
            target = found
        case .key(let key):
            guard let focus, value(focus, kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
                  key != .enter || acceptsReturn(focus) else { return "Focus a regular field first." }
            target = focus
        case .insert(let text):
            guard let focus, editable(focus), !text.isEmpty, text.utf8.count <= 16384,
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { return "Focus a regular text field and dictate one line." }
            target = focus
        case .press(let name), .focus(let name):
            guard let found = named(name, field: command == .focus(name), in: window) else {
                return "I couldn't identify one matching control. Try its exact label."
            }
            target = found
        case .scroll:
            guard let area = scrollTarget(from: focus, window: window) else { return "Focus a scrollable area first." }
            target = area
        }
        var owner: pid_t = 0
        guard inTime, AXUIElementGetPid(target, &owner) == .success, owner == pid,
              element(target, kAXWindowAttribute) == window, value(target, kAXEnabledAttribute) != false,
              await active(), inTime, value(app, kAXFrontmostAttribute) == true,
              element(app, kAXFocusedWindowAttribute) == window else { return "The target is unavailable or changed. Please try again." }
        switch command {
        case .press, .focus, .clickHere:
            guard let rect = frame(target), await point(rect), inTime, frame(target) == rect,
                  element(app, kAXFocusedWindowAttribute) == window, element(target, kAXWindowAttribute) == window,
                  value(window, kAXModalAttribute) != true, value(target, kAXEnabledAttribute) != false else {
                return "The control moved or you took over. No click was sent."
            }
        default: break
        }
        let result: AXError
        switch command {
        case .clickHere:
            guard let pointer, button(at: pointer, app: app) == target,
                  inTime, await active() else { return "The control under the pointer changed." }
            result = AXUIElementPerformAction(target, kAXPressAction as CFString)
        case .key(let key):
            guard element(app, kAXFocusedUIElementAttribute) == target, value(target, kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
                  key != .enter || acceptsReturn(target), inTime, await active() else { return "The focus changed. No key was sent." }
            return key.send(to: pid) ? "Key sent." : "Keyboard input is unavailable or a modifier is held."
        case .press(let name):
            guard let entries = attributes(target, children: false), matches(entries, name, field: false) else { return "The button changed." }
            guard await active() else { return "Stopped because you took over." }
            result = AXUIElementPerformAction(target, kAXPressAction as CFString)
        case .focus(let name):
            guard let entries = attributes(target, children: false), matches(entries, name, field: true) else { return "The field changed." }
            guard await active() else { return "Stopped because you took over." }
            result = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        case .insert(let text):
            guard element(app, kAXFocusedUIElementAttribute) == target, editable(target) else { return "The field changed." }
            guard await active() else { return "Stopped because you took over." }
            result = AXUIElementSetAttributeValue(target, kAXSelectedTextAttribute as CFString, text as CFString)
        case .scroll(let down):
            guard element(app, kAXFocusedUIElementAttribute) == focus else { return "The focused area changed." }
            result = await scroll(target, down: down, active: active)
        default: return "No action taken."
        }
        return result == .success ? "Done." : "The app didn't confirm that action. Check the window."
    }
}
