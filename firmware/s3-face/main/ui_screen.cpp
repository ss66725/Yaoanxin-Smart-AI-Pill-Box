#include "ui_screen.hpp"

#include "cJSON.h"
#include "checkin_net.hpp"
#include "driver/i2c_master.h"
#include "esp_heap_caps.h"
#include "esp_http_client.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "voice_assistant.hpp"

#include <cstdio>
#include <cstring>

// 1.3" 128x64 OLED (SSD1306, 4-pin I2C) 文字界面。
// 引脚（ST7789 停用后空出）：SCL=GPIO47, SDA=GPIO21, VCC=3V3, GND。
// 只画 8 行 x 21 字符的 ASCII，不做图形/摄像头画面。

static const char *TAG = "OLED";

namespace {

constexpr int kSclGpio = 47;
constexpr int kSdaGpio = 21;
constexpr int kWidth = 128;
constexpr int kHeight = 64;
constexpr int kLines = 8;
constexpr int kCharW = 6;   // 5 px glyph + 1 px spacing

i2c_master_bus_handle_t s_bus = nullptr;
i2c_master_dev_handle_t s_dev = nullptr;
bool s_ready = false;
SemaphoreHandle_t s_mtx = nullptr;

uint8_t s_fb[kLines][kWidth];  // 8 pages
char s_last[6][48] = {{0}};

// 5x7 ASCII 字体（由 Consolas 9px 提取），只含 A-Z 0-9 和少量符号。
struct Glyph {
    char ch;
    uint8_t cols[5];
};
static const Glyph kFont[] = {
#include "oled_font5x7.inc"
};

const Glyph *find_glyph(char c)
{
    if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
    for (const auto &g : kFont) {
        if (g.ch == c) return &g;
    }
    return nullptr;
}

esp_err_t ssd1306_cmd(uint8_t cmd)
{
    uint8_t buf[2] = {0x00, cmd};
    return i2c_master_transmit(s_dev, buf, sizeof(buf), 100);
}

esp_err_t ssd1306_cmds(const uint8_t *cmds, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        esp_err_t err = ssd1306_cmd(cmds[i]);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

esp_err_t ssd1306_flush()
{
    // 页寻址：SSD1306 与 SH1106 都支持（SH1106 不支持 0x21/0x22）。
    // SH1106 是 132 列，常见模组需要右移 2 列；SSD1306 只是整体右移 2px，无碍。
    const int xoff = 2;
    for (int page = 0; page < kLines; page++) {
        uint8_t pos[4] = {0x00, static_cast<uint8_t>(0xB0 | page),
                          static_cast<uint8_t>(xoff & 0x0F),
                          static_cast<uint8_t>(0x10 | ((xoff >> 4) & 0x0F))};
        esp_err_t err = i2c_master_transmit(s_dev, pos, sizeof(pos), 100);
        if (err != ESP_OK) return err;
        uint8_t buf[1 + kWidth];
        buf[0] = 0x40;  // 数据流
        memcpy(buf + 1, s_fb[page], kWidth);
        err = i2c_master_transmit(s_dev, buf, sizeof(buf), 200);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

void draw_line(int line, const char *text)
{
    if (line < 0 || line >= kLines) return;
    memset(s_fb[line], 0, kWidth);
    int x = 0;
    for (const char *p = text; *p && x + kCharW <= kWidth; p++) {
        const Glyph *g = find_glyph(*p);
        if (!g) g = find_glyph(' ');
        if (!g) {
            x += kCharW;
            continue;
        }
        for (int col = 0; col < 5; col++) {
            s_fb[line][x + col] = g->cols[col];
        }
        x += kCharW;
    }
}

bool ssd1306_init()
{
    i2c_master_bus_config_t bus_cfg = {};
    bus_cfg.i2c_port = I2C_NUM_0;
    bus_cfg.sda_io_num = static_cast<gpio_num_t>(kSdaGpio);
    bus_cfg.scl_io_num = static_cast<gpio_num_t>(kSclGpio);
    bus_cfg.clk_source = I2C_CLK_SRC_DEFAULT;
    bus_cfg.glitch_ignore_cnt = 7;
    bus_cfg.flags.enable_internal_pullup = true;

    esp_err_t err = i2c_new_master_bus(&bus_cfg, &s_bus);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "i2c bus init failed: %s", esp_err_to_name(err));
        return false;
    }

    uint8_t addr = 0;
    if (i2c_master_probe(s_bus, 0x3C, 100) == ESP_OK) {
        addr = 0x3C;
    } else if (i2c_master_probe(s_bus, 0x3D, 100) == ESP_OK) {
        addr = 0x3D;
    }
    if (addr == 0) {
        ESP_LOGE(TAG, "no SSD1306 found at 0x3C/0x3D (check SDA=21 SCL=47 VCC 3V3)");
        return false;
    }
    i2c_device_config_t dev_cfg = {};
    dev_cfg.dev_addr_length = I2C_ADDR_BIT_LEN_7;
    dev_cfg.device_address = addr;
    dev_cfg.scl_speed_hz = 400000;
    err = i2c_master_bus_add_device(s_bus, &dev_cfg, &s_dev);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "add device failed: %s", esp_err_to_name(err));
        return false;
    }

