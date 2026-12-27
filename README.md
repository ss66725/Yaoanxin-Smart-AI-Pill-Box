# 药安心 · Yaoanxin：居家用药安全智能药盒

> **Smart AI Pill Box for safer home medication routines.**  
> 一个来自真实家庭照护需求的开源工程原型：**先确认，再开盖；让每一次服药都看得清、记得住、有反馈。**  
> `v0.2 · 2026-12-24` · 硬件 / 固件 / 网关 / Web / Flutter / AI 全栈

[English overview](README_EN.md) · [架构](docs/ARCHITECTURE.md) · [项目历程](docs/PROJECT_STORY.md) · [硬件](docs/HARDWARE.md) · [API 契约](docs/API_CONTRACT-v0.2.md) · [安全边界](docs/SAFETY_AND_PRIVACY.md) · [决赛路演物料](docs/roadshow-20261227-final/)

> **2026-12-27 决赛结果**：本项目在 2026 年未来技术学院硬核产品创新挑战营路演决赛中获 **团队二等奖**。上台用的 PPT（24 页，含内嵌实录）与四人台词本见 [`docs/roadshow-20261227-final/`](docs/roadshow-20261227-final/)。

> **2026-12-26 进展（以 [CHANGELOG](CHANGELOG.md) 与各子目录 README 为准）**：App 已到 v1.4.3+2006，新增药品编辑/仓位与多时间编辑器、系统级后台提醒、设备信息迁移和通知补发；网关可按仓位到点自动开仓、确认后关仓并语音播报，另有漏服、确认抓拍与环境越界语音；固件新增全双工语音与 `remind` 播报。**三仓舵机已实机确认：开盖 135°→180°、关盖 180°→135°（固件 `open=180 close=135`）**，并新增串口直调 `x<仓号> <角度>`；到点自动开仓→确认关仓→语音整链仍待真机联合验收，详见 [今日进展](docs/PROGRESS-2026-12-26.md)。下面“先确认，再开盖”等段落是早期设计基线，最新自动开仓行为以 CHANGELOG 为准。

