// Isolated macOS tweaks (libs/switchblade_host/mac/mac_tweaks.m):
// 1. Discrete mouse-wheel scroll inverter (vertical + horizontal) and demand-driven 120 Hz smooth scroll
//    (trackpad continuous events pass straight through; 0 wakeups when mouse wheel is idle).
// 2. Keep Awake duration countdown and idle-gated +/-1px mouse jiggle (0 wakeups while Keep Awake is off).
//
// Configured via ~/.config/switchblade/mac_tweaks.conf (auto-reloaded on mtime change).
#if !__has_feature(objc_arc)
#error "libs/switchblade_host/mac requires -fobjc-arc"
#endif

#include "desktop_internal.h"
#include "mac_tweaks.h"

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define MAC_TWEAKS_SCROLL_TAG     ((int64_t)0x53425343) // "SBSC"
#define MAC_TWEAKS_SMOOTH_TICK_NS (8uLL * NSEC_PER_MSEC)
#define MAC_TWEAKS_SMOOTH_DECAY   0.22
#define MAC_TWEAKS_SMOOTH_EPS     0.45

static MacTweaksConfig g_cfg = {
    .scroll_invert_v = true,
    .scroll_invert_h = true,
    .scroll_smooth = true,
    .scroll_smooth_step = 50.0,
    .keep_awake_duration_min = 60,
    .keep_awake_jiggle_min = 5,
    .hud_enabled = true,
    .hud_poll_secs = 5,
    .hud_cpu_threshold = 90,
    .hud_temp_threshold = 90,
    .hud_mem_pressure = 2,
    .hud_bottom = false,
};

static os_unfair_lock g_tweaks_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool g_tweaks_running = false;
static _Atomic uint64_t g_tweaks_host = 0uLL;
static time_t g_cfg_mtime = 0;

// ============================================================================
// Configuration (~/.config/switchblade/mac_tweaks.conf)
// ============================================================================

static void tweaks_config_path(char *out, size_t cap) {
    const char *home = getenv("HOME");
    if (!home || home[0] == '\0') {
        out[0] = '\0';
        return;
    }
    (void)snprintf(out, cap, "%s/.config/switchblade/mac_tweaks.conf", home);
}

static char *tweaks_trim(char *s) {
    while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r' || s[n - 1] == '\n')) {
        s[--n] = '\0';
    }
    return s;
}

