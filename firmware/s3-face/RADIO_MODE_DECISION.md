# ESP32-S3 药盒：WiFi / BLE / 摄像头三合一冲突与选择逻辑


> **2026-12-25 10:15 最终决定（优先于下文）**：用户为了今天能用、避免现场风险，**选择回退并只启用纯 WiFi 稳定版**；BLE 不再链接进主固件，也不做模式切换。蓝牙代码、互斥模式源码、sdkconfig 和产物完整存档在 [`archive_ble/`](archive_ble/README.md)，以后有余力再研究。纯 WiFi 基线固件已实板验证：预览正常、串口 `i/t` 正常、重新录入 ID1 后真实人脸 `sim=0.82` → HTTP 200，网关记录 `id=6`（当前 `main/` 另加了外设总集成，尚无串口/外设验收）。下文第 3 节的“互斥逻辑已实现”是当时的实验记录，现已不作为主构建；**那份互斥固件本身也从未烧录**（当时板子未枚举串口），已随 BLE 一起存档。三合一常开仍未解决。

> 更新：2026-12-25 00:45。**结论：不做三合一同时常开；采用“WiFi 为主、BLE 为后备”的分时互斥模式**，通过重启切换，确保同一时刻只初始化一个无线协议栈。
> 这是一张决策知识卡；具体协议细节见 `BLE_PROTOCOL.md`，WiFi/预览细节见 `README.md`。

## 1. 已发生的事实

- 硬件：ESP32-S3-CAM N16R8（512KB 内部 SRAM + 8MB PSRAM）+ OV3660 + 本地人脸识别。
- **WiFi + 摄像头 + HTTP 预览**曾单独实板跑通：预览返回 115200 字节；真实人脸事件 `POST /api/device/checkin` 返回 200（`TAN BOWEN`，sim=0.67）。
- **BLE-only**（关闭 WiFi/HTTP 预览，保留本地人脸 + BLE）实板跑通：PC 扫描 `Medbox-S3`，MTU 256，读 `0xFFF1`，写 `0xFFF2` 校时，订阅 `0xFFF3`，串口 `t` 测试事件通知成功。**真实人脸触发 BLE 通知尚未单独验收。**
- **三合一同时常开失败**：
  - 第一次：[`serial-ble-run.log`](serial-ble-run.log) 摄像头 DMA 申请 23040 字节失败，当时内部最大连续空闲块只有 8704 字节（`esp_camera_init=-1`）。注意：**8.7KB 不是剩余总量，23KB 是请求的 DMA 缓冲区大小**。
  - 把 NimBLE 移到 PSRAM 后：[`serial-ble-psram.log`](serial-ble-psram.log) 摄像头初始化通过，但随后 `httpd_start failed: ESP_ERR_HTTPD_TASK`，LVGL 任务/缓冲分配失败并 panic。
  - 结论：瓶颈是**内部 SRAM 的峰值/碎片与并发任务栈**，不是 8MB PSRAM 的容量不足，也不是 CPU 算力不足。Flash 分区剩余 31% 或 39% **不代表内部 SRAM 有余量**。
  - 内存边界：`CONFIG_BT_NIMBLE_MEM_ALLOC_MODE_EXTERNAL=y` 只把 **NimBLE host 的动态分配**放到 PSRAM；控制器、任务栈、静态 BSS 仍占内部 SRAM。摄像头帧放 PSRAM 也不等于没有内部 DMA 需求（本工程 `CONFIG_CAMERA_PSRAM_DMA` 关闭；具体失败块需调用栈/堆跟踪确认，不能把所有 23KB 都当成不可削减常量）。
  - WiFi 与 BLE 在 ESP32-S3 上**支持**分时共存（共用单根 2.4GHz 射频，吞吐/时延会下降），并非硬件不能同时开；我们选择互斥是为了**避免当前固件的内部 SRAM 峰值**，不是宣称物理上不能共存。互斥模式是一种产品取舍，也不能自动证明三合一内存优化已解决。

## 2. 三选一：选哪种

| 方案 | 能做什么 | 代价 / 当前状态 |
|---|---|---|
| **BLE-only** | 无 WiFi 的近场调试、手机收识别通知、校时 | 没有实时预览、药盒抓图上传、电脑网关/云；协议 M1 无加密/队列/ACK |
| **WiFi 为主、BLE 后备（曾选，已回退）** | 日常 WiFi：本地人脸 + HTTP 预览 + 网关事件；需要近场时切到 BLE：本地人脸 + BLE 通知/校时 | 两种模式**轮流使用**；切换要重启；BLE 模式无预览、无网关 POST。固件编译通过但**从未烧录**，2026-12-25 10:15 已回退为纯 WiFi，源码/产物存档在 `archive_ble/` |
| **三合一同时常开** | 理论上可继续做内存优化后有限共存 | 当前上板失败；需削减 WiFi/HTTP/BLE/摄像头内部内存峰值并做稳定性验证，**不承诺可稳定全开** |

