"""到点自动提醒调度器（P1 增强；不改变 API_CONTRACT.md 的 v1 既有语义）。

工作方式：
- `run_scheduler_loop` 在网关 lifespan 中作为后台 asyncio 任务启动；每 `interval_seconds`
  （默认 15，最小 5）检查一次当前本地时间。阻塞的 TTS（httpx）/SQLite 操作放到线程里执行，
  不阻塞 FastAPI 事件循环。
- `run_due_reminders` 是一轮检查（可注入 now，便于单测）：对每个 active 且 times 命中当前
  HH:MM 的药品，先调用 db.claim_scheduled_reminder 做原子占位（并同事务写 reminder 事件），
  只有占位成功的才调用 TTS；成功后回填 audio_url。TTS 失败只记日志，保留纯文本提醒。
- 去重靠 scheduled_reminders 的 UNIQUE(medicine_id, scheduled_for)：同药同分钟（无论
  pending/acked）不会再生成/再调 TTS；第二天 scheduled_for 不同，可再次生成。
- 不补发：网关在 08:00 没运行，则 08:00 那一分钟不会在之后补提醒。

依赖方向：scheduler → db；TTS、落盘、文本规则由 app.py 通过参数注入，本模块不 import app，
也不直接读取 .env / 打印 key。`logger.warning` 只在 TTS/落盘失败或跳过时输出。
"""
from __future__ import annotations

import asyncio
import functools
import logging
import math
from datetime import datetime
from typing import Any, Callable, Optional

import db

logger = logging.getLogger("medbox.scheduler")

DEFAULT_INTERVAL_SECONDS = 15.0
MIN_INTERVAL_SECONDS = 5.0


def clamp_interval_seconds(value: Any) -> float:
    """检查间隔下限 5 秒；非法/非有限值回落到默认 15 秒（避免 sleep(inf) 等异常）。"""
    try:
        seconds = float(value)
    except (TypeError, ValueError):
        return DEFAULT_INTERVAL_SECONDS
    if not math.isfinite(seconds):
        return DEFAULT_INTERVAL_SECONDS
    return max(MIN_INTERVAL_SECONDS, seconds)


def local_now(now: Optional[datetime] = None) -> datetime:
    """返回当前本地时间（带本地时区偏移）。

    - 不传 now：等价于 datetime.now().astimezone()；
    - 传入 naive datetime：按本机本地时区解释（单测注入固定时间用）；
    - 传入 aware datetime：转换到本机本地时区。
    """
    if now is None:
        return datetime.now().astimezone()
    if now.tzinfo is None:
        return now.astimezone()
    return now.astimezone()


def due_medicines(medicines: list[dict], now: Optional[datetime] = None) -> list[dict]:
    """返回当前分钟应提醒的药品：active 且 times 含当前 HH:MM；每个 id 最多一次，保持输入顺序。"""
    slot = local_now(now).strftime("%H:%M")
    result: list[dict] = []
    seen: set[Any] = set()
    for med in medicines or []:
        if not isinstance(med, dict) or not med.get("active", True):
            continue
        times = med.get("times")
        if not isinstance(times, (list, tuple)) or slot not in times:
            continue
        med_id = med.get("id")
        if med_id is None or med_id in seen:
            continue
        seen.add(med_id)
        result.append(med)
    return result


def run_due_reminders(
    db_path: Any,
    *,
    tts: Callable[[str], dict],
    store_audio: Callable[[bytes], str],
    text_builder: Callable[[dict], str],
    now: Optional[datetime] = None,
    logger: logging.Logger = logger,
    on_created: Optional[Callable[[dict], None]] = None,
) -> list[dict]:
    """执行一轮到点检查（同步；可注入 now），返回本轮新占位的提醒行。

    tts(text) 复用 TokenHubClient.tts 的形状：成功 {"ok": True, "audio": bytes}，
    失败 {"ok": False, "error": "..."}；store_audio(bytes) 返回本地 audio_url。
    本函数不抛 TTS/落盘异常；数据库异常向上抛，由 run_scheduler_loop 记录后下轮重试。
    """
    current = local_now(now)
    minute = current.replace(second=0, microsecond=0)
    slot = minute.strftime("%H:%M")
    scheduled_for = minute.isoformat(timespec="seconds")
    created_at = current.isoformat(timespec="seconds")
    created: list[dict] = []

    for med in due_medicines(db.list_all_medicines(db_path), current):
        med_id = int(med["id"])
        try:
            text = str(text_builder(med) or "").strip()
        except Exception:
            logger.exception("自动提醒文本生成失败，跳过：medicine_id=%s", med_id)
            continue
        if not text:
            logger.warning("自动提醒文本为空，跳过：medicine_id=%s scheduled_for=%s", med_id, scheduled_for)
            continue

        # 原子占位 + 同事务写 reminder 事件；已有记录（pending/acked）返回 None → 不调 TTS。
        reminder = db.claim_scheduled_reminder(
            db_path,
            user_id=int(med.get("user_id") or db.DEFAULT_USER_ID),
            medicine_id=med_id,
            scheduled_for=scheduled_for,
            scheduled_time=slot,
            text=text,
            created_at=created_at,
        )
        if reminder is None:
            continue
        created.append(reminder)

        audio_url: Optional[str] = None
        try:
            result = tts(text)
        except Exception as exc:
            # tokenhub 已对返回值脱敏；意外异常只记录类型，避免把请求头等细节写进日志。
            logger.warning(
                "自动提醒 TTS 调用异常，保留纯文本提醒：reminder_id=%s medicine_id=%s err=%s",
                reminder["id"], med_id, type(exc).__name__,
            )
            result = None

        if isinstance(result, dict) and result.get("ok") and result.get("audio"):
            try:
                stored = store_audio(result["audio"])
                if stored:
                    audio_url = str(stored)
                else:
                    logger.warning(
                        "自动提醒音频保存未返回地址，保留纯文本提醒：reminder_id=%s",
                        reminder["id"],
                    )
            except Exception as exc:
                detail = getattr(exc, "detail", None) or type(exc).__name__
                logger.warning(
                    "自动提醒音频保存失败，保留纯文本提醒：reminder_id=%s err=%s",
                    reminder["id"], str(detail)[:200],
                )
        else:
            error = result.get("error") if isinstance(result, dict) else None
            logger.warning(
                "自动提醒 TTS 失败，保留纯文本提醒：reminder_id=%s medicine_id=%s err=%s",
                reminder["id"], med_id, str(error or "未返回音频")[:300],
            )

        if audio_url:
            try:
                if db.set_scheduled_reminder_audio(db_path, reminder["id"], audio_url):
                    reminder["audio_url"] = audio_url
            except Exception:
                logger.exception("自动提醒回填 audio_url 失败：reminder_id=%s", reminder["id"])

        if on_created is not None:
            try:
                # 例：网关把自己生成的 PCM 提醒音频入队给板子喇叭播报（失败不影响提醒落库）。
                on_created(reminder)
            except Exception:
                logger.exception("自动提醒 on_created 回调失败：reminder_id=%s", reminder["id"])

    return created


