#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/IOKitLib.h>

// Private macOS telemetry API. Audit tool only, never linked into Aroha.
extern CFMutableDictionaryRef IOReportCopyChannelsInGroup(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
extern void IOReportMergeChannels(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
extern CFTypeRef IOReportCreateSubscription(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
extern CFDictionaryRef IOReportCreateSamples(CFTypeRef, CFMutableDictionaryRef, CFTypeRef);
extern CFDictionaryRef IOReportCreateSamplesDelta(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
extern NSString *IOReportChannelGetChannelName(NSDictionary *);
extern NSString *IOReportChannelGetGroup(NSDictionary *);
extern NSString *IOReportChannelGetSubGroup(NSDictionary *);
extern NSString *IOReportChannelGetUnitLabel(NSDictionary *);
extern int64_t IOReportSimpleGetIntegerValue(NSDictionary *, int);
extern int32_t IOReportStateGetCount(NSDictionary *);
extern NSString *IOReportStateGetNameForIndex(NSDictionary *, int);
extern int64_t IOReportStateGetResidency(NSDictionary *, int);

static void inspect(NSArray *rows) {
    for (NSDictionary *row in rows) {
        NSString *name = IOReportChannelGetChannelName(row), *group = IOReportChannelGetGroup(row);
        printf("%s\t%s\t%s\t%s\t", group.UTF8String, IOReportChannelGetSubGroup(row).UTF8String,
               name.UTF8String, IOReportChannelGetUnitLabel(row).UTF8String);
        if ([group isEqualToString:@"Energy Model"]) {
            printf("%lld", IOReportSimpleGetIntegerValue(row, 0));
        } else {
            for (int i = 0; i < IOReportStateGetCount(row); ++i)
                printf(" %s:%lld", IOReportStateGetNameForIndex(row, i).UTF8String,
                       IOReportStateGetResidency(row, i));
        }
        puts("");
    }
}

static NSDictionary *snapshot(io_service_t battery) {
    if (!battery) return nil;
    return CFBridgingRelease(IORegistryEntryCreateCFProperty(
        battery, CFSTR("PowerTelemetryData"), kCFAllocatorDefault, 0));
}

static NSData *frequencies(void) {
    io_service_t pmgr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("pmgr"));
    if (!pmgr) return nil;
    NSData *table = CFBridgingRelease(IORegistryEntryCreateCFProperty(
        pmgr, CFSTR("voltage-states9"), kCFAllocatorDefault, 0));
    IOObjectRelease(pmgr);
    return table;
}

static double unitScale(NSString *unit) {
    if ([unit isEqualToString:@"mJ"]) return 1e-3;
    if ([unit isEqualToString:@"uJ"]) return 1e-6;
    if ([unit isEqualToString:@"nJ"]) return 1e-9;
    if ([unit isEqualToString:@"J"]) return 1;
    return NAN;
}

static void sample(NSArray *rows, NSData *table, NSDictionary *battery, double host, double duration) {
    double cpu = NAN, gpu = NAN, ram = NAN, ane = NAN, busy = NAN, mhz = NAN, decoder = NAN;
    double c = NAN, g = NAN, r = NAN, a = NAN;
    for (NSDictionary *row in rows) {
        NSString *group = IOReportChannelGetGroup(row), *name = IOReportChannelGetChannelName(row);
        if ([group isEqualToString:@"Energy Model"]) {
            int64_t raw = IOReportSimpleGetIntegerValue(row, 0);
            if (raw < 0) continue;
            double watts = raw * unitScale(IOReportChannelGetUnitLabel(row)) / duration;
            if ([name isEqualToString:@"CPU Energy"]) { cpu = watts; c = raw; }
            if ([name isEqualToString:@"GPU Energy"]) { gpu = watts; g = raw; }
            if ([name isEqualToString:@"DRAM"]) { ram = watts; r = raw; }
            if ([name isEqualToString:@"ANE"]) { ane = watts; a = raw; }
            if ([name isEqualToString:@"VDEC"]) decoder = watts;
        } else if ([group isEqualToString:@"GPU Stats"] && [name isEqualToString:@"GPUPH"]) {
            double total = 0, active = 0, weighted = 0;
            const uint32_t *pairs = table.bytes;
            for (int i = 0; i < IOReportStateGetCount(row); ++i) {
                int64_t ticks = IOReportStateGetResidency(row, i);
                if (ticks <= 0) continue;
                total += ticks;
                NSString *state = IOReportStateGetNameForIndex(row, i);
                if (![state hasPrefix:@"P"]) continue;
                NSInteger index = [state substringFromIndex:1].integerValue;
                active += ticks;
                if (index <= 0 || index >= (NSInteger)(table.length / 8) || !pairs[2 * index]) {
                    weighted = NAN;
                } else {
                    weighted += ticks * (pairs[2 * index] / 1e6);
                }
            }
            if (total > 0) busy = 100 * active / total;
            if (active > 0) mhz = weighted / active;
        }
    }
    double system = battery[@"SystemLoad"] ? [battery[@"SystemLoad"] longLongValue] / 1000. : NAN;
    const char *thermal = "unknown";
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: thermal = "nominal"; break;
        case NSProcessInfoThermalStateFair: thermal = "fair"; break;
        case NSProcessInfoThermalStateSerious: thermal = "serious"; break;
        case NSProcessInfoThermalStateCritical: thermal = "critical"; break;
    }
    printf("%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.3f,%.3f,%s,%.6f,%.0f,%.0f,%.0f,%.0f,%lld,%lld\n",
           host, duration, cpu, gpu, ram, ane, system, busy, mhz, thermal, decoder, c, g, r, a,
           [battery[@"AccumulatedSystemLoad"] longLongValue], [battery[@"SystemLoadAccumulatorCount"] longLongValue]);
    fflush(stdout);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) { fprintf(stderr, "usage: sample SECONDS | --channels\n"); return 1; }
        bool inventory = !strcmp(argv[1], "--channels");
        int seconds = inventory ? 1 : atoi(argv[1]);
        if (seconds < 1) return 1;
        CFMutableDictionaryRef channels = IOReportCopyChannelsInGroup(CFSTR("Energy Model"), NULL, 0, 0, 0);
        if (!channels) return 2;
        CFMutableDictionaryRef gpu = IOReportCopyChannelsInGroup(CFSTR("GPU Stats"), CFSTR("GPU Performance States"), 0, 0, 0);
        if (gpu) {
            IOReportMergeChannels(channels, gpu, NULL);
            CFRelease(gpu);
        }
        CFMutableDictionaryRef cpu = IOReportCopyChannelsInGroup(CFSTR("CPU Stats"), CFSTR("CPU Core Performance States"), 0, 0, 0);
        if (cpu) {
            IOReportMergeChannels(channels, cpu, NULL);
            CFRelease(cpu);
        }
        CFMutableDictionaryRef active = NULL;
        CFTypeRef sub = IOReportCreateSubscription(NULL, channels, &active, 0, NULL);
        if (!sub || !active) return 3;
        io_service_t battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
        NSData *table = frequencies();
        if (!inventory) {
            puts("host_s,dt_s,cpu_w,gpu_w,dram_w,ane_w,system_w,gpu_busy_pct,gpu_active_mhz,thermal,vdec_w,cpu_mj,gpu_nj,dram_mj,ane_mj,system_accum_mw,system_count");
            fflush(stdout);
        }
        CFDictionaryRef before = IOReportCreateSamples(sub, active, NULL);
        if (!before) return 4;
        double start = CACurrentMediaTime(), last = start;
        for (int i=1; i<=seconds; ++i) @autoreleasepool {
            double wait = start + i - CACurrentMediaTime();
            if (wait > 0) [NSThread sleepForTimeInterval:wait];
            CFDictionaryRef after = IOReportCreateSamples(sub, active, NULL);
            double host = CACurrentMediaTime();
            if (!after) return 5;
            NSDictionary *delta = CFBridgingRelease(IOReportCreateSamplesDelta(before, after, NULL));
            if (!delta[@"IOReportChannels"]) return 6;
            if (inventory) inspect(delta[@"IOReportChannels"]);
            else sample(delta[@"IOReportChannels"], table, snapshot(battery), host, host-last);
            CFRelease(before);
            before = after;
            last = host;
        }
        if (battery) IOObjectRelease(battery);
        CFRelease(before);
        CFRelease(sub);
        CFRelease(active);
        CFRelease(channels);
    }
}
