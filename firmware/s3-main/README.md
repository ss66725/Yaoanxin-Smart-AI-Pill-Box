# AI 智能药盒 · ESP32-S3 固件骨架

> 公开仓库组件说明：最新总览见根 [README](../../../README.md)；配置请复制 `medbox_s3/config.example.h` 为 `config.h`。本文保留开发记录（硬件未到时的表述已过时；当前仍以未完成真实开舵机验收为准）。

> 板子：**GOOUUU ESP32-S3-CAM（N16R8，ESP32-S3-WROOM-1，16MB Flash + 8MB OPI PSRAM）**
> 摄像头引脚：与 `CAMERA_MODEL_ESP32S3_EYE` 一致
> 作用：S3 负责 **开盖舵机 + 按键 + 状态上报 + 可选拍照上传**；S3 **不持有 TokenHub key**，只连电脑上的网关（见根目录 [API_CONTRACT.md](../../docs/API_CONTRACT-v1.md)）。

**当前状态（2026-12-23）**：硬件未到，**没有烧录、没有上板验证**。
但代码已在电脑上用 `arduino-cli 1.6.0` + **esp32 core 3.3.13**、`esp32:esp32:esp32s3`（Flash 16MB / PSRAM OPI / Huge APP / CDC on boot）**编译通过**；另外也编译通过了「关摄像头 + 关状态灯 + 打开拍照键」和「USB CDC On Boot 关闭」两个变体。运行期行为仍以实板为准（见 §10）。

> ⚠️ **硬件方案分叉 / 先别接错（2026-12-24 更新）**
> 本固件 v1 按 **单舵机开盖 + 按键** 的简化台架写：**舵机 GPIO47、按键 GPIO14**。
> 仓库另有一份 `AI药盒-接线方案-v1-20261223.md`（未实测的假设方案）：**ST7789 TFT + 3 个 SG90 + PCA9685**，其中 **GPIO14/21/41/42/47 给 TFT、GPIO1/2 给 PCA9685**，与本固件引脚冲突。
> **不要同时照两份接。** 如果最终采用 TFT + 3 舵机方案，需要另做多舵机/TFT 固件变体（本文件不适用）；如果先用简化台架，按本文接线并忽略那份 3 舵机方案的引脚。上电前先确认你实际买到的模块型号/引脚。

---

## 1. 固件做什么

```
loop（主任务，core 1）
 ├─ 每 1.5s  GET  {GATEWAY_BASE}/api/device/command?device_id=medbox-01
 │               解析 {"cmd":"open"|"none","id":...}
 ├─ 收到 open   → 舵机 0°→90° → POST /api/device/state {"lid":"open","online":true}
 │               保持 LID_HOLD_MS（默认 3s）→ 舵机回 0° → POST state {"lid":"closed"}
 ├─ 每 5s       心跳 POST /api/device/state（当前 lid + online=true）
 ├─ GPIO14 按键 按下 = 本地开盖 / 再按一次 = 合盖（和远程共用同一套逻辑，50ms 消抖）
 ├─ WiFi 掉线   每 5s 后台重连；掉线期间按键开盖照常工作，重连后补报状态
 └─ 串口 115200 p=拍照上传  o=开盖  c=合盖  s=状态  h=帮助

camera_task（独立 FreeRTOS 任务，core 0）
 └─ esp_camera 初始化（失败每 30s 重试，不卡主流程）→ 收到请求/到间隔 →
    拍 JPEG（PSRAM，VGA）→ POST {GATEWAY_BASE}/api/vision（multipart，字段 file）
```

- 舵机用 **LEDC 硬件 PWM**（50Hz / 10bit），**不用 Servo 库、不用 ArduinoJson**，除了 esp32 core 自带库之外**不需要装任何第三方库**。
- 舵机只写 PWM 不清洗延时；拍照上传放独立任务，所以开盖、按键、轮询不会被视觉接口的十几秒拖住。
- 看门狗：给 loop 任务加了 Task WDT（默认 15s，`ENABLE_TASK_WDT` 可关），每次 HTTP 后都喂狗；摄像头任务不加入 WDT，避免视觉接口慢导致误复位。

