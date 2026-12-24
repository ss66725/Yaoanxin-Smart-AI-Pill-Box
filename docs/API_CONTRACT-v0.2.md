# AI 药盒接口契约（v0.2）

**日期：2026-12-24**  
在 [`API_CONTRACT.md`](API_CONTRACT-v1.md)（v1，已冻结）基础上增加；旧客户端仍可用，所有新增 `user_id` 都可省略，默认用药人 id=1（“默认用户”）。

## 0. 总约定

- 成功：`{"ok": true, ...}`；失败：HTTP 4xx/5xx + `{"ok": false, "error": "..."}`。
- 用户相关 GET/DELETE 用查询参数 `?user_id=1`；JSON POST/PATCH 在 body 里带 `user_id`（部分接口也接受查询参数）。
- 时间统一返回 `HH:MM`。输入校验会兼容全角冒号/全角数字（如 `08：00`、`２０：３０` → `08:00`、`20:30`）；仍不接受 `8:00` 这类缺前导零写法。
- 多用户目前是**家庭内用药人档案**，不是公网账号系统；仅用于局域网家庭场景，不应直接暴露到公网。
- 健康相关只做“用药记录小结”，**不做诊断、不推荐药/剂量**。

## 1. 用药人

### GET /api/users
→ `{"ok": true, "items": [{"id":1,"name":"默认用户","relation":"本人","created_at":"...","updated_at":null}], "default_user_id":1}`

### POST /api/users
请求 `{"name":"妈妈","relation":"母亲"}`（name 必填、≤50 字；relation ≤50 字）  
→ 201 `{"ok": true, "item": {...}}`

### PATCH /api/users/{id}
请求 `{"name":"妈妈","relation":"家人"}`（都可选）→ `{"ok": true, "item": {...}}`

## 2. 药品 / 软删除回收站

### GET /api/medicines?user_id=1
只返回当前用户**未删除**的药品。

### GET /api/medicines/deleted?user_id=1
→ `{"ok": true, "items": [{...药品字段, "deleted_at":"..."}]}`，最近删除在前。

### POST /api/medicines
body 同 v1，可加 `user_id`；新增药品属于该用药人。

### PATCH /api/medicines/{id}
body 同 v1，可加 `user_id`；若带 `user_id` 必须与药品归属一致，否则 404。

### DELETE /api/medicines/{id}?user_id=1
**软删除**：药品进入回收站，相关 events 保留（药名快照保留）。  
→ `{"ok": true, "deleted": 1}`；不存在/已删除/不属于该用户 → 404。

### POST /api/medicines/{id}/restore?user_id=1
从回收站恢复原药品（原 id、规格、用法、时间、active 状态）→ `{"ok": true, "item": {...}}`。

## 3. Dashboard / Events

- `GET /api/dashboard?user_id=1`：`medicines_count`、`next`、`today_events`、`due_reminders` 均按当前用药人；`device`、`face_checkins` 仍是设备级。
- `GET /api/events?user_id=1&limit=50`：只返回当前用药人的事件；每条新增 `medicine_name`（事件发生时药名快照）和 `user_id`。
- `POST /api/events`：body 可带 `user_id`；`medicine_id` 必须是当前用药人的未删除药品。
- `POST /api/reminders/trigger`：body 可带 `user_id`、`medicine_id`；按当前用药人触发。
- `POST /api/device/open`：body 可带 `user_id`，开盖事件归属该用药人；真实设备 `POST /api/device/state` 从最近一次已下发 open 命令取归属，取不到回落到 user 1。

## 4. AI 对话历史（文字）

### GET /api/chat/messages?user_id=1&limit=100
→ `{"ok": true, "items": [{"id":1,"user_id":1,"role":"user","content":"...","created_at":"..."}]}`  
按时间正序（旧→新）；只存文字，不存原始音频。

