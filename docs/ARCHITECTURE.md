# 架构说明

> 范围：软件 v0.2（2026-12-24）与 `s3-face` / `s3-main` 两个独立硬件分支。  
> 更细的接口字段见 [API_CONTRACT-v0.2.md](API_CONTRACT-v0.2.md)（旧版见 [API_CONTRACT-v1.md](API_CONTRACT-v1.md)）。

---

## 1. 总览

```text
┌────────────────────────────┐        ┌───────────────────────────────┐
│ 手机 Web（gateway/web）     │        │ Flutter Android App           │
│ 6 个 tab / 摄像头预览入口    │        │ 同一套局域网 API（无摄像头页） │
└──────────────┬─────────────┘        └───────────────┬───────────────┘
               │  LAN HTTP（无鉴权，仅可信局域网）       │
               └───────────────────┬───────────────────┘
                                   ▼
                 ┌───────────────────────────────────┐
                 │ PC Gateway：FastAPI + SQLite      │
                 │ 药品/计划/事件/命令/设备状态/用户   │
                 │ scheduler（到点扫描）+ mock_device │
                 └─────┬───────────────────┬─────────┘
                       │                   │
          TokenHub 云端 │                   │ LAN HTTP
          （仅网关持 key）│                   │
                       ▼                   ├─ mock 设备（MOCK_DEVICE=1）
             视觉 / 语言 / ASR / TTS       └─ ESP32-S3
                                              ├─ s3-face：摄像头 + 人脸 +
                                              │  /frame.rgb565 + /checkin
                                              └─ s3-main：单舵机 + 按键
                                                （与 s3-face 分支独立）
```

- **唯一密钥持有者**：只有 PC 网关读取本机 `.env` 的 TokenHub key；Web/App/固件/文档不持有。
- **局域网**：Web/App 访问 `http://<PC-IP>:8000`；摄像头预览的 `BOARD_URL` 指向 ESP32 在 8080 的开发 HTTP 服务。
- **无公网服务器/云部署**：当前所有数据在 PC 的 SQLite；v0.3 的 BLE/云只是讨论稿。
- **设备抽象**：`MOCK_DEVICE=1` 时由 mock 循环模拟开盖/4 秒关盖；要接真实 S3 单舵机需 `MOCK_DEVICE=0` 并烧录 `s3-main`。`s3-face` 的摄像头/人脸接口可以独立于 mock 设备开启（板子在线时）。

---

## 2. 三个分离（产品/实现原则）

| 分离 | 含义 | 代码/接口体现 |
|---|---|---|
| 包装识别 ≠ 个人计划 | 视觉模型返回候选字段；用户对照原包装核对；看不清留空/手填；再保存个人计划 | `POST /api/vision`、`POST /api/device/medicine_scan` 仅返回建议；保存仍走 `POST /api/medicines`，可手改字段 |
| 提醒 ≠ 开盖 | 到点只提醒；用户主动点“开盖”才调用开盖接口；当前没有服务端任务门禁/身份核验 | `POST /api/reminders/trigger`、自动调度只产提醒；`POST /api/device/open` 单独调用；没有 task 状态机 |
| 设备动作 ≠ 本人反馈 | `opened` 回执/状态与 `taken` 人工记录分开；不自动把开盖写成已服用；无反馈保持待反馈 | `events` 中 `taken/missed/reminder/opened` 独立；`POST /api/events` 人工记录；summary 的 `recorded_count = taken + missed` |

**当前实现的诚实边界**：

- “先确认再开盖”目前体现为**交互约束**（提醒不自动开盖，页面需用户点击），**不是服务端强制安全联锁**；没有 userId 鉴权，也没有任务级确认状态机。
- 开盖没有仓盖到位传感器时，设备回执只能说明控制程序执行；仓盖是否真的打开需目视或后续传感器。
- 超时/断链时，前端显示未知/失败而不是成功；不自动重发（具体接口行为见契约与测试）。

---

## 3. 数据模型（v0.2）

数据库：`gateway/data/medbox.db`（SQLite，启动时自动创建/迁移；不随仓库分发）。

