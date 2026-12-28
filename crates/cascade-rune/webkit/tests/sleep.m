// macOS 26+. Compile this file together with src/sleep.m and link Cocoa and WebKit.
// The in-memory page has no network dependencies or persistent website data.
#import <WebKit/WebKit.h>
#import <Cocoa/Cocoa.h>

void cascade_web_prepare_sleep(WKWebView *view, void (^ready)(NSData *));
void cascade_web_restore_storage(WKWebView *view, NSData *storage);

static BOOL until(NSTimeInterval seconds, BOOL (^predicate)(void)) {
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!predicate() && end.timeIntervalSinceNow>0)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    return predicate();
}
static void check(BOOL pass, const char *message) {
    if (!pass) {fprintf(stderr,"%s\n",message); exit(1);}
}
static void load(WKWebView *view, NSString *html) {
    [view loadHTMLString:html baseURL:[NSURL URLWithString:@"https://fixture.invalid/"]];
    check(until(10, ^{return (BOOL)(view.URL && !view.loading);}),"Page load timed out");
}
int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
        config.websiteDataStore=WKWebsiteDataStore.nonPersistentDataStore;
        WKWebView *view=[[WKWebView alloc] initWithFrame:NSMakeRect(0,0,640,480) configuration:config];
        load(view, @"<main>Read only</main><script>sessionStorage.fixture='kept'</script>");
        __block NSData *saved=nil;
        cascade_web_prepare_sleep(view, ^(NSData *storage){saved=storage;});
        check(until(5, ^{return (BOOL)(saved!=nil);}),"Read-only page did not sleep");
        WKWebView *other=[[WKWebView alloc] initWithFrame:view.frame configuration:config];
        cascade_web_restore_storage(other,saved);
        load(other, @"<main>Restored</main>");
        __block BOOL restored=NO;
        [other evaluateJavaScript:@"sessionStorage.fixture" completionHandler:^(id value, NSError *error){
            restored=!error && [value isEqual:@"kept"];
        }];
        check(until(5, ^{return restored;}),"Session storage did not survive");
        for (NSString *html in @[@"<textarea>unsent</textarea>",@"<video></video>",@"<div contenteditable>draft</div>",@"<iframe></iframe>"]) {
            load(view,html);
            __block BOOL slept=NO;
            cascade_web_prepare_sleep(view, ^(NSData *storage){slept=YES;});
            check(!until(0.4,^{return slept;}),"Protected page slept");
        }
        puts("WebKit storage, text fields, media, editable content and frames passed");
    }
    return 0;
}
