# AI 智能药盒 · PC 网关（medbox-gateway）

> 公开仓库组件说明：最新总览见根 [README](../README.md)；本文保留网关实现/测试细节。`.env` 不随仓库分发，请从 `.env.example` 复制（默认离线 mock）。

FastAPI + SQLite（标准库 `sqlite3`）实现的局域网网关，严格对应仓库根目录的 [`API_CONTRACT.md`](../docs/API_CONTRACT-v1.md)（v1，已冻结）。

> **v0.2（2026-12-24）：** 当前网关已在 v1 基础上增加多用药人档案（`/api/users`）、按人隔离的药品/事件/提醒、药品软删除与回收站恢复、AI 文字对话历史（`/api/chat/messages`）、确定性“用药小结”（`/api/summary`）、时间输入全角冒号容错，以及并行加入的 ESP32 板载摄像头预览/抓图识药。旧客户端不带 `user_id` 时仍使用默认用药人 id=1。新接口详见 [`API_CONTRACT-v0.2.md`](../docs/API_CONTRACT-v0.2.md)。数据库启动时自动迁移旧库，历史数据归到默认用户；不修改 `.env`。

- 手机/Web/Flutter App 只访问本网关的 `/api/*`，**不直接调用 TokenHub**；TokenHub Key 只保存在本机 `medbox-gateway/.env`（不进仓库/App/日志）。
- 视觉识药、ASR、TTS、对话全部在网关侧调用 TokenHub；任何上游失败都会转成 `{"ok": false, "error": "..."}`，不会把 500 堆栈或 Key 抛给 App。
- 无 S3 时用 `MOCK_DEVICE=1` 的 mock 设备循环模拟开盖/合盖；单测用 `TOKENHUB_MOCK=1` 完全不联网。
- P1 增强的**到点自动提醒**：网关 lifespan 内后台循环在药品 `times` 到点时生成提醒（TTS + events），Web 首页横幅可查看/播放/确认；原手动 `trigger` 保持兼容。

## 目录

```
medbox-gateway/
├─ app.py              FastAPI 应用（全部 /api 端点、静态页、错误处理、Config）
├─ db.py               SQLite 存储：medicines / events / device_state / commands + scheduled_reminders（P1）
├─ scheduler.py        到点自动提醒：后台循环 + 可注入时间的单轮检查（复用 app 文案/TokenHub TTS/落盘）
├─ tokenhub.py         TokenHub 四路调用（httpx，120s）、.env 解析、识药 JSON 解析、本地 mock
├─ mock_device.py      MOCK_DEVICE=1 时的后台设备循环
├─ tests/              pytest：conftest.py + test_gateway.py（接口）+ test_units.py（纯函数/真实调用路径离线验证）+ test_scheduler.py（到点调度/ack/降级/后台循环）
├─ requirements.txt    依赖（fastapi / uvicorn / httpx / python-multipart / pytest）
├─ start_gateway.bat   Windows 一键启动（切到脚本目录，用 .venv 起 uvicorn）
├─ .env / .env.example 本机配置（.env 已被 .gitignore 忽略，禁止提交/外发）
├─ data/               运行时生成：medbox.db、audio/、uploads/（仅调试）
└─ web/                静态前端（由前端同学维护；网关只读，index.html 存在时 GET / 直接返回）
```

## 1. 启动

环境：Windows 10 + Python 3.12，虚拟环境 `medbox-gateway/.venv`（依赖已装好）。

```bat
:: 方式 A：双击，或在 medbox-gateway 目录执行
start_gateway.bat

:: 方式 B：手动
cd /d D:\02_AI\02ai_practice\medbox-gateway
.venv\Scripts\python.exe -m uvicorn app:app --host 0.0.0.0 --port 8000
```

- 电脑浏览器：`http://127.0.0.1:8000/`（`web/index.html` 存在时显示页面；不存在时返回带提示的 JSON）；接口文档：`http://127.0.0.1:8000/docs`。
- 若 `.venv` 缺失（正常不需要重装）：
  `.venv\Scripts\python.exe -m pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple`
- 启动时不会打印任何 Key；日志只含请求行与少量状态信息（mock 循环启停）。

### `.env` 配置项（都是可选的，下面为默认值）

