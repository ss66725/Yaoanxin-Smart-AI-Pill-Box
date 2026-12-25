# AI 智能药盒 · Flutter Android App（medbox-app）

包名 `com.medbox.app`，Material 3 中文界面，只通过局域网 HTTP 连接电脑端的 **medbox-gateway**（`API_CONTRACT.md` v1 + [`API_CONTRACT-v0.2.md`](../API_CONTRACT-v0.2.md) 及 2026-12-25 设备控制增补）。
App 不接触任何 TokenHub / 模型 API Key，也不需要登录、Firebase 或云端服务。

> 当前状态（2026-12-25）：版本 **1.2.0+3**，`flutter analyze` 0 issues、`flutter test` **64 passed**、release APK 已重建。**摄像头预览页已由用户真手机验收（11:00 可正常打开显示）**；三仓舵机/温湿度卡片、拍照识药、TTS 出声、开盖轮询等其余页面**仍未真机验收**（开发机 `adb devices` 无设备）。

> **2026-12-25 三仓舵机 + 温湿度（1.1.0+2 阶段；后续已升到 1.2.0+3，见第 8 节）：** 首页在「快捷操作」与「今日记录」之间新增两张卡片：
> - **药盒三仓**：左/中/右各一行，显示 `state`（已打开/已关闭/未上报）与舵机角度；每行「打开/关闭」调用 `POST /api/device/servo`，**只在命令入队后提示「命令已发送，等待药盒执行」，不会本地假装已打开**，真实状态等 `GET /api/dashboard` 的 `servo_states` 更新（下拉刷新）；提交中按钮禁用，失败弹中文 SnackBar。
> - **温湿度**：温度/湿度/阈值/更新时间；`alert=true` 时用 errorContainer 醒目告警色显示「环境超出设定范围，请检查药盒存放环境（非诊断）」并列出 `reasons`；`environment` 为 null 显示「尚未上报」；另展示最近 3 条 `environment_alerts`（按 `created_at` 倒序，没有则「暂无告警」）。
> - **旧网关降级**：没有 `servo_states` / `environment` / `environment_alerts` 时三仓显示「网关未上报仓位状态」且不渲染按钮、温湿度显示「尚未上报 / 暂无告警」，页面不崩。
> - 网络层新增 `ApiClient.commandServo({slot: 1..3, action: open|close})`：POST JSON，校验 `ok==true` 与 `command_id`，沿用 60 秒超时与中文 `ApiException`；本地先校验 slot/action，非法参数不发请求。
> - 验证：`flutter analyze` **No issues found!**、`flutter test` **63 个用例全部通过**（该阶段结果；1.2.0+3 复跑为 **64 passed**）、`flutter build apk --release` **成功**。APK 大小/SHA 以第 8 节 1.2.0+3 记录和 lead 最终报告为准，不写死旧数字。
> - **未真机验收**：三仓按钮与温湿度卡片的真机点按、`POST /api/device/servo` 的真实网关/舵机动作均由网关与固件侧负责，本机 `adb devices` 无连接设备。
>
> **2026-12-25 App 预览增强（1.1.0+2 阶段）：** 首页“快捷操作”新增 **“查看摄像头（按需打开）”** 按钮 → 独立 `CameraPreviewPage`，通过网关 `GET /api/camera/snapshot.png` 显示 ESP32 240×240 画面。**默认关闭、不进入页面不请求**；进入后每张完成再等约 3 秒取下一张，可暂停/继续/刷新一张；离开页面或 App 切后台停止，不调用识药模型。`flutter analyze` 0 issues、**53 个测试通过**（该阶段结果；当前 64 passed）、release APK 重建成功（见文末）。**2026-12-25 11:00 用户已在真手机验收：摄像头预览页面可正常打开并显示画面**（其余页面/全流程未单独记录）。
>
> **v0.2（2026-12-24，App 1.1.0+2）：** 新增多用药人切换/新增（`/api/users`、`user_id` 全链路）、AI 文字对话页（首页入口，含历史/清空/免责声明）、按人的“用药小结”（7/30 天）、药品回收站/删除撤销、全角冒号与全角数字时间容错、识药留空时间不提醒；保留原 4 个页签及旧版网关优雅回退。已通过 `flutter analyze`、**48 个测试**和 release 分包构建（arm64/armeabi-v7a/x86_64）；未接麦克风/触摸硬件，语音对话后续再做。新接口见根目录 [`API_CONTRACT-v0.2.md`](../API_CONTRACT-v0.2.md)。以下功能说明按 v0.1 原文保留，v0.2 入口以本注和实际界面为准。

