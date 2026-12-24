// 摄像头任务：独立 FreeRTOS 任务里做 esp_camera 初始化、拍照、multipart 上传 /api/vision
//
// 设计要点：
//  - 摄像头初始化可能失败（排线/型号/PSRAM 设置），失败只打日志并隔一段时间重试，
//    绝不阻塞主循环；开盖和轮询照常工作。
//  - 拍照 + 上传（网关要调 TokenHub 视觉模型，可能十几秒）放在独立任务里，
//    主循环的按键/舵机/命令轮询不被卡住。
//  - 图片不打印到日志、不落盘（网关侧是否保存由 SAVE_UPLOADS 决定）。
#include <Arduino.h>
#include <WiFi.h>
#include <HTTPClient.h>

#include "config.h"
#include "camera_task.h"
#include "log.h"

#if ENABLE_CAMERA

#include <atomic>
#include "esp_camera.h"
#include "camera_pins.h"

static TaskHandle_t        s_cameraTask = nullptr;
static std::atomic<bool>   s_captureRequested{false};
static std::atomic<bool>   s_cameraReady{false};
static std::atomic<uint32_t> s_uploadOk{0};
static std::atomic<uint32_t> s_uploadFail{0};

static const char *kBoundary = "----MedBoxS3Boundary";

// ---------------------------------------------------------------------------
// 初始化：ESP32S3_EYE 引脚 + JPEG + PSRAM（无 PSRAM 时退到 DRAM/QVGA）
// ---------------------------------------------------------------------------
static bool cameraInitOnce() {
  const bool psram = psramFound();
  const framesize_t frameSize = psram ? (framesize_t)CAMERA_FRAME_SIZE : FRAMESIZE_QVGA;

  camera_config_t cfg = {};
  cfg.ledc_channel = LEDC_CHANNEL_0;   // 摄像头 XCLK 用 channel 0，舵机用 channel 2，互不抢
  cfg.ledc_timer   = LEDC_TIMER_0;
  cfg.pin_pwdn     = PWDN_GPIO_NUM;
  cfg.pin_reset    = RESET_GPIO_NUM;
  cfg.pin_xclk     = XCLK_GPIO_NUM;
  cfg.pin_sccb_sda = SIOD_GPIO_NUM;
  cfg.pin_sccb_scl = SIOC_GPIO_NUM;
  cfg.pin_d0       = Y2_GPIO_NUM;
  cfg.pin_d1       = Y3_GPIO_NUM;
  cfg.pin_d2       = Y4_GPIO_NUM;
  cfg.pin_d3       = Y5_GPIO_NUM;
  cfg.pin_d4       = Y6_GPIO_NUM;
  cfg.pin_d5       = Y7_GPIO_NUM;
  cfg.pin_d6       = Y8_GPIO_NUM;
  cfg.pin_d7       = Y9_GPIO_NUM;
  cfg.pin_vsync    = VSYNC_GPIO_NUM;
  cfg.pin_href     = HREF_GPIO_NUM;
  cfg.pin_pclk     = PCLK_GPIO_NUM;
  cfg.xclk_freq_hz = 20000000;
  cfg.pixel_format = PIXFORMAT_JPEG;
  cfg.frame_size   = frameSize;
  cfg.jpeg_quality = CAMERA_JPEG_QUALITY;
  cfg.fb_count     = psram ? (size_t)CAMERA_FB_COUNT : (size_t)1;
  if (cfg.fb_count < 1) cfg.fb_count = 1;
  cfg.fb_location  = psram ? CAMERA_FB_IN_PSRAM : CAMERA_FB_IN_DRAM;
  cfg.grab_mode    = (cfg.fb_count > 1) ? CAMERA_GRAB_LATEST : CAMERA_GRAB_WHEN_EMPTY;

  LOGI("[CAM] 初始化：frame=%d quality=%d fb_count=%u fb=%s psram=%s",
       (int)cfg.frame_size, cfg.jpeg_quality, (unsigned)cfg.fb_count,
       psram ? "PSRAM" : "DRAM", psram ? "yes" : "no");

  const esp_err_t err = esp_camera_init(&cfg);
  if (err != ESP_OK) {
    LOGE("[CAM] esp_camera_init 失败: 0x%x (%s)", (unsigned)err, esp_err_to_name(err));
    return false;
  }

  sensor_t *s = esp_camera_sensor_get();
  if (s != nullptr) {
    // 这里放“按实物再调”的画质/方向项，默认都保持中性。
    s->set_brightness(s, 0);
    s->set_saturation(s, 0);
    // s->set_vflip(s, 1);    // 画面上下颠倒时打开
    // s->set_hmirror(s, 1);  // 画面左右镜像时打开
  } else {
    LOGW("[CAM] esp_camera_init 成功，但读取 sensor 句柄失败（继续）");
  }

  // 预热一帧，避免第一张照片偏绿/过曝
  camera_fb_t *warm = esp_camera_fb_get();
  if (warm != nullptr) {
    LOGI("[CAM] 预热帧: %ux%u %u 字节", (unsigned)warm->width, (unsigned)warm->height, (unsigned)warm->len);
    esp_camera_fb_return(warm);
  }
  return true;
}

