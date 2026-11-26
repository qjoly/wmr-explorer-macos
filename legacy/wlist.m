#import <Foundation/Foundation.h>
#import <ApplicationServices/ApplicationServices.h>
int main() {
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
        NSArray *a = (__bridge NSArray *)list;
        NSLog(@"%lu fenêtres on-screen", (unsigned long)a.count);
        for (NSDictionary *d in a)
            NSLog(@"  pid=%@ name='%@' bounds=%@", d[@"kCGWindowOwnerPID"], d[@"kCGWindowName"], d[@"kCGWindowBounds"]);
    }
    return 0;
}
