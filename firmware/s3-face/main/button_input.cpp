/*
 * 按键 + 触摸 输入实现（GPIO3 / GPIO14）
 * ---------------------------------------------------------------------------
 * 全部靠 button_input_poll() 的软件消抖，不用 GPIO 中断：
 *   - 中断在频闪/长线/悬空时容易被噪声打爆，且 ISR 里也不好做 50ms 计时；
 *   - 10ms 轮询一次、用 esp_timer 记边沿时间，40/50ms 消抖精度足够。
 *
 * 事件用 std::atomic<bool> 做"一次性标志"：take 时 exchange(false)，
 * 天然"取后清零"，poll 和 take 在不同任务里也不会丢/重。
 */
#include "button_input.hpp"

#include <atomic>

#include "driver/gpio.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "medbox_hw_config.h"

static const char *TAG = "INPUT";

/* 一路输入的消抖状态 */
typedef struct {
    int raw;            /* 最近一次采到的原始电平 */
    int64_t change_us;  /* 最近一次电平变化的时间 */
    bool stable_active; /* 消抖后的逻辑状态（按键=按下；触摸=偏离空闲） */
} edge_state_t;

static edge_state_t s_btn = {1, 0, false};
static edge_state_t s_touch = {1, 0, false};

static int s_touch_idle = -1;      /* 上电探测到的空闲电平 */
static bool s_touch_enabled = false;
static bool s_inited = false;

static std::atomic<bool> s_click_flag(false);
static std::atomic<bool> s_touch_flag(false);
static std::atomic<unsigned> s_click_count(0);
static std::atomic<unsigned> s_touch_count(0);

static inline gpio_num_t btn_pin(void)
{
    return (gpio_num_t)MEDBOX_PIN_BUTTON;
}

static inline gpio_num_t touch_pin(void)
{
    return (gpio_num_t)MEDBOX_PIN_TOUCH;
}

static esp_err_t configure_input(int pin, bool internal_pullup)
{
    gpio_config_t cfg = {};
    cfg.pin_bit_mask = (1ULL << pin);
    cfg.mode = GPIO_MODE_INPUT;
    cfg.pull_up_en = internal_pullup ? GPIO_PULLUP_ENABLE : GPIO_PULLUP_DISABLE;
    cfg.pull_down_en = GPIO_PULLDOWN_DISABLE; /* 触摸脚两个上下拉都关，别干扰未知模块 */
    cfg.intr_type = GPIO_INTR_DISABLE;
    return gpio_config(&cfg);
}

/*
 * 悬空检测：用内部 45k 上/下拉"轻拉一下"再看电平。
 * 真接了模块时输出是推挽的，45k 拉不动它；引脚悬空（模块没接）会跟着内部上下拉走。
 * 只借用 2~3ms，副作用是给模块输出灌 0.07mA，可以忽略。
 */
static bool detect_pin_driven(int idle_level)
{
    const gpio_num_t pin = touch_pin();
    const int pull_level = idle_level ? 0 : 1; /* 用"相反"的上下拉去拉 */

    if (pull_level) {
        gpio_pullup_en(pin);
    } else {
        gpio_pulldown_en(pin);
    }
    vTaskDelay(pdMS_TO_TICKS(2));
    const int v = gpio_get_level(pin);
    if (pull_level) {
        gpio_pullup_dis(pin);
    } else {
        gpio_pulldown_dis(pin);
    }
    vTaskDelay(pdMS_TO_TICKS(1));
    return v == idle_level; /* 电平没被拉动 => 有真实驱动 */
}

/*
 * 上电探测触摸空闲电平。
 * 150ms 窗口里电平来回跳 => 模块没接、OUT 悬空，或线太长拾噪；
 * 再补一个轻拉测试，防止悬空脚刚好稳定在某个电平被误当成"空闲"。
 * 判定不通过就禁用触摸，只留日志供核对。
 */
static void probe_touch_idle(void)
{
    const int64_t t0 = esp_timer_get_time();
    int raw = gpio_get_level(touch_pin());
    int last = raw;
    int transitions = 0;

    while ((esp_timer_get_time() - t0) < (int64_t)MEDBOX_TOUCH_PROBE_MS * 1000) {
        const int v = gpio_get_level(touch_pin());
        if (v != last) {
            transitions++;
            last = v;
        }
        vTaskDelay(pdMS_TO_TICKS(2));
    }

    const int idle = last;
    const bool stable = (transitions <= 1) && (gpio_get_level(touch_pin()) == idle);
    const bool driven = detect_pin_driven(idle);

    s_touch_idle = idle;

    bool ok = stable;
#if MEDBOX_TOUCH_REQUIRE_DRIVEN
    ok = ok && driven;
#endif
#if MEDBOX_TOUCH_REQUIRE_STABLE_PROBE
    s_touch_enabled = ok;
#else
    s_touch_enabled = true;
    (void)ok;
#endif

    const char *reason = s_touch_enabled ? "enabled"
                                         : (driven ? "level unstable -> disabled"
                                                   : "pin not driven / floating -> disabled");

    if (s_touch_enabled) {
        ESP_LOGI(TAG,
                 "TOUCH idle level=%d (probe=%dms, transitions=%d, driven=%d) -> active level=%d, %s",
                 idle, MEDBOX_TOUCH_PROBE_MS, transitions, (int)driven, 1 - idle, reason);
    } else {
        ESP_LOGW(TAG,
                 "TOUCH idle level=%d (probe=%dms, transitions=%d, driven=%d) -> %s"
                 " ; set MEDBOX_TOUCH_REQUIRE_DRIVEN=0 to force-enable",
                 idle, MEDBOX_TOUCH_PROBE_MS, transitions, (int)driven, reason);
    }
}