## 3. 已实现的互斥逻辑（2026-12-25 00:41 编译通过；现已随 BLE 存档，不在主构建）

- 新增 [`archive_ble/link_mode.cpp`](archive_ble/link_mode.cpp) / [`link_mode.hpp`](archive_ble/link_mode.hpp)（原 `main/`，已随 BLE 存档）：用 NVS 命名空间 `medbox_link` 的 `mode` 持久化选择，默认 `WiFi`。
- 当时的 `app_main.cpp` 每 boot **只启动一个无线栈**（当前 `main/app_main.cpp` 已是纯 WiFi + 外设总集成，不再有模式分支）：
  - `WiFi`：`checkin_net_start()` + `camera_preview_start()`；**不调用 `ble_service_start()`**；
  - `BLE`：只 `ble_service_start()`；**不启动 WiFi / HTTP 预览**，摄像头与本地人脸仍运行。
- [`main/checkin_app.cpp`](main/checkin_app.cpp)：识别成功只向当前模式上报——WiFi 走 `POST /api/device/checkin`，BLE 走 GATT `0xFFF3`，不会两条同时发。
- 串口命令（115200）：
  - `w`：保存 WiFi 模式 → 重启 → WiFi STA + HTTP 预览 + HTTP 上报；
  - `b`：保存 BLE 模式 → 重启 → NimBLE 广播 + 通知；
  - `i`：显示当前模式及对应网络/BLE 状态；
  - `t`：向当前模式发测试事件（只用于联调，不是真实人脸）；`e/r/d/a/s/h` 保留。
- 切换用**重启**而不是运行时 deinit：重启能彻底回收旧协议栈内部内存，避免 WiFi/BLE 半释放后碎片叠加；代价是切换瞬间重启（约数秒），但不产生并行峰值。
- 删除了 `S3_BLE_ONLY_TEST` 编译开关；一份二进制同时包含两套模式，由 NVS/串口决定。
- 构建：`build-mode-switch-final.log`，`build/s3_face.bin` 大小 `0x4c0140`（app 分区剩 31%），编译通过。`idf.py size`：静态 DIRAM 使用 270227 B（79.07%），静态剩余 71533 B；这只是链接后的静态占用，**不是运行时内部 SRAM 可用量**（`size-mode-switch.log`）。
- **当时未烧录验证**：构建时（以及 01:34 复查）板子未枚举到 USB 串口；板上最后已知固件是旧的 BLE-only 临时版。该固件最终未烧录、已存档，不能把编译通过写成上板通过。且 01:34 电脑已连回家庭 5G WiFi、不是手机热点；测试 WiFi 模式前需重新让电脑连 2.4G 手机热点，核对电脑 IP 与 `checkin_net.cpp` 的网关 URL、网关 `.env` 的 `BOARD_URL` 一致。

## 4. 目标状态机与验收（互斥方案存档记录，已不执行）

```
上电 → 读 NVS 模式（默认 WiFi）
  WiFi 模式：本地人脸 + WiFi STA + HTTP 预览 + 人脸事件 HTTP 上报；BLE 关闭
  BLE 模式：本地人脸 + NimBLE 广播/通知/校时；WiFi 与 HTTP 关闭
串口 w / b → 写 NVS → 重启 → 另一种模式
```

未来可加：屏/按键/手机选择模式；WiFi 配网用 BLE；BLE 模式下定时/手动切回 WiFi。

验收清单（**随互斥方案一起作废，仅留作历史记录；当前交付是纯 WiFi 基线**）：
- [ ] 烧录新固件，默认 WiFi：串口看到 `LINK_MODE: active=WiFi`；预览 `/frame.rgb565` 返回 200 且 115200 字节；真实人脸 `POST /api/device/checkin` 200。
- [ ] 串口 `b`：重启日志 `active=BLE`；PC 扫描 `Medbox-S3`、读 `0xFFF1`、写 `0xFFF2`、订阅 `0xFFF3` 收到通知；**由真实人脸命中触发**，不是只用 `t`。
- [ ] 串口 `w`：重启回 `active=WiFi`，预览与 HTTP 上报恢复；`/spiflash/face.db` 不变。
- [ ] 30 分钟稳定性：无 panic/WDT/重启；记录 `heap_caps_get_free_size(MALLOC_CAP_INTERNAL)` 与最大连续块（基线待实测后确定）。
- [ ] 只在需要时再研究三合一常开；未通过上述验收前，不宣称三合一可行。

## 5. 当时的选择建议（已过时）

- 当时的建议是“人在附近用蓝牙、平时用 WiFi 预览/网关”选 WiFi 主 + BLE 后备（重启切换）；**2026-12-25 10:15 已改为纯 WiFi，BLE 存档，不再按这条执行**。
- 如果硬需求是“手机贴近时一边实时预览/抓药盒，一边 BLE 常驻”：那就是单独的内存优化项目；先降低 WiFi 缓冲、HTTP 连接数/栈、预览频率，并只保留低占空比 BLE 单连接，再谈稳定性。
- BLE 仅适合小事件/校时/配网；不适合传实时画面或药品图片。

