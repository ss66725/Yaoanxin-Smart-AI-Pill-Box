#include "ble_service.h"

#include "esp_err.h"
#include "esp_log.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "host/ble_att.h"
#include "host/ble_gatt.h"
#include "host/ble_hs.h"
#include "host/ble_hs_mbuf.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "nvs_flash.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>

static const char *TAG = "BLE_MEDBOX";
static const char *DEVICE_NAME = "Medbox-S3";
static const char *FW_VERSION = "0.3.0-ble";

static uint8_t s_own_addr_type;
static uint16_t s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
static uint16_t s_info_handle;
static uint16_t s_time_handle;
static uint16_t s_event_handle;
static uint32_t s_event_id;
static char s_last_event[240] = "{\"t\":\"none\"}";
static SemaphoreHandle_t s_event_mutex;
static bool s_notify_subscribed;

static const ble_uuid16_t s_svc_uuid = BLE_UUID16_INIT(0xFFF0);
static const ble_uuid16_t s_info_uuid = BLE_UUID16_INIT(0xFFF1);
static const ble_uuid16_t s_time_uuid = BLE_UUID16_INIT(0xFFF2);
static const ble_uuid16_t s_event_uuid = BLE_UUID16_INIT(0xFFF3);

static int gatt_access(uint16_t conn_handle, uint16_t attr_handle,
                       struct ble_gatt_access_ctxt *ctxt, void *arg);
static int gap_event(struct ble_gap_event *event, void *arg);

static const struct ble_gatt_chr_def s_chrs[] = {
    {
        .uuid = &s_info_uuid.u,
        .access_cb = gatt_access,
        .flags = BLE_GATT_CHR_F_READ,
        .val_handle = &s_info_handle,
    },
    {
        .uuid = &s_time_uuid.u,
        .access_cb = gatt_access,
        .flags = BLE_GATT_CHR_F_WRITE,
        .val_handle = &s_time_handle,
    },
    {
        .uuid = &s_event_uuid.u,
        .access_cb = gatt_access,
        .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY,
        .val_handle = &s_event_handle,
    },
    { 0 },
};

static const struct ble_gatt_svc_def s_svcs[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &s_svc_uuid.u,
        .characteristics = s_chrs,
    },
    { 0 },
};

static void advertise(void)
{
    if (ble_gap_adv_active()) {
        return;
    }
    struct ble_hs_adv_fields fields = {};
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    const char *name = ble_svc_gap_device_name();
    fields.name = (uint8_t *)name;
    fields.name_len = strlen(name);
    fields.name_is_complete = 1;
    static const ble_uuid16_t adv_uuids[] = { BLE_UUID16_INIT(0xFFF0) };
    fields.uuids16 = (ble_uuid16_t *)adv_uuids;
    fields.num_uuids16 = 1;
    fields.uuids16_is_complete = 1;
    int rc = ble_gap_adv_set_fields(&fields);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gap_adv_set_fields rc=%d", rc);
        return;
    }
    struct ble_gap_adv_params params = {};
    params.conn_mode = BLE_GAP_CONN_MODE_UND;
    params.disc_mode = BLE_GAP_DISC_MODE_GEN;
    rc = ble_gap_adv_start(s_own_addr_type, NULL, BLE_HS_FOREVER, &params, gap_event, NULL);
    if (rc == 0) {
        ESP_LOGI(TAG, "advertising as %s", DEVICE_NAME);
    } else {
        ESP_LOGE(TAG, "ble_gap_adv_start rc=%d", rc);
    }
}

