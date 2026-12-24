# ESP32-S3 药盒：WiFi / BLE / 摄像头三合一冲突与选择逻辑

> 更新：2026-12-25 00:45。**结论：不做三合一同时常开；采用“WiFi 为主、BLE 为后备”的分时互斥模式**，通过重启切换，确保同一时刻只初始化一个无线协议栈。
> 这是一张决策知识卡；具体协议细节见 `BLE_PROTOCOL.md`，WiFi/预览细节见 `README.md`。

## 1. 已发生的事实

- 硬件：ESP32-S3-CAM N16R8（512KB 内部 SRAM + 8MB PSRAM）+ OV3660 + 本地人脸识别。
- **WiFi + 摄像头 + HTTP 预览**曾单独实板跑通：预览返回 115200 字节；真实人脸事件 `POST /api/device/checkin` 返回 200（`DEMO USER 1`，sim=0.67）。
- **BLE-only**（关闭 WiFi/HTTP 预览，保留本地人脸 + BLE）实板跑通：PC 扫描 `Medbox-S3`，MTU 256，读 `0xFFF1`，写 `0xFFF2` 校时，订阅 `0xFFF3`，串口 `t` 测试事件通知成功。**真实人脸触发 BLE 通知尚未单独验收。**
- **三合一同时常开失败**：
  - 第一次：`serial-ble-run.log`（本地开发日志，未入库） 摄像头 DMA 申请 23040 字节失败，当时内部最大连续空闲块只有 8704 字节（`esp_camera_init=-1`）。注意：**8.7KB 不是剩余总量，23KB 是请求的 DMA 缓冲区大小**。
  - 把 NimBLE 移到 PSRAM 后：`serial-ble-psram.log`（本地开发日志，未入库） 摄像头初始化通过，但随后 `httpd_start failed: ESP_ERR_HTTPD_TASK`，LVGL 任务/缓冲分配失败并 panic。
  - 结论：瓶颈是**内部 SRAM 的峰值/碎片与并发任务栈**，不是 8MB PSRAM 的容量不足，也不是 CPU 算力不足。Flash 分区剩余 31% 或 39% **不代表内部 SRAM 有余量**。
  - 内存边界：`CONFIG_BT_NIMBLE_MEM_ALLOC_MODE_EXTERNAL=y` 只把 **NimBLE host 的动态分配**放到 PSRAM；控制器、任务栈、静态 BSS 仍占内部 SRAM。摄像头帧放 PSRAM 也不等于没有内部 DMA 需求（本工程 `CONFIG_CAMERA_PSRAM_DMA` 关闭；具体失败块需调用栈/堆跟踪确认，不能把所有 23KB 都当成不可削减常量）。
  - WiFi 与 BLE 在 ESP32-S3 上**支持**分时共存（共用单根 2.4GHz 射频，吞吐/时延会下降），并非硬件不能同时开；我们选择互斥是为了**避免当前固件的内部 SRAM 峰值**，不是宣称物理上不能共存。互斥模式是一种产品取舍，也不能自动证明三合一内存优化已解决。

## 2. 三选一：选哪种

| 方案 | 能做什么 | 代价 / 当前状态 |
|---|---|---|
| **BLE-only** | 无 WiFi 的近场调试、手机收识别通知、校时 | 没有实时预览、药盒抓图上传、电脑网关/云；协议 M1 无加密/队列/ACK |
| **WiFi 为主、BLE 后备（已选，新固件已编译）** | 日常 WiFi：本地人脸 + HTTP 预览 + 网关事件；需要近场时切到 BLE：本地人脸 + BLE 通知/校时 | 两种模式**轮流使用**；切换要重启；BLE 模式无预览、无网关 POST。新固件未实测 |
| **三合一同时常开** | 理论上可继续做内存优化后有限共存 | 当前上板失败；需削减 WiFi/HTTP/BLE/摄像头内部内存峰值并做稳定性验证，**不承诺可稳定全开** |

## 3. 已实现的互斥逻辑（2026-12-25 00:41 编译通过）

- 新增 [`main/link_mode.cpp`](main/link_mode.cpp) / [`link_mode.hpp`](main/link_mode.hpp)：用 NVS 命名空间 `medbox_link` 的 `mode` 持久化选择，默认 `WiFi`。
- [`main/app_main.cpp`](main/app_main.cpp) 每 boot **只启动一个无线栈**：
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
- 构建：`build-mode-switch.log`，`build/s3_face.bin` 大小 `0x4bffd0`（app 分区剩 31%），编译通过。`idf.py size`：静态 DIRAM 使用 270227 B（79.07%），静态剩余 71533 B；这只是链接后的静态占用，**不是运行时内部 SRAM 可用量**（`size-mode-switch.log`）。
- **当前未烧录验证**：构建时（以及 01:34 复查）板子未枚举到 USB 串口；板上最后已知固件是旧的 BLE-only 临时版。新固件必须烧录后再验收，不能把编译通过写成上板通过。且 01:34 电脑已连回家庭 5G WiFi、不是手机热点；测试 WiFi 模式前需重新让电脑连 2.4G 手机热点，核对电脑 IP 与 `checkin_net.cpp` 的网关 URL、网关 `.env` 的 `BOARD_URL` 一致。

## 4. 目标状态机与验收

```
上电 → 读 NVS 模式（默认 WiFi）
  WiFi 模式：本地人脸 + WiFi STA + HTTP 预览 + 人脸事件 HTTP 上报；BLE 关闭
  BLE 模式：本地人脸 + NimBLE 广播/通知/校时；WiFi 与 HTTP 关闭
串口 w / b → 写 NVS → 重启 → 另一种模式
```

未来可加：屏/按键/手机选择模式；WiFi 配网用 BLE；BLE 模式下定时/手动切回 WiFi。

验收清单（尚未完成）：
- [ ] 烧录新固件，默认 WiFi：串口看到 `LINK_MODE: active=WiFi`；预览 `/frame.rgb565` 返回 200 且 115200 字节；真实人脸 `POST /api/device/checkin` 200。
- [ ] 串口 `b`：重启日志 `active=BLE`；PC 扫描 `Medbox-S3`、读 `0xFFF1`、写 `0xFFF2`、订阅 `0xFFF3` 收到通知；**由真实人脸命中触发**，不是只用 `t`。
- [ ] 串口 `w`：重启回 `active=WiFi`，预览与 HTTP 上报恢复；`/spiflash/face.db` 不变。
- [ ] 30 分钟稳定性：无 panic/WDT/重启；记录 `heap_caps_get_free_size(MALLOC_CAP_INTERNAL)` 与最大连续块（基线待实测后确定）。
- [ ] 只在需要时再研究三合一常开；未通过上述验收前，不宣称三合一可行。

## 5. 你可以怎么选

- 只是想“人在附近用蓝牙、平时用 WiFi 预览/网关”：**选现在的 WiFi 主 + BLE 后备（重启切换）**，不要追求同时常开。
- 如果硬需求是“手机贴近时一边实时预览/抓药盒，一边 BLE 常驻”：那就是单独的内存优化项目；先降低 WiFi 缓冲、HTTP 连接数/栈、预览频率，并只保留低占空比 BLE 单连接，再谈稳定性。
- BLE 仅适合小事件/校时/配网；不适合传实时画面或药品图片。
