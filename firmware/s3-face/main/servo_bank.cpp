/*
 * 三路 SG90 舵机实现
 * ---------------------------------------------------------------------------
 * 只负责输出 PWM，不给舵机供电（外部 5V + 共地，见硬件接线方案第 3 节）。
 *
 * LEDC 资源：LOW_SPEED_MODE + TIMER_2 + CHANNEL_3/4/5（14bit @ 50Hz）
 *   BSP 用 TIMER_0 + ch(背光)、TIMER_1 + ch2(相机 XCLK)，这里完全不碰。
 *
 * 初始化流程（对 GPIO45 这类 strapping 脚很重要）：
 *   gpio_reset_pin -> 关内部上/下拉 -> 输出寄存器写 0 -> 开输出 -> 交给 LEDC
 * 这样交给 LEDC 之前信号线是确定的低电平，不会先被上拉/浮空拉高。
 */
#include "servo_bank.hpp"

#include <math.h>

#include "driver/gpio.h"
#include "driver/ledc.h"
#include "esp_log.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#include "medbox_hw_config.h"

static const char *TAG = "SERVO";

#define SERVO_LEDC_MODE    LEDC_LOW_SPEED_MODE
#define SERVO_LEDC_TIMER   LEDC_TIMER_2
#define SERVO_LEDC_RES     LEDC_TIMER_14_BIT
#define SERVO_DUTY_BITS    14
#define SERVO_DUTY_MAX     ((1u << SERVO_DUTY_BITS) - 1u)
#define SERVO_PERIOD_US    (1000000.0f / (float)MEDBOX_SERVO_PWM_FREQ_HZ)

#if defined(__cplusplus)
static_assert((int)LEDC_TIMER_14_BIT == SERVO_DUTY_BITS, "LEDC duty enum mismatches SERVO_DUTY_BITS");
static_assert((int)LEDC_CHANNEL_5 < 8, "servo_bank needs LEDC channels 3..5");
#endif

typedef struct {
    int gpio;
    ledc_channel_t channel;
    float angle;    /* 最后一次写下去的角度 */
    bool ready;     /* 该通道是否初始化成功 */
} servo_slot_t;

static servo_slot_t s_slots[MEDBOX_SERVO_SLOT_COUNT] = {
    {MEDBOX_PIN_SERVO_LEFT,   LEDC_CHANNEL_3, MEDBOX_SERVO_CLOSE_DEG, false},
    {MEDBOX_PIN_SERVO_MIDDLE, LEDC_CHANNEL_4, MEDBOX_SERVO_CLOSE_DEG, false},
    {MEDBOX_PIN_SERVO_RIGHT,  LEDC_CHANNEL_5, MEDBOX_SERVO_CLOSE_DEG, false},
};

static bool s_inited = false;
static SemaphoreHandle_t s_mutex = NULL;

/* ---------- 小工具 ---------- */

static bool slot_valid(int slot)
{
    return slot >= 1 && slot <= MEDBOX_SERVO_SLOT_COUNT;
}

/* 角度 -> LEDC 占空比（14bit）。角度必须已经 clamp 到 0~180。 */
static uint32_t angle_to_duty(float angle)
{
    const float pulse_us = (float)MEDBOX_SERVO_PULSE_MIN_US +
                           (angle / 180.0f) * (float)(MEDBOX_SERVO_PULSE_MAX_US - MEDBOX_SERVO_PULSE_MIN_US);
    float duty = (pulse_us / SERVO_PERIOD_US) * (float)SERVO_DUTY_MAX;
    if (duty < 0.0f) {
        duty = 0.0f;
    }
    if (duty > (float)SERVO_DUTY_MAX) {
        duty = (float)SERVO_DUTY_MAX;
    }
    return (uint32_t)(duty + 0.5f);
}

static bool lock_bank(void)
{
    if (s_mutex == NULL) {
        return false; /* 没锁也能跑：单任务调用是常态 */
    }
    if (xSemaphoreTake(s_mutex, pdMS_TO_TICKS(300)) == pdTRUE) {
        return true;
    }
    ESP_LOGW(TAG, "state mutex busy >300ms, continue without lock");
    return false;
}

static void unlock_bank(bool locked)
{
    if (locked) {
        xSemaphoreGive(s_mutex);
    }
}

/* 写一个角度（调用方保证 slot 合法、已 clamp） */
static esp_err_t write_angle(servo_slot_t *s, float angle)
{
    esp_err_t err = ledc_set_duty(SERVO_LEDC_MODE, s->channel, angle_to_duty(angle));
    if (err == ESP_OK) {
        err = ledc_update_duty(SERVO_LEDC_MODE, s->channel);
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "ch%d (GPIO%d) duty update failed: %s", (int)s->channel, s->gpio,
                 esp_err_to_name(err));
        return err;
    }
    s->angle = angle;
    return ESP_OK;
}

