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
- 静态 Web：web/index.html 存在时 GET / 返回它；/api/* 始终优先
- 错误统一为 {"ok": false, "error": "..."}；任何 TokenHub 失败都不会以未捕获异常抛给 App

运行：`.venv\\Scripts\\python.exe -m uvicorn app:app --host 0.0.0.0 --port 8000`（在 medbox-gateway 目录下）
"""
from __future__ import annotations

import asyncio
import logging
import os
import re
import struct
import unicodedata
import uuid
import zlib
from contextlib import asynccontextmanager, suppress
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Callable, Optional

import httpx
from fastapi import FastAPI, File, HTTPException, Query, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse, Response
from pydantic import BaseModel
from starlette.exceptions import HTTPException as StarletteHTTPException

import db
import mock_device
import scheduler
from tokenhub import TokenHubClient, TokenHubConfig, env_bool, load_dotenv

BASE_DIR = Path(__file__).resolve().parent
VERSION = "0.2.0"
DEVICE_ID_DEFAULT = "medbox-01"
DEFAULT_USER_ID = db.DEFAULT_USER_ID
DEFAULT_BOARD_URL = "http://192.168.43.10:8080"  # ESP32-S3 板载 HTTP 服务，可用 BOARD_URL 覆盖
BOARD_FRAME_PATH = "/frame.rgb565"
BOARD_FETCH_TIMEOUT_SECONDS = 4.0
CAMERA_WIDTH = 240
CAMERA_HEIGHT = 240
FRAME_RGB565_BYTES = CAMERA_WIDTH * CAMERA_HEIGHT * 2  # 115200 字节，无文件头
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

TTS_MAX_CHARS = 100          # TTS 文本上限（字符数），超出截断
VISION_MAX_BYTES = 8 * 1024 * 1024
ASR_MAX_BYTES = 3 * 1024 * 1024
TIME_RE = re.compile(r"^([01]\d|2[0-3]):[0-5]\d$")
AUDIO_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\.mp3$")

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
def _env_float(name: str, default: float) -> float:
    raw = os.environ.get(name)
    if raw is None or not str(raw).strip():
        return default
    try:
        return float(raw)
    except (TypeError, ValueError):
        return default


def normalize_board_url(value: Any) -> str:
    """规整板子地址：去空白、去末尾斜杠；空值回落到默认地址。"""
    text = str(value or "").strip().rstrip("/")
    return text or DEFAULT_BOARD_URL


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
    device_id: str = DEVICE_ID_DEFAULT
    board_url: str = DEFAULT_BOARD_URL  # BOARD_URL：ESP32 板载画面服务地址
    scheduler_enabled: bool = True    # SCHEDULER_ENABLED，默认 1（自动到点提醒）
    scheduler_interval_seconds: float = 15.0  # SCHEDULER_INTERVAL_SECONDS，最小 5
    scheduler_clock: Optional[Callable[[], datetime]] = None  # 仅测试注入时间；None=真实本地时间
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
            device_id=(os.environ.get("DEVICE_ID") or DEVICE_ID_DEFAULT).strip() or DEVICE_ID_DEFAULT,
            board_url=normalize_board_url(os.environ.get("BOARD_URL")),
            scheduler_enabled=env_bool("SCHEDULER_ENABLED", True),
            scheduler_interval_seconds=_env_float("SCHEDULER_INTERVAL_SECONDS", 15.0),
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


def rgb565be_to_png(raw: bytes, width: int = CAMERA_WIDTH, height: int = CAMERA_HEIGHT, *, flip_horizontal: bool = False) -> bytes:
    """把 big-endian RGB565 原始像素（每像素 2 字节、无文件头）编码为 8-bit RGB PNG。

    - 像素布局：高字节在前；R=高 5 位，G=中间 6 位，B=低 5 位。
    - 8-bit 扩展用“高位复制”：R/B 的 5 位扩展到 8 位、G 的 6 位扩展到 8 位，
      所以 0xF800 纯红、0x07E0 纯绿、0x001F 纯蓝、0xFFFF 纯白、0x0000 纯黑。
    - PNG 结构：签名 + IHDR（真彩色 RGB、8 bit、无隔行）+ IDAT（zlib，每行 filter=0）+ IEND。
    - 长度必须恰好是 width*height*2，否则抛 ValueError（接口层转 502）。
    - flip_horizontal=True 时左右镜像（板载 OV3660 原始帧的文字是镜像的；预览/识药前翻正）。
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

    scanlines = bytearray(height * (1 + width * 3))
    pos = 0
    for y in range(height):
        scanlines[pos] = 0  # 每行 PNG filter type 0（None）
        pos += 1
        for x in range(width):
            src_x = (width - 1 - x) if flip_horizontal else x
            src = (y * width + src_x) * 2
            hi = data[src]
            lo = data[src + 1]
            r5 = hi >> 3
            g6 = ((hi & 0x07) << 3) | (lo >> 5)
            b5 = lo & 0x1F
            scanlines[pos] = (r5 << 3) | (r5 >> 2)
            scanlines[pos + 1] = (g6 << 2) | (g6 >> 4)
            scanlines[pos + 2] = (b5 << 3) | (b5 >> 2)
            pos += 3

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)  # RGB, 8bit, deflate, filter 0, 无隔行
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
    name: str = ""
    spec: Optional[str] = ""
    usage: Optional[str] = ""
    times: Optional[list[str]] = None
    active: bool = True


class MedicinePatch(BaseModel):
    """PATCH /api/medicines/{id}：只更新传入的字段。"""

    user_id: Optional[int] = None
    name: Optional[str] = None
    spec: Optional[str] = None
    usage: Optional[str] = None
    times: Optional[list[str]] = None
    active: Optional[bool] = None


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
            # 文本规则、TTS、落盘全部复用现有实现；调度器只负责「何时检查」与去重。
            reminder_task = asyncio.create_task(
                scheduler.run_scheduler_loop(
                    cfg.db_path,
                    tts=lambda text: client.tts(text, cfg.tokenhub.tts_voice_id),
                    store_audio=store_tts_audio,
                    text_builder=lambda medicine: normalize_tts_text(build_reminder_text(medicine)),
                    interval_seconds=cfg.scheduler_interval_seconds,
                    now_fn=cfg.scheduler_clock,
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
            return rgb565be_to_png(raw, flip_horizontal=True)
        except ValueError as exc:
            logger.warning("板子画面转换 PNG 失败：%s", exc)
            raise HTTPException(status_code=502, detail="读取板子画面失败：RGB565 帧无法转换为图片")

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

    @app.get("/api/dashboard")
    def dashboard(user_id: Optional[int] = Query(default=None)):
        uid = resolve_user_id(user_id)
        medicines = db.list_medicines(cfg.db_path, uid)
        today = datetime.now().astimezone().date().isoformat()
        return {
            "ok": True,
            "device": current_device(),
            "medicines_count": len(medicines),
            "next": compute_next_dose(medicines),
            "today_events": db.list_today_events(cfg.db_path, today, user_id=uid),
            "due_reminders": db.list_due_reminders(cfg.db_path, today, user_id=uid),
            "last_face_checkin": db.get_last_face_checkin(cfg.db_path, cfg.device_id),
            "face_checkins": db.list_face_checkins(cfg.db_path, limit=5, device_id=cfg.device_id),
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
        return FileResponse(path, media_type="audio/mpeg")

    # ---- 5. ASR --------------------------------------------------------------
    @app.post("/api/asr")
    def speech_to_text(file: UploadFile = File(...)):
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
        save_upload_for_debug("asr", ext, data)

        result = client.asr(data, ext)
        if not result.get("ok"):
            raise HTTPException(status_code=502, detail="ASR 调用失败：" + str(result.get("error") or "未知错误"))
        return {"ok": True, "text": result.get("text", "")}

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
        user_message = db.add_chat_message(cfg.db_path, user_id=uid, role="user", content=message)
        assistant_message = db.add_chat_message(cfg.db_path, user_id=uid, role="assistant", content=reply)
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
        return {"ok": True, "command_id": command["id"]}

    @app.get("/api/device/command")
    def device_command(device_id: Optional[str] = Query(default=None)):
        target = (device_id or "").strip() or cfg.device_id
        if len(target) > 64:
            raise HTTPException(status_code=400, detail="device_id 过长")
        command = db.claim_next_command(cfg.db_path, target)
        if command is None:
            return {"cmd": "none", "id": None}
        return {"cmd": command["cmd"], "id": command["id"]}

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
        return {"ok": True, "items": db.list_events(cfg.db_path, bounded, user_id=uid)}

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
