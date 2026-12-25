# archive_ble — 蓝牙尝试存档（未从主构建启用）

> 2026-12-25 09:45。用户决定当前演示先用**纯 WiFi 稳定版**；这里完整保留蓝牙/互斥模式尝试，方便以后有余力时继续研究。**本目录不参与当前固件编译。**

## 这里保留了

| 文件 | 说明 |
|---|---|
| `ble_service.c` / `ble_service.h` | NimBLE GATT 服务 `0xFFF0`（0xFFF1 设备信息、0xFFF2 校时、0xFFF3 事件通知）；M1 明文、单连接、只留最近一条事件。 |
| `link_mode.cpp` / `link_mode.hpp` | “WiFi 主 + BLE 后备”的互斥模式：NVS 保存模式，`w`/`b` 重启切换。 |
| `s3_face-ble-mutex-0x4c0220.bin` | 互斥模式版编译产物（曾在板上验证过 WiFi 预览、`t` HTTP 上报、`b` 切 BLE 广播/连接/校时/订阅；**未验证真实人脸→BLE 通知**）。 |
| `sdkconfig.ble-enabled` | 当时启用蓝牙/NimBLE 的 sdkconfig 备份。 |

## 重要实验结论（供以后复用，避免重复踩坑）

1. **WiFi + BLE + 摄像头 + HTTP 预览同时常开：上板失败。** 初次失败：相机 DMA 申请 23040 字节时内部最大连续块仅 8704 字节；把 NimBLE host 动态分配移到 PSRAM 后相机初始化通过，但 `httpd_start` 报 `ESP_ERR_HTTPD_TASK`，随后 LVGL 分配失败并 panic。
2. **BLE-only 临时版可跑**：WiFi/HTTP 关闭时，BLE 广播、连接、MTU 256、0xFFF1 读取、0xFFF2 校时、0xFFF3 订阅/通知（串口 `t` 测试事件）通过；真实人脸→BLE 未单独验收。
3. **互斥版在 WiFi 模式下仍有内部 SRAM 紧张**：由于固件同时链接了 NimBLE，WiFi 模式下出现 `LVGL buffer 分配失败`、串口/自动识别任务创建失败；通过先创建串口任务并降低栈能同时建起，但 HTTP 预览变慢（直接取帧 5.4 秒），且仍不如纯 WiFi 版稳。**因此当前演示回退纯 WiFi，不启用 BLE。**
4. 内存边界：8MB PSRAM 不等于内部 SRAM 足够；`CONFIG_BT_NIMBLE_MEM_ALLOC_MODE_EXTERNAL` 只移动 host 动态分配，控制器/任务栈/静态 BSS 仍在内部；相机帧缓冲在 PSRAM 也不等于相机没有内部 DMA 需求。Flash 分区余量不是内部 RAM 余量。
5. 相关决策与验收清单：`../RADIO_MODE_DECISION.md`；协议：`../BLE_PROTOCOL.md`；实验日志：`../serial-ble-*.log`、`../serial-mode-*.log`、`../idf-monitor-*.log`、`../build-mode-switch*.log`。
6. PC 端调试工具仍在 `../tools/ble_medbox.py`，未删。

## 如果以后要恢复（仅供将来）

1. 把 `ble_service.c/.h`、`link_mode.cpp/.hpp` 放回 `../main/`；
2. 恢复 `../main/app_main.cpp` 和 `checkin_app.cpp` 里的 BLE/模式切换调用 **或直接参考本目录对应源码**（当前主目录已回退纯 WiFi）；
3. 用 `sdkconfig.ble-enabled` 覆盖开启 BLE（或重新启用 `CONFIG_BT_ENABLED`/`CONFIG_BT_NIMBLE_ENABLED`）；CMake 加回 `bt`；
4. 先解决第 3 条的内存紧张问题（降低 WiFi/BLE 缓冲、按需预览、HTTP 连接数/栈、LVGL buffer 等），再按 `RADIO_MODE_DECISION.md` 的验收清单逐项做；
5. 不要把这份存档当成当前演示固件；默认演示和当前 `build/s3_face.bin` 都是纯 WiFi。

## 当前主目录的设置

- BLE 源码已从 `main/` 移出，CMake 不再依赖 `bt`；`sdkconfig` 关闭 `CONFIG_BT_ENABLED`/`CONFIG_BT_NIMBLE_ENABLED`。
- 固件恢复：人脸本地识别 + WiFi STA + `/frame.rgb565` 预览 + `POST /api/device/checkin` + 药盒抓图 `/api/device/medicine_scan`。
- 串口命令：`e/r/d/a/s/i/t/h`；没有 `w`/`b`（纯 WiFi，没有模式切换）。