/* ---------- 公开 API ---------- */

esp_err_t servo_bank_init(void)
{
    if (s_inited) {
        return ESP_OK;
    }

    if (s_mutex == NULL) {
        s_mutex = xSemaphoreCreateMutex();
        if (s_mutex == NULL) {
            ESP_LOGW(TAG, "mutex create failed, running without lock");
        }
    }

    ledc_timer_config_t tcfg = {};
    tcfg.speed_mode = SERVO_LEDC_MODE;
    tcfg.duty_resolution = SERVO_LEDC_RES;
    tcfg.timer_num = SERVO_LEDC_TIMER;
    tcfg.freq_hz = MEDBOX_SERVO_PWM_FREQ_HZ;
    tcfg.clk_cfg = LEDC_AUTO_CLK;

    esp_err_t err = ledc_timer_config(&tcfg);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "LEDC timer%d config failed (%dHz / %dbit): %s", (int)SERVO_LEDC_TIMER,
                 MEDBOX_SERVO_PWM_FREQ_HZ, SERVO_DUTY_BITS, esp_err_to_name(err));
        return err;
    }

    const uint32_t close_duty = angle_to_duty(MEDBOX_SERVO_CLOSE_DEG);
    esp_err_t first_err = ESP_OK;
    int ready_cnt = 0;

    for (int i = 0; i < MEDBOX_SERVO_SLOT_COUNT; i++) {
        servo_slot_t *s = &s_slots[i];
        const gpio_num_t pin = (gpio_num_t)s->gpio;

        esp_err_t e = gpio_reset_pin(pin);
        if (e != ESP_OK) {
            ESP_LOGE(TAG, "slot%d GPIO%d reset failed: %s", i + 1, s->gpio, esp_err_to_name(e));
            if (first_err == ESP_OK) {
                first_err = e;
            }
            continue;
        }
        /* gpio_reset_pin 会给输出脚临时打开内部上拉，紧跟着关掉；
         * GPIO45 是 VDD_SPI strapping 脚，不能让它带着上拉进 LEDC。 */
        gpio_pullup_dis(pin);
        gpio_pulldown_dis(pin);
        gpio_set_level(pin, 0); /* 先写输出寄存器，再开输出 => 无高电平毛刺 */
        e = gpio_set_direction(pin, GPIO_MODE_OUTPUT);
        if (e != ESP_OK) {
            ESP_LOGE(TAG, "slot%d GPIO%d set output failed: %s", i + 1, s->gpio, esp_err_to_name(e));
            if (first_err == ESP_OK) {
                first_err = e;
            }
            continue;
        }

        ledc_channel_config_t ccfg = {};
        ccfg.gpio_num = s->gpio;
        ccfg.speed_mode = SERVO_LEDC_MODE;
        ccfg.channel = s->channel;
        ccfg.intr_type = LEDC_INTR_DISABLE;
        ccfg.timer_sel = SERVO_LEDC_TIMER;
        ccfg.duty = close_duty; /* 直接就是关盖脉宽，不留 0us 的非法脉宽 */
        ccfg.hpoint = 0;
        ccfg.sleep_mode = LEDC_SLEEP_MODE_NO_ALIVE_NO_PD;

        e = ledc_channel_config(&ccfg);
        if (e != ESP_OK) {
            ESP_LOGE(TAG, "slot%d ch%d GPIO%d ledc config failed: %s", i + 1, (int)s->channel,
                     s->gpio, esp_err_to_name(e));
            if (first_err == ESP_OK) {
                first_err = e;
            }
            continue;
        }

        s->angle = MEDBOX_SERVO_CLOSE_DEG;
        s->ready = true;
        ready_cnt++;
    }

    s_inited = true;
    ESP_LOGI(TAG, "init done: %d/%d slots ready (timer%d ch3-5, %dHz, open=%.0f close=%.0f)",
             ready_cnt, MEDBOX_SERVO_SLOT_COUNT, (int)SERVO_LEDC_TIMER, MEDBOX_SERVO_PWM_FREQ_HZ,
             (double)MEDBOX_SERVO_OPEN_DEG, (double)MEDBOX_SERVO_CLOSE_DEG);
    if (first_err != ESP_OK) {
        ESP_LOGE(TAG, "some slots failed, servos on those pins will not move");
    }
    return first_err;
}

