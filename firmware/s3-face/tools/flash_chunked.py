"""模块化烧录 s3_face.bin（app 分区 0x10000），用于普通 esptool 卡 38% 的兜底。"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path

PYENV = Path(r"E:/Espressif/python_env/idf5.5_py3.12_env/Scripts/python.exe")
BIN = Path(__file__).resolve().parent.parent / "build" / "s3_face.bin"
PORT = "COM14"
BAUD = os.environ.get("FLASH_BAUD", "115200")
BASE = int(os.environ.get("FLASH_BASE", "0x10000"), 0)
CHUNK = int(os.environ.get("FLASH_CHUNK", str(512 * 1024)))
START_AT = int(os.environ.get("FLASH_START_AT", "0"))
END_AT = int(os.environ.get("FLASH_END_AT", str(10**12)))
LOGDIR = Path(__file__).resolve().parent.parent / "flash-chunks-logs"


def run_esptool(args: list[str], log_name: str, timeout: int = 90) -> tuple[bool, str]:
    LOGDIR.mkdir(exist_ok=True)
    cmd = [str(PYENV), "-m", "esptool", "--chip", "esp32s3", "-p", PORT, "-b", BAUD, *args]
    try:
        proc = subprocess.run(cmd, capture_output=True, timeout=timeout)
        out = (proc.stdout + proc.stderr).decode("utf-8", "replace")
    except subprocess.TimeoutExpired as exc:
        out = ((exc.stdout or b"") + (exc.stderr or b"") + b"\nTIMEOUT").decode("utf-8", "replace")
    (LOGDIR / log_name).write_text(out, encoding="utf-8")
    ok = "Hash of data verified." in out and "A fatal error" not in out
    return ok, out


def main() -> int:
    data = BIN.read_bytes()
    total = len(data)
    print(f"binary={total} bytes, chunks of {CHUNK}")
    tmpdir = Path(tempfile.mkdtemp(prefix="flash_chunks_"))
    for start in range(START_AT, min(total, END_AT), CHUNK):
        idx = start // CHUNK
        piece = data[start:start + CHUNK]
        part = tmpdir / f"part_{idx:02d}.bin"
        part.write_bytes(piece)
        addr = BASE + start
        flash_args = ["write_flash", "--flash_mode", "dio", "--flash_freq", "80m", "--flash_size", "16MB", hex(addr), str(part)]
        attempts = [
            ["--before", "default_reset", "--after", "no_reset"],
            ["--before", "no_reset", "--after", "no_reset"],
            ["--before", "default_reset", "--after", "no_reset"],
        ]
        ok = False
        for attempt, before in enumerate(attempts):
            ok, out = run_esptool(before + flash_args, f"chunk_{idx:02d}_try{attempt}.log")
            last = "\n".join(l for l in out.splitlines() if ("Wrote " in l or "Hash of data" in l or "A fatal" in l) )[-240:]
            print(f"chunk {idx:02d} @ 0x{addr:06x} len={len(piece)} try{attempt}: {'OK' if ok else 'FAIL'} | {last.replace(chr(10), ' / ')}", flush=True)
            if ok:
                break
        if not ok:
            print(f"STOP at chunk {idx}; need re-enter download mode and rerun", flush=True)
            return 2
    print("ALL CHUNKS OK", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
