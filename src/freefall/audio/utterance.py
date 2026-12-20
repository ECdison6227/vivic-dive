"""What a push-to-talk recording asks for, before anything is planned.

  heard_speech(pcm, rate)   False for silence: nothing is transcribed (or sent
                            to a cloud speech service) for a recording without
                            a single loud enough moment
  clean_transcript(text)    drops the non-speech tags speech-to-text writes for
                            noise ("[BLANK_AUDIO]", "(coughing)", "[gunshot]", "♪")
  is_stop(text)             True when the whole utterance is a stop word
                            ("stop", "arrête", "توقف" ...): the session stops
                            the running task instead of starting a new one

Stop words are whole utterances only, so "stop the timer" stays a task.
"""

from __future__ import annotations

import re
import unicodedata

from .vad import rms_dbfs

# Quieter than this in every 30 ms window: digital or near silence. Far below
# speech from any microphone (about -40 to -15 dBFS), so a quiet speaker
# still gets through; a noisy room does too and is left to the transcript check.
SILENCE_DBFS = -55.0
_WINDOW_S = 0.03


def heard_speech(pcm: bytes, rate: int) -> bool:
    step = max(2, int(rate * _WINDOW_S) * 2)
    return any(rms_dbfs(pcm[i : i + step]) > SILENCE_DBFS for i in range(0, len(pcm), step))


# [BLANK_AUDIO], [ Silence ], (coughs), (music), *laughs*, ♪ ... ♪
_TAGS = re.compile(r"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]+")


def clean_transcript(text: str) -> str:
    """The spoken words only; "" when the transcript holds nothing but noise tags."""
    words = _TAGS.sub(" ", text or "")
    if not any(unicodedata.category(ch)[0] in "LN" for ch in words):
        return ""
    return " ".join(words.split())


def _norm(text: str) -> str:
    """Lower case, no punctuation except ' and -, no combining marks (Arabic
    short vowels, decomposed accents), single spaces."""
    s = unicodedata.normalize("NFD", text.replace("’", "'").lower())
    s = "".join(
        " " if unicodedata.category(ch)[0] == "P" and ch not in "'-" else ch
        for ch in s
        if unicodedata.category(ch) != "Mn"
    )
    return " ".join(s.split()).strip(" '-")


_STOP_WORDS = {
    # English
    "stop",
    "stop it",
    "stop now",
    "stop that",
    "stop stop",
    "cancel",
    "cancel that",
    "cancel it",
    "abort",
    "halt",
    "never mind",
    "nevermind",
    "freeze",
    # French
    "arrête",
    "arrete",
    "arrêtez",
    "arretez",
    "arrête-toi",
    "arrête toi",
    "arrête ça",
    "stoppe",
    "annule",
    "annuler",
    # Spanish, Portuguese
    "para",
    "pare",
    "detente",
    "alto",
    "cancela",
    "basta",
    "parar",
    # German
    "stopp",
    "abbrechen",
    "aufhören",
    "hör auf",
    # Arabic (with and without the article and hamza forms)
    "توقف",
    "وقف",
    "قف",
    "أوقف",
    "اوقف",
    "كفى",
    "إلغاء",
    "الغاء",
    "ألغ",
    "الغ",
    # Hindi, Chinese, Japanese, Korean, Russian
    "रुको",
    "बंद करो",
    "रुक जाओ",
    "停",
    "停止",
    "停下",
    "停一下",
    "停下来",
    "先停",
    "先停一下",
    "快停",
    "停手",
    "别动",
    "别点了",
    "暂停",
    "取消",
    "算了",
    "不要了",
    "等等",
    "止めて",
    "やめて",
    "ストップ",
    "止まれ",
    "멈춰",
    "그만",
    "정지",
    "стоп",
    "остановись",
    "хватит",
    "отмена",
}
_STOP_WORDS = {_norm(w) for w in _STOP_WORDS}
_POLITE = r"hey|ok|okay|please|freefall|s'il te plait|por favor|bitte|من فضلك"
_LEAD = re.compile(rf"^(?:(?:{_POLITE})\s+)+")
_TRAIL = re.compile(rf"(?:\s+(?:{_POLITE}))+$")


# Subset of unmistakable emergency stop phrases safe to fire on streaming partials
# (never sentence prefixes for normal commands like "暂停音乐" or "停一下再帮我查天气").
_PARTIAL_STOP_WORDS = {
    _norm(w)
    for w in (
        "停下",
        "停下别动",
        "别动停下",
        "停下来",
        "停手",
        "快停",
        "别动",
        "别点了",
        "停停",
        "停停停",
        "stop",
        "stop it",
        "stop now",
        "halt",
        "abort",
    )
}
_STOP_WORDS |= {_norm("停下别动"), _norm("别动停下")}

_CJK_SPACE = re.compile(r"(?<=[\u4e00-\u9fff])\s+(?=[\u4e00-\u9fff])")
_ZH_POLITE_PREFIX = re.compile(r"^(?:请|帮我|麻烦|小v|小微|小维|vivic)+\s*")


def _norm_stop(text: str) -> str:
    s = _norm(clean_transcript(text))
    s = _TRAIL.sub("", _LEAD.sub("", s)).strip()
    s = _CJK_SPACE.sub("", s)
    return _ZH_POLITE_PREFIX.sub("", s).strip()


_WAKE_RE = re.compile(
    r"^\s*(?:(?:喂|嗨|嘿|你好|hey|hi|ok|okay)[\s,，!！。、]*)?"
    r"(?:小\s*[vV微维]|vivic|维维|威威)"
    r"(?:(?P<sep>[\s,，!！。、:：]+)(?P<sep_rest>.*)|(?P<tight_rest>[\u4e00-\u9fff].*)|\s*)$",
    re.I,
)

