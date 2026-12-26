# AI 智能药盒 · PC 网关（medbox-gateway）

FastAPI + SQLite（标准库 `sqlite3`）实现的局域网网关：v1 对应 [`API_CONTRACT.md`](../API_CONTRACT.md)（已冻结），v0.2 对应 [`API_CONTRACT-v0.2.md`](../API_CONTRACT-v0.2.md)，2026-12-25 又增补了三仓舵机 / 环境 / 按键确认 / 语音入口（见第 5 节）。

> **2026-12-26 晚最终舵机标定（以此为准）**：`SERVO_OPEN_DEFAULT_ANGLE=180`、`SERVO_CLOSE_DEFAULT_ANGLE=135`；三仓实机确认开 135°→180°、关 180°→135°。下方更早「傍晚/本轮」记录中的 90°/0° 是当时历史值；串口直调 `x<slot> <angle>` 见固件 README。
>
> **2026-12-26 v1.4.3 App 整合（全量 `pytest` 225 passed）：**
> - App 升级到队友 v1.4.3+2006：后台系统闹钟（每日到点 + 漏服自查，Android AlarmManager）、真实 IANA 时区修复、设备信息移至设置、首页重排、滚轮时间选择、药品编辑/仓位/仓位改名等全部保留。
> - 网关 dashboard 新增 `missed_grace_seconds`（= 配置 `MISSED_GRACE_SECONDS` 的整数值，当前演示 60 秒），供 App 安排“漏服自查”系统提醒；此前 App 取不到会默认 600，与网关 60 秒不一致。其余接口兼容。
> - 我们的开盖抓拍/已服用/漏服/环境告警/语音播报 + 到点自动开药仓/按确认按钮自动关药仓（`SERVO_AUTO=1`）全部保留。
>
> **2026-12-26 傍晚（仓位自动联动）— 全量 `pytest` 223 passed：**
> - `SERVO_AUTO=1`（默认开）：调度器到点生成提醒时，先入队 `servo` 命令打开该药 `slot` 对应药仓（默认 90°），随后下发合并后的提醒语音「{仓位名}已打开。该吃药了，{药名}…」；不再额外多发一条舵机语音。
> - 按确认按钮（`POST /api/device/confirm_taken`）成功写 taken 后：入队 `servo` 命令关闭该药所在药仓（默认 0°），随后语音播报「已成功服药，{药名}。{仓位名}已关闭。」。
> - 手动 `/api/device/servo` 开/关仍按旧逻辑播报「{仓位名}已打开/已关闭」；旧 `open` 播报「药盒盖已打开」。
> - 新增 `tests/test_med_slot_flow.py`（2 个）；`SERVO_AUTO=0` 可关闭自动联动（旧单测默认关闭）。
> - **未真机验证**：板子当前未连上网关（固件只连热点 `OnePlus Turbo 6 5ACE`，电脑在 `SZPT-WL-GUEST`），真实舵机开合/功放播报需接回旧热点后验收；单测（mock TTS）已验证命令入队与文案。
>
> **2026-12-26 本轮（仓位字段 / 仓位命名 / 播报）— 全量 `pytest` 221 passed：**
> - **药品仓位**：`medicines` 新增 `slot INTEGER NOT NULL DEFAULT 1`（1=左仓/2=中仓/3=右仓）；旧库启动自动 `ALTER TABLE` 补列，旧药统一归 1 号仓；`POST /api/medicines`、`PATCH /api/medicines/{id}` 接受 `slot`（非 1/2/3 返回 400/422），`GET /api/medicines` 等读取自动带 `slot`。
> - **仓位名称**：新表 `slot_names`（默认 左仓/中仓/右仓）；新增 `GET /api/slot_names` → `{ok:true, items:[{slot,name}]}` 与 `PUT /api/slot_names`（`{items:[{slot,name}]}`，必须同时给 1/2/3、名称非空且 ≤20 字、slot 不重复）；dashboard 新增 `slot_names`；旧库/缺省回落默认名。
> - **开仓播报**：`POST /api/device/servo` 的 PCM 语音播报（`servo_open`/`servo_close`）改用 `slot_names` 当前名称，例如“降压药已打开。”；默认仍是“左仓已打开。”；旧 `/api/device/open` 播报改为“药盒盖已打开。”；`SERVO_VOICE`/`ENV_VOICE_ALERT` 开关、环境越界语音与告警逻辑不变。
> - **测试**：新增 `tests/test_med_slots.py` 与自定义仓位名播报用例；`pytest -q tests` = **221 passed, 1 warning**。
> - **未做/未验**：到点自动开对应药仓联动未接调度器；播报已用 mock TTS 验证入队与文案，真实功放尚未在本轮真机验收。

