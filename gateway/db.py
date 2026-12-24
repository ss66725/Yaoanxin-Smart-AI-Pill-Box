"""SQLite 存储层（仅用 Python 标准库 sqlite3）。

设计要点：
- 每个函数显式接收 db_path，不持有模块级连接，线程安全交给 SQLite 自身（WAL + busy_timeout）。
- 表：medicines / events / device_state / commands（见 API_CONTRACT.md）。
- P1 增强表 scheduled_reminders：到点自动提醒（pending/acked），不修改既有表结构；
  旧库启动时由 `CREATE TABLE IF NOT EXISTS` 自动补建。
- 时间戳统一用带本地时区偏移的 ISO 8601 字符串，例如 2026-12-23T23:20:00+08:00。
"""
from __future__ import annotations

import json
import sqlite3
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from typing import Any, Iterator, Optional

EVENT_TYPES = ("taken", "missed", "reminder", "opened")
DEVICE_ID_DEFAULT = "medbox-01"

_SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    name       TEXT    NOT NULL,
    relation   TEXT    NOT NULL DEFAULT '',
    created_at TEXT    NOT NULL,
    updated_at TEXT
);
CREATE TABLE IF NOT EXISTS medicines (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id    INTEGER NOT NULL DEFAULT 1,
    name       TEXT    NOT NULL,
    spec       TEXT    NOT NULL DEFAULT '',
    usage      TEXT    NOT NULL DEFAULT '',
    times      TEXT    NOT NULL DEFAULT '[]',
    active     INTEGER NOT NULL DEFAULT 1,
    deleted_at TEXT,
    created_at TEXT    NOT NULL
);
CREATE TABLE IF NOT EXISTS events (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id       INTEGER NOT NULL DEFAULT 1,
    medicine_id   INTEGER,
    medicine_name TEXT    NOT NULL DEFAULT '',
    type          TEXT    NOT NULL,
    scheduled_at  TEXT,
    created_at    TEXT    NOT NULL
);
CREATE TABLE IF NOT EXISTS device_state (
    device_id TEXT    PRIMARY KEY,
    lid       TEXT    NOT NULL DEFAULT 'closed',
    online    INTEGER NOT NULL DEFAULT 0,
    last_seen TEXT    NOT NULL
);
CREATE TABLE IF NOT EXISTS commands (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id    TEXT    NOT NULL,
    user_id      INTEGER NOT NULL DEFAULT 1,
    cmd          TEXT    NOT NULL,
    status       TEXT    NOT NULL DEFAULT 'pending',
    reason       TEXT,
    medicine_id  INTEGER,
    created_at   TEXT    NOT NULL,
    delivered_at TEXT
);
CREATE TABLE IF NOT EXISTS scheduled_reminders (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id        INTEGER NOT NULL DEFAULT 1,
    medicine_id    INTEGER NOT NULL,
    scheduled_for  TEXT    NOT NULL,
    scheduled_time TEXT    NOT NULL,
    text           TEXT    NOT NULL,
    audio_url      TEXT,
    status         TEXT    NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'acked')),
    created_at     TEXT    NOT NULL,
    acked_at       TEXT,
    UNIQUE (medicine_id, scheduled_for)
);
CREATE TABLE IF NOT EXISTS face_checkins (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id  TEXT    NOT NULL,
    face_id    INTEGER NOT NULL,
    name       TEXT    NOT NULL DEFAULT '',
    similarity REAL    NOT NULL DEFAULT 0,
    created_at TEXT    NOT NULL
);
CREATE TABLE IF NOT EXISTS chat_messages (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id    INTEGER NOT NULL DEFAULT 1,
    role       TEXT    NOT NULL CHECK (role IN ('user', 'assistant')),
    content    TEXT    NOT NULL,
    created_at TEXT    NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_events_created_at ON events (created_at);
CREATE INDEX IF NOT EXISTS idx_commands_pending ON commands (device_id, status, id);
CREATE INDEX IF NOT EXISTS idx_scheduled_reminders_due ON scheduled_reminders (status, scheduled_for);
CREATE INDEX IF NOT EXISTS idx_face_checkins_created_at ON face_checkins (created_at);
CREATE INDEX IF NOT EXISTS idx_chat_messages_user ON chat_messages (user_id, id);
"""

DEFAULT_USER_ID = 1
DEFAULT_USER_NAME = "默认用户"


def now_iso() -> str:
    """当前本地时间，带时区偏移（秒级）。"""
    return datetime.now().astimezone().isoformat(timespec="seconds")


def _connect(db_path: Any) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=15.0, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout = 15000")
    return conn


@contextmanager
def connection(db_path: Any) -> Iterator[sqlite3.Connection]:
    conn = _connect(db_path)
    try:
        yield conn
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# 初始化
# ---------------------------------------------------------------------------
def _ensure_column(conn: sqlite3.Connection, table: str, column: str, ddl: str) -> None:
    """幂等补列，兼容 v0.1 旧库。"""
    columns = {row["name"] for row in conn.execute(f"PRAGMA table_info({table})").fetchall()}
    if column not in columns:
        conn.execute(f"ALTER TABLE {table} ADD COLUMN {ddl}")


def _migrate_schema(conn: sqlite3.Connection) -> None:
    """把 v0.1 的单用户库升级到 v0.2（多用户、软删除、聊天记录）。

    新库的 _SCHEMA 已经带这些列；旧库需要 ALTER TABLE 补齐并把历史数据归到默认用户。
    """
    _ensure_column(conn, "medicines", "user_id", "user_id INTEGER NOT NULL DEFAULT 1")
    _ensure_column(conn, "medicines", "deleted_at", "deleted_at TEXT")
    _ensure_column(conn, "events", "user_id", "user_id INTEGER NOT NULL DEFAULT 1")
    _ensure_column(conn, "events", "medicine_name", "medicine_name TEXT NOT NULL DEFAULT ''")
    _ensure_column(conn, "commands", "user_id", "user_id INTEGER NOT NULL DEFAULT 1")
    _ensure_column(conn, "scheduled_reminders", "user_id", "user_id INTEGER NOT NULL DEFAULT 1")
    now = now_iso()
    conn.execute(
        "INSERT OR IGNORE INTO users (id, name, relation, created_at) VALUES (?, ?, ?, ?)",
        (DEFAULT_USER_ID, DEFAULT_USER_NAME, "本人", now),
    )
    # 旧事件只保存了 medicine_id：回填当时的药名，删除/恢复后历史记录仍有名字。
    conn.execute(
        """
        UPDATE events
        SET medicine_name = COALESCE(
            (SELECT name FROM medicines WHERE medicines.id = events.medicine_id), ''
        )
        WHERE (medicine_name IS NULL OR medicine_name = '') AND medicine_id IS NOT NULL
        """
    )
    conn.execute("UPDATE events SET user_id = ? WHERE user_id IS NULL OR user_id <= 0", (DEFAULT_USER_ID,))
    conn.execute("UPDATE medicines SET user_id = ? WHERE user_id IS NULL OR user_id <= 0", (DEFAULT_USER_ID,))
    conn.execute("UPDATE commands SET user_id = ? WHERE user_id IS NULL OR user_id <= 0", (DEFAULT_USER_ID,))
    conn.execute(
        "UPDATE scheduled_reminders SET user_id = ? WHERE user_id IS NULL OR user_id <= 0",
        (DEFAULT_USER_ID,),
    )
    # 这些索引依赖 ALTER TABLE 才能补齐的列，必须放在迁移之后（旧库兼容）。
    conn.execute("CREATE INDEX IF NOT EXISTS idx_events_user_created ON events (user_id, created_at)")
    conn.execute("CREATE INDEX IF NOT EXISTS idx_medicines_user ON medicines (user_id, deleted_at)")


def init_db(
    db_path: Any,
    *,
    seed_demo: bool = False,
    mock_device: bool = True,
    device_id: str = DEVICE_ID_DEFAULT,
) -> bool:
    """建表、初始化设备状态、按需写入示例药。返回是否写入了示例药。

    示例药只在“首次建库”（数据库文件原本不存在或为空）且 seed_demo 为真时写入；
    用户之后删光药品再重启，不会再次自动塞入示例药。
    """
    path = Path(db_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fresh = (not path.exists()) or path.stat().st_size == 0
    seeded = False
    conn = _connect(path)
    try:
        conn.execute("PRAGMA journal_mode = WAL")
        conn.executescript(_SCHEMA)
        _migrate_schema(conn)
        existing = conn.execute("SELECT COUNT(*) AS n FROM medicines").fetchone()["n"]
        if fresh and seed_demo and existing == 0:
            add_medicine(
                path,
                user_id=DEFAULT_USER_ID,
                name="示例药",
                spec="100mg",
                usage="请按医嘱",
                times=["08:00"],
                active=True,
            )
            seeded = True
        # 设备初始状态：mock 下在线；真实设备等待首次上报（online=0）。
        conn.execute(
            "INSERT OR IGNORE INTO device_state (device_id, lid, online, last_seen) VALUES (?, 'closed', ?, ?)",
            (device_id, 1 if mock_device else 0, now_iso()),
        )
        if not mock_device:
            # 从 mock 切到真实设备时，不能沿用上次的 online=true；等设备上报再变在线。
            conn.execute("UPDATE device_state SET online = 0 WHERE device_id = ?", (device_id,))
    finally:
        conn.close()
    return seeded


# ---------------------------------------------------------------------------
# 行转换
# ---------------------------------------------------------------------------
def _user_from_row(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "name": row["name"],
        "relation": row["relation"] or "",
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
    }


def _chat_from_row(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "user_id": row["user_id"],
        "role": row["role"],
        "content": row["content"],
        "created_at": row["created_at"],
    }


def _medicine_from_row(row: sqlite3.Row) -> dict:
    try:
        times = json.loads(row["times"] or "[]")
    except (TypeError, ValueError):
        times = []
    if not isinstance(times, list):
        times = []
    return {
        "id": row["id"],
        "user_id": row["user_id"] if "user_id" in row.keys() else DEFAULT_USER_ID,
        "name": row["name"],
        "spec": row["spec"] or "",
        "usage": row["usage"] or "",
        "times": [str(t) for t in times],
        "active": bool(row["active"]),
        "deleted_at": row["deleted_at"] if "deleted_at" in row.keys() else None,
        "created_at": row["created_at"],
    }


def _event_from_row(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "user_id": row["user_id"] if "user_id" in row.keys() else DEFAULT_USER_ID,
        "medicine_id": row["medicine_id"],
        "medicine_name": row["medicine_name"] if "medicine_name" in row.keys() else "",
        "type": row["type"],
        "scheduled_at": row["scheduled_at"],
        "created_at": row["created_at"],
    }


def _device_from_row(row: sqlite3.Row) -> dict:
    return {
        "device_id": row["device_id"],
        "id": row["device_id"],
        "lid": row["lid"],
        "online": bool(row["online"]),
        "last_seen": row["last_seen"],
    }


def _command_from_row(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "device_id": row["device_id"],
        "user_id": row["user_id"] if "user_id" in row.keys() else DEFAULT_USER_ID,
        "cmd": row["cmd"],
        "status": row["status"],
        "reason": row["reason"],
        "medicine_id": row["medicine_id"],
        "created_at": row["created_at"],
        "delivered_at": row["delivered_at"],
    }


def _scheduled_reminder_from_row(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "user_id": row["user_id"] if "user_id" in row.keys() else DEFAULT_USER_ID,
        "medicine_id": row["medicine_id"],
        "scheduled_for": row["scheduled_for"],
        "scheduled_time": row["scheduled_time"],
        "text": row["text"],
        "audio_url": row["audio_url"],
        "status": row["status"],
        "created_at": row["created_at"],
        "acked_at": row["acked_at"],
    }


def _face_checkin_from_row(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "device_id": row["device_id"],
        "face_id": row["face_id"],
        "name": row["name"],
        "similarity": float(row["similarity"]),
        "created_at": row["created_at"],
    }


# ---------------------------------------------------------------------------
# 用药人（家庭档案）
# ---------------------------------------------------------------------------
def list_users(db_path: Any) -> list[dict]:
    with connection(db_path) as conn:
        rows = conn.execute("SELECT * FROM users ORDER BY id ASC").fetchall()
    return [_user_from_row(r) for r in rows]


def get_user(db_path: Any, user_id: int = DEFAULT_USER_ID) -> Optional[dict]:
    with connection(db_path) as conn:
        row = conn.execute("SELECT * FROM users WHERE id = ?", (int(user_id),)).fetchone()
    return _user_from_row(row) if row else None


def add_user(db_path: Any, *, name: str, relation: str = "", created_at: Optional[str] = None) -> dict:
    created = created_at or now_iso()
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO users (name, relation, created_at) VALUES (?, ?, ?)",
            (name, relation or "", created),
        )
        row = conn.execute("SELECT * FROM users WHERE id = ?", (cur.lastrowid,)).fetchone()
    return _user_from_row(row)


def update_user(
    db_path: Any,
    user_id: int,
    *,
    name: Optional[str] = None,
    relation: Optional[str] = None,
) -> Optional[dict]:
    fields: list[str] = []
    values: list[Any] = []
    if name is not None:
        fields.append("name = ?")
        values.append(name)
    if relation is not None:
        fields.append("relation = ?")
        values.append(relation)
    if not fields:
        return get_user(db_path, user_id)
    fields.append("updated_at = ?")
    values.append(now_iso())
    values.append(int(user_id))
    with connection(db_path) as conn:
        conn.execute(f"UPDATE users SET {', '.join(fields)} WHERE id = ?", values)
        row = conn.execute("SELECT * FROM users WHERE id = ?", (int(user_id),)).fetchone()
    return _user_from_row(row) if row else None


# ---------------------------------------------------------------------------
# 药品
# ---------------------------------------------------------------------------
def list_medicines(db_path: Any, user_id: int = DEFAULT_USER_ID) -> list[dict]:
    """当前用药人的未删除药品。"""
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM medicines WHERE user_id = ? AND deleted_at IS NULL ORDER BY id ASC",
            (int(user_id),),
        ).fetchall()
    return [_medicine_from_row(r) for r in rows]


def list_deleted_medicines(db_path: Any, user_id: int = DEFAULT_USER_ID) -> list[dict]:
    """回收站：当前用药人已软删除的药品，最近删除在前。"""
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM medicines WHERE user_id = ? AND deleted_at IS NOT NULL "
            "ORDER BY deleted_at DESC, id DESC",
            (int(user_id),),
        ).fetchall()
    return [_medicine_from_row(r) for r in rows]


def list_all_medicines(db_path: Any) -> list[dict]:
    """调度器用：所有用户、未删除、active 的药品。"""
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM medicines WHERE deleted_at IS NULL AND active = 1 ORDER BY id ASC"
        ).fetchall()
    return [_medicine_from_row(r) for r in rows]


def get_medicine(
    db_path: Any,
    medicine_id: int,
    *,
    user_id: int = DEFAULT_USER_ID,
    include_deleted: bool = False,
) -> Optional[dict]:
    sql = "SELECT * FROM medicines WHERE id = ? AND user_id = ?"
    if not include_deleted:
        sql += " AND deleted_at IS NULL"
    with connection(db_path) as conn:
        row = conn.execute(sql, (int(medicine_id), int(user_id))).fetchone()
    return _medicine_from_row(row) if row else None


def update_medicine(db_path: Any, medicine_id: int, **fields: Any) -> Optional[dict]:
    """更新药品的部分字段（用于启用/停用和后续编辑）。返回更新后的药品，找不到返回 None。"""
    allowed = {"name", "spec", "usage", "times", "active"}
    unknown = set(fields) - allowed
    if unknown:
        raise ValueError("不支持的药品字段：" + ", ".join(sorted(unknown)))
    if not fields:
        return get_medicine(db_path, medicine_id)

    sets: list[str] = []
    values: list[Any] = []
    for key in sorted(fields):
        value = fields[key]
        if key == "times":
            value = json.dumps(list(value or []), ensure_ascii=False)
        elif key == "active":
            value = 1 if value else 0
        sets.append(f"{key} = ?")
        values.append(value)
    values.append(int(medicine_id))

    with connection(db_path) as conn:
        conn.execute(
            f"UPDATE medicines SET {', '.join(sets)} WHERE id = ? AND deleted_at IS NULL",
            values,
        )
        row = conn.execute(
            "SELECT * FROM medicines WHERE id = ? AND deleted_at IS NULL",
            (int(medicine_id),),
        ).fetchone()
    return _medicine_from_row(row) if row else None


def add_medicine(
    db_path: Any,
    *,
    user_id: int = DEFAULT_USER_ID,
    name: str,
    spec: str = "",
    usage: str = "",
    times: Optional[list[str]] = None,
    active: bool = True,
    created_at: Optional[str] = None,
) -> dict:
    created = created_at or now_iso()
    times_json = json.dumps(list(times or []), ensure_ascii=False)
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO medicines (user_id, name, spec, usage, times, active, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            (int(user_id), name, spec or "", usage or "", times_json, 1 if active else 0, created),
        )
        med_id = cur.lastrowid
        row = conn.execute("SELECT * FROM medicines WHERE id = ?", (med_id,)).fetchone()
    return _medicine_from_row(row)


def delete_medicine(db_path: Any, medicine_id: int, *, user_id: int = DEFAULT_USER_ID) -> int:
    """软删除药品（进回收站）；相关 events 保留（历史记录）。返回删除行数。

    不物理删除、不改 active：恢复时原 id/规格/用法/时间/启停状态都回来。
    """
    with connection(db_path) as conn:
        cur = conn.execute(
            "UPDATE medicines SET deleted_at = ? "
            "WHERE id = ? AND user_id = ? AND deleted_at IS NULL",
            (now_iso(), int(medicine_id), int(user_id)),
        )
    return int(cur.rowcount or 0)


def restore_medicine(db_path: Any, medicine_id: int, *, user_id: int = DEFAULT_USER_ID) -> Optional[dict]:
    """从回收站恢复药品；不存在/不属于当前用药人返回 None。"""
    with connection(db_path) as conn:
        row = conn.execute(
            "SELECT * FROM medicines WHERE id = ? AND user_id = ? AND deleted_at IS NOT NULL",
            (int(medicine_id), int(user_id)),
        ).fetchone()
        if row is None:
            return None
        conn.execute(
            "UPDATE medicines SET deleted_at = NULL WHERE id = ? AND user_id = ?",
            (int(medicine_id), int(user_id)),
        )
        row = conn.execute(
            "SELECT * FROM medicines WHERE id = ? AND user_id = ?",
            (int(medicine_id), int(user_id)),
        ).fetchone()
    return _medicine_from_row(row) if row else None


# ---------------------------------------------------------------------------
# 事件
# ---------------------------------------------------------------------------
def add_event(
    db_path: Any,
    *,
    medicine_id: Optional[int],
    type: str,
    user_id: int = DEFAULT_USER_ID,
    scheduled_at: Optional[str] = None,
    created_at: Optional[str] = None,
) -> dict:
    created = created_at or now_iso()
    with connection(db_path) as conn:
        medicine_name = ""
        if medicine_id is not None:
            row = conn.execute(
                "SELECT name FROM medicines WHERE id = ?", (int(medicine_id),)
            ).fetchone()
            medicine_name = row["name"] if row else ""
        cur = conn.execute(
            "INSERT INTO events (user_id, medicine_id, medicine_name, type, scheduled_at, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (int(user_id), medicine_id, medicine_name, type, scheduled_at, created),
        )
        event_id = cur.lastrowid
        row = conn.execute("SELECT * FROM events WHERE id = ?", (event_id,)).fetchone()
    return _event_from_row(row)


def list_events(db_path: Any, limit: int = 50, *, user_id: int = DEFAULT_USER_ID) -> list[dict]:
    """最新事件在前。"""
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM events WHERE user_id = ? ORDER BY id DESC LIMIT ?",
            (int(user_id), int(limit)),
        ).fetchall()
    return [_event_from_row(r) for r in rows]


def list_today_events(
    db_path: Any,
    date_str: Optional[str] = None,
    limit: int = 50,
    *,
    user_id: int = DEFAULT_USER_ID,
) -> list[dict]:
    """按 created_at 的本地日期筛选（date_str 形如 YYYY-MM-DD）。最新在前。"""
    day = date_str or datetime.now().astimezone().date().isoformat()
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM events WHERE user_id = ? AND substr(created_at, 1, 10) = ? "
            "ORDER BY id DESC LIMIT ?",
            (int(user_id), day, int(limit)),
        ).fetchall()
    return [_event_from_row(r) for r in rows]


def list_events_since(
    db_path: Any,
    since_date: str,
    *,
    user_id: int = DEFAULT_USER_ID,
    limit: int = 10000,
) -> list[dict]:
    """某个本地日期（含）之后的事件，供用药小结统计。"""
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM events WHERE user_id = ? AND substr(created_at, 1, 10) >= ? "
            "ORDER BY id ASC LIMIT ?",
            (int(user_id), since_date, int(limit)),
        ).fetchall()
    return [_event_from_row(r) for r in rows]


# ---------------------------------------------------------------------------
# 人脸识别打卡（与用药 events 分开：识别到人 ≠ 已服用）
# ---------------------------------------------------------------------------
def add_face_checkin(
    db_path: Any,
    *,
    device_id: str,
    face_id: int,
    name: str,
    similarity: float,
) -> dict:
    created_at = now_iso()
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO face_checkins (device_id, face_id, name, similarity, created_at) VALUES (?, ?, ?, ?, ?)",
            (device_id, int(face_id), name, float(similarity), created_at),
        )
        row = conn.execute("SELECT * FROM face_checkins WHERE id = ?", (cur.lastrowid,)).fetchone()
    return _face_checkin_from_row(row)


def list_face_checkins(db_path: Any, limit: int = 20, device_id: Optional[str] = None) -> list[dict]:
    bounded = max(1, min(int(limit), 500))
    with connection(db_path) as conn:
        if device_id:
            rows = conn.execute(
                "SELECT * FROM face_checkins WHERE device_id = ? ORDER BY id DESC LIMIT ?",
                (device_id, bounded),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM face_checkins ORDER BY id DESC LIMIT ?",
                (bounded,),
            ).fetchall()
    return [_face_checkin_from_row(r) for r in rows]


def get_last_face_checkin(db_path: Any, device_id: Optional[str] = None) -> Optional[dict]:
    items = list_face_checkins(db_path, limit=1, device_id=device_id)
    return items[0] if items else None


# ---------------------------------------------------------------------------
# 设备状态
# ---------------------------------------------------------------------------
def get_device_state(db_path: Any, device_id: str = DEVICE_ID_DEFAULT) -> Optional[dict]:
    with connection(db_path) as conn:
        row = conn.execute("SELECT * FROM device_state WHERE device_id = ?", (device_id,)).fetchone()
    return _device_from_row(row) if row else None


def set_device_state(
    db_path: Any,
    device_id: str,
    *,
    lid: Optional[str] = None,
    online: Optional[bool] = None,
    last_seen: Optional[str] = None,
) -> dict:
    """部分更新设备状态；设备不存在则自动建一行（默认为 closed/offline）。"""
    fields: list[str] = []
    values: list[Any] = []
    if lid is not None:
        fields.append("lid = ?")
        values.append(lid)
    if online is not None:
        fields.append("online = ?")
        values.append(1 if online else 0)
    if last_seen is not None:
        fields.append("last_seen = ?")
        values.append(last_seen)
    with connection(db_path) as conn:
        conn.execute(
            "INSERT OR IGNORE INTO device_state (device_id, lid, online, last_seen) VALUES (?, 'closed', 0, ?)",
            (device_id, now_iso()),
        )
        if fields:
            conn.execute(
                f"UPDATE device_state SET {', '.join(fields)} WHERE device_id = ?",
                (*values, device_id),
            )
        row = conn.execute("SELECT * FROM device_state WHERE device_id = ?", (device_id,)).fetchone()
    return _device_from_row(row)


# ---------------------------------------------------------------------------
# 设备命令队列（开盖指令）
# ---------------------------------------------------------------------------
def add_command(
    db_path: Any,
    *,
    device_id: str = DEVICE_ID_DEFAULT,
    user_id: int = DEFAULT_USER_ID,
    cmd: str = "open",
    reason: Optional[str] = None,
    medicine_id: Optional[int] = None,
    created_at: Optional[str] = None,
) -> dict:
    created = created_at or now_iso()
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO commands (device_id, user_id, cmd, status, reason, medicine_id, created_at) "
            "VALUES (?, ?, ?, 'pending', ?, ?, ?)",
            (device_id, int(user_id), cmd, reason, medicine_id, created),
        )
        cmd_id = cur.lastrowid
        row = conn.execute("SELECT * FROM commands WHERE id = ?", (cmd_id,)).fetchone()
    return _command_from_row(row)


def claim_next_command(db_path: Any, device_id: str = DEVICE_ID_DEFAULT) -> Optional[dict]:
    """取最老的一条 pending 命令并标记为 delivered；没有则返回 None。

    用 BEGIN IMMEDIATE 保证多个轮询者（mock 循环 / S3 真机）不会拿到同一条命令。
    """
    conn = _connect(db_path)
    try:
        conn.execute("BEGIN IMMEDIATE")
        row = conn.execute(
            "SELECT * FROM commands WHERE device_id = ? AND status = 'pending' ORDER BY id ASC LIMIT 1",
            (device_id,),
        ).fetchone()
        if row is None:
            conn.execute("COMMIT")
            return None
        delivered_at = now_iso()
        cur = conn.execute(
            "UPDATE commands SET status = 'delivered', delivered_at = ? WHERE id = ? AND status = 'pending'",
            (delivered_at, row["id"]),
        )
        conn.execute("COMMIT")
        if not cur.rowcount:
            return None
        result = _command_from_row(row)
        result["status"] = "delivered"
        result["delivered_at"] = delivered_at
        return result
    except Exception:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        conn.close()


def get_latest_open_user(db_path: Any, device_id: str = DEVICE_ID_DEFAULT) -> Optional[int]:
    """最近一条已下发的 open 命令对应的用药人，用于真实设备 opened 事件归属。"""
    with connection(db_path) as conn:
        row = conn.execute(
            "SELECT user_id FROM commands WHERE device_id = ? AND cmd = 'open' "
            "AND status IN ('delivered', 'done') ORDER BY id DESC LIMIT 1",
            (device_id,),
        ).fetchone()
    return int(row["user_id"]) if row and row["user_id"] else None


def count_pending_commands(db_path: Any, device_id: str = DEVICE_ID_DEFAULT) -> int:
    with connection(db_path) as conn:
        row = conn.execute(
            "SELECT COUNT(*) AS n FROM commands WHERE device_id = ? AND status = 'pending'",
            (device_id,),
        ).fetchone()
    return int(row["n"])


# ---------------------------------------------------------------------------
# 到点自动提醒（P1：scheduled_reminders）
# ---------------------------------------------------------------------------
def claim_scheduled_reminder(
    db_path: Any,
    *,
    user_id: int = DEFAULT_USER_ID,
    medicine_id: int,
    scheduled_for: str,
    scheduled_time: str,
    text: str,
    created_at: Optional[str] = None,
) -> Optional[dict]:
    """原子占位一条自动提醒，并在同一事务写入一条 events.type=reminder。

    - 唯一键 (medicine_id, scheduled_for)：同一药品同一分钟只允许一条；已有记录（pending 或 acked）
      时返回 None，且不会写 event、不会调用 TTS（调用方只在返回非 None 时才合成音频）。
    - 提醒行与 reminder 事件同事务落库：即使随后 TTS 失败/进程退出，文本提醒与事件也不会漏。
    - 先占位再合成，避免并发/重复检查时对真实 TokenHub 重复调用。
    """
    created = created_at or now_iso()
    conn = _connect(db_path)
    try:
        conn.execute("BEGIN IMMEDIATE")
        cur = conn.execute(
            "INSERT OR IGNORE INTO scheduled_reminders "
            "(user_id, medicine_id, scheduled_for, scheduled_time, text, audio_url, status, created_at) "
            "VALUES (?, ?, ?, ?, ?, NULL, 'pending', ?)",
            (int(user_id), int(medicine_id), scheduled_for, scheduled_time, text, created),
        )
        if not cur.rowcount:
            conn.execute("COMMIT")
            return None
        reminder_id = cur.lastrowid
        conn.execute(
            "INSERT INTO events (user_id, medicine_id, medicine_name, type, scheduled_at, created_at) "
            "VALUES (?, ?, COALESCE((SELECT name FROM medicines WHERE id = ?), ''), 'reminder', ?, ?)",
            (int(user_id), int(medicine_id), int(medicine_id), scheduled_for, created),
        )
        row = conn.execute("SELECT * FROM scheduled_reminders WHERE id = ?", (reminder_id,)).fetchone()
        conn.execute("COMMIT")
    except Exception:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        conn.close()
    return _scheduled_reminder_from_row(row)


def set_scheduled_reminder_audio(db_path: Any, reminder_id: int, audio_url: str) -> int:
    """TTS 成功后回填 audio_url；返回更新行数。"""
    with connection(db_path) as conn:
        cur = conn.execute(
            "UPDATE scheduled_reminders SET audio_url = ? WHERE id = ?",
            (audio_url, int(reminder_id)),
        )
    return int(cur.rowcount or 0)


def ack_scheduled_reminder(
    db_path: Any,
    reminder_id: int,
    *,
    acked_at: Optional[str] = None,
) -> Optional[dict]:
    """确认提醒：pending → acked，写入 acked_at。

    - 不存在：返回 None（接口层返回 404）；
    - 已是 acked：幂等返回原行，不覆盖首次 acked_at（接口层返回 200）。
    """
    with connection(db_path) as conn:
        conn.execute(
            "UPDATE scheduled_reminders SET status = 'acked', acked_at = ? WHERE id = ? AND status = 'pending'",
            (acked_at or now_iso(), int(reminder_id)),
        )
        row = conn.execute("SELECT * FROM scheduled_reminders WHERE id = ?", (int(reminder_id),)).fetchone()
    return _scheduled_reminder_from_row(row) if row else None


def list_due_reminders(db_path: Any, day: Optional[str] = None, *, user_id: int = DEFAULT_USER_ID) -> list[dict]:
    """当天（本地日期 YYYY-MM-DD，默认本机今天）status=pending 的自动提醒，按计划时间升序。

    返回字段在表字段之外附带药品当前名称 name（药品已删除时为空字符串）。
    只查询 scheduled_reminders，不触碰既有 events/药品数据。
    """
    target_day = day or datetime.now().astimezone().date().isoformat()
    with connection(db_path) as conn:
        rows = conn.execute(
            """
            SELECT r.*, COALESCE(m.name, '') AS name
            FROM scheduled_reminders AS r
            LEFT JOIN medicines AS m ON m.id = r.medicine_id
            WHERE r.status = 'pending' AND r.user_id = ?
              AND m.deleted_at IS NULL
              AND substr(r.scheduled_for, 1, 10) = ?
            ORDER BY r.scheduled_for ASC, r.scheduled_time ASC, r.id ASC
            """,
            (int(user_id), target_day),
        ).fetchall()
    items: list[dict] = []
    for row in rows:
        item = _scheduled_reminder_from_row(row)
        item["name"] = row["name"] or ""
        items.append(item)
    return items


# ---------------------------------------------------------------------------
# 对话历史（只保存文本，不保存原始音频）
# ---------------------------------------------------------------------------
def add_chat_message(db_path: Any, *, user_id: int, role: str, content: str, created_at: Optional[str] = None) -> dict:
    if role not in ("user", "assistant"):
        raise ValueError("role must be user or assistant")
    created = created_at or now_iso()
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO chat_messages (user_id, role, content, created_at) VALUES (?, ?, ?, ?)",
            (int(user_id), role, content, created),
        )
        row = conn.execute("SELECT * FROM chat_messages WHERE id = ?", (cur.lastrowid,)).fetchone()
    return _chat_from_row(row)


def list_chat_messages(db_path: Any, *, user_id: int = DEFAULT_USER_ID, limit: int = 100) -> list[dict]:
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM (SELECT * FROM chat_messages WHERE user_id = ? ORDER BY id DESC LIMIT ?) "
            "ORDER BY id ASC",
            (int(user_id), int(limit)),
        ).fetchall()
    return [_chat_from_row(r) for r in rows]


def clear_chat_messages(db_path: Any, *, user_id: int = DEFAULT_USER_ID) -> int:
    with connection(db_path) as conn:
        cur = conn.execute("DELETE FROM chat_messages WHERE user_id = ?", (int(user_id),))
    return int(cur.rowcount or 0)
