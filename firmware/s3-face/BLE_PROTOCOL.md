# Medbox-S3 BLE GATT 协议（M1 开发调试版）


> **2026-12-25 10:15 归档状态**：用户已选择回退**纯 WiFi**；BLE 源码/固件/sdkconfig 存档在 [`archive_ble/`](archive_ble/README.md)，当前主固件不启用 BLE，也没有 `b/w` 串口命令。以下协议与实测记录仅保留供以后研究，不代表当前固件功能。

> 适用工程：`s3-face/`（ESP32-S3-CAM N16R8，OV3660 + ST7789）。  
> 文档日期：2026-12-24。本文档面向手机（Flutter）和 PC（Python Bleak）调试人员。  
> **安全声明：M1 仅用于开发调试，不是量产安全方案。** 请先读第 6 节。
>
> **2026-12-25 00:45 状态（分时互斥固件已编译、从未烧录，现已存档）**：三合一同时常开因内部 SRAM 不足启动失败，已放弃；当时的互斥固件每次启动只开一种无线栈——**默认 WiFi 模式**（本地人脸 + WiFi STA + HTTP 预览/上报，BLE 关闭），串口 `b` 持久化后重启进入 **BLE 后备模式**（本地人脸 + NimBLE，WiFi/HTTP 关闭），串口 `w` 切回 WiFi。**该固件最终没有烧录（板子未枚举串口），10:15 已回退纯 WiFi，源码/产物在 `archive_ble/`**；实现与未完成的验收见 [`RADIO_MODE_DECISION.md`](RADIO_MODE_DECISION.md)。  
> **历史实测（2026-12-25 00:30 BLE-only 临时固件）**：PC 扫描到 `Medbox-S3` → 连接 MTU 256 → 读 `0xFFF1` → 写 `0xFFF2` 校时 → 订阅 `0xFFF3` → **串口 `t`** 触发通知成功（`{"t":"face_checkin","event_id":1,...}`）。真实人脸触发 BLE 通知尚未单独复测；**互斥固件的 BLE 模式从未烧录，已随 BLE 存档**。

## 1. 范围与实现状态

- 设备（ESP32-S3）是 **Peripheral（GATT Server）**；手机 App / PC 是 **Central（GATT Client）**。
- 广播名称：`Medbox-S3`。GATT 服务：`0xFFF0`。M1 只定义 3 条特征：Device Info、Time Sync、Event Log。
- M1 约定行为（本协议要求固件提供的目标行为）：
  - `0xFFF1` 可读，返回设备信息 JSON。
  - `0xFFF2` 可写，设备收到 Unix 秒后调用 `settimeofday` 并写日志。
  - `0xFFF3` 可读、可通知（NOTIFY）；设备每次完成一次已录入人脸的身份识别就更新“最近一条”事件，并通知当前订阅者；未订阅时可用 READ 取最近一条。
- **M1 明确没有**：事件队列/补发、ACK/送达确认、计划/日程同步、加密配对/绑定、应用层权限；这些是 **M2 TODO**，不要按已实现来调用或测试。

### 1.1 M1 行为 vs TODO

| 项目 | M1 约定 | 状态 / 说明 |
|---|---|---|
| 广播名 `Medbox-S3` | 可被 Central 扫描发现 | 已实现；BLE-only 实测可扫描 |
| `0xFFF1` Device Info | READ，UTF-8 JSON | 已实现；BLE-only 实测可读 |
| `0xFFF2` Time Sync | WRITE，UTF-8 十进制 Unix 秒（可带 `TIME ` 前缀） | 已实现；BLE-only 实测写入/校时 |
| `0xFFF3` Event Log | READ + NOTIFY，UTF-8 JSON 单行 | 已实现；**只保存最近一条**；BLE-only 实测串口 `t` 通知 |
| 人脸识别触发 | 命中已录入人脸 → 1 条事件 + 通知 | 代码已接入；**真实人脸→BLE 通知待实测**；只留最后一条 |
| 事件队列 / 断线补发 | 无 | **TODO（M2）** |
| ACK / 重传 / 去重 | 无 | **TODO（M2）** |
| 计划（schedule）同步 | 无 | **TODO（M2）**；M1 没有计划特征或命令 |
| NimBLE LE Secure Connections、绑定、写入/读取权限 | 无，裸露 GATT | **TODO（M2）**；M1 不加密、不配对、不绑定 |

