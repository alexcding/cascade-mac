#import <AppKit/AppKit.h>

typedef void (*LinkReply)(const char *);
@interface CascadeLinks : NSObject
@property(assign) LinkReply reply;
@end
@implementation CascadeLinks
- (void)open:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)answer {
    (void)answer;
    NSString *url = [event paramDescriptorForKeyword:keyDirectObject].stringValue;
    if (url) self.reply(url.UTF8String);
}
@end
// Installed before the app runs, so the link that launched it is heard too.
void cascade_links(LinkReply reply) {
    static CascadeLinks *links;
    links = [CascadeLinks new];
    links.reply = reply;
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:links
                                                     andSelector:@selector(open:reply:)
                                                   forEventClass:kInternetEventClass
                                                      andEventID:kAEGetURL];
}
// Seconds since the person last moved, clicked, scrolled or typed, in any app.
double cascade_idle(void) {
    CGEventType kinds[] = {kCGEventKeyDown,        kCGEventFlagsChanged,     kCGEventMouseMoved,
                           kCGEventLeftMouseDown,  kCGEventRightMouseDown,   kCGEventScrollWheel,
                           kCGEventLeftMouseDragged};
    double least = DBL_MAX;
    for (size_t i = 0; i < sizeof kinds / sizeof *kinds; i++)
        least = MIN(least, CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kinds[i]));
    return least;
}
// The person's language for this app, of those it has. NULL when English comes first.
const char *cascade_language(const char *offered) {
    NSArray *names = [[@(offered) componentsSeparatedByString:@","] arrayByAddingObject:@"en"];
    NSString *first = [NSBundle preferredLocalizationsFromArray:names
                                                 forPreferences:NSLocale.preferredLanguages].firstObject;
    return first && ![first isEqualToString:@"en"] ? strdup(first.UTF8String) : NULL;
}

// This app's own controls, read as VoiceOver reads them. Main thread only.
static NSMutableArray<NSDictionary *> *seen;
static NSString *text(id node, SEL sel) {
    if (![node respondsToSelector:sel]) return @"";
    id (*get)(id, SEL) = (id (*)(id, SEL))[node methodForSelector:sel];
    id value = get(node, sel);
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return [value isKindOfClass:NSString.class] ? value : @"";
}
static NSString *name(id node) {
    NSString *label = text(node, @selector(accessibilityLabel));
    return label.length ? label : text(node, @selector(accessibilityTitle));
}
static void walk(id node, NSWindow *window, int depth, NSString *within) {
    if (depth > 60 || seen.count >= 1500) return;
    // A web page answers for itself, and nothing in one is offered.
    if ([NSStringFromClass([node class]) hasPrefix:@"WK"]) return;
    NSString *role = text(node, @selector(accessibilityRole)), *subrole = text(node, @selector(accessibilitySubrole));
    NSString *key = text(node, @selector(accessibilityIdentifier));
    if ([subrole isEqualToString:@"AXDialog"] || [subrole isEqualToString:@"AXSystemDialog"]) within = @"dialog";
    static NSSet *roles;
    if (!roles)
        roles = [NSSet setWithArray:@[
            @"AXButton", @"AXCheckBox", @"AXRadioButton", @"AXTextField", @"AXTextArea", @"AXLink", @"AXPopUpButton",
            @"AXMenuButton", @"AXComboBox", @"AXRow", @"AXCell"
        ]];
    if ([roles containsObject:role]) {
        BOOL enabled = ![node respondsToSelector:@selector(isAccessibilityEnabled)] || [node isAccessibilityEnabled];
        NSRect f = [node respondsToSelector:@selector(accessibilityFrame)] ? [node accessibilityFrame] : NSZeroRect;
        if (enabled && NSIntersectsRect(f, window.frame) && f.size.width > 1) {
            BOOL secret = [subrole isEqualToString:@"AXSecureTextField"];
            [seen addObject:@{
                @"node" : node,
                @"row" : @{
                    @"role" : role,
                    @"key" : key,
                    @"label" : name(node),
                    @"value" : secret ? @"(hidden)" : text(node, @selector(accessibilityValue)),
                    @"secret" : @(secret),
                    @"within" : within,
                    @"window" : window.title ?: @"",
                    @"x" : @((int)(f.origin.x - window.frame.origin.x)),
                    @"y" : @((int)(NSMaxY(window.frame) - NSMaxY(f))),
                }
            }];
        }
    }
    if (![node respondsToSelector:@selector(accessibilityChildren)]) return;
    for (id child in [node accessibilityChildren]) walk(child, window, depth + 1, key.length ? key : within);
}
// A JSON list the caller frees. The first ask may find little: the tree is built once it is asked for.
char *cascade_elements(void) {
    seen = [NSMutableArray new];
    for (NSWindow *window in NSApp.orderedWindows)
        if (window.isVisible && window.contentView && window.styleMask & NSWindowStyleMaskTitled)
            walk(window.contentView, window, 0, @"");
    NSData *data = [NSJSONSerialization dataWithJSONObject:[seen valueForKey:@"row"] options:0 error:nil];
    NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
    return strdup(json.UTF8String);
}
// Works the element last listed at `index`, if it is still the one named. `words` types in place of a press.
bool cascade_work_element(size_t index, const char *label, const char *words) {
    if (index >= seen.count) return false;
    id node = seen[index][@"node"];
    if (![name(node) isEqualToString:@(label)]) return false;
    if (words) {
        if (![node respondsToSelector:@selector(setAccessibilityValue:)]) return false;
        if ([node respondsToSelector:@selector(setAccessibilityFocused:)]) [node setAccessibilityFocused:YES];
        [node setAccessibilityValue:@(words)];
        return true;
    }
    return [node respondsToSelector:@selector(accessibilityPerformPress)] && [node accessibilityPerformPress];
}
void cascade_on_main(void *context, void (*work)(void *)) {
    dispatch_sync_f(dispatch_get_main_queue(), context, work);
}
