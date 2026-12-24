# AI 药盒软件接口契约（v1）

**2026-12-23 23:20 · 交给子智能体并行开发用**  
**Base URL**：`http://<电脑局域网IP>:8000`（手机与电脑同一 WiFi / 手机热点）  
**由 PC 网关持有 TokenHub key；App/Web/手机不直接调用 TokenHub。**

## 通用约定

- JSON 响应默认：`{"ok": true, ...}`；错误：HTTP 4xx/5xx + `{"ok": false, "error": "中文/英文说明"}`。
- 允许 CORS 全开（本地演示网关）；只绑局域网，不要暴露公网。
- 时间：`HH:MM`（24 小时制，本地时间）。
- **不做诊断/自动配药/自动剂量**；识药结果 `need_confirm: true`。
- 环境变量（`.env`，不进仓库/App/PPT）：
  - `TOKENHUB_BASE_URL=https://tokenhub.tencentmaas.com/v1`
  - `TOKENHUB_API_KEY=...`
  - `TOKENHUB_LANG_MODEL=hy4-flash`
  - `TOKENHUB_VISION_MODEL=hy4-flash`
  - `TOKENHUB_ASR_MODEL=hy-asr-3.0`
  - `TOKENHUB_TTS_MODEL=tenlai-tts-v1.0`
  - `TOKENHUB_TTS_VOICE_ID=402000`
  - `MOCK_DEVICE=1`（无 S3 时模拟设备）
  - `TOKENHUB_MOCK=1`（单测时不调真实 API）
  - `SEED_DEMO=1`（首次建库时放一条“示例药”）
  - `DB_PATH=data/medbox.db`
- 表：`medicines`、`events`、`device_state`、`commands`（SQLite 即可）。

---

## 1. 健康检查

`GET /api/health` → `{"ok": true, "version": "0.1.0", "mock_device": true, "tokenhub_mock": false}`

## 2. 药品与计划

### GET /api/medicines
→ `{"ok": true, "items": [{"id": 1, "name": "示例药", "spec": "100mg", "usage": "请按医嘱", "times": ["08:00"], "active": true, "created_at": "..."}]}`

### POST /api/medicines
请求：
```json
{"name": "阿司匹林肠溶片", "spec": "100mg", "usage": "请按医嘱", "times": ["08:00", "20:00"], "active": true}
```
→ 201 `{"ok": true, "item": {...}}`（返回带 id 的完整对象）
校验：name 必填，times 每个必须匹配 `HH:MM`；空 times 允许（只做识别不提醒）。

### PATCH /api/medicines/{id}
请求：`{"active": false}`（也支持 name / spec / usage / times 的局部更新）
→ `{"ok": true, "item": {...}}`；找不到药品返回 404。
- 停用（active=false）后不再参与 `next` 提醒；历史 events 保留；重新启用恢复参与。

### DELETE /api/medicines/{id}
→ `{"ok": true, "deleted": 1}`；相关 events 可保留（记录历史）。

### GET /api/dashboard
返回首页所需：
```json
{
  "ok": true,
  "device": {"id": "medbox-01", "lid": "closed", "online": true, "mode": "mock", "last_seen": "..."},
  "medicines_count": 1,
  "next": {"medicine_id": 1, "name": "示例药", "spec": "100mg", "usage": "请按医嘱", "time": "08:00", "in_minutes": 120},
  "today_events": [{"id": 1, "medicine_id": 1, "type": "taken", "scheduled_at": "...", "created_at": "..."}]
}
```
- `next` 取“当前时间之后最近的 active 药品时间”；跨天按第二天算；没有 active 药品/时间则 `next: null`。
- `mode` 来自 `MOCK_DEVICE`：`mock` 或 `device`。

## 3. 识药（视觉）

