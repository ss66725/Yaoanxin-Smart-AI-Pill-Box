#include "medbox_board.hpp"

#include "button_input.hpp"
#include "checkin_net.hpp"
#include "dht11_sensor.hpp"
#include "cJSON.h"
#include "esp_http_client.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "medbox_hw_config.h"
#include "servo_bank.hpp"
#include "voice_assistant.hpp"

#include <cstdio>
#include <cstring>

static const char *TAG = "BOARD";

namespace {

constexpr int kPollMs = MEDBOX_INPUT_POLL_MS;         // 10 ms
constexpr int kEnvReportMs = 30000;                    // 每 30 s 上报一次温湿度
constexpr int kCommandPollMs = 1000;                   // 每 1 s 拉一次网关命令
constexpr int kHttpTimeoutMs = 6000;

struct BoardCtx {
    char base[96];
    int64_t last_env_ms = -100000;
    int64_t last_cmd_ms = 0;
    bool alert = false;
    bool dht_ok = false;
    float temp_c = 0;
    float humidity = 0;
    bool started = false;
};

BoardCtx g_ctx;

void ensure_voice_ready();  // 延迟初始化（定义在文件后部）

// --- 简单 HTTP 辅助：返回状态码，-1 表示失败 ---------------------------------
int http_get_json(const char *url, char *resp, size_t resp_len)
{
    esp_http_client_config_t cfg = {};
    cfg.url = url;
    cfg.timeout_ms = kHttpTimeoutMs;
    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (!client) return -1;
    esp_err_t err = esp_http_client_open(client, 0);
    int status = -1;
    if (err == ESP_OK) {
        esp_http_client_fetch_headers(client);
        int n = esp_http_client_read_response(client, resp, resp_len - 1);
        status = esp_http_client_get_status_code(client);
        if (n < 0) n = 0;
        resp[n] = '\0';
    } else {
        ESP_LOGW(TAG, "GET %s failed: %s", url, esp_err_to_name(err));
    }
    esp_http_client_close(client);
    esp_http_client_cleanup(client);
    return status;
}

int http_post_json(const char *url, const char *body, char *resp, size_t resp_len)
{
    esp_http_client_config_t cfg = {};
    cfg.url = url;
    cfg.timeout_ms = kHttpTimeoutMs;
    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (!client) return -1;
    const int body_len = static_cast<int>(strlen(body));
    esp_http_client_set_method(client, HTTP_METHOD_POST);
    esp_http_client_set_header(client, "Content-Type", "application/json");
    esp_http_client_set_post_field(client, body, body_len);

    int status = -1;
    // perform() 会先读完 body，之后 read() 拿不到响应；必须手动 open/write/读。
    esp_err_t err = esp_http_client_open(client, body_len);
    if (err == ESP_OK) {
        int written = esp_http_client_write(client, body, body_len);
        if (written == body_len) {
            esp_http_client_fetch_headers(client);
            int n = esp_http_client_read_response(client, resp, static_cast<int>(resp_len - 1));
            status = esp_http_client_get_status_code(client);
            if (n < 0) n = 0;
            resp[n] = '\0';
        } else {
            ESP_LOGW(TAG, "POST %s write failed (%d/%d)", url, written, body_len);
        }
        esp_http_client_close(client);
    } else {
        ESP_LOGW(TAG, "POST %s open failed: %s", url, esp_err_to_name(err));
    }
    esp_http_client_cleanup(client);
    return status;
}

// --- 简单的 JSON 字符串取字段（够用即可，不做完整解析） ----------------------
bool json_int(const char *json, const char *key, int *out)
{
    if (!json || !key || !out) return false;
    char pat[48];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p && (*p == ' ' || *p == ':')) p++;
    if (*p < '0' || *p > '9') {
        if (*p == '-') return false;
        return false;
    }
    *out = atoi(p);
    return true;
}

bool json_str(const char *json, const char *key, char *out, size_t out_len)
{
    if (!json || !key || !out || out_len == 0) return false;
    char pat[48];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p && (*p == ' ' || *p == ':')) p++;
    if (*p != '"') return false;
    p++;
    const char *end = strchr(p, '"');
    if (!end) return false;
    size_t n = static_cast<size_t>(end - p);
    if (n >= out_len) n = out_len - 1;
    memcpy(out, p, n);
    out[n] = '\0';
    return true;
}

