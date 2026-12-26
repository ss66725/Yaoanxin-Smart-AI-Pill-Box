"""TokenHub 调用封装（聊天 / 视觉识药 / ASR / TTS）+ `.env` 读取 + 本地 mock。

约定：
- 真实 HTTP 一律用 httpx，超时 120s；所有异常在这里被捕获并转成 {"ok": False, "error": ...}，
  由上层决定 HTTP 状态码，不把异常直接抛给 App。
- 任何错误文本在返回前都会把 Key 替换成 "***"；本模块不打印任何内容、不记录日志。
- TOKENHUB_MOCK=1 / TokenHubConfig(mock=True) 时完全不联网，返回固定的演示数据。
"""
from __future__ import annotations

import base64
import json
import os
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable, Iterator, Mapping, Optional

import httpx

DEFAULT_BASE_URL = "https://tokenhub.tencentmaas.com/v1"
HTTP_TIMEOUT_SECONDS = 120.0
HTTP_CONNECT_TIMEOUT_SECONDS = 15.0
MAX_AUDIO_DOWNLOAD_BYTES = 20 * 1024 * 1024

VISION_PROMPT = (
    "你是药品标签识别助手。请识别图片中药盒/标签上的药名、规格、用法用量。"
    "只返回 JSON，不要输出任何其它文字，不要使用 Markdown 代码块，格式："
    '{"name":"","spec":"","usage":""}。'
    "看不清、被遮挡或图片中没有的字段必须写 null，禁止猜测、禁止编造。"
)

CHAT_SYSTEM_PROMPT = (
    "你是「AI 智能药盒」的语音助手。请遵守："
    "1) 只做吃药提醒、服药记录、药盒使用等简短交流；回答只用一句口语化中文，不超过 30 字，不要用 Markdown、不要列点。"
    "2) 不做任何疾病诊断，不给出用药剂量、停药、换药或处方建议，不推荐处方药。"
    "3) 涉及具体病情、剂量、药物相互作用或不确定的问题，一律建议咨询医生或药师，必要时提示及时就医。"
    "4) 不要声称能替代医生或药师。"
)

# --- 本地 mock 固定数据（TOKENHUB_MOCK=1 时返回，便于前端/单测离线联调） ------------
MOCK_VISION_MEDICINE = {"name": "阿司匹林肠溶片", "spec": "100mg", "usage": "每日一次，每次1片"}
MOCK_VISION_JSON = json.dumps(MOCK_VISION_MEDICINE, ensure_ascii=False)
MOCK_ASR_TEXT = "该吃药了，阿司匹林一片。"
MOCK_CHAT_REPLY = "（演示模式）我暂时只能做提醒和记录，用药问题请咨询医生或药师。"

# PCM 输出（给 ESP32 MAX98357 直接 I2S 播放）：16-bit 小端、单声道；采样率只支持这三个。
PCM_SAMPLE_RATES = (8000, 16000, 24000)
DEFAULT_TTS_PCM_SAMPLE_RATE = 16000
MOCK_TTS_PCM_SECONDS = 0.6

# 0.6 秒静音 MP3（ffmpeg 生成，16kHz 单声道 24kbps），mock TTS 用它保证 audio_url 可被播放/下载。
MOCK_TTS_MP3_B64 = (
    "SUQzBAAAAAAAI1RTU0UAAAAPAAADTGF2ZjYyLjEyLjEwMgAAAAAAAAAAAAAA//NYwAAAAAAAAAAAAEluZm8AAAAPAAAAEwAACLgA"
    "ISEhISEtLS0tLTk5OTk5RkZGRkZGUlJSUlJeXl5eXmtra2trd3d3d3d3hISEhISQkJCQkJycnJycqampqamptbW1tbXCwsLCws7O"
    "zs7O2tra2tra5+fn5+fz8/Pz8///////AAAAAExhdmM2Mi4yOAAAAAAAAAAAAAAAACQDAAAAAAAAAAi4Tgy+7QAAAAAAAAAAAAAA"
    "//M4xAAAAANIAAAAAExBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xF8AAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANI"
    "AAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEw"
    "MFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4"
    "xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxB"
    "TUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAA"
    "AFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVUxBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV//M4xKAA"
    "AANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
    "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
)


