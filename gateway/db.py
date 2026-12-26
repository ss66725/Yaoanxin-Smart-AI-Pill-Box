"""SQLite 存储层（仅用 Python 标准库 sqlite3）。

设计要点：
- 每个函数显式接收 db_path，不持有模块级连接，线程安全交给 SQLite 自身（WAL + busy_timeout）。
- 表：medicines / events / device_state / commands（见 API_CONTRACT.md）。
- P1 增强表 scheduled_reminders：到点自动提醒（pending/acked），不修改既有表结构；
  旧库启动时由 `CREATE TABLE IF NOT EXISTS` 自动补建。
- 三仓舵机/环境/幂等表：servo_states、environment_readings、environment_alerts、device_requests；
  commands 另补 payload 列（旧库由 `_ensure_column` 自动 ALTER TABLE 迁移）。
- 时间戳统一用带本地时区偏移的 ISO 8601 字符串，例如 2026-12-23T23:20:00+08:00。
"""
from __future__ import annotations

import json
import sqlite3
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from typing import Any, Iterator, Optional, Sequence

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
    slot       INTEGER NOT NULL DEFAULT 1,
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
    payload      TEXT,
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
    created_at TEXT    NOT NULL,
    source     TEXT    NOT NULL DEFAULT 'text'
);
CREATE TABLE IF NOT EXISTS servo_states (
    device_id  TEXT    NOT NULL,
    slot       INTEGER NOT NULL,
    state      TEXT    NOT NULL DEFAULT 'closed' CHECK (state IN ('open', 'closed')),
    angle      INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT    NOT NULL,
    PRIMARY KEY (device_id, slot)
);
CREATE TABLE IF NOT EXISTS environment_readings (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id    TEXT    NOT NULL,
    temp_c       REAL    NOT NULL,
    humidity_pct REAL    NOT NULL,
    created_at   TEXT    NOT NULL
);
CREATE TABLE IF NOT EXISTS environment_alerts (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id    TEXT    NOT NULL,
    kind         TEXT    NOT NULL CHECK (kind IN ('alert', 'recovered')),
    temp_c       REAL,
    humidity_pct REAL,
    reasons      TEXT    NOT NULL DEFAULT '[]',
    created_at   TEXT    NOT NULL
);
CREATE TABLE IF NOT EXISTS device_requests (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id  TEXT    NOT NULL,
    request_id TEXT    NOT NULL,
    kind       TEXT    NOT NULL DEFAULT 'confirm_taken',
    response   TEXT    NOT NULL,
    created_at TEXT    NOT NULL,
    UNIQUE (device_id, request_id)
);
CREATE TABLE IF NOT EXISTS slot_names (
    slot       INTEGER PRIMARY KEY,
    name       TEXT    NOT NULL,
    updated_at TEXT    NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_events_created_at ON events (created_at);
CREATE INDEX IF NOT EXISTS idx_commands_pending ON commands (device_id, status, id);
CREATE INDEX IF NOT EXISTS idx_scheduled_reminders_due ON scheduled_reminders (status, scheduled_for);
CREATE INDEX IF NOT EXISTS idx_face_checkins_created_at ON face_checkins (created_at);
CREATE INDEX IF NOT EXISTS idx_chat_messages_user ON chat_messages (user_id, id);
CREATE INDEX IF NOT EXISTS idx_environment_readings_device ON environment_readings (device_id, id);
CREATE INDEX IF NOT EXISTS idx_environment_alerts_device ON environment_alerts (device_id, id);
"""

DEFAULT_USER_ID = 1
DEFAULT_USER_NAME = "默认用户"
SERVO_SLOTS = (1, 2, 3)
DEFAULT_SLOT_NAMES = {1: "左仓", 2: "中仓", 3: "右仓"}
SLOT_NAME_MAX_CHARS = 20
ENVIRONMENT_ALERT_KINDS = ("alert", "recovered")
# 环境读数可能每 2 秒一条：只保留每台设备最近 N 条（latest 与告警记录不受影响）。
ENVIRONMENT_KEEP_READINGS = 5000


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
    # 药品仓位：1=左仓 / 2=中仓 / 3=右仓。旧数据都迁到 1 号仓（左仓）。
    _ensure_column(conn, "medicines", "slot", "slot INTEGER NOT NULL DEFAULT 1")
    conn.execute("UPDATE medicines SET slot = 1 WHERE slot IS NULL OR slot NOT IN (1, 2, 3)")
    _ensure_column(conn, "events", "user_id", "user_id INTEGER NOT NULL DEFAULT 1")
    _ensure_column(conn, "events", "medicine_name", "medicine_name TEXT NOT NULL DEFAULT ''")
    _ensure_column(conn, "commands", "user_id", "user_id INTEGER NOT NULL DEFAULT 1")
    # v0.3：三仓舵机/语音等命令的附加参数（JSON 文本）；旧库没有这一列，自动补。
    _ensure_column(conn, "commands", "payload", "payload TEXT")
    _ensure_column(conn, "scheduled_reminders", "user_id", "user_id INTEGER NOT NULL DEFAULT 1")
    # v0.3：聊天来源（text=手机文字 / voice=板载语音）。旧记录统一视为 text。
    _ensure_column(conn, "chat_messages", "source", "source TEXT NOT NULL DEFAULT 'text'")
    conn.execute("UPDATE chat_messages SET source = 'text' WHERE source IS NULL OR source = ''")
    now = now_iso()
    for slot, default_name in DEFAULT_SLOT_NAMES.items():
        conn.execute(
            "INSERT OR IGNORE INTO slot_names (slot, name, updated_at) VALUES (?, ?, ?)",
            (int(slot), default_name, now),
        )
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
    keys = row.keys()
    source = row["source"] if "source" in keys and row["source"] else "text"
    return {
        "id": row["id"],
        "user_id": row["user_id"],
        "role": row["role"],
        "content": row["content"],
        "created_at": row["created_at"],
        "source": source,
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
        "slot": _slot_or_default(row["slot"] if "slot" in row.keys() else 1),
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
        "payload": _parse_payload(row["payload"]) if "payload" in row.keys() else None,
        "created_at": row["created_at"],
        "delivered_at": row["delivered_at"],
    }


def _parse_payload(raw: Any) -> Optional[dict]:
    """commands.payload 是 JSON 文本；NULL/损坏/非对象一律当作“没有附加参数”。"""
    if raw is None:
        return None
    if isinstance(raw, dict):
        return dict(raw)
    try:
        parsed = json.loads(raw)
    except (TypeError, ValueError):
        return None
    return parsed if isinstance(parsed, dict) else None


def _servo_state_from_row(row: sqlite3.Row) -> dict:
    return {
        "device_id": row["device_id"],
        "slot": int(row["slot"]),
        "state": row["state"],
        "angle": int(row["angle"]),
        "updated_at": row["updated_at"],
    }


def _environment_reading_from_row(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "device_id": row["device_id"],
        "temp_c": float(row["temp_c"]),
        "humidity_pct": float(row["humidity_pct"]),
        "created_at": row["created_at"],
    }


def _environment_alert_from_row(row: sqlite3.Row) -> dict:
    try:
        reasons = json.loads(row["reasons"] or "[]")
    except (TypeError, ValueError):
        reasons = []
    if not isinstance(reasons, list):
        reasons = []
    kind = row["kind"]
    reason_texts = [str(item) for item in reasons]
    # message 只是给页面直接显示用的合并文案：告警带原因，恢复固定一句。
    message = "；".join(reason_texts) if kind == "alert" and reason_texts else (
        "环境已恢复正常" if kind == "recovered" else "环境超出设定范围"
    )
    return {
        "id": row["id"],
        "device_id": row["device_id"],
        "kind": kind,
        "temp_c": None if row["temp_c"] is None else float(row["temp_c"]),
        "humidity_pct": None if row["humidity_pct"] is None else float(row["humidity_pct"]),
        "reasons": reason_texts,
        "message": message,
        "created_at": row["created_at"],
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
    allowed = {"name", "spec", "usage", "times", "active", "slot"}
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
        elif key == "slot":
            value = int(value)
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
    slot: int = 1,
    created_at: Optional[str] = None,
) -> dict:
    created = created_at or now_iso()
    times_json = json.dumps(list(times or []), ensure_ascii=False)
    slot_no = _slot_or_default(slot)
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO medicines (user_id, slot, name, spec, usage, times, active, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (int(user_id), slot_no, name, spec or "", usage or "", times_json, 1 if active else 0, created),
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


def _slot_or_default(raw: Any) -> int:
    """归一化仓位编号：只接受 1/2/3，其余回落到 1 号仓。"""
    try:
        value = int(raw)
    except (TypeError, ValueError):
        return 1
    if isinstance(raw, bool) or value not in SERVO_SLOTS:
        return 1
    return value


def get_slot_names(db_path: Any) -> dict[int, str]:
    """读取全局仓位名称；缺失/空值用默认（左仓/中仓/右仓）兜底。"""
    names = dict(DEFAULT_SLOT_NAMES)
    with connection(db_path) as conn:
        rows = conn.execute("SELECT slot, name FROM slot_names").fetchall()
    for row in rows:
        try:
            slot = int(row["slot"])
        except (TypeError, ValueError):
            continue
        if slot not in names:
            continue
        name = str(row["name"] or "").strip()
        if name:
            names[slot] = name[:SLOT_NAME_MAX_CHARS]
    return names


def set_slot_names(db_path: Any, names: dict[int, str]) -> dict[int, str]:
    """整体保存 1/2/3 三个仓位的名称（调用方已完成校验）。"""
    cleaned: dict[int, str] = {}
    for slot in SERVO_SLOTS:
        name = str((names or {}).get(slot) or "").strip()
        if not name:
            name = DEFAULT_SLOT_NAMES[slot]
        cleaned[int(slot)] = name[:SLOT_NAME_MAX_CHARS]
    stamp = now_iso()
    with connection(db_path) as conn:
        for slot, name in cleaned.items():
            conn.execute(
                "INSERT INTO slot_names (slot, name, updated_at) VALUES (?, ?, ?) "
                "ON CONFLICT(slot) DO UPDATE SET name = excluded.name, updated_at = excluded.updated_at",
                (slot, name, stamp),
            )
    return get_slot_names(db_path)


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
    payload: Optional[dict] = None,
    created_at: Optional[str] = None,
) -> dict:
    """入队一条设备命令；payload 是给舵机等命令用的附加参数（存 JSON 文本）。"""
    created = created_at or now_iso()
    payload_json = json.dumps(payload, ensure_ascii=False, sort_keys=True) if payload is not None else None
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO commands (device_id, user_id, cmd, status, reason, medicine_id, payload, created_at) "
            "VALUES (?, ?, ?, 'pending', ?, ?, ?, ?)",
            (device_id, int(user_id), cmd, reason, medicine_id, payload_json, created),
        )
        cmd_id = cur.lastrowid
        row = conn.execute("SELECT * FROM commands WHERE id = ?", (cmd_id,)).fetchone()
    return _command_from_row(row)


def claim_next_command(
    db_path: Any,
    device_id: str = DEVICE_ID_DEFAULT,
    *,
    only_cmds: Optional[Sequence[Any]] = None,
) -> Optional[dict]:
    """取最老的一条 pending 命令并标记为 delivered；没有则返回 None。

    用 BEGIN IMMEDIATE 保证多个轮询者（mock 循环 / S3 真机）不会拿到同一条命令。
    only_cmds 限定只领取某些 cmd（mock 设备传 ("open",)，避免吞掉舵机等命令）。
    """
    where = "device_id = ? AND status = 'pending'"
    params: list[Any] = [device_id]
    cmds = tuple(str(item) for item in (only_cmds or ()) if str(item or "").strip())
    if cmds:
        where += " AND cmd IN (" + ", ".join("?" for _ in cmds) + ")"
        params.extend(cmds)
    conn = _connect(db_path)
    try:
        conn.execute("BEGIN IMMEDIATE")
        row = conn.execute(
            f"SELECT * FROM commands WHERE {where} ORDER BY id ASC LIMIT 1",
            tuple(params),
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


def list_pending_scheduled_reminders(db_path: Any, *, user_id: Optional[int] = None) -> list[dict]:
    """全部 pending 的自动提醒（不限于当天），按计划时间升序；供超时漏服检查用。"""
    with connection(db_path) as conn:
        if user_id is None:
            rows = conn.execute(
                """
                SELECT r.*, COALESCE(m.name, '') AS name
                FROM scheduled_reminders AS r
                LEFT JOIN medicines AS m ON m.id = r.medicine_id
                WHERE r.status = 'pending'
                ORDER BY r.scheduled_for ASC, r.id ASC
                """
            ).fetchall()
        else:
            rows = conn.execute(
                """
                SELECT r.*, COALESCE(m.name, '') AS name
                FROM scheduled_reminders AS r
                LEFT JOIN medicines AS m ON m.id = r.medicine_id
                WHERE r.status = 'pending' AND r.user_id = ?
                ORDER BY r.scheduled_for ASC, r.id ASC
                """,
                (int(user_id),),
            ).fetchall()
    items: list[dict] = []
    for row in rows:
        item = _scheduled_reminder_from_row(row)
        item["name"] = row["name"] or ""
        items.append(item)
    return items


def mark_scheduled_reminder_missed(
    db_path: Any,
    reminder_id: int,
    *,
    missed_at: Optional[str] = None,
) -> Optional[dict]:
    """把超过宽限时间仍未确认的 pending 提醒记为漏服。

    同一事务内：写一条 events.type=missed（scheduled_at=原计划时间）+ 把提醒置为 acked
    （status 只有 pending/acked 两种，acked_at 记为漏服判定时间）。已 acked 或不存在的
    提醒返回 None（不会重复写 missed 事件）。
    """
    stamp = missed_at or now_iso()
    conn = _connect(db_path)
    try:
        conn.execute("BEGIN IMMEDIATE")
        row = conn.execute("SELECT * FROM scheduled_reminders WHERE id = ?", (int(reminder_id),)).fetchone()
        if row is None or row["status"] != "pending":
            conn.execute("COMMIT")
            return None
        cur = conn.execute(
            "INSERT INTO events (user_id, medicine_id, medicine_name, type, scheduled_at, created_at) "
            "VALUES (?, ?, COALESCE((SELECT name FROM medicines WHERE id = ?), ''), 'missed', ?, ?)",
            (int(row["user_id"]), row["medicine_id"], int(row["medicine_id"]), row["scheduled_for"], stamp),
        )
        event_row = conn.execute("SELECT * FROM events WHERE id = ?", (cur.lastrowid,)).fetchone()
        conn.execute(
            "UPDATE scheduled_reminders SET status = 'acked', acked_at = ? WHERE id = ? AND status = 'pending'",
            (stamp, int(reminder_id)),
        )
        conn.execute("COMMIT")
        return _event_from_row(event_row)
    except Exception:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# 三仓舵机状态（左/中/右独立；设备上报，非命令）
# ---------------------------------------------------------------------------
def upsert_servo_state(
    db_path: Any,
    *,
    device_id: str,
    slot: int,
    state: str,
    angle: int,
    updated_at: Optional[str] = None,
) -> dict:
    """按 (device_id, slot) 覆盖写入舵机状态；未上报的仓不写入（由接口层补默认值）。"""
    if state not in ("open", "closed"):
        raise ValueError("舵机状态只能是 open 或 closed")
    stamp = updated_at or now_iso()
    with connection(db_path) as conn:
        conn.execute(
            "INSERT OR REPLACE INTO servo_states (device_id, slot, state, angle, updated_at) "
            "VALUES (?, ?, ?, ?, ?)",
            (device_id, int(slot), state, int(angle), stamp),
        )
        row = conn.execute(
            "SELECT * FROM servo_states WHERE device_id = ? AND slot = ?",
            (device_id, int(slot)),
        ).fetchone()
    return _servo_state_from_row(row)


def list_servo_states(db_path: Any, device_id: str = DEVICE_ID_DEFAULT) -> dict[int, dict]:
    """该设备已上报的舵机状态，按 slot 索引（可能不足 3 条）。"""
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM servo_states WHERE device_id = ? ORDER BY slot ASC",
            (device_id,),
        ).fetchall()
    return {int(row["slot"]): _servo_state_from_row(row) for row in rows}


# ---------------------------------------------------------------------------
# 环境（DHT11 温湿度）：读数 + 阈值告警状态迁移
# ---------------------------------------------------------------------------
def add_environment_reading(
    db_path: Any,
    *,
    device_id: str,
    temp_c: float,
    humidity_pct: float,
    created_at: Optional[str] = None,
    keep: int = ENVIRONMENT_KEEP_READINGS,
) -> dict:
    """写一条读数，并只保留该设备最近 keep 条（避免 2 秒一条把库撑大）。"""
    created = created_at or now_iso()
    try:
        bounded = max(1, int(keep))
    except (TypeError, ValueError):
        bounded = ENVIRONMENT_KEEP_READINGS
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO environment_readings (device_id, temp_c, humidity_pct, created_at) VALUES (?, ?, ?, ?)",
            (device_id, float(temp_c), float(humidity_pct), created),
        )
        row = conn.execute("SELECT * FROM environment_readings WHERE id = ?", (cur.lastrowid,)).fetchone()
        conn.execute(
            "DELETE FROM environment_readings WHERE device_id = ? AND id NOT IN "
            "(SELECT id FROM environment_readings WHERE device_id = ? ORDER BY id DESC LIMIT ?)",
            (device_id, device_id, bounded),
        )
    return _environment_reading_from_row(row)


def get_latest_environment_reading(db_path: Any, device_id: str = DEVICE_ID_DEFAULT) -> Optional[dict]:
    with connection(db_path) as conn:
        row = conn.execute(
            "SELECT * FROM environment_readings WHERE device_id = ? ORDER BY id DESC LIMIT 1",
            (device_id,),
        ).fetchone()
    return _environment_reading_from_row(row) if row else None


def add_environment_alert(
    db_path: Any,
    *,
    device_id: str,
    kind: str,
    temp_c: Optional[float] = None,
    humidity_pct: Optional[float] = None,
    reasons: Optional[Sequence[str]] = None,
    created_at: Optional[str] = None,
) -> dict:
    """写一条状态迁移记录：kind="alert" 进入告警，kind="recovered" 恢复正常。"""
    if kind not in ENVIRONMENT_ALERT_KINDS:
        raise ValueError("kind 只能是 alert 或 recovered")
    created = created_at or now_iso()
    reasons_json = json.dumps([str(item) for item in (reasons or [])], ensure_ascii=False)
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO environment_alerts (device_id, kind, temp_c, humidity_pct, reasons, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (
                device_id,
                kind,
                None if temp_c is None else float(temp_c),
                None if humidity_pct is None else float(humidity_pct),
                reasons_json,
                created,
            ),
        )
        row = conn.execute("SELECT * FROM environment_alerts WHERE id = ?", (cur.lastrowid,)).fetchone()
    return _environment_alert_from_row(row)


def get_last_environment_alert(db_path: Any, device_id: str = DEVICE_ID_DEFAULT) -> Optional[dict]:
    """最近一条状态迁移；kind="alert" 表示当前处于告警中。"""
    with connection(db_path) as conn:
        row = conn.execute(
            "SELECT * FROM environment_alerts WHERE device_id = ? ORDER BY id DESC LIMIT 1",
            (device_id,),
        ).fetchone()
    return _environment_alert_from_row(row) if row else None


def list_environment_alerts(
    db_path: Any,
    *,
    device_id: str = DEVICE_ID_DEFAULT,
    limit: int = 20,
) -> list[dict]:
    bounded = max(1, min(int(limit), 500))
    with connection(db_path) as conn:
        rows = conn.execute(
            "SELECT * FROM environment_alerts WHERE device_id = ? ORDER BY id DESC LIMIT ?",
            (device_id, bounded),
        ).fetchall()
    return [_environment_alert_from_row(row) for row in rows]


# ---------------------------------------------------------------------------
# 设备请求幂等（按键确认已服用：device_id + request_id 唯一）
# ---------------------------------------------------------------------------
def get_device_request(db_path: Any, device_id: str, request_id: str) -> Optional[dict]:
    """查询已处理过的请求；命中返回当时保存的响应（用于重复请求直接回放）。"""
    with connection(db_path) as conn:
        row = conn.execute(
            "SELECT response FROM device_requests WHERE device_id = ? AND request_id = ?",
            (device_id, request_id),
        ).fetchone()
    if row is None:
        return None
    return _parse_payload(row["response"])


def confirm_taken_once(
    db_path: Any,
    *,
    device_id: str,
    user_id: int = DEFAULT_USER_ID,
    medicine_id: Optional[int] = None,
    medicine_name: str = "",
    scheduled_at: Optional[str] = None,
    reminder_id: Optional[int] = None,
    request_id: Optional[str] = None,
    created_at: Optional[str] = None,
) -> tuple[dict, bool]:
    """在一个事务里完成「写 taken 事件 + 可选 ack 提醒 + request_id 去重登记」。

    返回 (response, duplicate)：duplicate=True 表示这次是重复请求，没有写事件，
    直接回放首次的响应。request_id 为空时不做去重（每次都写事件）。
    """
    created = created_at or now_iso()
    conn = _connect(db_path)
    try:
        conn.execute("BEGIN IMMEDIATE")
        if request_id:
            existing = conn.execute(
                "SELECT response FROM device_requests WHERE device_id = ? AND request_id = ?",
                (device_id, request_id),
            ).fetchone()
            if existing is not None:
                conn.execute("COMMIT")
                payload = _parse_payload(existing["response"])
                if payload is not None:
                    return payload, True
                # 响应损坏（不应发生）：继续按新请求处理，避免把坏数据回放给板子
        name = medicine_name or ""
        if medicine_id is not None and not name:
            row = conn.execute("SELECT name FROM medicines WHERE id = ?", (int(medicine_id),)).fetchone()
            name = row["name"] if row else ""
        cur = conn.execute(
            "INSERT INTO events (user_id, medicine_id, medicine_name, type, scheduled_at, created_at) "
            "VALUES (?, ?, ?, 'taken', ?, ?)",
            (int(user_id), medicine_id, name, scheduled_at, created),
        )
        event_row = conn.execute("SELECT * FROM events WHERE id = ?", (cur.lastrowid,)).fetchone()
        if reminder_id is not None:
            conn.execute(
                "UPDATE scheduled_reminders SET status = 'acked', acked_at = ? "
                "WHERE id = ? AND status = 'pending'",
                (created, int(reminder_id)),
            )
        label = name or (f"药品 #{int(medicine_id)}" if medicine_id is not None else "未指定药品")
        message = f"已记录服药：{label}"
        if reminder_id is not None:
            message += "（到点提醒已确认）"
        response = {
            "ok": True,
            "item": _event_from_row(event_row),
            "medicine_id": int(medicine_id) if medicine_id is not None else None,
            "medicine_name": name,
            "message": message,
        }
        if request_id:
            conn.execute(
                "INSERT OR IGNORE INTO device_requests (device_id, request_id, kind, response, created_at) "
                "VALUES (?, ?, 'confirm_taken', ?, ?)",
                (device_id, request_id, json.dumps(response, ensure_ascii=False), created),
            )
        conn.execute("COMMIT")
    except Exception:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        conn.close()
    return response, False


# ---------------------------------------------------------------------------
# 对话历史（只保存文本，不保存原始音频）
# ---------------------------------------------------------------------------
def add_chat_message(
    db_path: Any,
    *,
    user_id: int,
    role: str,
    content: str,
    created_at: Optional[str] = None,
    source: str = "text",
) -> dict:
    if role not in ("user", "assistant"):
        raise ValueError("role must be user or assistant")
    if source not in ("text", "voice"):
        raise ValueError("source must be text or voice")
    created = created_at or now_iso()
    with connection(db_path) as conn:
        cur = conn.execute(
            "INSERT INTO chat_messages (user_id, role, content, created_at, source) VALUES (?, ?, ?, ?, ?)",
            (int(user_id), role, content, created, source),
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
