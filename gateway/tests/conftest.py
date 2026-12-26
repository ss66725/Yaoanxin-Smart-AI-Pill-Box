"""pytest 公共配置：所有测试强制走本地 mock，不访问外网、不使用 .env 里的真实 Key。

注意：环境变量必须在 `import app` 之前设置好（app 模块导入时会读取 .env 并创建默认 app）。
"""
from __future__ import annotations

import atexit
import os
import shutil
import sys
import tempfile
import uuid
from contextlib import contextmanager
from pathlib import Path

import pytest

GATEWAY_DIR = Path(__file__).resolve().parents[1]
if str(GATEWAY_DIR) not in sys.path:
    sys.path.insert(0, str(GATEWAY_DIR))


def _writable_dir(path: Path) -> bool:
    """真实地建一个临时子目录再删掉，确认该目录可写（仅 isdir 不够）。"""
    try:
        path.mkdir(parents=True, exist_ok=True)
        probe = path / f".write_probe_{os.getpid()}_{uuid.uuid4().hex[:8]}"
        probe.mkdir()
        probe.rmdir()
        return True
    except OSError:
        return False


def _safe_temp_root() -> Path:
    """选一个可写、且不在 medbox-gateway 源码目录里的临时根目录。

    某些环境（Git Bash 的 TMP=/tmp Windows Python 不认；或 AppData\\Temp 对当前进程不可写）
    会让 tempfile.gettempdir() 退回当前目录，甚至让 tempfile.mkdtemp 反复重试。
    因此这里逐个探测可写性：系统临时目录优先，其次仓库根的 .tmp（沙箱内通常可写）。
    """
    candidates: list[Path] = []
    env_root = os.environ.get("MEDBOX_TEST_TMP")
    if env_root:
        candidates.append(Path(env_root))
    if os.name == "nt":
        local = os.environ.get("LOCALAPPDATA")
        if local:
            candidates.append(Path(local) / "Temp")
        candidates.append(Path.home() / "AppData" / "Local" / "Temp")
    candidates.append(Path(tempfile.gettempdir()))
    candidates.append(GATEWAY_DIR.parent / ".tmp" / "medbox-gateway-tests")
    for cand in candidates:
        try:
            resolved = cand.resolve()
        except OSError:
            continue
        if resolved == GATEWAY_DIR or GATEWAY_DIR in resolved.parents:
            continue
        if _writable_dir(resolved):
            return resolved
    fallback = GATEWAY_DIR.parent / ".tmp" / "medbox-gateway-tests"
    fallback.mkdir(parents=True, exist_ok=True)
    return fallback.resolve()


_TEMP_ROOT = _safe_temp_root()
tempfile.tempdir = str(_TEMP_ROOT)  # 让 pytest 的 tmp_path 也落在仓库之外
_BOOT_DIR = Path(tempfile.mkdtemp(prefix="medbox_tests_boot_", dir=str(_TEMP_ROOT)))
atexit.register(shutil.rmtree, _BOOT_DIR, ignore_errors=True)

# 明确是假占位符（不是任何真实服务的 key），仅用于断言“不会泄露到响应/错误里”。
PLACEHOLDER_KEY = "unit-test-placeholder-not-a-real-key"

