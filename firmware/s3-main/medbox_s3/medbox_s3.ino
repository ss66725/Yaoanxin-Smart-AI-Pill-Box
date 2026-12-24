/*
 * AI 智能药盒 · ESP32-S3 固件骨架
 * 板子: GOOUUU ESP32-S3-CAM (N16R8 / ESP32-S3-WROOM-1, 16MB Flash + 8MB OPI PSRAM)
 *
 * 这个文件负责：
 *   1. 连 WiFi（非阻塞，断线自动重连）；
 *   2. 每 1.5 秒轮询 GET {GATEWAY_BASE}/api/device/command?device_id=medbox-01；
 *   3. 收到 {"cmd":"open"} 时用舵机开盖，POST /api/device/state 上报 lid/online；
 *   4. 每 5 秒心跳上报 online=true（以及状态变化时立即上报）；
 *   5. GPIO14 按键本地开盖/合盖（与远程开盖共用同一套舵机+上报逻辑，50ms 消抖）；
 *   6. 摄像头拍照上传 /api/vision（在 camera_task.cpp 的独立任务里，见该文件）。
 *
 * 改配置: 打开 config.h，先改 WIFI_SSID / WIFI_PASSWORD / GATEWAY_BASE。
 * 重要: S3 不持有 TokenHub key，它只和电脑上的网关（默认 http://电脑IP:8000）说话。
 * 详细接线、Arduino IDE 设置、mock 切真机、待验证项见 ../README.md。
 *
 * 说明: 当前无硬件，未编译未烧录；API 已对照 arduino-esp32 2.0.14 与 3.0.0 头文件核对。
 */
#include <Arduino.h>
#include <WiFi.h>
#include <HTTPClient.h>
#include <esp_task_wdt.h>

#include "config.h"
#include "camera_task.h"
#include "log.h"

#if ENABLE_STATUS_LED && (STATUS_RGB_PIN >= 0)
#include "esp32-hal-rgb-led.h"
#endif

// ===========================================================================
// 全局状态
// ===========================================================================
static bool     g_lidOpen       = false;  // 当前逻辑盖状态（与舵机目标角一致）
static uint32_t g_lidCloseAt    = 0;      // 自动合盖时刻（millis），0 = 不自动合
static uint32_t g_lastPollMs    = 0;      // 上次轮询命令的时刻
static uint32_t g_lastHeartbeatMs = 0;    // 上次上报 online 的时刻
static uint32_t g_lastWifiTryMs = 0;      // 上次 WiFi.begin 的时刻
static bool     g_wifiWasUp     = false;
static bool     g_wdtArmed      = false;

static uint32_t g_pollOkCount     = 0;
static uint32_t g_pollFailCount   = 0;
static uint32_t g_stateFailCount  = 0;

// ===========================================================================
// 小工具
// ===========================================================================
static void statusLed(uint8_t r, uint8_t g, uint8_t b) {
#if ENABLE_STATUS_LED && (STATUS_RGB_PIN >= 0)
  neopixelWrite(STATUS_RGB_PIN, r, g, b);  // 板载 WS2812 @ GPIO48
#else
  (void)r; (void)g; (void)b;
#endif
}

static void wdtFeed() {
#if ENABLE_TASK_WDT
  // 没初始化/没加入看门狗时返回错误码，这里不关心，直接忽略。
  esp_task_wdt_reset();
#endif
}