> **状态先说清楚：这是一个科创营/黑客松阶段的工程原型，不是医疗器械，也不是已经通过真实药品识别验收的产品。**  
> 软件流程、mock 流程、部分板载摄像头/人脸/抓图识药、OLED 屏幕显示与三仓舵机开合（2026-12-26 实机确认开 180° / 关 135°）已实测；到点自动联动整链、BLE + 云端闭环等仍未完整验收。详见[已验证与未验收](#已验证与未验收)。

---

## 项目速览

| | |
|---|---|
| **解决什么问题** | 家里有人需要每天长期吃药：怕忘吃、怕重复吃、看不清药名和用法、照护者不在身边时不知道吃没吃 |
| **我们做什么** | 拍照识药（辅助）→ 人工核对 → 用药计划 → 到点提醒 → 确认后开盖 → 记录与复核 |
| **明确不做什么** | **不诊断、不自动配药、不自动调剂量、不承诺医疗级识别、不把人脸当开盖/门禁凭据** |
| **当前交付** | PC FastAPI + SQLite 网关 + 手机 Web + Flutter Android App + ESP32-S3 摄像头/人脸固件分支 + Arduino 单舵机固件骨架 + 3D CAD/扩展板设计 |
| **开源方式** | MIT License；配置模板 `.example`；**不包含任何 API key、WiFi 密码、真实人脸/用药记录** |

### 产品原则：先确认，再开盖

```mermaid
flowchart LR
    A[打开药盒 / 手机拍照] --> B[识药候选<br/>药名·规格·一般用法]
    B --> C{人工核对<br/>对照原包装}
    C -->|看不清 / 不确定| D[手动输入<br/>或问医生/药师]
    C -->|确认无误| E[保存个人用药计划<br/>时间·份数]
    E --> F[到点提醒<br/>屏幕/语音/通知]
    F --> G{本人确认?}
    G -->|取消 / 不操作| H[不下发开盖指令]
    G -->|主动确认| I[单仓开盖]
    I --> J[设备回执]
    J --> K[本人手动标记反馈]
    K --> L[用药记录 / 家属回看]
```

**三个“不等于”贯穿整个设计：**

1. **包装识别 ≠ 个人用药计划**：模型给的是候选信息，人工核对后才写入计划。
2. **提醒 ≠ 开盖**：提醒不会自动开盖；必须由本人主动操作（当前为页面按钮，不是身份认证）。
3. **设备动作 ≠ 已经服用**：开盖回执与 `已服用` 是分开的事件；没有本人反馈就保持“待反馈”，不自动推定漏服。

---

## 界面预览（页面来自 v0.1 Web QA，使用 mock 设备和合成标签图）

| Web 首页 | 拍照识药 → 人工确认 |
|---|---|
| ![Web 首页](assets/screenshots/web-home.png) | ![识药核对弹窗](assets/screenshots/web-vision-confirm.png) |

| 模拟开盖 | 提醒与记录 |
|---|---|
| ![模拟开盖](assets/screenshots/web-mock-lid-open.png) | ![提醒](assets/screenshots/web-reminder.png) |

> 这些截图展示的是早期 Web UI 的交互基线与测试流程；v0.2 已扩展到多用药人、AI 文字对话、用药小结、摄像头预览/抓图识药。截图中的药名、时间和“已开启/模拟设备”均为测试数据。

---

## 已验证与未验收

**验证时间：2026-12-24 本地开发环境。** 测试数字是当时的记录，后续可能变化；详见 [TESTING.md](docs/TESTING.md)。

> **2026-12-26 晚更新**：下表保留 2026-12-24 的验证快照；新增能力、测试数字（网关 226 / App 100）与三仓舵机实机标定（开 180° / 关 135°）以 [今日进展](docs/PROGRESS-2026-12-26.md) 和 [CHANGELOG](CHANGELOG.md) 为准。

| 层 | 已验证 / 已构建 | 仍未验收 / 边界 |
|---|---|---|
| **网关** | `v0.2.0` FastAPI + SQLite；`pytest`：**135 passed, 1 warning**（离线 mock）；多用药人、软删除恢复、对话历史、7/30 天统计、自动提醒调度 | 全部自动化测试使用 mock AI；真实网络与多设备并发未做压力验证；无账号鉴权 |
| **Web** | 无头浏览器：**99 项断言通过**；真实 v0.2 网关联调首页/用户/对话/小结/删除撤销/响应式；切用户后开盖事件归属验证 | 真实手机浏览器逐项验收仍以现场为准 |
| **Flutter App** | `flutter analyze` 无问题；**48 项测试通过**；v0.2 release APK 已构建（`arm64-v8a` 约 18.3 MB） | **当时尚未在真手机上安装点按**；无摄像头预览页、无 BLE 代码 |
| **AI 能力** | TokenHub 四类接口（语言/视觉/ASR/TTS）在手写测试脚本中均真实调用通过；板载摄像头抓图经真实视觉模型识别出“氨咖黄敏胶囊” | 识药仅基于少量测试图/实拍样例，**没有准确率测试集，不承诺医疗级**；v0.2 的 AI 文字对话/TTS/ASR 未重跑真实 API |
| **自动提醒** | 网关后台调度 + Web 横幅 + TTS 音频；不依赖 App 即可在 Web 看到 | **仅在网关运行时有效**；错过的分钟不补发；App 未接入提醒、无系统推送 |
| **摄像头 / 人脸分支 `s3-face`** | 实拍 240×240 RGB565；本地人脸识别（ID 1 实测相似度 0.60/0.67）；人脸事件 HTTP 上报；板载抓图送网关识药；OLED 点亮；三仓舵机 2026-12-26 实机确认开 180° / 关 135°、串口 `x<仓号> <角度>` 可直调；坏块分区已上板 | BLE + WiFi + 摄像头同时在线未解决；无离线队列；无活体检测；自动开仓/语音整链仍待真机闭环 |
| **单舵机主固件 `s3-main`** | Arduino 固件编译通过（3 个变体） | **未完成真实烧录/舵机开盖验收**；与 `s3-face` 是独立分支；当前主演示默认 mock 开盖 |
| **结构 / 硬件设计** | 3D CAD、装配 STEP/预览、ESP32-S3-CAM 扩展板 EDA 工程与制造输出 | 属于设计/概念阶段成果；不能等同已经装配、打样并实测的成品；TFT/3 舵机/PCA9685 接线方案冲突/未验收 |
| **BLE / 云** | BLE M1 NimBLE 骨架已编译；PC BLE 调试工具；云端/双通道设计讨论稿 | **不是当前运行功能**：无手机 BLE App、无云服务器/HTTPS/MQTT、无离线事件队列 |

---

## 功能地图（v0.2）

### 软件（gateway + Web + App）

- **用药人档案**：多用药人（如“默认用户”“妈妈”），药品、记录、提醒、对话、统计按 `user_id` 隔离；家庭内档案，**没有 PIN/登录**。
- **药品管理**：药名、规格、用法、多个服药时间；启用/停用；软删除 + 撤销/回收站恢复；历史事件保留药名快照。
- **拍照识药**：图片上传 `/api/vision` 或板载抓图 `/api/device/medicine_scan`；只返回候选，人工核对后保存；不可辨认字段留空/手填。
- **提醒**：手动 `模拟提醒` 与后台到点调度（网关运行时）；文字 + TTS 音频播报（Web 横幅/播放器）；仅 Web 可看自动提醒。
- **确认与开盖**：Web/App 页面手动点“开盖”；mock 设备模拟 4 秒后关盖；真实 S3 通过 HTTP 轮询/上报。
- **事件记录**：`taken` / `missed` / `reminder` / `opened` 等事件；开盖与已服用独立；人工记录，不自动判定漏服。
- **AI 文字对话**：按用药人保存历史，发送/清空；调用 TokenHub 语言模型；明确显示“AI 不是医生，不做诊断/剂量建议”；**不含语音对话硬件**。
- **用药小结**：7/30 天确定性统计（已服用、漏服、提醒、开盖、已记录服用占比、按药/每日）；`taken`/`missed` 是人工记录；**不是健康分析/诊断**。
- **摄像头入口（Web）**：实时预览（约每 1.3 秒一帧快照）+ 用板子拍药盒；**Flutter App 本版没有该页**。

### 硬件相关

- **`firmware/s3-main`**：Arduino ESP32-S3 固件，WiFi 轮询命令、按键、单舵机、可选摄像头上传；单仓台架的基础。
- **`firmware/s3-face`**：ESP-IDF + ESP-WHO 的独立实验分支：本地人脸识别、摄像头预览、HTTP 人脸打卡、板载抓图识药、BLE M1 骨架。
- **`hardware/cad`**：药盒 3D CAD 模型与装配预览。
- **`hardware/pcb`**：ESP32-S3-CAM 语音/交互扩展板 EDA 工程、原理图、PCB 预览、BOM、Gerber 等。

---

## 系统架构

```mermaid
flowchart TB
    subgraph Client["家庭局域网 LAN（无公网服务器）"]
        Web["手机 Web<br/>首页/药品/记录/对话/小结/设置"]
        App["Flutter Android App<br/>（局域网 HTTP）"]
    end
    subgraph PC["PC 网关（FastAPI + SQLite）"]
        GW["gateway/ · :8000<br/>药品/计划/事件/命令/设备状态"]
        Sched["scheduler<br/>到点调度（网关运行时）"]
        Mock["mock device<br/>模拟 4 秒开盖"]
        GW --- Sched
        GW --- Mock
    end
    subgraph Cloud["云端能力（仅网关侧调用）"]
        TH["TokenHub<br/>语言 · 视觉 · ASR · TTS"]
    end
    subgraph Dev["ESP32-S3 终端"]
        Face["s3-face（ESP-IDF）<br/>OV3660 摄像头 · 本地人脸 · Wi-Fi 预览/上报<br/>BLE M1 骨架（待烧录验收）"]
        Main["s3-main（Arduino）<br/>单舵机 + 按键 +摄像头可选<br/>待实机验收"]
    end
    Web -->|"HTTP /api/*"| GW
    App -->|"HTTP /api/*"| GW
    GW -->|"只在网关读取 key"| TH
    GW <-->|"frame.rgb565 / medicine_scan / checkin"| Face
    GW <-->|"命令队列 / 设备状态"| Main
    GW -. "MOCK_DEVICE=1" .-> Mock
```

- **API 契约**：[v0.2](docs/API_CONTRACT-v0.2.md)（[v1 历史版](docs/API_CONTRACT-v1.md)）。
- 更详细的数据模型、时序、上下电/提示边界见 **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)**。
- **TokenHub API key 只在网关 `.env`**；App/Web/固件/文档均不包含 key；默认 `.env.example` 是离线 mock 模式。

