/*
 * 按键 + 触摸输入（非阻塞轮询）
 * ---------------------------------------------------------------------------
 * 按键 HS-KEY1B：GPIO3，内部上拉，按下为低。机械消抖 MEDBOX_BUTTON_DEBOUNCE_MS(40ms)。
 *
 * 触摸模块：GPIO14，引脚/有效电平都还没确认，所以：
 *   - 输入不启用任何内部上拉/下拉（避免干扰未知模块的输出级）；
 *   - 上电自动探测"空闲电平"，串口打印 "TOUCH idle level=<0|1>"；
 *   - 探测完再用内部 45k 轻轻反拉一次，判断引脚是不是被真实驱动（模块在不在）；
 *     拉得动 = 模块没接/悬空 => 本次开机禁用触摸（见 MEDBOX_TOUCH_REQUIRE_DRIVEN）；
 *   - 之后只要稳定偏离空闲电平 >= MEDBOX_TOUCH_STABLE_MS(50ms) 就算一次触摸；
 *   - 按下期间只产生一次事件，回到空闲电平才重新武装（不会连发）。
 *   - 探测窗口内电平乱跳（模块没接/引脚悬空）时，本次开机禁用触摸，只打印日志，
 *     防止演示时出现莫名其妙的"触摸"。
 *
 * 用法：一个 10ms 的循环里调 button_input_poll()，再取事件：
 *     if (button_input_take_click()) { ... }   // 取后自动清零
 *     if (button_input_take_touch()) { ... }
 */
#pragma once

#include <stdbool.h>

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/* 配置 GPIO3 / GPIO14，并完成触摸空闲电平探测（约阻塞 MEDBOX_TOUCH_PROBE_MS）。 */
esp_err_t button_input_init(void);

/* 非阻塞轮询一次，建议每 10ms 调用（见 MEDBOX_INPUT_POLL_MS）。
 * 第一次调用若还没 init 会自动 init。 */
void button_input_poll(void);

/* 取一次"按键按下"事件（消抖后），取走即清零；没有事件返回 false。 */
bool button_input_take_click(void);

/* 取一次"触摸"事件，取走即清零；没有事件返回 false。 */
bool button_input_take_touch(void);

/* 上电探测到的触摸空闲电平：0 或 1；-1 表示还没探测出来。 */
int button_input_touch_idle_level(void);

/* 触摸引脚当前原始电平；未初始化返回 -1。 */
int button_input_touch_raw(void);

/* 按键引脚当前原始电平（1 = 松开，0 = 按下）；未初始化返回 -1。 */
int button_input_button_raw(void);

/* 消抖后按键是否处于按下状态（长按判断用） */
bool button_input_button_pressed(void);

/* 触摸是否可用（探测不稳定时会被禁用） */
bool button_input_touch_enabled(void);

/* 诊断计数：上电以来累计的按键/触摸事件数（含已被 take 取走的） */
unsigned button_input_click_count(void);
unsigned button_input_touch_count(void);

#ifdef __cplusplus
}
#endif