`POST /api/vision`，`multipart/form-data`，字段 `file`（jpg/png/webp，≤8MB）。
→ `{"ok": true, "medicine": {"name": "阿司匹林肠溶片", "spec": "100mg", "usage": "每日一次，每次1片"}, "raw": "模型原始文本", "need_confirm": true}`
- 模型返回 JSON 时解析；返回 markdown/解释文字时尽量提取 JSON；解析失败时 `ok: false, error: "...", raw: "..."`。
- 禁止编造看不清的字段；看不清的字段用 `null`；提示词要求“只返回 JSON，不要猜测”。
- 网关只返回结果，不自动写药品库；由 App/Web 人工确认后调 `POST /api/medicines`。
- 不保存上传的原始照片（除非调试开关 `SAVE_UPLOADS=1`，目录 `data/uploads/`）；不把图片内容写日志。

## 4. 语音合成（TTS）与播放

`POST /api/tts` JSON：`{"text": "该吃药了", "voice_id": 402000}`
→ `{"ok": true, "text": "该吃药了", "audio_url": "/api/audio/tts_<id>.mp3"}`
- 文本建议 ≤100 个汉字（模型限制）；超过 100 字时网关截断或分段（优先保证返回可用）。
- 调 TokenHub `/tenlai/ttsproxy/text_to_voice`，拿到 `data.audio_url` 后**下载到 `data/audio/`**，返回本地相对 URL。
- `GET /api/audio/{filename}` 返回音频（`audio/mpeg`），防止路径穿越（只允许 basename、必须存在）。
- 失败：`{"ok": false, "error": "TTS 调用失败..."}`，不返回 key。

## 5. 语音识别（ASR）

`POST /api/asr`，`multipart/form-data`，字段 `file`（wav/mp3/m4a/aac/ogg，≤3MB，≤60s）。
→ `{"ok": true, "text": "该吃药了，阿司匹林一片。"}`
- 调 TokenHub `/tenlai/asrproxy/hy/sentence_recognition`：`model=hy-asr-3.0`，`source_type=1`，`data=<base64>`，`data_len=<原始字节数>`，`voice_encode_format=<扩展名>`；读取 `output.text`。

## 6. 对话（可选）

`POST /api/chat` JSON：`{"message": "今天吃了吗？"}` → `{"ok": true, "reply": "..."}`
- 调 TokenHub `/chat/completions`（`hy4-flash`）；system prompt 限制：不做诊断/剂量建议、不推荐处方、不确定就建议问医生/药师；回答简短。
- 这是 P1/演示增强，不让它阻塞识药/语音/开盖主链路。

## 7. 设备：开盖 / 状态（S3 与 mock 共用）

### POST /api/device/open
请求：`{"reason": "manual", "medicine_id": null}` → `{"ok": true, "command_id": 123}`
- 只入队一条 `open` 命令；不直接控制硬件。
- 若 `MOCK_DEVICE=1`，mock 循环会拉取命令并模拟开盖。

### GET /api/device/command?device_id=medbox-01
→ `{"cmd": "open", "id": 123}` 或 `{"cmd": "none", "id": null}`
- 只返回最老的一条 pending 命令并标记 delivered；同一时刻只取一条。
- S3/真机每 1~2 秒轮询；mock 也走同一逻辑。

### POST /api/device/state
请求：`{"device_id": "medbox-01", "lid": "open", "online": true}` → `{"ok": true}`
- `lid` 允许 `open`/`closed`；`online` 可省略；更新时间 `last_seen`。
- 设备轮询/心跳、按键开盖、舵机到位都上报这个；App 通过 `GET /api/device/state` 看。

### GET /api/device/state
→ `{"ok": true, "device": {"id": "medbox-01", "lid": "closed", "online": true, "mode": "mock", "last_seen": "..."}}`

### Mock 模拟行为
- `MOCK_DEVICE=1` 时启动后台循环：每 0.5s 取 pending 命令；收到 `open` 后设 `lid=open`，`MOCK_OPEN_SECONDS` 秒后自动回 `closed`；在线状态 `online=true`。
- `MOCK_DEVICE=0` 时不自动模拟；由真实 S3 调 `/api/device/command` / `/api/device/state`。

## 8. 提醒与事件

### POST /api/reminders/trigger
请求：`{"medicine_id": 1}`（可省略；省略时选 `next` 的药品；没有则 400）
→ `{"ok": true, "medicine": {...}, "text": "该吃药了，示例药，请按医嘱。", "audio_url": "/api/audio/tts_<id>.mp3"}`
- 生成提醒 TTS（短文本）；写一条 `events.type=reminder`；不自动把药标记为已服。
- 这是“模拟到点提醒”按钮用；手动触发**不占用**自动调度的时段（到点仍会另生成自动提醒）。

