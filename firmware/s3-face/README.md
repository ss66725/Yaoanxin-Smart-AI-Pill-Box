# AI 药盒 · ESP32-S3 人脸识别 + WiFi 上报 + 实时预览（稳定基线）

> **2026-12-26 晚最新（三仓舵机已上板实测）**：开盖 **180°**、关盖 **135°**（行程 135°↔180°；`main/medbox_hw_config.h`：`MEDBOX_SERVO_OPEN_DEG=180.0f`、`MEDBOX_SERVO_CLOSE_DEG=135.0f`）。整包编译/分块烧录通过，开机日志 `SERVO: init done: 3/3 slots ready (timer2 ch3-5, 50Hz, open=180 close=135)`。串口直调 `x<仓号> <角度>`（例 `x1 135`，slot=1/2/3，angle 0–180，直接执行并上报 `servo_state`，不经过网关）；打开串口可能复位板子，复位后回默认 135°。修复：`medbox_board` 任务栈 3072→8192 字节，避免执行命令后上报状态时栈溢出复位。**到点自动开仓→确认关仓→语音整链仍待真机复验**；下方 12-25 段落为历史记录，角度等以本段和 `docs/PROGRESS-2026-12-26.md` 为准。

> **2026-12-25 当前状态（分两层，别混）：**
> 1. **已上板验收的基线**：纯 WiFi 稳定版（`build-wifi-only-final.log`，`0x489a30`，app 余 34%）——预览 200、真实人脸 `sim=0.82` → HTTP 200。
> 2. **当前 `main/` 已在这份基线上加入外设总集成**（DHT11 / 按键 / 触摸 / 三路舵机 / 语音 + 网关命令轮询），整包 `idf.py build` 通过（`0x494d70`，app 余 33%），**但这份新固件还没有串口/外设验收记录，所有新外设未上板验证**。
>
> BLE 实验已撤出主构建并完整存档到 [`archive_ble/`](archive_ble/README.md)；屏幕已到货（YY-TFT154-SPI-8P / ST7789 / 8pin / RES→3V3），专用屏幕 UI（`screen_ui`）**规划中**。独立分支 `s3-face/`，不替换现有 Arduino 固件 `s3-firmware/medbox_s3/`。

> **接线文档按屏幕分两版**：[单色屏板（现行，1.3" OLED）](../硬件接线方案-单色屏板-OLED-20261225.md) · [彩色屏板（历史，1.54" ST7789）](../硬件接线方案-彩色屏板-ST7789-20261225.md)。固件当前走 OLED I2C（SCL=47 / SDA=21），ST7789 那套已停用。入口索引：[硬件接线方案-20261225.md](../硬件接线方案-20261225.md)。

## 1. 当前实测结果（2026-12-25 上午）

- **固件**：纯 WiFi-only 构建，BLE/NimBLE 未链接；`build-wifi-only-final.log` 产物 `s3_face.bin` **0x489a30 bytes**（约 4.75MB），app 分区余 **34%**。`sdkconfig` 中 `CONFIG_BT_ENABLED` / `CONFIG_BT_NIMBLE_ENABLED` 均关闭，`main/CMakeLists.txt` 不含 `bt`，`main/` 中无 BLE/模式切换源码。**这是上板验收的那份固件；当前 `main/` 已加外设总集成（见 1.1），尚无串口/外设验收。**
- **启动**：烧录后按 EN/RST；串口能响应 `i`，返回 `CHECKIN_NET: STA SSID=OnePlus Turbo 6 5ACE board IP=10.164.233.157 gateway=http://10.164.233.166:8000/api/device/checkin`；`checkin_serial`/`checkin_auto` 任务恢复（`Commands:` 出现，3 秒自动识别日志正常）。
- **预览**：板端 `GET http://10.164.233.157:8080/frame.rgb565` 返回 200 / 115200 字节；电脑网关 `GET /api/camera/snapshot.png` 连续返回 200 / PNG，实测耗时约 1.4–1.6 秒（偶尔 2.8 秒）。网关读取板子超时已从 4 秒提高到 **8 秒**，前端请求超时 9 秒。
- **HTTP 上报通路**：串口 `t` 测试事件 → `CHECKIN_NET: FACE_EVENT OK id=1 name=TAN BOWEN sim=0.99 HTTP=200`；测试记录已从网关库删除。
- **真实人脸上报**：10:11:52 对当前光线/位置重新录入 ID1 后，真实识别 `CHECKIN: result: id: 1, sim: 0.82` → `CHECKIN_NET: FACE_EVENT OK id=1 name=TAN BOWEN sim=0.82 HTTP=200`；网关 `face_checkins.id=6` 记录 `TAN BOWEN / face_id=1 / 0.82 / 2026-12-25T10:11:52+08:00`。旧真实记录 `id=2`（2026-12-24 22:59:42，0.67）保留。
- **BLE**：当前固件无 BLE 日志、无广播；BLE/NimBLE、互斥切换代码和构建产物已完整留在 `archive_ble/`（非主构建），详见 `archive_ble/README.md`。三合一同时常开仍未解决。
- 串口监视注意：pyserial 每次打开/关闭串口可能触发板子复位；短时间内不要频繁开关串口。需要发送 `e` 时，沿用同一个打开的串口，等板子启动并出现 `CHECKIN: result`/`No face detected` 后再发。

