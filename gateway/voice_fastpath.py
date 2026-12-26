"""板载语音「常用话术快路」。

语音链路慢主要慢在云端三段串行：ASR → chat → TTS。
对最常见、无需思考的寒暄/身份问答，识别文本一出来就用固定回复，
直接跳过 chat（约 3–4 秒）；配合预先生成并缓存的 PCM，连 TTS 也省掉。

只匹配整句，不做模糊包含，避免把真正的问题（例如「你好，你知道我是谁吗」）误拦。
未命中的文本照常走 client.chat 的完整链路。
"""
from __future__ import annotations

import re
import unicodedata

# 回复都控制在 ~30 字内（TTS 更快），且不承诺板端做不到的事（如查数据库）。
_FAST_RULES: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(
            r"^(?:你好|您好|你好呀|你好啊|嗨|嗨喽|哈喽|hello|hi|在吗|在不在|早上好|下午好|晚上好|早安)+$"
        ),
        "你好，我是药盒助手。有吃药提醒或药盒使用的问题可以问我。",
    ),
    (
        re.compile(
            r"^(?:你是谁|你叫什么|你叫什么名字|你能做什么|你会做什么|你有什么功能|你是什么|介绍一下你自己|介绍一下你)$"
        ),
        "我是 AI 智能药盒助手，可以聊吃药提醒和药盒使用。",
    ),
    (
        re.compile(r"^(?:谢谢|谢谢你|多谢|感谢|thanks|thankyou)+$"),
        "不客气，记得按时吃药，祝你健康。",
    ),
    (
        re.compile(r"^(?:再见|拜拜|拜拜了|晚安|我走了)+$"),
        "再见，记得按时吃药哦。",
    ),
)

# 供缓存预热/测试使用：所有快路固定回复（去重、保持顺序）。
FAST_REPLIES: tuple[str, ...] = tuple(dict.fromkeys(reply for _pattern, reply in _FAST_RULES))


def normalize_text(text: str) -> str:
    """NFKC + 小写 + 去掉空白/标点/符号；只留中英文数字，便于匹配 ASR 输出。"""
    if not isinstance(text, str):
        return ""
    normalized = unicodedata.normalize("NFKC", text).lower()
    return re.sub(r"[^0-9a-z\u4e00-\u9fff]+", "", normalized)


def reply_for(text: str) -> str | None:
    """命中常用话术返回固定回复；否则返回 None（调用方继续走正常 LLM 链路）。"""
    normalized = normalize_text(text)
    if not normalized:
        return None
    for pattern, reply in _FAST_RULES:
        if pattern.match(normalized):
            return reply
    return None