static void wdtBegin() {
#if ENABLE_TASK_WDT
#if defined(ESP_ARDUINO_VERSION_MAJOR) && (ESP_ARDUINO_VERSION_MAJOR >= 3)
  // 核心 3.x（IDF 5.x）：结构体配置；若核心已经初始化过，则重新配置超时
  esp_task_wdt_config_t cfg = {};
  cfg.timeout_ms = (uint32_t)WDT_TIMEOUT_S * 1000u;
  cfg.idle_core_mask = 0;   // 0 = 不监控 idle 任务，只看显式订阅的任务
  cfg.trigger_panic = true;
  esp_err_t err = esp_task_wdt_init(&cfg);
  if (err == ESP_ERR_INVALID_STATE) {
    err = esp_task_wdt_reconfigure(&cfg);
  }
  if (err != ESP_OK) {
    LOGW("[WDT] 初始化/配置失败: %s", esp_err_to_name(err));
  }
#else
  // 核心 2.x（IDF 4.4）：esp_task_wdt_init(超时秒, 是否 panic)
  esp_err_t err = esp_task_wdt_init(WDT_TIMEOUT_S, true);
  if (err == ESP_ERR_INVALID_STATE) {
    LOGW("[WDT] TWDT 已由核心初始化，沿用核心的超时设置");
  } else if (err != ESP_OK) {
    LOGW("[WDT] 初始化失败: %s", esp_err_to_name(err));
  }
#endif
  const esp_err_t addErr = esp_task_wdt_add(NULL);  // NULL = 当前 loop 任务
  g_wdtArmed = (addErr == ESP_OK);
  if (g_wdtArmed) {
    LOGI("[WDT] loop 任务已加入看门狗，超时 %d 秒", WDT_TIMEOUT_S);
  } else {
    // 核心可能已经把 loop 任务加进去了（ESP_ERR_INVALID_STATE），下面仍会喂狗
    LOGW("[WDT] loop 任务未新加入看门狗: %s（若核心已托管则仍会喂狗）", esp_err_to_name(addErr));
  }
#else
  LOGW("[WDT] 看门狗已在 config.h 关闭（ENABLE_TASK_WDT=0）");
#endif
}

// ---------------------------------------------------------------------------
// 极简 JSON 取值（只取顶层 key，够解析网关这两个接口，免去 ArduinoJson 依赖）
// 不支持转义引号：网关返回的 cmd/device_id 都是简单的 ASCII。
// ---------------------------------------------------------------------------
static bool jsonValueStart(const String &src, const char *key, int &pos) {
  const String needle = String("\"") + key + "\"";
  const int k = src.indexOf(needle);
  if (k < 0) return false;
  const int colon = src.indexOf(':', k + (int)needle.length());
  if (colon < 0) return false;
  int i = colon + 1;
  while (i < (int)src.length()) {
    const char c = src[i];
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n') { i++; continue; }
    break;
  }
  if (i >= (int)src.length()) return false;
  pos = i;
  return true;
}

static bool jsonGetString(const String &src, const char *key, String &out) {
  int i = 0;
  if (!jsonValueStart(src, key, i)) return false;
  if (src[i] != '"') return false;
  i++;
  const int end = src.indexOf('"', i);
  if (end < 0) return false;
  out = src.substring(i, end);
  return true;
}

static bool jsonGetLong(const String &src, const char *key, long &out) {
  int i = 0;
  if (!jsonValueStart(src, key, i)) return false;
  const int start = i;
  if (src[i] == '-') i++;
  if (i >= (int)src.length() || !isDigit((unsigned char)src[i])) return false;
  while (i < (int)src.length() && isDigit((unsigned char)src[i])) i++;
  out = src.substring(start, i).toInt();
  return true;
}

// ===========================================================================
// HTTP 封装（loop 任务里同步调用，单次超时 2 秒；每次调用后喂狗）
// ===========================================================================
static String gatewayUrl(const char *path) {
  return String(GATEWAY_BASE) + String(path);
}

