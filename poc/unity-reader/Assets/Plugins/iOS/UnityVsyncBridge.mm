#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>
#import <os/lock.h>
#import <mach/mach.h>
#import <stdint.h>

static const int kVsyncCapacity = 4096;
static double gVsyncIntervals[kVsyncCapacity];
static double gVsyncTimestamps[kVsyncCapacity];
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
    // Event ordering needs callback receipt time. link.timestamp is the frame
    // clock and can precede image-bound/input marks made just before this tick.
    gVsyncTimestamps[gVsyncWrite] = CACurrentMediaTime();
    gVsyncWrite = next;
    os_unfair_lock_unlock(&gVsyncLock);
}
@end

static BookqVsyncTarget *gTarget = nil;

extern "C" void UnityVsyncStart() {
    if (gDisplayLink != nil) return;
    dispatch_async(dispatch_get_main_queue(), ^{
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
    });
}

extern "C" int UnityVsyncRead(double *outIntervals, double *outTimestamps, int capacity) {
    if (!outIntervals || !outTimestamps || capacity <= 0) return 0;
    int count = 0;
    os_unfair_lock_lock(&gVsyncLock);
    while (gVsyncRead != gVsyncWrite && count < capacity) {
        outIntervals[count] = gVsyncIntervals[gVsyncRead];
        outTimestamps[count] = gVsyncTimestamps[gVsyncRead];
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

extern "C" uint64_t UnityPerfPhysFootprintBytes() {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    return result == KERN_SUCCESS ? (uint64_t)info.phys_footprint : 0;
}
