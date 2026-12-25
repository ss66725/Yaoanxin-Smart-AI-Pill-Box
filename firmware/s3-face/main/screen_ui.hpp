#pragma once

// 药盒屏幕「底部状态条」层（ST7789 240x240 / LVGL 9.6 / ESP-IDF 5.5）
// ---------------------------------------------------------------------------
// 只是加一条底部半透明状态条，和 checkin_app 顶部那个 CHECK-IN label 并存：
//   - 不初始化显示（bsp_display_start / bsp_display_new 由 BSP + main 负责），
//   - 不改 checkin_app 的 m_label、不改它的控制逻辑，
//   - 不碰摄像头 / LCD disp 任务，不创建任务，不轮询业务，
//   - 整个状态条只有 1 个容器 + 2 个静态 label，更新文本不重建对象。
//
// 典型用法（显示已经起来之后，任务上下文里调）：
//   screen_ui_init();                                   // 幂等，失败只返回错误码
//   screen_ui_update("DOSE 1", "08:00");                // 通用两行，第二行可传 nullptr
//   screen_ui_set_medicine("示例药 100mg", "08:00");    // 药名 / 时间
//   screen_ui_set_environment(true, 24.5f, 50.0f, false); // "24.5C 50%" / "ENV ALERT!"
//   screen_ui_set_voice("LISTENING");                   // "VOICE LISTENING"
//   screen_ui_set_servo(1, true);                       // "DRAWER" / "L• M- R•"
//   screen_ui_tick();                                   // 可选，>=200ms 一次；只在文本对不上时重贴
//
// 字库提醒：屏幕字体是 Montserrat（ASCII + U+00B0 ° + U+2022 •），没有中文字形，
// 所以上面示例里的中文在屏上会变成占位方块；要真正显示中文必须再带一个 CJK 字库。
//
// 线程/中断：所有函数内部自己 bsp_display_lock(0)/bsp_display_unlock()，可以多任务
// 并发调用；但必须来自任务上下文，禁止在中断里调。静态内存 < 256 字节，无大块 malloc。

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

// 创建底部状态条（宽 224、底部对齐、半透明黑底、白字、默认 "MEDBOX READY"）。
// 幂等：已经建好就直接返回 ESP_OK，不会重复创建对象。
// 失败（LVGL 未启动 / 内存不够）只返回错误码并打日志，不 abort、不影响现有 label。
esp_err_t screen_ui_init(void);

// 通用两行更新：line1 必显，line2 传 nullptr 或 "" 就只显示一行（条自动缩短）。
// 空指针当空串；按 UTF-8 码点截断到一行宽度；不合法调用（没 init）只打日志忽略。
void screen_ui_update(const char* line1, const char* line2);

// 药名 + 服药时间：line1 = name（空则 "NO MED"），line2 = time_text（空则不显示）。
void screen_ui_set_medicine(const char* name, const char* time_text);

// 温湿度：valid=false 显示 "ENV --" / "NO DHT11"；
// valid=true 显示 "24.0C 50%"，alert=true 时第二行 "ENV ALERT!"（占位提示，不闪屏）。
void screen_ui_set_environment(bool valid, float temp_c, float humidity_pct, bool alert);

// 语音状态：IDLE / LISTENING / THINKING / SPEAKING / ERROR，显示成 "VOICE xxx"。空指针当 IDLE。
void screen_ui_set_voice(const char* state);

// 三仓开合（可选）：slot = 1..3，显示 "L• M- R•"（• = 开，- = 关；Montserrat 没有 ○/●）。
// slot 越界直接忽略。内部只记状态，不驱动舵机。
void screen_ui_set_servo(int slot, bool open);

// 可选低频自愈：只有「label 上的文本和上一次写进去的不一致」时才重新贴一遍
// （比如被外部改写了）。没有业务轮询、没有任务，可以每 200ms+ 调一次。
void screen_ui_tick(void);

#ifdef __cplusplus
}
#endif
