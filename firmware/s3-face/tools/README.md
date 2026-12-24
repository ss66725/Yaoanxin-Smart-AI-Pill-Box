# Medbox-S3 BLE 调试工具（Windows / Python 3.10+）

仅用于开发调试：M1 是明文 GATT，没有配对、加密、ACK、事件队列或计划同步。协议字段与安全边界见 [`../BLE_PROTOCOL.md`](../BLE_PROTOCOL.md)。

## 三步运行（PowerShell）

在 `s3-face\tools` 目录打开 PowerShell。

**第 1 步：创建虚拟环境并安装依赖（只需一次）**

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
```

> 需要 Python 3.10+ 和网络。若 pip 下载慢或解析报错，可重试或改用镜像：
> `.\.venv\Scripts\python.exe -m pip install -r requirements.txt -i https://pypi.tuna.tsinghua.edu.cn/simple`

**第 2 步：打开蓝牙，扫描 Medbox-S3**

```powershell
.\.venv\Scripts\python.exe .\ble_medbox.py scan --scan-timeout 10
```

记下输出的地址/系统标识（下面用 `<ADDR>` 代指，**不要写死 MAC**）。看不到时先试 `scan --all`。

**第 3 步：跑最短流程，或按特征单独调试**

```powershell
# 自动扫描 → 连接 → 读 Device Info → 写当前时间 → 订阅并监听 30 秒
.\.venv\Scripts\python.exe .\ble_medbox.py test --seconds 30

# 已知地址时可直接连接，跳过扫描
.\.venv\Scripts\python.exe .\ble_medbox.py test --address "<ADDR>" --seconds 30
```

监听期间让已录入人脸正对摄像头完成一次识别，应看到类似输出：

```text
[notify 22:10:03] {"t":"face_checkin","event_id":1,"ts":1790000000,"face_id":1,"name":"DEMO USER 1","sim":0.60}
```

## 子命令与常用参数

| 子命令 | 作用 |
|---|---|
| `scan` | 扫描并列出 `Medbox-S3`；`--all` 列出所有 BLE 广播（排查名称问题） |
| `info` | 连接后读 `0xFFF1`，打印格式化的 Device Info JSON |
| `time` | 把当前 Unix 秒（纯十进制 ASCII，不带 `TIME ` 前缀/换行）写入 `0xFFF2` |
| `listen` | 订阅 `0xFFF3` 并逐条打印通知；默认 30 秒，可用 `--seconds` 改 |
| `test` | 最短流程：扫描（或 `--address`）→连接→读信息→校时→订阅并监听 |

通用参数：`--address "<ADDR>"` 直连并跳过扫描；`--scan-timeout SEC`（别名 `--timeout`，默认 8 秒）；`--connect-timeout SEC`（默认 20 秒）；`listen`/`test` 的 `--seconds SEC`（默认 30 秒）。`Ctrl+C` 可提前结束监听并断开连接。

单独调试示例：

```powershell
.\.venv\Scripts\python.exe .\ble_medbox.py info --address "<ADDR>"
.\.venv\Scripts\python.exe .\ble_medbox.py time --address "<ADDR>"
.\.venv\Scripts\python.exe .\ble_medbox.py listen --address "<ADDR>" --seconds 60
```

## Windows 蓝牙注意事项

- 需要 Windows 10/11 和可用的 **BLE** 适配器；在“设置 → 蓝牙和其他设备”打开蓝牙。虚拟机、远程桌面或仅支持经典蓝牙的适配器常常扫不到 BLE，可换 USB 蓝牙适配器/物理机重试。
- **M1 不需要先在 Windows 设置里配对**。若系统/驱动自动弹 PIN 或配对提示，不要把它当作协议步骤；当前协议未启用加密配对，遇到异常请记录固件版本与系统提示。
- 同一时间只让一台手机或 PC 连接；先断开/关闭其他调试点。连不上时给板子重新上电，再加大 `--scan-timeout`。
- 广播名可能在扫描响应里，脚本采用主动扫描；默认只显示名称完全等于 `Medbox-S3` 的设备。若 `scan --all` 也看不到任何设备，先排查蓝牙开关、驱动和广播。
- 若提示“未发现服务 0xFFF0 / 缺少特征”，通常说明板子里烧录的固件还不是带 BLE 的版本，或旁边有同名设备；用 `info` 的 Device Info JSON 进一步确认。
- 脚本会打印当前连接协商到的 ATT MTU。按协议样例，Device Info 约 114 字节、事件约 91 字节；如果 MTU 只有 23，默认通知最多 20 字节，可能收不到完整事件（表现为通知截断或 JSON 解析失败），需要固件/系统协商更大 MTU。
- `--address` 使用系统显示的地址或标识：Windows 通常是 `AA:BB:CC:DD:EE:FF` 形式，其他系统可能是 UUID。地址以扫描结果为准；脚本本身不包含任何设备 MAC。
- 读到事件不代表 `settimeofday` 一定成功；`time`/`test` 只保证 GATT 写完成，校时是否生效请看板子串口日志或之后事件里的 `ts`。
- 安全提醒：明文 GATT 可被附近设备读取/篡改时钟，事件包含姓名等个人信息；只在实验环境使用，分享日志前先脱敏。

## 本机验证记录

- Python 3.12.7（Windows）：已在本目录 `.venv` 安装 `bleak 3.1.0`；另用临时环境核对 `bleak 0.22.3` 的 API 兼容性；`py_compile` 通过。
- 未连接真实硬件、未运行真实 BLE 扫描/通知；`test`/通知路径的实际可用性取决于板端固件是否已实现 M1 GATT 服务并完成上板验证。
