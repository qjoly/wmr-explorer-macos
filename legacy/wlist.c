#include <ApplicationServices/ApplicationServices.h>
#include <stdio.h>
int main() {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    CFIndex n = CFArrayGetCount(list);
    printf("%ld fenêtres on-screen:\n", (long)n);
    for (CFIndex i = 0; i < n; i++) {
        NSDictionary *d = (NSDictionary *)CFArrayGetValueAtIndex(list, i);
        printf("  pid=%@ '%@' bounds=%@\n", d[@"kCGWindowOwnerPID"], d[@"kCGWindowName"], d[@"kCGWindowBounds"]);
    }
    return 0;
}