> **仓库现状（2026-12-25 10:15 起）**：BLE 已整体移到 [`archive_ble/`](archive_ble/README.md)——`ble_service.c/.h`、`link_mode.cpp/.h`、启用 NimBLE 的 `sdkconfig.ble-enabled` 和互斥固件产物都在那里；**`main/` 里没有 BLE/模式切换源码，`main/CMakeLists.txt` 也不链接 `bt`，串口没有 `b`/`w` 命令**。当前主固件是纯 WiFi（本地人脸 + HTTP 预览/上报），`sdkconfig` 中 `CONFIG_BT_ENABLED`/`CONFIG_BT_NIMBLE_ENABLED` 均关闭。互斥固件（`build-mode-switch.log`，0x4bffd0）**从未烧录/实板验证**；不要把它和旧的 `S3_BLE_ONLY_TEST` 临时版或失败的三合一组合混淆。

## 2. 角色与 UUID

Bluetooth Base UUID：`0000xxxx-0000-1000-8000-00805f9b34fb`。下表同时列出 16-bit 简写和完整 128-bit UUID，代码里建议统一用完整写法避免歧义。

| 用途 | 16-bit | 完整 128-bit UUID | GATT 属性 | 值编码 | 方向 |
|---|---|---|---|---|---|
| Medbox 服务 | `0xFFF0` | `0000fff0-0000-1000-8000-00805f9b34fb` | Primary Service | — | Server → Client |
| Device Info | `0xFFF1` | `0000fff1-0000-1000-8000-00805f9b34fb` | READ | UTF-8 JSON | Server → Client（读） |
| Time Sync | `0xFFF2` | `0000fff2-0000-1000-8000-00805f9b34fb` | WRITE | UTF-8 ASCII 十进制秒 | Client → Server（写） |
| Event Log | `0xFFF3` | `0000fff3-0000-1000-8000-00805f9b34fb` | READ + NOTIFY | UTF-8 JSON 单行 | Server → Client（读/通知） |

补充：

- 三条特征都挂在 `0xFFF0` 服务下；M1 没有其他自定义服务/特征，也没有自定义命令 ID。固件还注册标准 GAP/GATT 服务（`0x1800`/`0x1801`），手机发现它们时不要当业务服务。
- **ATT MTU 要求**：事件 JSON 约 110–130 字节；客户端连接后应请求/接受 **MTU ≥ 128**（推荐 256；Android 调 `requestMtu(256)`，iOS 通常自动协商）。固件连接后也会主动发起 MTU 交换；若 `MTU - 3 < 事件长度`，固件不会发送截断通知，只保留事件供 READ 并在串口告警。
- NOTIFY 依赖标准 CCCD（`0x2902`）订阅；客户端用 `start_notify` 或平台等价的“开启通知”完成，无需手工拼 CCCD 字节。
- 约定 `0xFFF2` 是带响应的 WRITE（Write Request）。PC 脚本使用 `response=True`；若固件只声明无响应写（WRITE_NR），写会失败，需双方对齐。`0xFFF1`/`0xFFF3` 不应被写入，`0xFFF2` 不应被读取或通知。
- 广播包是否包含 `0xFFF0` 服务 UUID 未约定；扫描时请 **按名称 `Medbox-S3` 发现**，不要只依赖服务 UUID 过滤。

## 3. 特征格式

### 3.1 `0xFFF1` Device Info（READ）

UTF-8 JSON 对象，典型值（约 114 字节）：

```json
{"device_id":"medbox-01","name":"Medbox-S3","fw":"0.3.0-ble","features":["face","ble","time_sync","event_notify"]}
```

| 字段 | 类型 | 含义 |
|---|---|---|
| `device_id` | string | 设备 ID，样例 `medbox-01` |
| `name` | string | 设备/广播名，`Medbox-S3` |
| `fw` | string | 固件版本标识，样例 `0.3.0-ble` |
| `features` | string[] | 能力标签列表，样例含 `face`、`ble`、`time_sync`、`event_notify` |

- 值应为纯 UTF-8 JSON，不含 BOM、末尾 NUL 或额外字节；以 JSON 解析而非字符串切片，**不要依赖键顺序或空白**。
- `features` 表示能力标签集合；客户端遇到不认识的标签应忽略，不要认为每个标签都对应一个可调用命令。`ble`/`time_sync`/`event_notify` 只是能力声明，不是 M2 功能的替代。
- READ 只读；读取结果异常时按第 5 节排查，不要继续把校时/事件写入未知设备。

