// One ephemeral session per open pull request. Never forward browser cookies,
// credentials, redirects, or response bodies larger than the native limit.
#import <Foundation/Foundation.h>
static const NSUInteger limit = 20000000;
typedef void (^Picture)(const uint8_t *, NSUInteger);

@interface CascadePicture : NSObject <NSURLSessionDataDelegate>
@property(nonatomic,copy) Picture done;
@property(nonatomic,strong) NSMutableData *body;
@end

@implementation CascadePicture
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))completion {
    completion(nil);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
 didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    BOOL ok = [response isKindOfClass:NSHTTPURLResponse.class]
        && ((NSHTTPURLResponse *)response).statusCode == 200
        && [response.MIMEType hasPrefix:@"image/"]
        && response.expectedContentLength < (int64_t)limit;
    if (ok) self.body = [NSMutableData data];
    completion(ok ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if (!self.body || data.length >= limit - self.body.length) {
        self.body = nil;
        [task cancel];
    } else {
        [self.body appendData:data];
    }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSData *data = error ? nil : self.body;
    self.done(data.bytes, data.length);
    self.body = nil;
    self.done = nil;
}
@end

void *cascade_pictures_new(void) {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.HTTPShouldSetCookies = NO;
    config.HTTPCookieStorage = nil;
    config.URLCredentialStorage = nil;
    config.URLCache = nil;
    config.HTTPMaximumConnectionsPerHost = 3;
    config.timeoutIntervalForRequest = 20;
    config.timeoutIntervalForResource = 40;
    return (__bridge_retained void *)[NSURLSession sessionWithConfiguration:config];
}

void cascade_picture(NSURLSession *session, const char *address, Picture done) {
    NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:address]];
    if (![url.scheme.lowercaseString isEqualToString:@"https"] ||
        ![url.host.lowercaseString hasSuffix:@".githubusercontent.com"] ||
        (url.port && url.port.integerValue != 443) || url.user || url.password) {
        done(NULL,0);
        return;
    }
    CascadePicture *delegate = [CascadePicture new];
    delegate.done = done;
    NSURLSessionDataTask *task = [session dataTaskWithURL:url];
    task.delegate = delegate;
    [task resume];
}

void cascade_pictures_stop(void *ptr) {
    NSURLSession *session = (__bridge_transfer NSURLSession *)ptr;
    [session invalidateAndCancel];
}