static int tweaks_clamp_int(int v, int lo, int hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

void switchblade_mac_tweaks_reload_config(bool force) {
    char path[1024];
    tweaks_config_path(path, sizeof(path));
    if (path[0] == '\0') return;
    struct stat st;
    if (stat(path, &st) != 0) return;
    os_unfair_lock_lock(&g_tweaks_lock);
    bool changed = force || (st.st_mtime != g_cfg_mtime);
    os_unfair_lock_unlock(&g_tweaks_lock);
    if (!changed) return;

    FILE *f = fopen(path, "r");
    if (!f) return;

    MacTweaksConfig next = {
        .scroll_invert_v = true,
        .scroll_invert_h = true,
        .scroll_smooth = true,
        .scroll_smooth_step = 50.0,
        .keep_awake_duration_min = 60,
        .keep_awake_jiggle_min = 5,
        .hud_enabled = true,
        .hud_poll_secs = 5,
        .hud_cpu_threshold = 90,
        .hud_temp_threshold = 90,
        .hud_mem_pressure = 2,
        .hud_bottom = false,
    };

    char line[256];
    while (fgets(line, (int)sizeof(line), f)) {
        char *p = tweaks_trim(line);
        if (p[0] == '\0' || p[0] == '#') continue;
        char *eq = strchr(p, '=');
        if (!eq) continue;
        *eq = '\0';
        char *k = tweaks_trim(p);
        char *v = tweaks_trim(eq + 1);
        int iv = atoi(v);
        bool bv = (strcmp(v, "1") == 0 || strcasecmp(v, "true") == 0 || strcasecmp(v, "on") == 0);

        if (strcmp(k, "scroll_invert_v") == 0) next.scroll_invert_v = bv;
        else if (strcmp(k, "scroll_invert_h") == 0) next.scroll_invert_h = bv;
        else if (strcmp(k, "scroll_smooth") == 0) next.scroll_smooth = bv;
        else if (strcmp(k, "scroll_smooth_step") == 0) next.scroll_smooth_step = (double)tweaks_clamp_int(iv, 10, 200);
        else if (strcmp(k, "keep_awake_duration_min") == 0) next.keep_awake_duration_min = tweaks_clamp_int(iv, 0, 1440);
        else if (strcmp(k, "keep_awake_jiggle_min") == 0) next.keep_awake_jiggle_min = tweaks_clamp_int(iv, 0, 60);
        else if (strcmp(k, "hud_enabled") == 0) next.hud_enabled = bv;
        else if (strcmp(k, "hud_poll_secs") == 0) next.hud_poll_secs = tweaks_clamp_int(iv, 2, 60);
        else if (strcmp(k, "hud_cpu_threshold") == 0) next.hud_cpu_threshold = tweaks_clamp_int(iv, 30, 100);
        else if (strcmp(k, "hud_temp_threshold") == 0) next.hud_temp_threshold = tweaks_clamp_int(iv, 50, 110);
        else if (strcmp(k, "hud_mem_pressure") == 0) next.hud_mem_pressure = (iv >= 4) ? 4 : 2;
        else if (strcmp(k, "hud_position") == 0) next.hud_bottom = (strcasecmp(v, "bottom-right") == 0);
    }
    fclose(f);

    os_unfair_lock_lock(&g_tweaks_lock);
    g_cfg = next;
    g_cfg_mtime = st.st_mtime;
    os_unfair_lock_unlock(&g_tweaks_lock);
}

MacTweaksConfig switchblade_mac_tweaks_get_config(void) {
    os_unfair_lock_lock(&g_tweaks_lock);
    MacTweaksConfig c = g_cfg;
    os_unfair_lock_unlock(&g_tweaks_lock);
    return c;
}

bool switchblade_mac_tweaks_is_running(void) {
    return atomic_load(&g_tweaks_running);
}

// ============================================================================
// 1. Discrete Mouse Scroll Inverter + Demand-Driven Smooth Scroll
// ============================================================================

static os_unfair_lock g_scroll_lock = OS_UNFAIR_LOCK_INIT;
static double g_smooth_rem_y = 0.0;
static double g_smooth_rem_x = 0.0;
static bool g_smooth_timer_active = false;
static dispatch_queue_t g_smooth_queue = NULL;
static dispatch_source_t g_smooth_timer = NULL;

static CFMachPortRef g_scroll_tap = NULL;
static CFRunLoopRef g_scroll_rl = NULL;
static _Atomic bool g_scroll_thread_running = false;

static void scroll_smooth_tick(void) {
    os_unfair_lock_lock(&g_scroll_lock);
    double ry = g_smooth_rem_y;
    double rx = g_smooth_rem_x;
    if (fabs(ry) < MAC_TWEAKS_SMOOTH_EPS && fabs(rx) < MAC_TWEAKS_SMOOTH_EPS) {
        g_smooth_rem_y = 0.0;
        g_smooth_rem_x = 0.0;
        if (g_smooth_timer && g_smooth_timer_active) {
            dispatch_suspend(g_smooth_timer);
            g_smooth_timer_active = false;
        }
        os_unfair_lock_unlock(&g_scroll_lock);
        return;
    }

    double sy = ry * MAC_TWEAKS_SMOOTH_DECAY;
    double sx = rx * MAC_TWEAKS_SMOOTH_DECAY;
    if (fabs(sy) < 1.0 && fabs(ry) >= MAC_TWEAKS_SMOOTH_EPS) sy = (ry > 0.0) ? 1.0 : -1.0;
    if (fabs(sx) < 1.0 && fabs(rx) >= MAC_TWEAKS_SMOOTH_EPS) sx = (rx > 0.0) ? 1.0 : -1.0;
    if (fabs(sy) > fabs(ry)) sy = ry;
    if (fabs(sx) > fabs(rx)) sx = rx;
    g_smooth_rem_y = ry - sy;
    g_smooth_rem_x = rx - sx;
    os_unfair_lock_unlock(&g_scroll_lock);

    int32_t iy = (int32_t)llround(sy);
    int32_t ix = (int32_t)llround(sx);
    if (iy == 0 && ix == 0) return;

    CGEventRef ev = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 2, iy, ix, 0);
    if (!ev) return;
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, MAC_TWEAKS_SCROLL_TAG);
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

