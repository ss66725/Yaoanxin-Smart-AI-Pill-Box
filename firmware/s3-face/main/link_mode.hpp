#pragma once

#include "esp_err.h"
#include <cstdint>

// Mutually exclusive radio modes. Only ONE network stack is initialized per
// boot: WiFi mode starts STA + HTTP preview (BLE stays off); BLE mode starts
// NimBLE only (WiFi and HTTP preview stay off). Switching persists the choice
// in NVS and restarts the board so the old stack's memory is fully reclaimed.
enum class LinkMode : uint8_t {
    Wifi = 0,
    Ble = 1,
};

// Read the persisted mode (default: WiFi) and initialize NVS. Safe to call
// once at boot before starting either radio stack.
LinkMode link_mode_init();

// Mode selected for this boot. Defaults to Wifi before link_mode_init().
LinkMode link_mode_current();
const char *link_mode_name(LinkMode mode);

// Persist a mode and restart. Returns only if NVS write failed.
void link_mode_request(LinkMode mode);