static bool httpGet(const char *path, String &body, int &code) {
  body = "";
  code = 0;
  if (WiFi.status() != WL_CONNECTED) return false;

  WiFiClient client;
  HTTPClient http;
  http.setConnectTimeout(HTTP_TIMEOUT_MS);
  http.setTimeout(HTTP_TIMEOUT_MS);
  if (!http.begin(client, gatewayUrl(path))) {
    LOGE("[HTTP] begin 失败: %s", path);
    return false;
  }
  http.addHeader("Accept", "application/json");
  code = http.GET();
  if (code == 200) {
    body = http.getString();
  } else if (code > 0) {
    LOGE("[HTTP] GET %s -> HTTP %d %s", path, code, http.getString().substring(0, 120).c_str());
  } else {
    LOGE("[HTTP] GET %s 失败: %s", path, HTTPClient::errorToString(code).c_str());
  }
  http.end();
  wdtFeed();
  return code == 200;
}

static bool httpPostJson(const char *path, const String &json, int &code, String &resp) {
  code = 0;
  resp = "";
  if (WiFi.status() != WL_CONNECTED) return false;

  WiFiClient client;
  HTTPClient http;
  http.setConnectTimeout(HTTP_TIMEOUT_MS);
  http.setTimeout(HTTP_TIMEOUT_MS);
  if (!http.begin(client, gatewayUrl(path))) {
    LOGE("[HTTP] begin 失败: %s", path);
    return false;
  }
  http.addHeader("Content-Type", "application/json");
  code = http.POST((uint8_t *)json.c_str(), json.length());
  if (code > 0) resp = http.getString();
  http.end();
  wdtFeed();
  return code == 200;
}

// POST /api/device/state  {"device_id":"medbox-01","lid":"open|closed","online":true}
static bool reportDeviceState(bool lidOpen, bool online, const char *reason) {
  if (WiFi.status() != WL_CONNECTED) {
    LOGW("[STATE] WiFi 未连接，跳过上报（%s）", reason);
    return false;
  }
  char body[192];
  snprintf(body, sizeof(body), "{\"device_id\":\"%s\",\"lid\":\"%s\",\"online\":%s}",
           DEVICE_ID, lidOpen ? "open" : "closed", online ? "true" : "false");

  int code = 0;
  String resp;
  const bool ok = httpPostJson("/api/device/state", String(body), code, resp);
  if (ok) {
    g_lastHeartbeatMs = millis();  // 刚上报过状态，心跳从这次重新计时，避免紧接着又报一次
    LOGI("[STATE] 上报成功 lid=%s online=%s（%s）", lidOpen ? "open" : "closed", online ? "true" : "false", reason);
    return true;
  }
  g_stateFailCount++;
  LOGW("[STATE] 上报失败（%s）code=%d %s", reason, code, resp.substring(0, 120).c_str());
  return false;
}

// ===========================================================================
// 舵机（LEDC 50Hz PWM，不用 Servo 库；通道避开摄像头的 channel 0）
// ===========================================================================
static void servoWriteAngle(int deg) {
  deg = constrain(deg, 0, 180);
  // 角度 -> 脉宽（500~2500us）-> 占空比（按频率与分辨率换算）
  const uint32_t pulseUs = (uint32_t)SERVO_MIN_PULSE_US +
                           ((uint32_t)(SERVO_MAX_PULSE_US - SERVO_MIN_PULSE_US) * (uint32_t)deg) / 180u;
  uint32_t duty = (uint32_t)(((uint64_t)pulseUs * (uint64_t)SERVO_PWM_FREQ_HZ * (1ULL << SERVO_PWM_RES_BITS)) / 1000000ULL);
  const uint32_t maxDuty = (1u << SERVO_PWM_RES_BITS) - 1u;
  if (duty > maxDuty) duty = maxDuty;
#if defined(ESP_ARDUINO_VERSION_MAJOR) && (ESP_ARDUINO_VERSION_MAJOR >= 3)
  ledcWrite(SERVO_PIN, duty);                 // 核心 3.x: 按引脚写
#else
  ledcWrite(SERVO_LEDC_CHANNEL, duty);        // 核心 2.x: 按通道写
#endif
}

