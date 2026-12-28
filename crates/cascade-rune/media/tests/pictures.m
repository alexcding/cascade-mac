// The fixture handles every request in this session. No network or account.
#import <Foundation/Foundation.h>
void cascade_picture(NSURLSession *,const char *,void (^)(const uint8_t *,NSUInteger));
@interface PictureProtocol : NSURLProtocol
@end
@implementation PictureProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {return YES;}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {return request;}
- (void)stopLoading {}
- (void)startLoading {
    NSURL *url=self.request.URL;
    NSString *name=url.lastPathComponent;
    NSDictionary *headers=@{@"Content-Type":[name isEqual:@"text"] ? @"text/html" : @"image/png",
                           @"Content-Length":[name isEqual:@"large"] ? @"20000000" : @"3"};
    NSHTTPURLResponse *response=[[NSHTTPURLResponse alloc] initWithURL:url statusCode:[name isEqual:@"error"]?404:200 HTTPVersion:@"HTTP/1.1" headerFields:headers];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:[@"PNG" dataUsingEncoding:NSUTF8StringEncoding]];
    [self.client URLProtocolDidFinishLoading:self];
}
@end
int main(void){
    @autoreleasepool {
        NSURLSessionConfiguration *config=NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.protocolClasses=@[PictureProtocol.class];
        NSURLSession *session=[NSURLSession sessionWithConfiguration:config];
        for (NSString *name in @[@"avatar",@"text",@"error",@"large",@"host"]){
            NSString *address=[name isEqual:@"host"]?@"https://fixture.invalid/avatar":[@"https://avatars.githubusercontent.com/" stringByAppendingString:name];
            dispatch_semaphore_t gate=dispatch_semaphore_create(0);
            __block BOOL ok=NO;
            cascade_picture(session,address.UTF8String,^(const uint8_t *bytes,NSUInteger length){
                ok=[name isEqual:@"avatar"] ? length==3 && memcmp(bytes,"PNG",3)==0 : length==0;
                dispatch_semaphore_signal(gate);
            });
            if(dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 4*NSEC_PER_SEC)) || !ok){
                fprintf(stderr,"Failed %s\n",name.UTF8String);
                return 1;
            }
        }
        [session invalidateAndCancel];
        puts("Image data, MIME type, HTTP status, size and host checks passed");
    }
    return 0;
}
