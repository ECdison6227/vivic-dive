"""Instant commands: a small English grammar matched before any model call.

    open <app or folder>       -> open "<name>"
    scroll up|down [N]         -> scroll X Y 0 DY   (N notches of 3 lines, default 3)
    scroll down a [full] page | page down | scroll up 2 pages | half a page
                               -> scroll X Y 0 DY   (a page is 85% of the frame height)
    next tab | previous tab    -> press control+tab | press control+shift+tab
    zoom in | zoom out         -> press cmd+= | press cmd+-   (ctrl on Windows and Linux)
    find | open the find bar | go back | go forward | reload | new tab | undo
    (and Spanish: buscar en esta página, atrás, adelante, recargar, nueva pestaña, deshacer)
                               -> press cmd+f | cmd+[ | cmd+] | cmd+r | cmd+t | cmd+z
                                  (ctrl+f, alt+left, alt+right, ctrl+r, ctrl+t, ctrl+z off macOS)
                                  all but undo only in a known browser (is_browser)
    press <key chord>          -> press <chord>
    click | double click | right click   -> at the pointer
    type <text>                -> type "<text>"
    again | a little more      -> within 15 s of a scroll: the same scroll
                                  (a little more: half of it)
    another page | one more page -> the same scroll again within 15 s, else one page down

A match becomes ordinary command lines. The session runs them through the
safety gate and its mode (dry-run, background, drive) exactly like lines a
model wrote. Anything else, including a phrase that only looks like one of
these ("open the settings and turn on dark mode", "type a reply to Anna"),
returns None and goes to the model as before. No model, network or key is
needed for a match.
"""

from __future__ import annotations

import math
import re
from dataclasses import dataclass

from .act.keys import parse_combo
from .platforms import resolve_platform
from .commands import MAX_TYPE_CHARS, quote
from .commands import MAX_OPEN_CHARS as MAX_LINK_CHARS
from .open_links import instant_link, link_error

REPEAT_WINDOW_S = 15.0
NOTCH_PX = 120  # one scroll notch: 3 lines of 40 px in screenshot space
DEFAULT_NOTCHES = 3
MAX_NOTCHES = 30
MAX_OPEN_CHARS = 60
PAGE_FRACTION = 0.85  # a page: this much of the frame height, so a little context stays
MAX_PAGES = 10

