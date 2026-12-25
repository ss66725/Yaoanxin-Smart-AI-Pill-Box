#pragma once

#include "esp_err.h"

// Touch-driven voice assistant for the medbox demo (ESP32-S3 N16R8, ESP-IDF 5.5).
//
// Flow:
//   touch #1 -> record 16 kHz / 16-bit / mono from INMP441 (max 15 s)
//   touch #2 -> stop, add a WAV header and POST it to {gateway}/api/device/voice_ask
//   gateway  -> ASR + chat + PCM TTS, answers JSON {text, reply, audio_url}
//   board    -> downloads audio_url (s16le 16 kHz mono) and plays it on MAX98357
//
// I2S is one full-duplex controller: shared BCLK=GPIO39 / WS=GPIO40,
// MAX98357 DIN=GPIO41, INMP441 SD=GPIO42 (L/R tied to GND = left slot).
// The BSP bsp_audio_* helpers are intentionally NOT used (they own GPIO41/42
// on the esp32_s3_eye BSP and would fight this pin map).
//
// WiFi / esp_netif are owned by the main application; this module only uses
// esp_http_client. All functions must be called from a task context (never
// from an ISR). No credentials are stored here.

// Initialises I2S (channels stay disabled), allocates the PSRAM record buffer,
// creates the worker task/queue and puts the state machine in IDLE.
// Idempotent: a second call returns ESP_OK without touching anything.
// gateway_base_url example: "http://10.164.233.166:8000" (no trailing slash needed).
esp_err_t voice_assistant_init(const char* gateway_base_url);

// IDLE -> start listening. LISTENING -> stop and process. THINKING/SPEAKING/
// ERROR -> ignored. Recording also stops automatically after 15 s (3 s if the
// PSRAM allocation had to fall back to internal RAM).
void voice_assistant_on_touch();

// "IDLE" / "LISTENING" / "THINKING" / "SPEAKING" / "ERROR" (never null).
const char* voice_assistant_state();

// True while LISTENING / THINKING / SPEAKING, for the screen.
bool voice_assistant_is_busy();

// 3 x 1 kHz short beeps for the DHT over-limit alarm. Only plays when IDLE;
// ignored while busy. Returns to IDLE when done.
void voice_assistant_play_alert_beep();

// 诊断用：只录音、不处理。record_start() 开始录并打印统计（峰值/均值/是否全是常数），
// 录音满 max_ms（最长 15s）自动结束；也可再调 record_stop() 提前停止。
// 用来回答“麦克风到底有没有拾到声音”。
void voice_assistant_record_start(int max_ms);
void voice_assistant_record_stop();

// 诊断用：播放一个单音（频率 Hz、时长 ms），用来判断 MAX98357/喇叭是否正常。
void voice_assistant_play_tone(int freq_hz, int duration_ms);

// 诊断用：录 duration_ms 后立即回放（麦克风+喇叭一起测）。
void voice_assistant_loopback_test(int duration_ms);