> **v0.2（2026-12-24）：** 当前网关已在 v1 基础上增加多用药人档案（`/api/users`）、按人隔离的药品/事件/提醒、药品软删除与回收站恢复、AI 文字对话历史（`/api/chat/messages`）、确定性“用药小结”（`/api/summary`）、时间输入全角冒号容错，以及并行加入的 ESP32 板载摄像头预览/抓图识药。旧客户端不带 `user_id` 时仍使用默认用药人 id=1。新接口详见 [`API_CONTRACT-v0.2.md`](../API_CONTRACT-v0.2.md)。数据库启动时自动迁移旧库，历史数据归到默认用户；不修改 `.env`。
>
> **2026-12-25 增补（设备控制/环境/语音）：** 新增 `POST /api/device/servo`、`POST+GET /api/device/servo_state`、`POST /api/device/confirm_taken`（单用户、`request_id` 幂等）、`POST+GET /api/device/environment`（DHT11 阈值、只在状态迁移写告警）、`POST /api/device/voice_ask`（ASR→chat→PCM TTS）；`GET /api/device/command` 兼容旧 `open` 并新增 `servo`（带 `slot/action/angle`）；`/api/audio` 支持 `.pcm`；dashboard 新增 `servo_states` / `environment` / `environment_alerts`。全量 `pytest` **186 passed**。这些接口**已实现但未与真板联调**（见第 7 节）。
>
> **2026-12-26 增补（对话来源）：** `chat_messages` 新增 `source` 列（`text`=手机文字输入，`voice`=板载语音：触摸+麦克风+功放），旧库启动自动补列、旧记录为 `text`；`GET /api/chat/messages` 每条带 `source`；`POST /api/chat` 仍记 `text`；`POST /api/device/voice_ask` 成功记 `voice`，并支持可选 multipart `user_id`（仅支持 1）且响应补 `user_id`。全量 `pytest` **199 passed**。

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
| `BOARD_URL` | `http://10.164.233.157:8080` | ESP32 板载预览 HTTP 服务地址（`GET {BOARD_URL}/frame.rgb565`，240×240 RGB565 big-endian；换热点/IP 时要同步改） |
| `SCHEDULER_ENABLED` | `1` | P1：1=启动到点自动提醒后台循环；0=关闭（单测/临时调试）。未写入 `.env` 时也默认开启 |
| `SCHEDULER_INTERVAL_SECONDS` | `15` | P1：调度检查间隔（秒），最小 5；非法/非有限值回落 15 |
| `ENV_TEMP_MIN_C` | `2` | DHT11 环境阈值：温度下限（℃）。低于它算告警；上下限写反了会自动对调 |
| `ENV_TEMP_MAX_C` | `30` | DHT11 环境阈值：温度上限（℃）。高于它算告警 |
| `ENV_HUMIDITY_MIN_PCT` | `20` | DHT11 环境阈值：湿度下限（%）。低于它算告警 |
| `ENV_HUMIDITY_MAX_PCT` | `70` | DHT11 环境阈值：湿度上限（%）。高于它算告警 |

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
| GET | `/api/dashboard` | 首页数据：`device{id,lid,online,mode,last_seen}`、`medicines_count`、`next`、`today_events`、`due_reminders`，以及 `last_face_checkin`（最近真实人脸识别，可能为 null）与 `face_checkins`（最近 5 条）；人脸记录独立于用药 events。**新增**：`servo_states`（固定 1..3 三仓）、`environment`（未上报时为 `null`，否则含扁平的 `temp_c/humidity_pct/updated_at/alert/reasons` + `latest` + `thresholds`）、`environment_alerts`（最近 5 条告警/恢复记录）。旧键一个都没删 |
| POST | `/api/vision` | multipart 字段 `file`（jpg/png/webp，≤8MB）→ `{ok, medicine:{name,spec,usage}, raw, need_confirm:true}`；解析失败/上游失败：502 + `{ok:false,error,raw}`；不自动写药品库、不保存原图（`SAVE_UPLOADS=1` 除外） |
| POST | `/api/tts` | JSON `{text, voice_id?}` → `{ok,text,audio_url}`；文本规整空白后超过 100 字符截断，返回的 `text` 是实际合成的文本；音频下载保存到 `data/audio/` |
| GET | `/api/audio/{filename}` | `.mp3` 返回 `audio/mpeg`，`.pcm` 返回 `audio/L16`（裸 16-bit 小端单声道，s16le）；只允许 basename + 白名单字符 + `.mp3/.pcm` 扩展名，解析后必须位于 `data/audio/`（防路径穿越），不存在 404 |
| POST | `/api/asr` | multipart 字段 `file`（wav/mp3/m4a/aac/ogg，≤3MB）→ `{ok,text}` |
| GET | `/api/chat/messages?user_id=&limit=100` | 当前用药人的聊天历史，`items` 按 id 升序（最近 `limit` 条，夹在 1..500）；每条 `{id,user_id,role,content,created_at,source}`，`source` 为 `text`（手机文字 `/api/chat`）或 `voice`（板载语音 `/api/device/voice_ask`），旧记录默认 `text` |
| DELETE | `/api/chat/messages?user_id=` | 清空当前用药人的聊天历史 → `{ok, cleared}`；不影响其他用药人 |
| POST | `/api/chat` | JSON `{message, user_id?}` → `{ok,reply,user_message_id,assistant_message_id}`（P1；system prompt 限制不做诊断/剂量/处方建议，简短回答）；`user_id` 沿用多用药人校验（缺省 1）；成功后写 user+assistant 两条聊天记录，`source="text"` |
| POST | `/api/device/open` | JSON `{reason?, medicine_id?}`（body 可省略）→ `{ok, command_id}`；只入队，不直接控制硬件 |
| GET | `/api/device/command?device_id=medbox-01` | 取最老的一条 pending 命令并标记 delivered。`cmd="open"` 严格返回 `{cmd:"open",id}`（不多带字段）；`cmd="servo"` 额外带 `slot/action/angle`；无命令严格 `{cmd:"none",id:null}` |
| POST | `/api/device/state` | `{device_id?, lid:"open"|"closed", online?}` → `{ok:true}`；更新 `last_seen`；`closed→open` 记一条 `opened` 事件 |
| GET | `/api/device/state` | `{ok, device:{id,lid,online,mode,last_seen}}` |
| POST | `/api/device/servo` | 三仓舵机命令入队：JSON `{slot:1|2|3, action:"open"|"close", angle?:0..180}`。`open` 默认 180°、`close` 默认 135°，显式 `angle` 优先 → `{ok:true, command_id}`；非法 `slot/action/angle` 400。只排队不直接控制硬件（mock 循环不会领走它） |
| POST | `/api/device/servo_state` | 设备上报舵机状态：JSON `{device_id?, states:[{slot, state:"open"|"closed", angle?}]}`，可只报部分仓（未报的仓不变）；省略 `angle` 时按状态取 180/135。重复 `slot`、越界、非法 `state` 一律 400 → `{ok:true}` |
| GET | `/api/device/servo_state?device_id=` | 固定返回 1..3 三仓 `items:[{slot,state,angle,updated_at}]`；从未上报的仓为 `closed / 135 / null` |
| POST | `/api/device/confirm_taken` | 按键确认已服用（**仅单用户**）：JSON `{device_id?, face_id?, user_id?, medicine_id?, request_id?}`。`face_id`/`user_id` 只支持 1（省略即 1；给别的值 400 + 中文说明）。药品选择：显式 `medicine_id`（校验属主，非法 404）→ 当天最早的 pending 到点提醒（用它的 `medicine_id/scheduled_for` 并 ack 该提醒）→ `compute_next_dose` 的下一份 active 药（`scheduled_at=null`）→ 都没有则 404。写一条 `events.type=taken`，返回 `{ok, item, medicine_id, medicine_name, message}`；带 `request_id` 时按 `device_id+request_id` 幂等，重复请求回放首次结果、不重复写事件 |
| POST | `/api/device/environment` | DHT11 上报：JSON `{device_id?, temp_c, humidity_pct}`（合法范围 -40..80℃ / 0..100%）；超阈值时**只在正常→告警（或首次越界）**写一条 `environment_alerts(kind="alert")`，恢复正常时写一条 `kind="recovered"`，避免每 2 秒刷屏。返回 `{ok, alert, newly_alert, reasons[], thresholds{}, latest{}}` |
| GET | `/api/device/environment?device_id=&limit=20` | `{ok, latest\|null, thresholds, alerts[]}`；`alerts` 最新在前（`limit` 夹在 1..200），每条含 `kind/temp_c/humidity_pct/reasons[]/message/created_at` |
| POST | `/api/device/voice_ask` | 语音入口（板子按一下说一句）：multipart 字段 `file`（wav/mp3/m4a/aac/ogg，≤3MB，沿用 ASR 校验）+ 可选文本字段 `user_id`（缺省 1；目前仅支持 1，否则 400 `当前仅支持单用户 user_id=1，多用户映射待实现`）→ `client.asr` → `client.chat` → `client.tts_pcm(reply, 16000)` → 存 `data/audio/tts_*.pcm`，返回 `{ok, user_id, text, reply, audio_url, sample_rate:16000, channels:1, sample_format:"s16le"}`；任一步失败按现有约定 502 + `{ok:false,error,raw}`（识别为空 400）。整链成功后写 user+assistant 两条聊天记录，`source="voice"`、归属该 `user_id` |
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
- **舵机角度**：`open` 不传 `angle` 按 180°、`close` 不传按 135°（2026-12-26 晚最终标定）；显式 `angle` 优先（0..180 整数）。`commands.payload` 存 `{"slot","action","angle"}`；命令 payload 损坏/缺失时按 `slot=1 / close / 135°` 下发，避免板子乱转。
- **`confirm_taken` 的药品优先级**：显式 `medicine_id`（必须属于当前用药人）→ 当天最早的 pending `scheduled_reminders`（用它记录的 `medicine_id` 与 `scheduled_for`，并同时 ack 这条提醒）→ `compute_next_dose` 的下一份 active 药（`scheduled_at=null`）→ 404。`user_id` 与 `face_id` 目前只支持 1（多用户映射未实现）。
- **环境告警只在“状态迁移”时落库**：每条读数都会进 `environment_readings`，但 `environment_alerts` 只在“正常→告警（或首次越界）”写 `kind=alert`、在“告警→正常”写 `kind=recovered`；持续越界不会每 2 秒刷一条。`alert` 表示本条读数是否越界，`newly_alert` 表示这次是否新写了 alert 记录。
- **PCM 音频**：`/api/device/voice_ask` 返回的 `.pcm` 是**裸 16-bit 小端、单声道、16000Hz**（无 WAV 头），文件名 `tts_<日期时间>_<随机>.pcm`；板子可按固定格式直接写 I2S（MAX98357），不需要再解析容器。
- **对话来源**：`chat_messages.source` 只有 `text`（手机文字 `POST /api/chat`）和 `voice`（板载语音 `POST /api/device/voice_ask`）两种，一对 user/assistant 记录同来源；旧库启动时 `_ensure_column` 自动补 `source TEXT NOT NULL DEFAULT 'text'`，旧记录和缺省写入都是 `text`。