# Words that make a phrase a task for the model rather than an instant command.
_TASKY = re.compile(
    r"\b(and|then|in|into|on|onto|to|with|for|from|at|about|after|before|until|so|that|which|if)\b|[,;:!?]", re.I
)
_ARTICLE = re.compile(r"^(a|an|the|my|some|this|that|new)\b", re.I)
_OPEN_NAME = re.compile(r"^[\w .'&+~/-]+$")
_POLITE = re.compile(
    r"^(?:please\s+|hey\s+(?:freefall|vivic(?:\s+dive)?)[,\s]+|(?:freefall|vivic(?:\s+dive)?)[,\s]+|can you\s+|could you\s+"
    r"|请(?:帮我|给我)?|帮我|麻烦(?:帮我)?|小v[，,\s]*|vivic[，,\s]*)+",
    re.I,
)
# For trailing words (also app, folder and key below), match only the last
# separator and strip the rest. On a miss, \s+ retries at every space in a run.
_PLEASE_SUFFIX = re.compile(r"\splease[.!]*$", re.I)
_SCROLL = re.compile(
    r"^scroll\s+(up|down)(?:\s+(?:by\s+)?(\d{1,3})(?:\s+(?:times|notches|steps|lines))?|\s+(a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$",
    re.I,
)
_NUM = {"a": 1, "one": 1, "1": 1, "two": 2, "three": 3, "four": 4, "five": 5}
_PAGE_SCROLL = re.compile(
    r"^(?:scroll|go|move)\s+(up|down)\s+(?:by\s+)?"
    r"(?:(half)\s+(?:a\s+|of\s+a\s+)?|(a|one|two|three|four|five|\d{1,2})\s+(?:full\s+|whole\s+|entire\s+)?)"
    r"(?:page|screen)s?$",
    re.I,
)
_PAGE_KEY = re.compile(r"^page\s+(up|down)$", re.I)
_ANOTHER_PAGE = re.compile(r"^(?:another|one\s+more|next)\s+(?:full\s+)?(?:page|screen)$|^another(?:\s+one)?$", re.I)
_TAB = re.compile(r"^(?:(?:go|switch)\s+to\s+)?(?:the\s+)?(next|previous|prev)\s+tab$", re.I)
_ZOOM = re.compile(r"^zoom\s+(in|out)$", re.I)
_CLICK = re.compile(r"^(?:(double|right)[\s-]?)?click(?:\s+(?:here|there|it|that))?$", re.I)
# Common app shortcuts, English and Spanish, by exact phrasing only: anything
# longer ("find Jev on this page", "go back to the inbox") goes to the model.
# Each is one key chord, so nothing is typed and no text field is involved.
_SHORTCUT_PHRASES = {
    "find": (
        r"find|find\s+(?:on|in)\s+(?:this\s+|the\s+)?page|(?:open|show)\s+(?:the\s+)?find(?:\s+bar)?"
        r"|search\s+(?:on\s+)?(?:this|the)\s+page"
        r"|abr[ea]\s+(?:la\s+)?barra\s+de\s+b[uú]squeda|buscar\s+en\s+(?:la|esta)\s+p[aá]gina"
    ),
    "back": r"(?:go\s+)?back|go\s+back\s+a\s+page|(?:ir\s+)?atr[aá]s|vuelve\s+atr[aá]s|volver(?:\s+atr[aá]s)?|regresar",
    "forward": r"go\s+forward|(?:ir\s+)?adelante|avanzar",  # a bare "forward" could mean an email
    "reload": (
        r"(?:reload|refresh)(?:\s+(?:the|this)\s+page)?"
        r"|(?:recarga|recargar|actualiza|actualizar)(?:\s+(?:la|esta)\s+p[aá]gina)?"
    ),
    "new_tab": r"(?:open\s+)?(?:a\s+)?new\s+tab|(?:abr[ea]\s+)?(?:una\s+)?nueva\s+pesta[nñ]a",
    "undo": r"undo(?:\s+(?:that|it|this))?|deshac(?:er|e)(?:\s+eso)?",
}
_ZH_NUM = {"一": 1, "两": 2, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9, "十": 10}
_ZH_APP_ALIASES = {
    "微信": "WeChat",
    "飞书": "Feishu",
    "访达": "Finder",
    "浏览器": "Safari",
    "谷歌浏览器": "Google Chrome",
    "终端": "Terminal",
    "备忘录": "Notes",
    "日历": "Calendar",
    "设置": "System Settings",
    "系统设置": "System Settings",
    "相册": "Photos",
    "照片": "Photos",
    "下载": "Downloads",
    "桌面": "Desktop",
    "文稿": "Documents",
    "邮件": "Mail",
    "钉钉": "DingTalk",
    "记事本": "Notes",
    "文本编辑": "TextEdit",
    "计算器": "Calculator",
    "音乐": "Music",
    "网易云": "NeteaseMusic",
    "网易云音乐": "NeteaseMusic",
    "哔哩哔哩": "Bilibili",
    "抖音": "Douyin",
    "小红书": "Rednote",
    "活动监视器": "Activity Monitor",
    "预览": "Preview",
    "提醒事项": "Reminders",
    "信息": "Messages",
    "通讯录": "Contacts",
    "地图": "Maps",
    "词典": "Dictionary",
    "天气": "Weather",
    "时钟": "Clock",
    "应用商店": "App Store",
}
_ZH_TASKY = re.compile(r"(?:然后|再|并且|顺便|并|接着|把|在.*里|给.*发|搜索|查一下|帮我看|，|；|。)")