# When no pause/punctuation follows a Chinese wake word (e.g. "小微打开微信"),
# require an explicit stop phrase or unambiguous 2+ char desktop command prefix
# so everyday sentences like "小微发展很难" or "维维回来了没" never bypass the router.
_TIGHT_WAKE_CMD_PREFIX = re.compile(
    r"^(?:打开|启动|切到|切换到|帮我|关闭|关掉|搜索|搜一下|查一下|找一下|"
    r"点击|点一下|按一下|输入|截图|截屏|放大|缩小|复制|粘贴|保存|删除|新建|刷新|"
    r"返回|后退|前进|滚动|滚一下|向下滚|向上滚|往下滑|往上滑|看一下)"
)

_FILLER_WORDS = {
    "嗯",
    "嗯嗯",
    "啊",
    "啊啊",
    "哦",
    "哦哦",
    "额",
    "呃",
    "哼",
    "唉",
    "诶",
    "欸",
    "哎",
    "哎呀",
    "哎哟",
    "哟",
    "哇",
    "哈哈",
    "哈哈哈",
    "哈哈哈哈",
    "呵呵",
    "嘿嘿",
    "嘻嘻",
    "好的",
    "好吧",
    "行",
    "行吧",
    "好",
    "是",
    "是的",
    "对",
    "对对",
    "谢谢",
    "没事",
    "没关系",
    "卧槽",
    "我靠",
    "喂",
    "喂你好",
    "喂妈",
    "喂爸",
    "ok",
    "okay",
    "uh",
    "um",
    "hmm",
    "hm",
    "yeah",
    "yep",
    "nope",
    "oh",
    "ah",
}

_CONNECTOR_SUFFIXES = ("然后", "那个", "就是", "而且", "还有", "但是", "不过", "所以", "接着", "顺便")

# Deliberately closed phrases. Never strip paths or accept an arbitrary subject,
# prefix or tail: adding an app, a URL or a command must always let the turn through.
_IDLE_CHATTER = re.compile(
    r"(?:(?:哎呀|唉|哎)[，,]?)?(?:"
    r"真麻烦|搞什么|算了[，,]?算了|奇怪了|好累|累死我了|太累了|真烦|好困|"
    r"(?:今天|今晚|中午|晚上)(?:咱们|我们)?吃什么|吃饭了吗|"
    r"我去喝口水|我去倒杯水|(?:等会儿?|一会儿?)(?:再)?回来|我去接个电话|"
    r"喂(?:[，,]?(?:你好|您好|哪位|你哪位|听得见吗|能听见吗|在听|我在听))?|"
    r"你好|您好|大家好|早上好|晚上好|你来了|你回来啦"
    r")(?:啊|呀|呢|啦|了)?[。！？!?，,…]*"
)


def is_idle_chatter(text: str) -> bool:
    """Only for idle, unaddressed speech. Match a complete conversational phrase."""
    return _IDLE_CHATTER.fullmatch("".join(text.split())) is not None


def strip_wake_word(text: str) -> tuple[bool, str]:
    """Return `(matched, remainder)` when the utterance begins with a Vivic wake word."""
    cleaned = clean_transcript(text)
    if not cleaned:
        return False, ""
    m = _WAKE_RE.match(cleaned)
    if not m:
        return False, cleaned
    tight = m.group("tight_rest")
    if tight is not None:
        rest = tight.strip()
        if not (is_stop(rest) or is_partial_stop(rest) or _TIGHT_WAKE_CMD_PREFIX.match(rest)):
            return False, cleaned
        return True, rest
    rest = (m.group("sep_rest") or "").strip()
    return True, rest


def is_filler_or_noise(text: str) -> bool:
    """True for brief interjections, laughter, and phone greetings that never address the agent."""
    s = _CJK_SPACE.sub("", _norm(clean_transcript(text)))
    if not s:
        return True
    if s in _FILLER_WORDS:
        return True
    if len(s) == 1 and s not in _STOP_WORDS:
        return True
    if len(s) <= 6 and len(set(s)) == 1 and s[0] in ("哈", "呵", "嗯", "啊", "哦", "额", "呃", "唉"):
        return True
    return False


def ends_with_connector(text: str) -> bool:
    """True when a Chinese utterance ends on a hesitation/conjunction, suggesting the speaker isn't done."""
    s = _CJK_SPACE.sub("", _norm(clean_transcript(text)))
    return bool(s) and s.endswith(_CONNECTOR_SUFFIXES)


def is_partial_stop(text: str) -> bool:
    """True only for unmistakable emergency stop words safe during streaming partials."""
    s = _norm_stop(text)
    if s in _PARTIAL_STOP_WORDS:
        return True
    if len(s) in (2, 3) and len(set(s)) == 1 and s[0] == "停":
        return True
    parts = s.split()
    return len(parts) in (2, 3) and len(set(parts)) == 1 and parts[0] in _PARTIAL_STOP_WORDS


def is_stop(text: str) -> bool:
    s = _norm_stop(text)
    if s in _STOP_WORDS:
        return True
    # "停停" / "停停停" (Chinese without spaces)
    if len(s) in (2, 3) and len(set(s)) == 1 and s[0] in _STOP_WORDS:
        return True
    # "stop, stop" / "arrête arrête"
    parts = s.split()
    return len(parts) in (2, 3) and len(set(parts)) == 1 and parts[0] in _STOP_WORDS