## 2. 文件

| 文件 | 作用 |
|---|---|
| `medbox_s3/medbox_s3.ino` | 主程序：WiFi、轮询命令、状态上报、舵机、按键、串口命令、看门狗 |
| `medbox_s3/config.h` | **你要改的配置**（WiFi / 网关地址 / 引脚 / 角度 / 时序 / 摄像头开关）。含占位符，**不含真实密码** |
| `medbox_s3/config.example.h` | 配置模板（内容同 config.h），改坏了可以复制回去 |
| `medbox_s3/camera_task.h/.cpp` | 摄像头独立任务：初始化、拍照、multipart 上传 `/api/vision` |
| `medbox_s3/camera_pins.h` | ESP32S3_EYE 摄像头 DVP 引脚（XCLK 15 / SIOD 4 / SIOC 5 / VSYNC 6 / HREF 7 / PCLK 13 / D0–D7 11,9,8,10,12,18,17,16） |
| `medbox_s3/log.h` | 带前缀串口日志（同时输出到 CH343/UART0 与原生 USB CDC） |
| `.gitignore` | 忽略 `config.h`、构建产物 |

> `config.h` 被 `.gitignore` 忽略：改了真实 WiFi 密码也不会被误提交。要提交/分享时用 `config.example.h`。

## 3. 接线

### 3.1 接线表

| ESP32-S3 引脚 | 接到 | 说明 |
|---|---|---|
| **GPIO47** | 舵机信号线（橙/黄/白） | 50Hz PWM；建议串 **220Ω** 电阻，避免舵机把 IO 拉坏 |
| **GPIO14** | 按键一端（按键另一端接 GND） | 内部上拉，按下为 LOW；50ms 消抖 |
| **GND** | 按键另一端、舵机棕/黑线、外部 5V 电源 GND | **必须共地** |
| **5V**（排针） | 舵机红线（**推荐走独立 5V**，见 §3.2） | SG90 工作电压 4.8–6V |
| 3V3 | 不要接舵机 | 逻辑电平 3.3V，不要把 5V 接到任何 GPIO |
| GPIO48 | 板载 WS2812（不用接线） | 状态灯：蓝=连网中 绿=在线 黄=开盖 红=掉线；`ENABLE_STATUS_LED=0` 可关 |
| GPIO21（可选） | 独立拍照键 → GND | 把 `CAMERA_TRIGGER_PIN` 改成 21；默认 `-1` 不启用（用串口 `p` 拍照） |
| 摄像头 FPC | 已插好，不要拔 | 不要占用摄像头引脚 |

舵机三线颜色（SG90 常见）：**棕/黑 = GND，红 = 5V，橙/黄/白 = 信号**。不同批次数线色可能不同，以实物为准，接反会发热。

### 3.2 供电注意（重要）

- **舵机用独立 5V 电源**（5V 2A 适配器 / 充电宝 / DC-DC），红灯接 5V，棕线接 GND，**外部电源的 GND 必须和 S3 的 GND 连在一起**。
- 不建议从 S3 的 3V3 给舵机供电；用 S3 的 5V 排针给舵机在空载时能转，但舵机启动/堵转（SG90 堵转可达 500–800mA）容易把 USB 拉掉，表现为 **板子反复重启 / 串口掉线**。
- 建议在舵机的 5V 与 GND 之间并一个 **470µF–1000µF 电解电容**；如果实测复位，优先怀疑供电，换独立电源 + 共地。
- 不要用 GPIO 35/36/37（N16R8 的 OPI PSRAM 占用）。摄像头占用 4–13、15–18；USB 19/20；UART0 43/44；BOOT 0；RGB 48。可用空闲脚：1、2、3、14、21、38、39、40、41、42、45、47（45 是 strapping 脚，尽量别用）。

### 3.3 最小可跑配置（只要开盖，不接摄像头）

- 只接舵机（GPIO47 + 独立 5V + 共地）和按键（GPIO14–GND），`config.h` 里 `ENABLE_CAMERA 0`。
- 摄像头排线保持原样；不接也不用。