| 表/概念 | 关键字段（摘要） | 说明 |
|---|---|---|
| `users` | id, name, relation, created_at, updated_at | 家庭内用药人档案；默认用户 id=1；**无登录/PIN** |
| `medicines` | id, user_id, name, spec, usage, times, active, deleted_at | 按用户隔离；软删除保留历史；可恢复 |
| `events` | id, user_id, medicine_id, medicine_name, status/type（`taken`/`missed`/`reminder`/`opened`等）, created_at | 事件保留药名快照；summary 只统计人工 `taken`/`missed` |
| `commands` | id, user_id, type（open等）, payload/状态/时间 | 设备命令队列；开盖归属用户 |
| `device_state` | 设备在线/ lid 状态/更新时间等 | 当前为设备级状态；由 mock 或真实 S3 更新 |
| `scheduled_reminders` | 计划分钟、用户/药品、触发状态等 | 到点自动提醒去重/调度；错过分钟不回补 |
| `chat_messages` | id, user_id, role, content, created_at | 只存文字对话；不存原始音频；按用户隔离 |
| `face_checkins` | id, face_id, name, similarity, device_id, created_at | 人脸打卡事件；**不是服药事件**；只存 ID/标签/相似度，不存人脸图 |

迁移：启动时通过 `init_db()` 补齐 `users`、`chat_messages`、`deleted_at`、`medicine_name` 等；旧数据归默认用户；迁移前备份位于开发机（不随仓库）。

---

## 4. API 分组（v0.2）

完整请求/响应见 [API_CONTRACT-v0.2.md](API_CONTRACT-v0.2.md)。

- **健康检查**：`GET /api/health`（version、mock_device、tokenhub_mock）。
- **用户**：`GET/POST /api/users`、`PATCH /api/users/{id}`。
- **药品**：`GET/POST /api/medicines`、`PATCH/DELETE /api/medicines/{id}`（软删除）、`GET /api/medicines/deleted`、`POST /api/medicines/{id}/restore`。
- **看板/事件**：`GET /api/dashboard`、`GET/POST /api/events`。
- **AI**：`POST /api/vision`（图片上传识药候选）、`POST /api/asr`（音频转写，开发接口）、`POST /api/tts` / 音频获取、`POST /api/chat`、`GET/DELETE /api/chat/messages`。
- **提醒**：`POST /api/reminders/trigger`（手动/示例提醒）、到期提醒读取与 `ack`；调度器在网关运行期间定时产生提醒。
- **小结**：`GET /api/summary?user_id=&days=`（确定性统计，不调用 LLM，不是健康分析）。
- **设备**：`POST /api/device/open`、`GET /api/device/state`、`POST /api/device/state`、`GET /api/device/command`（S3 轮询）等。
- **摄像头/人脸**：`GET /api/camera/snapshot.png`、`POST /api/device/medicine_scan`、`POST /api/device/checkin`、`GET /api/device/checkins`。

所有返回采用 `{"ok": true, ...}` 或 HTTP 4xx/5xx + `{"ok": false, "error": "..."}`；具体字段/默认值以契约与代码为准。

---

## 5. 关键流程

### 5.1 拍照识药 → 人工确认 → 保存

```text
Web 上传图片 / 板载抓图 ──► 网关 /api/vision 或 /api/device/medicine_scan
                               │ TokenHub 视觉（或离线 mock）
                               ▼
                      {name, spec, usage} 候选（need_confirm=true）
                               │ 用户对照包装人工修改
                               ▼
                      转成个人计划（时间/份数）──► POST /api/medicines（user_id）
```

- 识药结果不直接写数据库；板载抓图路径不写库、不保存原图；保存由用户确认后的接口完成。
- `SAVE_UPLOADS=0` 默认不保存识药上传原图；开调试才存 `data/uploads/`。
- 真实识药只有少量测试图/实拍样例，无临床/通用准确率数据。

### 5.2 提醒 → 用户确认 → 开盖（当前为交互约束）