# Ambiguous folder/noun aliases excluded from speculative leading `open`:
# e.g. "打开下载的文件" (a file, not Downloads folder), "打开设置，关提示音"
# while already inside WeChat/Chrome (app settings, not macOS System Settings),
# or "打开浏览器" when the user's default browser is Chrome rather than Safari.
_LEADING_OPEN_EXCLUDE_ZH = frozenset(
    {"下载", "桌面", "文稿", "照片", "信息", "设置", "浏览器", "预览", "邮件", "地图", "时钟", "音乐"}
)
_ZH_LEADING_APPS = tuple(
    sorted(
        ((k, v) for k, v in _ZH_APP_ALIASES.items() if k not in _LEADING_OPEN_EXCLUDE_ZH),
        key=lambda kv: len(kv[0]),
        reverse=True,
    )
)
_EN_LEADING_APPS_MAP = {
    "visual studio code": "Visual Studio Code",
    "activity monitor": "Activity Monitor",
    "system settings": "System Settings",
    "google chrome": "Google Chrome",
    "microsoft edge": "Microsoft Edge",
    "microsoft word": "Microsoft Word",
    "microsoft excel": "Microsoft Excel",
    "microsoft powerpoint": "Microsoft PowerPoint",
    "netease music": "NeteaseMusic",
    "app store": "App Store",
    "vs code": "Visual Studio Code",
    "wechat": "WeChat",
    "feishu": "Feishu",
    "lark": "Lark",
    "dingtalk": "DingTalk",
    "slack": "Slack",
    "discord": "Discord",
    "telegram": "Telegram",
    "whatsapp": "WhatsApp",
    "safari": "Safari",
    "chrome": "Google Chrome",
    "arc": "Arc",
    "firefox": "Firefox",
    "edge": "Microsoft Edge",
    "finder": "Finder",
    "terminal": "Terminal",
    "iterm2": "iTerm",
    "iterm": "iTerm",
    "warp": "Warp",
    "notes": "Notes",
    "reminders": "Reminders",
    "calendar": "Calendar",
    "contacts": "Contacts",
    "textedit": "TextEdit",
    "calculator": "Calculator",
    "weather": "Weather",
    "spotify": "Spotify",
    "xcode": "Xcode",
    "cursor": "Cursor",
    "vscode": "Visual Studio Code",
    "notion": "Notion",
    "obsidian": "Obsidian",
    "figma": "Figma",
    "zoom": "zoom.us",
    "bilibili": "Bilibili",
    "douyin": "Douyin",
    "qq": "QQ",
    "keynote": "Keynote",
    "pages": "Pages",
    "numbers": "Numbers",
}
_EN_LEADING_APPS = tuple(sorted(_EN_LEADING_APPS_MAP.items(), key=lambda kv: len(kv[0]), reverse=True))
_LEADING_PREFIX = re.compile(r"^(?:先\s*|给我\s*|小微[，,\s]*|first[,\s]+)+", re.I)
_ZH_OPEN_VERB = re.compile(r"^(?:打开|启动|切到|切换到)\s*(.+)$")
_EN_OPEN_VERB = re.compile(r"^(?:open|launch|switch\s+to)\s+(.+)$", re.I)
_ZH_NON_APP_AFTER = re.compile(
    r"^\s*(?:的|输入法|读书|开发者工具|开发者|小程序|文件传输|支付|官网|网站|网页|页面|链接|下载|安装包|文档|图标"
    r"|视频号|公众号|商店|客户端|桌面版|网页版|插件|扩展|音乐|浏览器|邮箱|云盘|会议|客服|教程|帮助|账号|密码"
    r"|发票|截图|录屏|图片|照片|文件|聊天记录|记录|备份|缓存|目录|文件夹|压缩包|日志|账单|凭证)"
)
_FILE_EXT_PREFIX = re.compile(r"^[^\s，,；;、。！？!?]{0,24}\.[A-Za-z0-9]{1,5}(?:$|[\s，,；;、。！？!?])")
_ZH_CLAUSE_SEP = re.compile(
    r"^(?:\s*[，,；;、]+\s*(?:(?:之后|以后|后)?\s*(?:再|然后|并且|顺便|并|接着))?\s*"
    r"|\s*(?:之后|以后|后)\s*(?:再|然后|并且|顺便|并|接着)?\s*"
    r"|\s*(?:再|然后|并且|顺便|并|接着)\s*)"
)
# Only allow unambiguous unseparated triggers after an app name; avoid bare
# single-char verbs like "发"/"看"/"搜" that split filenames ("微信发票.pdf").
_ZH_DIRECT_ACTION = re.compile(r"^\s*(?=(?:给|算|帮我|计算|搜索|查询|查看|发给|发消息|发一条|找一下|新建))")
_LEADING_REJECT_WHOLE = re.compile(
    r"[?？]|"
    r"(?:不要|别|不用|无需|不必|不是要|没必要|不行|假装|算了|取消|放弃"
    r"|等等|等一下|等一等|等会|等会儿|稍等|慢着|停下|停一下|暂停|打住"
    r"|怎么|如何|为什么|为何|怎样|能不能|可不可以|是否|会不会|是不是|有没有|要不要|对不对|行不行|好不好"
    r"|还是说|还是|或者|吗|呢(?:$|[\s，,。！!；;])"
    r"|教程|步骤|教我|只告诉|只说|仅说明|如果|假如|假设|要是)|"
    r"\b(?:how\s+to|how\s+do\s+i|how\s+can\s+i|why\s+does|why\s+did|don't|do\s+not|without\s+opening"
    r"|just\s+tell|only\s+explain|never\s*mind|cancel|instead\s+of|pretend|if\s+i\s+open|when\s+i\s+open"
    r"|wait|hold\s+on|actually\s+no|or\s+should|would\s+it|does\s+it|will\s+it|can\s+i|should\s+i)\b",
    re.I,
)
_EN_CLAUSE_SEP = re.compile(
    r"^(?:\s+app)?(?:\s*,\s*(?:and\s+then\s+|and\s+|then\s+)?|\s+(?:and\s+then|and|then)\s+)(.+)$", re.I
)
_FOLDER_ALIASES = frozenset({"downloads", "desktop", "documents"})
_CANON_APP_NAMES = {
    **{k.lower(): v.lower() for k, v in _ZH_APP_ALIASES.items()},
    **{k.lower(): v.lower() for k, v in _EN_LEADING_APPS_MAP.items()},
}