---

## 仓库结构

```text
.
├─ README.md                     # 你在这里
├─ README_EN.md                  # 英文概览
├─ LICENSE                       # MIT（第三方组件按其许可证）
├─ CHANGELOG.md                  # 版本记录
├─ gateway/                      # FastAPI + SQLite 网关、Web、测试
├─ app/                          # Flutter Android App
├─ firmware/
│  ├─ s3-main/                   # Arduino ESP32-S3 单舵机固件（配置用 .example）
│  └─ s3-face/                   # ESP-IDF/ESP-WHO 摄像头 + 本地人脸 + BLE 实验分支
├─ hardware/
│  ├─ cad/                       # 药盒 3D CAD / STEP / 预览
│  └─ pcb/                       # ESP32-S3-CAM 扩展板原理图/PCB/BOM/Gerber
├─ assets/
│  ├─ screenshots/               # Web UI 截图（v0.1 QA，mock/合成数据）
│  └─ samples/                   # 合成测试药盒标签
├─ docs/
│  ├─ ARCHITECTURE.md            # 架构、数据模型、接口与边界
│  ├─ PROJECT_STORY.md           # 从想法到 v0.2 的真实历程与复盘
│  ├─ HARDWARE.md                # 硬件选型、引脚、供电安全、分支关系
│  ├─ TESTING.md                 # 测试命令、证据与验收清单
│  ├─ SAFETY_AND_PRIVACY.md      # 医疗/隐私/人脸/AI 边界
│  ├─ ROADMAP.md                 # 已验证能力 → 下一步（含 v0.3 BLE/云讨论稿）
│  ├─ API_CONTRACT-v1.md / -v0.2.md
│  └─ roadshow-20261224/         # 2026-12-24 路演初稿/讲稿/QA（历史草稿）
└─ 各组件 README.md              # 组件实现细节（历史开发记录）
```

