// Alert-only floating resource HUD pill (libs/switchblade_host/mac/mac_hud.m):
// Lightweight 5 s background counter check with zero AppKit work under normal load;
// smoothly fades in a click-through frosted pill on CPU/temp/memory spikes or manual toggle.
#if !__has_feature(objc_arc)
#error "libs/switchblade_host/mac requires -fobjc-arc"
#endif

#include "desktop_internal.h"
#include "mac_tweaks.h"

#import <Cocoa/Cocoa.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/processor_info.h>
#include <math.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define MAC_HUD_MAX_CORES 64u

typedef struct {
    uint64_t busy;
    uint64_t total;
    uint64_t net_rx;
    uint64_t net_tx;
    uint64_t mono_ns;
    bool has_prev;
    int cpu_high_streak;
    int normal_streak;
    bool spike_visible;
} HudSampleState;

static os_unfair_lock g_hud_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_source_t g_hud_timer = NULL;
static int g_hud_timer_poll_secs = 0;
static HudSampleState g_hud_st = { 0 };
static _Atomic bool g_hud_pinned = false;

// Main-thread only AppKit HUD objects (allocated lazily on first show).
static NSPanel *g_hud_panel = nil;
static NSTextField *g_hud_label = nil;
static NSView *g_hud_dot = nil;
static bool g_hud_currently_shown = false;

static void hud_read_cpu_totals(uint64_t *out_busy, uint64_t *out_total) {
    *out_busy = 0;
    *out_total = 0;
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t info_cnt = 0;
    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &info_cnt) != KERN_SUCCESS || !info) return;
    processor_cpu_load_info_t loads = (processor_cpu_load_info_t)info;
    uint64_t b = 0, t = 0;
    for (natural_t i = 0; i < ncpu && i < MAC_HUD_MAX_CORES; i++) {
        uint64_t cb = (uint64_t)loads[i].cpu_ticks[CPU_STATE_USER]
                    + (uint64_t)loads[i].cpu_ticks[CPU_STATE_SYSTEM]
                    + (uint64_t)loads[i].cpu_ticks[CPU_STATE_NICE];
        b += cb;
        t += cb + (uint64_t)loads[i].cpu_ticks[CPU_STATE_IDLE];
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, (vm_size_t)info_cnt * sizeof(integer_t));
    *out_busy = b;
    *out_total = t;
}

static void hud_read_mem(uint64_t *out_used, uint64_t *out_total, int *out_pressure) {
    uint64_t total = (uint64_t)[NSProcessInfo processInfo].physicalMemory;
    vm_size_t page = 0;
    if (host_page_size(mach_host_self(), &page) != KERN_SUCCESS || page == 0) page = 16384;
    vm_statistics64_data_t vm;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    uint64_t used = 0;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &cnt) == KERN_SUCCESS) {
        uint64_t internal = (uint64_t)vm.internal_page_count;
        uint64_t purgeable = (uint64_t)vm.purgeable_count;
        uint64_t app = internal > purgeable ? internal - purgeable : 0;
        used = (app + (uint64_t)vm.wire_count + (uint64_t)vm.compressor_page_count) * (uint64_t)page;
    }
    if (total > 0 && used > total) used = total;
    int level = 1;
    size_t sz = sizeof(level);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &sz, NULL, 0) != 0) level = 1;
    *out_used = used;
    *out_total = total;
    *out_pressure = level;
}

static bool hud_iface_counted(const char *name) {
    if (!name || name[0] == '\0') return false;
    static const char *const skip[] = {
        "lo", "utun", "ipsec", "gif", "stf", "tun", "tap", "wg", "docker", "veth", "br-", "bridge"
    };
    for (size_t i = 0; i < sizeof(skip) / sizeof(skip[0]); i++) {
        if (strncmp(name, skip[i], strlen(skip[i])) == 0) return false;
    }
    return true;
}