### 3.2 `0xFFF2` Time Sync（WRITE）

值是一段 UTF-8/ASCII 文本，不是 JSON、不带引号、不带换行：

- 基本格式：`<十进制 Unix epoch 秒>`，例如 `1790000000`（10 字节）。
- 可选的 `TIME ` 前缀：`TIME `（大写 `TIME` + 一个空格）+ Unix 秒，例如 `TIME 1790000000`（15 字节）。
- 一次 WRITE 只写一个时间值；不要发 JSON、额外空格/换行、十六进制、毫秒或带小数的秒。`1790000000` 只是样例，App 必须写 **当前** 的 Unix epoch 秒（UTC 起算，与时区无关）。

设备收到后应调用 `settimeofday` 并记录日志（例如串口日志，具体格式不属 BLE 协议）。注意：

- 协议层没有独立的应用层校时结果通知或错误码，以设备串口日志和之后事件的 `ts` 是否合理为准。**当前固件实现**：`0xFFF2` 为带响应 WRITE；文本解析失败、epoch ≤ 0 或 `settimeofday` 失败会返回 ATT 错误，写成功表示本次 `settimeofday` 返回 0（其他实现不一定如此）。
- 客户端应在订阅事件/产生事件之前校时；手机或 PC 自身时钟必须准确。
- 校时后的设备时钟是否跨重启保持未约定（无 RTC 说明）；重连后可按需再次校时。M1 不支持时区设置。
- PC 脚本 `time` 子命令发送纯数字格式（不带 `TIME ` 前缀），两种格式按上述约定都应被固件接受。

### 3.3 `0xFFF3` Event Log（READ + NOTIFY）

UTF-8 JSON 对象，**单行**（约 91 字节）：

```json
{"t":"face_checkin","event_id":1,"ts":1790000000,"face_id":1,"name":"TAN BOWEN","sim":0.60}
```

| 字段 | 类型 | 含义 |
|---|---|---|
| `t` | string | 事件类型，M1 为 `"face_checkin"` |
| `event_id` | integer | 事件序号，样例 `1`；重启/溢出后是否归零未约定，不能当跨重启唯一 ID |
| `ts` | integer | 设备生成事件时的 Unix epoch 秒（来自设备时钟；未校时可能不准，不是手机接收时间） |
| `face_id` | integer | 已录入人脸的 ID，样例 `1`；当前固件支持 ID 1–5 |
| `name` | string | 姓名标签，样例 `TAN BOWEN`；当前固件为 ASCII/拼音固定映射，显示不要假定一定是英文 |
| `sim` | number | 人脸相似度，JSON 数字，样例 `0.60`；可能是 `0.6` 等等价格式，不是字符串或百分比 |

语义与边界：

- **触发**：设备完成一次命中已录入人脸的识别 → 更新事件槽并给当前订阅者发一次 NOTIFY。未识别的 `UNKNOWN` 人脸不产生 `face_checkin` 事件（当前固件只上报已识别结果）；具体以固件实现为准。
- **只留最近一条**：新事件覆盖旧事件，M1 没有历史记录。`event_id` 可能跳号；客户端不能假设连续，也不能从 `event_id` 取出旧事件。
- **NOTIFY**：只发给已经成功订阅（CCCD 已开启）且仍在线的连接。订阅之前发生的事件不会补发通知；断线期间事件不会补发；连接后 READ 只能拿最近一条，无法判断中间丢了多少条。
- **READ**：返回当前最近一条事件（不要求已订阅）。M1 未约定“设备启动后还没有任何事件”时 READ 的结果（空值/旧值/错误均有可能）；客户端应容错，不要把空或解析失败当作事件，也不要将其视为清空操作。READ 不会清除事件，也没有 ACK。
- **当前固件实现补充**：尚无事件时 READ 返回 `{"t":"none"}`（不是 `face_checkin`，没有其他字段），客户端应先校验 `t == "face_checkin"` 及所需字段；事件 `event_id` 从 1 开始、掉电/重启归零；`UNKNOWN` 不产生事件。
- **无 ACK/重传**：收到 NOTIFY 不需要、也无法回 ACK；固件不会因手机没收到而重发。M1 不保证“每次识别都送达手机”，只保证“每次识别尝试通知当前订阅者并保留最新一条”。
- **编码**：UTF-8 JSON、无 BOM/NUL/末尾换行；字符串内部按 JSON 标准转义。样例 `0.60` 是数字，解析后是浮点数 `0.6`；不要按原文字符串比较。未知的新字段应忽略以便前向兼容。