---

## 快速开始

> 最低要求：Windows/Linux/macOS + Python 3.12；运行 Flutter App 需要 Flutter/Android 工具链；固件需要 Arduino IDE/CLI 或 ESP-IDF 5.5.x（详见各组件 README）。

### 1) 启动网关（离线 mock 模式，零 key 体验）

```powershell
cd gateway
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
Copy-Item .env.example .env
# 默认 .env.example：TOKENHUB_MOCK=1 / MOCK_DEVICE=1 / SEED_DEMO=1，不联网即可演示
.\.venv\Scripts\python.exe -m uvicorn app:app --host 0.0.0.0 --port 8000
```

- 电脑浏览器：`http://127.0.0.1:8000/`（手机与电脑连同一 WiFi/热点时使用 `http://<电脑IP>:8000/`）；API 文档：`http://127.0.0.1:8000/docs`。
- Windows 也可使用 `gateway/start_gateway.bat`（需要先创建 `.venv`）。
- 想要真实 TokenHub 识别/对话：在**本机 `.env`** 填自己的 `TOKENHUB_API_KEY`，把 `TOKENHUB_MOCK=0`；不要提交 `.env`。
- 默认 `MOCK_DEVICE=1`：开盖会模拟 4 秒后自动关盖；接真实 S3 单舵机固件时再改 `MOCK_DEVICE=0`。

