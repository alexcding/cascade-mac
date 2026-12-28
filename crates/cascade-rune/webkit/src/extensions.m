// One controller per Rune window. No extension code is loaded before the user opts in.
#import <WebKit/WebKit.h>
#import <Security/Security.h>

@interface CascadeExtensions : NSObject
@property(nonatomic,strong) WKWebExtensionController *controller;
@property(nonatomic,strong) WKWebExtensionContext *context;
@end
@implementation CascadeExtensions
@end

void *cascade_extensions_new(void) {
    CascadeExtensions *host = [CascadeExtensions new];
    host.controller = [WKWebExtensionController new];
    return (__bridge_retained void *)host;
}

void cascade_extensions_attach(CascadeExtensions *host, WKWebViewConfiguration *config) {
    config.webExtensionController = host.controller;
}

// Do not grant access to pages to an arbitrary local bundle with the same identifier.
static BOOL signedApp(NSURL *url) {
    SecStaticCodeRef code = NULL;
    SecRequirementRef requirement = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &code)) return NO;
    OSStatus status = SecRequirementCreateWithString(
        CFSTR("identifier \"net.raymondhill.uBlock-Origin-Lite\" and anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists"),
        kSecCSDefaultFlags, &requirement);
    if (!status) status = SecStaticCodeCheckValidity(code, kSecCSCheckNestedCode, requirement);
    if (requirement) CFRelease(requirement);
    CFRelease(code);
    return status == errSecSuccess;
}

void cascade_extensions_set(CascadeExtensions *host, int enable, void (^done)(int)) {
    if (!enable) {
        if (host.context && ![host.controller unloadExtensionContext:host.context error:NULL]) {
            done(4);
            return;
        }
        host.context = nil;
        done(0);
        return;
    }
    if (host.context) { done(0); return; }
    NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"net.raymondhill.uBlock-Origin-Lite"];
    if (!url) { done(1); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL valid = signedApp(url);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!valid) { done(2); return; }
            NSURL *folder = [url URLByAppendingPathComponent:@"Contents/PlugIns"];
            for (NSURL *plugin in [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil options:0 error:NULL]) {
                if (![plugin.pathExtension isEqualToString:@"appex"]) continue;
                NSBundle *bundle = [NSBundle bundleWithURL:plugin];
                NSString *kind = bundle.infoDictionary[@"NSExtension"][@"NSExtensionPointIdentifier"];
                if (![kind isEqualToString:@"com.apple.Safari.web-extension"]) continue;
                [WKWebExtension extensionWithAppExtensionBundle:bundle completionHandler:^(WKWebExtension *extension, NSError *error) {
                    if (!extension || error) { done(3); return; }
                    WKWebExtensionContext *context = [WKWebExtensionContext contextForExtension:extension];
                    for (WKWebExtensionPermission permission in extension.requestedPermissions)
                        [context setPermissionStatus:WKWebExtensionContextPermissionStatusGrantedExplicitly forPermission:permission];
                    for (WKWebExtensionMatchPattern *match in extension.allRequestedMatchPatterns)
                        [context setPermissionStatus:WKWebExtensionContextPermissionStatusGrantedExplicitly forMatchPattern:match];
                    if (![host.controller loadExtensionContext:context error:NULL]) { done(3); return; }
                    host.context = context;
                    done(0);
                }];
                return;
            }
            done(3);
        });
    });
}
