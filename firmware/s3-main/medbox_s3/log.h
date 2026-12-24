#pragma once
#include <Arduino.h>
#include <stdarg.h>

// 串口日志统一前缀：[毫秒][级别][MEDBOX] 内容
// 例: [12034][I][MEDBOX] [LID] 开盖（remote）: 舵机 -> 90°
#ifndef LOG_TAG
#define LOG_TAG "MEDBOX"
#endif

// 这块板有两个 USB-C：CH343（转 UART0）和原生 USB（CDC）。
// Arduino 设置 USB CDC On Boot=Enabled 时 Arduino 的 Serial 指向原生 USB；
// 为了让插 CH343 也能看到日志，这里在 CDC 打开时把日志同时抄送到 Serial0（UART0）。
static inline void logWrite(const char *s, size_t n) {
  Serial.write((const uint8_t *)s, n);
#if defined(ARDUINO_USB_CDC_ON_BOOT) && ARDUINO_USB_CDC_ON_BOOT
  Serial0.write((const uint8_t *)s, n);
#endif
}

static inline void logBegin(unsigned long baud) {
  Serial.begin(baud);
#if defined(ARDUINO_USB_CDC_ON_BOOT) && ARDUINO_USB_CDC_ON_BOOT
  Serial0.begin(baud);  // CH343 那一路（UART0: TX43/RX44）
#endif
}

// 从两路串口里取一个字符（串口命令用）
static inline int logReadChar() {
  if (Serial.available() > 0) return Serial.read();
#if defined(ARDUINO_USB_CDC_ON_BOOT) && ARDUINO_USB_CDC_ON_BOOT
  if (Serial0.available() > 0) return Serial0.read();
#endif
  return -1;
}

static inline void logPrintf(const char *fmt, ...) {
  char buf[384];
  va_list ap;
  va_start(ap, fmt);
  const int n = vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  if (n <= 0) return;
  const size_t len = ((size_t)n < sizeof(buf)) ? (size_t)n : (sizeof(buf) - 1);
  logWrite(buf, len);
}

#define LOGI(fmt, ...) logPrintf("[%lu][I]" LOG_TAG " " fmt "\n", (unsigned long)millis(), ##__VA_ARGS__)
#define LOGW(fmt, ...) logPrintf("[%lu][W]" LOG_TAG " " fmt "\n", (unsigned long)millis(), ##__VA_ARGS__)
#define LOGE(fmt, ...) logPrintf("[%lu][E]" LOG_TAG " " fmt "\n", (unsigned long)millis(), ##__VA_ARGS__)