static void servoInit() {
#if defined(ESP_ARDUINO_VERSION_MAJOR) && (ESP_ARDUINO_VERSION_MAJOR >= 3)
  // 核心 3.x: 固定通道，避开摄像头的 LEDC_CHANNEL_0
  const bool ok = ledcAttachChannel(SERVO_PIN, SERVO_PWM_FREQ_HZ, SERVO_PWM_RES_BITS, SERVO_LEDC_CHANNEL);
  if (!ok) {
    LOGE("[SERVO] ledcAttachChannel 失败（pin=%d ch=%d）", SERVO_PIN, SERVO_LEDC_CHANNEL);
  }
#else
  // 核心 2.x: ledcSetup(通道, 频率, 分辨率) + ledcAttachPin(引脚, 通道)
  const uint32_t freq = ledcSetup(SERVO_LEDC_CHANNEL, SERVO_PWM_FREQ_HZ, SERVO_PWM_RES_BITS);
  if (freq == 0) {
    LOGE("[SERVO] ledcSetup 失败（ch=%d）", SERVO_LEDC_CHANNEL);
  }
  ledcAttachPin(SERVO_PIN, SERVO_LEDC_CHANNEL);
#endif
  servoWriteAngle(SERVO_CLOSED_ANGLE);  // 上电先合盖
  LOGI("[SERVO] 初始化完成: pin=%d ch=%d %dHz %dbit（合盖=%d° 开盖=%d°）",
       SERVO_PIN, SERVO_LEDC_CHANNEL, SERVO_PWM_FREQ_HZ, SERVO_PWM_RES_BITS,
       SERVO_CLOSED_ANGLE, SERVO_OPEN_ANGLE);
}

// ===========================================================================
// 盖子状态机（远程、按键、串口共用）
// ===========================================================================
static void lidApply(bool open, const char *source) {
  servoWriteAngle(open ? SERVO_OPEN_ANGLE : SERVO_CLOSED_ANGLE);  // 只写 PWM，不 delay
  g_lidOpen = open;
  if (open) {
#if LID_HOLD_MS > 0
    g_lidCloseAt = millis() + (uint32_t)LID_HOLD_MS;
#else
    g_lidCloseAt = 0;
#endif
    statusLed(32, 24, 0);  // 黄 = 盖子开着
    LOGI("[LID] 开盖（%s）: 舵机 -> %d°%s", source, SERVO_OPEN_ANGLE,
         (LID_HOLD_MS > 0) ? "，保持后自动合盖" : "，不自动合盖");
  } else {
    g_lidCloseAt = 0;
    if (WiFi.status() == WL_CONNECTED) statusLed(0, 24, 0);  // 绿 = 在线
    else statusLed(32, 0, 0);                                // 红 = 掉线
    LOGI("[LID] 合盖（%s）: 舵机 -> %d°", source, SERVO_CLOSED_ANGLE);
  }
  reportDeviceState(open, true, open ? "lid opened" : "lid closed");
}

static void lidOpenRequest(const char *source) {
  if (g_lidOpen) {
#if LID_HOLD_MS > 0
    g_lidCloseAt = millis() + (uint32_t)LID_HOLD_MS;  // 重复开盖 = 刷新保持时间
#endif
    LOGI("[LID] 已经是开盖状态（%s），刷新保持时间", source);
    reportDeviceState(true, true, "open refresh");
    return;
  }
  lidApply(true, source);
}

static void lidCloseRequest(const char *source) {
  if (!g_lidOpen) {
    LOGI("[LID] 已经是合盖状态（%s），无需动作", source);
    return;
  }
  lidApply(false, source);
}

static void lidTick(uint32_t now) {
#if LID_HOLD_MS > 0
  // 用带符号差值比较，millis 回绕也正确
  if (g_lidOpen && g_lidCloseAt != 0 && (int32_t)(now - g_lidCloseAt) >= 0) {
    lidApply(false, "auto-close");
  }
#else
  (void)now;
#endif
}