os.environ.update(
    {
        "TOKENHUB_MOCK": "1",          # 所有能力走 mock，绝不调用真实 TokenHub
        "MOCK_DEVICE": "1",
        "MOCK_OPEN_SECONDS": "0.25",
        "SEED_DEMO": "0",
        "SAVE_UPLOADS": "0",
        "SCHEDULER_ENABLED": "0",       # 单测默认不启动到点提醒后台循环；调度测试显式开启/直接调函数
        "DB_PATH": str(_BOOT_DIR / "boot.db"),
        # DHT11 阈值钉死成代码默认值：本机 .env 里若写了自定义阈值，也不影响断言
        "ENV_TEMP_MIN_C": "2",
        "ENV_TEMP_MAX_C": "30",
        "ENV_HUMIDITY_MIN_PCT": "20",
        "ENV_HUMIDITY_MAX_PCT": "70",
        # 指向不可达的本地端口：即使某处漏了 mock 标志，也只会立刻失败，不会打到真实服务
        "TOKENHUB_BASE_URL": "http://127.0.0.1:9/v1",
        "TOKENHUB_API_KEY": PLACEHOLDER_KEY,
        # 测试不连真实 ESP32 板子：默认指向不可达的本机回环端口；摄像头相关测试会 monkeypatch httpx.get
        "BOARD_URL": "http://127.0.0.1:9",
        # 本机 .env 可按硬件安装方向写 BOARD_ROTATE=270；测试断言按代码默认 90° 翻正，这里钉死避免受 .env 影响
        "BOARD_ROTATE": "90",
        # 2026-12-26 新增的演示配置也要钉死，避免本机 .env 的 DEVICE_USER_ID=2 /
        # MISSED_GRACE_SECONDS=60 泄漏进单测（load_dotenv 不覆盖已存在变量）。
        "DEVICE_USER_ID": "1",
        "MISSED_GRACE_SECONDS": "600",
        "CONFIRM_SNAPSHOT": "1",
        "SERVO_VOICE": "0",   # 旧单测不需要后台舵机播报命令；专测里用 make_config(servo_voice_enabled=True) 打开
        "SERVO_AUTO": "0",    # 旧单测不自动开/关仓；到点/确认联动测试用 make_config(servo_auto_enabled=True) 打开
        # 置空占住这些变量名，阻止 load_dotenv 把 .env 里的真实分能力 key 读进测试进程
        "TOKENHUB_KEY_LANG": "",
        "TOKENHUB_KEY_VISION": "",
        "TOKENHUB_KEY_ASR": "",
        "TOKENHUB_KEY_TTS": "",
    }
)

from fastapi.testclient import TestClient  # noqa: E402

import app as gateway_app  # noqa: E402
import tokenhub  # noqa: E402


@pytest.fixture(scope="session")
def placeholder_key() -> str:
    return PLACEHOLDER_KEY


@pytest.fixture
def make_config(tmp_path: Path):
    """返回一个工厂：生成隔离的临时 DB / 音频目录 / web 目录 + 全部 mock 的 Config。"""

    def _make(**overrides):
        params = dict(
            base_dir=GATEWAY_DIR,
            db_path=tmp_path / "data" / "test.db",
            audio_dir=tmp_path / "data" / "audio",
            uploads_dir=tmp_path / "data" / "uploads",
            web_dir=tmp_path / "web",
            mock_device=True,
            mock_open_seconds=0.25,
            mock_poll_seconds=0.02,
            seed_demo=False,
            save_uploads=False,
            scheduler_enabled=False,
            tokenhub_mock=True,
            env_voice_alert_enabled=False,   # 环境告警语音默认关闭，避免旧测试里后台线程异步写命令；专测里单独打开
            board_url="http://127.0.0.1:9",   # 测试默认不指向真实板子；需要时用 make_config(board_url=...) 覆盖
        )
        params.update(overrides)
        return gateway_app.Config.from_env(**params)

    return _make


@pytest.fixture
def cfg(make_config):
    return make_config()


@pytest.fixture
def run_gateway():
    """上下文管理器：用给定 Config 启动一个带 lifespan 的 TestClient。"""

    @contextmanager
    def _run(config):
        application = gateway_app.create_app(config)
        with TestClient(application) as client:
            client.gateway_config = config
            yield client

    return _run


@pytest.fixture
def client(cfg, run_gateway):
    with run_gateway(cfg) as c:
        yield c


# 供测试文件直接引用（不打印任何环境变量值）
__all__ = ["GATEWAY_DIR", "PLACEHOLDER_KEY", "gateway_app", "tokenhub"]