def run_overdue_check(
    db_path: Any,
    *,
    now: Optional[datetime] = None,
    grace_seconds: float = 600.0,
    logger: logging.Logger = logger,
) -> list[dict]:
    """把超过 grace_seconds 仍 pending 的到点提醒记为漏服（写 missed 事件并关闭提醒）。

    - 判定用 scheduled_for（提醒计划时间）与当前本地时间的差；
    - 只处理 status=pending：已确认(acked)/已漏服(missed 已写，状态也为 acked)的不再重复；
    - grace_seconds<=0 视为关闭，不生成漏服事件；异常单条只记日志继续下一条。
    返回本轮新写入的 missed 事件列表（dict，字段同 /api/events 的 item）。
    """
    current = local_now(now)
    try:
        grace = float(grace_seconds)
    except (TypeError, ValueError):
        return []
    if math.isnan(grace) or grace <= 0:
        return []
    created: list[dict] = []
    for reminder in db.list_pending_scheduled_reminders(db_path):
        raw = str(reminder.get("scheduled_for") or "")
        try:
            due_at = datetime.fromisoformat(raw)
        except ValueError:
            continue
        if due_at.tzinfo is None:
            due_at = due_at.astimezone()
        if (current - due_at).total_seconds() < grace:
            continue
        try:
            event = db.mark_scheduled_reminder_missed(
                db_path,
                int(reminder["id"]),
                missed_at=current.isoformat(timespec="seconds"),
            )
        except Exception:
            logger.exception("漏服判定写库失败：reminder_id=%s", reminder.get("id"))
            continue
        if event is not None:
            created.append(event)
    return created


async def run_scheduler_loop(
    db_path: Any,
    *,
    tts: Callable[[str], dict],
    store_audio: Callable[[bytes], str],
    text_builder: Callable[[dict], str],
    interval_seconds: float = DEFAULT_INTERVAL_SECONDS,
    now_fn: Optional[Callable[[], datetime]] = None,
    logger: logging.Logger = logger,
    on_created: Optional[Callable[[dict], None]] = None,
    missed_grace_seconds: Optional[float] = None,
    on_missed: Optional[Callable[[dict], None]] = None,
) -> None:
    """后台协程：启动后立即检查一次，之后每 interval_seconds 检查；task.cancel() 退出。

    now_fn 仅用于测试注入固定时间（默认真实本地时间）。单轮异常只记日志，不终止循环。
    TTS 是同步 httpx（可能耗时数十秒），因此每轮放到线程中执行，避免卡住 API/Web。
    """
    interval = clamp_interval_seconds(interval_seconds)
    while True:
        try:
            current = now_fn() if now_fn is not None else None
            created = await asyncio.to_thread(
                functools.partial(
                    run_due_reminders,
                    db_path,
                    tts=tts,
                    store_audio=store_audio,
                    text_builder=text_builder,
                    now=current,
                    logger=logger,
                    on_created=on_created,
                )
            )
            if created:
                logger.info("自动提醒已生成 %d 条（scheduled_for=%s）", len(created), created[0].get("scheduled_for"))
            if missed_grace_seconds is not None:
                missed = await asyncio.to_thread(
                    functools.partial(
                        run_overdue_check,
                        db_path,
                        now=current,
                        grace_seconds=missed_grace_seconds,
                        logger=logger,
                    )
                )
                if missed:
                    logger.info("漏服事件已生成 %d 条（scheduled_for=%s）", len(missed), missed[0].get("scheduled_at"))
                    if on_missed is not None:
                        for event in missed:
                            try:
                                on_missed(event)
                            except Exception:
                                logger.exception("漏服提醒 on_missed 回调失败：event_id=%s", event.get("id"))
        except asyncio.CancelledError:
            raise
        except Exception:
            logger.exception("自动提醒单轮检查失败，将在下一轮重试")
        await asyncio.sleep(interval)
