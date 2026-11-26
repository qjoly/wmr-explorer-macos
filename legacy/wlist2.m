#import <Foundation/Foundation.h>
#import <ApplicationServices/ApplicationServices.h>
int main() {
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
        for (NSDictionary *d in (__bridge NSArray *)list) {
            NSNumber *pid = d[@"kCGWindowOwnerPID"];
            NSDictionary *b = d[@"kCGWindowBounds"];
            if ([b[@"Width"] intValue] > 2000)
                NSLog(@"win#=%@ pid=%@ '%@' %@", d[@"kCGWindowNumber"], pid, d[@"kCGWindowName"], b);
        }
    }
    return 0;
}