# ---------------------------------------------------------------------------
# 通用小工具
# ---------------------------------------------------------------------------
def normalize_pcm_sample_rate(value: Any) -> int:
    """PCM 采样率只接受 8000/16000/24000；其它值（含非法输入）回落到 16000。"""
    try:
        rate = int(value)
    except (TypeError, ValueError):
        return DEFAULT_TTS_PCM_SAMPLE_RATE
    return rate if rate in PCM_SAMPLE_RATES else DEFAULT_TTS_PCM_SAMPLE_RATE


def mock_pcm_silence(
    sample_rate: Any = DEFAULT_TTS_PCM_SAMPLE_RATE,
    *,
    seconds: float = MOCK_TTS_PCM_SECONDS,
) -> bytes:
    """生成合法的 16-bit 单声道静音 PCM（s16le），供 mock 模式下板子/前端联调。"""
    rate = normalize_pcm_sample_rate(sample_rate)
    try:
        duration = max(0.01, float(seconds))
    except (TypeError, ValueError):
        duration = MOCK_TTS_PCM_SECONDS
    frames = max(1, int(rate * duration))
    return b"\x00\x00" * frames


def env_bool(name: str, default: bool, env: Optional[Mapping[str, str]] = None) -> bool:
    raw = (env if env is not None else os.environ).get(name)
    if raw is None:
        return default
    value = str(raw).strip().lower()
    if value in ("1", "true", "yes", "on", "y"):
        return True
    if value in ("0", "false", "no", "off", "n", ""):
        return False
    return default


def load_dotenv(path: str | os.PathLike, *, env: Optional[dict[str, str]] = None) -> list[str]:
    """极简 `.env` 解析：KEY=VALUE（忽略空行/#注释，去掉成对引号）。

    只填充尚未存在的环境变量（真实环境 / 单测设置的变量优先），返回被写入的键名列表。
    不会打印、记录或返回任何值。
    """
    target = os.environ if env is None else env
    loaded: list[str] = []
    p = Path(path)
    if not p.is_file():
        return loaded
    try:
        lines = p.read_text(encoding="utf-8-sig").splitlines()
    except OSError:
        return loaded
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        if not key or not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", key) or key in target:
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            value = value[1:-1]
        target[key] = value
        loaded.append(key)
    return loaded


# ---------------------------------------------------------------------------
# TokenHub 配置
# ---------------------------------------------------------------------------
@dataclass
class TokenHubConfig:
    base_url: str = DEFAULT_BASE_URL
    api_key: str = ""
    lang_key: str = ""
    vision_key: str = ""
    asr_key: str = ""
    tts_key: str = ""
    lang_model: str = "hy4-flash"
    vision_model: str = "hy4-flash"
    asr_model: str = "hy-asr-3.0"
    tts_model: str = "tenlai-tts-v1.0"
    tts_voice_id: int = 402000
    mock: bool = False

    @classmethod
    def from_env(
        cls,
        env: Optional[Mapping[str, str]] = None,
        *,
        mock: Optional[bool] = None,
    ) -> "TokenHubConfig":
        e = env if env is not None else os.environ

        def get(name: str, default: str = "") -> str:
            value = e.get(name)
            if value is None or str(value).strip() == "":
                return default
            return str(value).strip()

        api_key = get("TOKENHUB_API_KEY")
        try:
            voice_id = int(get("TOKENHUB_TTS_VOICE_ID", "402000"))
        except ValueError:
            voice_id = 402000
        if voice_id <= 0:
            voice_id = 402000
        resolved_mock = env_bool("TOKENHUB_MOCK", False, e) if mock is None else bool(mock)
        return cls(
            base_url=get("TOKENHUB_BASE_URL", DEFAULT_BASE_URL).rstrip("/"),
            api_key=api_key,
            lang_key=get("TOKENHUB_KEY_LANG") or api_key,
            vision_key=get("TOKENHUB_KEY_VISION") or api_key,
            asr_key=get("TOKENHUB_KEY_ASR") or api_key,
            tts_key=get("TOKENHUB_KEY_TTS") or api_key,
            lang_model=get("TOKENHUB_LANG_MODEL", "hy4-flash"),
            vision_model=get("TOKENHUB_VISION_MODEL", "hy4-flash"),
            asr_model=get("TOKENHUB_ASR_MODEL", "hy-asr-3.0"),
            tts_model=get("TOKENHUB_TTS_MODEL", "tenlai-tts-v1.0"),
            tts_voice_id=voice_id,
            mock=resolved_mock,
        )