### 2) 运行测试（不联网）

```powershell
cd gateway
$env:TOKENHUB_MOCK = "1"
.\.venv\Scripts\python.exe -m pytest -q
```

当前参考结果：`135 passed, 1 warning`（Starlette/httpx 弃用提示）。

### 3) Flutter App（可选）

```powershell
cd app
flutter pub get
flutter analyze
flutter test
flutter build apk --release --split-per-abi
```

- v0.2 的 `arm64-v8a` / `armeabi-v7a` / `x86_64` APK 是本地构建产物，**不提交到仓库**；请按上面命令自行构建。
- 真机测试前请在 App 设置里填写同一局域网内的网关地址；具体页面与已知限制见 [app/README.md](app/README.md)（部分记录是 v0.1 阶段）。
- Android release 当前沿用开发机 debug 签名，仅适合本地/团队安装，**不是应用商店发布签名**。

### 4) 固件与硬件

- **单舵机 Arduino 骨架**：[firmware/s3-main/README.md](firmware/s3-main/README.md)；把 `medbox_s3/config.example.h` 复制为 `config.h`，填入自己的 2.4G WiFi 和网关地址。**注意：这部分的真实舵机开盖尚未完成最终验收。**
- **摄像头/人脸实验分支**：[firmware/s3-face/README.md](firmware/s3-face/README.md)；需要 ESP-IDF + ESP-WHO；WiFi/网关地址配置在 `main/checkin_net.cpp` 顶部宏（换热点需同步改并重烧）。当前为纯 WiFi-only，BLE 已移出主构建并存档到 [`archive_ble/`](firmware/s3-face/archive_ble/README.md)。
- **接线、引脚、供电与结构设计**：[docs/HARDWARE.md](docs/HARDWARE.md)。
- **CAD / PCB**：[hardware/cad/README.md](hardware/cad/README.md)、[hardware/pcb/README.md](hardware/pcb/README.md)（设计文件/制造输出，需自行打样验证）。

---

## 演示怎么走

完整的 8 分钟项目叙事、历次版本、路演材料和演示脚本见：

- **[项目历程与复盘](docs/PROJECT_STORY.md)**：从选题、软件先行、硬件到货到 v0.2 的迭代与踩坑。
- **[路演初稿（2026-12-24）](docs/roadshow-20261224/README.md)**：16 页 PPT、8 分钟讲稿、28 个 Q&A 预答（历史草稿；其中硬件/版本状态以根 README 和最新记录为准）。
- **推荐的软件演示主线**（不依赖真实硬件也能走）：
  1. 启动网关 → 浏览器打开 Web（默认 mock 设备）→ 选择用药人/新增药品；
  2. 拍照识药（用合成标签图）→ **人工核对** → 保存计划；
  3. 触发提醒（或等到点）→ 查看/播放语音提示；
  4. 点开盖（mock 4 秒后自动关盖）→ 查看 `opened` 记录；
  5. 本人手动标记 `已服用` → 查看记录/用药小结（可选演示多用户/文字对话）。
- **现场诚实边界**：mock 开盖就说是 mock；真实硬件未验收就说未验收；不要临场把编译通过说成已上板，不要用真实药品照片/家人健康信息演示。

---

## 安全边界（请务必阅读）

本项目是**工程原型**，不构成医疗器械、诊断、处方或用药建议；不得替代医生/药师。完整说明见 **[docs/SAFETY_AND_PRIVACY.md](docs/SAFETY_AND_PRIVACY.md)**，要点：

