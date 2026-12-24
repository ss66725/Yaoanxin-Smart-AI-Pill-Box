#include "checkin_net.hpp"

#include "esp_err.h"
#include "esp_event.h"
#include "esp_http_client.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_timer.h"
#include "esp_wifi.h"
#include "nvs_flash.h"
#include <cstdio>
#include <cstring>

static const char *TAG = "CHECKIN_NET";

// All three devices join the same 2.4 GHz phone hotspot. The board is a WiFi
// station; the PC (same hotspot) runs gateway and owns the LAN IP below.
// Copy main/dev_config.example.h -> main/dev_config.h and fill in local values.
// dev_config.h is ignored so real credentials never enter the repository.
#if __has_include("dev_config.h")
#include "dev_config.h"
#else
#warning "main/dev_config.h missing: copy dev_config.example.h and fill in local WiFi/gateway values"
#define MEDBOX_WIFI_SSID "YOUR_2G4_HOTSPOT_SSID"
#define MEDBOX_WIFI_PASSWORD "YOUR_HOTSPOT_PASSWORD"
#define MEDBOX_GATEWAY_URL "http://192.168.43.100:8000/api/device/checkin"
#define MEDBOX_DEVICE_ID "medbox-01"
#endif

static esp_netif_t *s_sta_netif = nullptr;
static bool s_started = false;
static volatile bool s_connected = false;

static void log_ip_status()
{
    if (!s_sta_netif) {
        ESP_LOGW(TAG, "STA netif is not initialized");
        return;
    }
    esp_netif_ip_info_t ip = {};
    if (esp_netif_get_ip_info(s_sta_netif, &ip) == ESP_OK && ip.ip.addr != 0) {
        char addr[16] = {};
        esp_ip4addr_ntoa(&ip.ip, addr, sizeof(addr));
        ESP_LOGI(TAG, "STA SSID=%s board IP=%s gateway=%s", MEDBOX_WIFI_SSID, addr, MEDBOX_GATEWAY_URL);
    } else {
        ESP_LOGW(TAG, "STA not connected yet (SSID=%s)", MEDBOX_WIFI_SSID);
    }
}

static void wifi_event_handler(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    (void)arg;
    if (base == WIFI_EVENT && id == WIFI_EVENT_STA_START) {
        esp_wifi_connect();
    } else if (base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) {
        s_connected = false;
        ESP_LOGW(TAG, "WiFi disconnected, reconnecting...");
        if (s_started) {
            esp_wifi_connect();
        }
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        s_connected = true;
        log_ip_status();
    }
}

void checkin_net_log_status()
{
    log_ip_status();
}

void checkin_net_start()
{
    if (s_started) {
        return;
    }

    esp_err_t err = nvs_flash_init();
    if (err == ESP_ERR_NVS_NO_FREE_PAGES || err == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        err = nvs_flash_init();
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs_flash_init failed: %s", esp_err_to_name(err));
        return;
    }

    err = esp_netif_init();
    if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
        ESP_LOGE(TAG, "esp_netif_init failed: %s", esp_err_to_name(err));
        return;
    }
    err = esp_event_loop_create_default();
    if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
        ESP_LOGE(TAG, "esp_event_loop_create_default failed: %s", esp_err_to_name(err));
        return;
    }

    s_sta_netif = esp_netif_create_default_wifi_sta();
    if (!s_sta_netif) {
        ESP_LOGE(TAG, "esp_netif_create_default_wifi_sta failed");
        return;
    }

    wifi_init_config_t wifi_init_cfg = WIFI_INIT_CONFIG_DEFAULT();
    err = esp_wifi_init(&wifi_init_cfg);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "esp_wifi_init failed: %s", esp_err_to_name(err));
        return;
    }
    esp_event_handler_instance_register(WIFI_EVENT, ESP_EVENT_ANY_ID, wifi_event_handler, nullptr, nullptr);
    esp_event_handler_instance_register(IP_EVENT, IP_EVENT_STA_GOT_IP, wifi_event_handler, nullptr, nullptr);

    wifi_config_t wifi_cfg = {};
    strlcpy(reinterpret_cast<char *>(wifi_cfg.sta.ssid), MEDBOX_WIFI_SSID, sizeof(wifi_cfg.sta.ssid));
    strlcpy(reinterpret_cast<char *>(wifi_cfg.sta.password), MEDBOX_WIFI_PASSWORD, sizeof(wifi_cfg.sta.password));
    wifi_cfg.sta.threshold.authmode = WIFI_AUTH_WPA2_PSK;
    wifi_cfg.sta.pmf_cfg.capable = true;

    err = esp_wifi_set_mode(WIFI_MODE_STA);
    if (err == ESP_OK) {
        err = esp_wifi_set_config(WIFI_IF_STA, &wifi_cfg);
    }
    if (err == ESP_OK) {
        err = esp_wifi_start();
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "WiFi STA start failed: %s", esp_err_to_name(err));
        return;
    }
    esp_wifi_set_ps(WIFI_PS_NONE);
    s_started = true;
    ESP_LOGI(TAG, "STA starting, joining %s", MEDBOX_WIFI_SSID);
    // STA_START event already calls esp_wifi_connect; call again defensively in case
    // the event was processed before we returned.
    esp_wifi_connect();
}

void checkin_net_report_face(int face_id, const char *name, float similarity)
{
    if (!s_started) {
        ESP_LOGW(TAG, "network not started; face id=%d not reported", face_id);
        return;
    }
    if (!s_connected) {
        ESP_LOGW(TAG, "WiFi not connected; face id=%d not reported", face_id);
        return;
    }

    static int last_id = -1;
    static int64_t last_report_ms = -100000;
    int64_t now_ms = esp_timer_get_time() / 1000;
    if (face_id == last_id && now_ms - last_report_ms < 15000) {
        return; // avoid flooding the gateway during continuous identification
    }
    last_id = face_id;
    last_report_ms = now_ms;

    char body[256];
    int body_len = snprintf(body, sizeof(body),
                            "{\"device_id\":\"%s\",\"face_id\":%d,\"name\":\"%s\",\"similarity\":%.2f}",
                            MEDBOX_DEVICE_ID, face_id, name ? name : "", (double)similarity);
    if (body_len <= 0 || body_len >= (int)sizeof(body)) {
        ESP_LOGE(TAG, "check-in JSON too large");
        return;
    }

    esp_http_client_config_t cfg = {};
    cfg.url = MEDBOX_GATEWAY_URL;
    cfg.method = HTTP_METHOD_POST;
    cfg.timeout_ms = 3500;
    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (!client) {
        ESP_LOGE(TAG, "esp_http_client_init failed");
        return;
    }
    esp_http_client_set_header(client, "Content-Type", "application/json");
    esp_http_client_set_post_field(client, body, body_len);
    esp_err_t err = esp_http_client_perform(client);
    int status = esp_http_client_get_status_code(client);
    if (err == ESP_OK && status >= 200 && status < 300) {
        ESP_LOGI(TAG, "FACE_EVENT OK id=%d name=%s sim=%.2f HTTP=%d", face_id, name ? name : "", (double)similarity, status);
    } else {
        ESP_LOGE(TAG, "FACE_EVENT FAIL id=%d err=%s HTTP=%d", face_id, esp_err_to_name(err), status);
    }
    esp_http_client_cleanup(client);
}