def _match_en_app_prefix(text: str) -> tuple[str, str] | None:
    low = text.lower()
    for alias, canonical in _EN_LEADING_APPS:
        if low.startswith(alias):
            end = len(alias)
            if end < len(text) and text[end].isascii() and (text[end].isalnum() or text[end] == "_"):
                continue
            return canonical, text[end:]
    return None


def is_same_front_app(opened: str, front: str | None) -> bool:
    """Strict frontmost-app check for skipping redundant speculative `open`.

    Unlike `brain.loop.same_app`, a Finder frontmost window does NOT match
    arbitrary apps (so opening Calculator from Finder is never skipped), and
    folder aliases (`Downloads`, `Desktop`, `Documents`) always return False.
    """
    if not isinstance(front, str):
        return False
    a = opened.strip().lower().removesuffix(".app").strip()
    b = front.strip().lower().removesuffix(".app").strip()
    if not (a and b) or a in _FOLDER_ALIASES:
        return False
    if a == b:
        return True
    return _CANON_APP_NAMES.get(a, a) == _CANON_APP_NAMES.get(b, b)


def match_leading_open(text: str, *, platform: str | None = None) -> tuple[Intent, str] | None:
    """Extract a safe, unambiguous leading `open <known app>` clause from a
    compound command so the brain can bring the app to the front at 0 ms before
    turn 1 of the vision planner. Returns `(Intent("open", ...), remainder)` or
    `None`. Single-step opens, URLs, paths, negated clauses, and ambiguous nouns
    return `None`.
    """
    if not isinstance(text, str) or len(text) > MAX_TYPE_CHARS + 64:
        return None
    raw = text.strip()
    hub_suffix = ""
    if "\n" in raw:
        first_line, sep, tail = raw.partition("\n")
        if not tail.startswith("[关联文件中转站条目:"):
            return None
        raw, hub_suffix = first_line.strip(), sep + tail
    if not raw or _LEADING_REJECT_WHOLE.search(raw):
        return None
    # Strip polite/wake prefixes and optional "先" / "first" in a short loop,
    # never stripping negations ("不要"/"别"/"don't") or conditionals ("如果").
    s = raw
    while True:
        nxt = _POLITE.sub("", s).lstrip()
        nxt = _LEADING_PREFIX.sub("", nxt).lstrip()
        if nxt == s:
            break
        s = nxt
    if not s:
        return None

    m_zh = _ZH_OPEN_VERB.match(s)
    if m_zh:
        rest = m_zh.group(1).strip()
        if not rest or instant_link(rest.split()[0]):
            return None
        mapped: str | None = None
        after = ""
        for lq, rq in (("「", "」"), ("“", "”"), ('"', '"'), ("'", "'")):
            if rest.startswith(lq) and rq in rest[1:]:
                quoted_part, _, after_q = rest[1:].partition(rq)
                if quoted_part in _ZH_APP_ALIASES and quoted_part not in _LEADING_OPEN_EXCLUDE_ZH:
                    mapped = (
                        "Notepad"
                        if quoted_part == "记事本" and resolve_platform(platform) == "windows"
                        else _ZH_APP_ALIASES[quoted_part]
                    )
                    after = after_q
                elif (en_hit := _EN_LEADING_APPS_MAP.get(quoted_part.strip().lower())) is not None:
                    mapped = en_hit
                    after = after_q
                break
        if mapped is None:
            for alias, canonical in _ZH_LEADING_APPS:
                if rest.startswith(alias):
                    mapped = "Notepad" if alias == "记事本" and resolve_platform(platform) == "windows" else canonical
                    after = rest[len(alias) :]
                    break
        if mapped is None and (en_prefix := _match_en_app_prefix(rest)) is not None:
            mapped, after = en_prefix
        if mapped is None or not after or _ZH_NON_APP_AFTER.match(after) or _FILE_EXT_PREFIX.match(after):
            return None
        m_sep = _ZH_CLAUSE_SEP.match(after)
        if m_sep:
            remainder = after[m_sep.end() :].strip()
        elif _ZH_DIRECT_ACTION.match(after):
            remainder = after.strip()
        else:
            return None
        if not remainder.strip(".,;!?，。；！？、 "):
            return None
        return Intent("open", text=mapped), remainder + hub_suffix

    m_en = _EN_OPEN_VERB.match(s)
    if m_en:
        rest = m_en.group(1).strip()
        en_prefix = _match_en_app_prefix(rest)
        if en_prefix is None:
            return None
        mapped, after = en_prefix
        if _FILE_EXT_PREFIX.match(after):
            return None
        m_sep = _EN_CLAUSE_SEP.match(after)
        if not m_sep:
            return None
        remainder = m_sep.group(1).strip()
        if not remainder.strip(".,;!? "):
            return None
        return Intent("open", text=mapped), remainder + hub_suffix

    return None