## 1.1 2026-12-25 新增：DHT11 / 按键 / 触摸 / 三路舵机 / AI 语音（已实现未上板）

**状态：已实现、整包编译通过，但未上板。** 整包 `idf.py build` 通过（`build-board-integration2.log`，`0x494d70`，app 分区余 33%）；板子当时未连 USB，所有新外设都没有上板证据。

新增模块（均在 `main/`）：

| 文件 | 作用 |
|---|---|
| `medbox_hw_config.h` | 引脚/角度/周期常量：DHT11=GPIO1、按键=GPIO3、触摸=GPIO14、舵机左=GPIO2/中=GPIO45/右=GPIO38、开 90°/关 0° |
| `dht11_sensor.*` | DHT11 单总线，带超时/校验、上电 1.2s 稳定期、2s 采样缓存 |
| `servo_bank.*` | 三路独立 SG90，LEDC timer2 + ch3/4/5，50Hz、500–2500us；限速小步进；初始化回关闭位 |
| `button_input.*` | 按键消抖 40ms；触摸**自动探测空闲电平**（不硬编码高/低有效），稳定偏离≥50ms 算一次；悬空自动禁用触摸 |
| `voice_assistant.*` | I2S 全双工 16k/16bit/单声道：触摸1 录音（≤15s，PSRAM 缓冲）→ 触摸2 停止 → 上传 `/api/device/voice_ask` → 下载 PCM → MAX98357 播放；另有 DHT 超限提示音 |
| `medbox_board.*` | 总集成：10ms 输入轮询、2s 读 DHT、30s 上报 `/api/device/environment`、1s 轮询 `/api/device/command` 执行 servo；按键 → `/api/device/confirm_taken`；触摸 → 语音 |

串口新增（115200，左边 USB）：`1`/`2`/`3` = 左/中/右舵机开合切换；`x<仓号> <角度>` = 指定仓直接设角度（0–180，例 `x1 135`，2026-12-26 晚新增）；`k` = 模拟按键确认；`v` = 模拟触摸开始/停止语音；`T` = 打印板级状态（DHT/舵机/输入/语音）；`B` = 播报提示音。原 `e/r/d/a/s/i/t/h` 保留。

新依赖（`main/CMakeLists.txt`）：`json`、`esp_driver_i2s`、`esp_driver_ledc`、`esp_driver_gpio`、`esp_psram`。

```text
接线与引脚安全（已按 2026-12-25 决定修正）
- microSD 永不用：GPIO38/39/40 原为 SD_CMD/CLK/D0，现分别给右舵机 / I2S BCLK / I2S LRC；固件禁止调用 bsp_sdcard_mount。
- GPIO46 留空（boot mode strapping）；GPIO45 只接中舵机黄线，禁止上拉/高电平，异常先拔该线。
- GPIO3 按键、GPIO45 是启动配置脚：上电/下载时不要按住按键、不要让45被拉高。
- GPIO48 是板载 WS2812 且同时做屏幕背光；GPIO2 接板载 IO2 灯（左舵机 PWM 会让它闪）。
- 触摸模块 6 针、无丝印：VCC/GND/OUT 未确认前不要上电；固件会打印 TOUCH idle level 并自动探测。
- 舵机必须外部 5V + 共地，绝不用板子 3.3V；三只同时起跳注意电源余量。
```

**未验证项（已实现、未上板，不能声称已验证）**：DHT11 实际读数、舵机机械角度/三仓装配、按键与触摸真实事件、I2S 录音与功放出声、屏幕显示、语音端到端（需要网关在线且真实 TTS 出 PCM）。先按“单件上电、单件验收”的顺序加电。