---

## 1. 功能（4 个页签）

| 页签 | 功能 | 对应接口 |
|---|---|---|
| **首页** | 下次服药（时间/药名/规格/用法/还有多久）、设备状态（在线/盒盖/模式/最后上报）、今日记录 | `GET /api/dashboard` |
| | **开盖**：二次确认 → 发送开盖命令 → 每秒轮询设备状态直到看到「已打开」再等「已关闭」（最多 15 秒），并刷新今日记录 | `POST /api/device/open`、`GET /api/device/state` |
| | **刷新状态**：只刷新设备状态 | `GET /api/device/state` |
| | **模拟提醒**：生成提醒文本与 `audio_url` 并用 audioplayers 播放 TTS；可停止/重新播放/复制音频地址；播放失败时保留文本和地址 | `POST /api/reminders/trigger`、`GET /api/audio/...` |
| | **拍照识药**：相机或相册选图（≤8 MB，jpg/png/webp）→ 上传识别 → 可编辑 name / spec / usage / 可选 times → 确认保存 | `POST /api/vision`、`POST /api/medicines` |
| | **查看摄像头（按需打开）**：首页按钮进入预览页，默认不请求；进入后才取 ESP32 当前帧，每张完成后等 3 秒；暂停/继续/刷新一张；离开页面或切后台停止 | `GET /api/camera/snapshot.png` |
| | **药盒三仓**：左/中/右显示状态（已打开/已关闭/未上报）与角度；打开/关闭只把命令入队，提示“命令已发送，等待药盒执行”，状态等 dashboard 更新 | `POST /api/device/servo`、`GET /api/dashboard` |
| | **温湿度**：温度/湿度/阈值/更新时间；越界时醒目告警（含 reasons，非诊断）+ 最近 3 条环境告警；未上报显示“尚未上报” | `GET /api/dashboard` |
| | **标记已服用**：选药品 → 写入 `taken` 事件 → 刷新首页 | `POST /api/events`（`type=taken`） |
| **药品** | 药品列表（名称/规格/用法/时间/启用状态）、添加表单（name 必填、spec、usage、多个 24 小时制 HH:MM 时间）、删除（二次确认）、添加/删除后刷新 | `GET/POST /api/medicines`、`DELETE /api/medicines/{id}` |
| **记录** | 最近 50 条事件：时间、药名（按药品列表映射，找不到显示「药品 #id」）、类型徽标（已服用/漏服/提醒/开盖）；**手动记录** taken / missed（可选药品或不关联） | `GET /api/events?limit=50`、`POST /api/events` |
| **设置** | 编辑并保存网关 URL、测试连接、连接提示、当前生效配置 | `GET /api/health` |

所有页面都有 **加载中 / 错误（中文原因 + 重试）/ 空状态**，首页、药品、记录支持下拉刷新。
网络层（`lib/api/api_client.dart`）统一 base URL、60 秒超时，捕获超时、`SocketException`、`ClientException`、非 JSON 响应、HTTP 4xx/5xx（同时兼容契约的 `{"ok":false,"error":...}` 和网关实际抛出的 FastAPI `{"detail":...}` / 422 列表）并转成中文错误提示。

## 2. 网关地址怎么填