- **不诊断、不自动配药、不调整剂量、不推荐购买药品**；识药结果只是候选，必须人工核对；无法辨认时手动输入或咨询专业人士。
- **开盖 ≠ 已服用**；设备回执 ≠ 本人确认；没有手动 `taken` 记录就保持“待反馈”，不自动判漏服。
- **人脸 ≠ 门禁**：本地人脸只用于身份提示/打卡记录，无活体检测，不能作为开盖/用药凭据；脸库不随仓库发布。
- **多用药人 ≠ 账号安全**：没有 PIN/登录/角色权限；仅适合可信家庭局域网；**不要把 8000/8080 端口暴露到公网**。
- **AI 文字对话/小结**不是医生，不做病情/指标分析；`taken_rate` 基于人工记录，可能漏记/误记。
- **密钥**：TokenHub key 只放本机 `gateway/.env`；不进入 App、固件、日志、PPT、提交历史或聊天记录。发现泄露请立刻在云控制台撤销/轮换。
- **隐私**：仓库不含真实人脸库、原始抓拍、真实家庭药品照片或用药数据库；请使用合成标签/脱敏测试数据。家庭需求细节不在公开仓库展开。

---

## 路线图

| 阶段 | 目标 | 状态 |
|---|---|---|
| **v0.1** | 软件先行：网关 + Web + APK + mock 闭环；TokenHub 四类能力验证 | 历史基线 |
| **v0.2** | 多用药人、软删除恢复、AI 文字对话、用药小结、摄像头预览/抓图识药合并；135/48/99 本地测试 | **当前开源基线** |
| **v0.3 讨论稿** | BLE 近场 + 云端远程双通道、手机本地库/离线事件队列、加密绑定、RTC/按键/提醒硬件 | **仅讨论计划，代码/硬件/云均未完成**；见 `docs/ROADMAP.md` 与 `docs/roadmap-BLE-near-cloud-far-v0.3-DRAFT.md` |
| **硬件稳定化** | 真实单仓/单舵机验收、TFT 或 OLED 显示、单仓结构、与 `s3-face` 合并方案 | 进行中：2026-12-26 `s3-face` OLED 显示与三仓舵机（开 180° / 关 135°）已实机确认；单仓结构、BLE 同时在线、自动联动整链待做 |

**近期最优先（工程上）**：真实手机验收 v0.2 → 接回板子验证摄像头/人脸/抓图 → 单仓单舵机实测（与摄像头分支二选一或后续合并）→ 结束后再做 BLE/云端。

---

## 团队与致谢

**药安心 / Yaoanxin · 2026 年未来技术学院硬核产品创新挑战营项目**

| 成员 | 主要职责 |
|---|---|
| **谭博文** | 项目负责人：产品定义与统筹分工、S3 固件（语音/摄像头/舵机/按键、抓拍确认）、整机联调、网关/接口集成、对外沟通 |
| **杨子路** | 软件副手：App 与网关（药品编辑、仓位管理、闹钟式时间、定时提醒、漏服自查）、硬件接线与 S3 联调 |
| **闵睿** | 调研与药学边界：竞品与用户画像调研、识药边界、外观结构（与李奕萱共同负责，尝试 Blender 建模未采用） |
| **李奕萱** | 外观结构、产品理念与路演：PPT、现场表达、家庭/用户需求调研 |

感谢指导老师、家人对真实需求验证的支持，以及所有开源工具与平台：FastAPI、SQLite、Flutter、ESP-IDF、ESP-WHO、ESP BSP、Arduino 生态、TokenHub 等。第三方组件遵循其各自许可证；详见仓库内各组件 LICENSE 与 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

**声明**：项目源自真实的家庭照护经历，公开仓库不包含家庭成员的病情、药名、照片或可识别个人身份的信息；路演中的场景为脱敏描述。

---

## 贡献 / 联系

- 欢迎通过 GitHub Issues 提问题、建议和纠正（尤其是识别/硬件/安全边界）。
- 提交前请先读 [CONTRIBUTING.md](CONTRIBUTING.md) 和 [SECURITY.md](SECURITY.md)：不要提交密钥、真实药品/人脸图片、数据库或 `config.h`。
- 许可证：**[MIT](LICENSE)**（仅覆盖本项目原创代码与文档；第三方依赖见各自许可证）。