## 4. 连接、订阅与示例流程

### 4.1 推荐顺序

1. 打开发送端蓝牙，确认 `Medbox-S3` 已上电并正在广播；同一时间只让一台 Central 连接（多 Central 行为未约定）。
2. 扫描并选择名称为 `Medbox-S3` 的设备，记录系统给的地址/标识；不要写死 MAC。
3. 连接，发现服务 `0xFFF0` 及特征 `0xFFF1/2/3`，核对属性为 READ / WRITE / READ+NOTIFY。
4. 请求/确认 ATT MTU ≥ 128（推荐 256）；协议栈会给出最终 MTU，固件连接后也会主动发起交换。
5. 读 `0xFFF1`，解析 JSON，确认 `name`/`device_id`/`features` 符合预期。
6. （推荐）写 `0xFFF2` 当前 Unix 秒，等待 GATT 写完成；确认设备日志或后续事件 `ts` 合理。
7. 对 `0xFFF3` 开启通知（CCCD 订阅）。**当前固件只在已订阅时发 NOTIFY**；开启成功只代表订阅成功，不代表应用层已就绪或有 ACK。
8. 让已录入者面对摄像头完成一次识别（例如等自动识别，或按固件说明用串口 `r` 手动触发一次）。NOTIFY 到达后按 UTF-8 解 JSON、校验后展示。
9. 断开时取消订阅/断开连接；下次连接从第 2 步重来，通知订阅不会跨连接保留。

### 4.2 示例流程（扫描 → 连接 → 读信息 → 校时 → 订阅 → 通知 → 断线重连）

```text
1) 扫描         收到广播：name=Medbox-S3，地址=<系统分配的标识>
2) 连接/发现    service=0xFFF0；0xFFF1(READ)，0xFFF2(WRITE)，0xFFF3(READ,NOTIFY)
2b) MTU 协商    推荐 ≥128（固件首选 256 并会主动发起交换；最终看 MTU 事件/系统值）
3) 读 0xFFF1    {"device_id":"medbox-01","name":"Medbox-S3","fw":"0.3.0-ble",
                 "features":["face","ble","time_sync","event_notify"]}
4) 写 0xFFF2    "1790000000"（等价可选格式："TIME 1790000000"）→ GATT 写成功
5) 订阅 0xFFF3  start_notify / 开启通知成功（CCCD 写入完成）
6) 人脸识别     通知：{"t":"face_checkin","event_id":1,"ts":1790000000,
                 "face_id":1,"name":"TAN BOWEN","sim":0.60}
7) 断线         订阅失效；若期间有 2 条新事件，设备只保留最新 1 条
8) 重连         重新扫描→连接→读 0xFFF1→读 0xFFF3（仅最新一条）→重新订阅 0xFFF3
```

说明：

- 第 3 步实际值是单行 JSON，上例仅为排版换行；手机/PC 应能解析单行原始字节。
- 第 4 步的 `1790000000` 是协议文档的样例值，不是当前时间；真实运行时写入当前 Unix 秒。
- 第 6 步每次已录入人脸识别都会产生事件；M1 事件槽只有一个，若识别过快，手机可能只看到最后一条通知/只读到最新一条。
- 第 8 步重连后旧订阅已失效，必须重新开启通知；READ 返回的可能是断线前已经读过的同一条事件，应结合 `event_id`/`ts` 和连接会话去重，不能仅因 READ 到就当作新事件。M1 不会补发断线期间错过的通知。

### 4.3 Flutter / PC 实现要点

- 用完整 128-bit UUID；读写前先发现服务/特征；读/通知的字节按 UTF-8 解码，写时间按 ASCII/UTF-8 发送纯数字字节。
- **注意 ATT MTU**：示例 Device Info 约 114 字节、Event 约 91 字节，而默认 ATT MTU 23 时通知负载最多 20 字节。Android 端建议主动请求较大 MTU（例如 247，或至少能容纳 114+3 字节），再读/订阅；iOS/Windows 通常自动协商，但仍需确认收到的是完整 JSON 而非截断数据。
- 写 `0xFFF2` 使用带响应写；异步 GATT 操作串行化（等上一条读/写/订阅完成再发下一条），避免 GATT busy。
- 断开/重连时清空“已订阅”状态并重新订阅；不要假设系统会保留旧订阅或固件会补发。
- 展示 `ts` 时由客户端转换为本地时区；判断事件新旧优先看本次连接中收到的顺序和 `ts`/`event_id`，并保留“READ 可能是旧事件”的意识。