## 1.2 2026-12-25 晚：屏幕改为 1.3" OLED（已上板点亮）

ST7789 SPI 屏因 SPI3/GDMA 与摄像头争用、背光脚 GPIO48 被板载 LED 负载、供电不足等问题**暂停**（保留为拓展）。
改用 1.3" 12864 OLED（4 针 I2C，控制器为 **SH1106**，地址 0x3C）：

| OLED | ESP32-S3 |
|---|---|
| VCC | 3V3 |
| GND | GND |
| SCL | GPIO47 |
| SDA | GPIO21 |

- 驱动在 `main/ui_screen.cpp`：页寻址（同时兼容 SSD1306/SH1106）、I2C 互斥锁、电荷泵延时、5x7 ASCII 字库（`oled_font5x7.inc`）。
- 屏幕显示 7 行文字：`AI MEDBOX / 人脸结果 / NEXT 时间 / 温湿度 / L/M/R 三仓 / VOICE 状态`。
- 已实测：`OLED: SSD1306 ready at 0x3C`、屏幕点亮显示文字、DHT11 读数 20.2C/47%、摄像头预览 200/115200 字节（0.35s）、网关预览 200。
- **必须用足够电流的供电**（充电宝 5V/2A+）。笔记本 USB 口同时供摄像头+屏会掉压，表现为 WiFi 反复掉线/屏不亮。
- 文档：`药盒-OLED替换屏幕说明-20261225.md`；可用固件备份：`s3-face/archive_builds/s3_face-oled-textui-20261225-ok.bin`。

## 2. 硬件与接线

- 硬件：**GOOUUU ESP32-S3-CAM N16R8**（ESP32-S3 双核 240MHz，16MB Flash，8MB PSRAM）+ **OV3660**。左 USB-C 实测 **COM14**（VID 303A PID 1001）是烧录/串口；右 USB-C 是 CH343 UART0，本分支不用。
- 摄像头走 **legacy `espressif/esp32-camera` 2.2.0**，OV3660 → 240×240 RGB565 big-endian，`fb_count=4`，`CAMERA_FB_IN_PSRAM`，`CAMERA_GRAB_LATEST`。`esp_video` DVP 只收到半帧的路线已放弃。
- 本地 BSP 拷贝在 `components/esp32_s3_eye`，XCLK = **20MHz**，`main/idf_component.yml` 用 `override_path` 指向它；`main/CMakeLists.txt` 依赖 `esp_wifi / esp_netif / esp_event / nvs_flash / esp_http_client / esp_http_server / esp_timer` 及 camera/ESP-WHO 组件。
- 屏幕**已到货并核对实物**：`YY-TFT154-SPI-8P`、ST7789、240×240、8pin 无触摸；正面丝印 GND/VCC/SCL/SDA/RES/DC/CS/BLK。按官方 S3-EYE 引脚：SPI `SCL=GPIO21`、`SDA/MOSI=GPIO47`、`DC=GPIO43`、`CS=GPIO44`、`BLK=GPIO48`；VCC=3V3、GND=GND、**RES 接 3V3**（BSP 的 LCD RST=NC，靠 ST7789 软复位）。**右边 CH343 也走 GPIO43/44，接屏后不要用右口。**
- 屏幕、三个舵机、麦克风/功放喇叭、AI 问答：**固件模块已实现并编译进整包，但都还没接、没上板**；专用屏幕 UI（`screen_ui`）仍**规划中**。后续接入顺序与注意事项见 `RADIO_MODE_DECISION.md` 第 7 节。

## 3. 已实现功能

### 板端 `main/`

- `frame_cap_pipeline.cpp`：`LegacyCameraFetchNode` 初始化 OV3660（20MHz XCLK、RGB565、4 帧 PSRAM 缓存）并交给 ESP-WHO。
- `checkin_app.cpp`：本地人脸录入/识别/显示；识别成功只上报 `face_id`、姓名、相似度，**不上传人脸图片或特征**。
- `checkin_net.cpp`：WiFi STA 连接 2.4G 手机热点、自动重连；HTTP POST：
  ```json
  {"device_id":"medbox-01","face_id":1,"name":"TAN BOWEN","similarity":0.82}
  ```
  同一 ID 15 秒内不重复发；网络失败不会影响本地识别。