// ===========================================================================
// 轮询网关命令
// ===========================================================================
static void pollCommandOnce() {
  String body;
  int code = 0;
  const String path = String("/api/device/command?device_id=") + DEVICE_ID;
  if (!httpGet(path.c_str(), body, code)) {
    g_pollFailCount++;
    LOGW("[POLL] 获取命令失败 code=%d（%s）", code, path.c_str());
    return;
  }
  g_pollOkCount++;

  String cmd;
  if (!jsonGetString(body, "cmd", cmd)) {
    LOGW("[POLL] 响应无法解析: %s", body.substring(0, 160).c_str());
    return;
  }

  if (cmd == "open") {
    long id = -1;
    jsonGetLong(body, "id", id);
    LOGI("[POLL] 收到远程开盖命令 id=%ld", id);
    lidOpenRequest("remote");
  } else if (cmd == "none") {
    // 正常空闲，不打日志，避免刷屏
  } else {
    LOGW("[POLL] 未知命令 cmd=%s，忽略", cmd.c_str());
  }
}

// ===========================================================================
// WiFi 管理（非阻塞；断线每 5 秒重试；未连接时按键/舵机照常工作）
// ===========================================================================
static const char *wifiStatusName(wl_status_t s) {
  switch (s) {
    case WL_IDLE_STATUS:     return "IDLE";
    case WL_NO_SSID_AVAIL:   return "NO_SSID_AVAIL";
    case WL_SCAN_COMPLETED:  return "SCAN_COMPLETED";
    case WL_CONNECTED:       return "CONNECTED";
    case WL_CONNECT_FAILED:  return "CONNECT_FAILED";
    case WL_CONNECTION_LOST: return "CONNECTION_LOST";
    case WL_DISCONNECTED:    return "DISCONNECTED";
    default:                 return "UNKNOWN";
  }
}

static void wifiTick(uint32_t now) {
  if (WiFi.status() == WL_CONNECTED) {
    if (!g_wifiWasUp) {
      g_wifiWasUp = true;
      LOGI("[WIFI] 已连接 SSID=\"%s\" IP=%s RSSI=%d dBm", WIFI_SSID,
           WiFi.localIP().toString().c_str(), (int)WiFi.RSSI());
      LOGI("[WIFI] 网关=%s 设备=%s", GATEWAY_BASE, DEVICE_ID);
      g_lastPollMs = 0;       // 连上后立刻拉一次命令
      g_lastHeartbeatMs = 0;  // 并立刻上报一次在线
      statusLed(0, 24, 0);
    }
    return;
  }

  if (g_wifiWasUp) {
    g_wifiWasUp = false;
    LOGW("[WIFI] 连接断开，每 %u ms 尝试重连（本地开盖不受影响）",
         (unsigned)WIFI_RETRY_INTERVAL_MS);
    statusLed(32, 0, 0);
  }

  if (g_lastWifiTryMs == 0 || (now - g_lastWifiTryMs) >= (uint32_t)WIFI_RETRY_INTERVAL_MS) {
    g_lastWifiTryMs = now;
    const wl_status_t st = WiFi.status();
    LOGI("[WIFI] 连接 \"%s\" ...（上次状态 %s）", WIFI_SSID, wifiStatusName(st));
    WiFi.disconnect();
    WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  }
}

// ===========================================================================
// 按键（GPIO14 对 GND，内部上拉，按下为 LOW；50ms 消抖；与远程共用逻辑）
// ===========================================================================
static bool g_btnRaw = false;      // 原始电平（已转成“是否按下”）
static bool g_btnPressed = false;  // 消抖后的稳定状态
static uint32_t g_btnEdgeMs = 0;   // 最近一次原始电平变化的时刻

static bool buttonIsPressed() {
#if BUTTON_ACTIVE_LOW
  return digitalRead(BUTTON_PIN) == LOW;
#else
  return digitalRead(BUTTON_PIN) == HIGH;
#endif
}