1. 手机与电脑连 **同一 WiFi**，或电脑连 **手机开的热点**。
2. 电脑上运行 `ipconfig`，看无线网卡的 **IPv4 地址**（手机热点下常见 `192.168.43.x`）；端口默认 `8000`。
3. 在 App **设置** 页填 `http://<电脑IP>:8000`，点 **测试连接**（`GET /api/health`）成功后点 **保存**。
   - 默认提示/初始值为 `http://192.168.43.1:8000`，可在设置页修改；保存后写入 `shared_preferences`（键 `gateway_base_url`），重启后仍生效。
   - 不填协议会自动补 `http://`，末尾 `/` 会去掉；带 `/api` 等路径会被拦下并提示。
   - **不要填任何 API Key / Token**；key 只在电脑端网关的 `.env` 里。
4. 电脑端需先启动 medbox-gateway（监听 `0.0.0.0:8000`），并让 Windows 防火墙放行 **8000 端口入站**。电脑 IP 变了要回设置页改地址。

## 3. 运行与构建（PowerShell）

环境：Flutter 3.50.4 / Dart 3.14.4 / JDK 21 / Android SDK 36（已装 `E:\AndroidDev`）。

```powershell
# 1) 加载本地 Android/Flutter 环境（每个新 PowerShell 窗口执行一次）
. 'E:\AndroidDev\android-env.ps1'

# 2) 进入工程
cd D:\02_AI\02ai_practice\medbox-app

# 3) 依赖、静态检查、测试
flutter pub get
flutter analyze          # 结果：No issues found!
flutter test             # 结果：64 passed（1.2.0+3）

# 4) 构建调试 APK（首次约 8~12 分钟，要下载 Gradle 依赖）
flutter build apk --debug
# 产物：build\app\outputs\flutter-apk\app-debug.apk

# 5) 安装到手机（USB 调试）或直接把 APK 发到手机点击安装
adb install -r build\app\outputs\flutter-apk\app-debug.apk
```

可选：网关起来后，用和 App 同一套 `ApiClient` 的冒烟脚本核对真实接口：

```powershell
# 只读检查（health / dashboard / medicines / events / device state）
dart run tool/gateway_smoke.dart http://127.0.0.1:8000
# 额外做增删药品、写事件、触发提醒、开盖轮询（会写入网关数据库，谨慎对共享库使用）
dart run tool/gateway_smoke.dart http://127.0.0.1:8000 --write
```

## 4. 识药与用药安全边界

- 识药返回的 `need_confirm` 恒为 `true`：App 只把结果填进可编辑表单，**用户确认后**才 `POST /api/medicines`。
- AI 没识别出的字段保持为空（不编造），可手动补全；`raw` 原始输出可展开查看。
- 不做诊断、不自动配药、不自动给剂量建议；提醒/服药记录都是人工触发，开盖不会自动标记已服用。
- 上传的原图只发给自己的网关，App 不保存照片；App 本机只保存网关地址。

## 5. 目录结构

```
medbox-app/
├─ lib/
│  ├─ main.dart                 # 入口：Material 3 中文主题（zh_CN）、注入 AppState
│  ├─ app_state.dart            # 全局状态：网关地址（shared_preferences + 内存回退）、唯一 ApiClient
│  ├─ models.dart               # 契约数据模型与容错解析
│  ├─ api/api_client.dart       # HTTP 层：60s 超时、中文错误、multipart 识药
│  ├─ pages/
│  │  ├─ root_shell.dart        # 底部导航：首页/药品/记录/设置（切页自动刷新）
│  │  ├─ home_page.dart         # 首页：设备、开盖轮询、提醒播放、标记已服用、今日记录
│  │  ├─ vision_page.dart       # 拍照/相册 → 识别 → 编辑 → 确认保存
│  │  ├─ medicines_page.dart    # 药品列表 + 删除确认
│  │  ├─ add_medicine_page.dart # 添加药品表单（时间选择器，24 小时制）
│  │  ├─ records_page.dart      # 记录列表 + 手动记录
│  │  └─ settings_page.dart     # 网关 URL、测试连接、连接提示
│  ├─ widgets/                  # 加载/错误/空状态、徽标、信息卡片
│  └─ utils/format_utils.dart   # 地址校验、HH:MM 解析、中文时间/分钟描述
├─ test/                        # 单元测试 + 假网关 Widget 测试（64 例）
├─ tool/gateway_smoke.dart      # 真实网关冒烟脚本（可选；--write 含识药/提醒/开盖）
├─ android/                     # INTERNET、usesCleartextTraffic、包名 com.medbox.app
├─ pubspec.yaml
└─ README.md
```