### 自动到点提醒（2026-12-24 增补）

- `.env`：`SCHEDULER_ENABLED=1`（默认开）、`SCHEDULER_INTERVAL_SECONDS=15`（最小 5）。
- 网关运行期间，后台每 N 秒检查 active 药品的 `HH:MM`；到点自动生成文本 + TTS，写 `events.type=reminder`；同一药同一天同一时段只生成一次，第二天可再生成；TTS 失败仍保留纯文本提醒（`audio_url` 可为 null）。
- `GET /api/dashboard` 增加 `due_reminders`（只包含今天、status=pending 的自动提醒，按时间升序）：
  `[{"id":1,"medicine_id":1,"name":"示例药","scheduled_time":"08:00","text":"该吃药了，示例药，请按医嘱。","audio_url":"/api/audio/tts_xxx.mp3","status":"pending","created_at":"..."}]`
- `POST /api/reminders/ack` 请求 `{"id": 1}` → `{"ok":true,"id":1,"status":"acked"}`；幂等（已 ack 仍 200）；不存在 404；缺/非法 id 422。ack 只关闭提醒，不等于已服用；已服用仍由 `POST /api/events` `type=taken` 记录（Web 横幅的“已服用”会同时做这两件事）。
- **范围**：只有网关运行且当前分钟在线才会生成（离线错过不补发）；**不推送系统通知**；Web 首页显示横幅；Flutter App 暂未接入；手动 `POST /api/reminders/trigger` 仍可用于演示。

### GET /api/events?limit=50
→ `{"ok": true, "items": [{"id":1,"medicine_id":1,"type":"taken|missed|reminder|opened","scheduled_at":"...","created_at":"..."}]}`

### POST /api/events
请求：`{"medicine_id": 1, "type": "taken", "scheduled_at": "2026-12-24T08:00:00+08:00"}` → `{"ok": true, "item": {...}}`
- `type` 允许 `taken`/`missed`/`reminder`/`opened`；`scheduled_at` 可空；记录时校验 medicine 存在（可空）。

## 9. 静态 Web

- 如果存在 `web/index.html`，`GET /` 返回它；`/api/*` 优先，不能被静态路由遮住。
- Web 用相对路径 `/api/...`，不要硬编码电脑 IP。

## 10. 启动与运行

- 依赖：`fastapi`、`uvicorn`、`httpx`、`python-multipart`；Python 3.12；用 `medbox-gateway/.venv`。
- 启动：`uvicorn app:app --host 0.0.0.0 --port 8000` 或 `start_gateway.bat`。
- 默认数据库 `data/medbox.db`；音频 `data/audio/`；日志不打印 key。
- Windows 防火墙需要允许 8000 入站；手机热点下电脑 IP 可能是 `192.168.43.x`（手机热点网关常见），以 `ipconfig` 为准，App 设置里可改。

## 11. 验收（软件先行，无 S3）

1. `GET /api/health` 200。
2. `POST /api/medicines` 添加药 → `GET /api/dashboard` 有 `next`。
3. `POST /api/vision` 传测试标签图 → 返回药名/规格/用法 JSON，`need_confirm=true`。
4. `POST /api/reminders/trigger` → 返回文本 + `audio_url`；`GET` 该 URL 是音频。
5. `POST /api/device/open` → `GET /api/device/state` 在 mock 下变 `open`，几秒后回 `closed`；`GET /api/events` 有记录。
6. `POST /api/asr` 传测试音频 → 返回识别文本。
7. Web 首页能完成：添加药/看下次吃药/拍照识药/确认保存/提醒播放/开盖/记录。
8. 手机与电脑同一 WiFi，用手机浏览器打开 `http://<电脑IP>:8000` 可操作。
9. 原生 Flutter App 能设置网关 URL、连接、看首页、拍照识药、开盖、记录（APK 可安装）。
10. `TOKENHUB_MOCK=1` 单测不访问外网；真实 key 不出现于任何 App/Web/日志/仓库。
