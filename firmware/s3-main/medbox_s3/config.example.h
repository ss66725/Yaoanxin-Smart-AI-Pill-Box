#pragma once
// ============================================================================
// AI 智能药盒 · ESP32-S3 固件配置
// 板子: GOOUUU ESP32-S3-CAM (N16R8 / ESP32-S3-WROOM-1, 16MB Flash + 8MB OPI PSRAM)
//
// 本文件是 config.example.h（公开示例模板），不要把它当成真实配置。
// 实际编译用的是 config.h（已在 .gitignore 里忽略，避免把真实密码提交到仓库）。
// 改法：复制本文件为 config.h，再填写你自己的 WiFi 与网关地址。
//
// 只需要先改「1. 必须修改」里的三项；其余保持默认就能先跑通开盖链路。
// 本文件不放任何真实密码 / API key（S3 只连电脑上的网关，不持有 TokenHub key）。
// 本文件可以提交；config.h 不要提交，别把真实密码写进仓库。
// ============================================================================

// --------------------------- 1. 必须修改 ---------------------------
// 填 2.4GHz WiFi（S3 只支持 2.4G；路由器“双频合一”一般也可以）
#define WIFI_SSID     "把你的2.4G-WiFi名称填这里"
#define WIFI_PASSWORD "把你的WiFi密码填这里"

// 电脑（网关）的局域网地址，填 ipconfig 里的 IPv4；末尾不要带 /
//   Windows 移动热点常见: 192.168.137.1
//   手机热点常见:         192.168.43.1
//   家里路由器:           ipconfig 查（如 192.168.1.23）
// 必须和手机、电脑在同一个 WiFi/热点下。
#define GATEWAY_BASE "http://192.168.137.1:8000"

// --------------------------- 2. 设备身份 ---------------------------
#define DEVICE_ID "medbox-01"

// --------------------------- 3. 引脚 ---------------------------
// 摄像头占用: 4,5,6,7,8,9,10,11,12,13,15,16,17,18
// PSRAM 占用: 35,36,37；USB: 19,20；UART0/CH343: 43,44；BOOT: 0；板载 RGB: 48
// 可用空闲脚: 1,2,3,14,21,38,39,40,41,42,45,47（45 是 strapping 脚，尽量别用）
#define SERVO_PIN 47         // 舵机信号线（橙/黄），建议串 220Ω 限流电阻
#define BUTTON_PIN 14        // 按键：GPIO14 与 GND 之间接按钮，内部上拉
#define BUTTON_ACTIVE_LOW 1  // 1=按下接地(LOW)；0=按下接 3V3(HIGH)

#define STATUS_RGB_PIN 48    // 板载 WS2812，仅作状态灯，不接线
#define ENABLE_STATUS_LED 1  // 不想用/编译报 neopixelWrite 时改 0

// 可选：单独拍照键（另一端接 GND）。默认 -1 不启用。
// 想加就接 GPIO21 与 GND，然后把这里改成 21。不要用 GPIO0(BOOT)，开机按住会进下载模式。
#define CAMERA_TRIGGER_PIN -1
#define CAMERA_TRIGGER_DEBOUNCE_MS 50

// --------------------------- 4. 舵机 / 盖子 ---------------------------
#define SERVO_CLOSED_ANGLE 0     // 合盖角度
#define SERVO_OPEN_ANGLE   90    // 开盖角度（装好摆臂后先用小角度试，再校准）
#define SERVO_MIN_PULSE_US 500   // SG90 常见 500~2400us；抖/不到位就微调
#define SERVO_MAX_PULSE_US 2500
#define SERVO_PWM_FREQ_HZ 50
#define SERVO_PWM_RES_BITS 10
#define SERVO_LEDC_CHANNEL 2     // 避开摄像头 XCLK 的 LEDC channel 0（核心 3.x 用固定通道）

#define LID_HOLD_MS 3000         // 开盖后保持多久自动合盖（毫秒）；0 = 不自动合盖
#define BUTTON_DEBOUNCE_MS 50    // 按键消抖（毫秒）

// --------------------------- 5. 网络 / 时序 ---------------------------
#define POLL_INTERVAL_MS 1500        // 轮询命令间隔（1~2 秒）
#define HEARTBEAT_INTERVAL_MS 5000   // 心跳（online）上报间隔
#define WIFI_RETRY_INTERVAL_MS 5000  // WiFi 断线重连尝试间隔
#define HTTP_TIMEOUT_MS 2000         // 单次 HTTP 连接/读取超时（毫秒），别设太大
#define SERIAL_BAUD 115200

// --------------------------- 6. 看门狗 ---------------------------
#define ENABLE_TASK_WDT 1  // 1=启用任务看门狗（loop 卡死自动重启）
#define WDT_TIMEOUT_S 15   // 超时（秒）；单次 HTTP 超时已远小于它

// --------------------------- 7. 摄像头（可选） ---------------------------
#define ENABLE_CAMERA 1                       // 暂时不接摄像头就改 0，其余代码不再依赖摄像头
#define CAMERA_MODEL_ESP32S3_EYE              // 与 GOOUUU 这块板 DVP 引脚一致（见 camera_pins.h）
#define CAMERA_FRAME_SIZE FRAMESIZE_VGA       // 640x480，识药够用；可改 FRAMESIZE_SVGA
#define CAMERA_JPEG_QUALITY 12                // 0~63，数字越小画质越高/文件越大
#define CAMERA_FB_COUNT 2                     // 双缓冲（用 PSRAM）
#define CAMERA_AUTO_INTERVAL_MS 0             // 自动拍照上传间隔；0=只在串口 p / 独立拍照键时拍
#define CAMERA_RETRY_INTERVAL_MS 30000        // 摄像头初始化失败后的重试间隔
#define CAMERA_UPLOAD_TIMEOUT_MS 15000        // 上传 /api/vision 的超时（网关要调视觉模型，给长一点）
#define CAMERA_MAX_UPLOAD_BYTES (8 * 1024 * 1024)  // 网关契约上限 8MB（含 multipart 头）