## 4. Arduino IDE 设置

1. 开发板管理器 URL：`https://espressif.github.io/arduino-esp32/package_esp32_index.json`，安装 **esp32 by Espressif**。本工程用 **3.3.13** 编译通过；代码对 2.x 的 LEDC API 也做了条件编译，但 2.x 分支没在本机实际编译过（见 §10）。
2. 打开 `s3-firmware/medbox_s3/medbox_s3.ino`（文件夹名必须和 `.ino` 同名，这里已经是 `medbox_s3`）。
3. 开发板选 **ESP32S3 Dev Module**，Tools 里：

| 选项 | 值 |
|---|---|
| Flash Size | **16MB (128Mb)** |
| PSRAM | **OPI PSRAM** |
| Partition Scheme | **Huge APP (3MB No OTA/1MB SPIFFS)** |
| USB CDC On Boot | **Enabled**（按 v13 文档；见下方说明） |
| USB Mode | Hardware CDC and JTAG（默认） |
| Flash Mode | QIO 80MHz |
| Upload Speed | 921600 |
| CPU Frequency | 240MHz (WiFi) |
| 端口 Port | **USB-SERIAL CH343 (COMx)**（插 CH343 那个 USB-C 口） |

4. 不需要装 Servo / ArduinoJson / 其他库；`WiFi`、`HTTPClient`、`esp_camera` 都由 esp32 core 自带。
5. 串口监视器 **115200**。**两个 USB-C 都能看日志**：本固件在 `USB CDC On Boot=Enabled` 时会把日志同时写到原生 USB（CDC）和 UART0（CH343），串口命令两个口都能发。如果 CH343 口还是没输出，把 `USB CDC On Boot` 改成 **Disabled** 再烧一次（此时 `Serial` 直接就是 UART0/CH343）。
6. 上传失败：按住 **BOOT** → 点一下 **RST** → 松开 BOOT 再点上传；确认端口是 CH343 而不是原生 USB 的 COM 口。
7. 若报 Flash 尺寸不符：本板丝印 N16R8 按 16MB；个别批次按 8MB 再试（参考 科创营-v13 文档 §6）。

## 5. 改 WiFi 和网关地址

打开 `s3-firmware/medbox_s3/config.h`，只改这三行（其余默认即可）：

```cpp
#define WIFI_SSID     "你的2.4G WiFi 名称"
#define WIFI_PASSWORD "你的 WiFi 密码"
#define GATEWAY_BASE  "http://192.168.137.1:8000"
```

步骤：

1. 手机和电脑连 **同一个 WiFi / 手机热点**；S3 也连这个（**只能 2.4GHz**；5G 名称连不上，路由器「双频合一」一般可以）。
2. 电脑上 `ipconfig`，找无线网卡/WLAN 的 IPv4：
   - **手机开热点**：电脑一般拿到 `192.168.43.x`，热点网关常见 `192.168.43.1`，**以 ipconfig 显示的 IPv4 为准**（优先填电脑的 IPv4，不要填手机 IP）。
   - **Windows 移动热点**：电脑通常是 `192.168.137.1`。
   - 家里路由器：类似 `192.168.1.23`。
3. 手机浏览器打开 `http://<电脑IP>:8000/api/health`，能返回 JSON 再继续；不能则检查网关进程、Windows 防火墙 **8000 入站**、是否同一网段。
4. 把 `GATEWAY_BASE` 写成 `http://<电脑IP>:8000`（**末尾不要带 `/`**），重新上传。
5. 换了热点/路由器 IP 会变，重新 `ipconfig` 并改这一行。

说明：`medbox-01` 是 `DEVICE_ID`，与契约里的一致；一般不用改。网关地址是局域网 HTTP，不要暴露公网。

## 6. 从 mock 切到真机

> ⚠️ **接真机前必须先把网关的 mock 关掉。** `MOCK_DEVICE=1` 时网关的 mock 循环每 0.5s 也会拉 `/api/device/command` 并覆盖 `/api/device/state`，会和 S3 抢命令、盖掉 S3 上报的状态。两台“设备”同时在线时开盖行为不可预测。