static void scroll_smooth_enqueue(double dy, double dx) {
    os_unfair_lock_lock(&g_scroll_lock);
    if (dy != 0.0 && ((dy > 0.0 && g_smooth_rem_y < 0.0) || (dy < 0.0 && g_smooth_rem_y > 0.0))) {
        g_smooth_rem_y = 0.0;
    }
    if (dx != 0.0 && ((dx > 0.0 && g_smooth_rem_x < 0.0) || (dx < 0.0 && g_smooth_rem_x > 0.0))) {
        g_smooth_rem_x = 0.0;
    }
    g_smooth_rem_y += dy;
    g_smooth_rem_x += dx;
    if (g_smooth_rem_y > 2400.0) g_smooth_rem_y = 2400.0;
    if (g_smooth_rem_y < -2400.0) g_smooth_rem_y = -2400.0;
    if (g_smooth_rem_x > 2400.0) g_smooth_rem_x = 2400.0;
    if (g_smooth_rem_x < -2400.0) g_smooth_rem_x = -2400.0;

    if (!g_smooth_timer && g_smooth_queue) {
        g_smooth_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_smooth_queue);
        if (g_smooth_timer) {
            dispatch_source_set_timer(g_smooth_timer, DISPATCH_TIME_NOW, MAC_TWEAKS_SMOOTH_TICK_NS, 1uLL * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(g_smooth_timer, ^{ scroll_smooth_tick(); });
            g_smooth_timer_active = false;
        }
    }
    if (g_smooth_timer && !g_smooth_timer_active) {
        dispatch_resume(g_smooth_timer);
        g_smooth_timer_active = true;
    }
    os_unfair_lock_unlock(&g_scroll_lock);
}

static CGEventRef scroll_tap_cb(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    (void)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_scroll_tap && atomic_load(&g_tweaks_running)) CGEventTapEnable(g_scroll_tap, true);
        return event;
    }
    if (type != kCGEventScrollWheel || !event) return event;

    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == MAC_TWEAKS_SCROLL_TAG) return event;
    if (CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous) != 0) return event;

    MacTweaksConfig cfg = switchblade_mac_tweaks_get_config();
    if (!cfg.scroll_invert_v && !cfg.scroll_invert_h && !cfg.scroll_smooth) return event;

    int64_t dy = CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1);
    int64_t dx = CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2);
    if (cfg.scroll_invert_v) dy = -dy;
    if (cfg.scroll_invert_h) dx = -dx;

    CGEventFlags flags = CGEventGetFlags(event);
    bool mod_held = (flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)) != 0;

    if (cfg.scroll_smooth && !mod_held && (dy != 0 || dx != 0)) {
        scroll_smooth_enqueue((double)dy * cfg.scroll_smooth_step, (double)dx * cfg.scroll_smooth_step);
        return NULL;
    }

    if (cfg.scroll_invert_v && dy != 0) {
        CGEventSetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1, dy);
        int64_t py = CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1);
        double fy = CGEventGetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1);
        CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1, -py);
        CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1, -fy);
    }
    if (cfg.scroll_invert_h && dx != 0) {
        CGEventSetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2, dx);
        int64_t px = CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2);
        double fx = CGEventGetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2);
        CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2, -px);
        CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2, -fx);
    }
    return event;
}

static void scroll_tap_ensure_started(void) {
    if (!atomic_load(&g_tweaks_running)) return;
    MacTweaksConfig cfg = switchblade_mac_tweaks_get_config();
    if (!cfg.scroll_invert_v && !cfg.scroll_invert_h && !cfg.scroll_smooth) return;
    if (atomic_exchange(&g_scroll_thread_running, true)) return;

    if (!g_smooth_queue) {
        g_smooth_queue = dispatch_queue_create("com.anomaly.switchblade.smoothscroll", DISPATCH_QUEUE_SERIAL);
    }

    [NSThread detachNewThreadWithBlock:^{
        @autoreleasepool {
            CFMachPortRef tap = CGEventTapCreate(
                kCGHIDEventTap,
                kCGHeadInsertEventTap,
                kCGEventTapOptionDefault,
                CGEventMaskBit(kCGEventScrollWheel),
                scroll_tap_cb,
                NULL
            );
            if (!tap) {
                atomic_store(&g_scroll_thread_running, false);
                return;
            }
            CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
            CFRunLoopRef rl = CFRunLoopGetCurrent();
            os_unfair_lock_lock(&g_scroll_lock);
            g_scroll_tap = tap;
            g_scroll_rl = (CFRunLoopRef)CFRetain(rl);
            os_unfair_lock_unlock(&g_scroll_lock);

            CFRunLoopAddSource(rl, src, kCFRunLoopCommonModes);
            CGEventTapEnable(tap, true);
            CFRunLoopRun();

            CGEventTapEnable(tap, false);
            CFRunLoopRemoveSource(rl, src, kCFRunLoopCommonModes);
            CFRelease(src);
            os_unfair_lock_lock(&g_scroll_lock);
            if (g_scroll_rl) { CFRelease(g_scroll_rl); g_scroll_rl = NULL; }
            g_scroll_tap = NULL;
            os_unfair_lock_unlock(&g_scroll_lock);
            CFRelease(tap);
            atomic_store(&g_scroll_thread_running, false);
        }
    }];
}