```text
网关 scheduler 到点（运行中）──► 生成 reminder 事件 + TTS，Web 横幅/音频可查看
                                        │
用户主动点击 Web/App「开盖」───────────► POST /api/device/open（带 user_id）
                                        │
                MOCK_DEVICE=1 ──► mock 循环将 lid 置 open，4 秒后 closed
                MOCK_DEVICE=0 ──► S3 轮询命令；需单舵机固件实机验收
                                        │
                                        记录 opened 事件（归属当前用户）
```

提醒本身不会自动发开盖指令；但当前“确认”只是页面点击，不是身份验证，服务端也不强制校验来自某个提醒的确认。后续如做真实门禁需补任务状态、鉴权与设备侧确认。

### 5.3 开盖后本人反馈

- 开盖产生 `opened` 事件；本人（或家属代为）手动提交 `taken` / `missed`，是另一条事件。
- 没有 `taken` 不会被系统自动计为已服用；summary 中 `recorded_count = taken + missed`；缺记录时 `taken_rate` 可为 `null`，显示“暂无足够记录”。
- 这些统计来自人工记录，可能漏记/误记，不能作为医疗判断。

### 5.4 摄像头/人脸分支

- `s3-face` 在局域网提供 `GET :8080/frame.rgb565`（240×240 RGB565 BE，实拍基线）；网关读取并翻正为 PNG 供 Web 预览；约每 1.3 秒轮询一帧，**不是视频流**。
- `POST /api/device/medicine_scan`：板子抓当前帧 → 网关调视觉 → 返回建议；不写库。
- `POST /api/device/checkin`：本地识别成功后上报 `device_id/face_id/name/similarity`；**不传图/特征**；与 events 分离。
- BLE：NimBLE M1 骨架已编译；WiFi+BLE+摄像头同时常开因内部内存不足失败；当前改为 WiFi/BLE 分时互斥（串口切换），新固件未烧录验收；手机 App 无 BLE。

---

## 6. 自动提醒调度

- 网关运行期间后台每 15 秒（默认）扫描到点计划，产生提醒事件与 TTS；Web 首页横幅可播放/确认。
- 错过的分钟不回补；网关关闭期间不产生提醒；App 未接提醒、无系统推送。
- 自动化测试全部可离线（`TOKENHUB_MOCK=1`）；真实 TTS 的额度/网络需自行配置。

---

## 7. 设备分支与部署拓扑

```text
当前稳定主线（软件 + mock）：
  手机/电脑 Web/App ──LAN HTTP──► PC 网关 v0.2（mock 设备）──► TokenHub（可选真实）

摄像头/人脸演示（需板子在线 + 2.4G 热点）：
  ESP32-S3（s3-face WiFi 模式）──frame.rgb565/checkin──► PC 网关 ──► Web
         └─ 本地人脸/图像仅在板端 + 网关；不接舵机开盖

单舵机联调（待验收）：
  ESP32-S3（s3-main Arduino 固件）──轮询命令/状态──► PC 网关（MOCK_DEVICE=0）──► 舵机
```

- `s3-main` 与 `s3-face` 是不同固件分支；同一块板同一时间只能运行其中一个（不能同时演示摄像头/人脸和单舵机开盖，除非后续合并并验证）。
- TFT（1.54" ST7789）/3 舵机/PCA9685/OLED 都不在当前主演示已验证路径中。
- BLE/云目标需要独立设计（手机本地库 vs 网关 SQLite 的主从/同步/离线队列/加密配对）；目前只有讨论稿，不在当前运行拓扑中。

---

## 8. 安全/隐私/可用性边界

详见 [SAFETY_AND_PRIVACY.md](SAFETY_AND_PRIVACY.md)。摘要：

- 非医疗器械；不诊断/不自动配药/不调剂量/不承诺准确率；
- 多用户无鉴权、局域网 HTTP、无 TLS；不得暴露公网；
- 人脸无活体检测、仅提示；人脸数据/真实药品图不入库不入仓库；
- TokenHub key 只在本机 `.env`，不进客户端/日志/仓库；泄露立即轮换；
- 已知限制和未验收项见 README 与 TESTING。
