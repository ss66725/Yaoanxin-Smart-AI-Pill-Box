# Changelog

所有重要变更记录在此。日期为团队本地开发日期。

## 2026-12-27 — 决赛路演：**团队二等奖**

### 结果
- 在 2026 年未来技术学院硬核产品创新挑战营路演决赛中获 **团队二等奖**。

### 新增物料
- `docs/roadshow-20261227-final/`：决赛正式版 PPT（24 页 = 正文 18 + 附录 6，含 4 段内嵌实录）、同版 PDF、四人接力台词本（PDF/DOCX/MD）。
- 台词本按 12 分钟控时（正文 ≈10 分 36 秒），分工：谭博文 P1–P3/P13/P17/P18、杨子路 P5–P8/P16/P17、闵睿 P4/P9/P12/P17、李奕萱 P10/P11/P14/P15/P17。

### 文档
- README 顶部补充决赛结果与物料入口；团队分工表按决赛版更新。

## 2026-12-26 — v1.4.3+2006 App + 提醒/仓位联动开发进展

### 晚间补记 — 三仓舵机实机标定
- 舵机最终行程改为 **开盖 135°→180°、关盖 180°→135°**：固件 `MEDBOX_SERVO_OPEN_DEG=180.0f` / `MEDBOX_SERVO_CLOSE_DEG=135.0f`，网关 `SERVO_OPEN_DEFAULT_ANGLE=180` / `SERVO_CLOSE_DEFAULT_ANGLE=135`；`servo` 默认角、状态占位角与相关测试同步更新，用户真机确认开合成功。
- 固件新增串口直调命令 **`x<slot> <angle>`**（例 `x1 135`，不经过网关，0–180 限幅并回报 `servo_state`）；`medbox_board` 任务栈由 3072 提至 8192，修复 `report_servo_state()` HTTP POST 栈溢出导致的复位。
- 验证：`build-open180-close135.log` 构建通过、分块烧录 68 块校验通过，开机日志 `open=180 close=135`；舵机相关网关测试 **50 passed**。到点自动开仓/确认关仓/语音整链仍待真机闭环。

### Added
- 药品仓位 `slot`（1/2/3，启动自动迁移旧库）、自定义仓位名 `slot_names` 与 `GET/PUT /api/slot_names`。
- 到点提醒自动打开对应药仓（`SERVO_AUTO=1`，可配置）、合并语音播报仓位/药名/用法；确认按钮成功写入 `taken` 后自动关闭药仓并播报。
- 手动三仓开合按仓位名语音播报（`SERVO_VOICE`）；`voice_fastpath` 固定话术快路、PCM TTS 缓存、chat 关闭深度思考；`voice_ask` 上传/合成/播放链路提速。
- 超时漏服：`MISSED_GRACE_SECONDS` 到点写 `missed` 事件并关闭待办提醒（不再重复）；dashboard 返回 `missed_grace_seconds`。
- 确认后摄像头抓 3 帧（0/+0.5/+1.0 秒）存 `data/confirm_snapshots/`；接口 `GET /api/confirm_snapshots/latest` 与按 event 取图。
- 环境温湿度越界：状态迁移写 `environment_alerts`；`ENV_VOICE_ALERT` 首次越界等蜂鸣后语音播报（PCM `remind` 命令）。
- App：药品编辑/仓位、多时间编辑器与滚动时间选择、首页重排与设备信息迁到设置、已服用/漏服/环境异常本地通知、RootShell 外壳 3 秒轮询。
- App：Android 系统级每日提醒 + 漏服自查（`zonedSchedule`/AlarmManager）、开机恢复、精确闹钟权限、设置页“后台用药提醒”；v1.4.3 用 `flutter_timezone` 取真实 IANA 时区修复提醒不注册问题。
- 固件：I2S 全双工 16 kHz 语音助手、`remind` 命令播放 PCM、三仓舵机、DHT11/按钮/触摸、环境越界蜂鸣；`partitions.csv` 将 app 移至 `0x210000` 避开本机坏块（storage 仍在 `0x6e6000`）。