    const uint8_t init_a[] = {
        0xAE,        // display off
        0xD5, 0x80,  // clock div
        0xA8, 0x3F,  // multiplex 64
        0xD3, 0x00,  // offset
        0x40,        // start line 0
        0x8D, 0x14,  // charge pump on
        0xA1,        // segment remap
        0xC8,        // COM scan desc
        0xDA, 0x12,  // COM pins
        0x81, 0xCF,  // contrast
        0xD9, 0xF1,  // precharge
        0xDB, 0x40,  // VCOMH
        0xA4,        // display follows RAM
        0xA6,        // normal (not inverted)
        0x2E,        // deactivate scroll
    };
    err = ssd1306_cmds(init_a, sizeof(init_a));
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "init cmds failed: %s", esp_err_to_name(err));
        return false;
    }
    vTaskDelay(pdMS_TO_TICKS(120));  // 电荷泵起振
    const uint8_t init_b[] = {0xAF};  // display on
    err = ssd1306_cmds(init_b, sizeof(init_b));
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "display on failed: %s", esp_err_to_name(err));
        return false;
    }
    ESP_LOGI(TAG, "SSD1306 ready at 0x%02X (SDA=%d SCL=%d)", addr, kSdaGpio, kSclGpio);
    return true;
}

// --- 数据：人脸 / 下次用药 / 三仓 / 语音 -------------------------------------
char s_face[48] = "NO FACE";
char s_next[48] = "NEXT  --:--";
char s_env[48] = "TEMP --  HUM --";
char s_servo[48] = "L:-- M:-- R:--";
char s_voice[32] = "VOICE IDLE";
char s_status[48] = "";

void render()
{
    if (!s_ready) return;
    // 只在内容变化时重画，减少 I2C 流量
    const char *cur[6] = {s_face, s_next, s_env, s_servo, s_voice, s_status};
    bool changed = false;
    for (int i = 0; i < 6; i++) {
        if (strcmp(s_last[i], cur[i]) != 0) {
            snprintf(s_last[i], sizeof(s_last[i]), "%s", cur[i]);
            changed = true;
        }
    }
    if (!changed) return;
    if (s_mtx) xSemaphoreTake(s_mtx, portMAX_DELAY);
    draw_line(0, "AI MEDBOX");
    draw_line(1, s_face);
    draw_line(2, s_next);
    draw_line(3, s_env);
    draw_line(4, s_servo);
    draw_line(5, s_voice);
    draw_line(6, s_status);
    ssd1306_flush();
    if (s_mtx) xSemaphoreGive(s_mtx);
}

