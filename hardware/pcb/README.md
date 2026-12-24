# ESP32-S3-CAM 语音交互扩展板（ESP32-S3-CAM-Expansion）

> 公开仓库说明：本目录是设计阶段 EDA/制造输出，**未实物复核/打样验收**；最新总览见根 [README](../../README.md) 与 [TESTING](../../docs/TESTING.md)。

> **结论**：已完成原理图、PCB、网表、PCB DRC（0 error / 0 warning）与全套制造资料导出。  
> **重要前提**：开发板与各模块的机械尺寸、排针脚序按公开资料与常见模块建模，**未经过实物复核**；打样/焊接前请按实物核对，尤其是 2×20P 排针跨距、1 脚方向和各模块丝印。

---

## 1. 设计目标与范围

为 **GOOUUU ESP32-S3-CAM（ESP32-S3-WROOM-1 N16R8，2×20P 2.54mm）** 做一块语音交互载板，提供：

- 2×20P 母座承托开发板；引出 **INMP441**、**MAX98357**、**TTP223**、**红外接收**、**STM32 串口**、**5V 电源输入/输出**、**电源开关**、**备用 GPIO**；
- 避开摄像头、PSRAM、USB、UART0、RGB/EN 等占用引脚（未外接、悬空）；
- 5V 输入经 PTC 自恢复保险丝、开关、SS34 防倒灌；外部 5V 与开发板 5V0 通过肖特基二极管 OR 到同一 5V 轨；
- 3.3V 由开发板提供，载板只加去耦，不设独立 3.3V 稳压器；
- 单板 2 层、100×75mm、4×M3 安装孔，四角留安装空间。

**不在本次范围**：OLED（由 STM32 侧负责）、独立 3.3V 大电流电源、USB 转发、传感器/功放模块本体、喇叭端子、外壳、面板拼版、阻抗/热/射频仿真。

---

## 2. 机械与装配

### 2.1 载板

| 项目 | 数值 |
|---|---|
| 板框 | 100mm × 75mm，2 层，矩形，无挖槽 |
| 安装孔 | 4×M3 非金属化孔（NPTH），孔径 3.2mm；孔心 (4,4)、(96,4)、(4,71)、(96,71) mm |
| 定位基准 | 左下/左上按画布：X 向右、Y 向下（本说明所有机械坐标均为“从载板左上角起算”的 mm） |
| 板厚/铜厚 | 未单独改板厚，按 EDA 默认与 1oz 铜厚规则做 DRC；下单时请按 1.6mm/1oz 核对 |
| 器件面 | 全部顶层；THT 与 SMD 混装 |

### 2.2 开发板插座（关键）

根据公开资料，GOOUUU ESP32-S3-CAM 为 2×20P、2.54mm 排针，40 脚顺序同 ESP32-S3-DevKitC-1。本板按以下尺寸建模：

- **排针跨距**：48.26mm（20 脚 × 2.54mm，1 脚到 20 脚）；**两排间距**：25.4mm；
- 载板 J1（上方，1–20 脚）中心 `(32.00, 24.77)mm`；J2（下方，21–40 脚）中心 `(32.00, 50.23)mm`；
- 两排的 **1 脚均在载板左侧（USB-C 侧）**；相邻脚向右侧递增；
- 开发板投影按 **52×28mm**、位于 `x=6…58mm, y=23.5…51.5mm` 预留（实际外形以实物为准；丝印上没有另画投影框，靠 J1/J2 定位）。

> ⚠️ **未实测**：以上来自 profharris/GOOUUU_ESP32-S3-CAM README 的 “11-pins wide × 20-pins” 和 2×20P 引脚图推算；若实物排距/跨距或 1 脚方向不同，**不要硬插**，需改板或做转接。  
> ⚠️ 两个 20P 母座上的 1 脚方向必须与开发板一致；本板 J1/J2 均按“1 脚朝 USB 侧（左）”布置。

### 2.3 模块方向与空间