static void hud_read_net_totals(uint64_t *out_rx, uint64_t *out_tx) {
    *out_rx = 0;
    *out_tx = 0;
    int mib[6] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0;
    if (sysctl(mib, 6, NULL, &len, NULL, 0) != 0 || len == 0) return;
    char *raw = (char *)malloc(len);
    if (!raw) return;
    if (sysctl(mib, 6, raw, &len, NULL, 0) == 0) {
        char *end = raw + len;
        for (char *p = raw; p + sizeof(struct if_msghdr) <= end;) {
            struct if_msghdr *ifm = (struct if_msghdr *)(void *)p;
            if (ifm->ifm_msglen == 0) break;
            if (ifm->ifm_type == RTM_IFINFO2 && p + sizeof(struct if_msghdr2) <= end) {
                struct if_msghdr2 *if2 = (struct if_msghdr2 *)(void *)p;
                char name[IF_NAMESIZE] = { 0 };
                if ((if2->ifm_flags & IFF_UP) && !(if2->ifm_flags & IFF_LOOPBACK)
                    && if_indextoname(if2->ifm_index, name) && hud_iface_counted(name)) {
                    *out_rx += (uint64_t)if2->ifm_data.ifi_ibytes;
                    *out_tx += (uint64_t)if2->ifm_data.ifi_obytes;
                }
            }
            p += ifm->ifm_msglen;
        }
    }
    free(raw);
}

static void hud_fmt_rate(uint64_t bps, char *buf, size_t cap) {
    if (bps >= 1000000uLL) (void)snprintf(buf, cap, "%.1fM", (double)bps / 1000000.0);
    else if (bps >= 1000uLL) (void)snprintf(buf, cap, "%.0fK", (double)bps / 1000.0);
    else (void)snprintf(buf, cap, "%lluB", (unsigned long long)bps);
}

static bool hud_is_frontmost_fullscreen(NSScreen *scr) {
    NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
    if (!front || front.processIdentifier == getpid()) return false;
    pid_t fpid = front.processIdentifier;
    NSRect sf = scr.frame;
    CFArrayRef wins = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!wins) return false;
    bool full = false;
    CFIndex n = CFArrayGetCount(wins);
    for (CFIndex i = 0; i < n; i++) {
        NSDictionary *w = (__bridge NSDictionary *)CFArrayGetValueAtIndex(wins, i);
        NSNumber *pid = w[(__bridge NSString *)kCGWindowOwnerPID];
        NSNumber *layer = w[(__bridge NSString *)kCGWindowLayer];
        if (!pid || pid.intValue != fpid || !layer || layer.intValue != 0) continue;
        NSDictionary *bd = w[(__bridge NSString *)kCGWindowBounds];
        CGRect br = CGRectZero;
        if (bd && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &br)) {
            if (fabs(br.size.width - sf.size.width) <= 2.0 && fabs(br.size.height - sf.size.height) <= 2.0) {
                full = true;
                break;
            }
        }
    }
    CFRelease(wins);
    return full;
}

static void hud_apply_ui_main(bool show, NSString *text, int severity, bool bottom) {
    if (!show) {
        if (g_hud_panel && g_hud_currently_shown) {
            g_hud_currently_shown = false;
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
                ctx.duration = 0.22;
                g_hud_panel.animator.alphaValue = 0.0;
            } completionHandler:^{
                if (!g_hud_currently_shown) [g_hud_panel orderOut:nil];
            }];
        }
        return;
    }

    NSScreen *scr = [NSScreen mainScreen];
    if (!scr) return;
    CGFloat top_inset = (scr.frame.origin.y + scr.frame.size.height) - (scr.visibleFrame.origin.y + scr.visibleFrame.size.height);
    if (top_inset < 1.0 && !atomic_load(&g_hud_pinned) && hud_is_frontmost_fullscreen(scr)) {
        if (g_hud_panel && g_hud_currently_shown) {
            g_hud_currently_shown = false;
            [g_hud_panel orderOut:nil];
        }
        return;
    }

    if (!g_hud_panel) {
        NSRect init_r = NSMakeRect(0, 0, 290, 28);
        NSPanel *p = [[NSPanel alloc] initWithContentRect:init_r
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
        p.opaque = NO;
        p.backgroundColor = [NSColor clearColor];
        p.hasShadow = YES;
        p.ignoresMouseEvents = YES;
        p.level = NSStatusWindowLevel;
        p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
                             | NSWindowCollectionBehaviorStationary
                             | NSWindowCollectionBehaviorIgnoresCycle;
        p.alphaValue = 0.0;

        NSVisualEffectView *ve = [[NSVisualEffectView alloc] initWithFrame:init_r];
        ve.material = NSVisualEffectMaterialHUDWindow;
        ve.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        ve.state = NSVisualEffectStateActive;
        ve.wantsLayer = YES;
        ve.layer.cornerRadius = 11.0;
        ve.layer.masksToBounds = YES;
        ve.layer.borderWidth = 1.0;
        ve.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.14] CGColor];
        ve.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

        NSView *dot = [[NSView alloc] initWithFrame:NSMakeRect(10, 10, 8, 8)];
        dot.wantsLayer = YES;
        dot.layer.cornerRadius = 4.0;
        [ve addSubview:dot];

        NSTextField *lbl = [NSTextField labelWithString:@""];
        lbl.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        lbl.textColor = [NSColor colorWithWhite:0.96 alpha:0.95];
        lbl.lineBreakMode = NSLineBreakByClipping;
        lbl.frame = NSMakeRect(24, 5, 256, 18);
        [ve addSubview:lbl];

        p.contentView = ve;
        g_hud_panel = p;
        g_hud_dot = dot;
        g_hud_label = lbl;
    }

    NSColor *dot_col = (severity >= 2) ? [NSColor systemRedColor]
                     : (severity == 1) ? [NSColor systemOrangeColor]
                     : [NSColor systemGreenColor];
    g_hud_dot.layer.backgroundColor = dot_col.CGColor;
    g_hud_label.stringValue = text;
    [g_hud_label sizeToFit];
    CGFloat w = ceil(g_hud_label.frame.size.width) + 36.0;
    if (w < 140.0) w = 140.0;
    CGFloat h = 28.0;
    g_hud_label.frame = NSMakeRect(24, 6, ceil(g_hud_label.frame.size.width) + 2.0, 16);

    NSRect vf = scr.visibleFrame;
    CGFloat safe_top = 0.0;
    if (@available(macOS 12.0, *)) safe_top = scr.safeAreaInsets.top;
    CGFloat top_pad = (top_inset < 1.0) ? fmax(safe_top + 10.0, 34.0) : 10.0;
    CGFloat x = vf.origin.x + vf.size.width - w - 14.0;
    CGFloat y = bottom ? (vf.origin.y + 14.0) : (vf.origin.y + vf.size.height - h - top_pad);
    [g_hud_panel setFrame:NSMakeRect(x, y, w, h) display:YES];

    if (!g_hud_currently_shown) {
        g_hud_currently_shown = true;
        [g_hud_panel orderFrontRegardless];
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.18;
            g_hud_panel.animator.alphaValue = 1.0;
        } completionHandler:nil];
    }
}

