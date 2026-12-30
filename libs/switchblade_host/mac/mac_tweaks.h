// Isolated macOS personal tweaks (scroll inverter, demand-driven smooth scroll,
// Keep Awake timer/jiggle, and alert-only floating resource HUD pill).
#ifndef SWITCHBLADE_MAC_TWEAKS_H
#define SWITCHBLADE_MAC_TWEAKS_H

#include <stdbool.h>
#include <stdint.h>

typedef struct {
    bool scroll_invert_v;
    bool scroll_invert_h;
    bool scroll_smooth;
    double scroll_smooth_step;
    int keep_awake_duration_min;
    int keep_awake_jiggle_min;
    bool hud_enabled;
    int hud_poll_secs;
    int hud_cpu_threshold;
    int hud_temp_threshold;
    int hud_mem_pressure;
    bool hud_bottom;
} MacTweaksConfig;

void switchblade_mac_tweaks_start(uint64_t host);
void switchblade_mac_tweaks_stop(void);
void switchblade_mac_tweaks_on_show(void);
void switchblade_mac_tweaks_on_keep_awake(bool active);
void switchblade_mac_keep_awake_off(void);
uint64_t switchblade_mac_tweaks_toggle_hud(void);
int32_t switchblade_mac_sysmon_cpu_temp_x10(void);

// Internal helpers shared between mac_tweaks.m and mac_hud.m
void switchblade_mac_tweaks_reload_config(bool force);
MacTweaksConfig switchblade_mac_tweaks_get_config(void);
bool switchblade_mac_tweaks_is_running(void);
void switchblade_mac_hud_start(void);
void switchblade_mac_hud_stop(void);

#endif
