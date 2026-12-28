// Local Accessibility bridge. The foreground app and pointer belong to the
// utterance. No tree data, field contents or app identifiers leave this file.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>

typedef struct {
    pid_t pid;
    double x, y, started;
} Origin;
typedef int (^Active)(void);
typedef void (^Mark)(double, double);
typedef void (^Reply)(const char *);
enum { Activate = -1, Press = -2, Focus = -3, Insert = -4, Down = -5, Up = -6, Here = -7 };
static double now(void) { return NSProcessInfo.processInfo.systemUptime; }
static CGPoint location(void) {
    CGEventRef e = CGEventCreate(NULL);
    if (!e)
        return CGPointMake(NAN, NAN);
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    return p;
}
Origin cascade_ax_origin(void) {
    CGPoint p = location();
    return (Origin){NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier, p.x, p.y, now()};
}
bool cascade_ax_trusted(bool prompt) {
    NSMutableDictionary *options =
        [@{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @(prompt)} mutableCopy];
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270300
    if (@available(macOS 27.3, *))
        options[(__bridge NSString *)kAXTrustedCheckOptionTargetBundleIdentifier] =
            (__bridge NSString *)kAXTrustedCheckTargetAllApplications;
#endif
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}
static NSArray *apps(pid_t pid, NSString *name) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications)
        if ((!pid || app.processIdentifier == pid) &&
            app.activationPolicy == NSApplicationActivationPolicyRegular && app.localizedName &&
            [app.localizedName localizedCaseInsensitiveCompare:name] == NSOrderedSame)
            [result addObject:app];
    return result;
}
bool cascade_ax_matches(pid_t pid, const char *name) { return apps(pid, @(name)).count != 0; }
static bool uninterrupted(Origin start, Active active) {
    double elapsed = now() - start.started;
    CGEventFlags held =
        kCGEventFlagMaskCommand | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;
    return active() && elapsed >= 0 && elapsed < 45 && !IsSecureEventInputEnabled() &&
           !(CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & held) &&
           CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventKeyDown) >
               elapsed &&
           CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventLeftMouseDown) >
               elapsed &&
           CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventRightMouseDown) >
               elapsed &&
           CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventScrollWheel) >
               elapsed;
}