static void hud_poll_once(bool force_ui) {
    switchblade_mac_tweaks_reload_config(false);
    MacTweaksConfig cfg = switchblade_mac_tweaks_get_config();
    os_unfair_lock_lock(&g_hud_lock);
    if (g_hud_timer && cfg.hud_poll_secs > 0 && cfg.hud_poll_secs != g_hud_timer_poll_secs) {
        g_hud_timer_poll_secs = cfg.hud_poll_secs;
        uint64_t next_ns = (uint64_t)cfg.hud_poll_secs * NSEC_PER_SEC;
        dispatch_source_set_timer(
            g_hud_timer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)next_ns),
            next_ns,
            500uLL * NSEC_PER_MSEC
        );
    }
    os_unfair_lock_unlock(&g_hud_lock);
    bool pinned = atomic_load(&g_hud_pinned);
    if (!cfg.hud_enabled && !pinned) {
        dispatch_async(dispatch_get_main_queue(), ^{
            hud_apply_ui_main(false, @"", 0, cfg.hud_bottom);
        });
        return;
    }

    uint64_t now = g2_mono_ns();
    uint64_t busy = 0, total = 0, rx = 0, tx = 0, mem_used = 0, mem_total = 0;
    int pressure = 1;
    hud_read_cpu_totals(&busy, &total);
    hud_read_mem(&mem_used, &mem_total, &pressure);
    hud_read_net_totals(&rx, &tx);
    int32_t temp_x10 = switchblade_mac_sysmon_cpu_temp_x10();

    uint32_t cpu_x10 = 0;
    uint64_t rx_bps = 0, tx_bps = 0;
    bool show_now = false;
    int severity = 0;

    os_unfair_lock_lock(&g_hud_lock);
    if (g_hud_st.has_prev && now > g_hud_st.mono_ns) {
        uint64_t dt = now - g_hud_st.mono_ns;
        if (total > g_hud_st.total && busy >= g_hud_st.busy) {
            uint64_t db = busy - g_hud_st.busy;
            uint64_t dtot = total - g_hud_st.total;
            uint64_t p = (db * 1000uLL) / dtot;
            cpu_x10 = (uint32_t)(p > 1000uLL ? 1000uLL : p);
        }
        if (dt >= 500uLL * NSEC_PER_MSEC) {
            if (rx >= g_hud_st.net_rx) rx_bps = ((rx - g_hud_st.net_rx) * NSEC_PER_SEC) / dt;
            if (tx >= g_hud_st.net_tx) tx_bps = ((tx - g_hud_st.net_tx) * NSEC_PER_SEC) / dt;
        }
    }
    g_hud_st.busy = busy;
    g_hud_st.total = total;
    g_hud_st.net_rx = rx;
    g_hud_st.net_tx = tx;
    g_hud_st.mono_ns = now;
    g_hud_st.has_prev = true;

    bool cpu_hot = ((int)(cpu_x10 / 10u) >= cfg.hud_cpu_threshold);
    if (cpu_hot) g_hud_st.cpu_high_streak++;
    else g_hud_st.cpu_high_streak = 0;

    bool temp_hot = (temp_x10 >= cfg.hud_temp_threshold * 10);
    bool mem_hot = (pressure >= cfg.hud_mem_pressure);
    bool raw_spike = temp_hot || mem_hot || (g_hud_st.cpu_high_streak >= 2);

    if (raw_spike) {
        g_hud_st.normal_streak = 0;
        g_hud_st.spike_visible = true;
    } else if (g_hud_st.spike_visible) {
        g_hud_st.normal_streak++;
        if (g_hud_st.normal_streak >= 2) {
            g_hud_st.spike_visible = false;
            g_hud_st.normal_streak = 0;
        }
    }

    show_now = pinned || g_hud_st.spike_visible;
    if (pressure >= 4 || temp_x10 >= (cfg.hud_temp_threshold + 5) * 10 || cpu_x10 >= 950u) {
        severity = 2;
    } else if (raw_spike) {
        severity = 1;
    }
    os_unfair_lock_unlock(&g_hud_lock);

    if (!show_now && !force_ui && !g_hud_currently_shown) return;

    char tx_s[24], rx_s[24], msg[160];
    hud_fmt_rate(tx_bps, tx_s, sizeof(tx_s));
    hud_fmt_rate(rx_bps, rx_s, sizeof(rx_s));
    double mem_gb = (double)mem_used / (1024.0 * 1024.0 * 1024.0);
    if (temp_x10 >= 0) {
        (void)snprintf(msg, sizeof(msg), "CPU %u%% · %d°C · %.1fG · ↑%s ↓%s",
                       (unsigned)(cpu_x10 / 10u), (int)(temp_x10 / 10), mem_gb, tx_s, rx_s);
    } else {
        (void)snprintf(msg, sizeof(msg), "CPU %u%% · %.1fG · ↑%s ↓%s",
                       (unsigned)(cpu_x10 / 10u), mem_gb, tx_s, rx_s);
    }
    NSString *ns = [NSString stringWithUTF8String:msg];
    bool bottom = cfg.hud_bottom;
    dispatch_async(dispatch_get_main_queue(), ^{
        hud_apply_ui_main(show_now, ns, severity, bottom);
    });
}