| 变量 | 默认 | 说明 |
|---|---|---|
| `TOKENHUB_BASE_URL` | `https://tokenhub.tencentmaas.com/v1` | TokenHub 的 `/v1` 前缀地址 |
| `TOKENHUB_API_KEY` | 空 | 主 Key；真实模式下缺 Key 时各接口返回 502 + `ok:false`，不会崩 |
| `TOKENHUB_KEY_LANG / _VISION / _ASR / _TTS` | 空 | 可选的分能力 Key，留空回落到 `TOKENHUB_API_KEY` |
| `TOKENHUB_LANG_MODEL` | `hy4-flash` | 对话模型（`/chat/completions`） |
| `TOKENHUB_VISION_MODEL` | `hy4-flash` | 识药模型（`/chat/completions`，`image_url` 用 data URL） |
| `TOKENHUB_ASR_MODEL` | `hy-asr-3.0` | 语音识别模型（Hy ASR 3.0） |
| `TOKENHUB_TTS_MODEL` | `tenlai-tts-v1.0` | 语音合成模型 |
| `TOKENHUB_TTS_VOICE_ID` | `402000` | 默认音色；请求里的 `voice_id` 优先 |
| `MOCK_DEVICE` | `1` | 1=模拟设备（后台循环），0=真实 S3 通过 HTTP 轮询/上报 |
| `MOCK_OPEN_SECONDS` | `4` | mock 开盖后自动合盖的秒数 |
| `TOKENHUB_MOCK` | `0` | 1=四路能力全部返回本地 mock 数据，**完全不联网**（单测/离线演示） |
| `SEED_DEMO` | `1` | 首次建库（DB 文件原本不存在）时插入一条“示例药”（08:00）；删光后重启不会重复插入 |
| `DB_PATH` | `data/medbox.db` | SQLite 路径；相对路径按 `medbox-gateway` 目录解析 |
| `SAVE_UPLOADS` | `0` | 1=调试用，把识药图片 / ASR 音频原件存到 `data/uploads/`；默认不保存 |
| `DEVICE_ID` | `medbox-01` | 可选：设备编号（一般不用改） |
| `BOARD_URL` | `http://192.168.43.10:8080` | ESP32 板载预览 HTTP 服务地址（`GET {BOARD_URL}/frame.rgb565`，240×240 RGB565 big-endian；换热点/IP 时要同步改） |
| `SCHEDULER_ENABLED` | `1` | P1：1=启动到点自动提醒后台循环；0=关闭（单测/临时调试）。未写入 `.env` 时也默认开启 |
| `SCHEDULER_INTERVAL_SECONDS` | `15` | P1：调度检查间隔（秒），最小 5；非法/非有限值回落 15 |

> `.env` 里已有真实 Key 时：**不要**把 `.env` 发到聊天、提交到 Git 或打包进 App；README / 日志 / 测试里均不出现 Key。
> 环境变量优先于 `.env`（`load_dotenv` 不覆盖已有环境变量），因此可以临时 `set TOKENHUB_MOCK=1` 覆盖开关。
> P1 没有修改本机 `.env`：`SCHEDULER_ENABLED` 未配置时默认就是 `1`。要关闭自动提醒，可在 `.env` 手动加 `SCHEDULER_ENABLED=0`；`.env.example` 已补这两个变量的示例值。

## 2. 手机连接（同一 WiFi / 手机热点）

1. 手机与电脑连**同一个 WiFi**，或电脑连**手机开的热点**。
2. 电脑查局域网 IP：`ipconfig`，看无线网卡的 `IPv4 地址`（手机热点下常见 `192.168.43.x`，以实际输出为准）。
3. 首次启动放行 Windows 防火墙的 8000 入站（管理员 PowerShell / CMD）：
   ```bat
   netsh advfirewall firewall add rule name="MedBox Gateway 8000" dir=in action=allow protocol=TCP localport=8000
   ```
   （也可在“Windows Defender 防火墙 → 允许应用通过防火墙”里给 Python 放行；或首次弹窗时勾选“专用网络”。）
4. 手机浏览器打开 `http://<电脑IP>:8000`。手机 App（Flutter）在设置里填同一个地址作为网关 URL。
5. 仅用于局域网演示：**不要**做路由器端口映射 / 公网暴露；网关无登录鉴权，同网段任何人都能访问。
6. 排障：手机打不开先确认同网段（`ping <电脑IP>` 不通就是网络/防火墙问题）、后端是否在跑（电脑上打开 `/api/health`）、路由器是否开了 AP 隔离。

