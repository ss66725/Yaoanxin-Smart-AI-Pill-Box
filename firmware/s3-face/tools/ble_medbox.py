#!/usr/bin/env python3
"""Medbox-S3 BLE GATT 调试工具（Python 3.10+，依赖 bleak>=0.22）。

仅用于开发调试：M1 是明文 GATT，无配对、加密、ACK、事件队列或计划同步。
详细协议见同级目录上一层的 BLE_PROTOCOL.md。
"""

from __future__ import annotations

import argparse
import asyncio
import json
import math
import sys
import time
from dataclasses import dataclass
from typing import Any, Sequence

try:
    from bleak import BleakClient, BleakError, BleakScanner
    from bleak.backends.device import BLEDevice
except ImportError as exc:  # 允许在没装依赖时也给出可读提示
    print(
        "缺少依赖 bleak。请先执行：\n"
        "  python -m pip install -r requirements.txt",
        file=sys.stderr,
    )
    raise SystemExit(2) from exc


DEVICE_NAME = "Medbox-S3"
SERVICE_UUID = "0000fff0-0000-1000-8000-00805f9b34fb"
INFO_UUID = "0000fff1-0000-1000-8000-00805f9b34fb"
TIME_UUID = "0000fff2-0000-1000-8000-00805f9b34fb"
EVENT_UUID = "0000fff3-0000-1000-8000-00805f9b34fb"

CHAR_LABELS = {
    INFO_UUID: "0xFFF1 Device Info",
    TIME_UUID: "0xFFF2 Time Sync",
    EVENT_UUID: "0xFFF3 Event Log",
}

DEFAULT_SCAN_TIMEOUT = 8.0
DEFAULT_CONNECT_TIMEOUT = 20.0
DEFAULT_LISTEN_SECONDS = 30.0


class DeviceNotFoundError(RuntimeError):
    """扫描结束仍未找到广播名称为 Medbox-S3 的设备。"""


@dataclass(frozen=True)
class FoundDevice:
    name: str
    address: str
    rssi: int | None
    target: BLEDevice


def say(message: str = "") -> None:
    print(message, flush=True)


def warn(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


def configure_stdio() -> None:
    """尽量把控制台输出设为 UTF-8，避免 Windows 下中文/姓名输出编码报错。"""
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)
        if reconfigure is not None:
            try:
                reconfigure(encoding="utf-8", errors="replace")
            except (OSError, ValueError):
                pass