void switchblade_mac_hud_start(void) {
    MacTweaksConfig cfg = switchblade_mac_tweaks_get_config();
    uint64_t interval_ns = (uint64_t)cfg.hud_poll_secs * NSEC_PER_SEC;
    os_unfair_lock_lock(&g_hud_lock);
    if (g_hud_timer) {
        dispatch_source_cancel(g_hud_timer);
        g_hud_timer = NULL;
    }
    g_hud_timer_poll_secs = cfg.hud_poll_secs;
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    g_hud_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    if (g_hud_timer) {
        dispatch_source_set_timer(
            g_hud_timer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2uLL * NSEC_PER_SEC)),
            interval_ns,
            500uLL * NSEC_PER_MSEC
        );
        dispatch_source_set_event_handler(g_hud_timer, ^{
            @autoreleasepool { hud_poll_once(false); }
        });
        dispatch_resume(g_hud_timer);
    }
    os_unfair_lock_unlock(&g_hud_lock);
}

void switchblade_mac_hud_stop(void) {
    os_unfair_lock_lock(&g_hud_lock);
    if (g_hud_timer) {
        dispatch_source_cancel(g_hud_timer);
        g_hud_timer = NULL;
    }
    os_unfair_lock_unlock(&g_hud_lock);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_hud_panel) {
            [g_hud_panel orderOut:nil];
            g_hud_panel = nil;
            g_hud_label = nil;
            g_hud_dot = nil;
            g_hud_currently_shown = false;
        }
    });
}

uint64_t switchblade_mac_tweaks_toggle_hud(void) {
    if (!switchblade_mac_tweaks_is_running()) return 0uLL;
    bool next = !atomic_load(&g_hud_pinned);
    atomic_store(&g_hud_pinned, next);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { hud_poll_once(true); }
    });
    return next ? 2uLL : 1uLL;
}