- J3 INMP441、J4 MAX98357、J5 TTP223、J6 红外、J7 STM32 串口、J8 备用、J9 5V OUT 均为 2.54mm 排母，模块直接插入；
- 模块本体高度/外廓未建模；J3/J4 下方/上方已尽量留出纵向空间，但**装配前请用实物比对模块本体、排针长度和相邻模块是否干涉**；
- 开发板板载天线下方有完整地平面，可能影响 WiFi/BLE；如通信距离不理想，优先使用开发板的 IPEX 外置天线或抬高排母/在载板天线投影区挖空；
- USB-C 线插在开发板左侧，载板左边缘仅 6mm 余量，建议用短线或弯头线。

---

## 3. 引脚映射

### 3.1 J1/J2（GOOUUU ESP32-S3-CAM 的 1–40 脚）

> J1 第 n 脚 = 开发板第 n 脚；J2 第 n 脚 = 开发板第 20+n 脚。  
> “—” 表示载板不接、直接悬空。

| J1脚 | 开发板 | 载板网络 | 备注 | J2脚 | 开发板 | 载板网络 | 备注 |
|---:|---|---|---|---:|---|---|---|
| 1 | 3V3 | 3V3 | 3.3V 输入/输出 | 1 | GND | GND | 地 |
| 2 | EN | — | 不复位 | 2 | IO19 | — | USB D− |
| 3 | IO4 | — | 摄像头 | 3 | IO20 | — | USB D+ |
| 4 | IO5 | — | 摄像头 | 4 | IO21 | TOUCH | TTP223 输出 |
| 5 | IO6 | — | 摄像头 | 5 | IO47 | AMP_LRC | MAX98357 LRC |
| 6 | IO7 | — | 摄像头 | 6 | IO48 | — | RGB/其它 |
| 7 | IO15 | — | 摄像头 | 7 | IO45 | SPARE_IO45 | strapping |
| 8 | IO16 | — | 摄像头 | 8 | IO0 | SPARE_IO0 | BOOT/strapping |
| 9 | IO17 | — | 摄像头 | 9 | IO35 | — | PSRAM |
| 10 | IO18 | — | 摄像头 | 10 | IO36 | — | PSRAM |
| 11 | IO8 | — | 摄像头 | 11 | IO37 | — | PSRAM |
| 12 | IO3 | MIC_SD | INMP441 SD | 12 | IO38 | UART_TX | 与板载 SD CMD 复用 |
| 13 | IO46 | SPARE_IO46 | 仅输入/strapping | 13 | IO39 | UART_RX | 与板载 SD CLK 复用 |
| 14 | IO9 | — | 摄像头 | 14 | IO40 | SPARE_IO40 | 备用 |
| 15 | IO10 | — | 摄像头 | 15 | IO41 | AMP_DIN | MAX98357 DIN |
| 16 | IO11 | — | 摄像头 | 16 | IO42 | AMP_BCLK | MAX98357 BCLK |
| 17 | IO12 | — | 摄像头 | 17 | IO2 | MIC_SCK | INMP441 SCK |
| 18 | IO13 | — | 摄像头 | 18 | IO1 | MIC_WS | INMP441 WS |
| 19 | IO14 | IR_OUT | 红外接收输出 | 19 | IO44 | — | UART0 RX |
| 20 | 5V0 | DEV_5V0 | 开发板 5V | 20 | IO43 | — | UART0 TX |

**综合理解（固件配置用）**：

- **麦克风 I2S**：WS = IO1，SCK = IO2，SD = IO3（INMP441 的 L/R 接地，选单声道/左声道）；
- **功放 I2S**：LRC = IO47，BCLK = IO42，DIN = IO41（MAX98357 的 SD 接 5V，选左声道；GAIN 接地，约 12dB）；
- **触摸**：IO21；**红外**：IO14；**STM32 串口**：TX = IO38，RX = IO39；
- **备用**：IO40、IO45、IO46、IO0；**3.3V**：J1.1；**GND**：J2.1、J8.6 等；**5V0**：J1.20。

未使用引脚：J1 的 2–11、14–18（EN/摄像头/其它），J2 的 2、3、6、9、10、11、19、20（USB/IO48/PSRAM/UART0）。这些是**有意悬空**，不是漏连。