# ---------------------------------------------------------------------------
# 识药文本 → JSON 解析
# ---------------------------------------------------------------------------
_VISION_KEYS = ("name", "spec", "usage")


def _clean_vision_value(value: Any) -> Optional[str]:
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return str(value)
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text or text.lower() in ("null", "none", "n/a", "na"):
        return None
    return text


def _normalize_vision_obj(obj: Any) -> Optional[dict]:
    if not isinstance(obj, dict):
        return None
    lowered: dict[str, Any] = {}
    for key, value in obj.items():
        if isinstance(key, str):
            lowered[key.strip().lower()] = value
    if not any(k in lowered for k in _VISION_KEYS):
        return None
    return {k: _clean_vision_value(lowered.get(k)) for k in _VISION_KEYS}


def _iter_json_objects(text: str) -> Iterator[str]:
    """扫描文本里平衡的 {...} 片段（正确处理字符串里的花括号与转义）。"""
    n = len(text)
    i = 0
    while i < n:
        if text[i] != "{":
            i += 1
            continue
        depth = 0
        in_string = False
        escaped = False
        j = i
        found_end = -1
        while j < n:
            ch = text[j]
            if in_string:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == '"':
                    in_string = False
            else:
                if ch == '"':
                    in_string = True
                elif ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        found_end = j
                        break
            j += 1
        if found_end != -1:
            yield text[i : found_end + 1]
        i += 1


def _vision_candidates(text: str) -> Iterable[str]:
    stripped = text.strip()
    if stripped:
        yield stripped
    for match in re.finditer(r"```(?:json|JSON)?\s*(.*?)```", text, re.S):
        block = match.group(1).strip()
        if block:
            yield block
    scan_text = text if len(text) <= 50000 else text[:50000]
    yield from _iter_json_objects(scan_text)


def parse_vision_json(text: str) -> Optional[dict]:
    """从模型输出里提取识药 JSON：支持纯 JSON、```json 代码块、夹带解释文字。

    返回 {"name","spec","usage"}（缺省/看不清为 None）；完全解析不出则返回 None。
    """
    if not isinstance(text, str) or not text.strip():
        return None
    seen: set[str] = set()
    for candidate in _vision_candidates(text):
        key = candidate.strip()
        if not key or key in seen:
            continue
        seen.add(key)
        try:
            obj = json.loads(key)
        except (ValueError, TypeError):
            continue
        medicine = _normalize_vision_obj(obj)
        if medicine is not None:
            return medicine
    return None