- `camera_preview.cpp`：板载 HTTP 服务（端口 8080）：`GET /frame.rgb565` 返回当前一帧 240×240 RGB565 big-endian（115200 字节，无文件头），仅可信局域网使用，无鉴权。
- 串口命令（115200）：
  - `e`：录入当前人脸；**每次 `e` 会追加新特征 ID**（已有 ID1 时新录入会变成 ID2）。要替换 ID1：先 `d` 删到目标不存在，再 `e` 录入；本次已验证“删除旧 ID → 重新录入 ID1 → sim 0.82”。
  - `r`：立即识别一次；`d`：删除最后一个特征；`a`：恢复自动识别（每 3 秒）。
  - `i`：打印 WiFi 状态；`t`：向网关发一条测试事件（模拟数据，不是真实识别）；`s`：串口导出当前帧（诊断，会暂停自动识别，之后发 `a`）；`h`：帮助。
  - **没有 BLE 的 `b/w` 命令**（已随 BLE 一起存档；当前纯 WiFi）。
- 姓名映射：`start` 时 `name_for_id()`，ID1 = `TAN BOWEN`，2–5 = `USER 2..5`（ASCII/拼音；内置字体无中文）。当前只录入 ID1。

### PC 端 `medbox-gateway`

- `GET /api/camera/snapshot.png`：从 `BOARD_URL/frame.rgb565` 取帧 → 校验 115200 字节 → RGB565BE 转 PNG（左右翻正）→ 首页 ESP32 实时预览卡片（约每 1.3 秒刷新，轮询快照，不是连续视频流）。
- `POST /api/device/medicine_scan`：取帧 → 翻正 PNG → TokenHub 视觉模型 → 药名/规格/用法建议；只返回 `need_confirm:true` 的结果，不写药品库/事件、不保存原图。
- `POST /api/device/checkin` / `GET /api/device/checkins`：人脸事件存 `face_checkins` 表，与“已服用” `events` 分开；首页显示“最近人脸识别”，**不代表已服药**。
- 当前实测网络：电脑在 2.4G 手机热点 `OnePlus Turbo 6 5ACE` 上，IP `10.164.233.166`；板子 IP `10.164.233.157`。配置：`main/checkin_net.cpp` 的 SSID/密码/网关 URL，`medbox-gateway/.env` 的 `BOARD_URL=http://10.164.233.157:8080`。换热点或 IP 变化时这些要同步改。
- 网关启动：`medbox-gateway/.venv/Scripts/python.exe -m uvicorn app:app --host 0.0.0.0 --port 8000`（或 `start_gateway.bat`）；电脑浏览器 `http://127.0.0.1:8000/`。当前网关进程监听 8000。

## 4. 编译

```powershell
. E:\Espressif\use-idf.ps1
cd D:\02_AI\02ai_practice\s3-face
$env:IDF_TARGET = 'esp32s3'
$env:SDKCONFIG_DEFAULTS = 'sdkconfig.bsp.esp32_s3_eye'
$env:BSP = 'esp32_s3_eye'
# 组件下载需要时再设代理：$env:HTTP_PROXY='http://127.0.0.1:10808'; $env:HTTPS_PROXY=$env:HTTP_PROXY
idf.py build
```

- 上板验收的 WiFi-only 构建：`build-wifi-only-final.log`，产物 **0x489a30 bytes**，余 34%。
- 当前 `main/`（含外设总集成）的最新构建：`build-board-integration2.log`，产物 **0x494d70 bytes**，app 余 33%；**尚无串口/外设验收记录**。
- ESP-WHO 在 `E:\Espressif\esp-who`（`ESP_WHO_DIR` 可覆盖）。更早的 WiFi 基线 `build-preview.log` 为 `0x489a20`，仅多出串口/网络细节调整，体量基本一致。
- `managed_components` 里的旧 `espressif__esp32_s3_eye` warning 可忽略，实际走本地 BSP；ESP-WHO 的兼容补丁仍在 E 盘环境。

## 5. 烧录与运行

```powershell
. E:\Espressif\use-idf.ps1
Set-Location D:\02_AI\02ai_practice\s3-face\build
esptool.py --chip esp32s3 -p COM14 -b 460800 --before no_reset --after hard_reset write_flash --flash_mode dio --flash_freq 80m --flash_size 16MB 0x0 bootloader/bootloader.bin 0x10000 s3_face.bin 0x9000 partition_table/partition-table.bin
```