// ---------------------------------------------------------------------------
// multipart/form-data 上传（file 字段，内容为 JPEG）
// ---------------------------------------------------------------------------
static bool cameraUploadFrame(const uint8_t *jpeg, size_t jpegLen) {
  char head[192];
  const int headLen = snprintf(head, sizeof(head),
                               "--%s\r\n"
                               "Content-Disposition: form-data; name=\"file\"; filename=\"medbox.jpg\"\r\n"
                               "Content-Type: image/jpeg\r\n\r\n",
                               kBoundary);
  char tail[96];
  const int tailLen = snprintf(tail, sizeof(tail), "\r\n--%s--\r\n", kBoundary);
  if (headLen <= 0 || tailLen <= 0) {
    LOGE("[CAM] multipart 头构造失败");
    return false;
  }

  const size_t total = (size_t)headLen + jpegLen + (size_t)tailLen;
  if (total > (size_t)CAMERA_MAX_UPLOAD_BYTES) {
    LOGE("[CAM] 图片过大: %u 字节 > 上限 %u 字节，放弃上传", (unsigned)total, (unsigned)CAMERA_MAX_UPLOAD_BYTES);
    return false;
  }

  // 组装整包放 PSRAM（没有就退回内部 RAM），避免边发边构造的复杂度
  uint8_t *body = nullptr;
  if (psramFound()) body = (uint8_t *)ps_malloc(total);
  if (body == nullptr) body = (uint8_t *)malloc(total);
  if (body == nullptr) {
    LOGE("[CAM] 内存不足，无法组装 %u 字节的 multipart 包", (unsigned)total);
    return false;
  }
  memcpy(body, head, (size_t)headLen);
  memcpy(body + headLen, jpeg, jpegLen);
  memcpy(body + headLen + jpegLen, tail, (size_t)tailLen);

  bool ok = false;
  HTTPClient http;
  WiFiClient client;
  http.setConnectTimeout(HTTP_TIMEOUT_MS);
  http.setTimeout(CAMERA_UPLOAD_TIMEOUT_MS);   // 视觉模型慢，读取超时给长一点

  const String url = String(GATEWAY_BASE) + "/api/vision";
  if (!http.begin(client, url)) {
    LOGE("[CAM] HTTP begin 失败: %s", url.c_str());
  } else {
    http.addHeader("Content-Type", String("multipart/form-data; boundary=") + kBoundary);
    LOGI("[CAM] 上传 %u 字节到 %s ...", (unsigned)total, url.c_str());
    const int code = http.POST(body, total);
    String resp;
    if (code > 0) resp = http.getString();
    http.end();
    if (code == 200) {
      // 只截断打印前 200 字符，不打印图片内容
      LOGI("[CAM] /api/vision 返回 200: %s", resp.substring(0, 200).c_str());
      ok = true;
    } else if (code > 0) {
      LOGE("[CAM] /api/vision 返回 HTTP %d: %s", code, resp.substring(0, 200).c_str());
    } else {
      LOGE("[CAM] /api/vision 请求失败: %s", HTTPClient::errorToString(code).c_str());
    }
  }
  free(body);
  return ok;
}

