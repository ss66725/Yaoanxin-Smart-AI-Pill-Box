# ESP32-S3 摄像头 / 本地人脸 / WiFi 预览 / BLE 实验分支

> 这是 `s3-face` 独立实验分支，**不替换** `firmware/s3-main` 的 Arduino 单舵机固件。
> 目标：本地人脸识别（仅上报 ID / 姓名标签 / 相似度）＋ 摄像头预览/抓图送网关识药 ＋ 探索 BLE 近场链路。
> **当前状态（2026-12-25 00:45）**：摄像头/人脸/板载抓图识药已有实板实测；BLE 与 WiFi/摄像头**不能同时常开**，已改为互斥模式但新固件未烧录验收。屏幕未到货。**不要把这套当作已完成的人脸开盖/门禁系统。**

---

## 1. 已实测 vs 未验收

### 已实测（基线）

- 硬件：GOOUUU ESP32-S3-CAM **N16R8**（16MB Flash + 8MB PSRAM）+ **OV3660**；左 USB-C 为原生 USB-Serial/JTAG（日志/烧录用），右 USB-C 的 CH343 与屏幕脚冲突，本分支不用。
- 摄像头：OV3660 → **240×240 RGB565 big-endian** 实拍出图；预览 HTTP `GET :8080/frame.rgb565` 返回 **115200 字节**；网关转 PNG 并左右翻正，网页约每 1.3 秒抓一帧（**轮询快照，不是视频流**）。
- 本地人脸：ESP-WHO `HumanFaceDetect` + `HumanFaceRecognizer`（MFN_S8_V1，阈值 0.5），人脸库在板子 `/spiflash/face.db`；ID 1 本地识别实测 `sim 0.60`，网关实测记录 `sim 0.67`。仅上报 `face_id/name/similarity`，**不上传人脸图片/特征**。
- 板载抓图识药：网页触发“用板子拍药盒”→ 网关 `POST /api/device/medicine_scan` → TokenHub 视觉模型；实测识别出“氨咖黄敏胶囊”，**只给建议、必须人工核对**，不写药品库、不标已服用。
- 人脸与用药事件分离：`POST /api/device/checkin` 写入 `face_checkins`；**人脸只表示“谁出现过”，不代表已服药，不是开盖依据**。

### 未完成 / 不要宣称

- **BLE + WiFi + 摄像头同时常开**：实测因内部 SRAM 不足失败（相机 DMA / HTTP 任务 / LVGL 任务内存问题）。当前仓库代码是 **WiFi 为主、BLE 后备的分时互斥模式**：串口 `w` 切 WiFi、`b` 切 BLE，重启后只初始化一个无线栈；默认 WiFi。新互斥固件编译约 `0x4bffd0`（app 分区余约 31%），**尚未烧录验收**。
- BLE 仅 NimBLE M1 骨架（广播名 `Medbox-S3`、服务 `0xFFF0`，见 `BLE_PROTOCOL.md`）；无加密配对/ACK/离线队列，**手机 App 没有 BLE 代码**。
- TFT（ST7789 240×240）还没到货；显示/LVGL/按键逻辑未上板验证；可用备用 1.3" OLED（SH1106 I2C 128×64）仅适合做短文本状态屏，**未接入本分支**。
- 无离线事件队列：WiFi 断开时本地识别可见但事件可能丢失；无云部署/HTTPS/MQTT；无鉴权，仅可信局域网。
- 无活体检测：照片/屏幕可能骗过，不能做门锁/开盖凭据；光线、距离、闭眼会影响相似度。

### 已知开发状态变化（务必如实对外）

- 2026-12-24 晚曾实测：板子接 2.4G 热点 STA → 摄像头预览、本地人脸 + HTTP 上报、板载抓图识药；
- 之后板子被拔下，网关摄像头接口显示 502 属于设备离线，不是网关路由问题；
- 2026-12-25 00:45 之前板子未枚举到 USB；新互斥固件尚未烧录；**摄像头/人脸演示需重新接回并按下方验证**。

---

## 2. 文件结构

```text
firmware/s3-face/
├─ CMakeLists.txt                 # ESP-IDF 工程；需要环境变量 ESP_WHO_DIR
├─ main/
│  ├─ app_main.cpp                # 启动入口（按互斥模式启动 WiFi 或 BLE）
│  ├─ checkin_app.*               # 人脸录入/识别/串口命令
│  ├─ checkin_net.*               # WiFi STA + 网关 HTTP 上报（本地配置从 dev_config.h 读取）
│  ├─ camera_preview.*            # HTTP :8080/frame.rgb565（240×240 RGB565 BE）
│  ├─ frame_cap_pipeline.*        # OV3660 legacy camera 抓帧 → ESP-WHO
│  ├─ ble_service.*               # NimBLE M1 骨架：Medbox-S3 / 0xFFF0
│  ├─ link_mode.*                 # WiFi / BLE 分时互斥模式（NVS 持久化）
│  ├─ dev_config.example.h        # 复制为 dev_config.h 后填本地热点/网关（不入库）
│  └─ idf_component.yml / CMakeLists.txt
├─ components/esp32_s3_eye/       # 本地 BSP（XCLK 20MHz 等必要修改；Apache-2.0）
├─ partitions.csv / sdkconfig.bsp.esp32_s3_eye
├─ BLE_PROTOCOL.md                # GATT 草案（M1 骨架；不是已上线服务）
├─ RADIO_MODE_DECISION.md         # 为什么 WiFi/BLE 互斥
├─ tools/ble_medbox.py            # PC BLE 调试工具（未验证手机 App）
└─ README.md
```

---

