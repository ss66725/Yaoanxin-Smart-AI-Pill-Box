/*
 * 三路 SG90 舵机（独立 PWM）—— 药盒开/关盖
 * ---------------------------------------------------------------------------
 * 硬件：黄线 = 信号；红 = 外部 5V；棕 = 共地。板子 3.3V 不给舵机供电，
 *       固件只输出 50Hz、500~2500us 的 PWM。
 *
 * LEDC 占用（避开 BSP / 相机已用的 timer0 + ch0/ch1/ch2）：
 *   LEDC_LOW_SPEED_MODE + LEDC_TIMER_2 + LEDC_CHANNEL_3/4/5（14bit，50Hz）
 *
 * slot 编号：1 = 左(GPIO2)，2 = 中(GPIO45)，3 = 右(GPIO38)。
 * 角度：OPEN = 90°，CLOSE = 0°（都得在 medbox_hw_config.h 里改）。
 *
 * 错误处理：所有函数返回 esp_err_t，失败只 ESP_LOGE + 返回错误码，
 * 绝不 ESP_ERROR_CHECK / abort —— 舵机初始化失败不应该让整机重启。
 *
 * 调用约束：不要在中断里调用；servo_bank_set_angle() 开了限速时会阻塞
 * （最长 MEDBOX_SERVO_SLEW_MAX_MS），要完全非阻塞就用 servo_bank_set_angle_now()。
 */
#pragma once

#include <stdbool.h>

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/* 配置 LEDC 定时器 + 3 个通道，并把三路都转到 CLOSE。
 * 可重复调用（第二次直接返回 ESP_OK）。返回第一个出错通道的错误码。 */
esp_err_t servo_bank_init(void);

/* 转到指定角度（度），负数/超 180 会被 clamp 到 0~180。
 * slot 非法返回 ESP_ERR_INVALID_ARG；未初始化会自动 init。
 * 线性插值到目标角（默认每 10° 一步、每步 15ms），会阻塞到目标角到位。 */
esp_err_t servo_bank_set_angle(int slot, float angle);

/* 同上，但一次写到位，不插值、不阻塞（几微秒返回）。 */
esp_err_t servo_bank_set_angle_now(int slot, float angle);

/* 开/关盖：open=true -> OPEN 角，false -> CLOSE 角。 */
esp_err_t servo_bank_set_state(int slot, bool open);

/* 三路一起开/关盖（先全部下指令，再逐个执行；返回第一个错误码）。 */
esp_err_t servo_bank_set_all_state(bool open);

/* 当前（最后一次指令到达的）角度，单位度；slot 非法返回 -1。 */
float servo_bank_get_angle(int slot);

/* 是否处于开盖位（离 OPEN 比离 CLOSE 近）。slot 非法/该路没起来返回 false。 */
bool servo_bank_is_open(int slot);

/* 状态字符串，便于串口/网页直接打印：
 * "OPEN" / "CLOSED" / "MID"（中间位）/ "NOT_READY" / "INVALID" */
const char *servo_state_str(int slot);

/* 该 slot 的信号脚号（1~3），非法 slot 返回 -1 */
int servo_bank_pin(int slot);

#ifdef __cplusplus
}
#endif