// --- 上报三仓状态 ------------------------------------------------------------
void report_servo_state()
{
    if (!checkin_net_connected()) return;
    char body[256];
    int len = 0;
    len += snprintf(body + len, sizeof(body) - len,
                    "{\"device_id\":\"medbox-01\",\"states\":[");
    for (int slot = 1; slot <= MEDBOX_SERVO_SLOT_COUNT; slot++) {
        if (len < 0 || len >= static_cast<int>(sizeof(body))) return;
        float angle = servo_bank_get_angle(slot);
        len += snprintf(body + len, sizeof(body) - len,
                        "%s{\"slot\":%d,\"state\":\"%s\",\"angle\":%d}",
                        slot == 1 ? "" : ",", slot, servo_bank_is_open(slot) ? "open" : "closed",
                        static_cast<int>(angle + 0.5f));
    }
    snprintf(body + len, sizeof(body) - len, "]}");

    char url[160];
    snprintf(url, sizeof(url), "%s/api/device/servo_state", g_ctx.base);
    char resp[256] = {};
    int status = http_post_json(url, body, resp, sizeof(resp));
    if (status >= 200 && status < 300) {
        ESP_LOGI(TAG, "servo_state reported (HTTP %d)", status);
    } else {
        ESP_LOGW(TAG, "servo_state report failed (HTTP %d)", status);
    }
}

void apply_servo_command(int slot, const char *action, float angle)
{
    if (slot < 1 || slot > MEDBOX_SERVO_SLOT_COUNT) return;
    if (angle < 0 || angle > 180) {
        angle = (strcmp(action, "open") == 0) ? MEDBOX_SERVO_OPEN_DEG : MEDBOX_SERVO_CLOSE_DEG;
    }
    // 10ms 轮询里用 _now，避免限速阻塞住输入轮询
    servo_bank_set_angle_now(slot, angle);
    ESP_LOGI(TAG, "servo slot=%d action=%s angle=%.0f -> %s", slot, action, (double)angle,
             servo_state_str(slot));
    report_servo_state();
}

// --- 网关命令轮询 -----------------------------------------------------------
void poll_gateway_command()
{
    if (!checkin_net_connected()) return;
    char url[200];
    snprintf(url, sizeof(url), "%s/api/device/command?device_id=medbox-01", g_ctx.base);
    char resp[384] = {};
    int status = http_get_json(url, resp, sizeof(resp));
    if (status != 200) {
        if (status != -1) ESP_LOGW(TAG, "command poll HTTP %d", status);
        return;
    }
    char cmd[24] = {};
    if (!json_str(resp, "cmd", cmd, sizeof(cmd)) || strcmp(cmd, "none") == 0) return;

    if (strcmp(cmd, "servo") == 0) {
        int slot = 0;
        int angle = -1;
        char action[16] = {};
        json_int(resp, "slot", &slot);
        json_int(resp, "angle", &angle);
        json_str(resp, "action", action, sizeof(action));
        ESP_LOGI(TAG, "cmd: servo slot=%d action=%s angle=%d", slot, action, angle);
        apply_servo_command(slot, action, static_cast<float>(angle));
    } else if (strcmp(cmd, "open") == 0) {
        ESP_LOGI(TAG, "cmd: legacy open -> open all three");
        for (int slot = 1; slot <= MEDBOX_SERVO_SLOT_COUNT; slot++) {
            servo_bank_set_angle_now(slot, MEDBOX_SERVO_OPEN_DEG);
        }
        report_servo_state();
    } else {
        ESP_LOGW(TAG, "unknown cmd: %s", cmd);
    }
}

// --- DHT11 上报 -------------------------------------------------------------
void poll_environment(int64_t now_ms, bool force)
{
    if (!force && now_ms - g_ctx.last_env_ms < kEnvReportMs) return;
    float t = 0, h = 0;
    bool ok = dht11_read(&t, &h);
    if (!ok) {
        ESP_LOGW(TAG, "DHT11 read failed (ok=%u fail=%u)", (unsigned)dht11_ok_count(),
                 (unsigned)dht11_fail_count());
        return;
    }
    g_ctx.dht_ok = true;
    g_ctx.temp_c = t;
    g_ctx.humidity = h;
    g_ctx.last_env_ms = now_ms;
    ESP_LOGI(TAG, "DHT11: %.1fC %.1f%%", (double)t, (double)h);
    if (!checkin_net_connected()) return;

    char body[192];
    snprintf(body, sizeof(body),
             "{\"device_id\":\"medbox-01\",\"temp_c\":%.1f,\"humidity_pct\":%.1f}",
             (double)t, (double)h);
    char url[160];
    snprintf(url, sizeof(url), "%s/api/device/environment", g_ctx.base);
    char resp[512] = {};
    int status = http_post_json(url, body, resp, sizeof(resp));
    if (status >= 200 && status < 300) {
        cJSON *root = cJSON_Parse(resp);
        bool alert = false, newly = false;
        if (root) {
            alert = cJSON_IsTrue(cJSON_GetObjectItem(root, "alert"));
            newly = cJSON_IsTrue(cJSON_GetObjectItem(root, "newly_alert"));
            cJSON_Delete(root);
        }
        if (alert != g_ctx.alert) {
            g_ctx.alert = alert;
            ESP_LOGW(TAG, "environment alert=%d", alert);
            if (alert) {
                ensure_voice_ready();
                voice_assistant_play_alert_beep();
            }
        } else if (newly) {
            ensure_voice_ready();
            voice_assistant_play_alert_beep();
        }
        ESP_LOGI(TAG, "environment reported: %s", resp);
    } else {
        ESP_LOGW(TAG, "environment report failed (HTTP %d)", status);
    }
}

