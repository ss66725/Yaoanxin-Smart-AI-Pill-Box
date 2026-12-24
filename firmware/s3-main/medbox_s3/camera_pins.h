#pragma once
// 摄像头 DVP 引脚定义（只保留这块板用到的 ESP32-S3-EYE 模型）
// 来源: espressif/arduino-esp32 CameraWebServer/camera_pins.h 的 CAMERA_MODEL_ESP32S3_EYE
// 与 GOOUUU ESP32-S3-CAM (N16R8) 一致，见 科创营-v13 文档。
//
// 使用方式: 在 config.h 里定义 CAMERA_MODEL_ESP32S3_EYE（本工程默认已定义）。

#if defined(CAMERA_MODEL_ESP32S3_EYE)

#define PWDN_GPIO_NUM  -1
#define RESET_GPIO_NUM -1
#define XCLK_GPIO_NUM  15
#define SIOD_GPIO_NUM  4
#define SIOC_GPIO_NUM  5

#define Y2_GPIO_NUM    11
#define Y3_GPIO_NUM    9
#define Y4_GPIO_NUM    8
#define Y5_GPIO_NUM    10
#define Y6_GPIO_NUM    12
#define Y7_GPIO_NUM    18
#define Y8_GPIO_NUM    17
#define Y9_GPIO_NUM    16

#define VSYNC_GPIO_NUM 6
#define HREF_GPIO_NUM  7
#define PCLK_GPIO_NUM  13

#else
#error "没有选择摄像头型号：请在 config.h 里定义 CAMERA_MODEL_ESP32S3_EYE，或把 ENABLE_CAMERA 设为 0"
#endif