static int gap_event(struct ble_gap_event *event, void *arg)
{
    (void)arg;
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status == 0) {
            s_conn_handle = event->connect.conn_handle;
            s_notify_subscribed = false;
            ESP_LOGI(TAG, "connected conn_handle=%u", s_conn_handle);
            // Ask the phone/PC to use a larger ATT MTU; the event JSON is ~120
            // bytes and would otherwise be truncated in a default 23-byte MTU.
            int rc = ble_gattc_exchange_mtu(s_conn_handle, NULL, NULL);
            if (rc != 0) {
                ESP_LOGW(TAG, "ble_gattc_exchange_mtu rc=%d", rc);
            }
        } else {
            ESP_LOGW(TAG, "connect failed status=%d", event->connect.status);
            s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
            advertise();
        }
        break;
    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "disconnected reason=%d", event->disconnect.reason);
        s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
        s_notify_subscribed = false;
        advertise();
        break;
    case BLE_GAP_EVENT_ADV_COMPLETE:
        ESP_LOGI(TAG, "advertising complete");
        advertise();
        break;
    case BLE_GAP_EVENT_MTU:
        ESP_LOGI(TAG, "MTU updated conn=%u mtu=%u", event->mtu.conn_handle, event->mtu.value);
        break;
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (event->subscribe.attr_handle == s_event_handle) {
            s_notify_subscribed = event->subscribe.cur_notify != 0;
            ESP_LOGI(TAG, "event notify subscription=%d", s_notify_subscribed);
        }
        break;
    default:
        break;
    }
    return 0;
}

static int gatt_access(uint16_t conn_handle, uint16_t attr_handle,
                       struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    (void)conn_handle;
    (void)attr_handle;
    (void)arg;
    int rc;

    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        if (ble_uuid_cmp(ctxt->chr->uuid, &s_info_uuid.u) == 0) {
            char info[260];
            int len = snprintf(info, sizeof(info),
                               "{\"device_id\":\"medbox-01\",\"name\":\"%s\",\"fw\":\"%s\","
                               "\"features\":[\"face\",\"ble\",\"time_sync\",\"event_notify\"]}",
                               DEVICE_NAME, FW_VERSION);
            rc = os_mbuf_append(ctxt->om, info, len);
            return rc == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
        }
        if (ble_uuid_cmp(ctxt->chr->uuid, &s_event_uuid.u) == 0) {
            char snapshot[sizeof(s_last_event)];
            if (s_event_mutex) {
                xSemaphoreTake(s_event_mutex, portMAX_DELAY);
            }
            memcpy(snapshot, s_last_event, sizeof(snapshot));
            if (s_event_mutex) {
                xSemaphoreGive(s_event_mutex);
            }
            rc = os_mbuf_append(ctxt->om, snapshot, strlen(snapshot));
            return rc == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
        }
        return BLE_ATT_ERR_UNLIKELY;
    }

    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        if (ble_uuid_cmp(ctxt->chr->uuid, &s_time_uuid.u) != 0) {
            return BLE_ATT_ERR_UNLIKELY;
        }
        char buf[40] = {};
        uint16_t len = 0;
        rc = ble_hs_mbuf_to_flat(ctxt->om, buf, sizeof(buf) - 1, &len);
        if (rc != 0) {
            return BLE_ATT_ERR_UNLIKELY;
        }
        buf[len] = 0;
        const char *p = buf;
        if (strncmp(p, "TIME ", 5) == 0) {
            p += 5;
        }
        char *end = NULL;
        long long epoch = strtoll(p, &end, 10);
        while (end && (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n')) {
            end++;
        }
        if (end == p || !end || *end != '\0' || epoch <= 0) {
            ESP_LOGW(TAG, "invalid time write: '%s'", buf);
            return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        }
        struct timeval tv = { .tv_sec = (time_t)epoch, .tv_usec = 0 };
        if (settimeofday(&tv, NULL) != 0) {
            ESP_LOGE(TAG, "settimeofday failed");
            return BLE_ATT_ERR_UNLIKELY;
        }
        ESP_LOGI(TAG, "time synced epoch=%lld", epoch);
        return 0;
    }

    return BLE_ATT_ERR_UNLIKELY;
}

static void on_sync(void)
{
    int rc = ble_hs_util_ensure_addr(0);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_hs_util_ensure_addr rc=%d", rc);
        return;
    }
    rc = ble_hs_id_infer_auto(0, &s_own_addr_type);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_hs_id_infer_auto rc=%d", rc);
        return;
    }
    advertise();
}

static void on_reset(int reason)
{
    ESP_LOGW(TAG, "NimBLE host reset reason=%d", reason);
}

static void host_task(void *param)
{
    (void)param;
    nimble_port_run();
    nimble_port_freertos_deinit();
}