## 5. 错误与兼容性注意

| 现象 | 可能原因 / 说明 | 建议处理 |
|---|---|---|
| 扫描不到 `Medbox-S3` | 未上电/未广播；已被其他手机或 PC 连接；扫描超时太短；蓝牙适配器/虚拟机问题；名称出现在扫描响应中 | 断开其他 Central、重启设备、加长扫描超时（PC 脚本 `--scan-timeout 15`）；用 `scan --all` 看是否收到广播；确认固件已实现 BLE |
| 连接失败或服务为空 | 地址过期/错误；板子里是未启用 BLE 的旧固件；旁边有同名冒充设备 | 重新扫描后连接，核对 `0xFFF1` 内容；确认烧录的是包含 `ble_service.c` 的固件（联调前先实测） |
| 读 `0xFFF1` 失败或不是 JSON | 读属性未实现；MTU 导致截断；固件未初始化完成 | 打印原始字节/十六进制和长度；确认约 114 字节完整；检查固件串口日志 |
| 写 `0xFFF2` 被拒绝 | 固件声明的是 WRITE_NR 而非带响应 WRITE；写了换行/JSON/毫秒；权限/配对状态异常 | 发送纯 ASCII 十进制秒；确认 `response=True` 与固件属性一致；检查串口日志 |
| 写 `0xFFF2` 成功但 `ts` 仍不对 | 手机/PC 自身时钟不准；事件发生在校时之前；设备重启后时钟未再次同步；其他实现可能写成功但 `settimeofday` 失败 | 先校时再触发事件；看设备串口日志；重新校时并对比 `ts` 与本机时间 |
| 已订阅但收不到通知 | 未真正启用通知（CCCD 未写）；人脸未录入或未触发识别；断线；固件事件未接到 BLE | 检查订阅调用返回；看固件串口识别日志；READ `0xFFF3` 看最近事件是否更新；重连后重新订阅 |
| 通知解析失败/被截断 | ATT MTU 不足；把多条数据当一次；固件发送不完整 JSON | 协商更大的 ATT MTU；先记录原始字节长度找固件联调；不要展示截断 JSON |
| READ 结果为空/旧值/报错 | 尚无事件（当前固件返回 `{"t":"none"}`）；旧固件可能为空/报错；事件槽已被更新 | 校验 `t` 与必需字段，按第 3.3 节容错；以 NOTIFY 流为主，READ 仅作补读最近一条，不做历史恢复 |
| 重复收到/读到同一事件 | 重连后 READ 到断线前事件；`event_id` 重启归零；同一事件被重复展示 | 用连接会话 + `event_id`/`ts` 去重；不要假设 `event_id` 全局唯一或连续 |
| 校时前缀不生效 | 固件未实现可选前缀或只接受精确 `TIME ` | M1 约定应接受 `TIME `（大写+空格）；联调失败时 PC 脚本用纯数字格式先验证 |
| 地址在不同平台不一致 | Windows/Android 常见 MAC 形式，iOS/macOS 使用系统 UUID 标识 | 使用扫描返回的标识或 `--address` 传入系统可见标识；不要硬编码 MAC |

其他兼容性提醒：

- 不要依赖广播包含服务 UUID；按名称扫描最稳妥。名称相同不保证是目标设备，请配合 `0xFFF1` 校验。
- BLE 连接可能因距离、干扰、手机休眠断开；断开后订阅失效，按第 4 节重连流程处理即可。
- M1 未定义多 Central 同时连接、广播间隔、连接参数、MTU 下限、事件保留持久化、上电初始 `event_id` 等；联调时如发现与本文档不同，应记录并更新协议，而不是让客户端猜。
- 若操作系统或 Flutter 插件自动弹配对/加密提示，M1 协议并不要求配对；其行为需实测并在 M2 统一安全方案。

## 6. 安全与隐私警告