### 3.2 外设接口

| 接口 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
|---|---|---|---|---|---|---|---|
| J3 INMP441 | 3V3 | GND | MIC_SD(IO3) | MIC_WS(IO1) | MIC_SCK(IO2) | L/R→GND | — |
| J4 MAX98357 | 5V | GND | SD→5V | GAIN→GND | AMP_DIN(IO41) | AMP_BCLK(IO42) | AMP_LRC(IO47) |
| J5 TTP223 | 3V3 | GND | TOUCH(IO21) | — | — | — | — |
| J6 红外 | 3V3 | GND | IR_OUT(IO14) | — | — | — | — |
| J7 STM32 串口 | GND | UART_TX(IO38) | UART_RX(IO39) | — | — | — | — |
| J8 备用 GPIO | SPARE_IO40 | SPARE_IO45 | SPARE_IO46 | SPARE_IO0 | 3V3 | GND | — |
| J9 5V OUT | 5V | GND | — | — | — | — | — |
| J10 5V IN | VIN | GND | — | — | — | — | — |

> ⚠️ **模块脚序务必对照丝印**：上表按常见模块的引脚排列（MAX98357A 常见 7P：VIN/GND/SD/GAIN/DIN/BCLK/LRC；INMP441 常见 6P：VDD/GND/SD/WS/SCK/L/R；TTP223/红外常见 3P：VCC/GND/OUT）建立。不同批次/不同厂家模块可能改脚序，**插反可能损坏器件**。

---

## 4. 电源与电气说明

```
J10 5V IN ── F1(2A PTC) ── VF ── SW1 ── VSW ── D1(SS34) ── 5V 轨
J1.20 DEV_5V0 ─────────────────────────────────── D2(SS34) ── 5V 轨
5V 轨: C1 470uF/10V · C2 100nF · C5 10uF · R1 1k + LED1(绿灯)
       J4.1(VIN) · J4.3(SD) · J9.1(5V OUT)
3V3 轨: J1.1 → J3/J5/J6/J8.5 · C3 10uF · C4 100nF
GND: 底层整板铺铜 + 多处过孔
```

- **D1/D2 OR 供电**：外部 5V 经 D1、开发板 5V0 经 D2 汇入 5V 轨，互相不倒灌；开发板仍需自己插 USB-C 供电。外部 5V 不会给开发板充电。
- **SW1 只切断外部 5V**：SW1 断开的只是 J10 这一路；仅插开发板 USB 时，5V 轨仍经 D2 得电，LED1 仍会亮。
- **5V OUT（J9）** 不是稳压输出：空载约等于“较高输入源减一个肖特基压降”；J10 与开发板 USB 同时接时由较高者供电。不要把它当 5.0V 精密电源。
- **电流能力**：F1 为 2A 保持电流 PTC；5V 主走线 40mil≈1.0mm，支路 20–40mil，VSW 40mil；3V3 20mil。功放大音量（尤其 4Ω 喇叭）建议外部 5V 从 J10 输入；只靠开发板 USB 的 5V0 可能因压降/限流拉低而复位。PTC 2A 为上限参考，实际持续电流请留余量并评估温升。
- **3.3V 电流**：由开发板稳压器提供，载板仅挂 INMP441、TTP223、红外等小电流负载；不要把功放/大电流传感器接到 3V3。
- **MAX98357**：SD 接 5V（使能，选左声道）；GAIN 接 GND（约 12dB）；喇叭接**模块自带的 SPK+/SPK−**，不要直接接载板 5V/GND。
- **INMP441**：L/R 接地，选单声道/左声道；模块 VDD 为 3.3V，不要接 5V。
- **LED1**：5V 轨指示灯，R1=1k，电流约 3mA。