def _match_chinese(s: str, *, last_scroll, now, platform, app) -> Intent | None:
    """Deliberately minimal local zero-LLM matcher for Chinese commands.

    Only handles strictly safe, unambiguous reflexes:
    1. Reversible scrolling / page-turning.
    2. Opening / switching to an app, folder, or explicit URL.
    Everything else (shortcuts like Cmd+W/Cmd+V/Cmd+C/Cmd+S, clicks, typing,
    and nuanced conversational variants) goes to the fast-mode vision planner.
    """
    clean = s.strip().rstrip("。！？!?,.，")
    if not clean:
        return None

    # Scroll & page commands (strictly reversible)
    if clean in ("翻下一页", "向下翻页", "往下翻页", "下一页内容", "下一屏"):
        return Intent("scroll", pages=1.0)
    if clean in ("翻上一页", "向上翻页", "往上翻页", "上一屏"):
        return Intent("scroll", pages=-1.0)
    if clean in ("往下滑半页", "向下滑半页", "往下翻半页", "下半页"):
        return Intent("scroll", pages=0.5)
    if clean in ("往上滑半页", "向上滑半页", "往上翻半页", "上半页"):
        return Intent("scroll", pages=-0.5)

    m_sc = re.fullmatch(
        r"(?:往|向)(上|下)(?:滑|滚|滚动)(?:一?点|一点点|一下|([一两二三四五六七八九十\d]{1,2})(?:下|次|行))?", clean
    )
    if m_sc:
        sign = 1 if m_sc.group(1) == "下" else -1
        raw_n = m_sc.group(2)
        if raw_n:
            n = _ZH_NUM.get(raw_n) or (int(raw_n) if raw_n.isdigit() else DEFAULT_NOTCHES)
            n = max(1, min(MAX_NOTCHES, n))
        elif "一点" in clean:
            n = 1
        else:
            n = DEFAULT_NOTCHES
        return Intent("scroll", dy=sign * n * NOTCH_PX)

    if clean in ("继续", "继续滑", "再滑一点", "再来一点", "再往下一点"):
        if last_scroll is not None and now is not None:
            t, dx, dy = last_scroll
            if 0 <= now - t <= REPEAT_WINDOW_S and (dx or dy):
                return Intent("repeat", dx=dx, dy=dy, scale=0.5 if "一点" in clean else 1.0)
        if clean == "再往下一点":
            return Intent("scroll", dy=NOTCH_PX)
        return None

    # A natural-language tail is never an arbitrary application name. Keep
    # question punctuation until after matching so "打开微信？" cannot act.
    m_open = _ZH_OPEN_VERB.fullmatch(s.rstrip("。！!，,"))
    if not m_open or "？" in s or s.endswith("?"):
        return None
    raw = m_open.group(1).strip()
    quoted = raw[1:-1] if raw.startswith("「") and raw.endswith("」") else _quoted(raw)
    target = quoted if quoted is not None else raw
    if not target or _ZH_TASKY.search(target):
        return None
    mapped = _ZH_APP_ALIASES.get(target) or _EN_LEADING_APPS_MAP.get(target.lower())
    if mapped:
        if target == "记事本" and resolve_platform(platform) == "windows":
            mapped = "Notepad"
        return Intent("open", text=mapped)
    if quoted is None and any(c.isspace() for c in target):
        return None
    if link := instant_link(target):
        return Intent("open", text=link)
    if target.startswith(("/", "~/")) and "?" not in target and _OPEN_NAME.fullmatch(target):
        return Intent("open", text=target)
    return None