#define AX(obj) ((__bridge AXUIElementRef)(obj))
static id get(id node, NSString *key) {
    CFTypeRef value = NULL;
    if (node && AXUIElementCopyAttributeValue(AX(node), (__bridge CFStringRef)key, &value) == kAXErrorSuccess)
        return CFBridgingRelease(value);
    return nil;
}
static id element(id node, NSString *key) {
    id value = get(node, key);
    return value && CFGetTypeID((__bridge CFTypeRef)value) == AXUIElementGetTypeID() ? value : nil;
}
static bool writable(id node, NSString *key) {
    Boolean yes = false;
    return node &&
           AXUIElementIsAttributeSettable(AX(node), (__bridge CFStringRef)key, &yes) == kAXErrorSuccess &&
           yes;
}
static bool button(id role) {
    return [@[
        @"AXButton", @"AXCheckBox", @"AXRadioButton", @"AXPopUpButton", @"AXMenuButton", @"AXLink", @"AXTab"
    ] containsObject:role];
}
static bool field(id role, id subrole) {
    return [@[ @"AXTextArea", @"AXTextField", @"AXComboBox" ] containsObject:role] &&
           ![subrole isEqual:@"AXSecureTextField"];
}
static id hit(id app, CGPoint point) {
    AXUIElementRef hit = NULL;
    if (!isfinite(point.x) || !isfinite(point.y) ||
        AXUIElementCopyElementAtPosition(AX(app), point.x, point.y, &hit) != kAXErrorSuccess)
        return nil;
    id node = CFBridgingRelease(hit);
    for (int i = 0; node && i < 6; i++) {
        id role = get(node, @"AXRole");
        if (button(role))
            return node;
        if (![@[ @"AXStaticText", @"AXGroup", @"AXImage" ] containsObject:role])
            break;
        node = element(node, @"AXParent");
    }
    return nil;
}
// One bounded read per node. Do not request AXValue from any editor.
static NSArray *details(id node) {
    NSArray *keys = @[
        @"AXRole", @"AXSubrole", @"AXTitle", @"AXDescription", @"AXPlaceholderValue", @"AXVisibleChildren",
        @"AXChildren"
    ];
    CFArrayRef values = NULL;
    if (!node || AXUIElementCopyMultipleAttributeValues(AX(node), (__bridge CFArrayRef)keys, 0, &values) !=
                     kAXErrorSuccess)
        return nil;
    NSArray *a = CFBridgingRelease(values);
    return a.count == keys.count ? a : nil;
}
static bool matches(NSArray *a, NSString *label, bool input) {
    if (!a || !(input ? field(a[0], a[1]) : button(a[0])))
        return false;
    for (int i = 2; i <= 4; i++)
        if ([a[i] isKindOfClass:NSString.class] &&
            [a[i] localizedCaseInsensitiveCompare:label] == NSOrderedSame)
            return true;
    return false;
}
static id named(id window, NSString *label, bool input, Active valid) {
    NSMutableArray *queue = [NSMutableArray arrayWithObject:window];
    NSMutableSet *seen = [NSMutableSet set];
    id match = nil;
    while (queue.count) {
        id node = queue.lastObject;
        [queue removeLastObject];
        if (!valid() || seen.count >= 600 || CFGetTypeID((__bridge CFTypeRef)node) != AXUIElementGetTypeID())
            return nil;
        if ([seen containsObject:node])
            continue;
        [seen addObject:node];
        NSArray *a = details(node);
        if (!a)
            return nil;
        if (matches(a, label, input)) {
            if (match)
                return nil;
            match = node;
        }
        NSArray *children = [a[5] isKindOfClass:NSArray.class] ? a[5] : a[6];
        if ([children isKindOfClass:NSArray.class]) {
            if (children.count + queue.count > 600)
                return nil;
            [queue addObjectsFromArray:children];
        }
    }
    return match;
}
static bool bounds(id node, CGRect *rect) {
    id position = get(node, @"AXPosition"), size = get(node, @"AXSize");
    return position && size && CFGetTypeID((__bridge CFTypeRef)position) == AXValueGetTypeID() &&
           CFGetTypeID((__bridge CFTypeRef)size) == AXValueGetTypeID() &&
           AXValueGetValue((__bridge AXValueRef)position, kAXValueCGPointType, &rect->origin) &&
           AXValueGetValue((__bridge AXValueRef)size, kAXValueCGSizeType, &rect->size) &&
           !CGRectIsEmpty(*rect);
}
// Use the pointer only as feedback. A click is always a validated AXPress.
static bool point(CGRect rect, CGPoint origin, bool real, Active valid, Mark mark) {
    CGPoint end = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    CGDirectDisplayID display;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(end, 1, &display, &count) != kCGErrorSuccess || !count ||
        !CGPointEqualToPoint(origin, location()))
        return false;
    CGPoint last = origin;
    for (int i = 1; i <= 12; i++) {
        CGPoint actual = location();
        CGPoint expected = real ? last : origin;
        if (!valid() || hypot(actual.x - expected.x, actual.y - expected.y) > 1.5)
            return false;
        double t = 1 - pow(1 - i / 12., 3);
        last = CGPointMake(origin.x + (end.x - origin.x) * t, origin.y + (end.y - origin.y) * t);
        if (real && CGWarpMouseCursorPosition(last) != kCGErrorSuccess)
            return false;
        mark(last.x, last.y);
        [NSThread sleepForTimeInterval:0.012];
    }
    return valid();
}
static bool stroke(pid_t pid, int key) {
    const CGKeyCode keys[] = {
        0,           kVK_Tab,       kVK_Tab,    kVK_Escape, kVK_LeftArrow, kVK_RightArrow,
        kVK_UpArrow, kVK_DownArrow, kVK_ANSI_A, kVK_ANSI_F, kVK_ANSI_L,    kVK_Return};
    if (key < 1 || key > 11)
        return false;
    CGEventFlags flags =
        key == 2 ? kCGEventFlagMaskShift : (key >= 8 && key <= 10 ? kCGEventFlagMaskCommand : 0);
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, keys[key], true),
               up = CGEventCreateKeyboardEvent(NULL, keys[key], false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        CGEventPostToPid(pid, down);
        CGEventPostToPid(pid, up);
    }
    if (down)
        CFRelease(down);
    if (up)
        CFRelease(up);
    return down && up;
}
static const char *execute(Origin start, int op, NSString *value, bool pointer, Active active, Mark mark) {
    const char *changed = "The target changed or you took over. No action taken.";
    double deadline = now() + 2;
    Active valid = ^int {
      return now() < deadline && active();
    };
    id app = CFBridgingRelease(AXUIElementCreateApplication(start.pid));
    if (!app)
        return changed;
    AXUIElementSetMessagingTimeout(AX(app), 0.25);
    id window = element(app, @"AXFocusedWindow");
    if (![get(window, @"AXSubrole") isEqual:@"AXStandardWindow"] || [get(window, @"AXModal") isEqual:@YES])
        return "Choose a regular window first.";
    id focus = element(app, @"AXFocusedUIElement"), target = focus;
    Active ready = ^int {
      return valid() && [get(app, @"AXFrontmost") isEqual:@YES] &&
             [element(app, @"AXFocusedWindow") isEqual:window] && ![get(window, @"AXModal") isEqual:@YES] &&
             cascade_ax_trusted(false) && uninterrupted(start, valid);
    };
    CGPoint original = CGPointMake(start.x, start.y);
    if (op == Here) {
        if (!CGPointEqualToPoint(original, location()) || !(target = hit(app, original)))
            return "Point to a button or link first.";
    } else if (op == Press || op == Focus) {
        target = named(window, value, op == Focus, valid);
        if (!target)
            return "I couldn't identify one matching control. Try its exact label.";
    } else if (op == Up || op == Down) {
        for (int i = 0; i < 32 && target && valid() && ![get(target, @"AXRole") isEqual:@"AXScrollArea"]; i++)
            target = element(target, @"AXParent");
        if (![get(target, @"AXRole") isEqual:@"AXScrollArea"])
            return "Focus a scrollable area first.";
    }
    pid_t pid = 0;
    if (!target || !valid() || AXUIElementGetPid(AX(target), &pid) != kAXErrorSuccess || pid != start.pid ||
        ![element(target, @"AXWindow") isEqual:window] || [get(target, @"AXEnabled") isEqual:@NO] || !ready())
        return changed;
    AXError result = kAXErrorFailure;
    if (op == Press || op == Focus || op == Here) {
        CGRect before, after;
        if (!bounds(target, &before) ||
            (op != Here && !point(
                               before, original, pointer,
                               ^int {
                                 return uninterrupted(start, valid) &&
                                        [get(app, @"AXFrontmost") isEqual:@YES];
                               },
                               mark)) ||
            !bounds(target, &after) || !CGRectEqualToRect(before, after) ||
            ![element(target, @"AXWindow") isEqual:window] || [get(target, @"AXEnabled") isEqual:@NO])
            return changed;
        if (op == Here ? (!CGPointEqualToPoint(location(), original) || ![hit(app, original) isEqual:target])
                       : !matches(details(target), value, op == Focus))
            return changed;
        if (!ready())
            return changed;
        result = op == Focus ? AXUIElementSetAttributeValue(AX(target), kAXFocusedAttribute, kCFBooleanTrue)
                             : AXUIElementPerformAction(AX(target), kAXPressAction);
    } else if (op == Up || op == Down) {
        id bar = element(target, @"AXVerticalScrollBar");
        if ([get(bar, @"AXRole") isEqual:@"AXScrollBar"] && writable(bar, @"AXValue")) {
            NSNumber *position = get(bar, @"AXValue"), *low = get(bar, @"AXMinValue") ?: @0,
                     *high = get(bar, @"AXMaxValue") ?: @1;
            if (![position isKindOfClass:NSNumber.class] || ![low isKindOfClass:NSNumber.class] ||
                ![high isKindOfClass:NSNumber.class])
                return changed;
            double x = position.doubleValue, a = low.doubleValue, b = high.doubleValue;
            if (!(a < b && x >= a && x <= b))
                return changed;
            NSNumber *next = @(fmin(b, fmax(a, x + (b - a) * (op == Down ? 0.1 : -0.1))));
            if (![element(app, @"AXFocusedUIElement") isEqual:focus] || !ready())
                return changed;
            result = AXUIElementSetAttributeValue(AX(bar), kAXValueAttribute, (__bridge CFTypeRef)next);
        } else {
            if (![element(app, @"AXFocusedUIElement") isEqual:focus] || !ready())
                return changed;
            result = AXUIElementPerformAction(AX(target), op == Down ? CFSTR("AXScrollDownByPage")
                                                                     : CFSTR("AXScrollUpByPage"));
        }
    } else {
        id subrole = get(target, @"AXSubrole");
        if ([subrole isEqual:@"AXSecureTextField"] ||
            ((op == Insert || op == 11) &&
             (!field(get(target, @"AXRole"), subrole) ||
              !(writable(target, @"AXSelectedText") || (op == 11 && writable(target, @"AXValue"))))))
            return "Focus a regular writable field first.";
        if (![element(app, @"AXFocusedUIElement") isEqual:focus] || !ready())
            return changed;
        if (op > 0)
            return stroke(pid, op) ? "Key sent." : "Keyboard input is unavailable.";
        if (op == Insert)
            result =
                AXUIElementSetAttributeValue(AX(target), kAXSelectedTextAttribute, (__bridge CFTypeRef)value);
    }
    return result == kAXErrorSuccess ? "Done." : "The app didn't confirm that action. Check the window.";
}

