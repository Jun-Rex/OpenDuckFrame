#import "SPOfflineThrottle.h"
#import "SPOfflinePolicy.hpp"
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include <chrono>
#include <sys/mount.h>
#include <sys/sysctl.h>

using namespace sp::offline;

Throttle::Throttle(unsigned load, unsigned threads, Now clock, Reason reason, void (^changed)(NSString *))
    : load(load ?: 100), limit(threads), now(clock), reason(reason), changed(changed) {
    if (!now) now = [] { return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count(); };
}

double Throttle::rest(double busy, unsigned load) {
    return busy * (100 - load) / load;
}

dispatch_queue_t Throttle::queue() const {
    return dispatch_get_global_queue(load <= 30 ? QOS_CLASS_BACKGROUND : QOS_CLASS_UTILITY, 0);
}

NSString *Throttle::pauseReason(bool battery, bool hot) {
    // An export holds 2 to 4 GB. Going on while the system is out of memory can freeze the whole Mac.
    int pressure = 0;
    size_t size = sizeof(pressure);
    if (!sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nullptr, 0) && pressure >= 4)
        return @"memory";
    struct statfs swap;
    if (pressure >= 2 && !statfs(swapVolume, &swap) && int64_t(swap.f_bavail * swap.f_bsize) < swapMinimum) return @"disk";
    if (hot && NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) return @"hot";
    if (battery) {
        CFTypeRef info = IOPSCopyPowerSourcesInfo();
        if (info) {
            CFStringRef source = IOPSGetProvidingPowerSourceType(info);
            bool unplugged = source && CFEqual(source, CFSTR(kIOPSBatteryPowerValue));
            CFRelease(info);
            if (unplugged) return @"battery";
        }
    }
    return nil;
}

bool Throttle::begin() {
    std::unique_lock lock(mutex);
    while (!stopped) {
        const double current = now();
        if ((limit && active >= limit) || (load < 100 && active && current - started >= stretch)) {
            wake.wait(lock);
            continue;
        }
        if (!active && current < until) {
            wake.wait_for(lock, std::chrono::duration<double>(until - current));
            continue;
        }
        NSString *why = reason ? reason() : nil;
        if (paused != why && ![paused isEqual:why]) {
            paused = why;
            auto callback = changed;
            if (callback) dispatch_async(dispatch_get_main_queue(), ^{ callback(why); });
        }
        if (!why) {
            if (!active++) started = current;
            return true;
        }
        wake.wait_for(lock, std::chrono::seconds(1));
    }
    return false;
}

void Throttle::end() {
    std::lock_guard lock(mutex);
    if (!--active) until = now() + rest(now() - started, load);
    wake.notify_all();
}

void Throttle::cancel() {
    std::lock_guard lock(mutex);
    stopped = true;
    wake.notify_all();
}
