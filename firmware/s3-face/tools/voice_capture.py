#!/usr/bin/env python
"""语音链路验收小工具（开发用）。

用法（需先烧好当前固件、COM14 连接电脑、网关 8000 端口运行且 SAVE_UPLOADS=1）：

  python s3-face/tools/voice_capture.py beep --port COM14
      发串口 B，听喇叭 3 声 1kHz 滴声。

  python s3-face/tools/voice_capture.py record --seconds 6 --port COM14
      发串口 v 开始录音，等 N 秒后发 v 停止（等同触摸两下），等待网关收到
      voice_ask 上传，然后分析最新 WAV 的采样统计并复制到 s3-face/ 下。
"""
from __future__ import annotations

import argparse
import array
import math
import shutil
import sys
import time
import wave
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
UPLOADS = ROOT / "medbox-gateway" / "data" / "uploads"
OUT_DIR = ROOT / "s3-face"


def open_serial(port: str, baud: int = 115200):
    import serial  # pyserial

    ser = serial.Serial(port, baud, timeout=0.2)
    ser.dtr = False
    ser.rts = False
    return ser


def drain(ser, seconds: float) -> str:
    raw = bytearray()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        chunk = ser.read(4096)
        if chunk:
            raw.extend(chunk)
    return raw.decode("utf-8", "replace")


def wait_commands(ser, timeout: float = 8.0) -> str:
    raw = bytearray()
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        chunk = ser.read(4096)
        if chunk:
            raw.extend(chunk)
            if b"Commands:" in raw:
                break
    ser.reset_input_buffer()
    return raw.decode("utf-8", "replace")


def latest_upload_since(stamp: float) -> Path | None:
    candidates = [p for p in UPLOADS.glob("*.wav") if p.stat().st_mtime >= stamp - 1]
    return max(candidates, key=lambda p: p.stat().st_mtime) if candidates else None


def analyse(path: Path) -> None:
    w = wave.open(str(path), "rb")
    n = w.getnframes()
    sr = w.getframerate()
    ch = w.getnchannels()
    raw = w.readframes(n)
    w.close()
    a = array.array("h")
    a.frombytes(raw[: (len(raw) // 2) * 2])
    frames = n
    print(f"WAV: {path.name}  sr={sr} ch={ch} dur={frames / sr:.2f}s bytes={path.stat().st_size}")
    if not a:
        print("  (empty)")
        return
    mn, mx = min(a), max(a)
    mean_abs = sum(abs(x) for x in a) / len(a)
    rms = math.sqrt(sum(x * x for x in a) / len(a))
    nonzero = sum(1 for x in a if x != 0)
    print(f"  min={mn} max={mx} mean|x|={mean_abs:.1f} rms={rms:.1f} nonzero={nonzero}/{len(a)} ({nonzero / len(a):.1%})")
    print("  每秒 RMS:")
    for sec in range(0, int(frames / sr) + 1):
        seg = a[sec * sr : (sec + 1) * sr]
        if seg:
            r = math.sqrt(sum(x * x for x in seg) / len(seg))
            print(f"    {sec:2d}s  rms={r:8.1f}  max={max(abs(x) for x in seg)}")


def cmd_beep(args) -> int:
    ser = open_serial(args.port)
    try:
        log = wait_commands(ser)
        print("boot:", "Commands:" in log)
        ser.write(b"B")
        ser.flush()
        out = drain(ser, 2.5)
        for line in out.splitlines():
            if any(k in line for k in ("VOICE", "beep", "BOARD")):
                print(line.strip()[:160])
    finally:
        ser.close()
    return 0


def cmd_record(args) -> int:
    ser = open_serial(args.port)
    stamp = time.time()
    try:
        log = wait_commands(ser)
        print("boot:", "Commands:" in log)
        ser.write(b"v")
        ser.flush()
        print(f"录音 {args.seconds} 秒，请现在对着 INMP441 说话……", flush=True)
        time.sleep(args.seconds)
        ser.write(b"v")
        ser.flush()
        out = drain(ser, args.wait)
        for line in out.splitlines():
            if any(k in line for k in ("VOICE", "recorded", "touch", "asr", "reply")):
                print(line.strip()[:200])
    finally:
        ser.close()
    path = latest_upload_since(stamp)
    if not path:
        print("网关没有收到新的 WAV 上传（检查 WiFi / gateway）")
        return 1
    print(f"上传文件: {path}")
    analyse(path)
    dest = OUT_DIR / f"麦克风上传-{datetime.now().strftime('%Y%m%d-%H%M%S')}.wav"
    shutil.copy2(path, dest)
    print(f"已复制到 {dest}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("beep", "record"):
        p = sub.add_parser(name)
        p.add_argument("--port", default="COM14")
        if name == "record":
            p.add_argument("--seconds", type=float, default=6.0)
            p.add_argument("--wait", type=float, default=25.0)
    args = ap.parse_args()
    return cmd_beep(args) if args.cmd == "beep" else cmd_record(args)


if __name__ == "__main__":
    sys.exit(main())