### POST /api/chat
请求 `{"message":"...","user_id":1}`（message 1–2000 字）  
→ `{"ok": true, "reply": "...", "user_message_id": 1, "assistant_message_id": 2}`  
用户消息 + AI 回复都会写入当前用药人的历史。

### DELETE /api/chat/messages?user_id=1
清空当前用户对话 → `{"ok": true, "cleared": N}`。

## 5. 用药小结

### GET /api/summary?user_id=1&days=7
`days` 1–90（越界会被限制到 1 或 90），含今天；返回：

```json
{
  "ok": true,
  "user": {"id": 1, "name": "默认用户", "relation": "本人"},
  "days": 7,
  "since": "2026-12-18",
  "until": "2026-12-24",
  "totals": {"taken": 2, "missed": 1, "reminder": 1, "opened": 1},
  "recorded_count": 3,
  "taken_rate": 0.6667,
  "by_medicine": [{"medicine_id": 1, "name": "示例药", "taken": 2, "missed": 1, "reminder": 1, "opened": 1}],
  "daily": [{"date": "2026-12-18", "taken": 0, "missed": 0, "reminder": 0, "opened": 0}],
  "text": "近 7 天……",
  "disclaimer": "仅根据已记录的用药事件汇总，不是医疗诊断、处方或用药建议；数据可能因漏记/误记不完整。"
}
```

- `recorded_count = taken + missed`；`taken_rate = taken / recorded_count`（0–1；没有记录时为 `null`，不是 0）。
- `by_medicine` 只列出有事件的药品；`daily` 每个日期一项。
- 目前是**确定性统计**，不调用 LLM；AI 对话与小结是分开的。

## 6. ESP32 板载摄像头（与 v0.2 合并）

摄像头是 **网关 + Web** 的功能，Flutter App 本版未加入摄像头页面。

### GET /api/camera/snapshot.png
网关从 `BOARD_URL/frame.rgb565` 取一帧 240×240 RGB565 big-endian 原始帧（115 200 字节），转成 PNG 返回：

- 成功：HTTP 200，`image/png`（240×240 RGB，水平翻转以匹配预览方向），`Cache-Control: no-store`；
- 板子不可达/帧长度不对/转换失败：HTTP 502，JSON `{"ok": false, "error": "读取板子画面失败：..."}`。
- 这是实时只读取帧，不写数据库、不写药品/事件；轮询时每次独立取帧，和用药人/聊天/小结无关。

### POST /api/device/medicine_scan
板子抓一帧 → 网关调 `client.vision(png, "image/png")` 识药（与 `/api/vision` 共用同一套 TokenHub 识别，但**不落库**）：

→ `{"ok": true, "medicine": {...}, "raw": "...", "need_confirm": true, "source": "esp32-board"}`

- 只返回建议，不写药品库、不写 events、不保存原图；用户须在 Web 弹窗人工核对后，再用 `POST /api/medicines`（带当前 `user_id`）保存；
- 识别失败/板子读取失败：502 + `ok:false` + `error`（识别失败可能带 `raw`）；
- 不属于某个用药人的数据接口，不需要 `user_id`；保存时由 Web 的当前用药人决定归属。

`BOARD_URL` 是网关本机 `.env` / 环境变量配置（默认 `http://192.168.43.10:8080`），不要写进 App 或 PPT；板子更换 IP 时只改网关配置。

## 7. 数据库迁移（自动）

`init_db()` 启动时自动补齐并保留旧数据：

- 新表：`users`、`chat_messages`；
- `medicines` 加 `user_id`、`deleted_at`；
- `events` 加 `user_id`、`medicine_name`（回填历史药名）；
- `commands`、`scheduled_reminders` 加 `user_id`；
- 旧数据全部归入默认用户 id=1；历史 events 保留。

v0.2 不改 `.env`、不读取/打印 key、不自动调用真实 TokenHub（测试用 `TOKENHUB_MOCK=1`）。