_SHORTCUT = re.compile("^(?:" + "|".join(f"(?P<{name}>{rx})" for name, rx in _SHORTCUT_PHRASES.items()) + ")$", re.I)
# These keys mean something else outside a browser: cmd+r is Run in Xcode and
# Reply in Mail, cmd+[ outdents in code editors, cmd+t opens the Fonts panel
# in Mail, cmd+f finds in the source, not on a page. They run locally only
# when the app input goes to is a known browser; anywhere else (or when the
# brain does not know the app) the phrase goes to the model. Undo is global.
BROWSER_ONLY = frozenset({"find", "back", "forward", "reload", "new_tab"})
# Browser app names as the clients report them (macOS localizedName, the
# Windows and Linux target's name), lowercased, without ".exe".
_BROWSER_NAMES = frozenset(
    {
        "chrome",
        "msedge",
        "edge",
        "arc",
        "orion",
        "zen",
        "zen browser",
        "duckduckgo",
        "librewolf",
        "waterfox",
        "floorp",
        "vivaldi",
        "sigmaos",
        "dia",
        "comet",
        "thorium",
        "yandex",
        "whale",
        "naver whale",
        "epiphany",
        "gnome web",
        "konqueror",
    }
)
# Families with channels and editions: "Google Chrome Canary", "Firefox
# Developer Edition", "Safari Technology Preview", "Microsoft Edge Beta".
_BROWSER_FAMILY = re.compile(
    r"^(?:google\s+chrome|chromium|microsoft\s+edge|mozilla\s+firefox|firefox|safari|brave(?:\s+browser)?|opera)"
    r"(?:\s.*)?$"
)


def is_browser(app: str | None) -> bool:
    """True when `app` (a reported or target app name) is a known web browser."""
    if not isinstance(app, str):
        return False
    name = re.sub(r"\.exe$", "", app.strip().lower()).strip()
    return name in _BROWSER_NAMES or bool(_BROWSER_FAMILY.match(name))


def _shortcut_keys(name: str, platform: str | None) -> tuple[str, ...]:
    mac = resolve_platform(platform) == "macos"
    if name == "back":
        return ("cmd", "[") if mac else ("alt", "left")
    if name == "forward":
        return ("cmd", "]") if mac else ("alt", "right")
    key = {"find": "f", "reload": "r", "new_tab": "t", "undo": "z"}[name]
    return ("cmd" if mac else "control", key)


_REPEAT = re.compile(
    r"^(?:(again|once\s+more|one\s+more\s+time|keep\s+going|keep\s+scrolling|scroll\s+more|more)"
    r"|((?:a\s+)?(?:little|tiny|bit|wee)(?:\s+bit)?\s+more))$",
    re.I,
)


class InstantError(ValueError):
    """A matched command that cannot run here; the message is for the user."""


@dataclass(frozen=True)
class Intent:
    kind: str  # open | scroll | press | click | type | repeat
    text: str = ""  # open: the name; type: the text
    keys: tuple[str, ...] = ()
    dx: int = 0
    dy: int = 0
    button: str = "left"
    count: int = 1
    scale: float = 1.0  # repeat: 1 = again, 0.5 = a little more
    pages: float = 0.0  # scroll: signed pages (down > 0); plan() turns it into pixels of the frame


def _quoted(s: str) -> str | None:
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'“":
        return s[1:-1]
    if len(s) >= 2 and s[0] == "“" and s[-1] == "”":
        return s[1:-1]
    return None


def match_session(text: str, session) -> Intent | None:
    """Use the same input target and clock for voice preflight, execution and queued tasks."""
    front = getattr(session, "state", {}).get("frontmost_app")
    app_name = getattr(session, "target_app", None) or (front if isinstance(front, str) else None)
    clock = getattr(session, "clock", None)
    return match(
        text,
        last_scroll=getattr(session, "last_scroll", None),
        now=clock.now() if clock is not None else None,
        platform=getattr(session, "platform", None),
        app=app_name,
    )