## 6. 依赖（尽量少）

| 依赖 | 用途 |
|---|---|
| `material_ui` ^1.1.0 | Flutter 3.50 模板的 Material 3 组件库（`package:flutter/material.dart` 已弃用）；中文文案用其自带的 `GlobalMaterialLocalizations.delegates` + `zh_CN` |
| `http` ^1.7.0、`http_parser` ^4.1.2 | 统一 HTTP 客户端与 multipart 的 `image/png` 等 Content-Type |
| `image_picker` ^1.2.4 | 系统相机拍照 / 相册选图（走系统相机与文件选择器，**无需额外危险权限**） |
| `shared_preferences` ^2.5.6 | 持久化网关 URL（不可用时自动退回内存保存并在设置页标注） |
| `audioplayers` ^6.8.1 | 播放网关返回的 TTS mp3（`UrlSource`）；懒创建，不使用时不触碰原生插件 |

未引入 Firebase、登录、云端、定位、通知、WebView 等。

## 7. 已知限制与说明

- **仅摄像头预览页做过真机验收**：本机没有连接 Android 手机/模拟器；已完成 `flutter analyze`、64 个单元/Widget 测试（假网关 `MockClient`）和 release APK 构建。相机拍照、真实 TTS 播放、真实设备开盖轮询、三仓/温湿度卡片点按仍需装到手机后按验收步骤验证。
- **TTS 播放**：使用 audioplayers 的 `UrlSource` 直接播 `http://<电脑IP>:8000/api/audio/xxx.mp3`（依赖已开启明文 HTTP）。若手机端音频聚焦/网络导致播放失败，界面会提示并可「复制音频地址」到浏览器播放，不阻塞提醒文本展示。未实现 `url_launcher` 直接打开链接。
- **拍照识药**：未处理 `ImagePicker.retrieveLostData()`（低内存手机在相机界面被回收时可能丢失选图结果，重新拍一次即可）；`POST /api/vision` 的真实模型耗时受 60 秒超时约束。
- **时间与记录**：事件时间由网关生成并按其时区展示；手动记录 `scheduled_at` 传 `null`；`opened`/`reminder` 只由网关产生，App 手动记录只提供 `taken`/`missed`。
- **契约歧义/实现差异**：契约写错误响应为 `{"ok": false, "error": "..."}`，但网关 `HTTPException` 实际返回 FastAPI 的 `{"detail": "..."}`（422 时 `detail` 为列表）；App 两种都兼容，并统一展示中文提示。
- **开盖**：真机模式下若 15 秒内没看到 `lid=open`，首页会提示检查 S3 是否在轮询 `/api/device/command` 并上报 `/api/device/state`；mock 模式（`MOCK_DEVICE=1`）由网关自动模拟开合。
- **三仓舵机 / 温湿度**：App 只负责把开合命令入队并展示 `dashboard` 回报，不本地推测状态、不加定时器；真实角度与温湿度由固件/网关上报，未上报时显示「未上报 / 尚未上报」。环境告警只提示药盒存放环境，**不是诊断**，也不影响任何用药记录。
- **构建备注**：首次构建时 Kotlin 增量缓存对 `image_picker_android` / `audioplayers_android` 报 `Could not close incremental caches ... .tab`（Windows 常见偶发问题），已在 `android/gradle.properties` 加 `kotlin.incremental=false` 后构建成功；首次构建还会自动安装 `Android SDK Platform 35`。
- 依赖 `android/gradle.properties` 中关闭 Kotlin 增量编译仅为稳定调试构建，不影响功能。

## 8. 构建与验证（实际结果）

