#import <Foundation/Foundation.h>
#import <Sparkle/Sparkle.h>

static BOOL configured(NSDictionary *info, NSURL *bundle) {
    NSString *feed = info[@"SUFeedURL"], *key = info[@"SUPublicEDKey"];
    if (![feed isKindOfClass:NSString.class] || ![key isKindOfClass:NSString.class]) return NO;
    NSURLComponents *url = [NSURLComponents componentsWithString:feed];
    if (![url.scheme isEqual:@"https"] || !url.host.length || url.user || url.password || url.fragment) return NO;
    if ([[NSData alloc] initWithBase64EncodedString:key options:0].length != 32) return NO;
    NSURL *helper = [bundle URLByAppendingPathComponent:@"Contents/Helpers/cascade-ptyd"];
    return [bundle.pathExtension isEqual:@"app"] &&
        [NSFileManager.defaultManager isExecutableFileAtPath:helper.path];
}

// Sparkle owns the update cycle. Observe availability instead of polling from Rune.
@interface CascadeUpdates : NSObject
@property(nonatomic, strong) SPUStandardUpdaterController *controller;
@property(nonatomic, copy) void (^changed)(int);
@end
@implementation CascadeUpdates
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object
                      change:(NSDictionary *)changes context:(void *)context {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.changed(self.controller.updater.canCheckForUpdates);
    });
}
@end

static CascadeUpdates *updates;

void cascade_updates_start(void (^changed)(int)) {
    if (!NSThread.isMainThread || updates) return;
    NSBundle *app = NSBundle.mainBundle;
    if (!configured(app.infoDictionary, app.bundleURL)) return;
    SPUStandardUpdaterController *controller = [[SPUStandardUpdaterController alloc]
        initWithStartingUpdater:NO updaterDelegate:nil userDriverDelegate:nil];
    NSError *error = nil;
    if (![controller.updater startUpdater:&error]) {
        NSLog(@"Cannot start the updater. %@", error.localizedDescription);
        return;
    }
    updates = [CascadeUpdates new];
    updates.controller = controller;
    updates.changed = changed;
    [controller.updater addObserver:updates forKeyPath:@"canCheckForUpdates"
                            options:NSKeyValueObservingOptionInitial | NSKeyValueObservingOptionNew context:NULL];
}

void cascade_updates_check(void) {
    if (NSThread.isMainThread && updates.controller.updater.canCheckForUpdates)
        [updates.controller checkForUpdates:nil];
}