static void buttonTick(uint32_t now) {
  if (BUTTON_PIN < 0) return;
  const bool raw = buttonIsPressed();
  if (raw != g_btnRaw) {
    g_btnRaw = raw;
    g_btnEdgeMs = now;
  }
  if (raw != g_btnPressed && (now - g_btnEdgeMs) >= (uint32_t)BUTTON_DEBOUNCE_MS) {
    g_btnPressed = raw;
    if (g_btnPressed) {
      LOGI("[BTN] 按下");
      if (g_lidOpen) lidCloseRequest("button");
      else lidOpenRequest("button");
    } else {
      LOGI("[BTN] 松开");
    }
  }
}

// ===========================================================================
// 可选独立拍照键（默认 -1 不启用；另一端接 GND）
// ===========================================================================
#if (CAMERA_TRIGGER_PIN >= 0)
static bool g_trigRaw = false;
static bool g_trigPressed = false;
static uint32_t g_trigEdgeMs = 0;
#endif

static void cameraTriggerTick(uint32_t now) {
#if (CAMERA_TRIGGER_PIN >= 0) && ENABLE_CAMERA
  const bool raw = (digitalRead(CAMERA_TRIGGER_PIN) == LOW);
  if (raw != g_trigRaw) {
    g_trigRaw = raw;
    g_trigEdgeMs = now;
  }
  if (raw && !g_trigPressed && (now - g_trigEdgeMs) >= (uint32_t)CAMERA_TRIGGER_DEBOUNCE_MS) {
    g_trigPressed = true;
    if (cameraRequestCapture()) LOGI("[CAM] 拍照键触发");
  } else if (!raw && g_trigPressed && (now - g_trigEdgeMs) >= (uint32_t)CAMERA_TRIGGER_DEBOUNCE_MS) {
    g_trigPressed = false;
  }
#else
  (void)now;
#endif
}

// ===========================================================================
// 串口命令与状态打印
// ===========================================================================
static void printHelp() {
  LOGI("[HELP] 串口命令: p=拍照并上传 /api/vision | o=开盖 | c=合盖 | s=状态 | h=帮助");
}

static void printStatus() {
  const wl_status_t st = WiFi.status();
  int32_t remain = 0;
  if (g_lidOpen && g_lidCloseAt != 0) {
    remain = (int32_t)(g_lidCloseAt - millis());
    if (remain < 0) remain = 0;
  }
  LOGI("---- 状态 ----");
  LOGI("WiFi=%s(%d) IP=%s RSSI=%d dBm", wifiStatusName(st), (int)st,
       WiFi.localIP().toString().c_str(), (int)WiFi.RSSI());
  LOGI("盖子=%s 自动合盖倒计时=%ld ms", g_lidOpen ? "open" : "closed", (long)remain);
  LOGI("轮询 ok=%lu fail=%lu，状态上报失败=%lu",
       (unsigned long)g_pollOkCount, (unsigned long)g_pollFailCount, (unsigned long)g_stateFailCount);
  LOGI("摄像头=%s ready=%s 上传成功=%lu 失败=%lu",
       ENABLE_CAMERA ? "启用" : "关闭", cameraIsReady() ? "是" : "否",
       (unsigned long)cameraUploadOkCount(), (unsigned long)cameraUploadFailCount());
  LOGI("看门狗=%s 网关=%s 设备=%s",
       g_wdtArmed ? "已加入" : "未新加入/核心托管", GATEWAY_BASE, DEVICE_ID);
  LOGI("舵机 pin=%d 角度 closed=%d° open=%d° 保持=%d ms",
       SERVO_PIN, SERVO_CLOSED_ANGLE, SERVO_OPEN_ANGLE, LID_HOLD_MS);
}