def positive_float(value: str) -> float:
    try:
        number = float(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError("需要大于 0 的数字") from exc
    if not math.isfinite(number) or number <= 0:
        raise argparse.ArgumentTypeError("需要大于 0 的数字")
    return number


def address_arg(value: str) -> str:
    value = value.strip()
    if not value:
        raise argparse.ArgumentTypeError("地址/标识不能为空")
    return value


def matches_medbox(name: str) -> bool:
    return name.strip() == DEVICE_NAME


def rssi_text(rssi: int | None) -> str:
    return f"{rssi} dBm" if rssi is not None else "未知"


async def scan_devices(scan_timeout: float) -> list[FoundDevice]:
    """扫描 BLE 广播，返回按信号从强到弱排序的全部设备。"""
    say(f"[scan] 正在扫描 BLE 广播 {scan_timeout:g} 秒 ...")
    results = await BleakScanner.discover(timeout=scan_timeout, return_adv=True)
    found: list[FoundDevice] = []
    # bleak >= 0.22：return_adv=True 时返回 {address: (BLEDevice, AdvertisementData)}
    for device, advertisement in results.values():
        name = advertisement.local_name or device.name or ""
        found.append(
            FoundDevice(
                name=name,
                address=device.address,
                rssi=advertisement.rssi,
                target=device,
            )
        )
    found.sort(key=lambda item: item.rssi if item.rssi is not None else -999, reverse=True)
    return found


def print_scan_results(devices: list[FoundDevice], show_all: bool) -> int:
    matches = [device for device in devices if matches_medbox(device.name)]
    if show_all:
        if not devices:
            say("[scan] 没有发现任何 BLE 广播设备。请确认蓝牙已打开且设备在广播。")
            return 1
        say(f"[scan] 共发现 {len(devices)} 台 BLE 设备（* 为名称匹配 {DEVICE_NAME}）：")
        for device in devices:
            mark = "*" if matches_medbox(device.name) else " "
            say(
                f"  {mark} {device.name or '(无名称)'} | {device.address} | "
                f"RSSI {rssi_text(device.rssi)}"
            )
        say(f"[scan] 其中 {DEVICE_NAME}：{len(matches)} 台。")
        return 0

    if not matches:
        say(
            f"[scan] 未找到 {DEVICE_NAME}（本次共发现 {len(devices)} 台 BLE 设备）。\n"
            "  排查：确认板子已上电且固件已启用 BLE 广播；断开其他已连接它的手机/PC；\n"
            "        靠近设备、加长 --scan-timeout，或用 `scan --all` 查看所有广播名称。"
        )
        return 1

    say(f"[scan] 找到 {len(matches)} 台 {DEVICE_NAME}：")
    for device in matches:
        say(f"  {device.address} | RSSI {rssi_text(device.rssi)}")
    return 0


async def resolve_target(address: str | None, scan_timeout: float) -> tuple[BLEDevice | str, str]:
    """有 --address 就直接用；否则扫描并选用信号最强的 Medbox-S3。"""
    if address is not None:
        say(f"[conn] 使用指定地址/标识：{address}（跳过扫描）")
        return address, address

    devices = await scan_devices(scan_timeout)
    matches = [device for device in devices if matches_medbox(device.name)]
    if not matches:
        raise DeviceNotFoundError(
            f"未找到广播名称为 {DEVICE_NAME} 的设备（扫描 {scan_timeout:g} 秒，"
            f"共发现 {len(devices)} 台 BLE 设备）。请确认设备已上电并在广播、"
            "没有其他 Central 占用它，必要时加大 --scan-timeout，或用 `scan --all` 排查。"
        )

    chosen = matches[0]  # 已按 RSSI 从强到弱排序
    if len(matches) > 1:
        others = "、".join(device.address for device in matches[1:])
        say(
            f"[scan] 发现 {len(matches)} 台同名设备，选用信号最强的 {chosen.address}"
            f"（RSSI {rssi_text(chosen.rssi)}）；其余：{others}。可用 --address 指定。"
        )
    else:
        say(f"[scan] 找到 {DEVICE_NAME}：{chosen.address}（RSSI {rssi_text(chosen.rssi)}）")
    return chosen.target, chosen.address


def get_mtu(client: BleakClient) -> int | None:
    try:
        mtu = int(client.mtu_size)
    except Exception:
        return None
    return mtu if mtu > 0 else None


async def disconnect_quietly(client: BleakClient) -> None:
    try:
        await client.disconnect()
    except Exception:
        pass  # 已经断开或后端报错不影响主流程结果


async def connect_client(
    target: BLEDevice | str, connect_timeout: float, label: str
) -> BleakClient:
    say(f"[conn] 正在连接 {label}（超时 {connect_timeout:g} 秒）...")
    client = BleakClient(target, timeout=connect_timeout)
    try:
        await client.connect()
    except BaseException:
        await disconnect_quietly(client)
        raise
    say(f"[conn] 已连接：{label}")
    mtu = get_mtu(client)
    if mtu is not None:
        say(f"[conn] 当前 ATT MTU：{mtu} 字节（单条通知负载上限约 {max(mtu - 3, 0)} 字节）")
    return client


def check_characteristics(client: BleakClient, required: list[tuple[str, str]]) -> None:
    """确认 0xFFF0 服务及所需的特征属性存在，提前给出比底层异常更清楚的提示。"""
    try:
        services = client.services
    except BleakError as exc:
        raise BleakError(f"GATT 服务发现失败：{exc}") from exc

    service = next(
        (item for item in services if str(item.uuid).lower() == SERVICE_UUID), None
    )
    if service is None:
        raise BleakError(
            f"未发现服务 0xFFF0（{SERVICE_UUID}）：固件可能尚未实现 BLE/GATT，"
            "或连接到了同名但不是 Medbox 的设备。"
        )

    characteristics = {str(item.uuid).lower(): item for item in service.characteristics}
    problems: list[str] = []
    for uuid, needed_property in required:
        label = CHAR_LABELS.get(uuid, uuid)
        characteristic = characteristics.get(uuid)
        if characteristic is None:
            problem = f"缺少 {label}"
            if problem not in problems:
                problems.append(problem)
            continue
        properties = [str(item).lower() for item in characteristic.properties]
        if needed_property not in properties:
            problems.append(
                f"{label} 缺少属性 {needed_property}（实际：{', '.join(properties) or '无'}）"
            )
    if problems:
        raise BleakError(
            "GATT 约定不匹配：" + "；".join(problems) + "。请确认固件已按 BLE_PROTOCOL.md 实现。"
        )


async def open_checked_client(
    args: argparse.Namespace, required: list[tuple[str, str]]
) -> BleakClient:
    target, label = await resolve_target(args.address, args.scan_timeout)
    client = await connect_client(target, args.connect_timeout, label)
    try:
        check_characteristics(client, required)
    except BaseException:
        await disconnect_quietly(client)
        raise
    return client


async def read_info(client: BleakClient) -> dict[str, Any]:
    raw = bytes(await client.read_gatt_char(INFO_UUID))
    say(f"[info] 读取 0xFFF1 Device Info（{len(raw)} 字节）：")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise BleakError(
            f"0xFFF1 不是合法的 UTF-8（{len(raw)} 字节）：{exc}；原始数据 hex={raw.hex(' ')}"
        ) from exc
    try:
        info = json.loads(text)
    except json.JSONDecodeError as exc:
        raise BleakError(
            f"0xFFF1 不是合法的 JSON：{exc}；原始文本：{text!r}"
        ) from exc
    if not isinstance(info, dict):
        raise BleakError(f"0xFFF1 应为 JSON 对象，实际是 {type(info).__name__}：{text!r}")
    say(json.dumps(info, ensure_ascii=False, indent=2))
    return info


async def write_current_time(client: BleakClient) -> int:
    epoch = int(time.time())
    payload = str(epoch).encode("ascii")
    say(f"[time] 写入 0xFFF2 Time Sync：{payload.decode('ascii')}（{len(payload)} 字节，当前 Unix 秒）")
    # 协议约定为带响应的 WRITE；只写纯数字，不带 TIME 前缀，也不带换行
    await client.write_gatt_char(TIME_UUID, payload, response=True)
    say("[time] GATT 写入完成；是否成功 settimeofday 请看设备串口日志或后续事件的 ts。")
    return epoch


def format_notification(data: bytes) -> tuple[str, bool]:
    """返回 (用于打印的文本, 是否为合法 JSON 对象)。"""
    stamp = time.strftime("%H:%M:%S")
    try:
        text = data.decode("utf-8").strip()
    except UnicodeDecodeError:
        return (
            f"[notify {stamp}] 非 UTF-8 数据（{len(data)} 字节）：{data.hex(' ')}",
            False,
        )
    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        return (
            f"[notify {stamp}] 非 JSON 数据（{len(data)} 字节）：{text!r}；hex={data.hex(' ')}",
            False,
        )
    if not isinstance(payload, dict):
        return (
            f"[notify {stamp}] 警告：JSON 不是对象（{len(data)} 字节）：{text!r}",
            False,
        )
    return f"[notify {stamp}] {text}", True


def make_notify_handler(counter: list[int]):
    def handle_notification(_sender: Any, data: bytearray) -> None:
        counter[0] += 1
        line, _is_valid = format_notification(bytes(data))
        say(line)

    return handle_notification


async def listen_events(client: BleakClient, seconds: float) -> bool:
    """订阅 0xFFF3 并监听 seconds 秒；正常监听完返回 True，连接提前断开返回 False。"""
    counter = [0]
    say(f"[listen] 订阅 0xFFF3 Event Log 通知，监听 {seconds:g} 秒（Ctrl+C 可提前结束）...")
    await client.start_notify(EVENT_UUID, make_notify_handler(counter))
    say("[listen] 订阅成功，等待通知；现在请让已录入者面对摄像头完成一次识别。")

    completed = True
    try:
        deadline = time.monotonic() + seconds
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            if not client.is_connected:
                warn("[listen] 连接已断开，停止监听。")
                completed = False
                break
            await asyncio.sleep(min(0.2, remaining))
    finally:
        try:
            if client.is_connected:
                await client.stop_notify(EVENT_UUID)
        except Exception:
            pass  # 断开连接时由 disconnect 清理；不覆盖原始异常

    say(f"[listen] 监听结束：共收到 {counter[0]} 条通知。")
    if completed and counter[0] == 0:
        say(
            "[listen] 提示：0 条通知可能是期间没有人脸识别/人脸未录入，或固件事件尚未接入 BLE。"
            "可看设备串口日志、稍后重试或加大 --seconds。"
        )
    return completed


async def run_scan(args: argparse.Namespace) -> int:
    devices = await scan_devices(args.scan_timeout)
    return print_scan_results(devices, show_all=args.all)


async def run_info(args: argparse.Namespace) -> int:
    client = await open_checked_client(args, [(INFO_UUID, "read")])
    try:
        await read_info(client)
        return 0
    finally:
        await disconnect_quietly(client)


async def run_time(args: argparse.Namespace) -> int:
    client = await open_checked_client(args, [(TIME_UUID, "write")])
    try:
        await write_current_time(client)
        return 0
    finally:
        await disconnect_quietly(client)


async def run_listen(args: argparse.Namespace) -> int:
    client = await open_checked_client(args, [(EVENT_UUID, "notify")])
    try:
        completed = await listen_events(client, args.seconds)
        return 0 if completed else 1
    finally:
        await disconnect_quietly(client)


async def run_test(args: argparse.Namespace) -> int:
    """最短流程：扫描（或 --address）→连接→读信息→校时→订阅并监听。"""
    target, label = await resolve_target(args.address, args.scan_timeout)
    client = await connect_client(target, args.connect_timeout, label)
    try:
        say("[test] 1/3 读取 0xFFF1 Device Info")
        check_characteristics(client, [(INFO_UUID, "read")])
        await read_info(client)

        say("[test] 2/3 写入 0xFFF2 当前 Unix 时间")
        check_characteristics(client, [(TIME_UUID, "write")])
        await write_current_time(client)

        say("[test] 3/3 订阅 0xFFF3 Event Log 并监听")
        check_characteristics(
            client, [(EVENT_UUID, "read"), (EVENT_UUID, "notify")]
        )
        completed = await listen_events(client, args.seconds)
        if not completed:
            return 1
        say("[test] 流程结束。")
        return 0
    finally:
        await disconnect_quietly(client)


def add_client_arguments(parser: argparse.ArgumentParser, with_seconds: bool = False) -> None:
    parser.add_argument(
        "--address",
        type=address_arg,
        metavar="ADDR",
        help="直接连接该地址/系统标识（跳过扫描）；省略则先按名称扫描",
    )
    parser.add_argument(
        "--scan-timeout",
        "--timeout",
        dest="scan_timeout",
        type=positive_float,
        default=DEFAULT_SCAN_TIMEOUT,
        metavar="SEC",
        help="扫描超时秒数，默认 %(default)s",
    )
    parser.add_argument(
        "--connect-timeout",
        type=positive_float,
        default=DEFAULT_CONNECT_TIMEOUT,
        metavar="SEC",
        help="连接超时秒数，默认 %(default)s",
    )
    if with_seconds:
        parser.add_argument(
            "--seconds",
            type=positive_float,
            default=DEFAULT_LISTEN_SECONDS,
            metavar="SEC",
            help="订阅通知并监听的秒数，默认 %(default)s",
        )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="ble_medbox.py",
        description=(
            f"Medbox-S3 BLE GATT 调试工具（设备名 {DEVICE_NAME}）。\n"
            "注意：M1 仅开发调试，明文 GATT，无配对/加密/ACK/事件队列/计划同步。"
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "示例：\n"
            "  python ble_medbox.py scan --scan-timeout 10\n"
            "  python ble_medbox.py scan --all\n"
            '  python ble_medbox.py info --address "<系统显示的地址或标识>"\n'
            "  python ble_medbox.py info\n"
            "  python ble_medbox.py time\n"
            "  python ble_medbox.py listen --seconds 60\n"
            "  python ble_medbox.py test --scan-timeout 10 --seconds 30"
        ),
    )
    subparsers = parser.add_subparsers(dest="command", required=True, metavar="<command>")

    scan_parser = subparsers.add_parser(
        "scan",
        help="扫描并列出 Medbox-S3（不改写设备）",
        description="扫描 BLE 广播；默认只显示名称精确匹配 Medbox-S3 的设备。",
    )
    scan_parser.add_argument(
        "--scan-timeout",
        "--timeout",
        dest="scan_timeout",
        type=positive_float,
        default=DEFAULT_SCAN_TIMEOUT,
        metavar="SEC",
        help="扫描超时秒数，默认 %(default)s",
    )
    scan_parser.add_argument(
        "--all",
        action="store_true",
        help="列出扫描到的所有 BLE 广播设备（排查名称/广播问题）",
    )
    scan_parser.set_defaults(func=run_scan)

    info_parser = subparsers.add_parser(
        "info",
        help="连接后读取 0xFFF1 Device Info 并打印 UTF-8 JSON",
        description="连接 Medbox-S3，读取 0xFFF1 并解析、打印 Device Info JSON。",
    )
    add_client_arguments(info_parser)
    info_parser.set_defaults(func=run_info)

    time_parser = subparsers.add_parser(
        "time",
        help="写当前 Unix 时间到 0xFFF2（十进制秒）",
        description="把当前 Unix epoch 秒以十进制 ASCII 写入 0xFFF2，用于设备校时。",
    )
    add_client_arguments(time_parser)
    time_parser.set_defaults(func=run_time)

    listen_parser = subparsers.add_parser(
        "listen",
        help="订阅 0xFFF3 通知并打印（默认 30 秒）",
        description="开启 0xFFF3 Event Log 的 NOTIFY，打印收到的事件 JSON。",
    )
    add_client_arguments(listen_parser, with_seconds=True)
    listen_parser.set_defaults(func=run_listen)

    test_parser = subparsers.add_parser(
        "test",
        help="最短流程：扫描→连接→读信息→校时→订阅并监听",
        description=(
            "依次执行 Device Info 读取、当前时间写入、Event Log 订阅与监听。"
            "省略 --address 时先扫描；不会读取历史事件或发送任何计划。"
        ),
    )
    add_client_arguments(test_parser, with_seconds=True)
    test_parser.set_defaults(func=run_test)

    return parser


async def async_main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return await args.func(args)
    except (DeviceNotFoundError, BleakError, OSError, EOFError, TimeoutError, ValueError) as exc:
        warn(f"[错误] {exc}")
        return 1


def main(argv: Sequence[str] | None = None) -> int:
    configure_stdio()
    try:
        return asyncio.run(async_main(argv))
    except KeyboardInterrupt:
        warn("\n[中断] 用户取消。")
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