// --- 按键：确认服药 ---------------------------------------------------------
void confirm_taken()
{
    ESP_LOGI(TAG, "button: confirm taken");
    if (!checkin_net_connected()) return;
    char url[160];
    snprintf(url, sizeof(url), "%s/api/device/confirm_taken", g_ctx.base);
    const char *body = "{\"device_id\":\"medbox-01\",\"face_id\":1,\"user_id\":1}";
    char resp[512] = {};
    int status = http_post_json(url, body, resp, sizeof(resp));
    if (status >= 200 && status < 300) {
        ESP_LOGI(TAG, "taken confirmed: %s", resp);
    } else {
        ESP_LOGW(TAG, "confirm_taken failed (HTTP %d): %s", status, resp);
    }
}

// --- 语音延迟初始化 ---------------------------------------------------------
void ensure_voice_ready()
{
    static bool inited = false;
    if (inited) return;
    esp_err_t err = voice_assistant_init(g_ctx.base);
    if (err == ESP_OK) {
        inited = true;
    } else {
        ESP_LOGE(TAG, "voice init failed: %s", esp_err_to_name(err));
    }
}

// --- 主任务 -----------------------------------------------------------------
void board_task(void *arg)
{
    (void)arg;
    int64_t last_input_ms = 0;
    while (true) {
        vTaskDelay(pdMS_TO_TICKS(kPollMs));
        int64_t now_ms = esp_timer_get_time() / 1000;

        // 输入轮询（按键/触摸）
        button_input_poll();
        if (button_input_take_click()) {
            confirm_taken();
        }
        if (button_input_take_touch()) {
            ensure_voice_ready();
            ESP_LOGI(TAG, "touch: voice toggle");
            voice_assistant_on_touch();
        }

        // DHT11：每 2 s 读一次（缓存间隔由驱动控制），上报按 30 s
        if (now_ms - last_input_ms >= MEDBOX_DHT11_SAMPLE_PERIOD_MS) {
            last_input_ms = now_ms;
            poll_environment(now_ms, false);
        }

        // 网关命令轮询
        if (now_ms - g_ctx.last_cmd_ms >= kCommandPollMs) {
            g_ctx.last_cmd_ms = now_ms;
            poll_gateway_command();
        }
    }
}

} // namespace

esp_err_t medbox_board_start(const char *gateway_base)
{
    if (g_ctx.started) return ESP_OK;
    strlcpy(g_ctx.base, gateway_base ? gateway_base : checkin_net_base_url(), sizeof(g_ctx.base));
    // 去掉结尾斜杠
    size_t n = strlen(g_ctx.base);
    while (n > 0 && g_ctx.base[n - 1] == '/') {
        g_ctx.base[--n] = '\0';
    }

    esp_err_t err = ESP_OK;
#if MEDBOX_TEST_SKIP_SERVO
    ESP_LOGW(TAG, "TEST: servo init skipped");
#else
    err = servo_bank_init();
    if (err != ESP_OK) ESP_LOGE(TAG, "servo_bank_init: %s", esp_err_to_name(err));
#endif

    err = dht11_init();
    if (err != ESP_OK) ESP_LOGE(TAG, "dht11_init: %s", esp_err_to_name(err));

    err = button_input_init();
    if (err != ESP_OK) ESP_LOGE(TAG, "button_input_init: %s", esp_err_to_name(err));
    ESP_LOGI(TAG, "touch enabled=%d idle=%d", button_input_touch_enabled(),
             button_input_touch_idle_level());

    // 语音模块延迟到第一次触摸再初始化：I2S 全双工要 16KB 内部 DMA，
    // 开机就分配会挤掉 LVGL/摄像头，且实测会拖慢 WiFi。

    BaseType_t ok = xTaskCreatePinnedToCore(board_task, "medbox_board", 3072, nullptr, 2, nullptr, 1);
    if (ok != pdPASS) {
        ESP_LOGE(TAG, "board task creation FAILED");
        return ESP_FAIL;
    }
    g_ctx.started = true;
    ESP_LOGI(TAG, "board started: gateway=%s", g_ctx.base);
    return ESP_OK;
}

