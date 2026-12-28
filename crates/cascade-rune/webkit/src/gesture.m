// Browser input is delivered to this one WKWebView. No system pointer,
// application event queue, synthetic keyboard or user-supplied script.
#import <WebKit/WebKit.h>
#import <math.h>

bool cascade_web_gesture(WKWebView *view, double x, double y, bool tap, double dx, double dy, double zoom) {
    if (!NSThread.isMainThread || !view || view.isLoading ||
        !(x >= 0 && x < 1 && y >= 0 && y < 1) ||
        !(fabs(dx) <= 2 && fabs(dy) <= 2 && zoom >= 0.1 && zoom <= 10)) return false;
    CGSize size = view.bounds.size;
    if (size.width < 1 || size.height < 1) return false;
    CGPoint location = CGPointMake(x * size.width, (view.isFlipped ? y : 1 - y) * size.height);
    if (tap && view.window) {
        // Hit-test WebKit's content, including an embedded cross-origin frame.
        NSWindow *window = view.window;
        CGPoint point = [view convertPoint:location toView:nil];
        NSTimeInterval timestamp = NSProcessInfo.processInfo.systemUptime;
        NSEvent *(^event)(NSEventType) = ^(NSEventType type) {
            return [NSEvent mouseEventWithType:type location:point modifierFlags:0 timestamp:timestamp
                windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
        };
        NSEvent *down = event(NSEventTypeLeftMouseDown), *up = event(NSEventTypeLeftMouseUp);
        if (!down || !up) return false;
        [view mouseDown:down];
        [view mouseUp:up];
        return true;
    }
    if (tap) {
        // An unmounted tab has no window coordinates. Do not guess a window or
        // send events to the currently visible tab.
        [view callAsyncJavaScript:
            @"const node = document.elementFromPoint(innerWidth*x,innerHeight*y);"
             "if (node && typeof node.click==='function') node.click();"
            arguments:@{@"x":@(x),@"y":@(y)} inFrame:nil
            inContentWorld:WKContentWorld.defaultClientWorld completionHandler:nil];
        return true;
    }
    if (zoom != 1) {
        CGFloat next = fmin(4, fmax(1, view.magnification * zoom));
        [view setMagnification:next centeredAtPoint:location];
    }
    if (dx || dy) {
        // A vertical swipe in a nested scroller should not move the outer
        // document at the same time. Units are fractions of the viewport.
        [view callAsyncJavaScript:
            @"const target = document.elementFromPoint(x*innerWidth,y*innerHeight);"
             "function move(axis,by){"
             " const vertical = axis==='Y', span=vertical?'Height':'Width', offset=vertical?'scrollTop':'scrollLeft';"
             " for(let e=target; e; e=e.parentElement) {"
             "   const room=e['scroll'+span]-e['client'+span];"
             "   if(room<=0 || !['auto','scroll'].includes(getComputedStyle(e)['overflow'+axis])) continue;"
             "   if(scale>1 && (by<0?e[offset]<=0:e[offset]>=room-1)) continue;"
             "   e.scrollBy(vertical?0:by,vertical?by:0); return;"
             " }"
             " window.scrollBy(vertical?0:by,vertical?by:0);"
             "}"
             "if(dy) move('Y',dy*innerHeight);"
             "if(dx && (scale>1 || Math.abs(dx*innerWidth)>Math.abs(dy*innerHeight))) move('X',dx*innerWidth);"
            arguments:@{@"x":@(x),@"y":@(y),@"dx":@(dx),@"dy":@(dy),@"scale":@(view.magnification)}
            inFrame:nil inContentWorld:WKContentWorld.defaultClientWorld completionHandler:nil];
    }
    return true;
}