## 3. Mock 与真实设备切换

### 设备（`MOCK_DEVICE`）

- `MOCK_DEVICE=1`（默认，无 S3 时）：
  - 应用启动时开启后台循环：每 0.5s 用与真机相同的队列逻辑取一条 pending 命令（同一时刻只取一条）。
  - 收到 `open`：把设备状态置为 `lid=open`、`online=true`，写一条 `events.type=opened`；`MOCK_OPEN_SECONDS` 秒后自动回到 `lid=closed`；之后持续心跳（`online=true`、刷新 `last_seen`）。
  - 网页/App 点“开盖” → `POST /api/device/open` 入队 → 约 0.5~1s 内看到 `open` → 数秒后自动 `closed`。
- `MOCK_DEVICE=0`（真实 S3）：
  - 网关不自动模拟。S3 每 1~2s 轮询 `GET /api/device/command?device_id=medbox-01`，返回 `{"cmd":"open","id":123}` 或 `{"cmd":"none","id":null}`；取到即标记 delivered，不会重复下发。
  - S3 按键开盖 / 舵机到位后 `POST /api/device/state` 上报 `lid`（`open`/`closed`）、`online`（可省略，视为 true）；网关在 `closed → open` 时记一条 `opened` 事件。
  - 真实设备模式下网关启动时 `online=false`，等设备首次上报后变 `true`；`online` 是设备上报值，不是主动探测。
  - 同一 `device_id` 不要既有 mock 循环又有真机轮询，否则会抢同一条命令。切换 `MOCK_DEVICE` 后重启网关生效。

### TokenHub（`TOKENHUB_MOCK`）

- `TOKENHUB_MOCK=0`（默认）：真实调用 TokenHub（会按量计费，注意额度）。
- `TOKENHUB_MOCK=1`：不创建任何 HTTP 请求，返回固定演示数据：
  - 识药：`{"name":"阿司匹林肠溶片","spec":"100mg","usage":"每日一次，每次1片"}`；
  - ASR：`该吃药了，阿司匹林一片。`；
  - TTS：返回内置的 0.6s 静音 MP3（真实可播放），同样落到 `data/audio/tts_*.mp3`；
  - chat：一句固定提示（演示模式）。
- mock 数据只适合联调 UI/流程，**不能**当作真实识药/语音结果；真实效果必须在 `TOKENHUB_MOCK=0` 下验证。

## 4. 到点自动提醒（P1，网关后台调度）

> P1 增强：只做“到点生成提醒 + 记录”，**不替代人工确认**，不做诊断/自动配药/剂量建议。“已服用”必须由用户在 Web 点击后才会记录。

### 行为