- **M1 仅开发调试，不是量产安全方案。** 裸露 GATT，无配对、绑定、LE Secure Connections、访问控制或授权；任何近距离 BLE 设备都可尝试读取 `0xFFF1`/`0xFFF3`、开启通知、写 `0xFFF2` 篡改设备时钟，从而影响事件 `ts`。不要在不可信环境或真实用户数据上部署。
- 这些数据 **不是医疗/门禁依据**：人脸识别只是演示级提醒，当前固件无活体检测，照片/屏幕可能骗过；不得据此自动开盖、给药、放行或做医疗判断。M1 BLE 也不提供“已服药”证明。
- `0xFFF3` 含姓名、`face_id`、识别时间、相似度等个人信息与行为记录；终端日志、截图、串口日志都可能泄露。演示请用测试身份，分享日志前脱敏，限制保存时间，不要上传公开仓库/群聊。本协议不通过 BLE 传输人脸照片或特征向量，但不要把事件日志当匿名数据。
- M1 的 `features` 包含 `ble`/`time_sync`/`event_notify` 只描述能力；**不要**把任何未在本文档定义的 JSON 发到 `0xFFF2`/`0xFFF3` 尝试“同步计划”。M1 没有计划服务，没有 ACK/队列，也没有加密通道。
- 后续（M2 TODO）：NimBLE LE Secure Connections、绑定/配对、特征读写权限与授权、事件队列/重传、ACK、计划同步；完成后必须重新评审 UUID/权限/隐私和密钥管理，不能直接沿用本文档当量产规格。

## 7. M2 TODO 与待固件确认

**M2 TODO（当前未实现，停止按此调用）：**

- [ ] 事件队列/持久化与断线补发（明确容量、顺序、溢出策略、重连游标）。
- [ ] ACK/重传/去重协议（应用层确认；明确超时和清理规则）。
- [ ] 用药计划/日程同步（新增服务或命令、字段、校验、权限；M1 没有）。
- [ ] NimBLE LE Secure Connections、绑定/配对、写入/读取权限（至少保护 `0xFFF2` 和事件读取；补密钥/配对管理）。

**联调前需与固件确认的点（M1 文本未完全规定）：**

1. `ble_service.c` 的广播、`FFF1/FFF2/FFF3` 读写与通知、MTU 256 已在 **BLE-only 临时固件** + PC 工具上实测；**真实人脸触发 BLE 通知**和**WiFi/BLE 互斥固件的 BLE 模式**从未实测（该固件未烧录，已存档）。当前主固件是纯 WiFi，**这些特性都不在交付固件里**。
2. 当前固件 `0xFFF2` 为带响应 WRITE（`BLE_GATT_CHR_F_WRITE`）；解析失败、epoch ≤ 0 或 `settimeofday` 失败会返回 ATT 错误，没有独立的应用层错误码。确认 Flutter 端如何提示 GATT 写错误。
3. Device Info（约 114 字节）和 Event（约 91 字节）依赖 ATT MTU 大于约 117 字节才能完整传输；当前 `CONFIG_BT_NIMBLE_ATT_PREFERRED_MTU=256`，实际值由 Central 协商，必须确认不会截断。
4. 当前固件 `event_id` 首次为 1、重启归零；空槽 READ 返回 `{"t":"none"}`；`UNKNOWN` 不产生事件；`CONFIG_BT_NIMBLE_MAX_CONNECTIONS=1`，按单 Central 使用。
5. 当前识别回调命中 `id: %d, sim: %f` 后调用 `ble_report_face()`，没有为 BLE 加 HTTP 上报那类节流；若后续改动识别/上报链路，需保持“每次命中一条事件”的约定。
6. 当前广播字段包含完整名称和 `0xFFF0` 服务 UUID；客户端仍建议按名称发现并用 `0xFFF1` 校验，不要依赖广播布局长期不变。

## 8. 配套工具

- `tools/ble_medbox.py`：PC 端 Bleak 测试脚本，子命令 `scan`/`info`/`time`/`listen`/`test`；不硬编码设备 MAC，默认按名称 `Medbox-S3` 扫描，也支持 `--address` 直连。
- `tools/requirements.txt`：`bleak>=0.22`。
- `tools/README.md`：Windows 下三步运行命令与蓝牙排错。
- 本文档与脚本不修改、也不代表已经修改 `s3-face/main` 或网关代码；BLE 源码在 `archive_ble/`，当前 `main/` 无 BLE。固件实际行为以联调结果为准。