### 新增表（三仓舵机 / 环境 / 幂等）

都是 `CREATE TABLE IF NOT EXISTS`，旧库启动时自动补建（`commands` 还会自动 `ALTER TABLE` 补 `payload` 列），不需要手工改库。

| 表 | 关键字段 | 说明 |
|---|---|---|
| `commands`（新增列） | `payload TEXT` | 舵机等命令的附加参数 JSON；旧行为 `NULL` |
| `servo_states` | `device_id, slot, state, angle, updated_at`，主键 `(device_id, slot)` | 三仓舵机最后一次上报的状态；没上报过的仓不落行，接口层补默认值 |
| `environment_readings` | `device_id, temp_c, humidity_pct, created_at` | 每条温湿度读数（用于 `latest`）；每台设备只保留最近 5000 条，避免 2 秒一条把库撑大（`latest`/告警不受影响） |
| `environment_alerts` | `device_id, kind(alert/recovered), temp_c, humidity_pct, reasons, created_at` | 只记状态迁移，避免刷屏 |
| `device_requests` | `device_id, request_id, kind, response, created_at`，唯一键 `(device_id, request_id)` | `confirm_taken` 幂等：重复请求直接回放首次响应 |

### TokenHub 真实调用路径（已按 `test_tokenhub.py` 实测形状组装）