- **何时检查**：`SCHEDULER_ENABLED=1`（默认）时，FastAPI lifespan 启动后台任务 `scheduler.run_scheduler_loop`；启动后立即检查一次，此后每 `SCHEDULER_INTERVAL_SECONDS` 秒（默认 15，最小 5，非法/非有限值回落 15）检查一次**本机本地时间**。mock 设备循环与调度器互不影响。
- **到点判定**：每个 `active=true` 且 `times` 包含当前 `HH:MM` 的药都是候选；同一分钟多个药各自生成；停用药不生成。例：`08:00` 到点时 `times=["08:00","20:00"]` 的早药只生成 08:00 的那一条。
- **去重键**：新表 `scheduled_reminders`，`UNIQUE(medicine_id, scheduled_for)`；`scheduled_for` 是本地计划分钟带时区偏移的 ISO 时间（如 `2026-12-24T08:00:00+08:00`）。同药同分钟无论是 `pending` 还是 `acked` 都只有一条，不会重复写事件；第二天 `scheduled_for` 不同，可再次生成。
- **生成顺序（原子）**：`db.claim_scheduled_reminder` 先 `INSERT OR IGNORE` 占位（`status=pending`、`audio_url=NULL`、提醒文本），并在同一事务写一条 `events(type=reminder, scheduled_at=scheduled_for)`；只有占位成功（`rowcount=1`）的调用方才会继续调用 TTS。因此重复检查、ack 后再检查都不会再次调用 TokenHub；没有到点的分钟也不会调用 TTS。
- **文本**：复用 `normalize_tts_text(build_reminder_text(medicine))`：`该吃药了，{name}，{usage}。`；`usage` 为空则 `该吃药了，{name}。`；TTS 文本超过 100 字符截断（存库的 `text` 就是实际合成文本）。
- **TTS**：复用现有 `TokenHubClient.tts`（`TOKENHUB_MOCK=1` 时是内置 0.6s 静音 MP3，不联网）和 `store_tts_audio` 落盘到 `data/audio/tts_*.mp3`；成功后把 `/api/audio/...` 回填到 `audio_url`。**TTS 或落盘失败不会漏提醒**：保留 `pending` 的纯文本提醒 + `events.reminder`，`audio_url=NULL`，`medbox.scheduler` logger 记一条 warning（不含 key）。
- **未确认/已确认**：`pending` 才出现在 `GET /api/dashboard` 的 `due_reminders`；`POST /api/reminders/ack` 把 `status` 改为 `acked` 并写 `acked_at`。自动提醒本身不会把药标为已服用。
- **手动触发**：`POST /api/reminders/trigger` 保持 v1 语义：生成 TTS、写 `events(type=reminder, scheduled_at=NULL)`、不写 `scheduled_reminders`、不自动标已服。它**不占**自动提醒的时段；到点后调度器仍会按自己的表生成自动提醒。
- **旧库迁移**：`db.init_db` 启动时执行 `CREATE TABLE IF NOT EXISTS scheduled_reminders ...`（以及索引），不会改既有表；已有 `medicines/events/...` 数据保留。

### 表 `scheduled_reminders`

| 字段 | 说明 |
|---|---|
| `id` | 自增主键，ack 请求用的就是它 |
| `medicine_id` | 药品 id |
| `scheduled_for` | 计划分钟，本地时间带偏移（唯一键第二列） |
| `scheduled_time` | `HH:MM` |
| `text` | 提醒文本 |
| `audio_url` | 本地音频相对 URL；TTS 失败/未完成时为 `NULL` |
| `status` | `pending` / `acked`（SQLite CHECK 约束） |
| `created_at` | 生成时的本地时间（带偏移） |
| `acked_at` | 确认时间；未确认为 `NULL` |

### Web 首页

- `dashboard.due_reminders` 为空时横幅隐藏；有数据时在首页 hero **上方**显示醒目横幅：药品名、时间、完整文本。
- 每条提醒：有 `audio_url` 时显示“▶ 播放”（点击后加载共享播放器并播放；播放结束提示确认）；没有音频只显示“暂无语音，请查看上方文字提醒”。
- “✓ 已服用”：`POST /api/events`（`type=taken`，带 `scheduled_at=scheduled_for`）成功后 `POST /api/reminders/ack`；taken 失败不会 ack；taken 成功但 ack 失败时会提示再点“关闭”。“关闭”只 ack，不产生 taken。
- 首页每 15 秒静默刷新 `dashboard`（原 30 秒）；页面不可见/非首页/开盖或模拟提醒进行中/识药弹窗打开时不刷新。横幅内容签名不变时不重建 DOM，不打断播放和键盘焦点。
- 说明：只改 Web 首页；Flutter App 暂不显示横幅/不轮询 `due_reminders`。没有系统通知/推送，手机需打开 Web 首页才能看到。

## 5. 接口列表（前缀 `/api`）

