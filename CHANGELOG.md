# Changelog

所有重要变更记录在此。日期为团队本地开发日期。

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
