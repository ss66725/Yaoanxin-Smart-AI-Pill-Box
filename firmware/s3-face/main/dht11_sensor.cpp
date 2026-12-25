/*
 * DHT11 单总线驱动实现（GPIO1）
 * ---------------------------------------------------------------------------
 * 时序参照 DHT11 datasheet：
 *   主机：拉低 >=18ms -> 释放总线
 *   DHT ：20~40us 后拉低 80us（响应）-> 拉高 80us -> 40bit
 *   每 bit：50us 低 + 高电平时长区分 0/1（26~28us=0，70us=1）
 *
 * 所有等待都有上限：任何一步超时立即返回 false，绝不死等、绝不 abort。
 * 微秒基准用 esp_timer_get_time()（1us 分辨率），间隔用 esp_rom_delay_us()。
 */
#include "dht11_sensor.hpp"

#include <string.h>

#include "driver/gpio.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "medbox_hw_config.h"

static const char *TAG = "DHT11";

/* 同一时刻只允许一条总线操作；跨任务并发时靠这个自旋锁挡住(读一次约 25ms) */
static portMUX_TYPE s_bus_mux = portMUX_INITIALIZER_UNLOCKED;

static bool s_inited = false;
static bool s_have_valid = false;
static float s_temp_c = 0.0f;
static float s_hum_pct = 0.0f;
static int64_t s_last_attempt_us = 0;
static uint32_t s_ok_count = 0;
static uint32_t s_fail_count = 0;
static bool s_boot_warned = false;

static inline gpio_num_t dht_pin(void)
{
    return (gpio_num_t)MEDBOX_PIN_DHT11_DAT;
}

/* 开漏输出模式下：写 0 = 拉低总线，写 1 = 释放（由上拉拉高）。
 * 所以这里不需要频繁切换输入/输出方向，也就不会在切换瞬间产生毛刺。 */
static inline void bus_drive_low(void)
{
    gpio_set_level(dht_pin(), 0);
}

static inline void bus_release(void)
{
    gpio_set_level(dht_pin(), 1);
}

/* 等到引脚变成 level，返回耗时(us)；超时返回 -1。timeout_us 必须有上限。 */
static int32_t wait_for_level(int level, uint32_t timeout_us)
{
    const int64_t t0 = esp_timer_get_time();
    while (gpio_get_level(dht_pin()) != level) {
        if ((int64_t)(esp_timer_get_time() - t0) > (int64_t)timeout_us) {
            return -1;
        }
    }
    return (int32_t)(esp_timer_get_time() - t0);
}

/* 采完 40bit（放在临界区里跑，避免 WiFi/摄像头中断把边沿测量拉长） */
static bool sample_40bits(uint8_t out[5])
{
    memset(out, 0, 5);

    /* 先确认总线真的被上拉起来了：刚释放时线上还在爬升，
     * 若跳过这一步会把"还没升起来"误当成 DHT11 的响应低电平。 */
    if (wait_for_level(1, MEDBOX_DHT11_EDGE_TIMEOUT_US) < 0) {
        return false;
    }
    /* DHT11 响应：拉低 80us */
    if (wait_for_level(0, MEDBOX_DHT11_EDGE_TIMEOUT_US) < 0) {
        return false;
    }
    /* 响应高电平 80us 结束 => 进入第 1 个 bit 的 50us 低电平 */
    if (wait_for_level(1, MEDBOX_DHT11_EDGE_TIMEOUT_US) < 0) {
        return false;
    }
    if (wait_for_level(0, MEDBOX_DHT11_EDGE_TIMEOUT_US) < 0) {
        return false;
    }

    for (int i = 0; i < 40; i++) {
        /* 等 50us 低电平结束后的上升沿 */
        if (wait_for_level(1, MEDBOX_DHT11_EDGE_TIMEOUT_US) < 0) {
            return false;
        }
        const int64_t rise_us = esp_timer_get_time();
        /* 等这个 bit 的高电平结束 */
        if (wait_for_level(0, MEDBOX_DHT11_EDGE_TIMEOUT_US) < 0) {
            return false;
        }
        const int64_t high_us = esp_timer_get_time() - rise_us;
        if (high_us > (int64_t)MEDBOX_DHT11_BIT_HIGH_ONE_US) {
            out[i >> 3] |= (uint8_t)(0x80u >> (i & 7));
        }
    }
    return true;
}

esp_err_t dht11_init(void)
{
    if (s_inited) {
        return ESP_OK;
    }

    gpio_config_t cfg = {};
    cfg.pin_bit_mask = (1ULL << MEDBOX_PIN_DHT11_DAT);
    cfg.mode = GPIO_MODE_INPUT_OUTPUT_OD;
    cfg.pull_up_en = MEDBOX_DHT11_USE_INTERNAL_PULLUP ? GPIO_PULLUP_ENABLE : GPIO_PULLUP_DISABLE;
    cfg.pull_down_en = GPIO_PULLDOWN_DISABLE;
    cfg.intr_type = GPIO_INTR_DISABLE;

    esp_err_t err = gpio_config(&cfg);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "GPIO%d config failed: %s", MEDBOX_PIN_DHT11_DAT, esp_err_to_name(err));
        return err;
    }
    bus_release();
    s_inited = true;
    ESP_LOGI(TAG, "ready: DAT=GPIO%d (open-drain, %s)", MEDBOX_PIN_DHT11_DAT,
             MEDBOX_DHT11_USE_INTERNAL_PULLUP ? "internal pullup on" : "no internal pullup");
    return ESP_OK;
}

