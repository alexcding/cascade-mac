// Loaded only by the benchmark. Track presentation, including dropped drawables,
// without changing either renderer or recording the window's contents.
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <libproc.h>
#import <sys/resource.h>

static NSMutableArray<NSNumber *> *times;
static id (*next)(id, SEL);
static id observe(id layer, SEL selector) {
    id<CAMetalDrawable> drawable = next(layer, selector);
    [drawable addPresentedHandler:^(id<MTLDrawable> frame) {
        @synchronized (times) { [times addObject:@(frame.presentedTime)]; }
    }];
    return drawable;
}
void monitor(void) {
    times = [NSMutableArray new];
    Method m = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    next = (void *)method_setImplementation(m, (IMP)observe);
}
void reportFrames(double start, double end) {
    NSMutableArray *gaps = [NSMutableArray new];
    int drops = 0, late = 0;
    double last = 0;
    @synchronized (times) {
        for (NSNumber *number in times) {
            double t = number.doubleValue;
            if (t == 0) { drops++; continue; }
            if (t < start || t > end) continue;
            if (last) {
                double ms = (t - last) * 1000;
                [gaps addObject:@(ms)];
                late += ms > 25;
            }
            last = t;
        }
    }
    [gaps sortUsingSelector:@selector(compare:)];
    unsigned long n = gaps.count;
    if (n < 539) { fprintf(stderr, "Not enough frames. Keep the display awake and the window visible.\n"); exit(1); }
    printf("presented %lu fps %.2f gap_ms p50 %.2f p95 %.2f p99 %.2f max %.2f over25 %d zeroTime %d\n",
           n+1, (n+1)/(end-start), [gaps[n/2] doubleValue], [gaps[n*95/100] doubleValue],
           [gaps[n*99/100] doubleValue], [gaps.lastObject doubleValue], late, drops);
}
double cpuMs(void) {
    struct rusage r;
    getrusage(RUSAGE_SELF, &r);
    return (r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000. + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1000.;
}
double footprint(void) {
    struct rusage_info_v4 r = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r)) abort();
    return r.ri_phys_footprint / 1048576.;
}
