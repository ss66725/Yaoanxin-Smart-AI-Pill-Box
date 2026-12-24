"""Mock S3 设备后台循环（MOCK_DEVICE=1 时由 app 的 lifespan 启动）。

行为（与 API_CONTRACT.md 第 7 节一致）：
- 每 0.5s（可配置）用与真机相同的 claim 逻辑拉取一条 pending 命令；
- 收到 `open`：把设备状态置为 lid=open / online=true，写一条 events.type=opened，
  并在 MOCK_OPEN_SECONDS 秒后自动回到 lid=closed；
- 每个 tick 更新 last_seen（模拟心跳），online 恒为 true；
- 单轮异常只记日志、不退出循环；任务被取消时安静结束。
"""
from __future__ import annotations

import asyncio
import logging
import time
from typing import Optional

import db

logger = logging.getLogger("medbox.mock_device")


async def mock_device_loop(
    db_path,
    device_id: str,
    open_seconds: float,
    poll_seconds: float = 0.5,
) -> None:
    """后台协程：模拟药盒设备。取消（task.cancel()）即退出。"""
    try:
        open_seconds = max(0.0, float(open_seconds))
    except (TypeError, ValueError):
        open_seconds = 4.0
    try:
        poll_seconds = max(0.02, float(poll_seconds))
    except (TypeError, ValueError):
        poll_seconds = 0.5

    close_at: Optional[float] = None  # monotonic 时间；None 表示当前没有排定的自动合盖
    try:
        while True:
            try:
                command = db.claim_next_command(db_path, device_id)
                if command is not None and command.get("cmd") == "open":
                    db.set_device_state(
                        db_path,
                        device_id,
                        lid="open",
                        online=True,
                        last_seen=db.now_iso(),
                    )
                    db.add_event(
                        db_path,
                        user_id=command.get("user_id") or db.DEFAULT_USER_ID,
                        medicine_id=command.get("medicine_id"),
                        type="opened",
                        scheduled_at=None,
                    )
                    close_at = time.monotonic() + open_seconds

                state = db.get_device_state(db_path, device_id)
                lid = state["lid"] if state else "closed"
                now = time.monotonic()
                if lid == "open":
                    if close_at is None:
                        # 网关在开盖期间重启：从现在起重新计时自动合盖
                        close_at = now + open_seconds
                    elif now >= close_at:
                        lid = "closed"
                        close_at = None
                else:
                    close_at = None
                # 心跳：mock 设备始终在线
                db.set_device_state(
                    db_path,
                    device_id,
                    lid=lid,
                    online=True,
                    last_seen=db.now_iso(),
                )
            except asyncio.CancelledError:
                raise
            except Exception:  # 单轮失败不能让模拟设备“掉线”
                logger.exception("mock device loop 单轮执行失败，将继续重试")
            await asyncio.sleep(poll_seconds)
    except asyncio.CancelledError:
        raise