void medbox_board_servo_toggle(int slot)
{
    bool open = !servo_bank_is_open(slot);
    esp_err_t err = servo_bank_set_state(slot, open);
    ESP_LOGI(TAG, "servo %d -> %s (%s)", slot, servo_state_str(slot), esp_err_to_name(err));
    report_servo_state();
}

esp_err_t medbox_board_servo_set(int slot, bool open)
{
    esp_err_t err = servo_bank_set_state(slot, open);
    ESP_LOGI(TAG, "servo %d -> %s (%s)", slot, servo_state_str(slot), esp_err_to_name(err));
    report_servo_state();
    return err;
}

void medbox_board_print_status()
{
    float t = 0, h = 0;
    bool ok = dht11_read_cached(&t, &h);
    ESP_LOGI(TAG, "=== status ===");
    ESP_LOGI(TAG, "link=%d base=%s", checkin_net_connected(), g_ctx.base);
    if (ok) {
        ESP_LOGI(TAG, "DHT11: %.1fC %.1f%% alert=%d ok=%u fail=%u", (double)t, (double)h,
                 g_ctx.alert, (unsigned)dht11_ok_count(), (unsigned)dht11_fail_count());
    } else {
        ESP_LOGW(TAG, "DHT11: no valid reading (ok=%u fail=%u)", (unsigned)dht11_ok_count(),
                 (unsigned)dht11_fail_count());
    }
    for (int slot = 1; slot <= MEDBOX_SERVO_SLOT_COUNT; slot++) {
        ESP_LOGI(TAG, "servo %d: %s angle=%.0f pin=%d", slot, servo_state_str(slot),
                 (double)servo_bank_get_angle(slot), servo_bank_pin(slot));
    }
    ESP_LOGI(TAG, "input: click=%u touch=%u touch_enabled=%d idle=%d raw_touch=%d raw_btn=%d",
             button_input_click_count(), button_input_touch_count(), button_input_touch_enabled(),
             button_input_touch_idle_level(), button_input_touch_raw(),
             button_input_button_raw());
    ESP_LOGI(TAG, "voice: %s busy=%d", voice_assistant_state(), voice_assistant_is_busy());
}

void medbox_board_voice_touch()
{
    ensure_voice_ready();
    voice_assistant_on_touch();
}

void medbox_board_beep_alert()
{
    ensure_voice_ready();
    voice_assistant_play_alert_beep();
}

void medbox_board_confirm_taken()
{
    confirm_taken();
}


bool medbox_board_dht_latest(float *temp_c, float *humidity_pct)
{
    if (!g_ctx.dht_ok) return false;
    if (temp_c) *temp_c = g_ctx.temp_c;
    if (humidity_pct) *humidity_pct = g_ctx.humidity;
    return true;
}

bool medbox_board_env_alert()
{
    return g_ctx.alert;
}

void medbox_board_test_tone(void)
{
    ensure_voice_ready();
    ESP_LOGI(TAG, "tone 1kHz 1s");
    voice_assistant_play_tone(1000, 1000);
}

void medbox_board_test_loopback(void)
{
    ensure_voice_ready();
    ESP_LOGI(TAG, "loopback 3s: speak into INMP441 now");
    voice_assistant_loopback_test(3000);
}

void medbox_board_loopback(int duration_ms)
{
    ensure_voice_ready();
    ESP_LOGI(TAG, "loopback test: recording %d ms then playing back on speaker", duration_ms);
    voice_assistant_loopback_test(duration_ms);
}

void medbox_board_tone(int freq_hz, int duration_ms)
{
    ensure_voice_ready();
    ESP_LOGI(TAG, "tone test: %d Hz for %d ms", freq_hz, duration_ms);
    voice_assistant_play_tone(freq_hz, duration_ms);
}

void medbox_board_record_test(void)
{
    ensure_voice_ready();
    ESP_LOGI(TAG, "MIC TEST: talk for 5 seconds, then watch the summary");
    voice_assistant_record_start(5000);
}