// ---------------------------------------------------------------------------
// 拍一帧并上传
// ---------------------------------------------------------------------------
static bool cameraCaptureAndUpload() {
  camera_fb_t *fb = esp_camera_fb_get();
  if (fb == nullptr) {
    LOGE("[CAM] esp_camera_fb_get 失败（拍照失败）");
    return false;
  }
  LOGI("[CAM] 拍到一帧: %ux%u，%u 字节", (unsigned)fb->width, (unsigned)fb->height, (unsigned)fb->len);

  bool ok = false;
  if (fb->format != PIXFORMAT_JPEG) {
    LOGE("[CAM] 帧格式不是 JPEG（format=%d），跳过上传", (int)fb->format);
  } else {
    ok = cameraUploadFrame(fb->buf, fb->len);
  }
  esp_camera_fb_return(fb);
  return ok;
}

// ---------------------------------------------------------------------------
// 任务主体：初始化（失败重试）→ 等请求/定时 → 拍照上传
// ---------------------------------------------------------------------------
static void cameraTaskEntry(void *arg) {
  (void)arg;
  bool inited = false;
  bool everTried = false;
  uint32_t lastInitTry = 0;
  uint32_t lastCapture = 0;

  LOGI("[CAM] 任务已启动（core=%d，stack=10KB）", xPortGetCoreID());

  for (;;) {
    if (!inited) {
      const uint32_t now = millis();
      if (!everTried || (now - lastInitTry) >= (uint32_t)CAMERA_RETRY_INTERVAL_MS) {
        everTried = true;
        lastInitTry = now;
        inited = cameraInitOnce();
        s_cameraReady.store(inited);
        if (inited) {
          lastCapture = millis();
          LOGI("[CAM] 摄像头就绪（串口 p / 独立拍照键触发；自动间隔=%d ms）", (int)CAMERA_AUTO_INTERVAL_MS);
        } else {
          LOGW("[CAM] 摄像头暂不可用：设备继续正常运行，%u ms 后重试",
               (unsigned)CAMERA_RETRY_INTERVAL_MS);
        }
      }
      vTaskDelay(pdMS_TO_TICKS(200));
      continue;
    }

    const bool requested = s_captureRequested.exchange(false);
    const uint32_t now = millis();
    const bool autoDue = (CAMERA_AUTO_INTERVAL_MS > 0) &&
                         ((now - lastCapture) >= (uint32_t)CAMERA_AUTO_INTERVAL_MS);

    if (requested || autoDue) {
      if (WiFi.status() != WL_CONNECTED) {
        if (requested) LOGW("[CAM] WiFi 未连接，本次拍照跳过（连上后再按 p）");
      } else {
        lastCapture = millis();
        if (cameraCaptureAndUpload()) {
          s_uploadOk.fetch_add(1);
        } else {
          s_uploadFail.fetch_add(1);
        }
      }
    }

    vTaskDelay(pdMS_TO_TICKS(100));
  }
}

// ---------------------------------------------------------------------------
// 对外接口
// ---------------------------------------------------------------------------
bool cameraTaskStart() {
  if (s_cameraTask != nullptr) return true;
  const BaseType_t ok = xTaskCreatePinnedToCore(cameraTaskEntry, "camera_task", 10240,
                                                nullptr, 1, &s_cameraTask, 0);
  if (ok != pdPASS) {
    s_cameraTask = nullptr;
    LOGE("[CAM] 创建摄像头任务失败（内存不足？）");
    return false;
  }
  return true;
}

bool cameraRequestCapture() {
  if (!s_cameraReady.load()) {
    LOGW("[CAM] 摄像头未就绪，忽略拍照请求");
    return false;
  }
  s_captureRequested.store(true);
  return true;
}

bool cameraIsReady() {
  return s_cameraReady.load();
}

uint32_t cameraUploadOkCount() {
  return s_uploadOk.load();
}

uint32_t cameraUploadFailCount() {
  return s_uploadFail.load();
}

#else  // ENABLE_CAMERA == 0：给主程序留空的桩函数，避免条件编译散落到主文件里

bool cameraTaskStart() { return false; }
bool cameraRequestCapture() { return false; }
bool cameraIsReady() { return false; }
uint32_t cameraUploadOkCount() { return 0; }
uint32_t cameraUploadFailCount() { return 0; }

#endif