1. **先不接 S3**：开发阶段用 `MOCK_DEVICE=1` 把 App/Web 的 `POST /api/device/open`、开盖状态和 Web 链路跑通。
2. **接 S3 时**：在网关 `.env` 里把 `MOCK_DEVICE=1` 改成 `MOCK_DEVICE=0`（只改本机 `.env`，不要提交），**重启网关**。
   - 检查：`GET /api/device/state` 返回里 `mode` 应为 `device`；此时没有 mock 循环，只有 S3 会轮询命令。
   - 回到 mock 调试只需改回 `MOCK_DEVICE=1` 重启；App 不用改。
3. S3 填好 `config.h`、上传，串口 115200 应看到 `[WIFI] 已连接 ...` 和 `[STATE] 上报成功 lid=closed online=true（heartbeat）`。
4. 用 App/Web 或 PowerShell 触发开盖（把 IP 换成你的）：

```powershell
Invoke-RestMethod "http://192.168.43.10:8000/api/device/state"
Invoke-RestMethod -Method Post -Uri "http://192.168.43.10:8000/api/device/open" `
  -ContentType "application/json" -Body '{"reason":"manual"}'
Invoke-RestMethod "http://192.168.43.10:8000/api/device/state"
```

5. 预期串口日志（时间只是示例）：

```
[2451][I][MEDBOX] [WIFI] 已连接 SSID="myssid" IP=192.168.43.55 RSSI=-58 dBm
[2460][I][MEDBOX] [STATE] 上报成功 lid=closed online=true（heartbeat）
[3001][I][MEDBOX] [POLL] 收到远程开盖命令 id=12
[3003][I][MEDBOX] [LID] 开盖（remote）: 舵机 -> 90°，保持后自动合盖
[3006][I][MEDBOX] [STATE] 上报成功 lid=open online=true（lid opened）
[6007][I][MEDBOX] [LID] 合盖（auto-close）: 舵机 -> 0°
[6009][I][MEDBOX] [STATE] 上报成功 lid=closed online=true（lid closed）
```

6. 按键开盖：按一下 GPIO14 → 同样的 `[LID] 开盖（button）...`；开着时再按 → `[LID] 合盖（button）...`。
7. 关电或拔网线后：`/api/device/state` 的 `online` 由网关按 `last_seen` 判断，S3 重连后 5s 内心跳恢复。

> 注意：真机模式下 S3 合盖是**设备自己**按 `LID_HOLD_MS`（默认 3s）做的，不再依赖网关的 `MOCK_OPEN_SECONDS`。想改保持时间改 `config.h` 的 `LID_HOLD_MS`；设为 0 表示不自动合盖。

## 7. 串口命令（115200）

| 命令 | 作用 |
|---|---|
| `p` | 请求拍照并 POST `/api/vision`（摄像头未就绪会提示忽略） |
| `o` | 开盖（等同收到远程 `open`，会 POST 状态） |
| `c` | 合盖 |
| `s` | 打印当前状态（WiFi/RSSI、盖状态、轮询计数、摄像头、看门狗、引脚） |
| `h` 或 `?` | 帮助 |

日志前缀 `[毫秒][I/W/E][MEDBOX]`。常见错误：`[WIFI] NO_SSID_AVAIL`（5G/SSID 拼错）、`[HTTP] GET ... 失败`（IP、防火墙、网关没启动、不同 WiFi）、`[CAM] esp_camera_init 失败: 0x...`（排线/PSRAM 设置，设备仍可开盖）。

## 8. 摄像头（可选）

- 触发方式（三选一）：
  - 串口发 `p`；
  - 接独立拍照键（`CAMERA_TRIGGER_PIN`，例如 21）；
  - 把 `CAMERA_AUTO_INTERVAL_MS` 设成比如 `30000`（每 30s 自动拍）。**默认 0 = 不自动拍**：`/api/vision` 每次都会调网关的视觉链路，真实 key 下会产生调用次数，别让它悄悄循环。
- 上传格式：`multipart/form-data`，字段名 `file`，文件名 `medbox.jpg`，`Content-Type: image/jpeg`，大小上限 `CAMERA_MAX_UPLOAD_BYTES`（8MB，含 multipart 头）。
- 初始化失败（排线、型号、PSRAM 选项不对）只打日志并每 30s 重试，**主循环不受影响**；`ENABLE_CAMERA 0` 可以彻底不初始化摄像头。
- 帧缓冲放 PSRAM（`fb_count=2`，VGA）；若 `psramFound()` 为 false 自动退到 DRAM + QVGA（正常 N16R8 不会走到）。
- 上传成功后网关返回的识药 JSON 只打印前 200 字符到串口；**S3 不在本地保存结果**。目前还原路径是 App/Web 自己上传照片识药；S3 拍照主要用于验证“摄像头→网关→TokenHub 视觉”这条链（见 §10 限制）。
- 摄像头 LEDC 用 `channel 0`，舵机用 `channel 2`，互不冲突。

## 9. 关键参数（`config.h`）

| 宏 | 默认 | 说明 |
|---|---|---|
| `SERVO_CLOSED_ANGLE` / `SERVO_OPEN_ANGLE` | 0 / 90 | 装好摆臂后先小角度试，再加到 90°；别让舵机顶到结构限位（会堵转发热） |
| `LID_HOLD_MS` | 3000 | 开盖保持多久自动合盖；0=不自动合 |
| `POLL_INTERVAL_MS` | 1500 | 轮询命令间隔（契约建议 1–2s） |
| `HEARTBEAT_INTERVAL_MS` | 5000 | 心跳上报间隔 |
| `WIFI_RETRY_INTERVAL_MS` | 5000 | 断线重连间隔 |
| `HTTP_TIMEOUT_MS` | 2000 | 轮询/状态接口的连接与读取超时（摄像头接口单独用 15s） |
| `BUTTON_DEBOUNCE_MS` | 50 | 按键消抖 |
| `SERVO_LEDC_CHANNEL` | 2 | 避开摄像头 XCLK 的 channel 0 |
| `ENABLE_TASK_WDT` / `WDT_TIMEOUT_S` | 1 / 15 | loop 任务看门狗；摄像头任务不加入 |
| `ENABLE_STATUS_LED` | 1 | 不用板载 RGB 或编译报错时改 0 |
| `ENABLE_CAMERA` | 1 | 不接摄像头改 0 |
| `CAMERA_AUTO_INTERVAL_MS` | 0 | 自动拍照间隔，0=关闭 |
| `CAMERA_UPLOAD_TIMEOUT_MS` | 15000 | `/api/vision` 读取超时（网关要调视觉模型） |

## 10. 待验证项（硬件未到）

已做的验证：在上述 arduino-cli / core 3.3.13 配置下**编译通过**（3 个变体），默认配置占用约 32% Flash、18% RAM。

尚未验证（到货后逐项勾）：

- [ ] 实际烧录、启动、串口日志（CH343 与原生 USB 两口）。
- [ ] WiFi 连接、2.4G 热点兼容、断线 5s 重连、重连后状态补报。
- [ ] 网关 `MOCK_DEVICE=0` 下：App/Web 开盖 → 1.5s 内舵机动作，`/api/device/state` 依次显示 open → closed，`last_seen` 每 5s 更新。
- [ ] **舵机**：GPIO47 上电 PWM 正常（不抖、能到 90°）；摆臂机械角度与 `SERVO_CLOSED_ANGLE/OPEN_ANGLE`、`SERVO_MIN/MAX_PULSE_US` 标定；舵机堵转不会拉垮供电。
- [ ] **按键**：GPIO14 按下接地能触发；消抖（50ms）是否够；再按合盖。
- [ ] **摄像头**：`esp_camera_init` 成功（OV2640/OV3660）；VGA JPEG 大小；`p` 上传在网关 `/api/vision` 返回 200；摄像头 init 失败时开盖/轮询仍正常；LEDC 与舵机通道不冲突。
- [ ] **供电**：独立 5V + 共地后不出现 brownout/反复重启；USB 烧录与舵机同时工作是否稳定。
- [ ] **板载 RGB**：GPIO48 状态灯颜色是否符合预期。
- [ ] **看门狗**：core 3.x 下 TWDT 初始化/重配与喂狗正常，没有误复位（尤其是 HTTP 慢/网关关闭时）。
- [ ] **COM 口与日志**：`USB CDC On Boot=Enabled` 时 CH343 是否能看到日志（本固件已做双路输出，仍以实测为准）。
- [ ] 网关侧真实实现与契约一致（`/api/device/command` 字段、`/api/device/state` 的 lid/online、`/api/vision` 的 `file` 字段与 8MB 限制）。
- [ ] 摄像头排线/型号与 v13 引脚表以实物为准；若舵机与摄像头互相干扰，先确认两者 LEDC 通道和供电。

### 已知限制 / 后续可加

- 舵机是**开环**的：只能按角度开合，没有限位/到位检测；机械上建议预留限位或轻负载。
- 摄像头识药结果只回显在 S3 串口，未回写 App（契约没有设备回传识药结果的端点）；要展示到 App/Web 需要网关另加存储或事件。
- 未接蜂鸣器/触摸/语音播报（可后续用空闲 GPIO；到时同步改 `config.h` 和本文档）。
- 没有 OTA、没有配网页面（WiFi 写在 `config.h`）；没有设备端定时提醒（提醒由网关/App 触发）。
- `jsonGetString/jsonGetLong` 只够解析契约里的简单 JSON；网关若改返回结构（嵌套、转义）需要同步调整。
- 没有做 HTTPS/鉴权：只适用于局域网演示，别把 8000 端口映射到公网。

## 11. 排错速查

| 现象 | 先查 |
|---|---|
| 编译报 `ledcAttachChannel` 未定义 | esp32 core 太老，升级到 3.x（2.x 分支不调用它，但 2.x 没实机验证） |
| 上传失败 / 找不到端口 | 用 CH343 口的 COM 号；按住 BOOT + 点 RST 再上传；换数据线 |
| 串口没有任何输出 | 确认 115200、监视器选对 COM；试 `USB CDC On Boot=Disabled` |
| `NO_SSID_AVAIL` | SSID 拼写、只支持 2.4G、热点未开、手机热点名称改了 |
| WiFi 连上但 HTTP 失败 | `GATEWAY_BASE` IP/端口、网关是否在跑、Windows 防火墙 8000 入站、S3 与电脑是否同一网段 |
| 网关在跑但没有命令 | 网关是否开了 `MOCK_DEVICE=1`（mock 会抢命令）；串口 `s` 看轮询计数 |
| 开盖后状态很快变回 closed | mock 还在跑覆盖状态；或 `LID_HOLD_MS` 太短 |
| 舵机不转/只抖 | 信号线是否 GPIO47、共地、独立 5V、脉宽范围；`SERVO_LEDC_CHANNEL` 是否与摄像头冲突 |
| 一开盖板子重启 | 供电不足（尤其用 USB 5V 带舵机）；换独立 5V + 共地 + 电容 |
| 摄像头 init 失败 | 排线压紧、PSRAM 选 OPI、Partition、摄像头型号/引脚表 |
| 摄像头上传失败 | 网关 `/api/vision` 本身（先用 curl/App 试一张图）、8MB 限制、局域网可达性 |
| 中文日志乱码 | 串口监视器编码 UTF-8；只是显示问题不影响逻辑 |

## 12. 安全与边界

- 固件和仓库里**没有 TokenHub key**；S3 只访问 `GATEWAY_BASE`。
- 不实现诊断、自动配药、自动剂量；识药结果仅作参考，需人工确认（与契约一致）。
- `config.h` 里的 WiFi 密码是你本地的，别提交、别截图外传；`.gitignore` 已忽略它。
- 本固件是演示原型，不是医疗器械。