static void serialTick() {
  // 两路都读：CH343(UART0) 与原生 USB CDC（若开启）
  for (;;) {
    const int c = logReadChar();
    if (c < 0) break;
    switch (c) {
      case 'p': case 'P':
        if (cameraRequestCapture()) LOGI("[SERIAL] 已请求拍照并上传 /api/vision");
        break;
      case 'o': case 'O':
        lidOpenRequest("serial");
        break;
      case 'c': case 'C':
        lidCloseRequest("serial");
        break;
      case 's': case 'S':
        printStatus();
        break;
      case 'h': case 'H': case '?':
        printHelp();
        break;
      default:
        break;  // 忽略换行/其他字符
    }
  }
}

// ===========================================================================
// setup / loop
// ===========================================================================
void setup() {
  logBegin(SERIAL_BAUD);  // CH343(UART0) 与原生 USB CDC 都开（见 log.h）
  delay(300);

  LOGI("============================================================");
  LOGI(" AI 智能药盒 · ESP32-S3 固件骨架");
  LOGI(" 编译时间: %s %s", __DATE__, __TIME__);
  LOGI(" 板型: GOOUUU ESP32-S3-CAM (N16R8 / ESP32-S3-WROOM-1)");
  LOGI("============================================================");

  const bool psram = psramFound();
  LOGI("[SYS] chip=%s flash=%luMB psram=%s(%luKB) sdk=%s",
       ESP.getChipModel(),
       (unsigned long)(ESP.getFlashChipSize() / (1024UL * 1024UL)),
       psram ? "yes" : "no",
       (unsigned long)(psram ? (ESP.getPsramSize() / 1024UL) : 0UL),
       ESP.getSdkVersion());

  if (BUTTON_PIN >= 0) {
    pinMode(BUTTON_PIN, BUTTON_ACTIVE_LOW ? INPUT_PULLUP : INPUT_PULLDOWN);
  }
#if (CAMERA_TRIGGER_PIN >= 0)
  pinMode(CAMERA_TRIGGER_PIN, INPUT_PULLUP);
#endif
#if ENABLE_CAMERA && (CAMERA_TRIGGER_PIN >= 0)
  LOGI("[SYS] 独立拍照键: GPIO%d（按下=拍照上传）", CAMERA_TRIGGER_PIN);
#endif

  statusLed(0, 0, 0);
  servoInit();

  // WiFi 后台连接，不在这里死等；loop 里负责重连
  WiFi.mode(WIFI_STA);
  WiFi.persistent(false);
  WiFi.setAutoReconnect(true);
  WiFi.setSleep(false);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  g_lastWifiTryMs = millis();
  statusLed(0, 0, 32);  // 蓝 = 连网中
  LOGI("[WIFI] 开始连接 \"%s\"（后台连接，不阻塞按键和舵机）", WIFI_SSID);

  wdtBegin();

#if ENABLE_CAMERA
  if (!cameraTaskStart()) {
    LOGE("[CAM] 摄像头任务未能启动（开盖功能不受影响，只是不能拍照）");
  }
#else
  LOGI("[CAM] 已在 config.h 关闭（ENABLE_CAMERA=0）");
#endif

  printHelp();
  LOGI("[SYS] 启动完成，进入主循环（网关 %s，设备 %s）", GATEWAY_BASE, DEVICE_ID);
}

void loop() {
  wdtFeed();
  uint32_t now = millis();

  wifiTick(now);
  buttonTick(now);
  cameraTriggerTick(now);
  serialTick();
  lidTick(now);

  if (WiFi.status() == WL_CONNECTED) {
    now = millis();
    if (g_lastPollMs == 0 || (now - g_lastPollMs) >= (uint32_t)POLL_INTERVAL_MS) {
      g_lastPollMs = millis();
      pollCommandOnce();
      wdtFeed();
      now = millis();
    }
    if (g_lastHeartbeatMs == 0 || (now - g_lastHeartbeatMs) >= (uint32_t)HEARTBEAT_INTERVAL_MS) {
      g_lastHeartbeatMs = millis();
      reportDeviceState(g_lidOpen, true, "heartbeat");
      wdtFeed();
    }
  }

  delay(5);  // 让出 CPU 给 WiFi/空闲任务，也避免空转
}