> ⚠️ **MAX98357 的 SD 接 5V 强制左声道**：如果固件把有效音频只放在右声道，喇叭会没有声音；请固件使用左声道/双声道。  
> ⚠️ **GAIN=GND 为约 12dB**，不是默认 9dB；如果音量过大/底噪明显，需改 GAIN 接法或固件降音量。  
> ⚠️ **IO38/IO39 与板载 SD 卡复用**：使用 J7 接 STM32 时，不要插 SD 卡；否则总线冲突。  
> ⚠️ **IO0/IO45/IO46/IO3** 涉及 BOOT/strapping/输入限制：外接备用 IO 时避免上电瞬间拉错电平。

---

## 5. 已知取舍与风险

1. **未设载板喇叭端子**：为配合常见 7P MAX98357 模块，喇叭直接接模块自带 SPK+/SPK−；若必须板载喇叭端子，需要改板/改接插件，本次未做。
2. **未设 I2C OLED 接口**：OLED 由 STM32 侧负责；S3 侧未占 I2C。如要复用 IO1/IO2 做 I2C，会与麦克风 I2S 冲突，需改引脚规划。
3. **机械尺寸为公开资料推算**：未实测；排针跨距、1 脚方向、摄像头/USB 位置最需要复核。
4. **模块本体/高度未建模**：3D STEP 中模块为自动生成的方块/简化模型，不能直接用于精细外壳干涉；请用实物或模块厂家 STEP 复核。
5. **射频**：载板完整地平面位于开发板天线下方，可能影响板载天线；优先 IPEX 外置天线。
6. **热/大电流**：5V 主走线 1.0mm、PTC 2A；功放满功率+大音量时请实测 5V 压降和 PTC/走线温升。
7. **原理图 DRC 警告**：无 error；有 `ATTRMATCHCODE`（库属性匹配）与 `CHECKFLOATPIN`（未用引脚悬空）两类 warning，前者不影响 BOM 的 LCSC 编号，后者是设计上有意不接。

---

## 6. 制造资料与验证结果

### 6.1 文件清单

| 文件 | 说明 |
|---|---|
| [outputs/schematic.pdf](outputs/schematic.pdf) | 原理图 PDF（1 页） |
| [outputs/schematic.png](outputs/schematic.png) | 原理图 PNG（1800×1284） |
| [outputs/schematic.svg](outputs/schematic.svg) | 原理图 SVG（矢量） |
| [outputs/pcb.pdf](outputs/pcb.pdf) | PCB PDF（6 页，含各层/丝印等） |
| [outputs/pcb-preview.png](outputs/pcb-preview.png) | PCB 预览（嘉立创EDA 画布截图，924×503） |
| [outputs/gerber.zip](outputs/gerber.zip) | Gerber + 钻孔 + Flying Probe；含 Top/Bottom、丝印、阻焊、锡膏、板框、钻孔等 |
| [outputs/BOM.xlsx](outputs/BOM.xlsx) | BOM（14 行，21 个器件，含 LCSC 编号） |
| [outputs/PickAndPlace.xlsx](outputs/PickAndPlace.xlsx) | 坐标文件（21 个器件，mm，含 THT/SMD 标注） |
| [outputs/netlist.net](outputs/netlist.net) | Protel 2.0 网表（22 个网络） |
| `outputs/3D.step`（约 23MB，本仓库未包含；可由 EDA 工程导出） | 装配体 STEP（自动生成简化 3D 模型，仅作机械参考） |
| [outputs/DRC-report.json](outputs/DRC-report.json) | 原理图/PCB DRC 结果摘要 |
| [outputs/pcb-info.txt](outputs/pcb-info.txt) | PCB 统计信息（器件/焊盘/网络/过孔/铺铜） |

### 6.2 验证

