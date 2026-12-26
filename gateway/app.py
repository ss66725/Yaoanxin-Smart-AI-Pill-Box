"""AI 智能药盒 PC 网关（FastAPI + SQLite + TokenHub）。

严格实现 `../API_CONTRACT.md` 的 v1 契约：
- 药品 CRUD / dashboard 下次服药计算 / events / 提醒（TTS）
- 视觉识药（JSON 解析 + 原始文本）
- ESP32 板载摄像头：实时画面 GET /api/camera/snapshot.png、板子抓图识药 POST /api/device/medicine_scan
  （从 BOARD_URL/frame.rgb565 取 240x240 RGB565 big-endian 原始帧，纯标准库转 PNG）
- TTS（下载到 data/audio）、ASR、chat（P1）
- 设备：open 入队、command 轮询、state 上报/查询；MOCK_DEVICE=1 时由 mock_device 后台循环模拟开盖
- 到点自动提醒（P1）：scheduler.py 后台循环按药品 times 生成提醒（TTS + events），
  首页 dashboard.due_reminders 展示，POST /api/reminders/ack 确认/关闭；旧的手动触发接口保持兼容
- 三仓舵机（左/中/右独立）：POST /api/device/servo 入队（commands.cmd="servo" + payload），
  GET /api/device/command 下发，POST/GET /api/device/servo_state 上报/查询舵机状态
- 按键确认已服用（单用户）：POST /api/device/confirm_taken，request_id 幂等，来自到点提醒时自动 ack
- DHT11 环境：POST/GET /api/device/environment，超阈值只在状态迁移时写 environment_alerts
- 语音入口：POST /api/device/voice_ask（ASR → chat → PCM TTS），PCM 给 ESP32 MAX98357 直接 I2S 播放；
  聊天记录带 source（/api/chat 手机文字=text，voice_ask 板载语音=voice）
- 静态 Web：web/index.html 存在时 GET / 返回它；/api/* 始终优先
- 错误统一为 {"ok": false, "error": "..."}；任何 TokenHub 失败都不会以未捕获异常抛给 App

运行：`.venv\\Scripts\\python.exe -m uvicorn app:app --host 0.0.0.0 --port 8000`（在 medbox-gateway 目录下）
"""
from __future__ import annotations

import asyncio
import hashlib
import json  # (also imported indirectly elsewhere? add if not)
import logging
import math
import os
import re
import struct
import threading
import time
import unicodedata
import uuid
import zlib
from contextlib import asynccontextmanager, suppress
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Callable, Optional

import httpx
from fastapi import FastAPI, File, Form, HTTPException, Query, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse, Response
from pydantic import BaseModel
from starlette.exceptions import HTTPException as StarletteHTTPException

import db
import mock_device
import scheduler
import voice_fastpath
from tokenhub import TokenHubClient, TokenHubConfig, env_bool, load_dotenv

BASE_DIR = Path(__file__).resolve().parent
VERSION = "0.2.0"
DEVICE_ID_DEFAULT = "medbox-01"
DEFAULT_USER_ID = db.DEFAULT_USER_ID
DEFAULT_BOARD_URL = "http://10.164.233.157:8080"  # ESP32-S3 板载 HTTP 服务，可用 BOARD_URL 覆盖
BOARD_FRAME_PATH = "/frame.rgb565"
BOARD_FETCH_TIMEOUT_SECONDS = 8.0
CAMERA_WIDTH = 240
CAMERA_HEIGHT = 240
FRAME_RGB565_BYTES = CAMERA_WIDTH * CAMERA_HEIGHT * 2  # 115200 字节，无文件头
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

TTS_MAX_CHARS = 100          # TTS 文本上限（字符数），超出截断
TTS_PCM_SAMPLE_RATE = 16000  # 板子 MAX98357 走 16kHz / 16-bit / 单声道
TTS_PCM_CHANNELS = 1
TTS_PCM_SAMPLE_FORMAT = "s16le"
VISION_MAX_BYTES = 8 * 1024 * 1024
ASR_MAX_BYTES = 3 * 1024 * 1024
TIME_RE = re.compile(r"^([01]\d|2[0-3]):[0-5]\d$")
AUDIO_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\.(mp3|pcm)$")
AUDIO_MEDIA_TYPES = {"mp3": "audio/mpeg", "pcm": "audio/L16"}
DEVICE_ID_MAX_LEN = 64
REQUEST_ID_MAX_LEN = 64

# 三仓舵机（1=左 / 2=中 / 3=右）
SERVO_SLOTS = db.SERVO_SLOTS
SERVO_OPEN_DEFAULT_ANGLE = 180  # 2026-12-26 用户实测定：开盖 180°（对应固件 MEDBOX_SERVO_OPEN_DEG=180）
SERVO_CLOSE_DEFAULT_ANGLE = 135  # 2026-12-26 用户定：关闭 180→135（对应固件 MEDBOX_SERVO_CLOSE_DEG=135）
SERVO_ANGLE_MIN = 0
SERVO_ANGLE_MAX = 180

# DHT11 读数的物理合法范围（阈值本身另见 Config.env_*）
ENV_TEMP_MIN = -40.0
ENV_TEMP_MAX = 80.0
ENV_HUMIDITY_MIN = 0.0
ENV_HUMIDITY_MAX = 100.0
ENV_ALERTS_DEFAULT_LIMIT = 20
ENV_ALERTS_DASHBOARD_LIMIT = 5