bool dht11_read(float *temp_c, float *humidity_pct)
{
    if (!s_inited && dht11_init() != ESP_OK) {
        return false;
    }

    const int64_t now = esp_timer_get_time();

    /* 上电稳定期：DHT11 需要 ~1s 才能给有效数据，直接拒绝（不阻塞调用方） */
    if (now < (int64_t)MEDBOX_DHT11_POWERON_DELAY_MS * 1000) {
        if (!s_boot_warned) {
            s_boot_warned = true;
            ESP_LOGI(TAG, "power-on settle: skip reads for first %d ms",
                     MEDBOX_DHT11_POWERON_DELAY_MS);
        }
        return false;
    }

    /* DHT11 最快 1s 一次；比这更密的调用走缓存，不碰总线 */
    if (s_last_attempt_us != 0 &&
        (now - s_last_attempt_us) < (int64_t)MEDBOX_DHT11_MIN_INTERVAL_MS * 1000) {
        if (!s_have_valid) {
            return false;
        }
        if (temp_c) {
            *temp_c = s_temp_c;
        }
        if (humidity_pct) {
            *humidity_pct = s_hum_pct;
        }
        return true;
    }
    s_last_attempt_us = now;

    /* ---- 起始信号：拉低 >= 18ms 再释放 ---- */
    bus_drive_low();
    vTaskDelay(pdMS_TO_TICKS(MEDBOX_DHT11_START_LOW_MS));
    bus_release();

    uint8_t raw[5] = {0};
    bool ok;
#if MEDBOX_DHT11_USE_CRITICAL_SECTION
    portENTER_CRITICAL(&s_bus_mux);
    ok = sample_40bits(raw);
    portEXIT_CRITICAL(&s_bus_mux);
#else
    ok = sample_40bits(raw);
#endif

    if (!ok) {
        s_fail_count++;
        if ((s_fail_count % 10) == 1) {
            ESP_LOGW(TAG, "%u read(s) failed, no/bad response on GPIO%d (fails=%u)",
                     (unsigned)s_fail_count, MEDBOX_PIN_DHT11_DAT, (unsigned)s_fail_count);
        }
        return false;
    }

    /* ---- 校验 ---- */
    const uint8_t checksum = (uint8_t)(raw[0] + raw[1] + raw[2] + raw[3]);
    if (checksum != raw[4]) {
        s_fail_count++;
        ESP_LOGD(TAG, "checksum mismatch: %02x %02x %02x %02x sum=%02x (calc %02x)",
                 raw[0], raw[1], raw[2], raw[3], raw[4], checksum);
        return false;
    }

    /* DHT11: 湿度整数/小数、温度整数/小数；温度最高位为 1 表示零下
     * （部分 DHT11 小数位恒为 0，这里按 0.1 精度解析，不做四舍五入） */
    if (raw[0] > 100 || raw[3] > 9) {
        s_fail_count++;
        ESP_LOGD(TAG, "out-of-range frame: hum=%u.%u temp=%u.%u (fails=%u)",
                 raw[0], raw[1], raw[2], raw[3], (unsigned)s_fail_count);
        return false;
    }

    float t = (float)(raw[2] & 0x7Fu) + (float)raw[3] * 0.1f;
    if (raw[2] & 0x80u) {
        t = -t;
    }
    const float h = (float)raw[0] + (float)raw[1] * 0.1f;

    if (h < 0.0f || h > 100.0f || t < -40.0f || t > 80.0f) {
        s_fail_count++;
        ESP_LOGD(TAG, "implausible value t=%.1f h=%.1f, dropped", t, h);
        return false;
    }

    s_temp_c = t;
    s_hum_pct = h;
    s_have_valid = true;
    s_ok_count++;
    ESP_LOGD(TAG, "t=%.1fC h=%.1f%%", s_temp_c, s_hum_pct);

    if (temp_c) {
        *temp_c = s_temp_c;
    }
    if (humidity_pct) {
        *humidity_pct = s_hum_pct;
    }
    return true;
}

bool dht11_read_cached(float *temp_c, float *humidity_pct)
{
    if (!s_have_valid) {
        return false;
    }
    if (temp_c) {
        *temp_c = s_temp_c;
    }
    if (humidity_pct) {
        *humidity_pct = s_hum_pct;
    }
    return true;
}

bool dht11_has_valid(void)
{
    return s_have_valid;
}

uint32_t dht11_ok_count(void)
{
    return s_ok_count;
}

uint32_t dht11_fail_count(void)
{
    return s_fail_count;
}