## 6. 验收记录（2026-12-25 01:50，离线部分；互斥方案存档）

- **固件编译**：`build-mode-switch-final.log` 编译通过；`esptool.py image_info`：`Checksum: valid`、`Validation Hash: valid`。最新 `build/s3_face.bin` 约 4.98MB，app 分区余 31%；`idf.py size` 记录了静态 DIRAM 使用量和余量（不是运行时空闲）。
- **静态隔离**：代码搜索确认 `checkin_net_start / camera_preview_start` 只在 WiFi 分支，`ble_service_start` 只在 BLE 分支；人脸回调和 `t` 命令只走当前模式；源码/编译命令中已无 `S3_BLE_ONLY_TEST`。
- **独立只读审查（mode-review）**：未发现静态可证的必现阻断；确认 NVS `w`/`b` 的保存→commit→close→重启顺序正确，失败不重启；确认串口单任务调用、无并发重入。审查提到的 `s_conn_handle` 初值问题，当前 `ble_service.c:28` 已确认为 `BLE_HS_CONN_HANDLE_NONE`；NVS 读取/缺键日志已细化（`link_mode.cpp`）。
- **网关回归**：`.venv\Scripts\python.exe -m pytest -q` → **135 passed**（**当时**的数字；2026-12-25 下午已增至 **186 passed**）。修了一个测试本身的跨午夜问题：`tests/test_v02_features.py` 的调度用例原来写死 `2026-12-24`，而 `dashboard.due_reminders` 只查本机今天，过了午夜就误报；改为使用今天的日期后通过。**这不是固件代码修复。**
- **仍未验证（不能写成通过）**：
  - 板子未枚举到 USB 串口，未烧录本次互斥固件；板上最后已知是旧 BLE-only 临时固件。
  - 无默认 WiFi 模式启动日志、无 `/frame.rgb565` 现场 200、无真实人脸 HTTP 200 的新一次记录。
  - 无 `b`/`w` 重启切换实板日志；无真实人脸→BLE `0xFFF3` 通知（旧 BLE-only 只验过串口 `t`）。
  - 无两模式各 30 分钟稳定性/内部堆最低值/最大连续块数据；无掉电恰好发生在 NVS 写入瞬间的测试。
  - 三合一同时常开仍未解决；本方案以“二选一”为边界。

## 7. 后续硬件接入顺序（固件已实现、未上板；先记入知识库）

> 用户已确认后续要做：ST7789 屏幕交互、三个舵机、麦克风 + 功放喇叭、AI 问答。**这些固件模块已在 2026-12-25 实现并整包编译通过（`0x494d70`，app 余 33%），但都还没上板验证，不能算已验证；不要拿未验证硬件掩盖当前基础固件的验收。** 专用屏幕 UI（`screen_ui`）仍规划中。

1. **先守住纯 WiFi 基线**（已上板验收：预览 200、真实人脸 HTTP 200）；互斥固件已存档、不再验收，也不要在演示里开 BLE。
2. **屏幕**：屏已到货（YY-TFT154-SPI-8P / ST7789 / 8pin / RES→3V3）；固件里已有 BSP 显示链路（LVGL 标签 + 摄像头帧），先上电确认能出画面/文字（GPIO21/47/43/44/48，注意右边 CH343 与屏幕 GPIO43/44 冲突，只用左边 USB），确认不抢内部 SRAM、不触发 panic；再做触摸/按钮/页面状态（`screen_ui` 规划中）。屏幕显示还未实测。
3. **音频**：固件已有 `voice_assistant`（I2S 全双工 16k/16bit/mono）和 `POST /api/device/voice_ask`（ASR→chat→PCM TTS，返回 16k/16bit/mono s16le 的 `.pcm`），先单独验录音回放和功放出声，再验端到端。AI 问答依赖网络/网关；BLE 后备模式不承担音频/AI 数据。注意这些会再增加内部 SRAM/任务负载，不能与摄像头/网络并发峰值一起假设无影响。
4. **三个舵机**：固件已实现三路独立（左=GPIO2、中=GPIO45、右=GPIO38，LEDC timer2 ch3/4/5，开 90°/关 0°），先单路空载验证方向/端点，确认独立 5V 供电、共地、限流/保护，再装舵臂。舵机不要从板子 3.3V 取电；与屏幕/音频的引脚、电源预算逐项核对。
5. **最终组合**：每加一件硬件都重复“编译→烧录→基本功能→30 分钟稳定性”，记录内部 SRAM 余量和最大连续块；不通过的模块不进入最终演示。

一句话：**先守住纯 WiFi 基线，再按“屏→音频→AI→舵机”单件加、单件验；BLE 与三合一常开都已存档，不是当前目标，也不宣称已解决。**