### 2026-12-25 13:00 App 1.2.0+3（药盒三仓 / 温湿度 / 最近人脸识别）
- 新增：`ServoState`/`EnvironmentStatus`/`EnvironmentAlert`/`FaceCheckin` 模型；`ApiClient.commandServo()`；首页「药盒三仓」（左/中/右独立打开/关闭，命令只入队、状态以 dashboard 为准）与「温湿度」卡片（读数/阈值/告警原因/最近告警），设备卡加「最近人脸识别」行（仅表示识别到谁，不代表已服药）。
- `flutter analyze`：**No issues found!**；`flutter test`：**64 passed**（新增 6 个：模型解析、servo 请求、三仓渲染与 POST body、失败提示、旧网关字段缺失降级、人脸识别显示）。
- `flutter build apk --release` 成功：`versionName 1.2.0` / `versionCode 3`，54,832,674 字节（约 52.3 MB），SHA-256 `e13618550e0e2fc2fe17774060b2fc7b8945ffb56fc6059fab601c16efe4fe56`。
- **未真机验收**（`adb devices` 无设备）；真实 `POST /api/device/servo` 与 dashboard 新字段需与网关联调。

### 2026-12-25 三仓舵机 + 温湿度（1.1.0+2 阶段，历史）
- `flutter analyze`：**No issues found!**
- `flutter test`：**63 个用例全部通过**（在既有 53 个之上新增 5 个单测 + 5 个 Widget 测试）
  - `api_client_test.dart`：`commandServo` POST body `{"slot":2,"action":"open"}` 且返回 `command_id`；`ok!=true` / 缺 `command_id` / HTTP 503 都转中文错误；本地校验 slot(1~3) 与 action 且**不发请求**；`fetchDashboard` 解析 `servo_states`（`"0"` 字符串→0、越界 999→null）、`environment`（`temp_c:"26.5"`、thresholds、reasons 去空串）、`environment_alerts`；旧网关字段类型不符（`servo_states:"not-a-list"`、`environment:42`、`environment_alerts:{}`）安全降级，`copyWith` 不丢这三个字段。
  - `home_servo_environment_test.dart`（假网关 `MockClient`，不联网）：三仓 state/角度渲染；点「打开」POST body 只有 `slot/action`、只显示「命令已发送，等待药盒执行」且本地状态不变、不新增定时器（dashboard 仍只请求 1 次）；失败弹中文 SnackBar；旧网关无字段不崩（卡片降级、不渲染按钮、`takeException` 为 null）；320×780 窄屏逐屏滚动无 RenderFlex 溢出（含告警条）。
- `flutter build apk --release`：**成功**，产物 `build/app/outputs/flutter-apk/app-release.apk`，54,816,286 字节（约 52.3 MB），SHA-256 `B42DF73FCBE7B5E350C71862C7C46B3B0FDA42350FDFB31BCFBB283BD49FCA2F`（通用包，含 arm64-v8a / armeabi-v7a / x86_64；按 ABI 分包 APK 未重新生成）。
- 卡片位置：为不改动首页既有卡片顺序、也不破坏既有 53 个测试的滚动/点按位置，两张新卡片放在「快捷操作」之后、「今日记录」之前。
- 依赖/权限未新增：仍只用已声明的 `http`、Android INTERNET、`usesCleartextTraffic=true`。
- **未验证**：真机/模拟器上点按三仓与温湿度卡片；`POST /api/device/servo` 的真实网关与舵机动作（网关侧由另一 agent 实现，本机 `adb devices` 无连接设备）。