esp_err_t button_input_init(void)
{
    if (s_inited) {
        return ESP_OK;
    }

    esp_err_t err = configure_input(MEDBOX_PIN_BUTTON, true);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "button GPIO%d config failed: %s", MEDBOX_PIN_BUTTON, esp_err_to_name(err));
        return err;
    }

    err = configure_input(MEDBOX_PIN_TOUCH, false);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "touch GPIO%d config failed: %s", MEDBOX_PIN_TOUCH, esp_err_to_name(err));
        return err;
    }

    probe_touch_idle();

    /* 按键初始化时按当前电平当作"已稳定状态"，不补发一次 click：
     * 上电就被按住不算一次点击，松开后才重新武装。 */
    s_btn.raw = gpio_get_level(btn_pin());
    s_btn.change_us = esp_timer_get_time();
    s_btn.stable_active = (s_btn.raw == 0);

    s_touch.raw = gpio_get_level(touch_pin());
    s_touch.change_us = esp_timer_get_time();
    s_touch.stable_active = (s_touch_idle >= 0) && (s_touch.raw != s_touch_idle);

    s_inited = true;
    ESP_LOGI(TAG, "ready: button GPIO%d (internal pullup, pressed=low, debounce=%dms), touch GPIO%d (%s)",
             MEDBOX_PIN_BUTTON, MEDBOX_BUTTON_DEBOUNCE_MS, MEDBOX_PIN_TOUCH,
             s_touch_enabled ? "enabled" : "disabled");
    return ESP_OK;
}

void button_input_poll(void)
{
    if (!s_inited && button_input_init() != ESP_OK) {
        return;
    }

    const int64_t now = esp_timer_get_time();

    /* ---------------- 按键：按下为低 ---------------- */
    int raw = gpio_get_level(btn_pin());
    if (raw >= 0) {
        if (raw != s_btn.raw) {
            s_btn.raw = raw;
            s_btn.change_us = now;
        }
        const bool pressed = (raw == 0);
        if (pressed != s_btn.stable_active &&
            (now - s_btn.change_us) >= (int64_t)MEDBOX_BUTTON_DEBOUNCE_MS * 1000) {
            s_btn.stable_active = pressed;
            if (pressed) {
                s_click_flag.store(true);
                s_click_count.fetch_add(1);
                ESP_LOGI(TAG, "click (button)");
            }
        }
    }

    /* ---------------- 触摸：稳定偏离空闲电平 ---------------- */
    if (!s_touch_enabled) {
        return;
    }
    raw = gpio_get_level(touch_pin());
    if (raw < 0) {
        return;
    }
    if (raw != s_touch.raw) {
        s_touch.raw = raw;
        s_touch.change_us = now;
    }
    static int last_level = -1;
    if (last_level < 0) last_level = raw;  // 开机先记录当前电平，不能把“初始状态”当触摸
    if ((now - s_touch.change_us) >= (int64_t)MEDBOX_TOUCH_STABLE_MS * 1000) {
        // 自锁型触摸模块：摸一下电平翻转并保持，因此“任意稳定跳变”都算一次触摸。
        if (raw != last_level) {
            last_level = raw;
            s_touch_flag.store(true);
            s_touch_count.fetch_add(1);
            ESP_LOGI(TAG, "touch edge (raw=%d idle=%d)", raw, s_touch_idle);
        }
    }
}

bool button_input_take_click(void)
{
    return s_click_flag.exchange(false);
}

bool button_input_take_touch(void)
{
    return s_touch_flag.exchange(false);
}

int button_input_touch_idle_level(void)
{
    return s_touch_idle;
}

int button_input_touch_raw(void)
{
    if (!s_inited) {
        return -1;
    }
    return gpio_get_level(touch_pin());
}

int button_input_button_raw(void)
{
    if (!s_inited) {
        return -1;
    }
    return gpio_get_level(btn_pin());
}

bool button_input_button_pressed(void)
{
    return s_btn.stable_active;
}

bool button_input_touch_enabled(void)
{
    return s_touch_enabled;
}

unsigned button_input_click_count(void)
{
    return s_click_count.load();
}

unsigned button_input_touch_count(void)
{
    return s_touch_count.load();
}