static void scroll_tap_stop(void) {
    os_unfair_lock_lock(&g_scroll_lock);
    CFRunLoopRef rl = g_scroll_rl;
    if (rl) CFRunLoopStop(rl);
    g_smooth_rem_y = 0.0;
    g_smooth_rem_x = 0.0;
    if (g_smooth_timer) {
        if (!g_smooth_timer_active) dispatch_resume(g_smooth_timer);
        dispatch_source_cancel(g_smooth_timer);
        g_smooth_timer = NULL;
        g_smooth_timer_active = false;
    }
    os_unfair_lock_unlock(&g_scroll_lock);
}

// ============================================================================
// 2. Keep Awake Countdown + Idle Mouse Jiggle
// ============================================================================

static os_unfair_lock g_ka_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_source_t g_ka_timer = NULL;
static uint64_t g_ka_started_ns = 0uLL;

static void keep_awake_jiggle_once(void) {
    CGEventRef cur = CGEventCreate(NULL);
    if (!cur) return;
    CGPoint pt = CGEventGetLocation(cur);
    CFRelease(cur);

    CGPoint nudge = CGPointMake(pt.x + 1.0, pt.y);
    CGEventRef m1 = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, nudge, kCGMouseButtonLeft);
    CGEventRef m2 = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    if (m1) { CGEventPost(kCGHIDEventTap, m1); CFRelease(m1); }
    if (m2) { CGEventPost(kCGHIDEventTap, m2); CFRelease(m2); }
}

static void keep_awake_tick(void) {
    switchblade_mac_tweaks_reload_config(false);
    MacTweaksConfig cfg = switchblade_mac_tweaks_get_config();
    uint64_t now = g2_mono_ns();

    os_unfair_lock_lock(&g_ka_lock);
    uint64_t started = g_ka_started_ns;
    os_unfair_lock_unlock(&g_ka_lock);
    if (started == 0uLL) return;

    if (cfg.keep_awake_duration_min > 0) {
        uint64_t limit_ns = (uint64_t)cfg.keep_awake_duration_min * 60uLL * NSEC_PER_SEC;
        if (now >= started && (now - started) >= limit_ns) {
            (void)switchblade_mac_system_command(SWITCHBLADE_SYS_OP_KEEP_AWAKE_TOGGLE);
            uint64_t h = atomic_load(&g_tweaks_host);
            if (h != 0uLL) switchblade_desktop_notify_host(h, SWITCHBLADE_MENU_SYSTEM_WAKE);
            return;
        }
    }

    if (cfg.keep_awake_jiggle_min > 0) {
        double idle_s = CGEventSourceSecondsSinceLastEventType(
            kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
        double threshold = (double)cfg.keep_awake_jiggle_min * 60.0 - 5.0;
        if (threshold < 15.0) threshold = 15.0;
        if (idle_s >= threshold) keep_awake_jiggle_once();
    }
}

void switchblade_mac_tweaks_on_keep_awake(bool active) {
    os_unfair_lock_lock(&g_ka_lock);
    if (g_ka_timer) {
        dispatch_source_cancel(g_ka_timer);
        g_ka_timer = NULL;
    }
    if (!active || !atomic_load(&g_tweaks_running)) {
        g_ka_started_ns = 0uLL;
        os_unfair_lock_unlock(&g_ka_lock);
        return;
    }
    g_ka_started_ns = g2_mono_ns();
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    g_ka_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    if (g_ka_timer) {
        dispatch_source_set_timer(
            g_ka_timer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30uLL * NSEC_PER_SEC)),
            30uLL * NSEC_PER_SEC,
            2uLL * NSEC_PER_SEC
        );
        dispatch_source_set_event_handler(g_ka_timer, ^{ keep_awake_tick(); });
        dispatch_resume(g_ka_timer);
    }
    os_unfair_lock_unlock(&g_ka_lock);
}

// ============================================================================
// Lifecycle Hooks
// ============================================================================

void switchblade_mac_tweaks_start(uint64_t host) {
    if (desktop_is_headless()) return;
    atomic_store(&g_tweaks_host, host);
    if (atomic_exchange(&g_tweaks_running, true)) return;
    switchblade_mac_tweaks_reload_config(true);
    scroll_tap_ensure_started();
    switchblade_mac_hud_start();
}

void switchblade_mac_tweaks_on_show(void) {
    if (!atomic_load(&g_tweaks_running)) return;
    switchblade_mac_tweaks_reload_config(false);
    scroll_tap_ensure_started();
}

void switchblade_mac_tweaks_stop(void) {
    if (!atomic_exchange(&g_tweaks_running, false)) return;
    atomic_store(&g_tweaks_host, 0uLL);
    scroll_tap_stop();
    switchblade_mac_tweaks_on_keep_awake(false);
    switchblade_mac_hud_stop();
}