### 2026-12-25 摄像头预览增强
- `flutter analyze`：**No issues found!**
- `flutter test`：**53 个用例全部通过**（新增 4 个 `ApiClient.fetchCameraSnapshot` 单测 + 1 个 Widget 测试，覆盖：PNG 字节/时间戳、502 JSON、非 PNG 拒绝、网络错误中文提示；首页默认 0 次快照请求、打开后 1 次、完成后 3 秒再来一张、暂停后不请求、暂停时手动刷新只取一张、继续预览恢复、返回首页停止）。
- `flutter build apk --release`：**成功**，产物 `build/app/outputs/flutter-apk/app-release.apk`，54,799,302 字节（约 52.3 MB），SHA-256 `b7abf8bdcb4e51ed913bcfafbd7eb0c38cea4beaac0aeed5c3d1af04427c8942`。
- 依赖/权限未新增：已有 `http`、Android INTERNET、`usesCleartextTraffic=true`。默认网关仍为 `http://192.168.43.1:8000`，实测手机需在**设置**里改成当前电脑地址 `http://10.164.233.166:8000`（同一 2.4G 手机热点）。
- 真实网关冒烟：`dart run tool/camera_smoke.dart http://10.164.233.166:8000 3` 用 App 的同一个 `ApiClient.fetchCameraSnapshot` 连续取 3 张，均返回 PNG（约 49–60 KB，间隔 3 秒），说明 App 请求代码能对真实网关工作。
- **真手机验收（2026-12-25 11:00）**：用户回报摄像头预览可在手机 App 正常打开并显示；本机 `adb devices` 仍无连接设备。真手机上的完整识药/提醒/开盖/记录流程与 App 其他页面未由本轮单独验收。

### v0.1 基线（历史）
- `flutter analyze`：**No issues found!**
- `flutter test`：**30 个用例全部通过**（`format_utils_test.dart` 14、`api_client_test.dart` 10、`widget_test.dart` 6；Widget 测试用 `MockClient` 假网关覆盖首页/设置保存/开盖轮询/添加删除药品/手动记录）。
- `flutter build apk --debug`：**成功**，产物 `build/app/outputs/flutter-apk/app-debug.apk`
  - 大小：192,661,941 字节（约 183.7 MiB，debug 含 arm64-v8a / armeabi-v7a / x86_64 三套 ABI 与调试符号）
  - SHA-256：`1B8F8009DF9AD7FDE0397ED28E51C2D0FABB6EC2832B6A5D85AAF142D9E83A6D`
  - `aapt2 dump badging`：`package: name='com.medbox.app' versionCode='1' versionName='1.0.0'`，`targetSdkVersion 36`，`uses-permission: android.permission.INTERNET`，`usesCleartextTraffic=true`，`application-label='AI 智能药盒'`，`launchable-activity: com.medbox.app.MainActivity`。
- 真实 HTTP 冒烟：把网关源码（app.py/db.py/mock_device.py/tokenhub.py）复制到本工程临时目录，以 `TOKENHUB_MOCK=1 MOCK_DEVICE=1 SEED_DEMO=1` 跑在 `127.0.0.1:8010`（独立 SQLite，不碰网关目录/真实 key），用 `dart run tool/gateway_smoke.dart http://127.0.0.1:8010 --write` 验证 App 的 `ApiClient`：
  - `GET /api/health`、`/api/dashboard`、`/api/medicines`、`/api/events`、`/api/device/state` 全部解析成功；
  - `POST /api/medicines`（返回 201 与 id）→ 列表可见 → `DELETE /api/medicines/{id}` 删除成功；
  - `POST /api/events`（`taken`、`medicine_id=null`）→ 记录出现在列表；
  - `POST /api/vision`（multipart 字段 `file`，PNG）→ 返回 `阿司匹林肠溶片 / 100mg / 每日一次，每次1片`，`need_confirm=true`；
  - `POST /api/reminders/trigger` → 返回中文提醒文本与 `audio_url`，`GET` 该地址 200 `audio/mpeg`（2277 字节，mock TTS）；
  - `POST /api/device/open` → `command_id=1`，0.7 秒后 `GET /api/device/state` 为 `lid=open`，约 2 秒后自动回 `closed`，`events` 出现 `reminder`/`opened` 记录。
  - 临时网关已停止、临时文件已清理；网关目录与 `API_CONTRACT.md` 未改动。
- **历史未验证项（v0.2 早期记录）**：未在真机/模拟器上安装点按；目前仅补记手机预览已由用户真机验收，其余拍照识药、audioplayers 实际出声等仍需真机确认。