VISION_MIME_BY_EXT = {"jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "webp": "image/webp"}
VISION_EXT_BY_MIME = {
    "image/jpeg": "jpg",
    "image/jpg": "jpg",
    "image/png": "png",
    "image/webp": "webp",
}
ASR_EXTENSIONS = {"wav", "mp3", "m4a", "aac", "ogg"}
ASR_EXT_BY_MIME = {
    "audio/wav": "wav",
    "audio/x-wav": "wav",
    "audio/wave": "wav",
    "audio/vnd.wave": "wav",
    "audio/mpeg": "mp3",
    "audio/mp3": "mp3",
    "audio/mp4": "m4a",
    "audio/x-m4a": "m4a",
    "audio/m4a": "m4a",
    "audio/aac": "aac",
    "audio/x-aac": "aac",
    "audio/ogg": "ogg",
    "application/ogg": "ogg",
}

# 模块导入时读取同目录 .env（不覆盖已有环境变量，不打印任何值）。
load_dotenv(BASE_DIR / ".env")

logger = logging.getLogger("medbox.gateway")


# ---------------------------------------------------------------------------
# 配置
# ---------------------------------------------------------------------------
def _to_float(value: Any, default: float) -> float:
    """转 float；非法值/NaN/Inf 一律回落到默认值（避免阈值比较出现意外）。"""
    try:
        number = float(value)
    except (TypeError, ValueError):
        return default
    if not math.isfinite(number):
        return default
    return number


def _env_float(name: str, default: float) -> float:
    raw = os.environ.get(name)
    if raw is None or not str(raw).strip():
        return default
    return _to_float(raw, default)


def normalize_board_url(value: Any) -> str:
    """规整板子地址：去空白、去末尾斜杠；空值回落到默认地址。"""
    text = str(value or "").strip().rstrip("/")
    return text or DEFAULT_BOARD_URL


BOARD_ROTATE_DEG = 90  # 摄像头侧装，默认顺时针 90° 转正
BOARD_ROTATE_ALLOWED = (0, 90, 180, 270)


def normalize_board_rotate(value: Any) -> int:
    """BOARD_ROTATE 只接受 0/90/180/270；非法/空值回落默认 90（不抛异常，网关必须能起）。"""
    if value in (None, ""):
        return BOARD_ROTATE_DEG
    try:
        deg = int(str(value).strip())
    except (TypeError, ValueError):
        return BOARD_ROTATE_DEG
    return deg if deg in BOARD_ROTATE_ALLOWED else BOARD_ROTATE_DEG


def board_frame_url(base_url: str) -> str:
    """板子原始 RGB565 帧地址：{BOARD_URL}/frame.rgb565。"""
    return normalize_board_url(base_url) + BOARD_FRAME_PATH


@dataclass
class Config:
    base_dir: Path = BASE_DIR
    db_path: Path = BASE_DIR / "data" / "medbox.db"
    audio_dir: Path = BASE_DIR / "data" / "audio"
    uploads_dir: Path = BASE_DIR / "data" / "uploads"
    web_dir: Path = BASE_DIR / "web"
    mock_device: bool = True          # MOCK_DEVICE，默认 1（无 S3 时模拟设备）
    mock_open_seconds: float = 4.0    # MOCK_OPEN_SECONDS
    mock_poll_seconds: float = 0.5    # mock 循环轮询间隔（契约 0.5s；测试可调小）
    seed_demo: bool = True            # SEED_DEMO
    save_uploads: bool = False        # SAVE_UPLOADS（调试用，保存识药/ASR 上传原件）
    confirm_snapshot_enabled: bool = True   # CONFIRM_SNAPSHOT：按确认按钮时抓板载摄像头几帧
    missed_grace_seconds: float = 600.0     # MISSED_GRACE_SECONDS：到点后多久仍未确认算漏服（<=0 关闭）
    device_id: str = DEVICE_ID_DEFAULT
    device_user_id: int = DEFAULT_USER_ID   # DEVICE_USER_ID：板子按键确认归属的用药人（默认 1）
    board_url: str = DEFAULT_BOARD_URL  # BOARD_URL：ESP32 板载画面服务地址
    board_rotate: int = BOARD_ROTATE_DEG  # BOARD_ROTATE：顺时针旋转角度（0/90/180/270）
    scheduler_enabled: bool = True    # SCHEDULER_ENABLED，默认 1（自动到点提醒）
    scheduler_interval_seconds: float = 15.0  # SCHEDULER_INTERVAL_SECONDS，最小 5
    scheduler_clock: Optional[Callable[[], datetime]] = None  # 仅测试注入时间；None=真实本地时间
    # DHT11 环境阈值（ENV_TEMP_MIN_C / ENV_TEMP_MAX_C / ENV_HUMIDITY_MIN_PCT / ENV_HUMIDITY_MAX_PCT）
    env_temp_min_c: float = 2.0
    env_temp_max_c: float = 30.0
    env_humidity_min_pct: float = 20.0
    env_humidity_max_pct: float = 70.0
    env_voice_alert_enabled: bool = True  # ENV_VOICE_ALERT：越界时通过功放语音播报环境异常
    servo_voice_enabled: bool = True  # SERVO_VOICE：舵机开/关（以及开盖）时通过功放语音播报
    servo_auto_enabled: bool = True  # SERVO_AUTO：到点自动打开药品所在药仓、按确认按钮自动关闭
    tokenhub: TokenHubConfig = field(default_factory=TokenHubConfig)

    def __post_init__(self) -> None:
        self.base_dir = Path(self.base_dir)
        for name in ("db_path", "audio_dir", "uploads_dir", "web_dir"):
            p = Path(getattr(self, name))
            if not p.is_absolute():
                p = self.base_dir / p
            setattr(self, name, p)
        try:
            self.mock_open_seconds = max(0.0, float(self.mock_open_seconds))
        except (TypeError, ValueError):
            self.mock_open_seconds = 4.0
        try:
            self.mock_poll_seconds = max(0.01, float(self.mock_poll_seconds))
        except (TypeError, ValueError):
            self.mock_poll_seconds = 0.5
        self.device_id = (self.device_id or DEVICE_ID_DEFAULT).strip() or DEVICE_ID_DEFAULT
        self.board_url = normalize_board_url(self.board_url)
        self.scheduler_enabled = bool(self.scheduler_enabled)
        self.scheduler_interval_seconds = scheduler.clamp_interval_seconds(self.scheduler_interval_seconds)
        self.env_temp_min_c = _to_float(self.env_temp_min_c, 2.0)
        self.env_temp_max_c = _to_float(self.env_temp_max_c, 30.0)
        self.env_humidity_min_pct = _to_float(self.env_humidity_min_pct, 20.0)
        self.env_humidity_max_pct = _to_float(self.env_humidity_max_pct, 70.0)
        self.missed_grace_seconds = max(0.0, _to_float(self.missed_grace_seconds, 600.0))
        self.device_user_id = max(1, int(_to_float(self.device_user_id, DEFAULT_USER_ID)))
        # 上下限写反了就对调：宁可跑起来给出合理判断，也不要让每个读数都报警。
        if self.env_temp_min_c > self.env_temp_max_c:
            self.env_temp_min_c, self.env_temp_max_c = self.env_temp_max_c, self.env_temp_min_c
        if self.env_humidity_min_pct > self.env_humidity_max_pct:
            self.env_humidity_min_pct, self.env_humidity_max_pct = (
                self.env_humidity_max_pct,
                self.env_humidity_min_pct,
            )

    @property
    def tokenhub_mock(self) -> bool:
        return bool(self.tokenhub.mock)

    @classmethod
    def from_env(cls, base_dir: Optional[str | Path] = None, **overrides: Any) -> "Config":
        """从环境变量（含已加载的 .env）构造配置；overrides 可覆盖任意字段。

        单测用法：Config.from_env(db_path=tmp/"t.db", seed_demo=False, tokenhub_mock=True, ...)
        """
        base = Path(base_dir).resolve() if base_dir else BASE_DIR
        raw_db = (os.environ.get("DB_PATH") or "data/medbox.db").strip() or "data/medbox.db"
        db_path = Path(raw_db).expanduser()
        if not db_path.is_absolute():
            db_path = (base / db_path).resolve()
        tokenhub_mock = env_bool("TOKENHUB_MOCK", False)
        cfg = cls(
            base_dir=base,
            db_path=db_path,
            audio_dir=(base / "data" / "audio").resolve(),
            uploads_dir=(base / "data" / "uploads").resolve(),
            web_dir=(base / "web").resolve(),
            mock_device=env_bool("MOCK_DEVICE", True),
            mock_open_seconds=_env_float("MOCK_OPEN_SECONDS", 4.0),
            seed_demo=env_bool("SEED_DEMO", True),
            save_uploads=env_bool("SAVE_UPLOADS", False),
            confirm_snapshot_enabled=env_bool("CONFIRM_SNAPSHOT", True),
            missed_grace_seconds=_env_float("MISSED_GRACE_SECONDS", 600.0),
            device_id=(os.environ.get("DEVICE_ID") or DEVICE_ID_DEFAULT).strip() or DEVICE_ID_DEFAULT,
            device_user_id=int(_env_float("DEVICE_USER_ID", DEFAULT_USER_ID)),
            board_url=normalize_board_url(os.environ.get("BOARD_URL")),
            board_rotate=normalize_board_rotate(os.environ.get("BOARD_ROTATE")),
            scheduler_enabled=env_bool("SCHEDULER_ENABLED", True),
            scheduler_interval_seconds=_env_float("SCHEDULER_INTERVAL_SECONDS", 15.0),
            env_temp_min_c=_env_float("ENV_TEMP_MIN_C", 2.0),
            env_temp_max_c=_env_float("ENV_TEMP_MAX_C", 30.0),
            env_humidity_min_pct=_env_float("ENV_HUMIDITY_MIN_PCT", 20.0),
            env_humidity_max_pct=_env_float("ENV_HUMIDITY_MAX_PCT", 70.0),
            env_voice_alert_enabled=env_bool("ENV_VOICE_ALERT", True),
            servo_voice_enabled=env_bool("SERVO_VOICE", True),
            servo_auto_enabled=env_bool("SERVO_AUTO", True),
            tokenhub=TokenHubConfig.from_env(mock=tokenhub_mock),
        )
        for key, value in overrides.items():
            if key == "tokenhub_mock":
                cfg.tokenhub.mock = bool(value)
            elif hasattr(cfg, key):
                setattr(cfg, key, value)
            else:
                raise TypeError(f"未知配置项：{key}")
        cfg.__post_init__()
        return cfg


# ---------------------------------------------------------------------------
# 纯函数：提醒文本 / 下次服药 / TTS 文本规整
# ---------------------------------------------------------------------------
def compute_next_dose(medicines: list[dict], now: Optional[datetime] = None) -> Optional[dict]:
    """返回当前时间（按分钟）之后最近的 active 药品时间；跨天按第二天算；没有则 None。

    同一分钟（HH:MM 等于当前分钟）视为“就是现在”，in_minutes=0。
    并列时取 medicine_id 更小、再取时间更早者。
    """
    if now is None:
        now = datetime.now()
    now_min = now.replace(second=0, microsecond=0)
    best_key: Optional[tuple[int, int, str]] = None
    best: Optional[dict] = None
    for med in medicines or []:
        if not med.get("active", True):
            continue
        for time_str in med.get("times") or []:
            if not isinstance(time_str, str) or not TIME_RE.match(time_str):
                continue
            hour, minute = int(time_str[:2]), int(time_str[3:5])
            candidate = now_min.replace(hour=hour, minute=minute)
            if candidate < now_min:
                candidate += timedelta(days=1)
            in_minutes = int((candidate - now_min).total_seconds() // 60)
            key = (in_minutes, int(med.get("id") or 0), time_str)
            if best_key is None or key < best_key:
                best_key = key
                best = {
                    "medicine_id": med.get("id"),
                    "name": med.get("name", ""),
                    "spec": med.get("spec", ""),
                    "usage": med.get("usage", ""),
                    "time": time_str,
                    "in_minutes": in_minutes,
                }
    return best


def build_reminder_text(medicine: dict) -> str:
    """提醒文案：该吃药了，{药名}，{用法}。 用法为空时省略。"""
    name = str(medicine.get("name") or "").strip()
    usage = str(medicine.get("usage") or "").strip().rstrip("。；;，,. ")
    if usage:
        return f"该吃药了，{name}，{usage}。"
    return f"该吃药了，{name}。"


def normalize_tts_text(text: str) -> str:
    """规整 TTS 文本（空白折叠）并按 100 字符截断；返回可直接合成的文本。"""
    compact = re.sub(r"\s+", " ", str(text or "")).strip()
    return compact[:TTS_MAX_CHARS]


def build_environment_voice_text(
    temp_c: float,
    humidity_pct: float,
    *,
    temp_min_c: float,
    temp_max_c: float,
    humidity_min_pct: float,
    humidity_max_pct: float,
) -> str:
    """环境越界时的口语化播报文案；全部正常时返回空串。

    例：温度 35℃、上限 30℃ → 「环境异常：温度偏高，当前35摄氏度，超过上限30摄氏度。请检查药盒环境。」
    文案只用常见中文单位，避免 TTS 把 ℃ / > 读错。
    """
    parts: list[str] = []
    if temp_c < temp_min_c:
        parts.append(f"温度偏低，当前{temp_c:g}摄氏度，低于下限{temp_min_c:g}摄氏度")
    elif temp_c > temp_max_c:
        parts.append(f"温度偏高，当前{temp_c:g}摄氏度，超过上限{temp_max_c:g}摄氏度")
    if humidity_pct < humidity_min_pct:
        parts.append(f"湿度偏低，当前湿度{humidity_pct:g}%，低于下限{humidity_min_pct:g}%")
    elif humidity_pct > humidity_max_pct:
        parts.append(f"湿度偏高，当前湿度{humidity_pct:g}%，超过上限{humidity_max_pct:g}%")
    if not parts:
        return ""
    return normalize_tts_text("环境异常：" + "；".join(parts) + "。请检查药盒环境。")


_SERVO_SLOT_SPOKEN = {1: "左仓", 2: "中仓", 3: "右仓"}


def build_servo_voice_text(
    slot: int,
    action: str,
    slot_names: Optional[dict[int, str]] = None,
) -> str:
    """舵机操作的口语化播报文案；非法 slot/action 返回空串。

    例：slot=1, action=open → 「左仓已打开。」；slot=3, action=close → 「右仓已关闭。」
    传入 slot_names 时优先用用户自定义的仓位名称（左/中/右只是默认名）。
    """
    name = _SERVO_SLOT_SPOKEN.get(int(slot)) if isinstance(slot, int) and not isinstance(slot, bool) else None
    if name is not None and isinstance(slot_names, dict):
        custom = str(slot_names.get(int(slot)) or "").strip()
        if custom:
            name = custom
    act = (action or "").strip().lower() if isinstance(action, str) else ""
    if name is None or act not in ("open", "close"):
        return ""
    return f"{name}已{'打开' if act == 'open' else '关闭'}。"


def validate_times(times: Optional[list[str]]) -> list[str]:
    """校验 HH:MM 并去重（保持原顺序）。空列表合法。"""
    if times is None:
        return []
    cleaned: list[str] = []
    seen: set[str] = set()
    for raw in times:
        if isinstance(raw, str):
            # 兼容中文输入法打出的全角冒号/全角数字：08：00 → 08:00。
            # 服务端只做字符规范化，不自动补前导零（8:00 仍然不合法）。
            candidate = unicodedata.normalize("NFKC", raw.strip())
        else:
            candidate = ""
        if not isinstance(raw, str) or not TIME_RE.match(candidate):
            raise HTTPException(status_code=400, detail=f"服药时间格式应为 HH:MM（24 小时制），收到：{raw!r}")
        value = candidate
        if value not in seen:
            seen.add(value)
            cleaned.append(value)
    return cleaned


# ---------------------------------------------------------------------------
# 纯函数：RGB565 big-endian 原始帧 -> PNG（仅用标准库 zlib/struct，不引入 Pillow/numpy）
# ---------------------------------------------------------------------------
def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    """PNG 数据块：长度(4 字节大端) + 类型(4) + 数据 + CRC32(4 字节大端)。"""
    checksum = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", checksum)


def rgb565be_to_png(raw: bytes, width: int = CAMERA_WIDTH, height: int = CAMERA_HEIGHT, *, flip_horizontal: bool = False, rotate: int = 0) -> bytes:
    """把 big-endian RGB565 原始像素（每像素 2 字节、无文件头）编码为 8-bit RGB PNG。

    - 像素布局：高字节在前；R=高 5 位，G=中间 6 位，B=低 5 位。
    - 8-bit 扩展用“高位复制”：R/B 的 5 位扩展到 8 位、G 的 6 位扩展到 8 位，
      所以 0xF800 纯红、0x07E0 纯绿、0x001F 纯蓝、0xFFFF 纯白、0x0000 纯黑。
    - PNG 结构：签名 + IHDR（真彩色 RGB、8 bit、无隔行）+ IDAT（zlib，每行 filter=0）+ IEND。
    - 长度必须恰好是 width*height*2，否则抛 ValueError（接口层转 502）。
    - flip_horizontal=True 时左右镜像（板载 OV3660 原始帧的文字是镜像的；预览/识药前翻正）。
    - rotate 为顺时针角度（0/90/180/270）：摄像头侧装，默认 90° 转正；90/270 时输出宽高互换。
    """
    width, height = int(width), int(height)
    if width <= 0 or height <= 0:
        raise ValueError("图片宽高必须为正整数")
    expected = width * height * 2
    try:
        data = bytes(raw)
    except TypeError:
        raise ValueError("RGB565 帧必须是字节串")
    if len(data) != expected:
        raise ValueError(f"RGB565 帧长度不对：期望 {expected} 字节，收到 {len(data)} 字节")

    rot = int(rotate) % 360
    if rot not in (0, 90, 180, 270):
        raise ValueError(f"rotate 只能是 0/90/180/270，收到 {rotate}")
    out_w, out_h = (height, width) if rot in (90, 270) else (width, height)

    scanlines = bytearray(out_h * (1 + out_w * 3))
    pos = 0
    for y in range(out_h):
        scanlines[pos] = 0  # 每行 PNG filter type 0（None）
        pos += 1
        for x in range(out_w):
            if rot == 90:
                sx, sy = y, height - 1 - x
            elif rot == 180:
                sx, sy = width - 1 - x, height - 1 - y
            elif rot == 270:
                sx, sy = width - 1 - y, x
            else:
                sx, sy = x, y
            if flip_horizontal:
                sx = width - 1 - sx
            src = (sy * width + sx) * 2
            hi = data[src]
            lo = data[src + 1]
            r5 = hi >> 3
            g6 = ((hi & 0x07) << 3) | (lo >> 5)
            b5 = lo & 0x1F
            scanlines[pos] = (r5 << 3) | (r5 >> 2)
            scanlines[pos + 1] = (g6 << 2) | (g6 >> 4)
            scanlines[pos + 2] = (b5 << 3) | (b5 >> 2)
            pos += 3

    ihdr = struct.pack(">IIBBBBB", out_w, out_h, 8, 2, 0, 0, 0)  # RGB, 8bit, deflate, filter 0, 无隔行
    return (
        PNG_SIGNATURE
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", zlib.compress(bytes(scanlines), 6))
        + _png_chunk(b"IEND", b"")
    )


# ---------------------------------------------------------------------------
# 请求体模型
# ---------------------------------------------------------------------------
class MedicineIn(BaseModel):
    user_id: Optional[int] = None
    slot: Optional[int] = 1
    name: str = ""
    spec: Optional[str] = ""
    usage: Optional[str] = ""
    times: Optional[list[str]] = None
    active: bool = True


class MedicinePatch(BaseModel):
    """PATCH /api/medicines/{id}：只更新传入的字段。"""

    user_id: Optional[int] = None
    slot: Optional[int] = None
    name: Optional[str] = None
    spec: Optional[str] = None
    usage: Optional[str] = None
    times: Optional[list[str]] = None
    active: Optional[bool] = None


class SlotNameItem(BaseModel):
    slot: int
    name: str = ""


class SlotNamesIn(BaseModel):
    """PUT /api/slot_names：一次提交 1/2/3 三个仓位的名称。"""

    items: Optional[list[SlotNameItem]] = None


class EventIn(BaseModel):
    user_id: Optional[int] = None
    medicine_id: Optional[int] = None
    type: str = ""
    scheduled_at: Optional[str] = None


class OpenIn(BaseModel):
    user_id: Optional[int] = None
    reason: str = "manual"
    medicine_id: Optional[int] = None


class StateIn(BaseModel):
    device_id: Optional[str] = None
    lid: str = ""
    online: Optional[bool] = None


class FaceCheckinIn(BaseModel):
    device_id: Optional[str] = None
    face_id: int
    name: str = ""
    similarity: float = 0.0


class ServoIn(BaseModel):
    """三仓舵机命令：slot 1=左 / 2=中 / 3=右。"""

    slot: int
    action: str = ""
    angle: Optional[int] = None


class ServoStateItemIn(BaseModel):
    slot: int
    state: str = ""
    angle: Optional[int] = None


class ServoStateIn(BaseModel):
    device_id: Optional[str] = None
    states: Optional[list[ServoStateItemIn]] = None


class ConfirmTakenIn(BaseModel):
    """按键确认已服用（单用户；所有字段都可省略）。"""

    device_id: Optional[str] = None
    face_id: Optional[int] = None
    user_id: Optional[int] = None
    medicine_id: Optional[int] = None
    request_id: Optional[str] = None


class EnvironmentIn(BaseModel):
    device_id: Optional[str] = None
    temp_c: Optional[float] = None
    humidity_pct: Optional[float] = None


class TriggerIn(BaseModel):
    user_id: Optional[int] = None
    medicine_id: Optional[int] = None


class ReminderAckIn(BaseModel):
    id: int


class TtsIn(BaseModel):
    text: str = ""
    voice_id: Optional[int] = None


class ChatIn(BaseModel):
    user_id: Optional[int] = None
    message: str = ""


class UserIn(BaseModel):
    name: str = ""
    relation: str = ""


class UserPatch(BaseModel):
    name: Optional[str] = None
    relation: Optional[str] = None


# ---------------------------------------------------------------------------
# 应用工厂
# ---------------------------------------------------------------------------
def create_app(config: Optional[Config] = None) -> FastAPI:
    cfg = config or Config.from_env()
    cfg.db_path.parent.mkdir(parents=True, exist_ok=True)
    cfg.audio_dir.mkdir(parents=True, exist_ok=True)
    if cfg.save_uploads:
        cfg.uploads_dir.mkdir(parents=True, exist_ok=True)
    db.init_db(
        cfg.db_path,
        seed_demo=cfg.seed_demo,
        mock_device=cfg.mock_device,
        device_id=cfg.device_id,
    )
    client = TokenHubClient(cfg.tokenhub)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        device_task: Optional[asyncio.Task] = None
        reminder_task: Optional[asyncio.Task] = None
        if cfg.mock_device:
            device_task = asyncio.create_task(
                mock_device.mock_device_loop(
                    cfg.db_path,
                    cfg.device_id,
                    cfg.mock_open_seconds,
                    cfg.mock_poll_seconds,
                ),
                name="mock-device-loop",
            )
            logger.info(
                "mock 设备循环已启动（device_id=%s, open_seconds=%s, poll_seconds=%s）",
                cfg.device_id,
                cfg.mock_open_seconds,
                cfg.mock_poll_seconds,
            )
        if cfg.scheduler_enabled:
            def _enqueue_reminder_speech(reminder: dict) -> None:
                """到点提醒生成后：先打开该药所在药仓，再生成/下发语音播报（带缓存）。

                播报文案 = 「{药仓名}已打开。该吃药了，{药名}…」（药仓名默认左/中/右仓，
                可在 App 仓位管理里改名）。SERVO_AUTO=0 时只播报原提醒文案、不开仓。
                """
                text = normalize_tts_text(str(reminder.get("text") or ""))
                speech_text = text
                if cfg.servo_auto_enabled:
                    try:
                        med = db.get_medicine(
                            cfg.db_path,
                            int(reminder.get("medicine_id") or 0),
                            user_id=int(reminder.get("user_id") or DEFAULT_USER_ID),
                        )
                        slot = int((med or {}).get("slot") or 1)
                        if enqueue_slot_servo(
                            slot,
                            "open",
                            reason="auto_reminder_open",
                            medicine_id=reminder.get("medicine_id"),
                        ) is not None:
                            speech_text = f"{slot_display_name(slot)}已打开。{text}"
                    except Exception:
                        logger.exception("到点自动开仓失败：reminder_id=%s", reminder.get("id"))
                audio_url, pcm_error = tts_pcm_cached(speech_text, cfg.tokenhub.tts_voice_id, TTS_PCM_SAMPLE_RATE)
                if not audio_url:
                    logger.warning("提醒 PCM 生成失败，跳过板子语音播报：reminder_id=%s err=%s", reminder.get("id"), pcm_error)
                    return
                try:
                    command = db.add_command(
                        cfg.db_path,
                        device_id=cfg.device_id,
                        user_id=int(reminder.get("user_id") or DEFAULT_USER_ID),
                        cmd="remind",
                        reason="scheduled_reminder",
                        medicine_id=reminder.get("medicine_id"),
                        payload={"reminder_id": reminder.get("id"), "audio_url": audio_url, "text": speech_text},
                    )
                    logger.info("提醒语音命令已入队：command_id=%s reminder_id=%s", command.get("id"), reminder.get("id"))
                except Exception:
                    logger.exception("提醒语音命令入队失败：reminder_id=%s", reminder.get("id"))

            def _start_missed_speech(event: dict) -> None:
                """到点未确认被记漏服后：再让喇叭提醒一遍“该吃药了”。"""
                name = str(event.get("medicine_name") or "").strip().rstrip("。；;，,. ")
                text = f"该吃药了，{name}。您还没有按时服药。" if name else "该吃药了。您还没有按时服药。"
                threading.Thread(
                    target=_enqueue_speech_command,
                    kwargs={
                        "text": text,
                        "reason": "missed_reminder",
                        "medicine_id": event.get("medicine_id"),
                    },
                    name="missed-speech",
                    daemon=True,
                ).start()

            # 文本规则、TTS、落盘全部复用现有实现；调度器只负责「何时检查」与去重。
            reminder_task = asyncio.create_task(
                scheduler.run_scheduler_loop(
                    cfg.db_path,
                    tts=lambda text: client.tts(text, cfg.tokenhub.tts_voice_id),
                    store_audio=store_tts_audio,
                    text_builder=lambda medicine: normalize_tts_text(build_reminder_text(medicine)),
                    interval_seconds=cfg.scheduler_interval_seconds,
                    now_fn=cfg.scheduler_clock,
                    on_created=_enqueue_reminder_speech,
                    missed_grace_seconds=cfg.missed_grace_seconds,
                    on_missed=_start_missed_speech,
                ),
                name="medbox-scheduler-loop",
            )
            logger.info(
                "到点提醒调度器已启动（interval_seconds=%s, clock=%s）",
                cfg.scheduler_interval_seconds,
                "injected" if cfg.scheduler_clock is not None else "system",
            )
        else:
            logger.info("到点提醒调度器未启用（SCHEDULER_ENABLED=0）")
        app.state.mock_task = device_task
        app.state.scheduler_task = reminder_task
        try:
            yield
        finally:
            if device_task is not None:
                device_task.cancel()
                with suppress(asyncio.CancelledError, Exception):
                    await device_task
                app.state.mock_task = None
                logger.info("mock 设备循环已停止")
            if reminder_task is not None:
                reminder_task.cancel()
                with suppress(asyncio.CancelledError, Exception):
                    await reminder_task
                app.state.scheduler_task = None
                logger.info("到点提醒调度器已停止")

    app = FastAPI(
        title="AI 智能药盒 PC 网关",
        version=VERSION,
        lifespan=lifespan,
        description="API 契约见仓库根目录 API_CONTRACT.md（v1）",
    )
    app.state.config = cfg
    app.state.tokenhub = client
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_credentials=False,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    # ---- 统一错误格式 --------------------------------------------------------
    @app.exception_handler(StarletteHTTPException)
    async def http_exception_handler(request, exc: StarletteHTTPException):
        detail: Any = exc.detail
        if exc.status_code == 404 and (not isinstance(detail, str) or detail in ("Not Found", "")):
            detail = "接口不存在"
        elif exc.status_code == 405:
            detail = f"请求方法不允许：{request.method} {request.url.path}"
        elif not isinstance(detail, str) or not detail:
            detail = "请求失败"
        return JSONResponse(
            status_code=exc.status_code,
            content={"ok": False, "error": detail},
            headers=getattr(exc, "headers", None),
        )

    @app.exception_handler(RequestValidationError)
    async def validation_exception_handler(request, exc: RequestValidationError):
        message = "参数不合法"
        try:
            errors = exc.errors()
            if errors:
                first = errors[0]
                loc = ".".join(str(x) for x in first.get("loc", []) if x not in ("body", "query", "path"))
                msg = str(first.get("msg", "参数不合法"))
                message = f"参数校验失败：{loc + ' ' if loc else ''}{msg}"
        except Exception:
            pass
        return JSONResponse(status_code=422, content={"ok": False, "error": message})

    @app.exception_handler(Exception)
    async def unhandled_exception_handler(request, exc: Exception):
        # 不把异常细节/环境变量/key 返回给客户端
        logger.error("未处理异常：%s: %s", type(exc).__name__, client.redact(str(exc))[:300])
        return JSONResponse(status_code=500, content={"ok": False, "error": "服务器内部错误"})

    # ---- 通用小工具（闭包内） -------------------------------------------------
    def device_mode() -> str:
        return "mock" if cfg.mock_device else "device"

    def device_view(state: dict) -> dict:
        return {
            "id": state["device_id"],
            "lid": state["lid"],
            "online": bool(state["online"]),
            "mode": device_mode(),
            "last_seen": state["last_seen"],
        }

    def current_device() -> dict:
        state = db.get_device_state(cfg.db_path, cfg.device_id)
        if state is None:
            state = db.set_device_state(
                cfg.db_path,
                cfg.device_id,
                lid="closed",
                online=cfg.mock_device,
                last_seen=db.now_iso(),
            )
        return device_view(state)

    def resolve_user_id(user_id: Optional[int] = None) -> int:
        """取当前用药人；不传默认 1（v0.1 客户端仍可用）。"""
        uid = DEFAULT_USER_ID if user_id is None else int(user_id)
        if db.get_user(cfg.db_path, uid) is None:
            raise HTTPException(status_code=404, detail="用药人不存在")
        return uid

    def resolve_device_id(raw: Optional[str]) -> str:
        """设备编号：缺省用配置里的 DEVICE_ID；过长直接 400。"""
        target = (raw or "").strip() or cfg.device_id
        if len(target) > DEVICE_ID_MAX_LEN:
            raise HTTPException(status_code=400, detail="device_id 过长")
        return target

    def servo_state_items(device_id: str) -> list[dict]:
        """固定返回 1..3 三仓；没上报过的仓用 closed / 135° / updated_at=null。"""
        stored = db.list_servo_states(cfg.db_path, device_id)
        items: list[dict] = []
        for slot in SERVO_SLOTS:
            row = stored.get(slot)
            if row is None:
                items.append(
                    {
                        "slot": slot,
                        "state": "closed",
                        "angle": SERVO_CLOSE_DEFAULT_ANGLE,
                        "updated_at": None,
                    }
                )
            else:
                items.append(
                    {
                        "slot": slot,
                        "state": row["state"],
                        "angle": int(row["angle"]),
                        "updated_at": row["updated_at"],
                    }
                )
        return items

    def servo_command_view(payload: Any) -> dict:
        """舵机命令 payload 兜底：字段缺失/损坏时按“合盖 0°”下发，避免板子乱转。"""
        data = payload if isinstance(payload, dict) else {}
        slot = data.get("slot")
        if isinstance(slot, bool) or not isinstance(slot, int) or slot not in SERVO_SLOTS:
            slot = SERVO_SLOTS[0]
        action = data.get("action")
        if action not in ("open", "close"):
            action = "close"
        angle = data.get("angle")
        if (
            isinstance(angle, bool)
            or not isinstance(angle, int)
            or not (SERVO_ANGLE_MIN <= angle <= SERVO_ANGLE_MAX)
        ):
            angle = SERVO_OPEN_DEFAULT_ANGLE if action == "open" else SERVO_CLOSE_DEFAULT_ANGLE
        return {"slot": int(slot), "action": action, "angle": int(angle)}

    def resolve_servo_angle(action: str, angle: Optional[int]) -> int:
        """显式 angle 优先；省略时 open=180、close=135。非法角度 400。"""
        if angle is None:
            return SERVO_OPEN_DEFAULT_ANGLE if action == "open" else SERVO_CLOSE_DEFAULT_ANGLE
        if isinstance(angle, bool) or not isinstance(angle, int):
            raise HTTPException(status_code=400, detail="angle 必须是 0~180 的整数")
        if not (SERVO_ANGLE_MIN <= angle <= SERVO_ANGLE_MAX):
            raise HTTPException(
                status_code=400,
                detail=f"angle 必须在 {SERVO_ANGLE_MIN}~{SERVO_ANGLE_MAX} 之间，收到：{angle}",
            )
        return int(angle)

    def resolve_medicine_slot(raw: Any, *, default: Optional[int] = None) -> int:
        """药品仓位必须是 1/2/3；缺省时允许由调用方给默认值。"""
        if raw is None:
            if default is not None:
                return int(default)
            raise HTTPException(status_code=400, detail="slot 只能是 1 / 2 / 3（左 / 中 / 右）")
        if isinstance(raw, bool) or not isinstance(raw, int) or raw not in SERVO_SLOTS:
            raise HTTPException(status_code=400, detail="slot 只能是 1 / 2 / 3（左 / 中 / 右）")
        return int(raw)

    def enqueue_slot_servo(
        slot: int,
        action: str,
        *,
        reason: str,
        medicine_id: Optional[int] = None,
    ) -> Optional[dict]:
        """到点自动开仓 / 按确认按钮自动关仓：入队一条舵机命令。

        与手动 /api/device/servo 不同：这里不再单独入队“某仓已打开”的语音，
        因为调用方本来就要播报「该吃药了…」/「已成功服药…」，两条语音同时下发会
        在板子语音忙时被丢掉。文案已合并进调用方的语音里。
        """
        if isinstance(slot, bool):
            return None
        try:
            slot_no = int(slot)
        except (TypeError, ValueError):
            return None
        act = (action or "").strip().lower() if isinstance(action, str) else ""
        if slot_no not in SERVO_SLOTS or act not in ("open", "close"):
            return None
        angle = SERVO_OPEN_DEFAULT_ANGLE if act == "open" else SERVO_CLOSE_DEFAULT_ANGLE
        command = db.add_command(
            cfg.db_path,
            device_id=cfg.device_id,
            user_id=int(cfg.device_user_id),
            cmd="servo",
            reason=reason,
            medicine_id=medicine_id,
            payload={"slot": slot_no, "action": act, "angle": int(angle)},
        )
        logger.info(
            "自动舵机命令已入队：command_id=%s reason=%s slot=%s action=%s medicine_id=%s",
            command.get("id"), reason, slot_no, act, medicine_id,
        )
        return command

    def slot_display_name(slot: int) -> str:
        """药仓显示名：优先用户自定义（GET/PUT /api/slot_names），否则默认 左仓/中仓/右仓。"""
        try:
            names = db.get_slot_names(cfg.db_path)
        except Exception:
            names = {}
        return str(names.get(int(slot)) or db.DEFAULT_SLOT_NAMES.get(int(slot)) or f"{slot}号仓")

    def slot_name_items() -> list[dict]:
        """当前全局仓位名称（固定 1..3 三项；未设置时回落到默认 左/中/右仓）。"""
        names = db.get_slot_names(cfg.db_path)
        return [
            {"slot": slot, "name": names.get(slot) or db.DEFAULT_SLOT_NAMES[slot]}
            for slot in SERVO_SLOTS
        ]

    def env_thresholds() -> dict:
        return {
            "temp_min_c": float(cfg.env_temp_min_c),
            "temp_max_c": float(cfg.env_temp_max_c),
            "humidity_min_pct": float(cfg.env_humidity_min_pct),
            "humidity_max_pct": float(cfg.env_humidity_max_pct),
        }

    def env_reasons(temp_c: float, humidity_pct: float) -> list[str]:
        """按阈值给出中文原因列表；空列表表示正常。"""
        reasons: list[str] = []
        if temp_c < cfg.env_temp_min_c:
            reasons.append(f"温度偏低：{temp_c:g}℃ < {cfg.env_temp_min_c:g}℃")
        elif temp_c > cfg.env_temp_max_c:
            reasons.append(f"温度偏高：{temp_c:g}℃ > {cfg.env_temp_max_c:g}℃")
        if humidity_pct < cfg.env_humidity_min_pct:
            reasons.append(f"湿度偏低：{humidity_pct:g}% < {cfg.env_humidity_min_pct:g}%")
        elif humidity_pct > cfg.env_humidity_max_pct:
            reasons.append(f"湿度偏高：{humidity_pct:g}% > {cfg.env_humidity_max_pct:g}%")
        return reasons

    def env_latest_view(device_id: str) -> Optional[dict]:
        reading = db.get_latest_environment_reading(cfg.db_path, device_id)
        if reading is None:
            return None
        return {
            "temp_c": reading["temp_c"],
            "humidity_pct": reading["humidity_pct"],
            "created_at": reading["created_at"],
        }

    def queue_environment_alert_voice(temp_c: float, humidity_pct: float) -> None:
        """环境越界时后台生成 PCM 并把播报命令入队（复用 remind 音频通道，板子不必改固件）。"""
        if not cfg.env_voice_alert_enabled:
            return
        text = build_environment_voice_text(
            temp_c,
            humidity_pct,
            temp_min_c=cfg.env_temp_min_c,
            temp_max_c=cfg.env_temp_max_c,
            humidity_min_pct=cfg.env_humidity_min_pct,
            humidity_max_pct=cfg.env_humidity_max_pct,
        )
        if not text:
            return

        def worker() -> None:
            # 板子收到环境响应后会先本地响三声蜂鸣（约 0.7 秒）；稍等再发语音命令，
            # 避免语音助手正处在 kSpeaking 状态时把这条播报丢掉。
            time.sleep(1.2)
            audio_url, error = tts_pcm_cached(text, cfg.tokenhub.tts_voice_id, TTS_PCM_SAMPLE_RATE)
            if not audio_url:
                logger.warning("环境告警语音生成失败：%s", error)
                return
            try:
                command = db.add_command(
                    cfg.db_path,
                    device_id=cfg.device_id,
                    user_id=DEFAULT_USER_ID,
                    cmd="remind",  # 复用已有的音频播报命令（板子当前固件已支持）
                    reason="environment_alert",
                    payload={"audio_url": audio_url, "text": text},
                )
                logger.info("环境告警语音已入队：command_id=%s text=%s", command.get("id"), text)
            except Exception:
                logger.exception("环境告警语音命令入队失败")

        threading.Thread(target=worker, name="env-alert-voice", daemon=True).start()

    def queue_servo_voice(slot: int, action: str) -> None:
        """舵机开/关命令入队后：后台生成“{自定义仓位名}已打开/已关闭”语音并下发 remind。

        仓位名来自 GET/PUT /api/slot_names（未设置时用默认 左仓/中仓/右仓）。
        """
        if not cfg.servo_voice_enabled:
            return
        try:
            slot_names = db.get_slot_names(cfg.db_path)
        except Exception:
            logger.exception("读取仓位名称失败，使用默认名称播报")
            slot_names = None
        text = build_servo_voice_text(slot, action, slot_names)
        if not text:
            return
        threading.Thread(
            target=_enqueue_speech_command,
            kwargs={"text": text, "reason": f"servo_{action}"},
            name="servo-voice",
            daemon=True,
        ).start()

    def queue_box_open_voice() -> None:
        """旧版 /api/device/open（开盖，板子会打开三仓）也播报一句。"""
        if not cfg.servo_voice_enabled:
            return
        threading.Thread(
            target=_enqueue_speech_command,
            kwargs={"text": "药盒盖已打开。", "reason": "box_open"},
            name="box-open-voice",
            daemon=True,
        ).start()

    def user_summary(user_id: int, days: int = 7) -> dict:
        """确定性统计；不调用 LLM、不做诊断。"""
        bounded = max(1, min(int(days), 90))
        today = datetime.now().astimezone().date()
        since = today - timedelta(days=bounded - 1)
        events = db.list_events_since(cfg.db_path, since.isoformat(), user_id=user_id)
        totals = {key: 0 for key in db.EVENT_TYPES}
        daily = {
            (since + timedelta(days=offset)).isoformat(): {key: 0 for key in db.EVENT_TYPES}
            for offset in range(bounded)
        }
        by_med: dict[int, dict] = {}
        for event in events:
            etype = event.get("type")
            if etype not in totals:
                continue
            day = str(event.get("created_at") or "")[:10]
            if day not in daily:
                continue
            totals[etype] += 1
            daily[day][etype] += 1
            mid = event.get("medicine_id")
            if mid is not None:
                entry = by_med.setdefault(
                    int(mid),
                    {
                        "medicine_id": int(mid),
                        "name": event.get("medicine_name") or "",
                        "taken": 0,
                        "missed": 0,
                        "reminder": 0,
                        "opened": 0,
                    },
                )
                if not entry["name"] and event.get("medicine_name"):
                    entry["name"] = event["medicine_name"]
                entry[etype] += 1
        recorded = totals["taken"] + totals["missed"]
        rate = round(totals["taken"] / recorded, 4) if recorded else None
        user = db.get_user(cfg.db_path, user_id) or {}
        text = (
            f"近 {bounded} 天（{since.isoformat()} 至 {today.isoformat()}）共记录："
            f"已服用 {totals['taken']} 次、漏服 {totals['missed']} 次、"
            f"提醒 {totals['reminder']} 次、开盖 {totals['opened']} 次。"
        )
        if recorded:
            text += f"在已标记的已服用/漏服记录中，已服用占 {round(rate * 100, 1)}%。"
        else:
            text += "目前还没有已服用/漏服记录，暂时无法计算占比。"
        text += "以上只根据现有记录汇总，不代表医学诊断或用药建议；如有不适或用药疑问，请咨询医生或药师。"
        return {
            "ok": True,
            "user": user,
            "days": bounded,
            "since": since.isoformat(),
            "until": today.isoformat(),
            "totals": totals,
            "recorded_count": recorded,
            "taken_rate": rate,
            "by_medicine": sorted(by_med.values(), key=lambda item: (-item["taken"], item["name"])),
            "daily": [
                {"date": day, **daily[day]}
                for day in sorted(daily)
            ],
            "text": text,
            "disclaimer": "仅根据已记录的用药事件汇总，不是医疗诊断、处方或用药建议；数据可能因漏记/误记不完整。",
        }

    def save_upload_for_debug(kind: str, ext: str, data: bytes) -> None:
        """仅 SAVE_UPLOADS=1 时保存上传原件（调试）；绝不写日志。"""
        if not cfg.save_uploads:
            return
        try:
            cfg.uploads_dir.mkdir(parents=True, exist_ok=True)
            stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
            name = f"{kind}_{stamp}_{uuid.uuid4().hex[:8]}.{ext}"
            (cfg.uploads_dir / name).write_bytes(data)
        except OSError:
            logger.warning("保存调试上传文件失败（已忽略）")

    def upload_ext(file: UploadFile) -> str:
        name = file.filename or ""
        ext = os.path.splitext(name)[1].lower().lstrip(".")
        return ext if re.match(r"^[a-z0-9]{1,8}$", ext) else ""

    def read_upload(file: UploadFile, max_bytes: int) -> bytes:
        try:
            data = file.file.read(max_bytes + 1)
        except OSError:
            raise HTTPException(status_code=400, detail="上传文件读取失败，请重试")
        finally:
            with suppress(Exception):
                file.file.close()
        return data or b""

    def store_tts_audio(audio: bytes) -> str:
        """保存合成音频到 data/audio/tts_<id>.mp3，返回相对 URL。"""
        filename = f"tts_{datetime.now().strftime('%Y%m%d%H%M%S')}_{uuid.uuid4().hex[:8]}.mp3"
        try:
            cfg.audio_dir.mkdir(parents=True, exist_ok=True)
            (cfg.audio_dir / filename).write_bytes(audio)
        except OSError:
            logger.error("TTS 音频写入失败（%d 字节）", len(audio))
            raise HTTPException(status_code=500, detail="TTS 音频保存失败，请检查磁盘空间/权限")
        return f"/api/audio/{filename}"

    def store_tts_pcm(audio: bytes) -> str:
        """保存 PCM 音频到 data/audio/tts_<id>.pcm，返回相对 URL。"""
        filename = f"tts_{datetime.now().strftime('%Y%m%d%H%M%S')}_{uuid.uuid4().hex[:8]}.pcm"
        try:
            cfg.audio_dir.mkdir(parents=True, exist_ok=True)
            (cfg.audio_dir / filename).write_bytes(audio)
        except OSError:
            logger.error("TTS PCM 写入失败（%d 字节）", len(audio))
            raise HTTPException(status_code=500, detail="TTS 音频保存失败，请检查磁盘空间/权限")
        return f"/api/audio/{filename}"

    def tts_pcm_cached(text: str, voice_id: Optional[int], sample_rate: int) -> tuple[Optional[str], Optional[str]]:
        """按 (voice_id, 采样率, 文本) 缓存 TTS PCM；命中就直接复用，不再调用云端 TTS。

        返回 (audio_url, error)，成功时 error 为 None。缓存文件名保持 tts_*.pcm，可被 /api/audio 直接服务。
        """
        digest = hashlib.sha256(f"{voice_id}|{sample_rate}|{text}".encode("utf-8")).hexdigest()[:24]
        filename = f"tts_cache_{digest}.pcm"
        path = cfg.audio_dir / filename
        try:
            if path.is_file() and path.stat().st_size > 0:
                return f"/api/audio/{filename}", None
        except OSError:
            pass
        result = client.tts_pcm(text, voice_id, sample_rate)
        if not result.get("ok") or not result.get("audio"):
            return None, "TTS 调用失败：" + str(result.get("error") or "未返回音频")
        audio = result["audio"]
        tmp_path = path.with_name(path.name + f".{uuid.uuid4().hex[:8]}.tmp")
        try:
            cfg.audio_dir.mkdir(parents=True, exist_ok=True)
            tmp_path.write_bytes(audio)
            os.replace(tmp_path, path)
        except OSError:
            with suppress(OSError):
                tmp_path.unlink(missing_ok=True)
            logger.error("TTS PCM 缓存写入失败（%d 字节）", len(audio))
            return None, "TTS 音频保存失败：请检查磁盘空间/权限"
        return f"/api/audio/{filename}", None

    def read_asr_upload(file: UploadFile) -> tuple[bytes, str]:
        """ASR 入参校验（格式 / 非空 / 3MB）；/api/asr 与 /api/device/voice_ask 共用。"""
        ext = upload_ext(file)
        if ext not in ASR_EXTENSIONS:
            ext = ASR_EXT_BY_MIME.get((file.content_type or "").lower(), "")
        if ext not in ASR_EXTENSIONS:
            with suppress(Exception):
                file.file.close()
            raise HTTPException(status_code=400, detail="仅支持 wav / mp3 / m4a / aac / ogg 音频")
        data = read_upload(file, ASR_MAX_BYTES)
        if not data:
            raise HTTPException(status_code=400, detail="上传的音频为空")
        if len(data) > ASR_MAX_BYTES:
            raise HTTPException(status_code=413, detail="音频超过 3MB 限制")
        return data, ext

    def synthesize(text: str, voice_id: Optional[int] = None) -> str:
        """调 TTS 并落盘；失败抛 502（message 里不含 key）。返回本地 audio_url。"""
        result = client.tts(text, voice_id)
        if not result.get("ok") or not result.get("audio"):
            raise HTTPException(status_code=502, detail="TTS 调用失败：" + str(result.get("error") or "未返回音频"))
        return store_tts_audio(result["audio"])

    def board_png() -> bytes:
        """从板子取一帧 RGB565 并转 PNG；任何失败都转成 502（细节只写日志）。"""
        url = board_frame_url(cfg.board_url)
        try:
            resp = httpx.get(
                url,
                timeout=BOARD_FETCH_TIMEOUT_SECONDS,
                follow_redirects=False,
                trust_env=False,  # 板子在局域网里，直连不走系统代理
            )
        except (httpx.HTTPError, httpx.InvalidURL):
            logger.warning("读取板子画面失败：板子未响应或网络不通（url=%s）", url)
            raise HTTPException(status_code=502, detail="读取板子画面失败：板子未响应或网络不通")
        if resp.status_code != 200:
            logger.warning("读取板子画面失败：板子返回 HTTP %s（url=%s）", resp.status_code, url)
            raise HTTPException(status_code=502, detail=f"读取板子画面失败：板子返回 HTTP {resp.status_code}")
        raw = resp.content
        if len(raw) != FRAME_RGB565_BYTES:
            logger.warning("板子画面长度异常：期望 %d 字节，收到 %d 字节", FRAME_RGB565_BYTES, len(raw))
            raise HTTPException(
                status_code=502,
                detail=f"读取板子画面失败：帧长度应为 {FRAME_RGB565_BYTES} 字节，实际收到 {len(raw)} 字节",
            )
        try:
            return rgb565be_to_png(raw, flip_horizontal=True, rotate=cfg.board_rotate)
        except ValueError as exc:
            logger.warning("板子画面转换 PNG 失败：%s", exc)
            raise HTTPException(status_code=502, detail="读取板子画面失败：RGB565 帧无法转换为图片")

    # ---- 确认服药时的板载摄像头抓帧（按下按钮前后几帧，存 data/confirm_snapshots）----
    def _confirm_snapshots_root() -> Path:
        # 与 uploads_dir 同级的 data/confirm_snapshots（测试里 uploads_dir 已隔离到 tmp）。
        return (cfg.uploads_dir.parent / "confirm_snapshots").resolve()

    def _event_snapshot_items(event_id: int) -> list[dict]:
        """某条事件对应的按钮抓拍（按 offset_ms 升序）；没有就返回 []。"""
        meta_path = _confirm_snapshots_root() / f"event_{int(event_id)}" / "meta.json"
        if not meta_path.is_file():
            return []
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return []
        frames: list[dict] = []
        for frame in meta.get("frames", []) or []:
            if frame.get("ok") and frame.get("file"):
                frames.append(
                    {
                        "url": f"/api/confirm_snapshots/{int(event_id)}/{frame['file']}",
                        "offset_ms": frame.get("offset_ms"),
                    }
                )
        return frames

    def _attach_event_snapshots(items: list[dict]) -> list[dict]:
        """给 events 列表里的 taken 事件挂上 snapshots 数组（其它类型为空数组）。"""
        for item in items:
            if item.get("type") == "taken":
                item["snapshots"] = _event_snapshot_items(int(item.get("id") or 0))
            else:
                item["snapshots"] = []
        return items

    def _start_confirm_snapshots(event_id: int, medicine_name: str = "") -> None:
        """后台线程抓帧：按下确认按钮后 0ms / +0.5s / +1.0s 各取一帧 PNG 存盘（不阻塞确认接口）。"""
        if not cfg.confirm_snapshot_enabled:
            return

        def worker() -> None:
            out_dir = _confirm_snapshots_root() / f"event_{event_id}"
            frames: list[dict] = []
            t0 = time.monotonic()
            for idx, offset_ms in enumerate((0, 500, 1000)):
                delay = t0 + offset_ms / 1000.0 - time.monotonic()
                if delay > 0:
                    time.sleep(delay)
                fname = f"frame_{idx}_{offset_ms:04d}ms.png"
                try:
                    png = board_png()
                    out_dir.mkdir(parents=True, exist_ok=True)
                    (out_dir / fname).write_bytes(png)
                    frames.append({"file": fname, "offset_ms": offset_ms, "ok": True})
                except Exception as exc:  # HTTPException 的 detail 在 str 里；只记简短信息
                    detail = getattr(exc, "detail", None) or str(exc)
                    logger.warning("确认按钮抓帧失败：event=%s offset_ms=%s %s", event_id, offset_ms, str(detail)[:120])
                    frames.append({"offset_ms": offset_ms, "ok": False, "error": str(detail)[:120]})
                    break  # 板子不可达就不继续，避免刷 3 次错误
            meta = {
                "event_id": event_id,
                "medicine_name": medicine_name,
                "captured_at": datetime.now().astimezone().isoformat(timespec="seconds"),
                "offsets_ms": [0, 500, 1000],
                "frames": frames,
            }
            try:
                out_dir.mkdir(parents=True, exist_ok=True)
                (out_dir / "meta.json").write_text(json.dumps(meta, ensure_ascii=False, indent=2), encoding="utf-8")
            except OSError:
                logger.warning("确认按钮抓帧 meta 写入失败：event=%s", event_id)

        threading.Thread(target=worker, name=f"confirm-snap-{event_id}", daemon=True).start()

    def _enqueue_speech_command(text: str, *, reason: str, medicine_id: Optional[int] = None) -> None:
        """生成/复用 PCM 语音并把「让板子喇叭播报」入队（可在后台线程调用）。"""
        try:
            audio_url, pcm_error = tts_pcm_cached(text, cfg.tokenhub.tts_voice_id, TTS_PCM_SAMPLE_RATE)
            if not audio_url:
                logger.warning("语音命令 PCM 生成失败：reason=%s err=%s", reason, pcm_error)
                return
            command = db.add_command(
                cfg.db_path,
                device_id=cfg.device_id,
                user_id=int(cfg.device_user_id),
                cmd="remind",
                reason=reason,
                medicine_id=medicine_id,
                payload={"audio_url": audio_url, "text": text},
            )
            logger.info("语音命令已入队：command_id=%s reason=%s text=%s", command.get("id"), reason, text[:40])
        except Exception:
            logger.exception("语音命令入队失败：reason=%s", reason)

    def _start_taken_speech(
        medicine_name: str,
        medicine_id: Optional[int],
        slots: Optional[list[int]] = None,
    ) -> None:
        name = (medicine_name or "").strip().rstrip("。；;，,. ")
        text = f"已成功服药，{name}。" if name else "已成功服药。"
        if slots and cfg.servo_auto_enabled:
            names: list[str] = []
            for slot in slots:
                label = slot_display_name(int(slot))
                if label not in names:
                    names.append(label)
            text += f"{'、'.join(names)}已关闭。"
        threading.Thread(
            target=_enqueue_speech_command,
            kwargs={"text": text, "reason": "taken_confirmed", "medicine_id": medicine_id},
            name="taken-speech",
            daemon=True,
        ).start()

    @app.get("/api/confirm_snapshots/latest")
    def confirm_snapshots_latest():
        """最近几次按下确认按钮时抓到的摄像头帧列表（含文件 URL 与每帧 offset）。"""
        root = _confirm_snapshots_root()
        items: list[dict] = []
        if root.is_dir():
            dirs = sorted((p for p in root.glob("event_*") if p.is_dir()), key=lambda p: p.stat().st_mtime, reverse=True)[:5]
            for d in dirs:
                meta_path = d / "meta.json"
                if not meta_path.is_file():
                    continue
                try:
                    meta = json.loads(meta_path.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    continue
                for frame in meta.get("frames", []):
                    if frame.get("ok") and frame.get("file"):
                        frame["url"] = f"/api/confirm_snapshots/{meta.get('event_id')}/{frame['file']}"
                items.append(meta)
        return {"ok": True, "items": items}

    @app.get("/api/confirm_snapshots/{event_id}/{filename}")
    def confirm_snapshot_file(event_id: int, filename: str):
        if not re.match(r"^(frame_[0-9]+_[0-9]+ms\.png|meta\.json)$", filename):
            raise HTTPException(status_code=404, detail="抓拍文件不存在")
        root = _confirm_snapshots_root()
        path = (root / f"event_{event_id}" / filename).resolve()
        try:
            path.relative_to(root)
        except ValueError:
            raise HTTPException(status_code=404, detail="抓拍文件不存在")
        if not path.is_file():
            raise HTTPException(status_code=404, detail="抓拍文件不存在")
        if filename.endswith(".json"):
            return JSONResponse(content=json.loads(path.read_text(encoding="utf-8")))
        return FileResponse(path, media_type="image/png")

    # ---- 1. 健康检查 ---------------------------------------------------------
    @app.get("/api/health")
    def health():
        return {
            "ok": True,
            "version": VERSION,
            "mock_device": bool(cfg.mock_device),
            "tokenhub_mock": bool(cfg.tokenhub_mock),
        }

    # ---- 1b. 用药人（家庭档案） ------------------------------------------------
    @app.get("/api/users")
    def list_users():
        return {
            "ok": True,
            "items": db.list_users(cfg.db_path),
            "default_user_id": DEFAULT_USER_ID,
        }

    @app.post("/api/users", status_code=201)
    def create_user(payload: UserIn):
        name = (payload.name or "").strip()
        relation = (payload.relation or "").strip()
        if not name:
            raise HTTPException(status_code=400, detail="用药人姓名 name 不能为空")
        if len(name) > 50:
            raise HTTPException(status_code=400, detail="用药人姓名过长（最多 50 字）")
        if len(relation) > 50:
            raise HTTPException(status_code=400, detail="关系过长（最多 50 字）")
        item = db.add_user(cfg.db_path, name=name, relation=relation)
        return {"ok": True, "item": item}

    @app.patch("/api/users/{user_id}")
    def update_user(user_id: int, payload: UserPatch):
        if db.get_user(cfg.db_path, user_id) is None:
            raise HTTPException(status_code=404, detail="用药人不存在")
        fields: dict[str, Any] = {}
        if payload.name is not None:
            name = payload.name.strip()
            if not name:
                raise HTTPException(status_code=400, detail="用药人姓名 name 不能为空")
            if len(name) > 50:
                raise HTTPException(status_code=400, detail="用药人姓名过长（最多 50 字）")
            fields["name"] = name
        if payload.relation is not None:
            relation = payload.relation.strip()
            if len(relation) > 50:
                raise HTTPException(status_code=400, detail="关系过长（最多 50 字）")
            fields["relation"] = relation
        item = db.update_user(cfg.db_path, user_id, **fields)
        if item is None:
            raise HTTPException(status_code=404, detail="用药人不存在")
        return {"ok": True, "item": item}

    # ---- 2. 药品与计划 -------------------------------------------------------
    @app.get("/api/medicines")
    def list_medicines(user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        return {"ok": True, "items": db.list_medicines(cfg.db_path, uid)}

    @app.get("/api/medicines/deleted")
    def list_deleted_medicines(user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        return {"ok": True, "items": db.list_deleted_medicines(cfg.db_path, uid)}

    @app.post("/api/medicines", status_code=201)
    def create_medicine(payload: MedicineIn):
        uid = resolve_user_id(payload.user_id)
        slot = resolve_medicine_slot(payload.slot, default=1)
        name = (payload.name or "").strip()
        if not name:
            raise HTTPException(status_code=400, detail="药品名称 name 不能为空")
        if len(name) > 200:
            raise HTTPException(status_code=400, detail="药品名称过长（最多 200 字）")
        times = validate_times(payload.times)
        item = db.add_medicine(
            cfg.db_path,
            user_id=uid,
            name=name,
            spec=(payload.spec or "").strip(),
            usage=(payload.usage or "").strip(),
            times=times,
            active=bool(payload.active),
            slot=slot,
        )
        return {"ok": True, "item": item}

    @app.patch("/api/medicines/{medicine_id}")
    def update_medicine(medicine_id: int, payload: MedicinePatch):
        uid = resolve_user_id(payload.user_id)
        existing = db.get_medicine(cfg.db_path, medicine_id, user_id=uid)
        if existing is None:
            raise HTTPException(status_code=404, detail="药品不存在")
        fields: dict[str, Any] = {}
        if payload.name is not None:
            name = payload.name.strip()
            if not name:
                raise HTTPException(status_code=400, detail="药品名称 name 不能为空")
            if len(name) > 200:
                raise HTTPException(status_code=400, detail="药品名称过长（最多 200 字）")
            fields["name"] = name
        if payload.spec is not None:
            fields["spec"] = payload.spec.strip()
        if payload.usage is not None:
            fields["usage"] = payload.usage.strip()
        if payload.times is not None:
            fields["times"] = validate_times(payload.times)
        if payload.slot is not None:
            fields["slot"] = resolve_medicine_slot(payload.slot)
        if payload.active is not None:
            fields["active"] = bool(payload.active)
        if not fields:
            return {"ok": True, "item": existing}
        item = db.update_medicine(cfg.db_path, medicine_id, **fields)
        if item is None:
            raise HTTPException(status_code=404, detail="药品不存在")
        return {"ok": True, "item": item}

    @app.delete("/api/medicines/{medicine_id}")
    def remove_medicine(medicine_id: int, user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        deleted = db.delete_medicine(cfg.db_path, medicine_id, user_id=uid)
        if not deleted:
            raise HTTPException(status_code=404, detail="药品不存在")
        return {"ok": True, "deleted": deleted}

    @app.post("/api/medicines/{medicine_id}/restore")
    def restore_medicine(medicine_id: int, user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        item = db.restore_medicine(cfg.db_path, medicine_id, user_id=uid)
        if item is None:
            raise HTTPException(status_code=404, detail="回收站中没有这个药品")
        return {"ok": True, "item": item}

    @app.get("/api/slot_names")
    def get_slot_names_route():
        """全局仓位名称（三仓共用同一套名字；App 首页可编辑）。"""
        return {"ok": True, "items": slot_name_items()}

    @app.put("/api/slot_names")
    def update_slot_names_route(payload: SlotNamesIn):
        """整体保存 1/2/3 三个仓位的名称；开仓播报会使用这里的名称。"""
        items = payload.items or []
        mapping: dict[int, str] = {}
        for item in items:
            slot = resolve_medicine_slot(item.slot)
            if slot in mapping:
                raise HTTPException(status_code=400, detail=f"slot 重复：{slot}")
            name = (item.name or "").strip()
            if not name:
                raise HTTPException(status_code=400, detail=f"仓位 {slot} 的名称不能为空")
            if len(name) > db.SLOT_NAME_MAX_CHARS:
                raise HTTPException(
                    status_code=400,
                    detail=f"仓位名称过长（最多 {db.SLOT_NAME_MAX_CHARS} 字）",
                )
            mapping[slot] = name
        if set(mapping) != set(SERVO_SLOTS):
            raise HTTPException(status_code=400, detail="需要同时提供 1 / 2 / 3 三个仓位的名称")
        names = db.set_slot_names(cfg.db_path, mapping)
        return {
            "ok": True,
            "items": [
                {"slot": slot, "name": names.get(slot) or db.DEFAULT_SLOT_NAMES[slot]}
                for slot in SERVO_SLOTS
            ],
        }

    @app.get("/api/dashboard")
    def dashboard(user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        medicines = db.list_medicines(cfg.db_path, uid)
        today = datetime.now().astimezone().date().isoformat()
        env_latest = env_latest_view(cfg.device_id)
        env_reasons_now = (
            env_reasons(env_latest["temp_c"], env_latest["humidity_pct"]) if env_latest is not None else []
        )
        return {
            "ok": True,
            "device": current_device(),
            "medicines_count": len(medicines),
            "next": compute_next_dose(medicines),
            "today_events": _attach_event_snapshots(db.list_today_events(cfg.db_path, today, user_id=uid)),
            "due_reminders": db.list_due_reminders(cfg.db_path, today, user_id=uid),
            "last_face_checkin": db.get_last_face_checkin(cfg.db_path, cfg.device_id),
            "face_checkins": db.list_face_checkins(cfg.db_path, limit=5, device_id=cfg.device_id),
            # 三仓舵机状态（固定 1..3）；旧键一个都不删
            "servo_states": servo_state_items(cfg.device_id),
            # 仓位名称（App 首页展示/命名；旧客户端忽略即可）
            "slot_names": slot_name_items(),
            # 漏服宽限期（秒）：App v1.4.3 用它安排“到点后宽限期仍未确认”的系统自查提醒；
            # 必须与网关 scheduler 的 missed_grace_seconds 一致，旧客户端忽略即可。
            "missed_grace_seconds": int(round(cfg.missed_grace_seconds)),
            # 设备还没上报过环境数据时 environment 为 null，避免页面显示假的温湿度；
            # 有数据时同时给扁平字段（web/app.js 读这个）和 latest/thresholds（接口调用方读这个）
            "environment": (
                None
                if env_latest is None
                else {
                    "temp_c": env_latest["temp_c"],
                    "humidity_pct": env_latest["humidity_pct"],
                    "updated_at": env_latest["created_at"],
                    "alert": bool(env_reasons_now),
                    "reasons": env_reasons_now,
                    "latest": env_latest,
                    "thresholds": env_thresholds(),
                }
            ),
            "environment_alerts": db.list_environment_alerts(
                cfg.db_path, limit=ENV_ALERTS_DASHBOARD_LIMIT, device_id=cfg.device_id
            ),
        }

    # ---- 3. 视觉识药 ---------------------------------------------------------
    @app.post("/api/vision")
    def vision(file: UploadFile = File(...)):
        ext = upload_ext(file)
        mime = VISION_MIME_BY_EXT.get(ext)
        if mime is None:
            # 少数客户端上传 blob 不带扩展名：退回 content-type 判断
            ext = VISION_EXT_BY_MIME.get((file.content_type or "").lower(), "")
            mime = VISION_MIME_BY_EXT.get(ext)
        if not mime:
            with suppress(Exception):
                file.file.close()
            raise HTTPException(status_code=400, detail="仅支持 jpg / png / webp 图片")
        data = read_upload(file, VISION_MAX_BYTES)
        if not data:
            raise HTTPException(status_code=400, detail="上传的图片为空")
        if len(data) > VISION_MAX_BYTES:
            raise HTTPException(status_code=413, detail="图片超过 8MB 限制")
        save_upload_for_debug("vision", ext, data)

        result = client.vision(data, mime)
        if not result.get("ok"):
            # 按契约通用约定：ok=false 一律用 4xx/5xx；解析失败时把模型 raw 原文一并带回，便于前端人工核对
            return JSONResponse(
                status_code=502,
                content={
                    "ok": False,
                    "error": result.get("error") or "识药失败",
                    "raw": result.get("raw", ""),
                },
            )
        return {
            "ok": True,
            "medicine": result["medicine"],
            "raw": result.get("raw", ""),
            "need_confirm": True,
        }

    # ---- 4. TTS 与音频 --------------------------------------------------------
    @app.post("/api/tts")
    def text_to_speech(payload: TtsIn):
        text = normalize_tts_text(payload.text)
        if not text:
            raise HTTPException(status_code=400, detail="文本 text 不能为空")
        voice_id = payload.voice_id if payload.voice_id is not None else cfg.tokenhub.tts_voice_id
        if voice_id is None or int(voice_id) <= 0:
            voice_id = cfg.tokenhub.tts_voice_id
        audio_url = synthesize(text, int(voice_id))
        return {"ok": True, "text": text, "audio_url": audio_url}

    @app.get("/api/audio/{filename}")
    def get_audio(filename: str):
        # 防路径穿越：只允许 basename、固定字符集、必须落在 data/audio 内
        if os.path.basename(filename) != filename or "/" in filename or "\\" in filename or ".." in filename:
            raise HTTPException(status_code=400, detail="非法音频文件名")
        if not AUDIO_NAME_RE.match(filename):
            raise HTTPException(status_code=400, detail="非法音频文件名")
        audio_root = cfg.audio_dir.resolve()
        path = (audio_root / filename).resolve()
        try:
            path.relative_to(audio_root)
        except ValueError:
            raise HTTPException(status_code=400, detail="非法音频文件名")
        if not path.is_file():
            raise HTTPException(status_code=404, detail="音频不存在")
        ext = os.path.splitext(filename)[1].lower().lstrip(".")
        # .pcm 是裸 16-bit 单声道数据（s16le），用 audio/L16；客户端按扩展名解析采样率
        media_type = AUDIO_MEDIA_TYPES.get(ext, "audio/mpeg")
        return FileResponse(path, media_type=media_type)

    # ---- 5. ASR --------------------------------------------------------------
    @app.post("/api/asr")
    def speech_to_text(file: UploadFile = File(...)):
        data, ext = read_asr_upload(file)
        save_upload_for_debug("asr", ext, data)

        result = client.asr(data, ext)
        if not result.get("ok"):
            raise HTTPException(status_code=502, detail="ASR 调用失败：" + str(result.get("error") or "未知错误"))
        return {"ok": True, "text": result.get("text", "")}

    # ---- 5b. 语音入口（板子按一下说一句话：ASR → chat → PCM TTS） -----------------
    @app.post("/api/device/voice_ask")
    def device_voice_ask(file: UploadFile = File(...), user_id: Optional[str] = Form(default=None)):
        """板子发 WAV → 识别 → 对话 → 合成 PCM，返回可直接下载播放的 .pcm 地址。

        失败沿用现有约定：502 + {"ok": false, "error": ..., "raw": ""}（raw 便于人工核对）。
        user_id 为可选 multipart 文本字段，省略即 1；当前仅支持单用户 user_id=1。
        """
        if user_id is None:
            uid = DEFAULT_USER_ID
        else:
            try:
                uid = int(str(user_id).strip())
            except ValueError:
                uid = -1
            if uid != DEFAULT_USER_ID:
                raise HTTPException(status_code=400, detail="当前仅支持单用户 user_id=1，多用户映射待实现")

        data, ext = read_asr_upload(file)
        save_upload_for_debug("voice_ask", ext, data)

        def voice_error(status_code: int, message: str) -> JSONResponse:
            return JSONResponse(status_code=status_code, content={"ok": False, "error": message, "raw": ""})

        asr_result = client.asr(data, ext)
        if not asr_result.get("ok"):
            return voice_error(502, "ASR 调用失败：" + str(asr_result.get("error") or "未知错误"))
        text = str(asr_result.get("text") or "").strip()
        if not text:
            return voice_error(400, "没有识别到语音内容，请靠近麦克风再说一次")
        if len(text) > 2000:
            return voice_error(400, "识别文本过长（最多 2000 字）")

        # 常用话术快路：命中固定回复时跳过云端 chat（约省 3–4 秒）；未命中照常走 LLM。
        reply = voice_fastpath.reply_for(text)
        fast_path_hit = reply is not None
        if reply is None:
            chat_result = client.chat(text)
            if not chat_result.get("ok"):
                return voice_error(502, "对话调用失败：" + str(chat_result.get("error") or "未知错误"))
            reply = str(chat_result.get("reply") or "")

        # 上板播放的文本同样规整/截断到 100 字，避免一次合成过长卡住板子
        speak_text = normalize_tts_text(reply) or "抱歉，我没有听清，请再说一次。"
        # TTS PCM 缓存：同(voice_id,采样率,文本)直接复用；配合快路/固定回复可省掉云端 TTS。
        audio_url, tts_error = tts_pcm_cached(speak_text, cfg.tokenhub.tts_voice_id, TTS_PCM_SAMPLE_RATE)
        if audio_url is None:
            return voice_error(502, tts_error or "TTS 调用失败：未返回音频")
        if fast_path_hit:
            logger.info("voice_ask 常用话术快路命中（跳过 chat）")

        # 与 POST /api/chat 一致：一问一答各存一条聊天记录（只在整条链路成功时保存）
        db.add_chat_message(cfg.db_path, user_id=uid, role="user", content=text, source="voice")
        db.add_chat_message(cfg.db_path, user_id=uid, role="assistant", content=reply, source="voice")
        return {
            "ok": True,
            "user_id": uid,
            "text": text,
            "reply": reply,
            "audio_url": audio_url,
            "sample_rate": TTS_PCM_SAMPLE_RATE,
            "channels": TTS_PCM_CHANNELS,
            "sample_format": TTS_PCM_SAMPLE_FORMAT,
        }

    # ---- 6. 对话（P1） --------------------------------------------------------
    @app.get("/api/chat/messages")
    def get_chat_messages(
        user_id: Optional[int] = Query(default=None),
        limit: int = Query(default=100),
    ):
        uid = resolve_user_id(user_id)
        bounded = max(1, min(int(limit), 500))
        return {"ok": True, "items": db.list_chat_messages(cfg.db_path, user_id=uid, limit=bounded)}

    @app.post("/api/chat")
    def chat(payload: ChatIn):
        uid = resolve_user_id(payload.user_id)
        message = (payload.message or "").strip()
        if not message:
            raise HTTPException(status_code=400, detail="消息 message 不能为空")
        if len(message) > 2000:
            raise HTTPException(status_code=400, detail="消息过长（最多 2000 字）")
        result = client.chat(message)
        if not result.get("ok"):
            raise HTTPException(status_code=502, detail="对话调用失败：" + str(result.get("error") or "未知错误"))
        reply = str(result.get("reply", ""))
        user_message = db.add_chat_message(cfg.db_path, user_id=uid, role="user", content=message, source="text")
        assistant_message = db.add_chat_message(cfg.db_path, user_id=uid, role="assistant", content=reply, source="text")
        return {
            "ok": True,
            "reply": reply,
            "user_message_id": user_message["id"],
            "assistant_message_id": assistant_message["id"],
        }

    @app.delete("/api/chat/messages")
    def clear_chat_messages(user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        cleared = db.clear_chat_messages(cfg.db_path, user_id=uid)
        return {"ok": True, "cleared": cleared}

    # ---- 7. 设备 --------------------------------------------------------------
    @app.post("/api/device/open")
    def device_open(payload: Optional[OpenIn] = None):
        payload = payload or OpenIn()
        uid = resolve_user_id(payload.user_id)
        reason = (payload.reason or "manual").strip()[:64] or "manual"
        command = db.add_command(
            cfg.db_path,
            device_id=cfg.device_id,
            user_id=uid,
            cmd="open",
            reason=reason,
            medicine_id=payload.medicine_id,
        )
        queue_box_open_voice()
        return {"ok": True, "command_id": command["id"]}

    @app.get("/api/device/command")
    def device_command(device_id: Optional[str] = Query(default=None)):
        target = (device_id or "").strip() or cfg.device_id
        if len(target) > 64:
            raise HTTPException(status_code=400, detail="device_id 过长")
        command = db.claim_next_command(cfg.db_path, target)
        if command is None:
            return {"cmd": "none", "id": None}
        if command.get("cmd") == "servo":
            # 舵机命令额外带 slot/action/angle；旧 open 的响应保持严格不变
            return {"cmd": "servo", "id": command["id"], **servo_command_view(command.get("payload"))}
        if command.get("cmd") == "remind":
            # 到点提醒语音：板子据 audio_url 下载 PCM 并用喇叭播报（不含正文，保证响应够短）
            payload = command.get("payload") if isinstance(command.get("payload"), dict) else {}
            return {
                "cmd": "remind",
                "id": command["id"],
                "reminder_id": payload.get("reminder_id"),
                "audio_url": str(payload.get("audio_url") or ""),
            }
        return {"cmd": command["cmd"], "id": command["id"]}

    @app.post("/api/device/servo")
    def device_servo(payload: ServoIn):
        """三仓舵机命令入队；只排队，不直接控制硬件（由板子轮询领取）。"""
        if isinstance(payload.slot, bool) or payload.slot not in SERVO_SLOTS:
            raise HTTPException(status_code=400, detail="slot 只能是 1 / 2 / 3（左 / 中 / 右）")
        action = (payload.action or "").strip().lower()
        if action not in ("open", "close"):
            raise HTTPException(status_code=400, detail="action 只能是 open 或 close")
        angle = resolve_servo_angle(action, payload.angle)
        command = db.add_command(
            cfg.db_path,
            device_id=cfg.device_id,
            user_id=DEFAULT_USER_ID,
            cmd="servo",
            reason=f"servo:{payload.slot}:{action}",
            payload={"slot": int(payload.slot), "action": action, "angle": int(angle)},
        )
        queue_servo_voice(int(payload.slot), action)
        return {"ok": True, "command_id": command["id"]}

    @app.post("/api/device/servo_state")
    def device_servo_state(payload: ServoStateIn):
        """设备上报舵机状态；可只报其中几个仓（未上报的仓保持不变）。"""
        device_id = resolve_device_id(payload.device_id)
        states = payload.states or []
        if not states:
            raise HTTPException(status_code=400, detail="states 不能为空")
        seen: set[int] = set()
        rows: list[tuple[int, str, int]] = []
        for item in states:
            slot = item.slot
            if isinstance(slot, bool) or slot not in SERVO_SLOTS:
                raise HTTPException(status_code=400, detail=f"slot 只能是 1 / 2 / 3，收到：{slot}")
            if slot in seen:
                raise HTTPException(status_code=400, detail=f"slot 重复：{slot}")
            seen.add(slot)
            state = (item.state or "").strip().lower()
            if state not in ("open", "closed"):
                raise HTTPException(status_code=400, detail="state 只能是 open 或 closed")
            if item.angle is None:
                angle = SERVO_OPEN_DEFAULT_ANGLE if state == "open" else SERVO_CLOSE_DEFAULT_ANGLE
            elif (
                isinstance(item.angle, bool)
                or not isinstance(item.angle, int)
                or not (SERVO_ANGLE_MIN <= item.angle <= SERVO_ANGLE_MAX)
            ):
                raise HTTPException(
                    status_code=400,
                    detail=f"angle 必须在 {SERVO_ANGLE_MIN}~{SERVO_ANGLE_MAX} 之间，收到：{item.angle}",
                )
            else:
                angle = int(item.angle)
            rows.append((int(slot), state, angle))
        for slot, state, angle in rows:
            db.upsert_servo_state(cfg.db_path, device_id=device_id, slot=slot, state=state, angle=angle)
        return {"ok": True}

    @app.get("/api/device/servo_state")
    def device_servo_state_get(device_id: Optional[str] = Query(default=None)):
        target = resolve_device_id(device_id)
        return {"ok": True, "items": servo_state_items(target)}

    @app.post("/api/device/state")
    def device_state(payload: StateIn):
        lid = (payload.lid or "").strip().lower()
        if lid not in ("open", "closed"):
            raise HTTPException(status_code=400, detail="lid 只能是 open 或 closed")
        device_id = (payload.device_id or "").strip() or cfg.device_id
        if len(device_id) > 64:
            raise HTTPException(status_code=400, detail="device_id 过长")
        online = True if payload.online is None else bool(payload.online)
        previous = db.get_device_state(cfg.db_path, device_id)
        db.set_device_state(cfg.db_path, device_id, lid=lid, online=online, last_seen=db.now_iso())
        # 真实设备从 closed 变为 open 时记录 opened 事件（mock 循环走同一事件类型）
        if lid == "open" and (previous is None or previous["lid"] != "open"):
            opened_uid = db.get_latest_open_user(cfg.db_path, device_id) or DEFAULT_USER_ID
            db.add_event(cfg.db_path, user_id=opened_uid, medicine_id=None, type="opened", scheduled_at=None)
        return {"ok": True}

    @app.get("/api/device/state")
    def device_state_get():
        return {"ok": True, "device": current_device()}

    # ---- 7b. 人脸识别打卡（独立于用药事件；识别到人不会自动记“已服用”） ------
    @app.post("/api/device/checkin")
    def device_face_checkin(payload: FaceCheckinIn):
        device_id = (payload.device_id or "").strip() or cfg.device_id
        if len(device_id) > 64:
            raise HTTPException(status_code=400, detail="device_id 过长")
        if payload.face_id <= 0 or payload.face_id > 9999:
            raise HTTPException(status_code=400, detail="face_id 必须是 1~9999")
        name = (payload.name or "").strip() or f"ID {payload.face_id}"
        if len(name) > 64:
            raise HTTPException(status_code=400, detail="name 过长（最多 64 字符）")
        similarity = float(payload.similarity)
        if not (0.0 <= similarity <= 1.0):
            raise HTTPException(status_code=400, detail="similarity 必须在 0~1 之间")
        item = db.add_face_checkin(
            cfg.db_path,
            device_id=device_id,
            face_id=payload.face_id,
            name=name,
            similarity=similarity,
        )
        return {"ok": True, "item": item}

    @app.get("/api/device/checkins")
    def device_face_checkins(limit: int = Query(default=20), device_id: Optional[str] = None):
        bounded = max(1, min(int(limit), 500))
        target = (device_id or "").strip() or None
        if target is not None and len(target) > 64:
            raise HTTPException(status_code=400, detail="device_id 过长")
        return {"ok": True, "items": db.list_face_checkins(cfg.db_path, limit=bounded, device_id=target)}

    # ---- 7b-2. 按键确认已服用（单用户；request_id 幂等） -------------------------
    @app.post("/api/device/confirm_taken")
    def device_confirm_taken(payload: ConfirmTakenIn):
        """按下“已服用”按钮：写一条 taken 事件；来源是到点提醒时顺手 ack 掉它。

        药品选择优先级：显式 medicine_id → 当天最早的 pending 到点提醒 → compute_next_dose 的下一份药。
        """
        if payload.face_id is not None and int(payload.face_id) != DEFAULT_USER_ID:
            raise HTTPException(status_code=400, detail="当前仅支持单用户 face_id=1，多用户映射待实现")
        # 板子固件目前固定上报 user_id=1（旧单用户协议）。DEVICE_USER_ID 把板子侧
        # 的“当前用药人”映射到 App 里实际选中的用药人（例如 2=谭博文），否则按键记录
        # 会写进 user_id=1，App（user_id=2）永远看不到「已服用」。
        legacy_uid = DEFAULT_USER_ID if payload.user_id is None else int(payload.user_id)
        configured_uid = int(cfg.device_user_id)
        if legacy_uid not in (DEFAULT_USER_ID, configured_uid):
            raise HTTPException(status_code=400, detail="user_id 不在当前设备映射的用药人范围内")
        uid = configured_uid if legacy_uid == DEFAULT_USER_ID else legacy_uid
        device_id = resolve_device_id(payload.device_id)
        request_id = (payload.request_id or "").strip() or None
        if request_id is not None and len(request_id) > REQUEST_ID_MAX_LEN:
            raise HTTPException(status_code=400, detail="request_id 过长（最多 64 字符）")
        # 幂等优先：同一 request_id 再来一次，先回放首次结果（不重新挑药、不重复写事件）
        if request_id is not None:
            cached = db.get_device_request(cfg.db_path, device_id, request_id)
            if cached is not None:
                return cached

        scheduled_at: Optional[str] = None
        reminder_id: Optional[int] = None
        if payload.medicine_id is not None:
            medicine = db.get_medicine(cfg.db_path, int(payload.medicine_id), user_id=uid)
            if medicine is None:
                raise HTTPException(status_code=404, detail="药品不存在或不属于当前用药人")
            medicine_id: int = int(medicine["id"])
            medicine_name = str(medicine.get("name") or "")
        else:
            today = datetime.now().astimezone().date().isoformat()
            due = db.list_due_reminders(cfg.db_path, today, user_id=uid)
            if due:
                reminder = due[0]
                medicine_id = int(reminder["medicine_id"])
                medicine_name = str(reminder.get("name") or "")
                scheduled_at = str(reminder.get("scheduled_for") or "") or None
                reminder_id = int(reminder["id"])
            else:
                nxt = compute_next_dose(db.list_medicines(cfg.db_path, uid))
                if nxt is None or nxt.get("medicine_id") is None:
                    raise HTTPException(
                        status_code=404,
                        detail="没有可确认的药品：请先添加启用的药品和服药时间",
                    )
                medicine_id = int(nxt["medicine_id"])
                medicine_name = str(nxt.get("name") or "")

        response, _duplicate = db.confirm_taken_once(
            cfg.db_path,
            device_id=device_id,
            user_id=uid,
            medicine_id=medicine_id,
            medicine_name=medicine_name,
            scheduled_at=scheduled_at,
            reminder_id=reminder_id,
            request_id=request_id,
        )
        if not _duplicate:
            event_id = int(((response.get("item") or {}).get("id")) or 0)
            if event_id > 0 and cfg.confirm_snapshot_enabled:
                _start_confirm_snapshots(event_id, medicine_name)
            # 按确认按钮成功：关闭该药所在药仓，并让喇叭播报“已成功服药，药名。X仓已关闭。”
            closed_slots: list[int] = []
            if cfg.servo_auto_enabled:
                try:
                    confirmed_med = db.get_medicine(cfg.db_path, int(medicine_id), user_id=uid)
                    closed_slots = [int((confirmed_med or {}).get("slot") or 1)]
                    if reminder_id is None:
                        # 已经超过宽限期（提醒被记为漏服并 acked）后才按按钮：此时选中的
                        # “下一份药”不一定就是刚才自动开仓的药。把历史上最后一条舵机命令
                        # 仍为 open 的药仓也一起关掉，避免刚开的仓一直开着。
                        latest: dict[int, str] = {}
                        with db.connection(cfg.db_path) as conn:
                            rows = conn.execute(
                                "SELECT payload FROM commands WHERE device_id = ? AND cmd = 'servo' ORDER BY id ASC",
                                (cfg.device_id,),
                            ).fetchall()
                        for row in rows:
                            payload = json.loads(row["payload"] or "{}") if row["payload"] else {}
                            try:
                                slot = int(payload.get("slot"))
                                action = str(payload.get("action") or "").strip().lower()
                            except (TypeError, ValueError):
                                continue
                            if slot in (1, 2, 3) and action in ("open", "close"):
                                latest[slot] = action
                        for slot, action in sorted(latest.items()):
                            if action == "open" and slot not in closed_slots:
                                closed_slots.append(slot)
                    for slot in closed_slots:
                        enqueue_slot_servo(
                            slot,
                            "close",
                            reason="taken_auto_close",
                            medicine_id=medicine_id,
                        )
                except Exception:
                    logger.exception("按确认按钮自动关仓失败：medicine_id=%s", medicine_id)
                    closed_slots = []
            _start_taken_speech(medicine_name, medicine_id, slots=closed_slots)
        return response

    # ---- 7b-3. DHT11 环境（温湿度 + 阈值告警状态迁移） ---------------------------
    @app.post("/api/device/environment")
    def device_environment(payload: EnvironmentIn):
        if payload.temp_c is None:
            raise HTTPException(status_code=400, detail="temp_c 不能为空")
        if payload.humidity_pct is None:
            raise HTTPException(status_code=400, detail="humidity_pct 不能为空")
        temp_c = float(payload.temp_c)
        humidity_pct = float(payload.humidity_pct)
        if not (ENV_TEMP_MIN <= temp_c <= ENV_TEMP_MAX):
            raise HTTPException(
                status_code=400,
                detail=f"temp_c 必须在 {ENV_TEMP_MIN:g}~{ENV_TEMP_MAX:g}℃ 之间，收到：{temp_c:g}",
            )
        if not (ENV_HUMIDITY_MIN <= humidity_pct <= ENV_HUMIDITY_MAX):
            raise HTTPException(
                status_code=400,
                detail=f"humidity_pct 必须在 {ENV_HUMIDITY_MIN:g}~{ENV_HUMIDITY_MAX:g}% 之间，收到：{humidity_pct:g}",
            )
        device_id = resolve_device_id(payload.device_id)
        reading = db.add_environment_reading(
            cfg.db_path,
            device_id=device_id,
            temp_c=temp_c,
            humidity_pct=humidity_pct,
        )
        reasons = env_reasons(temp_c, humidity_pct)
        last = db.get_last_environment_alert(cfg.db_path, device_id)
        was_alerting = bool(last and last.get("kind") == "alert")
        newly_alert = False
        if reasons and not was_alerting:
            # 只在“正常 → 告警”或首次越界时写一条，避免每 2 秒刷屏
            db.add_environment_alert(
                cfg.db_path,
                device_id=device_id,
                kind="alert",
                temp_c=temp_c,
                humidity_pct=humidity_pct,
                reasons=reasons,
            )
            newly_alert = True
            queue_environment_alert_voice(temp_c, humidity_pct)
        elif not reasons and was_alerting:
            db.add_environment_alert(
                cfg.db_path,
                device_id=device_id,
                kind="recovered",
                temp_c=temp_c,
                humidity_pct=humidity_pct,
                reasons=[],
            )
        latest = {
            "temp_c": reading["temp_c"],
            "humidity_pct": reading["humidity_pct"],
            "created_at": reading["created_at"],
        }
        return {
            "ok": True,
            "alert": bool(reasons),
            "newly_alert": newly_alert,
            "reasons": reasons,
            "thresholds": env_thresholds(),
            "latest": latest,
        }

    @app.get("/api/device/environment")
    def device_environment_get(
        device_id: Optional[str] = Query(default=None),
        limit: int = Query(default=ENV_ALERTS_DEFAULT_LIMIT),
    ):
        target = resolve_device_id(device_id)
        bounded = max(1, min(int(limit), 200))
        return {
            "ok": True,
            "latest": env_latest_view(target),
            "thresholds": env_thresholds(),
            "alerts": db.list_environment_alerts(cfg.db_path, limit=bounded, device_id=target),
        }

    # ---- 7c. ESP32 板载摄像头：实时预览 / 抓图识药 ------------------------------
    @app.get("/api/camera/snapshot.png")
    def camera_snapshot():
        """取板子当前一帧转成 PNG；失败返回 502 + {"ok": false, "error": ...}。"""
        png = board_png()
        return Response(
            content=png,
            media_type="image/png",
            headers={"Cache-Control": "no-store"},
        )

    @app.post("/api/device/medicine_scan")
    def device_medicine_scan():
        """板子抓一帧 → PNG → 模型识药。只返回建议供人工核对：不写药品库/事件、不保存原图。"""
        try:
            png = board_png()
        except HTTPException as exc:
            # 板子读取失败：同样用 502 + ok=false + error/raw，前端可统一处理
            return JSONResponse(
                status_code=exc.status_code,
                content={"ok": False, "error": exc.detail, "raw": ""},
            )
        result = client.vision(png, "image/png")
        if not isinstance(result, dict):
            result = {"ok": False, "error": "识药失败：模型返回格式异常", "raw": ""}
        medicine = result.get("medicine")
        if not result.get("ok") or not isinstance(medicine, dict):
            # 与 POST /api/vision 相同约定：502 + ok=false + error/raw（raw 便于人工核对）
            return JSONResponse(
                status_code=502,
                content={
                    "ok": False,
                    "error": result.get("error") or "识药失败：模型未返回可用的药品信息",
                    "raw": result.get("raw", ""),
                },
            )
        return {
            "ok": True,
            "medicine": medicine,
            "raw": result.get("raw", ""),
            "need_confirm": True,
            "source": "esp32-board",
        }

    # ---- 8. 提醒与事件 --------------------------------------------------------
    @app.post("/api/reminders/trigger")
    def trigger_reminder(payload: Optional[TriggerIn] = None):
        payload = payload or TriggerIn()
        uid = resolve_user_id(payload.user_id)
        medicine: Optional[dict] = None
        if payload.medicine_id is not None:
            medicine = db.get_medicine(cfg.db_path, payload.medicine_id, user_id=uid)
            if medicine is None:
                raise HTTPException(status_code=404, detail="药品不存在")
        else:
            nxt = compute_next_dose(db.list_medicines(cfg.db_path, uid))
            if nxt is None:
                raise HTTPException(status_code=400, detail="没有可提醒的药品（请先添加启用的药品和服药时间）")
            medicine = db.get_medicine(cfg.db_path, int(nxt["medicine_id"]), user_id=uid)
            if medicine is None:
                raise HTTPException(status_code=400, detail="没有可提醒的药品")
        text = normalize_tts_text(build_reminder_text(medicine))
        audio_url = synthesize(text, cfg.tokenhub.tts_voice_id)
        db.add_event(cfg.db_path, user_id=uid, medicine_id=medicine["id"], type="reminder", scheduled_at=None)
        return {"ok": True, "medicine": medicine, "text": text, "audio_url": audio_url}

    @app.post("/api/reminders/ack")
    def ack_reminder(payload: ReminderAckIn):
        """将自动提醒标记为已读/已处理；已 ack 幂等成功，不存在 404。"""
        reminder = db.ack_scheduled_reminder(cfg.db_path, payload.id)
        if reminder is None:
            raise HTTPException(status_code=404, detail="提醒不存在")
        return {"ok": True, "id": reminder["id"], "status": "acked"}

    @app.get("/api/events")
    def get_events(limit: int = Query(default=50), user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        bounded = max(1, min(int(limit), 500))
        return {"ok": True, "items": _attach_event_snapshots(db.list_events(cfg.db_path, bounded, user_id=uid))}

    @app.post("/api/events")
    def create_event(payload: EventIn):
        uid = resolve_user_id(payload.user_id)
        event_type = (payload.type or "").strip()
        if event_type not in db.EVENT_TYPES:
            raise HTTPException(status_code=400, detail="type 只能是 taken / missed / reminder / opened")
        if payload.medicine_id is not None:
            if db.get_medicine(cfg.db_path, payload.medicine_id, user_id=uid) is None:
                raise HTTPException(status_code=400, detail="药品不存在：medicine_id 无效")
        scheduled_at = (payload.scheduled_at or "").strip() or None
        item = db.add_event(
            cfg.db_path,
            user_id=uid,
            medicine_id=payload.medicine_id,
            type=event_type,
            scheduled_at=scheduled_at,
        )
        return {"ok": True, "item": item}

    @app.get("/api/summary")
    def get_summary(
        user_id: Optional[int] = Query(default=None),
        days: int = Query(default=7),
    ):
        uid = resolve_user_id(user_id)
        return user_summary(uid, days)

    # ---- 9. 静态 Web ----------------------------------------------------------
    @app.get("/", include_in_schema=False)
    def index():
        index_file = cfg.web_dir / "index.html"
        if index_file.is_file():
            return FileResponse(index_file, media_type="text/html; charset=utf-8")
        return {
            "ok": True,
            "service": "medbox-gateway",
            "version": VERSION,
            "hint": "web/index.html 不存在：可直接调用 /api/* 接口；健康检查见 /api/health，接口文档见 /docs",
        }

    @app.get("/{full_path:path}", include_in_schema=False)
    def web_or_not_found(full_path: str):
        if full_path == "api" or full_path.startswith("api/"):
            return JSONResponse(status_code=404, content={"ok": False, "error": "接口不存在"})
        root = cfg.web_dir.resolve()
        try:
            candidate = (root / full_path).resolve()
            candidate.relative_to(root)
        except (ValueError, OSError):
            return JSONResponse(status_code=404, content={"ok": False, "error": "资源不存在"})
        if candidate.is_file():
            return FileResponse(candidate)
        return JSONResponse(status_code=404, content={"ok": False, "error": "资源不存在"})

    return app


# uvicorn 入口：`uvicorn app:app --host 0.0.0.0 --port 8000`
app = create_app()
