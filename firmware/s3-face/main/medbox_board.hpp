#pragma once

// 药盒外设总集成（DHT11 / 按键 / 触摸 / 三路舵机 / 语音 / 网关命令）
// ---------------------------------------------------------------------------
// 这个模块只在 WiFi-only 主固件里启动，负责：
//   1) 初始化 DHT11(GPIO1)、按键(GPIO3)、触摸(GPIO14)、三路 SG90(2/45/38) 和语音(I2S 39/40/41/42)；
//   2) 一个 10ms 的输入轮询任务：按键 -> 上报"已服药确认"，触摸 -> 开始/停止 AI 语音；
//   3) 每 2 秒读 DHT11，每 30 秒（或告警状态变化时）上报网关 /api/device/environment；
//   4) 每 1 秒轮询网关 /api/device/command，执行 servo（slot/action/angle）或旧 open 命令，
//      并把三仓状态上报 /api/device/servo_state。
//
// 约束：所有网络调用都有超时，失败只记日志，不影响摄像头/人脸识别。
//       不初始化 WiFi（checkin_net 已做），不调用 BSP 的 audio/SD。

#include "esp_err.h"
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// gateway_base 形如 "http://10.164.233.166:8000"（不带结尾斜杠也可以）。
// 必须在 WiFi 连接建立前调用也可以（网络调用会等 WiFi 就绪后自然失败重试）。
esp_err_t medbox_board_start(const char *gateway_base);

// 本地动作（串口自测用）
void medbox_board_servo_toggle(int slot);      // 1..3，切换开/关
esp_err_t medbox_board_servo_set(int slot, bool open);

// 串口诊断：直接把指定仓设到 angle（0~180），不经过网关
void medbox_board_servo_set_angle(int slot, float angle);
void medbox_board_print_status(void);          // 打印 DHT / 舵机 / 输入 / 语音状态
void medbox_board_voice_touch(void);           // 等价于一次触摸：开始/停止录音
void medbox_board_confirm_taken(void);         // 等价于按一次按键
void medbox_board_beep_alert(void);
void medbox_board_loopback(int duration_ms);  // 录一段再用喇叭回放（硬件自检）
void medbox_board_tone(int freq_hz, int duration_ms);  // 纯音（只测功放）

// 诊断：单音 / 录音回放（需要语音模块已初始化）
void medbox_board_test_tone(void);
void medbox_board_test_loopback(void);


// 供屏幕显示
bool medbox_board_dht_latest(float *temp_c, float *humidity_pct);
bool medbox_board_env_alert(void);

#ifdef __cplusplus
}
#endif