| 能力 | 请求 | 关键参数 | 读取 / 落盘 |
|---|---|---|---|
| 对话 | `POST {BASE}/chat/completions` | `model=hy4-flash`、`messages=[system,user]`、`max_tokens=512`、`temperature=0.2` | `choices[0].message.content` |
| 识药 | `POST {BASE}/chat/completions` | `model=hy4-flash`、`max_tokens=512`、`temperature=0`；`content=[text, image_url(data:<mime>;base64,...)]`；提示词要求“只返回 JSON、看不清写 null、禁止猜测” | `choices[0].message.content` → 提取/解析 JSON（纯 JSON、markdown 代码块、夹带解释文字均可）；失败返回 `raw` |
| ASR | `POST {BASE}/tenlai/asrproxy/hy/sentence_recognition` | `model=hy-asr-3.0`、`source_type=1`、`data=<base64>`、`data_len=<原始字节数>`、`voice_encode_format=<扩展名>` | `output.text` |
| TTS | `POST {BASE}/tenlai/ttsproxy/text_to_voice` | `model=tenlai-tts-v1.0`、`text`、`voice_setting{voice_id,speed:1,volume:0}`、`audio_setting{sample_rate:16000}`、`output_format=mp3` | `data.audio_url` → 用 httpx **不带 Authorization** 下载（防止把 Key 发给临时音频地址）→ 保存到 `data/audio/` |
| TTS（PCM，给板子） | `POST {BASE}/tenlai/ttsproxy/text_to_voice` | 同上，但 `output_format=pcm`、`audio_setting{sample_rate}`（16000 默认，可选 8000/16000/24000） | `data.audio_url` 下载；也兼容上游直接给 `data.audio` 的 base64 内联 → 保存为 `data/audio/tts_*.pcm`（16-bit/16k/单声道，板子直接喂 I2S） |