def match(
    text: str,
    *,
    last_scroll: tuple[float, int, int] | None = None,
    now: float | None = None,
    platform: str | None = None,
    app: str | None = None,
) -> Intent | None:
    """The instant command `text` asks for, or None (send it to the model).

    `last_scroll` is (time, dx, dy) of the last scroll that ran in this
    session; "again" and "a little more" match only within 15 s of it.
    `platform` (session.create; None: the brain's own OS): zoom uses ctrl off macOS.
    `app` is the app input goes to (the target app, else the frontmost app
    the client reports; None: unknown). Find, back, forward, reload and new
    tab match only when it is a known browser (BROWSER_ONLY).
    """
    if not isinstance(text, str) or "\n" in text.strip() or len(text) > MAX_TYPE_CHARS + 16:
        return None
    # Do this before stripping sentence punctuation: a final dot or ! may
    # belong to the address. Keep multi-part requests on the planner path.
    request = _POLITE.sub("", text.strip())
    if please := _PLEASE_SUFFIX.search(request):
        request = request[: please.start()].rstrip().removesuffix(",")
    if match_open := re.fullmatch(r"open\s+(.+)", request, re.I):
        rest = match_open[1]
        quoted = _quoted(rest)
        if quoted is not None or not any(c.isspace() for c in rest):
            if link := instant_link(quoted or rest):
                return Intent("open", text=link)
    s = request.replace("’", "'").rstrip(" .!").strip()
    if not s:
        return None
    low = s.lower()
    if any("\u4e00" <= ch <= "\u9fff" for ch in s):
        if zh := _match_chinese(s, last_scroll=last_scroll, now=now, platform=platform, app=app):
            return zh
    verb, _, rest = s.partition(" ")
    verb = verb.lower()
    rest = rest.strip()

    # Quoted words are text to act on, never a shortcut ("search 'undo'").
    if not any(q in s for q in "\"'“”‘«»"):
        m = _SHORTCUT.match(low.lstrip("¡¿").strip())
        if m and m.lastgroup:
            if m.lastgroup in BROWSER_ONLY and not is_browser(app):
                # Not here, and not as anything else either: "open the find
                # bar" must not become `open "find bar"`.
                return None
            return Intent("press", keys=_shortcut_keys(m.lastgroup, platform))

    if verb == "type" and rest:
        q = _quoted(rest)
        if q is not None:
            body = q
        else:
            # Unquoted: literal text only when it does not read like a task
            # ("type a reply to Anna" goes to the model; quote it to type it).
            body = rest
            if _ARTICLE.match(body) or _TASKY.search(body):
                return None
        if not body or len(body) > MAX_TYPE_CHARS or "\n" in body or not body.isprintable():
            return None
        return Intent("type", text=body)

    if verb == "open" and rest:
        name = re.sub(r"^(the|my)\s+", "", rest, flags=re.I).strip()
        name = re.sub(r"\s(app|application)$", "", name, flags=re.I).strip()
        name = re.sub(r"\sfolder$", "", name, flags=re.I).strip()
        if (
            not name
            or len(name) > MAX_OPEN_CHARS
            or len(name.split()) > 4
            or not _OPEN_NAME.match(name)
            or _ARTICLE.match(name)
            or _TASKY.search(name)
            or name.lower() in {"tab", "window", "it", "this", "that", "up", "a new tab", "new tab"}
        ):
            return None
        return Intent("open", text=name)

    m = _SCROLL.match(low)
    if m:
        sign = 1 if m.group(1) == "down" else -1
        notches = DEFAULT_NOTCHES
        if m.group(2):
            notches = int(m.group(2))
            if not 1 <= notches <= MAX_NOTCHES:
                return None
        elif m.group(3):
            word = m.group(3)
            notches = 8 if "lot" in word else DEFAULT_NOTCHES if word == "more" else 1
        return Intent("scroll", dy=sign * notches * NOTCH_PX)

    m = _PAGE_SCROLL.match(low)
    if m:
        sign = 1 if m.group(1) == "down" else -1
        if m.group(2):
            return Intent("scroll", pages=sign * 0.5)
        n = _NUM.get(m.group(3)) or int(m.group(3))
        if not 1 <= n <= MAX_PAGES:
            return None
        return Intent("scroll", pages=float(sign * n))

    m = _PAGE_KEY.match(low)
    if m:
        return Intent("scroll", pages=1.0 if m.group(1) == "down" else -1.0)

    if _ANOTHER_PAGE.match(low):
        if last_scroll is not None and now is not None:
            t, dx, dy = last_scroll
            if 0 <= now - t <= REPEAT_WINDOW_S and (dx or dy):
                return Intent("repeat", dx=dx, dy=dy)
        if low.startswith("another") and "page" not in low and "screen" not in low:
            return None  # a bare "another" means nothing without a scroll just before
        return Intent("scroll", pages=1.0)

    m = _TAB.match(low)
    if m:
        keys = ("control", "tab") if m.group(1) == "next" else ("control", "shift", "tab")
        return Intent("press", keys=keys)

    m = _ZOOM.match(low)
    if m:
        shortcut = "cmd" if resolve_platform(platform) == "macos" else "control"  # ctrl on Windows and Linux
        return Intent("press", keys=(shortcut, "=") if m.group(1) == "in" else (shortcut, "-"))

    if verb == "press" and rest:
        chord = re.sub(r"^(the\s+)", "", rest, flags=re.I)
        chord = re.sub(r"\s(key|keys)$", "", chord, flags=re.I).strip()
        words = chord.replace("+", " ").split()
        if not words or len(words) > 5:
            return None
        keys = parse_combo("+".join(words))
        if keys is None:
            return None
        return Intent("press", keys=tuple(keys))

    m = _CLICK.match(low)
    if m:
        modifier = m.group(1)
        if modifier == "double":
            return Intent("click", count=2)
        if modifier == "right":
            return Intent("click", button="right")
        return Intent("click")

    m = _REPEAT.match(low)
    if m and last_scroll is not None and now is not None:
        t, dx, dy = last_scroll
        if 0 <= now - t <= REPEAT_WINDOW_S and (dx or dy):
            return Intent("repeat", dx=dx, dy=dy, scale=0.5 if m.group(2) else 1.0)
    return None