1. 板子运行中 → 下载模式：**按住右边 BOOT → 点按左边 EN/RST → 松开 BOOT**。
2. 执行上面的命令（不要 `erase-flash`，人脸库 `/spiflash/face.db` 在板上；不要用会重置下载模式的默认 flash）。
3. 烧完按一次左边 EN/RST 重启。串口 115200 应看到 `CHECKIN_NET: STA SSID=...`、`CAM_PREVIEW: preview HTTP server started on port 8080`、`Commands: e=enroll...`，不会出现 BLE 日志。**若烧的是当前含外设总集成的构建，还会看到 `BOARD:` 日志和 `1/2/3/k/v/T/B` 命令——那份构建未上板验证，先按单件上电顺序验。**
4. 电脑确认在 2.4G 热点、网关运行：`curl.exe --noproxy "*" http://127.0.0.1:8000/api/health` 应返回 ok；打开首页能看到 ESP32 预览。
5. 人脸验收：正对镜头、50–60cm、完整脸、睁眼平视；`r` 立即识别或 `a` 自动识别。成功日志 `CHECKIN: result: id: 1, sim: ...` → `CHECKIN_NET: FACE_EVENT OK ... HTTP=200`；网关 `/api/device/checkins` 出现新记录。
6. 药盒验收：预览对准药盒正面，网页点“用板子拍药盒”；要 240×240 看清药名，结果只给建议、必须人工核对。

## 6. 已知限制 / 下一步

- **BLE 未启用**：WiFi+BLE+摄像头预览同时常开上板失败（内部 SRAM 不足）；“WiFi 主 + BLE 后备”互斥版也因内存紧张/HTTP 预览变慢而回退。蓝牙代码和实验结论完整保留在 `archive_ble/`，以后研究从那里继续；当前演示不要用 BLE。
- **三合一常开未解决**：不要把 8MB PSRAM 当成内部 SRAM 足够；失败日志在 `serial-ble-run.log`（DMA 23040 字节申请、最大连续块 8704 字节）和 `serial-ble-psram.log`（`ESP_ERR_HTTPD_TASK` 后 panic）。详见 `RADIO_MODE_DECISION.md`、`archive_ble/README.md`。
- **屏幕/音频/舵机/AI 已实现但未上板**：TFT、三个舵机、麦克风/功放、AI 问答的固件模块都已编译进整包（`0x494d70`），但硬件没接、没有上板证据，不能当成已验证。先稳定当前 WiFi 基线，再按 `RADIO_MODE_DECISION.md` 第 7 节顺序单件加、单件验。
- **实时预览是轮询快照**：约 1.3 秒刷新；板子响应有时 1.4–2.8 秒。网关超时 8 秒。预览服务/网关无鉴权，只用于可信局域网，不要暴露公网。
- **WiFi/热点/IP 是硬编码开发配置**：手机热点需 2.4GHz（ESP32-S3 不支持 5GHz），换热点/IP 要改 `main/checkin_net.cpp` 并重烧 + 同步 `.env`；后续要做配网/云地址/鉴权。
- 板端没有离线事件队列：WiFi 断开时本地识别仍运行，但该次事件会丢失；未做持久化补传、未上云。
- **人脸模板**：`e` 会追加新 ID，不会覆盖已有 ID；当前只录 ID1。光照/距离变化会让相似度波动（实测 0.60/0.67/0.82）；阈值 0.5、无活体检测，仅演示级身份提醒。若识别总是 `who?`，在当前光线/距离下删掉旧模板并重录（本次重录后 0.82 通过）。注意串口频繁开合可能触发复位。
- 药品识别只给模型建议（`need_confirm=true`），不自动添加药品、不写“已服用”；不要用于剂量/诊断。
- 实测日志/证据：`s3-face/serial-wifi-only-enroll2.log`（真实 0.82 通过）、`serial-wifi-only-it.log`（串口 i/t）、`serial-wifi-only-boot*`、`flash-wifi-only-final.log`、`build-wifi-only-final.log`、`gateway-final2.log`、`wifi-only-face-diagnose2.png` 等。
- 蓝牙实验存档说明见 [`archive_ble/README.md`](archive_ble/README.md)；历史决策见 [`RADIO_MODE_DECISION.md`](RADIO_MODE_DECISION.md)、[`BLE_PROTOCOL.md`](BLE_PROTOCOL.md)（均为 BLE 实验资料，不是当前主固件）。
