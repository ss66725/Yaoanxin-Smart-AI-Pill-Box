#include "link_mode.hpp"

#include "esp_log.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "nvs.h"
#include "nvs_flash.h"

static const char *TAG = "LINK_MODE";
static const char *NVS_NS = "medbox_link";
static const char *NVS_KEY = "mode";

static LinkMode s_mode = LinkMode::Wifi;
static bool s_inited = false;

static esp_err_t ensure_nvs()
{
    esp_err_t err = nvs_flash_init();
    if (err == ESP_ERR_NVS_NO_FREE_PAGES || err == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_LOGW(TAG, "NVS needs erase (%s)", esp_err_to_name(err));
        err = nvs_flash_erase();
        if (err == ESP_OK) {
            err = nvs_flash_init();
        }
    }
    return err;
}

const char *link_mode_name(LinkMode mode)
{
    return mode == LinkMode::Ble ? "BLE" : "WiFi";
}

LinkMode link_mode_current()
{
    return s_mode;
}

LinkMode link_mode_init()
{
    if (s_inited) {
        return s_mode;
    }
    s_inited = true;
    s_mode = LinkMode::Wifi; // safe default: WiFi main mode

    esp_err_t err = ensure_nvs();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "NVS init failed (%s); defaulting to WiFi", esp_err_to_name(err));
        return s_mode;
    }

    nvs_handle_t handle = 0;
    err = nvs_open(NVS_NS, NVS_READONLY, &handle);
    if (err != ESP_OK) {
        if (err == ESP_ERR_NVS_NOT_FOUND) {
            ESP_LOGI(TAG, "active=%s (namespace not found; default WiFi)", link_mode_name(s_mode));
        } else {
            ESP_LOGW(TAG, "active=%s (nvs_open failed: %s; default WiFi)", link_mode_name(s_mode),
                     esp_err_to_name(err));
        }
        return s_mode;
    }
    uint8_t saved = 0;
    err = nvs_get_u8(handle, NVS_KEY, &saved);
    nvs_close(handle);
    if (err == ESP_OK) {
        if (saved == static_cast<uint8_t>(LinkMode::Ble)) {
            s_mode = LinkMode::Ble;
            ESP_LOGI(TAG, "active=%s (NVS saved); mutually exclusive radio stack", link_mode_name(s_mode));
        } else if (saved == static_cast<uint8_t>(LinkMode::Wifi)) {
            ESP_LOGI(TAG, "active=WiFi (NVS saved); mutually exclusive radio stack");
        } else {
            ESP_LOGW(TAG, "ignoring unknown saved mode=%u; defaulting to WiFi", (unsigned)saved);
        }
    } else if (err == ESP_ERR_NVS_NOT_FOUND) {
        ESP_LOGI(TAG, "active=WiFi (mode key not found; default); mutually exclusive radio stack");
    } else {
        ESP_LOGW(TAG, "active=WiFi (nvs_get failed: %s; default); mutually exclusive radio stack",
                 esp_err_to_name(err));
    }
    return s_mode;
}

void link_mode_request(LinkMode mode)
{
    ESP_LOGI(TAG, "switch requested: %s -> %s (persist + reboot)", link_mode_name(s_mode),
             link_mode_name(mode));
    esp_err_t err = ensure_nvs();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "NVS init failed (%s); mode not changed", esp_err_to_name(err));
        return;
    }
    nvs_handle_t handle = 0;
    err = nvs_open(NVS_NS, NVS_READWRITE, &handle);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs_open failed (%s); mode not changed", esp_err_to_name(err));
        return;
    }
    uint8_t value = static_cast<uint8_t>(mode);
    err = nvs_set_u8(handle, NVS_KEY, value);
    if (err == ESP_OK) {
        err = nvs_commit(handle);
    }
    nvs_close(handle);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "saving mode failed (%s); staying in %s", esp_err_to_name(err),
                 link_mode_name(s_mode));
        return;
    }
    ESP_LOGI(TAG, "mode saved; restarting in %s", link_mode_name(mode));
    vTaskDelay(pdMS_TO_TICKS(300));
    esp_restart();
}
