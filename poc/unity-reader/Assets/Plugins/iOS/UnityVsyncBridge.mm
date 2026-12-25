#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>
#import <os/lock.h>
#import <mach/mach.h>
#import <UIKit/UIScreen.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>

static const int kVsyncCapacity = 4096;
static double gVsyncIntervals[kVsyncCapacity];
static double gVsyncTimestamps[kVsyncCapacity];
static double gVsyncFrameTimestamps[kVsyncCapacity];
static int gVsyncWrite = 0;
static int gVsyncRead = 0;
static os_unfair_lock gVsyncLock = OS_UNFAIR_LOCK_INIT;
static CADisplayLink *gDisplayLink = nil;
static double gLastTimestamp = 0;

@interface BookqVsyncTarget : NSObject
@end

@implementation BookqVsyncTarget
- (void)tick:(CADisplayLink *)link {
    if (gLastTimestamp <= 0) {
        gLastTimestamp = link.timestamp;
        return;
    }
    double dt = link.timestamp - gLastTimestamp;
    gLastTimestamp = link.timestamp;
    os_unfair_lock_lock(&gVsyncLock);
    int next = (gVsyncWrite + 1) % kVsyncCapacity;
    if (next == gVsyncRead) {
        // Full: the new sample overwrites the oldest one.
        gVsyncRead = (gVsyncRead + 1) % kVsyncCapacity;
    }
    gVsyncIntervals[gVsyncWrite] = dt;
    // Event ordering needs callback receipt time, while interval placement
    // needs the monotonic frame clock. They are related but not interchangeable:
    // a backlog callback can be receipt-delayed across the input whose missed
    // frame it is reporting.
    gVsyncTimestamps[gVsyncWrite] = CACurrentMediaTime();
    gVsyncFrameTimestamps[gVsyncWrite] = link.timestamp;
    gVsyncWrite = next;
    os_unfair_lock_unlock(&gVsyncLock);
}
@end

static BookqVsyncTarget *gTarget = nil;


extern "C" int UnityMaxFramesPerSecond() {
    // Hardware maximum frame rate (120 on ProMotion, 60 on fixed-refresh
    // devices). Screen.currentResolution.refreshRateRatio is the *current*
    // opportunistic rate, which cannot serve as a measurement denominator.
    return (int)UIScreen.mainScreen.maximumFramesPerSecond;
}

extern "C" int UnitySimulatorBuilt() {
#if TARGET_OS_SIMULATOR
    // Compile-time fact: Unity iOS simulator players are always development
    // builds (documented platform constraint), so strict validation must
    // distinguish "simulator harness artifact" from "device measurement
    // artifact" rather than rejecting development unconditionally.
    return 1;
#else
    return 0;
#endif
}

extern "C" char *UnityLaunchArgsJoined() {
    // .NET/Unity iOS does not reliably forward argv into
    // Environment.GetCommandLineArgs(). NSProcessInfo still carries the real
    // devicectl launch arguments, so expose them through the native plugin.
    // Newline is a safe separator for the harness's ASCII key/value arguments.
    NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
    NSString *joined = [args componentsJoinedByString:@"\n"];
    const char *utf8 = [joined UTF8String];
    return utf8 ? strdup(utf8) : nullptr;
}

extern "C" void UnityLaunchArgsFree(char *ptr) {
    free(ptr);
}

static void UnityVsyncStartOnMain() {
    if (gDisplayLink != nil) return;
    gTarget = [BookqVsyncTarget new];
    gDisplayLink = [CADisplayLink displayLinkWithTarget:gTarget selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) {
        // The comparison contract fixes the requested ceiling at 120Hz;
        // Core Animation clamps this hint to what the current display and
        // power/thermal state can actually provide.
        gDisplayLink.preferredFrameRateRange = CAFrameRateRangeMake(30.0f, 120.0f, 120.0f);
    }
    [gDisplayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

extern "C" void UnityVsyncStart() {
    if (gDisplayLink != nil) return;
    if ([NSThread isMainThread]) {
        UnityVsyncStartOnMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ UnityVsyncStartOnMain(); });
    }
}

extern "C" int UnityVsyncRead(double *outIntervals, double *outTimestamps, double *outFrameTimestamps, int capacity) {
    if (!outIntervals || !outTimestamps || !outFrameTimestamps || capacity <= 0) return 0;
    int count = 0;
    os_unfair_lock_lock(&gVsyncLock);
    while (gVsyncRead != gVsyncWrite && count < capacity) {
        outIntervals[count] = gVsyncIntervals[gVsyncRead];
        outTimestamps[count] = gVsyncTimestamps[gVsyncRead];
        outFrameTimestamps[count] = gVsyncFrameTimestamps[gVsyncRead];
        count++;
        gVsyncRead = (gVsyncRead + 1) % kVsyncCapacity;
    }
    os_unfair_lock_unlock(&gVsyncLock);
    return count;
}

extern "C" bool UnityVsyncNativeActive() {
    return gDisplayLink != nil;
}

extern "C" double UnityVsyncNow() {
    return CACurrentMediaTime();
}

extern "C" void UnityVsyncStop() {
    CADisplayLink *link = gDisplayLink;
    gDisplayLink = nil;
    gTarget = nil;
    gLastTimestamp = 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        [link invalidate];
    });
}

extern "C" float UnityScreenLogicalHeight() {
    // Unity Screen.height is in physical pixels, while SwiftUI layout uses
    // logical points. Browse geometry parity must be specified in the same
    // logical unit space as the control app.
    return (float)UIScreen.mainScreen.bounds.size.height;
}

extern "C" float UnityScreenLogicalWidth() {
    return (float)UIScreen.mainScreen.bounds.size.width;
}

extern "C" uint64_t UnityPerfPhysFootprintBytes() {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    return result == KERN_SUCCESS ? (uint64_t)info.phys_footprint : 0;
}

extern "C" int UnityDeviceThermalState() {
    // NSProcessInfoThermalState: 0 nominal, 1 fair, 2 serious, 3 critical.
    // Recorded into perf artifacts so runs measured under thermal pressure
    // can be invalidated instead of silently contaminating arm comparisons.
    return (int)NSProcessInfo.processInfo.thermalState;
}

extern "C" bool UnityDeviceLowPowerMode() {
    return NSProcessInfo.processInfo.lowPowerModeEnabled;
}