### Verified (本地 2026-12-26)
- 网关 `pytest -q tests`：**226 passed, 1 warning**。
- App：`flutter analyze` 0 issues；`flutter test` **100 passed**；v1.4.3+2006 release APK 构建成功（APK 不入库）。
- 舵机专项：`pytest -q tests/test_device_control.py tests/test_med_slot_flow.py` → **50 passed**；三仓舵机实机确认开 180° / 关 135°。
- **未真机验收**：自动开/关药仓、功放提醒/环境语音、确认抓拍、App 系统闹钟（含重启/Doze）、人脸筛帧与 AI 控舵机。详见 `docs/PROGRESS-2026-12-26.md` 与各子目录 README。

## v0.2.0 — 2026-12-24（当前开源基线）

### Added
- 多用药人（家庭档案）：`users` 表与按 `user_id` 隔离的药品、事件、提醒、AI 对话与用药小结。
- AI 文字对话：`/api/chat` 保存消息历史、`/api/chat/messages` 按用药人读取/清空；Web/App 入口；**不含语音对话硬件**。
- 确定性“用药小结”：`GET /api/summary?user_id=&days=7|30`，统计 `taken` / `missed` / `reminder` / `opened` 与按药/每日数据；不是医学分析。
- 摄像头集成（与软件同网关）：Web `GET /api/camera/snapshot.png`（板子 240×240 RGB565 抓帧 → PNG）、`POST /api/device/medicine_scan`（抓图识别建议，**不写库**）；Flutter 本版未加摄像头页面。
- 人脸事件的网关接口 `POST /api/device/checkin` / `GET /api/device/checkins`；`face_checkins` 与服药事件分离。
- 删除撤销/回收站恢复（软删除）；历史事件保留药名快照。

### Changed
- 药品、事件、日报/看板、提醒等接口支持可选 `user_id`；旧客户端不带参数仍兼容默认用户 id=1。
- 时间输入兼容全角冒号/全角数字（前端与服务端一致），保存为 `HH:MM`。
- Web 开盖归属修复：开盖事件带当前用药人，不再都落到默认用户。
- 识药保存不再默认 08:00；留空时明确“只保存药品，不提醒”。
- 手动记录提示更明确；软删除/回收站体验；数据库启动自动迁移旧库。

### Tests（当日本地记录）
- Gateway：`135 passed, 1 warning`（`TOKENHUB_MOCK=1`，离线）。
- Flutter：`flutter analyze` 无问题；`48 tests passed`。
- Web：模拟后端 99 项断言；真实 v0.2 网关联调主要页面；无头验证切换用药人后开盖归属；0 应用 JS 异常。
- **限制**：v0.2 release APK 构建成功但当时未在真实手机点按；真实 TokenHub 的 AI 对话/TTS/ASR 在本轮未重跑；自动化测试使用 mock。

### Hardware branch notes（2026-12-24 晚）
- `s3-face`：摄像头/本地人脸/网关人脸事件/板载抓图识药有实板基线；BLE+WiFi+摄像头同时常开实测失败，后改 WiFi/BLE 分时互斥固件（编译通过，未烧录验收）。
- `s3-main`：单舵机 Arduino 固件编译通过，未完成真实开盖验收。
- TFT 未到货；3 舵机/TFT/PCA9685 未集成；`v0.3 BLE/云`仅讨论稿。

## v0.1.0 — 2026-12-24 早

- PC FastAPI + SQLite 网关、手机 Web、Flutter APK、mock 设备与 S3 固件骨架。
- 药品管理、拍照识药、手动/自动提醒（TokenHub TTS）、模拟开盖、事件记录、基础设置。
- TokenHub 语言/视觉/ASR/TTS 四类接口实测；85 项网关测试、30 项 Flutter 测试（当时记录）。
- 局限：仅单用户、无语音对话/人脸/摄像头预览、硬件未到货、识药仅合成标签图。

[v0.2]: https://github.com/ss66725/Yaoanxin-Smart-AI-Pill-Box
