#pragma once

// 1.3" OLED（SSD1306 128x64，4 针 I2C：VCC/GND/SCL=47/SDA=21）文字界面。
// 显示 8 行 x 21 字符 ASCII：谁在吃药 / 下次用药 / 温湿度 / 三仓状态 / 语音状态。
//
// 设计取舍：原 1.54" ST7789 SPI 屏与摄像头/供电冲突（SPI3+GDMA 争用、背光脚
// GPIO48 被板载 LED 负载），已停用并保留为后续拓展。OLED 只用 2 根信号线、
// 无 DMA/背光 PWM，占用低得多。文字只支持 A-Z 0-9 与少量符号（无中文）。

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// 初始化屏幕（LCD + LVGL，小缓冲）。必须在 WiFi 连接前后都行；失败只记日志，
// 不影响摄像头/人脸（返回 false 表示屏幕不可用）。
bool ui_screen_init();

// 最近一次人脸识别结果（例如 "TAN BOWEN  sim 0.82"）；传 nullptr 清空。
void ui_screen_set_face(const char *text);

// 任意一行副标题事件（例如按键/语音结果）。
void ui_screen_set_status(const char *text);

// 打印 LVGL/内存诊断信息（串口 `T` 也会调）。
void ui_screen_log_memory();

#ifdef __cplusplus
}
#endif