def _scaled(v: int, k: float) -> int:
    """`v` times `k`, at least one 40 px line, same direction."""
    if not v:
        return 0
    return int(math.copysign(max(40, round(abs(v) * k)), v))


def plan(intent: Intent, width: int, height: int, pointer: tuple[int, int] | None = None) -> list[str]:
    """Command lines for `intent` on a frame of `width` x `height` pixels.

    `pointer` is the user's pointer in that frame's pixels, or None when it
    is unknown or outside the frame. Scrolls land at the pointer when known
    (the pointer then does not jump), else at the frame centre. A click
    needs the pointer.
    """
    if width <= 0 or height <= 0:
        raise InstantError("no screen frame yet")
    if pointer is not None and not (0 <= pointer[0] < width and 0 <= pointer[1] < height):
        pointer = None
    x, y = pointer if pointer is not None else (width // 2, height // 2)
    k = intent.kind
    if k == "scroll":
        dy = intent.dy
        if intent.pages:
            dy = int(math.copysign(max(NOTCH_PX, round(abs(intent.pages) * height * PAGE_FRACTION)), intent.pages))
        return [f"scroll {x} {y} {intent.dx} {dy}"]
    if k == "repeat":
        return [f"scroll {x} {y} {_scaled(intent.dx, intent.scale)} {_scaled(intent.dy, intent.scale)}"]
    if k == "press":
        return ["press " + "+".join(intent.keys)]
    if k == "type":
        return ["type " + quote(intent.text)]
    if k == "open":
        if error := link_error(intent.text):
            raise InstantError(error)
        if len(intent.text) > MAX_LINK_CHARS:
            raise InstantError(f"open address exceeds {MAX_LINK_CHARS} characters")
        return ["open " + quote(intent.text)]
    if k == "click":
        if pointer is None:
            raise InstantError(
                "Point at what to click, then hold the talk keys and say “click”: "
                "the pointer is not over the screen Freefall sees."
            )
        if intent.count == 2:
            return [f"double {x} {y}"]
        return [f"click {x} {y}" + (" right" if intent.button == "right" else "")]
    raise InstantError(f"unknown instant command {k!r}")


def pointer_in_frame(gx: float, gy: float, frame, displays: dict) -> tuple[int, int] | None:
    """Global Quartz point -> pixels of `frame`, or None when outside it.

    A cropped frame (target-app capture) carries `region` [x, y, w, h] in
    global points; a whole-display frame maps through its display's origin
    and size from `session.create`.
    """
    if not (isinstance(gx, (int, float)) and isinstance(gy, (int, float)) and math.isfinite(gx) and math.isfinite(gy)):
        return None
    region = frame.meta.get("region")
    if isinstance(region, list) and len(region) == 4 and all(isinstance(v, (int, float)) for v in region):
        ox, oy, w_pt, h_pt = region
    else:
        d = displays.get(frame.meta.get("display"))
        if not d:
            return None
        try:
            ox, oy = float(d["origin"][0]), float(d["origin"][1])
            w_pt, h_pt = float(d["width_pt"]), float(d["height_pt"])
        except (KeyError, IndexError, TypeError, ValueError):
            return None
    if not (w_pt > 0 and h_pt > 0):
        return None
    lx, ly = gx - ox, gy - oy
    if not (0 <= lx < w_pt and 0 <= ly < h_pt):
        return None
    return int(lx * frame.width / w_pt), int(ly * frame.height / h_pt)