所有 JSON 成功响应含 `"ok": true`；错误统一为 HTTP 4xx/5xx + `{"ok": false, "error": "..."}`（参数校验失败为 422，上游/解析失败为 502，超限为 413）。允许 CORS 全开。时间戳为带本地时区偏移的 ISO 8601。

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/api/health` | `{ok, version:"0.2.0", mock_device, tokenhub_mock}` |
| GET | `/api/medicines` | 药品列表（按 id 升序），`items[]` 含 `id,name,spec,usage,times[],active,created_at` |
| POST | `/api/medicines` | 新增，201。`name` 必填；`times` 每项严格 `HH:MM`（空数组合法，去重保序）；`spec/usage` 可省略；`active` 默认 true |
| DELETE | `/api/medicines/{id}` | 删除并返回 `{"ok":true,"deleted":1}`（不存在 404）；相关 events 保留作历史 |
| GET | `/api/dashboard` | 首页数据：`device{id,lid,online,mode,last_seen}`、`medicines_count`、`next`、`today_events`、`due_reminders`，以及 `last_face_checkin`（最近真实人脸识别，可能为 null）与 `face_checkins`（最近 5 条）；人脸记录独立于用药 events |
| POST | `/api/vision` | multipart 字段 `file`（jpg/png/webp，≤8MB）→ `{ok, medicine:{name,spec,usage}, raw, need_confirm:true}`；解析失败/上游失败：502 + `{ok:false,error,raw}`；不自动写药品库、不保存原图（`SAVE_UPLOADS=1` 除外） |
| POST | `/api/tts` | JSON `{text, voice_id?}` → `{ok,text,audio_url}`；文本规整空白后超过 100 字符截断，返回的 `text` 是实际合成的文本；音频下载保存到 `data/audio/` |
| GET | `/api/audio/{filename}` | 返回 `audio/mpeg`；只允许 basename + 白名单字符，解析后必须位于 `data/audio/`（防路径穿越），不存在 404 |
| POST | `/api/asr` | multipart 字段 `file`（wav/mp3/m4a/aac/ogg，≤3MB）→ `{ok,text}` |
| POST | `/api/chat` | JSON `{message}` → `{ok,reply}`（P1；system prompt 限制不做诊断/剂量/处方建议，简短回答） |
| POST | `/api/device/open` | JSON `{reason?, medicine_id?}`（body 可省略）→ `{ok, command_id}`；只入队，不直接控制硬件 |
| GET | `/api/device/command?device_id=medbox-01` | 取最老的一条 pending 命令并标记 delivered → `{cmd:"open",id}` 或 `{cmd:"none",id:null}` |
| POST | `/api/device/state` | `{device_id?, lid:"open"|"closed", online?}` → `{ok:true}`；更新 `last_seen`；`closed→open` 记一条 `opened` 事件 |
| GET | `/api/device/state` | `{ok, device:{id,lid,online,mode,last_seen}}` |
| POST | `/api/reminders/trigger` | JSON `{medicine_id?}`（body 可省略）；省略时选 `next`，没有则 400；显式 id 不存在 404。成功：`{ok, medicine, text, audio_url}`，同时写一条 `events.type=reminder`；不自动标为已服；TTS 失败返回 502 且不写事件。手动触发不占 `scheduled_reminders`、不影响调度器去重 |
| POST | `/api/reminders/ack` | P1：JSON `{id:int}`（必填）。`pending → acked` 并写 `acked_at`，返回 200 `{ok:true,id,status:"acked"}`；已是 `acked` 幂等返回 200（不覆盖首次 `acked_at`）；提醒不存在 404 `{ok:false,error:"提醒不存在"}`；缺 `id`/类型错误 422。只改提醒状态，不写 `taken` 事件 |
| GET | `/api/camera/snapshot.png` | 从 `BOARD_URL/frame.rgb565` 取当前 240×240 RGB565 big-endian 帧（校验 115200 字节）→ **左右翻正**后返回 `image/png`；`Cache-Control: no-store`；板子失败/长度异常返回 502 JSON |
| POST | `/api/device/medicine_scan` | 板子抓图 → 翻正 PNG → TokenHub `client.vision` → `{ok, medicine:{name,spec,usage}, raw, need_confirm:true, source:"esp32-board"}`；**不写药品库、不写 events、不保存原图**；模型/板子失败 502 JSON |
| POST | `/api/device/checkin` | 板子上报人脸识别事件 JSON `{device_id?, face_id, name, similarity}`（相似度 0..1、face_id 1..9999、name ≤64）；写入 `face_checkins`，**不创建用药事件** |
| GET | `/api/device/checkins?limit=20&device_id=` | 最新在前的人脸识别记录 `items[]`（`id,device_id,face_id,name,similarity,created_at`） |
| GET | `/api/events?limit=50` | 最新在前；`limit` 夹在 1..500；`items[]` 含 `id,medicine_id,type,scheduled_at,created_at` |
| POST | `/api/events` | `{medicine_id?, type:"taken"|"missed"|"reminder"|"opened", scheduled_at?}`；给了 `medicine_id` 就必须存在（否则 400）；可空 |
| GET | `/` | `web/index.html` 存在则返回页面，否则返回 JSON 提示 |
| GET | `/{path}` | `web/` 内静态资源（`/app.js`、`/style.css` 等，只读且限制在 `web/` 内）；未知 `/api/*` 一律 JSON 404 |

### 计算口径

- **`next`**：只看 `active=true` 且有合法 `times` 的药品；以“当前分钟”为基准，等于当前分钟算 `in_minutes=0`，已过则按明天；并列取 `medicine_id` 更小、再取时间更早者。没有则 `next=null`。返回 `{medicine_id,name,spec,usage,time,in_minutes}`。
- **提醒文案**：`该吃药了，{name}，{usage}。`；`usage` 为空时省略（`该吃药了，{name}。`）；超出 TTS 100 字符会截断。
- **音频文件名**：`tts_<日期时间>_<随机>.mp3`，`audio_url` 形如 `/api/audio/tts_20261223_232000_ab12cd34.mp3`；音频文件不自动清理，可手动清空 `data/audio/`。
- **事件顺序**：`/api/events` 与 `today_events` 均为最新在前；`scheduled_at` 原样保存调用方给的字符串，不参与排序。
- **`due_reminders`**：仅 `scheduled_reminders.status='pending'` 且 `substr(scheduled_for, 1, 10)` 等于本地今天；按 `scheduled_for, scheduled_time, id` 升序；字段含 `id, medicine_id, name, scheduled_for, scheduled_time, text, audio_url, status, created_at, acked_at`（`name` 取当前药品名，药品已删除时为空串）。昨天的 pending 不会出现在今天首页。

### TokenHub 真实调用路径（已按 `test_tokenhub.py` 实测形状组装）

| 能力 | 请求 | 关键参数 | 读取 / 落盘 |
|---|---|---|---|
| 对话 | `POST {BASE}/chat/completions` | `model=hy4-flash`、`messages=[system,user]`、`max_tokens=512`、`temperature=0.2` | `choices[0].message.content` |
| 识药 | `POST {BASE}/chat/completions` | `model=hy4-flash`、`max_tokens=512`、`temperature=0`；`content=[text, image_url(data:<mime>;base64,...)]`；提示词要求“只返回 JSON、看不清写 null、禁止猜测” | `choices[0].message.content` → 提取/解析 JSON（纯 JSON、markdown 代码块、夹带解释文字均可）；失败返回 `raw` |
| ASR | `POST {BASE}/tenlai/asrproxy/hy/sentence_recognition` | `model=hy-asr-3.0`、`source_type=1`、`data=<base64>`、`data_len=<原始字节数>`、`voice_encode_format=<扩展名>` | `output.text` |
| TTS | `POST {BASE}/tenlai/ttsproxy/text_to_voice` | `model=tenlai-tts-v1.0`、`text`、`voice_setting{voice_id,speed:1,volume:0}`、`audio_setting{sample_rate:16000}`、`output_format=mp3` | `data.audio_url` → 用 httpx **不带 Authorization** 下载（防止把 Key 发给临时音频地址）→ 保存到 `data/audio/` |

- 所有真实 HTTP 用 `httpx`，超时 120s（连接超时 15s）；`video/audio/image` 不写日志；错误信息里的 Key 会被替换为 `***`。
- 分能力 Key：`TOKENHUB_KEY_LANG / _VISION / _ASR / _TTS`，未配置时回落到 `TOKENHUB_API_KEY`。

## 6. 测试

```bat
cd /d D:\02_AI\02ai_practice\medbox-gateway
.venv\Scripts\python.exe -m pytest -q
```

- 当前结果：**135 passed**（约 17 秒；含 P1 调度、v0.2 多用药人和 40 个板载摄像头离线用例；仅 Starlette TestClient 的一条“httpx 将被 httpx2 替代”的弃用警告）。
- 测试全部在 `tests/conftest.py` 里强制：`TOKENHUB_MOCK=1`、`MOCK_DEVICE=1`、`SEED_DEMO=0`、`SCHEDULER_ENABLED=0`（单测默认不启动自动调度后台循环）、`TOKENHUB_API_KEY` 用假占位符、清空分能力 Key 变量、`TOKENHUB_BASE_URL` 指向不可达本地端口；每个用例用临时 DB / 音频 / web 目录（`tmp_path`），**不访问外网、不调用真实 TokenHub、不读取 .env 里的真实 Key**。
- `tests/test_gateway.py` 覆盖：health、药品 CRUD 与校验、dashboard/next/跨天/停用药、seed 规则、vision mock 与文件校验（类型/空/超限/失败带 raw）、TTS + 音频下载 + 文案截断 + 路径穿越防护、ASR mock 与校验、chat、提醒触发（显式/省略/失败）、events 校验/排序/limit、mock 设备 `open → 自动 closed` 全流程、无 mock 的命令队列与状态上报、静态页与 `/api` 优先、错误格式、CORS、占位 Key 不出现在任何响应。
- `tests/test_board_camera.py` 覆盖：RGB565 big-endian → PNG（含左右翻正）、合成 240×240 帧、坏长度/坏尺寸；`GET /api/camera/snapshot.png` 成功、配置地址、板子超时/非 200/长度异常 502；`POST /api/device/medicine_scan` 走 mock TokenHub、传给 vision 的确为翻正 PNG、不写药品库/events/不存原图、模型失败/板子失败 502；前端预览/按钮静态标记。测试用 `BOARD_URL=http://127.0.0.1:9` 或 monkeypatch，不访问真实板子、真实 TokenHub。
- `tests/test_units.py` 覆盖：识药文本解析（纯 JSON / ```json / 夹带说明 / null / 数字 / 花括号干扰）、`.env` 解析、环境变量布尔、`compute_next_dose`（同分钟、并列、跨天、停用）、提醒文案、TTS 截断、时间校验；并用 `httpx.MockTransport` **离线**走通 chat / vision / ASR / TTS 的真实 payload 组装、解析、下载、超时、HTTP 错误、Key 脱敏等路径。
- `tests/test_scheduler.py` 覆盖：`due_medicines` 纯函数、间隔下限/默认值与 `Config.from_env` 的 `SCHEDULER_*` 读取；固定时间下同分钟多药生成、同分钟重复不再调 TTS、ack 后同分钟不重复、第二天可再生成、停用药不提醒；TTS 失败仍生成文本提醒和 `events.reminder` 并记录 warning、重试不重复；`dashboard.due_reminders` 只含今天 pending 且按时间升序、ack 后消失、重复 ack 幂等、404/422；手动 trigger 不占调度时段且 mock 音频可下载；lifespan 后台循环（注入 `08:00:05`、间隔 5s）自动生成 due、mock 音频可下载、ack 后下一轮不重复且 TTS 只调用一次；旧库自动补建新表且数据不丢。
- 测试临时文件优先写系统临时目录；若当前环境系统临时目录不可写，则回退到仓库根 `.tmp/medbox-gateway-tests/`（不写入 `medbox-gateway/` 源码目录）。
- 调度用例的时间注入：`scheduler.run_due_reminders(..., now=固定时间)`，后台循环用 `Config.from_env(..., scheduler_enabled=True, scheduler_clock=lambda: 固定时间)`；naive 时间按本机本地时区解释。生产不设置 `scheduler_clock`。

手动冒烟（不花钱，`TOKENHUB_MOCK=1`；PowerShell）：

```powershell
cd D:\02_AI\02ai_practice\medbox-gateway
$env:TOKENHUB_MOCK = "1"
$env:DB_PATH = "data/smoke_mock.db"   # 可选用独立库，避免动到正式 data/medbox.db
.venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 8000
```

```powershell
# 另开一个窗口
Invoke-RestMethod http://127.0.0.1:8000/api/health
Invoke-RestMethod -Method Post http://127.0.0.1:8000/api/medicines -ContentType 'application/json' -Body '{"name":"阿司匹林肠溶片","spec":"100mg","usage":"请按医嘱","times":["08:00","20:00"],"active":true}'
Invoke-RestMethod http://127.0.0.1:8000/api/dashboard
Invoke-RestMethod -Method Post http://127.0.0.1:8000/api/device/open -ContentType 'application/json' -Body '{"reason":"manual"}'
# 等 1 秒看 /api/device/state 的 lid=open，再过 MOCK_OPEN_SECONDS 秒回到 closed
```

> 真实 API 手工 smoke（`TOKENHUB_MOCK=0`）会按量计费、消耗额度，不是单测必需项；做之前先确认账号免费额度/后付费设置，别循环调用大文件。

## 7. 已知限制

- **到点提醒只在网关运行时生效**：`SCHEDULER_ENABLED=1` 且网关进程存活、处于该分钟才会生成；网关 08:00 没启动，之后不会补发 08:00 的提醒（设备休眠/进程退出同理）。**不推送系统通知**：Web 需打开首页（每 15 秒刷新）才能看到横幅；手机锁屏或 App（Flutter）暂未显示该横幅/通知。
- **仅 Web 人工确认**：`due_reminders` 横幅目前只做在 Web 首页，App 未接入；自动提醒不会自动把药标为已服，“已服用”是用户点击后写的一条 `taken` 事件，不能替代医生/药师意见或真实服药确认（P1 增强，不替代人工确认/原 v1 手动流程）。
- **只展示当天待确认**：dashboard 只查本地今天 `pending`；前一天未确认的会留在 `scheduled_reminders`（`pending`）但不再显示，也不会自动清理。
- **TTS 降级/进程中断**：TTS 或落盘失败会留下 `audio_url=NULL` 的文本提醒，且不会自动重试 TTS；占位发生在 TTS 之前，若合成/落盘过程中进程退出，该条保留为纯文本提醒（不会自动补合成）。手动 `trigger` 的失败行为仍是 502 且不写事件（v1 兼容）。同一轮到点的多个药按顺序串行调用 TTS，上游很慢或超时（httpx 默认 120 秒）会拖长本轮（同分钟其他药仍会继续生成，但后续分钟检查/横幅出现可能延后）。调度检查/实时性为分钟级：最多一个检查间隔 + Web 刷新间隔的延迟。
- **手动“模拟提醒”不占时段**：它只写 `events(type=reminder, scheduled_at=NULL)`；若在计划时间附近既点手动又到点，会看到手动 + 自动两条提醒，这是为了保持 v1 “手动触发不写 scheduled_reminders”的兼容语义。
- **ASR 时长未校验**：只校验扩展名与 ≤3MB，不解析音频时长；请调用方保证 ≤60s。图片/音频仅按扩展名/content-type 判断类型，不做解码校验。
- **TokenHub 真实效果依赖账号与模型**：超时/限流/额度不足都会返回 502 + `ok:false`，不自动重试；长文本、复杂标签图的识别准确率需人工复核（`need_confirm` 恒为 true，不做诊断/自动配药/自动剂量）。
- **mock 数据是固定的**，仅用于联调；TTS mock 是静音 MP3。
- **单进程**：mock 设备循环与到点调度器都在 lifespan 中启动，请只用单 worker（默认即是；不要加 `--workers 2+`）。SQLite 适合单机演示，非高并发。
- **设备在线状态**是上报值：真实设备停止上报不会自动变离线；`GET /api/device/state` 只反映最近一次上报。
- **无鉴权**：`/api/*`、音频文件、静态页都不需要登录，仅限可信局域网演示；不要暴露公网。`data/audio/` 下的文件知道文件名即可访问。
- 药品暂不支持修改（PUT/PATCH）：需要改时间/用法时删除后重建；删除药品保留历史 events。
- TTS 音频、SQLite 数据不会自动清理；`SAVE_UPLOADS=1` 仅调试时打开，记得清理 `data/uploads/`。
- `POST /api/chat` 是 P1 增强，不阻塞识药/语音/开盖主链路；模型回答不能作为医疗建议。
- `/api/tts` 的 100 字符上限按 Python 字符数计算（不是严格意义的“汉字数”）。
- **ESP32 预览是轮询快照**：网页约每 1.3 秒请求一次，不是连续视频流；板子不在线/换热点时预览与 `medicine_scan` 会 502，先在 `.env` 改 `BOARD_URL` 并确认同热点。当前板子 IP/热点为开发配置，且 `BOARD_URL` 默认值指向本次实测板子 `192.168.43.10:8080`。
- **人脸打卡 ≠ 已服药**：`face_checkins` 与 `events` 分开；`last_face_checkin` 只表示最近一次识别上报，不会自动创建 `taken`。无活体检测，仅演示级身份提醒。
- **药盒识药仅建议**：`/api/device/medicine_scan` 不自动保存药品/不写用药事件；仅在 240×240 清晰正面时可读，结果必须人工核对。