- 所有真实 HTTP 用 `httpx`，超时 120s（连接超时 15s）；`video/audio/image` 不写日志；错误信息里的 Key 会被替换为 `***`。
- 分能力 Key：`TOKENHUB_KEY_LANG / _VISION / _ASR / _TTS`，未配置时回落到 `TOKENHUB_API_KEY`。

## 6. 测试

```bat
cd /d D:\02_AI\02ai_practice\medbox-gateway
.venv\Scripts\python.exe -m pytest -q
```

- 当前结果：**199 passed**（2026-12-26；含 P1 调度、v0.2 多用药人、40 个板载摄像头离线用例、三仓舵机/按键确认/环境阈值/语音入口、首页三仓与温湿度卡片静态用例，以及 11 个对话来源用例；仅 Starlette TestClient 的一条“httpx 将被 httpx2 替代”的弃用警告）。
- 测试全部在 `tests/conftest.py` 里强制：`TOKENHUB_MOCK=1`、`MOCK_DEVICE=1`、`SEED_DEMO=0`、`SCHEDULER_ENABLED=0`（单测默认不启动自动调度后台循环）、`TOKENHUB_API_KEY` 用假占位符、清空分能力 Key 变量、`TOKENHUB_BASE_URL` 指向不可达本地端口；每个用例用临时 DB / 音频 / web 目录（`tmp_path`），**不访问外网、不调用真实 TokenHub、不读取 .env 里的真实 Key**。
- `tests/test_gateway.py` 覆盖：health、药品 CRUD 与校验、dashboard/next/跨天/停用药、seed 规则、vision mock 与文件校验（类型/空/超限/失败带 raw）、TTS + 音频下载 + 文案截断 + 路径穿越防护、ASR mock 与校验、chat、提醒触发（显式/省略/失败）、events 校验/排序/limit、mock 设备 `open → 自动 closed` 全流程、无 mock 的命令队列与状态上报、静态页与 `/api` 优先、错误格式、CORS、占位 Key 不出现在任何响应。
- `tests/test_board_camera.py` 覆盖：RGB565 big-endian → PNG（含左右翻正）、合成 240×240 帧、坏长度/坏尺寸；`GET /api/camera/snapshot.png` 成功、配置地址、板子超时/非 200/长度异常 502；`POST /api/device/medicine_scan` 走 mock TokenHub、传给 vision 的确为翻正 PNG、不写药品库/events/不存原图、模型失败/板子失败 502；前端预览/按钮静态标记。测试用 `BOARD_URL=http://127.0.0.1:9` 或 monkeypatch，不访问真实板子、真实 TokenHub。
- `tests/test_units.py` 覆盖：识药文本解析（纯 JSON / ```json / 夹带说明 / null / 数字 / 花括号干扰）、`.env` 解析、环境变量布尔、`compute_next_dose`（同分钟、并列、跨天、停用）、提醒文案、TTS 截断、时间校验；并用 `httpx.MockTransport` **离线**走通 chat / vision / ASR / TTS 的真实 payload 组装、解析、下载、超时、HTTP 错误、Key 脱敏等路径。
- `tests/test_scheduler.py` 覆盖：`due_medicines` 纯函数、间隔下限/默认值与 `Config.from_env` 的 `SCHEDULER_*` 读取；固定时间下同分钟多药生成、同分钟重复不再调 TTS、ack 后同分钟不重复、第二天可再生成、停用药不提醒；TTS 失败仍生成文本提醒和 `events.reminder` 并记录 warning、重试不重复；`dashboard.due_reminders` 只含今天 pending 且按时间升序、ack 后消失、重复 ack 幂等、404/422；手动 trigger 不占调度时段且 mock 音频可下载；lifespan 后台循环（注入 `08:00:05`、间隔 5s）自动生成 due、mock 音频可下载、ack 后下一轮不重复且 TTS 只调用一次；旧库自动补建新表且数据不丢。
- `tests/test_device_control.py` 覆盖：舵机入队/领取（含 `open` 默认 180°、`close` 默认 135°、显式 angle 优先、非法 slot/action/angle 400、payload 损坏兜底）；旧 `open` 命令响应严格不变；mock 设备循环不会吞掉舵机命令、且舵机排在前面时仍能领到 `open`；`servo_state` 默认 1..3、部分上报 upsert、重复 slot/越界 400；dashboard 新旧键；`confirm_taken` 显式药/最早的到点提醒（并 ack）/next 药/无药 404/face_id≠1 与 user_id≠1 400/`request_id` 幂等（含药品删除后重放）；环境正常/超温/超湿/仅迁移一次告警/恢复/自定义阈值/范围校验/dashboard；语音入口 mock 全链（WAV → ASR → chat → PCM）、板式无扩展名上传、ASR/chat/TTS 失败 502、识别为空 400、`.pcm` 下载与文件名校验；`tts_pcm` mock 静音与真实 payload（`output_format=pcm`、采样率、base64 内联）；旧库自动补 `commands.payload` 与新表。
- `tests/test_chat_source.py` 覆盖：新库 `chat_messages.source` 默认 `text`；旧库（无 `source` 列）启动后自动补列、旧记录 `source=text` 且可继续写 `voice`，重复迁移幂等；`/api/chat` 写 `text`、响应字段不变、多用户仍可用；`voice_ask` mock 全链写两条 `voice`、归属 `user_id=1`、响应带 `user_id` 且旧字段兼容，显式 `user_id=1` 可成功；非法 `user_id`（2/0/-1/abc/1.5）400 且不调用 ASR、不写记录；文字发送后列表来源为 `voice` 后接 `text`。
- 测试临时文件优先写系统临时目录；若当前环境系统临时目录不可写，则回退到仓库根 `.tmp/medbox-gateway-tests/`（不写入 `medbox-gateway/` 源码目录）。
- 测试 `conftest.py` 固定 `BOARD_ROTATE=90`，不受本机 `.env` 中按硬件安装方向配置的旋转角影响。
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
- **mock 数据是固定的**，仅用于联调；TTS mock 是 0.6 秒静音 MP3，PCM mock 是同长度静音（16-bit/16k/单声道）。
- **舵机只入队，不下发物理确认**：`POST /api/device/servo` 只往 `commands` 写一条 `cmd="servo"`，由板子轮询领走执行；网关无法知道舵机是否真的转到位。`servo_states` 是设备上报值，没上报过的仓是接口层补的占位默认值（`closed / 135° / updated_at=null`），不能当作真实姿态。mock 设备循环**不模拟**舵机动作（只处理 `open`），所以 mock 下舵机命令会留在队列里等人取。
- **按键确认是单用户**：`confirm_taken` 的 `user_id`/`face_id` 只支持 1，多人映射未实现（给别的值返回 400）。`request_id` 幂等只在同一 `device_id` 下生效，且只保证“同一次请求不会写两条 taken”，不代表真实服药确认。
- **语音聊天只归属默认用药人**：`/api/device/voice_ask` 的 multipart `user_id` 目前仅支持 1（省略即 1），给其他值返回 400；多用户语音映射待实现。`source` 由调用的接口决定（`/api/chat`→`text`、`voice_ask`→`voice`），网关不额外校验音频是否真来自板子。
- **环境阈值只是数值比较**：读数由设备主动上报（网关不轮询 DHT11）；告警/恢复按“进程内最近一次迁移记录”判断边沿，网关重启后若仍在越界会按首次越界再写一条 `alert`。告警文案仅供提醒，不是医疗诊断。
- **表增长**：`environment_readings` 每设备只留最近 5000 条（自动裁剪）；`environment_alerts` 只记状态迁移；但 `device_requests`（一条 `request_id` 一行）与 `commands`（舵机命令在没人领取时会一直 pending）不会自动清理，演示量级可忽略，长期跑可手工清表。
- **PCM 语音未在真板播放验证**：`/api/device/voice_ask` 的 PCM 路径目前只在 `TOKENHUB_MOCK=1` 下用合成静音跑通；真实上游 PCM 响应（`data.audio_url` 下载或 `data.audio` base64 内联）两种形状都做了兼容，但没在 ESP32 + MAX98357 上实测过音质/采样率。
- **单进程**：mock 设备循环与到点调度器都在 lifespan 中启动，请只用单 worker（默认即是；不要加 `--workers 2+`）。SQLite 适合单机演示，非高并发。
- **设备在线状态**是上报值：真实设备停止上报不会自动变离线；`GET /api/device/state` 只反映最近一次上报。
- **无鉴权**：`/api/*`、音频文件、静态页都不需要登录，仅限可信局域网演示；不要暴露公网。`data/audio/` 下的文件知道文件名即可访问。
- 药品暂不支持修改（PUT/PATCH）：需要改时间/用法时删除后重建；删除药品保留历史 events。
- TTS 音频、SQLite 数据不会自动清理；`SAVE_UPLOADS=1` 仅调试时打开，记得清理 `data/uploads/`。
- `POST /api/chat` 是 P1 增强，不阻塞识药/语音/开盖主链路；模型回答不能作为医疗建议。
- `/api/tts` 的 100 字符上限按 Python 字符数计算（不是严格意义的“汉字数”）。
- **ESP32 预览是轮询快照**：网页约每 1.3 秒请求一次，不是连续视频流；板子取帧实测约 1.4–2.8 秒波动，因此网关读取超时已设为 **8 秒**（`BOARD_FETCH_TIMEOUT_SECONDS=8.0`）、前端请求超时 9 秒。板子不在线/换热点时预览与 `medicine_scan` 会 502，先在 `.env` 改 `BOARD_URL` 并确认同热点。当前板子 IP/热点为开发配置，且 `BOARD_URL` 默认值指向本次实测板子 `10.164.233.157:8080`。
- **2026-12-25 10:15 状态**：IPv4 仍为 `10.164.233.166`，板子 `10.164.233.157`；纯 WiFi 固件回退后预览通过、真实人脸 `sim=0.82` → `POST /api/device/checkin` 200。BLE 已撤出固件并归档到 `s3-face/archive_ble/`。
- **2026-12-25 手机 App 预览**：`medbox-app` 已新增“查看摄像头（按需打开）”页面，复用同一 `GET /api/camera/snapshot.png`；默认不发请求，进入页面后每张完成再等约 3 秒、离开或后台停止。App 当前版本 **1.2.0+3**、`flutter test` **64 passed**、release APK 已重建（大小/SHA 以 lead 最终报告为准）；**11:00 用户已在真手机验收：手机 App 的摄像头预览可正常打开并显示**（手机与电脑在同一 2.4G 手机热点，App 网关为 `http://10.164.233.166:8000`）。之后板子已取下，网页/手机预览会 502，属于预期。
- **人脸打卡 ≠ 已服药**：`face_checkins` 与 `events` 分开；`last_face_checkin` 只表示最近一次识别上报，不会自动创建 `taken`。无活体检测，仅演示级身份提醒。
- **药盒识药仅建议**：`/api/device/medicine_scan` 不自动保存药品/不写用药事件；仅在 240×240 清晰正面时可读，结果必须人工核对。