void cascade_ax_perform(Origin start, int op, const char *text, bool pointer, Active active, Mark mark,
                        Reply reply) {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    NSString *value = @(text);
    if (!cascade_ax_trusted(false)) {
        reply("Allow Cascade in Accessibility settings first.");
        return;
    }
    if (app.processIdentifier != start.pid || !uninterrupted(start, active)) {
        reply("The front app changed or you took over.");
        return;
    }
    if (op == Activate) {
        NSArray *targets = apps(0, value);
        if (targets.count != 1) {
            reply("Name one running app to switch to.");
            return;
        }
        NSRunningApplication *target = targets.firstObject;
        reply(target.active || [target activateWithOptions:0] ? "Switched apps." : "Could not switch apps.");
        return;
    }
    if (app.activationPolicy != NSApplicationActivationPolicyRegular || start.pid == getpid() ||
        !app.bundleIdentifier || [@[
            @"com.apple.systempreferences", @"com.apple.passwords", @"com.apple.keychainaccess",
            @"com.apple.securityagent", @"com.apple.loginwindow"
        ] containsObject:app.bundleIdentifier.lowercaseString]) {
        reply("Switch to a different app before giving that desktop command.");
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool {
          reply(execute(start, op, value, pointer, active, mark));
      }
    });
}