void refresh_dashboard()
{
    if (!checkin_net_connected()) return;
    char url[160];
    snprintf(url, sizeof(url), "%s/api/dashboard?user_id=1", checkin_net_base_url());
    static char *buf = nullptr;
    if (!buf) {
        buf = static_cast<char *>(heap_caps_malloc(8192, MALLOC_CAP_SPIRAM));
        if (!buf) return;
    }
    buf[0] = '\0';
    esp_http_client_config_t cfg = {};
    cfg.url = url;
    cfg.timeout_ms = 6000;
    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (!client) return;
    esp_err_t err = esp_http_client_open(client, 0);
    if (err == ESP_OK) {
        esp_http_client_fetch_headers(client);
        int n = esp_http_client_read_response(client, buf, 8191);
        if (n > 0) {
            buf[n] = '\0';
            cJSON *root = cJSON_Parse(buf);
            if (root) {
                cJSON *next = cJSON_GetObjectItem(root, "next");
                cJSON *time = cJSON_IsObject(next) ? cJSON_GetObjectItem(next, "time") : nullptr;
                snprintf(s_next, sizeof(s_next), "NEXT %s", cJSON_IsString(time) ? time->valuestring : "--:--");
                cJSON *env = cJSON_GetObjectItem(root, "environment");
                if (cJSON_IsObject(env)) {
                    cJSON *t = cJSON_GetObjectItem(env, "temp_c");
                    cJSON *h = cJSON_GetObjectItem(env, "humidity_pct");
                    bool alert = cJSON_IsTrue(cJSON_GetObjectItem(env, "alert"));
                    snprintf(s_env, sizeof(s_env), "%s%.1fC %.0f%%", alert ? "ALERT " : "",
                             cJSON_IsNumber(t) ? t->valuedouble : 0.0,
                             cJSON_IsNumber(h) ? h->valuedouble : 0.0);
                }
                cJSON *states = cJSON_GetObjectItem(root, "servo_states");
                if (cJSON_IsArray(states)) {
                    bool open[4] = {false, false, false, false};
                    cJSON *it = nullptr;
                    cJSON_ArrayForEach(it, states) {
                        cJSON *slot = cJSON_GetObjectItem(it, "slot");
                        cJSON *st = cJSON_GetObjectItem(it, "state");
                        if (cJSON_IsNumber(slot) && cJSON_IsString(st)) {
                            int idx = slot->valueint;
                            if (idx >= 1 && idx <= 3) open[idx] = (strcmp(st->valuestring, "open") == 0);
                        }
                    }
                    snprintf(s_servo, sizeof(s_servo), "L:%s M:%s R:%s",
                             open[1] ? "OPEN" : "CLOSE", open[2] ? "OPEN" : "CLOSE",
                             open[3] ? "OPEN" : "CLOSE");
                }
                cJSON_Delete(root);
            }
        }
    }
    esp_http_client_cleanup(client);
}

void oled_task(void *)
{
    int64_t last = -100000;
    while (true) {
        vTaskDelay(pdMS_TO_TICKS(1000));
        int64_t now = esp_timer_get_time() / 1000;
        snprintf(s_voice, sizeof(s_voice), "VOICE %s", voice_assistant_state());
        if (now - last >= 15000) {
            last = now;
            refresh_dashboard();
        }
        render();
    }
}

} // namespace

bool ui_screen_init()
{
    if (s_ready) return true;
    s_mtx = xSemaphoreCreateMutex();
    if (!ssd1306_init()) return false;
    vTaskDelay(pdMS_TO_TICKS(100));
    s_ready = true;
    render();
    if (xTaskCreate(oled_task, "oled_task", 6144, nullptr, 1, nullptr) != pdPASS) {
        ESP_LOGE(TAG, "oled task creation FAILED");
    }
    ESP_LOGI(TAG, "text UI ready, internal free=%u",
             (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    return true;
}

void ui_screen_set_face(const char *text)
{
    snprintf(s_face, sizeof(s_face), "%s", (text && *text) ? text : "NO FACE");
    render();
}

void ui_screen_set_status(const char *text)
{
    snprintf(s_status, sizeof(s_status), "%s", (text && *text) ? text : "");
    render();
}

void ui_screen_log_memory()
{
    ESP_LOGI(TAG, "internal free=%u largest=%u psram free=%u",
             (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
             (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
             (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
}