# ---------------------------------------------------------------------------
# 客户端
# ---------------------------------------------------------------------------
class TokenHubClient:
    def __init__(self, config: Optional[TokenHubConfig] = None):
        self.config = config or TokenHubConfig()
        secrets = {
            self.config.api_key,
            self.config.lang_key,
            self.config.vision_key,
            self.config.asr_key,
            self.config.tts_key,
        }
        # 太短的“key”不做替换，避免把正常文字误伤；真实 key 都很长。
        self._secrets = sorted({s for s in secrets if isinstance(s, str) and len(s) >= 8}, key=len, reverse=True)

    # ---- 基础 ----------------------------------------------------------------
    def redact(self, text: Any) -> str:
        out = text if isinstance(text, str) else str(text)
        for secret in self._secrets:
            if secret in out:
                out = out.replace(secret, "***")
        return out

    def _timeout(self) -> httpx.Timeout:
        return httpx.Timeout(HTTP_TIMEOUT_SECONDS, connect=HTTP_CONNECT_TIMEOUT_SECONDS)

    def _http(self) -> httpx.Client:
        """延迟创建并复用的 HTTP 客户端（同 base URL 长连接）。httpx.Client 可跨线程共享。"""
        client = getattr(self, "_http_client", None)
        if client is None:
            client = httpx.Client(timeout=self._timeout(), follow_redirects=False, trust_env=False)
            self._http_client = client
        return client

    def _post(self, path: str, key: str, payload: dict) -> tuple[Optional[dict], Optional[str]]:
        """POST JSON 到 TokenHub。返回 (data, error)，二者必有其一为 None。"""
        base = (self.config.base_url or DEFAULT_BASE_URL).rstrip("/")
        url = base + path
        if not key:
            return None, "未配置 TokenHub API Key（请检查 .env 的 TOKENHUB_API_KEY 或分能力 key）"
        headers = {
            "Authorization": "Bearer " + key,
            "Content-Type": "application/json",
            "Accept": "application/json",
        }
        try:
            # 复用同一个 httpx.Client（keep-alive）：避免 ASR/chat/TTS 每次调用都新建 TLS 连接。
            resp = self._http().post(url, json=payload, headers=headers)
        except httpx.TimeoutException:
            return None, f"TokenHub 请求超时（{int(HTTP_TIMEOUT_SECONDS)} 秒）"
        except httpx.HTTPError as exc:
            reason = self.redact(f"{type(exc).__name__}: {exc}")[:300]
            return None, f"TokenHub 网络请求失败：{reason}"
        except Exception as exc:  # 防御：任何意外都不能把异常抛给 App
            reason = self.redact(f"{type(exc).__name__}: {exc}")[:300]
            return None, f"TokenHub 调用异常：{reason}"

        if resp.status_code >= 400:
            detail = self.redact(resp.text or "")[:300].replace("\n", " ").replace("\r", " ")
            return None, f"TokenHub 返回 HTTP {resp.status_code}：{detail}"
        try:
            data = resp.json()
        except ValueError:
            return None, "TokenHub 返回的不是合法 JSON"
        if not isinstance(data, dict):
            return None, "TokenHub 返回格式异常"
        return data, None

    @staticmethod
    def _api_error(data: dict) -> Optional[str]:
        """部分网关会用 HTTP 200 + {"error": ...} 返回错误。"""
        err = data.get("error")
        if not err:
            return None
        success_markers = ("choices", "output", "data")
        if any(k in data and data[k] is not None for k in success_markers):
            return None
        try:
            text = json.dumps(err, ensure_ascii=False)
        except (TypeError, ValueError):
            text = str(err)
        return text[:300]

    @staticmethod
    def _extract_chat_content(data: dict) -> Optional[str]:
        choices = data.get("choices")
        if not isinstance(choices, list) or not choices:
            return None
        first = choices[0] if isinstance(choices[0], dict) else {}
        message = first.get("message") if isinstance(first.get("message"), dict) else {}
        content = message.get("content")
        if isinstance(content, list):
            parts = []
            for part in content:
                if isinstance(part, dict) and isinstance(part.get("text"), str):
                    parts.append(part["text"])
                elif isinstance(part, str):
                    parts.append(part)
            content = "".join(parts)
        if content is None:
            return None
        return content if isinstance(content, str) else str(content)

    def _chat_completion(
        self,
        key: str,
        model: str,
        messages: list[dict],
        *,
        max_tokens: int,
        temperature: float,
        extra: Optional[dict] = None,
    ) -> tuple[Optional[str], Optional[str]]:
        payload: dict[str, Any] = {
            "model": model,
            "messages": messages,
            "max_tokens": max_tokens,
            "temperature": temperature,
        }
        if extra:
            payload.update(extra)
        data, error = self._post("/chat/completions", key, payload)
        if error:
            return None, error
        assert data is not None
        api_error = self._api_error(data)
        if api_error:
            return None, f"TokenHub 返回错误：{self.redact(api_error)}"
        content = self._extract_chat_content(data)
        if content is None:
            return None, "TokenHub 返回缺少 choices[0].message.content"
        return content, None

    # ---- 对话（P1） ----------------------------------------------------------
    def chat(self, message: str) -> dict:
        if self.config.mock:
            return {"ok": True, "reply": MOCK_CHAT_REPLY}
        content, error = self._chat_completion(
            self.config.lang_key,
            self.config.lang_model,
            [
                {"role": "system", "content": CHAT_SYSTEM_PROMPT},
                {"role": "user", "content": message},
            ],
            max_tokens=256,
            temperature=0.2,
            # hy4-flash 默认开启 deep thinking(high)；语音助手只需一句话，关掉思考更稳更快。
            # 不关时推理会把 max_tokens 吃光，content 为空 → 语音 502「对话模型返回了空内容」。
            extra={"thinking": {"type": "disabled"}},
        )
        if error:
            return {"ok": False, "error": error}
        reply = (content or "").strip()
        if not reply:
            return {"ok": False, "error": "对话模型返回了空内容"}
        return {"ok": True, "reply": reply}

    # ---- 视觉识药 ------------------------------------------------------------
    def vision(self, image_bytes: bytes, mime: str) -> dict:
        """返回 {"ok": True, "raw": 原始文本, "medicine": {...}} 或 {"ok": False, "error", "raw"}。"""
        if self.config.mock:
            return {"ok": True, "raw": MOCK_VISION_JSON, "medicine": dict(MOCK_VISION_MEDICINE)}
        data_url = f"data:{mime};base64,{base64.b64encode(image_bytes).decode('ascii')}"
        content: list[dict] = [
            {"type": "text", "text": VISION_PROMPT},
            {"type": "image_url", "image_url": {"url": data_url}},
        ]
        raw, error = self._chat_completion(
            self.config.vision_key,
            self.config.vision_model,
            [{"role": "user", "content": content}],
            max_tokens=512,
            temperature=0,
        )
        if error:
            return {"ok": False, "error": error, "raw": ""}
        raw = raw or ""
        if not raw.strip():
            return {"ok": False, "error": "视觉模型返回了空内容", "raw": raw}
        medicine = parse_vision_json(raw)
        if medicine is None:
            return {
                "ok": False,
                "error": "无法从模型输出中解析出识药 JSON（请重试或手动填写）",
                "raw": raw,
            }
        return {"ok": True, "raw": raw, "medicine": medicine}

    # ---- 语音识别（ASR） ------------------------------------------------------
    def asr(self, audio_bytes: bytes, ext: str) -> dict:
        ext = (ext or "").lower().lstrip(".")
        if self.config.mock:
            return {"ok": True, "text": MOCK_ASR_TEXT}
        payload = {
            "model": self.config.asr_model,
            "source_type": 1,
            "data": base64.b64encode(audio_bytes).decode("ascii"),
            "data_len": len(audio_bytes),
            "voice_encode_format": ext,
        }
        data, error = self._post("/tenlai/asrproxy/hy/sentence_recognition", self.config.asr_key, payload)
        if error:
            return {"ok": False, "error": error}
        assert data is not None
        api_error = self._api_error(data)
        if api_error:
            return {"ok": False, "error": f"TokenHub 返回错误：{self.redact(api_error)}"}
        output = data.get("output")
        if not isinstance(output, dict) or "text" not in output:
            return {"ok": False, "error": "ASR 返回格式异常：缺少 output.text"}
        text = output.get("text")
        if text is None:
            return {"ok": True, "text": ""}
        if not isinstance(text, str):
            text = str(text)
        return {"ok": True, "text": text.strip()}

    # ---- 语音合成（TTS） ------------------------------------------------------
    def tts(self, text: str, voice_id: Optional[int] = None) -> dict:
        """返回 {"ok": True, "audio": bytes} 或 {"ok": False, "error": ...}。"""
        if self.config.mock:
            return {"ok": True, "audio": base64.b64decode(MOCK_TTS_MP3_B64)}
        try:
            vid = int(voice_id if voice_id is not None else self.config.tts_voice_id)
        except (TypeError, ValueError):
            vid = self.config.tts_voice_id
        payload = {
            "model": self.config.tts_model,
            "text": text,
            "voice_setting": {"voice_id": vid, "speed": 1, "volume": 0},
            "audio_setting": {"sample_rate": 16000},
            "output_format": "mp3",
        }
        data, error = self._post("/tenlai/ttsproxy/text_to_voice", self.config.tts_key, payload)
        if error:
            return {"ok": False, "error": error}
        assert data is not None
        api_error = self._api_error(data)
        if api_error:
            return {"ok": False, "error": f"TokenHub 返回错误：{self.redact(api_error)}"}
        body = data.get("data")
        audio_url = body.get("audio_url") if isinstance(body, dict) else None
        if not isinstance(audio_url, str) or not audio_url.strip():
            return {"ok": False, "error": "TTS 返回格式异常：缺少 data.audio_url"}
        audio_url = audio_url.strip()
        if not (audio_url.startswith("https://") or audio_url.startswith("http://")):
            return {"ok": False, "error": "TTS 返回的 audio_url 不是 http(s) 地址"}
        audio, download_error = self._download(audio_url)
        if download_error:
            return {"ok": False, "error": download_error}
        return {"ok": True, "audio": audio}

    # ---- 语音合成（PCM，给 ESP32 MAX98357 直接播放） ------------------------------
    def tts_pcm(
        self,
        text: str,
        voice_id: Optional[int] = None,
        sample_rate: Any = DEFAULT_TTS_PCM_SAMPLE_RATE,
    ) -> dict:
        """请求 output_format="pcm" 的原始音频，返回 {"ok": True, "audio": bytes}。

        与 tts()（mp3 + audio_url 下载）分开：PCM 是裸 16-bit 单声道数据，板子直接喂 I2S。
        上游既可能给 data.audio_url（临时链接），也可能直接给 base64（data.audio），两者都兼容。
        """
        rate = normalize_pcm_sample_rate(sample_rate)
        if self.config.mock:
            return {"ok": True, "audio": mock_pcm_silence(rate)}
        try:
            vid = int(voice_id if voice_id is not None else self.config.tts_voice_id)
        except (TypeError, ValueError):
            vid = self.config.tts_voice_id
        payload = {
            "model": self.config.tts_model,
            "text": text,
            "voice_setting": {"voice_id": vid, "speed": 1, "volume": 0},
            "audio_setting": {"sample_rate": rate},
            "output_format": "pcm",
        }
        data, error = self._post("/tenlai/ttsproxy/text_to_voice", self.config.tts_key, payload)
        if error:
            return {"ok": False, "error": error}
        assert data is not None
        api_error = self._api_error(data)
        if api_error:
            return {"ok": False, "error": f"TokenHub 返回错误：{self.redact(api_error)}"}
        audio, audio_error = self._extract_tts_audio(data)
        if audio_error:
            return {"ok": False, "error": audio_error}
        assert audio is not None
        return {"ok": True, "audio": audio}

    def _extract_tts_audio(self, data: dict) -> tuple[Optional[bytes], Optional[str]]:
        """从 TTS 响应里取音频字节：优先 data.audio_url 下载，其次 data.audio 的 base64。"""
        body = data.get("data")
        audio_url: Any = None
        inline: Optional[str] = None
        if isinstance(body, dict):
            audio_url = body.get("audio_url")
            for key in ("audio", "audio_base64", "audio_data"):
                value = body.get(key)
                if isinstance(value, str) and value.strip():
                    inline = value.strip()
                    break
        if isinstance(audio_url, str) and audio_url.strip():
            url = audio_url.strip()
            if not (url.startswith("https://") or url.startswith("http://")):
                return None, "TTS 返回的 audio_url 不是 http(s) 地址"
            return self._download(url)
        if inline:
            encoded = inline
            if encoded.startswith("data:"):
                _, _, encoded = encoded.partition(",")
            try:
                raw = base64.b64decode(encoded, validate=False)
            except (ValueError, TypeError):
                return None, "TTS 返回的 base64 音频无法解码"
            if not raw:
                return None, "TTS 返回的音频为空"
            if len(raw) > MAX_AUDIO_DOWNLOAD_BYTES:
                return None, "TTS 音频过大，已放弃接收"
            return raw, None
        return None, "TTS 返回格式异常：缺少 data.audio_url 或 data.audio"

    def _download(self, url: str) -> tuple[Optional[bytes], Optional[str]]:
        """下载 TTS 音频（音频地址可能是带签名的临时链接，不发 Authorization）。"""
        try:
            with httpx.Client(timeout=self._timeout(), follow_redirects=True, trust_env=False) as client:
                with client.stream("GET", url) as resp:
                    if resp.status_code >= 400:
                        return None, f"TTS 音频下载失败：HTTP {resp.status_code}"
                    length = resp.headers.get("content-length")
                    if length and length.isdigit() and int(length) > MAX_AUDIO_DOWNLOAD_BYTES:
                        return None, "TTS 音频过大，已放弃下载"
                    chunks: list[bytes] = []
                    total = 0
                    for chunk in resp.iter_bytes():
                        if not chunk:
                            continue
                        total += len(chunk)
                        if total > MAX_AUDIO_DOWNLOAD_BYTES:
                            return None, "TTS 音频过大，已放弃下载"
                        chunks.append(chunk)
        except httpx.TimeoutException:
            return None, f"TTS 音频下载超时（{int(HTTP_TIMEOUT_SECONDS)} 秒）"
        except httpx.HTTPError as exc:
            return None, f"TTS 音频下载失败：{self.redact(type(exc).__name__)}"
        except Exception as exc:
            return None, f"TTS 音频下载异常：{self.redact(type(exc).__name__)}"
        audio = b"".join(chunks)
        if not audio:
            return None, "TTS 音频下载失败：内容为空"
        return audio, None