## 3. 接线（仅 TFT 参考；TFT 未到货，未上板验证）

官方 S3-EYE 引脚（不是早期假设的 14/21/41/42/47）：

| TFT 引脚 | 接到 ESP32-S3-CAM | 说明 |
|---|---|---|
| VCC | 3V3 | 不要接 5V |
| GND | GND | 共地 |
| SCL/SCK | GPIO21 | SPI 时钟 |
| SDA/MOSI | GPIO47 | SPI 数据 |
| RES/RST | 3V3 或模块 NC | BSP 的 LCD RST=NC |
| DC | GPIO43 | 数据/命令 |
| CS | GPIO44 | 片选 |
| BLK/LED | GPIO48 或 3V3 | 背光 |

摄像头走板载排线；确认方向与接触。电源不足/线松会导致花屏或识别失败。

---

## 4. 配置与构建

要求：ESP-IDF 5.5.x（开发环境实测 5.5.4）、Espressif ESP-WHO checkout、对应 BSP 组件（仓库内 `components/esp32_s3_eye`）。

```powershell
# 1) 本地配置（不入库）
Copy-Item .\main\dev_config.example.h .\main\dev_config.h
# 编辑 main/dev_config.h：2.4GHz 热点 SSID/密码、PC 网关 /api/device/checkin 地址

# 2) 设置 ESP-IDF + ESP-WHO（路径按本机修改）
. C:\Espressif\esp-idf\export.ps1
$env:ESP_WHO_DIR = 'C:/Espressif/esp-who'
$env:IDF_TARGET = 'esp32s3'
$env:SDKCONFIG_DEFAULTS = 'sdkconfig.bsp.esp32_s3_eye'
$env:BSP = 'esp32_s3_eye'
idf.py build
```

- 需要把 ESP-WHO 的 `who_task / who_peripherals / who_frame_cap / who_detect / who_recognition / who_frame_lcd_disp / who_app` 组件目录通过 `ESP_WHO_DIR` 引入（见 `CMakeLists.txt`）。本分支在原开发机还打过少量兼容补丁；其他 ESP-IDF/ESP-WHO 版本若编译报错，需按日志适配，不代表本仓库可一键复现所有构建。
- `esp32_s3_eye` 使用本地拷贝并通过 `main/idf_component.yml` 的 `override_path` 引入；`espressif/esp32-camera` 由组件管理器获取。
- 网关 `gateway/.env` 的 `BOARD_URL` 要与板子 IP/端口一致（默认 `http://192.168.43.10:8080`）；`MEDBOX_GATEWAY_URL` 指向同一局域网内 PC 网关。

烧录时不要 `erase-flash`（会清掉 `/spiflash/face.db` 人脸库）；不同电脑 COM 口不同；建议只操作板载左侧 USB-C。开发者在本地使用 `esptool.py` 写入 `bootloader.bin / s3_face.bin / partition-table.bin`；也可先用 `idf.py -p COMx flash` 熟悉流程。**烧录成功 ≠ 识别稳定**，以实板日志/网关记录为准。

---

## 5. 运行与验收（最小步骤）

```text
串口 115200（左 USB-C 原生 USB Serial/JTAG）：
  h  帮助
  e  录入人脸特征（按提示）；r 立即识别；a 恢复自动识别；d 删除最后特征
  i  打印网络/模式状态
  w  切 WiFi 模式并重启；b 切 BLE 模式并重启
  t  向当前模式发测试事件（测试数据）
  s  抓一帧用于诊断
```

1. 手机开 **2.4GHz** 热点，PC 与板子连同一热点；PC 启动 `gateway`（默认 `:8000`）。
2. 板子 `dev_config.h` 填热点/网关，网关 `.env` 的 `BOARD_URL` 填板子 IP:8080。
3. 串口 `i` 确认 `active=WiFi`；`curl.exe http://<板子IP>:8080/frame.rgb565 -o frame.rgb565` 应得到 **115200 字节**。
4. 网页 `http://<PC_IP>:8000/` 打开摄像头卡片；点击“用板子拍药盒”验证识药建议（需人工核对）。
5. 人脸验收：人退到约 50–60cm，整脸入镜、睁眼平视；串口/网页看到识别记录；查看网关的 `face_checkins`（仅 ID/标签/相似度）。
6. 切 BLE：串口 `b` 重启后 `active=BLE`；此时摄像头 HTTP 预览不可用（预期），BLE 仍需配合 `BLE_PROTOCOL.md` / App 才能端到端使用；**目前不演示 BLE 闭环**。

---

## 6. 安全边界

- 人脸只用于**身份提示/打卡记录**，不做门禁/开盖；无活体检测；请勿把它写成安全认证。
- 识别结果只是建议；用药识别必须人工确认；本分支不发送开盖指令（开盖属于 `gateway` 的 mock/单舵机分支）。
- 开发板与网关无登录鉴权，仅可信局域网；不要暴露 80/8000/8080 端口到公网。
- 真实人脸/药品图片属于敏感数据；本仓库不包含人脸库、抓拍照片或串口日志。
- ESP-WHO / ESP-IDF / BSP 遵循各自开源许可证；见 `components/esp32_s3_eye/LICENSE`。

---

## 7. 相关文档

- [BLE 协议草案](BLE_PROTOCOL.md) · [为何 WiFi/BLE 互斥](RADIO_MODE_DECISION.md) · [PC BLE 工具](tools/README.md)
- [网关 API 契约 v0.2](../../docs/API_CONTRACT-v0.2.md) · [架构说明](../../docs/ARCHITECTURE.md) · [项目边界](../../docs/SAFETY_AND_PRIVACY.md)