- **PCB DRC**：`passed`，0 error / 0 warning；`check(true,false,false)` 返回 `true`。
- **原理图 DRC**：0 error；2 类 warning：`ATTRMATCHCODE`（12 个对象：J1–J9、C1、C2、C4）与 `CHECKFLOATPIN`（未使用引脚，摄像头/PSRAM/USB/UART0 等）。
- **网表**：22 个网络，未布线 0；PCB 统计 21 个器件、98 个焊盘、16 个过孔、4 个 NPTH、1 个铺铜区域。
- **板子尺寸**：3937mil × 2952.8mil = 100mm × 75mm。
- **Gerber**：已包含顶/底层铜、顶/底丝印、顶/底阻焊、顶锡膏、板框、文档层、钻孔图、PTH/NPTH/Via 钻孔、Flying Probe；共 15 个文件。
- **BOM**：J1–J9 的 Supplier 字段为空，但 `Supplier Part` 均已有 LCSC 编号（如 C50984）；下单前请核对 LCSC 库存、封装和 SMT/THT 类型。
- **坐标文件**：X 为常规值、Y 为 EDA 画布负值（原点在左上、向下为负）；THT 器件的 `SMD` 列标为 No。用于 SMT 下单时以平台解析为准。
- **3D STEP**：23.5MB；对没有 STEP 模型的器件自动生成方块，不适合精密结构配合。

### 6.3 复现/过程记录

制作过程使用嘉立创EDA专业版命令行 `lceda-pro`（v4.1.105，Windows）：

1. `lceda-pro doctor`：确认 `connected:true`、`versionMatch:true`；
2. `lceda-pro open --path "D:\02_AI\02ai_practice\PCB\ESP32-S3-CAM-Expansion\ESP32-S3-CAM-Expansion.eprj3"`；
3. 通过 Source API 建原理图（21 器件 / 71 导线 / 71 网络标签 / 13 文本；DRC 无 error）；
4. 导入 PCB，自动布线布通 14 个信号网络，手动重布 5V/3V3/DEV_5V0/LED_A/VIN/VF/VSW 电源网络，并铺 GND 底层实心铜；
5. 加 4 个 3.2mm NPTH 安装孔与 10 个丝印文本；保存；
6. 导出原理图 PDF/PNG/SVG、PCB PDF、Gerber、BOM、坐标文件、3D STEP、网表与 DRC 报告；
7. 关闭会话（见最终汇报）。

过程脚本保存在 [scripts/](scripts/)（`build_final.js`、`pcb_place.js`、`auto_route.js`、`route_power2.js`、`add_silk.js`、导出与检查脚本）。脚本依赖当时会话/工程状态，直接重跑可能重复添加或改动 PCB，仅作为过程记录。

为把工程放在 D 盘，制作时临时修改了 `C:\Users\Thinkpad\Documents\LCEDA-Pro\config.json` 的 `APP_PROJECT_DIR`（备份在 `D:\02_AI\02ai_practice\.tmp\lceda\config.backup.json`）；完成并关闭会话后已恢复原配置。工程自身已完整保存在 D 盘，不依赖该配置。

---

## 7. 参考资料

- [GOOUUU_ESP32-S3-CAM README（40P 引脚图）](https://github.com/profharris/GOOUUU_ESP32-S3-CAM)（raw: <https://raw.githubusercontent.com/profharris/GOOUUU_ESP32-S3-CAM/main/README.md>）
- [GOOUUU-Tech-ESP32-S3-CAM-Expansion-Board](https://github.com/profharris/GOOUUU-Tech-ESP32-S3-CAM-Expansion-Board)
- [凌顺实验室：ESP32 + MAX98357 模块（引脚顺序 VIN/GND/SD/GAIN/DIN/BCLK/LRC）](https://lingshunlab.com/book/esp32/esp32-play-internet-mp3-using-max98357a-i2s-amplifier-board)
- [Adafruit MAX98357 引脚说明（GAIN/SD 行为）](https://learn.adafruit.com/adafruit-max98357-i2s-class-d-mono-amp/pinouts)
- [嘉立创EDA专业版 CLI for AI 指南](https://prodocs.lceda.cn/storage/texts/api/guide/cli-for-ai.md)
- [小智 KT0373_CAM 参考（I2S 引脚方案，本次未采用）](https://www.keyesrobot.cn/projects/xiaozhi/zh-cn/latest/KT0373_CAM/s3cam.html)

---

*版本：V1.0 · 2026-12-23 · 设计：Actanwww（AI 辅助）· 嘉立创EDA专业版*