esp_err_t servo_bank_set_angle_now(int slot, float angle)
{
    if (!slot_valid(slot)) {
        ESP_LOGE(TAG, "invalid slot %d (expect 1..%d)", slot, MEDBOX_SERVO_SLOT_COUNT);
        return ESP_ERR_INVALID_ARG;
    }
    if (angle != angle) { /* NaN */
        return ESP_ERR_INVALID_ARG;
    }

    esp_err_t err = servo_bank_init();
    if (err != ESP_OK) {
        return err;
    }

    servo_slot_t *s = &s_slots[slot - 1];
    if (!s->ready) {
        return ESP_ERR_INVALID_STATE;
    }

    if (angle < 0.0f) {
        angle = 0.0f;
    }
    if (angle > 180.0f) {
        angle = 180.0f;
    }

    const bool locked = lock_bank();
    err = write_angle(s, angle);
    unlock_bank(locked);
    return err;
}

esp_err_t servo_bank_set_angle(int slot, float angle)
{
    if (!slot_valid(slot)) {
        ESP_LOGE(TAG, "invalid slot %d (expect 1..%d)", slot, MEDBOX_SERVO_SLOT_COUNT);
        return ESP_ERR_INVALID_ARG;
    }
    if (angle != angle) { /* NaN */
        return ESP_ERR_INVALID_ARG;
    }

    esp_err_t err = servo_bank_init();
    if (err != ESP_OK) {
        return err;
    }

    servo_slot_t *s = &s_slots[slot - 1];
    if (!s->ready) {
        return ESP_ERR_INVALID_STATE;
    }

    if (angle < 0.0f) {
        angle = 0.0f;
    }
    if (angle > 180.0f) {
        angle = 180.0f;
    }

#if MEDBOX_SERVO_SLEW_ENABLE
    const bool locked = lock_bank();
    const float from = s->angle;
    const float delta = angle - from;
    const float span = fabsf(delta);

    if (span < 0.05f) { /* 已经在位，不重复发脉冲 */
        unlock_bank(locked);
        return ESP_OK;
    }

    int steps = (int)(span / MEDBOX_SERVO_SLEW_STEP_DEG) + 1;
    int max_steps = MEDBOX_SERVO_SLEW_MAX_MS / (MEDBOX_SERVO_SLEW_STEP_MS > 0 ? MEDBOX_SERVO_SLEW_STEP_MS : 1);
    if (max_steps < 1) {
        max_steps = 1;
    }
    if (steps > max_steps) {
        steps = max_steps; /* 大角度也要在 SLEW_MAX_MS 内走完 */
    }

    for (int i = 1; i <= steps; i++) {
        const float a = from + delta * ((float)i / (float)steps);
        err = write_angle(s, a);
        if (err != ESP_OK) {
            break;
        }
        if (i < steps) {
            vTaskDelay(pdMS_TO_TICKS(MEDBOX_SERVO_SLEW_STEP_MS));
        }
    }
    unlock_bank(locked);
    return err;
#else
    return servo_bank_set_angle_now(slot, angle);
#endif
}

esp_err_t servo_bank_set_state(int slot, bool open)
{
    return servo_bank_set_angle(slot, open ? MEDBOX_SERVO_OPEN_DEG : MEDBOX_SERVO_CLOSE_DEG);
}

esp_err_t servo_bank_set_all_state(bool open)
{
    esp_err_t first = ESP_OK;
    for (int slot = 1; slot <= MEDBOX_SERVO_SLOT_COUNT; slot++) {
        esp_err_t e = servo_bank_set_state(slot, open);
        if (e != ESP_OK && first == ESP_OK) {
            first = e;
        }
    }
    return first;
}

float servo_bank_get_angle(int slot)
{
    if (!slot_valid(slot)) {
        return -1.0f;
    }
    if (!s_slots[slot - 1].ready) {
        return -1.0f;
    }
    return s_slots[slot - 1].angle;
}

bool servo_bank_is_open(int slot)
{
    if (!slot_valid(slot)) {
        return false;
    }
    if (!s_slots[slot - 1].ready) {
        return false;
    }
    const float a = s_slots[slot - 1].angle;
    return fabsf(a - MEDBOX_SERVO_OPEN_DEG) < fabsf(a - MEDBOX_SERVO_CLOSE_DEG);
}

const char *servo_state_str(int slot)
{
    if (!slot_valid(slot)) {
        return "INVALID";
    }
    if (!s_slots[slot - 1].ready) {
        return "NOT_READY";
    }
    const float a = s_slots[slot - 1].angle;
    if (fabsf(a - MEDBOX_SERVO_OPEN_DEG) <= MEDBOX_SERVO_STATE_TOL_DEG) {
        return "OPEN";
    }
    if (fabsf(a - MEDBOX_SERVO_CLOSE_DEG) <= MEDBOX_SERVO_STATE_TOL_DEG) {
        return "CLOSED";
    }
    return "MID";
}

int servo_bank_pin(int slot)
{
    if (!slot_valid(slot)) {
        return -1;
    }
    return s_slots[slot - 1].gpio;
}