void ble_service_start(void)
{
    esp_err_t err = nvs_flash_init();
    if (err == ESP_ERR_NVS_NO_FREE_PAGES || err == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        err = nvs_flash_init();
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs_flash_init failed: %s", esp_err_to_name(err));
        return;
    }
    s_event_mutex = xSemaphoreCreateMutex();
    if (!s_event_mutex) {
        ESP_LOGE(TAG, "event mutex alloc failed");
        return;
    }

    err = nimble_port_init();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nimble_port_init failed: %s", esp_err_to_name(err));
        return;
    }
    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.reset_cb = on_reset;

    ble_svc_gap_init();
    ble_svc_gatt_init();
    int rc = ble_svc_gap_device_name_set(DEVICE_NAME);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_svc_gap_device_name_set rc=%d", rc);
    }
    rc = ble_gatts_count_cfg(s_svcs);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gatts_count_cfg rc=%d", rc);
        return;
    }
    rc = ble_gatts_add_svcs(s_svcs);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gatts_add_svcs rc=%d", rc);
        return;
    }
    nimble_port_freertos_init(host_task);
    ESP_LOGI(TAG, "BLE service starting as %s", DEVICE_NAME);
}

void ble_report_face(int face_id, const char *name, float similarity)
{
    char safe_name[64];
    size_t out = 0;
    if (name) {
        for (const unsigned char *p = (const unsigned char *)name;
             *p && out < sizeof(safe_name) - 1; ++p) {
            if (*p == '"' || *p == '\\' || *p < 0x20) {
                safe_name[out++] = '_';
            } else {
                safe_name[out++] = (char)*p;
            }
        }
    }
    safe_name[out] = '\0';

    long long ts = (long long)time(NULL);
    char json[sizeof(s_last_event)];
    if (s_event_mutex) {
        xSemaphoreTake(s_event_mutex, portMAX_DELAY);
    }
    s_event_id++;
    int len = snprintf(json, sizeof(json),
                       "{\"t\":\"face_checkin\",\"event_id\":%u,\"ts\":%lld,\"face_id\":%d,"
                       "\"name\":\"%s\",\"sim\":%.2f}",
                       (unsigned)s_event_id, ts, face_id, safe_name, (double)similarity);
    if (len > 0 && len < (int)sizeof(json)) {
        memcpy(s_last_event, json, (size_t)len + 1);
    } else {
        json[0] = '\0';
        ESP_LOGE(TAG, "event JSON formatting truncated or failed");
    }
    uint32_t event_id = s_event_id;
    if (s_event_mutex) {
        xSemaphoreGive(s_event_mutex);
    }
    ESP_LOGI(TAG, "face event id=%u face_id=%d sim=%.2f", (unsigned)event_id, face_id, (double)similarity);
    if (json[0] == '\0' || s_conn_handle == BLE_HS_CONN_HANDLE_NONE || !s_notify_subscribed) {
        ESP_LOGI(TAG, "phone not connected/subscribed; kept latest event for READ");
        return;
    }
    size_t payload_len = strlen(json);
    uint16_t mtu = ble_att_mtu(s_conn_handle);
    if (mtu <= 3 || payload_len > (size_t)(mtu - 3)) {
        ESP_LOGW(TAG, "event too large for ATT MTU=%u (payload=%u); kept for READ, request larger MTU",
                 mtu, (unsigned)payload_len);
        return;
    }
    struct os_mbuf *om = ble_hs_mbuf_from_flat(json, (uint16_t)payload_len);
    if (!om) {
        ESP_LOGE(TAG, "mbuf alloc failed");
        return;
    }
    int rc = ble_gatts_notify_custom(s_conn_handle, s_event_handle, om);
    if (rc != 0) {
        ESP_LOGW(TAG, "notify rc=%d (phone may not be subscribed; event still readable)", rc);
    }
}

void ble_log_status(void)
{
    char snapshot[sizeof(s_last_event)];
    if (s_event_mutex) {
        xSemaphoreTake(s_event_mutex, portMAX_DELAY);
    }
    memcpy(snapshot, s_last_event, sizeof(snapshot));
    if (s_event_mutex) {
        xSemaphoreGive(s_event_mutex);
    }
    ESP_LOGI(TAG, "connected=%d subscribed=%d adv_active=%d last_event=%s",
             s_conn_handle != BLE_HS_CONN_HANDLE_NONE, s_notify_subscribed,
             ble_gap_adv_active(), snapshot);
}
