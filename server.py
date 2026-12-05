#!/usr/bin/env python3
"""WeChat AI Bridge — MCP stdio server (zero-dependency, JSON-RPC 2.0)

适配微信 4.1.x macOS 解密后的 WCDB 库结构（2026-11-27 实测）：
- plain/message_0.db: 每会话一张 `Msg_<md5(user_name)>` 表 + Name2Id 会话清单
  Msg 列: local_id, server_id, local_type, sort_seq, real_sender_id,
          create_time(Unix 秒), server_seq, source, message_content, ...
- plain/contact.db:  contact 表 (username/remark/nick_name/alias/...)
- 关键语义: real_sender_id == 3 => 本人; 群消息内容前缀 `wxid_xxx:` 为发言人;
            自己发的群消息无前缀; 撤回/系统消息 real_sender_id == 9 或含 revokemsg XML

2026-11-28 修复: 约 5% 消息（引用回复/转账/红包/链接/文件/长文字等）的
message_content 实为 zstd 压缩数据（魔数 28 b5 2f fd），解压后是 appmsg XML
或纯文本。local_type >= 2^31 的复合消息 = (appmsg_type << 28) | 49；
local_type == 1 的文本消息同样可能被 zstd 压缩。
"""
import argparse, hashlib, html, json, os, re, shutil, sqlite3, subprocess, sys, time
from datetime import datetime

try:
    import zstandard as _zstd_mod
except Exception:
    _zstd_mod = None
ZSTD_CLI = shutil.which("zstd") or next(
    (p for p in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd") if os.access(p, os.X_OK)), "")

BRIDGE_DIR = os.path.dirname(os.path.abspath(__file__))
PLAIN_DIR = os.path.join(BRIDGE_DIR, "plain")
MSG_DB = os.path.join(PLAIN_DIR, "message_0.db")
CONTACT_DB = os.path.join(PLAIN_DIR, "contact.db")
SYNC_SCRIPT = os.path.join(BRIDGE_DIR, "sync.sh")
SYNC_MAX_AGE = int(os.environ.get("WECHAT_SYNC_MAX_AGE", "20"))
SYNC_TIMEOUT = int(os.environ.get("WECHAT_SYNC_TIMEOUT", "150"))
# 整合版（2026-12-02）：发送走 wechat-cli4x（截图+OCR+CGEvent 驱动微信 4.2.x），
# 读消息仍走本文件的原库直读。wechat-cli4x 源码在 ~/tools/wechat-cli/src/wx4x/main.swift。
BUNDLED_CLI = os.path.join(BRIDGE_DIR, "bin", "wechat-cli4x")
INSTALLED_CLI = os.path.expanduser("~/tools/wechat-cli/wechat-cli4x")
WECHAT_CLI = os.environ.get("WECHAT_CLI") or (
    INSTALLED_CLI if os.path.isfile(INSTALLED_CLI) else BUNDLED_CLI)
SCREEN_ONLY = False
PORTABLE = None
PORTABLE_TOOLS = None

SELF_SENDER_ID = 3   # 实测: 微信 4.1.x real_sender_id=3 恒为本人
SYS_SENDER_ID = 9    # 系统/撤回消息

TYPE_LABELS = {
    1: "文本", 3: "图片", 34: "语音", 42: "名片", 43: "视频", 47: "表情",
    49: "文件", 50: "通话", 10000: "系统消息", 10002: "拍一拍",
    25769803825: "文件",   # 实测: 4.1.x 文件消息 local_type = 0x600000011
}
# 复合消息内 appmsg XML 的 type 字段语义（含引用回复/转账/红包）
APPMSG_TYPE_LABELS = {
    1: "文本", 2: "图片", 3: "音乐", 4: "视频", 5: "链接", 6: "文件",
    8: "表情", 17: "位置", 19: "聊天记录", 33: "小程序", 36: "音乐",
    47: "引用", 49: "引用回复", 51: "视频号", 57: "引用回复",
    62: "拍一拍", 87: "群公告", 92: "语音", 2000: "转账", 2001: "红包",
}
MEDIA_DIR = os.path.join(BRIDGE_DIR, "media")
MEDIA_TYPES = {"image": 3, "video": 43, "file": 25769803825}
COMPOSITE_FLAG = 2 ** 31          # local_type 超过此值 => 复合消息（位标志编码）
MAX_TEXT_LEN = 2000               # 单条消息文本截断长度

# ---------------------------------------------------------------- utils

def iso(ts):
    """unix 秒 -> 'YYYY-MM-DD HH:MM:SS'"""
    try:
        return datetime.fromtimestamp(int(ts)).strftime("%Y-%m-%d %H:%M:%S")
    except Exception:
        return str(ts)

def parse_time(s):
    """'YYYY-MM-DD HH:MM:SS' / ISO / epoch 字符串 -> epoch 秒, 失败返回 None"""
    if s is None:
        return None
    if isinstance(s, (int, float)):
        return int(s)
    s = str(s).strip()
    if not s:
        return None
    if re.fullmatch(r"\d{9,13}", s):
        return int(s[:10])
    for fmt in ("%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%S", "%Y-%m-%d"):
        try:
            return int(datetime.strptime(s, fmt).timestamp())
        except ValueError:
            continue
    return None

def _as_text(raw):
    if raw is None:
        return ""
    if isinstance(raw, (bytes, bytearray)):
        try:
            return raw.decode("utf-8", "ignore")
        except Exception:
            return ""
    return str(raw)

ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"

def inflate_zstd(raw):
    """zstd 压缩 BLOB -> 明文 str，未压缩或失败返回 None。

    微信 4.1.x 的 message_content 可能整条是 zstd 帧（魔数 28 b5 2f fd），
    解压后是 appmsg XML 或纯文本。分三层兜底：zstandard 单帧 -> 流式 -> zstd CLI。
    """
    if raw is None:
        return None
    if isinstance(raw, str):
        try:
            b = raw.encode("latin-1")   # _as_text 解码过的文本做无损往返
        except UnicodeEncodeError:      # 已是含中文的明文 -> 不可能带 zstd 魔数
            return None
    else:
        b = bytes(raw)
    i = b.find(ZSTD_MAGIC)
    if i < 0:
        return None
    frame = b[i:]
    if _zstd_mod is not None:
        d = _zstd_mod.ZstdDecompressor()
        try:
            out = d.decompress(frame, max_output_size=32 * 1024 * 1024)
            return out.decode("utf-8", "ignore")
        except Exception:
            try:
                out = d.stream_reader(frame).readall()
                return out.decode("utf-8", "ignore")
            except Exception:
                pass
    if os.path.exists(ZSTD_CLI):
        try:
            r = subprocess.run([ZSTD_CLI, "-d", "-c"], input=frame,
                               capture_output=True, timeout=10)
            if r.returncode == 0 and r.stdout:
                return r.stdout.decode("utf-8", "ignore")
        except Exception:
            pass
    return None

def _xml_field(text, tag):
    """提取 <tag ...>值</tag>，剥 CDATA，html.unescape。失败返回 ''。"""
    m = re.search(rf"<{tag}(?:\s[^>]*)?>(.*?)</{tag}>", text, re.S)
    if not m:
        return ""
    v = m.group(1)
    if v.startswith("<![CDATA[") and v.endswith("]]>"):
        v = v[9:-3]
    return html.unescape(v).strip()

def _refer_summary(content, depth=0):
    """refermsg.content -> 被引用消息的一句话摘要。content 须已 html.unescape。"""
    if not content or depth > 3:
        return content or ""
    s = content.strip()
    if "<videomsg" in s:
        return "[视频]"
    if re.search(r"<img\b", s):
        return "[图片]"
    if "<voicemsg" in s:
        return "[语音]"
    if "<emoji" in s:
        return "[表情]"
    if "<location" in s:
        return "[位置]"
    if "<appmsg" in s:                        # 被引用的是复合消息: 递归摘要
        atype = _xml_field(s, "type")
        try:
            at = int(atype) if atype else None
        except ValueError:
            at = None
        title = _xml_field(s, "title")
        des = _xml_field(s, "des")
        if at in (49, 57):                    # 嵌套引用
            m = re.search(r"<refermsg>.*?</refermsg>", s, re.S)
            rname = rc = ""
            if m:
                rname = _xml_field(m.group(0), "displayname")
                rc = _refer_summary(_xml_field(m.group(0), "content"), depth + 1)
            if rc:                            # 内层 refermsg 被截断时直接用内层标题
                base = f"引用 {rname}: {rc}" if rname else f"引用: {rc}"
                return f"{base}，回复「{title}」" if title else base
            return title or "[引用回复]"
        if at == 2000:
            return f"[转账] {des}" if des else "[转账]"
        if at == 2001:
            return f"[红包] {des}" if des else "[红包]"
        if at == 6:
            return f"[文件] {title}" if title else "[文件]"
        if at == 5:
            return f"[链接] {title}" if title else "[链接]"
        if at == 33:
            return f"[小程序] {title}" if title else "[小程序]"
        if at == 51:
            return f"[视频号] {title}" if title else "[视频号]"
        if at == 19:
            return f"[聊天记录] {title}" if title else "[聊天记录]"
        if title:
            return title
        return "[复合消息]"
    clean = re.sub(r"<[^>]+>", "", s).strip()   # 纯文本（剥 XML 残留）
    return clean or s

def parse_appmsg(text, local_type):
    """复合消息解压后的 appmsg XML -> 人读文本。返回 '' 表示解析失败。"""
    t = _xml_field(text, "type")
    try:
        atype = int(t) if t else None
    except ValueError:
        atype = None
    title = _xml_field(text, "title")
    des = _xml_field(text, "des")
    has_refer = "<refermsg>" in text           # 外层出现 refermsg 即引用回复(type 可能缺/错)
    if atype in (49, 57) or has_refer:        # 引用回复
        m = re.search(r"<refermsg>.*?</refermsg>", text, re.S)
        rname = rcontent = ""
        if m:
            rname = _xml_field(m.group(0), "displayname")   # 被引用人
            rcontent = _refer_summary(_xml_field(m.group(0), "content"))
        if rcontent:
            return f"[引用 {rname}: {rcontent}] {title}" if rname else f"[引用: {rcontent}] {title}"
        return f"[引用回复] {title}".strip()
    if atype == 2000:                         # 转账
        feedesc = _xml_field(text, "feedesc")     # wcpayinfo 内金额/去向
        if feedesc and feedesc not in des:
            return f"[转账] {des}（{feedesc}）" if des else f"[转账] {feedesc}"
        return f"[转账] {des}" if des else "[转账]"
    if atype == 2001:                         # 红包
        return f"[红包] {des}" if des else "[红包]"
    if atype == 6:                            # 文件
        return f"[文件] {title}" if title else "[文件]"
    if atype == 5:                            # 链接
        if title and des:
            return f"[链接] {title} — {des}"
        return f"[链接] {title or des}"
    if atype == 33:
        return f"[小程序] {title}" if title else "[小程序]"
    if atype == 51:
        return f"[视频号] {title}" if title else "[视频号]"
    if atype == 19:
        return f"[聊天记录] {title}" if title else "[聊天记录]"
    if atype == 62:
        return f"[拍一拍] {title}" if title else "[拍一拍]"
    if atype == 87:
        return f"[群公告] {title}" if title else "[群公告]"
    if atype == 17:
        return f"[位置] {title}" if title else "[位置]"
    if atype == 47:                           # 版本过低无法接收红包等系统提示
        content = _xml_field(text, "content")
        return f"[系统提示] {content}" if content else "[系统提示]"
    if atype in (2, 3, 4, 8, 92):
        return f"[{APPMSG_TYPE_LABELS.get(atype, '媒体')}] {title}".strip()
    if atype == 1 and title:
        return title
    # 未知类型: 有 title/des 就用文本, 否则按 local_type 给标签
    if title or des:
        return (title + (f" — {des}" if des else "")).strip()
    return ""

def clean_content(raw, local_type):
    """消息内容清洗: 解压 / 撤回识别 / appmsg 解析 / XML 剥离 / 截断"""
    if raw is None:
        raw = ""
    inflated = inflate_zstd(raw)               # 压缩 BLOB 优先解压
    text = inflated if inflated is not None else _as_text(raw)
    if "<sysmsg type=\"revokemsg\"" in text:
        return "[撤回了一条消息]"
    text = text.replace("\x00", "")
    # 复合消息(位标志编码) -> 解压出的 appmsg XML 解析成人读文本
    if local_type is not None and local_type >= COMPOSITE_FLAG:
        parsed = parse_appmsg(text, local_type)
        return (parsed or "[复合消息]")[:MAX_TEXT_LEN]
    # 常见系统消息 XML -> 只留类型标签
    m = re.search(r"<sysmsg type=\"([^\"]+)\"", text)
    if m and len(text) > 400 and m.group(1) != "revokemsg":
        return f"[系统消息:{m.group(1)}]"
    text = re.sub(r"<[^>]+>", "", text)          # 剥 XML 标签
    text = re.sub(r"\s+", " ", text).strip()
    # 二进制兜底: 引用/图片类消息的 message_content 可能是其他压缩/加密数据
    if text:
        ctrl = sum(1 for ch in text[:300] if ord(ch) < 9 or 14 <= ord(ch) <= 31)
        if ctrl > 8 or (ctrl > 3 and ctrl / max(1, len(text[:300])) > 0.05):
            return f"[{TYPE_LABELS.get(local_type, 'type_' + str(local_type))}]"
    if text:
        return text[:MAX_TEXT_LEN]
    # 空文本 -> 按类型给标签
    if local_type is not None:
        if local_type >= COMPOSITE_FLAG:
            return "[复合消息]"
        return f"[{TYPE_LABELS.get(local_type, 'type_' + str(local_type))}]"
    return ""

# ---------------------------------------------------------------- media

_FILE_EXT_RE = re.compile(rb"\.(pdf|docx?|xlsx?|pptx?|zip|rar|7z|txt|csv|png|jpe?g|mp4|mp3|mov|heic|pages|key|numbers)\b", re.I)

def parse_media_ref(blob):
    """从 packed_info_data 提取媒体引用。

    图片/视频: 32 位 hex md5（磁盘文件名 = md5 + 扩展名）
    文件:      UTF-8 文件名（磁盘按 年月/文件名 存放）
    返回 (md5, filename)，取不到为 None。
    """
    if not blob:
        return None, None
    raw = bytes(blob)
    md5 = None
    for m in re.finditer(rb"[0-9a-fA-F]{32}", raw):
        s = m.group(0).decode()
        if any(ch.isalpha() for ch in s[8:]):   # 防连续数字误报
            md5 = s.lower()
            break
    fname = None
    m = _FILE_EXT_RE.search(raw)
    if m:
        start = m.start()
        # 向前回溯找文件名起点（UTF-8 多字节 + 合法文件名字符）
        i = start
        while i > 0 and i > start - 160:
            ch = raw[i - 1]
            if ch > 127 or (0x20 <= ch < 127 and ch not in b'\\/:*?"<>|\x00'):
                i -= 1
            else:
                break
        try:
            fname = raw[i:m.end()].decode("utf-8")
        except UnicodeDecodeError:
            fname = None
    return md5, fname

def media_exists(path):
    return bool(path) and os.path.isfile(path) and os.path.getsize(path) > 0

# ---------------------------------------------------------------- store

class Store:
    def __init__(self):
        for f, name in ((MSG_DB, "message_0.db"), (CONTACT_DB, "contact.db")):
            if not os.path.isfile(f):
                raise RuntimeError(
                    f"缺少明文库 plain/{name}，无法查询历史记录。"
                    "可手动打开微信会话，用 wechat_read_screen 读取窗口中可见的文字。"
                )
        self.msg = sqlite3.connect(f"file:{MSG_DB}?mode=ro", uri=True)
        self.ct = sqlite3.connect(f"file:{CONTACT_DB}?mode=ro", uri=True)
        # 会话清单: Name2Id(user_name, is_session), is_session=0 => 自己
        self.sessions = []
        self.self_wxid = None
        try:
            for uname, is_sess in self.msg.execute("SELECT user_name, is_session FROM Name2Id"):
                self.sessions.append(uname)
                if not is_sess and self.self_wxid is None:
                    self.self_wxid = uname
        except sqlite3.Error:
            pass
        # 联系人缓存: username -> (remark, nick_name, alias)
        self.contacts = {}
        try:
            for uname, remark, nick, alias in self.ct.execute(
                "SELECT username, remark, nick_name, alias FROM contact"):
                self.contacts[uname] = (remark or "", nick or "", alias or "")
        except sqlite3.Error:
            pass
        self._chat_cache = {}

    # ---------------- 基础映射 ----------------
    def _table(self, uname):
        return "Msg_" + hashlib.md5(uname.encode("utf-8")).hexdigest()

    def _has_table(self, name):
        try:
            self.msg.execute(f'SELECT 1 FROM "{name}" LIMIT 1')
            return True
        except sqlite3.Error:
            return False

    def display(self, uname):
        """wxid -> 显示名 (remark || nick_name || alias || 原 wxid)"""
        if uname in self.contacts:
            remark, nick, alias = self.contacts[uname]
            return remark or nick or alias or uname
        return uname

    def is_group(self, uname):
        return uname.endswith("@chatroom") or "@chatroom" in uname

    def find_chat(self, name):
        """按 username 精确匹配; 或按显示名/备注模糊匹配 -> username 列表"""
        if name in self.sessions:
            return name
        if name in self.contacts and name in self.sessions:
            return name
        hits = []
        key = name.lower()
        for uname in self.sessions:
            disp = self.display(uname).lower()
            if key in uname.lower() or (key and key in disp):
                hits.append(uname)
        return hits  # [] 或候选列表

    # ---------------- 发送者判断 ----------------
    def resolve_sender(self, uname, real_sender_id, content):
        """返回 (sender_wxid, is_me)。群消息利用内容前缀精确定位发言人。"""
        if real_sender_id == SELF_SENDER_ID:
            return self.self_wxid or uname, True
        if real_sender_id == SYS_SENDER_ID:
            return None, False  # 系统
        content = _as_text(content)
        if self.is_group(uname) and content:
            m = re.match(r"^wxid_[0-9A-Za-z_\-]+:", content)
            if m:
                wx = m.group(0)[:-1]
                return wx, wx == self.self_wxid
            m = re.match(r"^[a-z]+_[0-9A-Za-z_\-]+:", content)  # gh_/filehelper 等
            if m:
                return m.group(0)[:-1], False
            return None, False  # 群内无法确定发言人（复合消息等）
        # 单聊: 对方即会话本人
        if uname == self.self_wxid:
            return uname, True
        return uname, False

    @staticmethod
    def strip_prefix(uname, content):
        """群消息剥发言人前缀; 单聊原样。"""
        content = _as_text(content)
        if content and (uname.endswith("@chatroom") or "@chatroom" in uname):
            return re.sub(r"^(wxid_[0-9A-Za-z_\-]+|[a-z]+_[0-9A-Za-z_\-]+):\s*", "", content)
        return content

    def render(self, uname, row):
        """一行消息 -> 结构化 dict"""
        (local_id, local_type, sort_seq, sender_id, create_time, content) = row
        # 群消息发言人前缀位于压缩内容内部: 先解压再做 sender 判定与剥前缀
        work = inflate_zstd(content)
        if work is None:
            work = content
        sender_wxid, is_me = self.resolve_sender(uname, sender_id, work)
        body = clean_content(self.strip_prefix(uname, work), local_type)
        sender_disp = "我" if is_me else (self.display(sender_wxid) if sender_wxid else "系统")
        label = TYPE_LABELS.get(local_type)
        if not label:
            m = re.match(r"^\[([^\]:]+)\]", body)   # 从渲染文本取类型标签
            label = m.group(1) if m else ("复合消息" if local_type and local_type >= COMPOSITE_FLAG
                                          else f"type_{local_type}")
        return {
            "id": local_id,
            "time": iso(create_time),
            "ts": create_time,
            "chat": uname,
            "chat_display": self.display(uname),
            "sender": sender_disp,
            "sender_wxid": sender_wxid,
            "is_me": is_me,
            "type": local_type,
            "type_label": label,
            "content": body,
        }

    # ---------------- 工具实现 ----------------
    def list_chats(self, limit=200):
        out = []
        for uname in self.sessions:
            if uname == self.self_wxid:
                continue
            t = self._table(uname)
            if not self._has_table(t):
                continue
            try:
                cnt = self.msg.execute(f'SELECT COUNT(*) FROM "{t}"').fetchone()[0]
                last = self.msg.execute(
                    f'SELECT create_time FROM "{t}" ORDER BY create_time DESC LIMIT 1'
                ).fetchone()
            except sqlite3.Error:
                continue
            out.append({
                "username": uname,
                "display": self.display(uname),
                "is_group": self.is_group(uname),
                "msg_count": cnt,
                "last_time": iso(last[0]) if last else None,
            })
        out.sort(key=lambda c: c["msg_count"], reverse=True)
        return out[:limit]

    def recent_messages(self, limit=20, before=None):
        """跨会话最新消息: 每表取最新一条再按时间合并取前 N"""
        before_ts = parse_time(before)
        per_chat = max(3, limit)
        pool = []
        for uname in self.sessions:
            t = self._table(uname)
            if not self._has_table(t):
                continue
            q = f'SELECT local_id, local_type, sort_seq, real_sender_id, create_time, message_content FROM "{t}"'
            args = []
            if before_ts:
                q += " WHERE create_time < ?"
                args.append(before_ts)
            q += " ORDER BY create_time DESC, local_id DESC LIMIT ?"
            args.append(per_chat)
            try:
                for row in self.msg.execute(q, args):
                    pool.append(self.render(uname, row))
            except sqlite3.Error:
                continue
        pool.sort(key=lambda m: (m["ts"], m["id"]), reverse=True)
        return pool[:limit]

    def chat_history(self, chat, limit=50, before=None):
        hits = self.find_chat(chat)
        if hits == [] or isinstance(hits, str) is False and len(hits) == 0:
            return {"error": f"未找到会话: {chat}"}
        if isinstance(hits, str):
            hits = [hits]
        if len(hits) > 1:
            return {"ambiguous": hits[:10], "hint": "匹配到多个会话，请用完整 wxid 或更精确的名称"}
        uname = hits[0]
        t = self._table(uname)
        before_ts = parse_time(before)
        q = f'SELECT local_id, local_type, sort_seq, real_sender_id, create_time, message_content FROM "{t}"'
        args = []
        if before_ts:
            q += " WHERE create_time < ?"
            args.append(before_ts)
        q += " ORDER BY create_time DESC, local_id DESC LIMIT ?"
        args.append(limit)
        rows = self.msg.execute(q, args).fetchall()
        msgs = [self.render(uname, r) for r in rows]
        return {
            "chat": uname,
            "chat_display": self.display(uname),
            "is_group": self.is_group(uname),
            "count": len(msgs),
            "before": before_ts,
            "next_before": msgs[-1]["ts"] if msgs else None,  # 翻页游标
            "messages": msgs,
        }

    def search_messages(self, query, limit=30):
        q = query
        found = []
        seen = set()
        # 压缩消息(zstd BLOB)LIKE 匹配不到: 用魔数过滤后解压再 Python 匹配
        magic = "X'28B52FFD' || '%'"
        for uname in self.sessions:
            t = self._table(uname)
            if not self._has_table(t):
                continue
            try:
                rows = self.msg.execute(
                    f'SELECT local_id, local_type, sort_seq, real_sender_id, create_time, message_content '
                    f'FROM "{t}" WHERE message_content LIKE ? ORDER BY create_time DESC LIMIT ?',
                    (f"%{q}%", limit)).fetchall()
            except sqlite3.Error:
                rows = []
            for row in rows:
                key = (uname, row[0])
                if key not in seen:
                    seen.add(key)
                    found.append(self.render(uname, row))
            try:
                zrows = self.msg.execute(
                    f'SELECT local_id, local_type, sort_seq, real_sender_id, create_time, message_content '
                    f'FROM "{t}" WHERE message_content LIKE {magic}').fetchall()
            except sqlite3.Error:
                zrows = []
            for row in zrows:
                key = (uname, row[0])
                if key in seen:
                    continue
                work = inflate_zstd(row[5])
                if not work:
                    continue
                body = clean_content(self.strip_prefix(uname, work), row[1])
                if q not in work and q not in body:
                    continue
                seen.add(key)
                found.append(self.render(uname, row))
        found.sort(key=lambda m: (m["ts"], m["id"]), reverse=True)
        return found[:limit]

    def search_contacts(self, query, limit=30):
        q = f"%{query}%"
        out = []
        try:
            rows = self.ct.execute(
                "SELECT username, remark, nick_name, alias FROM contact "
                "WHERE username LIKE ? OR remark LIKE ? OR nick_name LIKE ? OR alias LIKE ? LIMIT ?",
                (q, q, q, q, limit * 3)).fetchall()
        except sqlite3.Error:
            return out
        for uname, remark, nick, alias in rows:
            out.append({
                "username": uname,
                "display": remark or nick or alias or uname,
                "remark": remark, "nick_name": nick, "alias": alias,
                "is_group": self.is_group(uname),
            })
        return out[:limit]

    # ---------------- 媒体 ----------------
    def _media_path(self, uname, mtype, ref_md5, ref_name, ts):
        """拼出 media/ 下导出文件的路径，不存在返回 None。
        图片: media/img/<md5(会话)>/<YYYY-MM>/Img/<md5>.<ext>（原图优先，缩略图兜底）
        视频: media/video/<YYYY-MM>/<md5>.mp4
        文件: media/file/<YYYY-MM>/<文件名>（精确匹配，失败去掉 (n) 后缀重试）"""
        ymd = datetime.fromtimestamp(int(ts)).strftime("%Y-%m")
        if mtype == 3:
            if not ref_md5:
                return None
            base = os.path.join(MEDIA_DIR, "img", self._table(uname)[4:], ymd, "Img")
            for tag in ("", "_t"):
                for ext in ("jpg", "jpeg", "png", "gif", "webp", "bmp", "hevc", "tif"):
                    p = os.path.join(base, f"{ref_md5}{tag}.{ext}")
                    if media_exists(p):
                        return p
            return None
        if mtype == 43:
            if not ref_md5:
                return None
            base = os.path.join(MEDIA_DIR, "video", ymd)
            for ext in ("mp4", "mov"):
                p = os.path.join(base, f"{ref_md5}.{ext}")
                if media_exists(p):
                    return p
            return None
        if ref_name:
            base = os.path.join(MEDIA_DIR, "file", ymd)
            cands = [ref_name]
            stem, ext = os.path.splitext(ref_name)
            if re.search(r"\(\d+\)$", stem):
                cands.append(re.sub(r"\(\d+\)$", "", stem) + ext)
            for c in cands:
                p = os.path.join(base, c)
                if media_exists(p):
                    return p
            # 目录里模糊匹配（微信会在磁盘重命名去重）
            if os.path.isdir(base):
                stem_l = stem.lower()
                for fn in os.listdir(base):
                    if fn.lower() == ref_name.lower() or fn.lower().startswith(stem_l):
                        return os.path.join(base, fn)
        return None

    def _media_row(self, uname, row):
        lid, ts, ltype, pid = row[0], row[1], row[2], row[3]
        md5, fname = parse_media_ref(pid)
        mtype = 3 if ltype == 3 else (43 if ltype == 43 else 25769803825)
        path = self._media_path(uname, mtype, md5, fname, ts)
        return {
            "local_id": lid,
            "time": iso(ts),
            "type": "image" if mtype == 3 else ("video" if mtype == 43 else "file"),
            "md5": md5, "file_name": fname,
            "path": path, "available": path is not None,
        }

    def chat_media(self, chat, mtype="all", limit=30, before=None):
        """指定会话的媒体消息清单（附本地导出路径）。mtype: all|image|video|file"""
        hits = self.find_chat(chat)
        if not hits:
            return {"error": f"未找到会话: {chat}"}
        if isinstance(hits, str):
            hits = [hits]
        if len(hits) > 1:
            return {"ambiguous": hits[:10], "hint": "匹配到多个会话，请用完整 wxid 或更精确的名称"}
        uname = hits[0]
        tbl = self._table(uname)
        if not self._has_table(tbl):
            return {"error": f"会话 {chat} 无消息表"}
        types = (3, 43, 25769803825) if mtype == "all" else (MEDIA_TYPES.get(mtype, 0),)
        before_ts = parse_time(before) if before else None
        sql = f"SELECT local_id, create_time, local_type, packed_info_data FROM {tbl} " \
              f"WHERE local_type IN ({','.join('?' * len(types))})"
        args = list(types)
        if before_ts:
            sql += " AND create_time < ?"
            args.append(before_ts)
        sql += " ORDER BY create_time DESC, local_id DESC LIMIT ?"
        args.append(limit)
        try:
            rows = self.msg.execute(sql, args).fetchall()
        except sqlite3.Error as e:
            return {"error": str(e)}
        out = [self._media_row(uname, r) for r in rows]
        return {
            "chat": chat, "username": uname, "type": mtype,
            "count": len(out), "media": out,
            "next_before": iso(out[-1]["time"]) if len(out) == limit else None,
        }

    def get_media(self, chat, local_id):
        """按 local_id 取单条媒体消息的本地路径"""
        hits = self.find_chat(chat)
        if not hits:
            return {"error": f"未找到会话: {chat}"}
        if isinstance(hits, str):
            hits = [hits]
        if len(hits) > 1:
            return {"ambiguous": hits[:10], "hint": "匹配到多个会话，请用完整 wxid 或更精确的名称"}
        uname = hits[0]
        tbl = self._table(uname)
        try:
            row = self.msg.execute(
                f"SELECT local_id, create_time, local_type, packed_info_data FROM {tbl} WHERE local_id=?",
                (local_id,)).fetchone()
        except sqlite3.Error as e:
            return {"error": str(e)}
        if row is None:
            return {"error": f"会话 {chat} 无 local_id={local_id} 的消息"}
        return self._media_row(uname, row)

# ---------------------------------------------------------------- wecom

WECOM_PLAIN_DIR = os.path.join(BRIDGE_DIR, "plain_wecom")
WECOM_MSG_DB = os.path.join(WECOM_PLAIN_DIR, "message.db")
WECOM_USER_DB = os.path.join(WECOM_PLAIN_DIR, "user.db")
WECOM_SESSION_DB = os.path.join(WECOM_PLAIN_DIR, "session.db")
WECOM_SYNC_SCRIPT = os.path.join(BRIDGE_DIR, "sync-wecom.sh")

WECOM_MSG_TABLES = ("message_table", "message_small_table", "kf_message_tableV1")
WECOM_MSG_TYPES = {
    0: "text", 2: "text", 4: "image", 7: "voice", 14: "引用",
    15: "image/file", 16: "file", 10: "邮件", 26: "红包", 29: "表情",
    31: "链接", 38: "app_message", 40: "call", 101: "视频",
    213: "接龙", 502: "入群", 539: "收款统计", 573: "客户统计",
    590: "收款", 591: "收款", 1001: "应用消息", 1002: "状态",
    1011: "meeting", 1022: "入群", 1023: "状态", 503: "status",
}
WECOM_NO_TEXT_TYPES = {4, 7, 14, 15, 16, 26, 29, 101, 40, 1011}
WECOM_SESSION_PREFIX = {"R:": "群聊", "S:": "单聊", "M:": "微信联系人",
                        "O:": "应用", "Y:": "系统"}

# 企业微信 protobuf content 里可读文本提取（中文/ASCII 连续段）
_WECOM_TEXT_RE = re.compile(
    r"[\u4e00-\u9fff\u3000-\u303f\uff00-\uffefa-zA-Z0-9]"
    r"[\u4e00-\u9fff\u3000-\u303f\uff00-\uffefa-zA-Z0-9 .,;:!?，。！？、；："
    r"\u2018\u2019\u201c\u201d（）【】《》\-_/@#\n\r\t]*")

def wecom_parse_content(raw):
    """企业微信 protobuf content -> 可读文本。失败返回空串。"""
    if raw is None:
        return ""
    if isinstance(raw, str):
        return raw.strip()
    b = bytes(raw)
    try:
        s = b.decode("utf-8", "ignore")
        chunks = []
        for c in _WECOM_TEXT_RE.findall(s):
            c = c.strip()
            if not c:
                continue
            # 纯 hex 串（≥16 位）是二进制字段被误提取，不是文本
            if len(c) >= 16 and re.fullmatch(r"[0-9a-fA-F]+", c):
                continue
            has_cjk = any("\u4e00" <= ch <= "\u9fff" for ch in c)
            # 短文本（如 "1"、"好"）在很短的消息里是完整内容
            if has_cjk and len(c) >= 1:
                chunks.append(c)
            elif not has_cjk and (len(c) >= 3 or (len(c) >= 1 and len(b) <= 32)):
                chunks.append(c)
        if chunks:
            return " ".join(chunks)[:MAX_TEXT_LEN]
    except Exception:
        pass
    try:
        s = b.decode("latin1")
        chunks = [c.strip() for c in re.findall(r"[\u4e00-\u9fff]|[a-zA-Z0-9 .,;:!?]+", s)
                  if c.strip() and (len(c.strip()) >= 3 or len(b) <= 32)
                  and not re.fullmatch(r"[0-9a-fA-F]{16,}", c.strip())]
        if chunks:
            return " ".join(chunks)[:MAX_TEXT_LEN]
    except Exception:
        pass
    return ""


class WeComStore:
    """企业微信解密库（plain_wecom/）读取器。库缺失时静默降级。"""

    def __init__(self):
        self.available = os.path.exists(WECOM_MSG_DB)
        self.msg = self.ct = self.ss = None
        self.users = {}
        self.sessions = {}
        if not self.available:
            return
        try:
            self.msg = sqlite3.connect(f"file:{WECOM_MSG_DB}?mode=ro", uri=True)
        except sqlite3.Error:
            self.available = False
            return
        if os.path.exists(WECOM_USER_DB):
            try:
                self.ct = sqlite3.connect(f"file:{WECOM_USER_DB}?mode=ro", uri=True)
                try:
                    for uid, name, real, acct, corp in self.ct.execute(
                            "SELECT id, name, real_name, account, external_corp_name FROM user_table"):
                        disp = real or name or acct or ""
                        if corp and corp not in disp:
                            disp = f"{disp} ({corp})" if disp else corp
                        if disp:
                            self.users[int(uid)] = disp
                except sqlite3.Error:
                    pass
                try:
                    for uid, r1, r2, r3 in self.ct.execute(
                            "SELECT user_id, remarks, real_remarks, corp_remark FROM external_user_relation_v3"):
                        if int(uid) not in self.users:
                            disp = r1 or r2 or r3 or ""
                            if disp:
                                self.users[int(uid)] = disp
                except sqlite3.Error:
                    pass
            except sqlite3.Error:
                self.ct = None
        if os.path.exists(WECOM_SESSION_DB):
            try:
                self.ss = sqlite3.connect(f"file:{WECOM_SESSION_DB}?mode=ro", uri=True)
                try:
                    for cid, name, last_t, last_id in self.ss.execute(
                            "SELECT id, name, last_message_time, last_message_id "
                            "FROM conversation_table"):
                        self.sessions[cid] = {
                            "name": name or "", "last_time": last_t, "last_id": last_id}
                except sqlite3.Error:
                    pass
                # 群成员昵称（conversation_member_nickname_table）优先于 user_table 真名：
                # 打手在群里靠昵称认人。取出现最多的昵称。
                nick_freq = {}
                try:
                    for _room, uid, nick in self.ss.execute(
                            "SELECT room_id, userid, nickname FROM conversation_member_nickname_table"):
                        if not nick:
                            continue
                        try:
                            uid = int(uid)
                        except (TypeError, ValueError):
                            continue
                        freq = nick_freq.setdefault(uid, {})
                        freq[nick] = freq.get(nick, 0) + 1
                except sqlite3.Error:
                    pass
                self.nicks = {uid: max(freq, key=freq.get)
                              for uid, freq in nick_freq.items() if freq}
            except sqlite3.Error:
                self.ss = None
        if not getattr(self, "nicks", None):
            self.nicks = {}
        # 自己的 vid：从 WXWork Data 下的账户目录名解析（格式 <self_vid>）
        self.self_vid = None
        try:
            base = os.path.expanduser(
                "~/Library/Containers/com.tencent.WeWorkMac/Data/Library/"
                "Application Support/WXWork/Data")
            for entry in os.listdir(base):
                p = os.path.join(base, entry, "Data", "message.db")
                if os.path.isdir(os.path.dirname(p)) and os.path.exists(p):
                    self.self_vid = entry
                    break
        except OSError:
            pass

    # ---------------- 映射 ----------------
    @staticmethod
    def session_kind(cid):
        return WECOM_SESSION_PREFIX.get(cid[:2], "other")

    def display_user(self, uid):
        try:
            k = int(uid)
        except (TypeError, ValueError):
            return str(uid)
        nick = self.nicks.get(k)
        if nick:
            return nick
        return self.users.get(k, str(uid))

    def display_session(self, cid):
        s = self.sessions.get(cid)
        if s and s["name"]:
            return s["name"]
        if cid.startswith("S:") and self.self_vid:
            parts = cid[2:].split("_")
            other = [p for p in parts if p != self.self_vid]
            if other:
                return self.display_user(other[0])
        return cid

    def _is_self(self, uid):
        # 自己的 vid 从 WXWork Data 账户目录名解析得到
        if self.self_vid:
            return str(uid) == self.self_vid
        return False

    # ---------------- 工具实现 ----------------
    def render_content(self, ct, content):
        """content -> 文本；无文本类型（图片/语音/引用等）回退为 [类型名]"""
        # 引用消息内容里只有被引用消息的 UUID，没有正文（客户端按 UUID 解析）
        if ct == 14:
            return "[引用]"
        text = wecom_parse_content(content)
        if text:
            return text
        if ct in WECOM_NO_TEXT_TYPES:
            return f"[{WECOM_MSG_TYPES.get(ct, f'type_{ct}')}]"
        return ""

    def list_chats(self, limit=100):
        if not self.available:
            return {"error": "企业微信明文库不可用（plain_wecom/message.db 不存在）。"
                             "先提取密钥: sudo python3 tools/wecom_key_extract.py"}
        out = []
        # 从 message 表聚合会话消息数 + 最后时间
        counts, lasts = {}, {}
        try:
            for tbl in WECOM_MSG_TABLES:
                for cid, cnt, last_t in self.msg.execute(
                        f'SELECT conversation_id, COUNT(*), MAX(send_time) FROM "{tbl}" GROUP BY conversation_id'):
                    counts[cid] = counts.get(cid, 0) + (cnt or 0)
                    lasts[cid] = max(lasts.get(cid, 0) or 0, last_t or 0)
        except sqlite3.Error:
            pass
        for cid, cnt in counts.items():
            lt = lasts.get(cid)
            out.append({
                "conversation_id": cid,
                "display": self.display_session(cid),
                "kind": self.session_kind(cid),
                "msg_count": cnt,
                "last_time": iso(lt) if lt else None,
            })
        out.sort(key=lambda c: c["msg_count"], reverse=True)
        return out[:limit]

    def _query_msgs(self, conversation_id, limit=50, before=None, content_type=None):
        """三个消息表合并查询，按 sequence 倒序。"""
        rows = []
        for tbl in WECOM_MSG_TABLES:
            q = (f'SELECT message_id, server_id, sequence, sender_id, conversation_id, '
                 f'content_type, send_time, flag, content FROM "{tbl}" WHERE conversation_id = ?')
            args = [conversation_id]
            if content_type is not None:
                q += " AND content_type = ?"
                args.append(content_type)
            if before:
                q += " AND send_time < ?"
                args.append(before)
            q += " ORDER BY sequence DESC LIMIT ?"
            args.append(limit * 2)
            try:
                rows.extend(self.msg.execute(q, args).fetchall())
            except sqlite3.Error:
                pass
        rows.sort(key=lambda r: (r[2] or 0), reverse=True)
        return rows[:limit]

    def chat_history(self, conversation_id, limit=50, before=None):
        if not self.available:
            return {"error": "企业微信明文库不可用"}
        before_ts = parse_time(before)
        before_s = before_ts if before_ts else None
        msgs = []
        for r in self._query_msgs(conversation_id, limit, before_s):
            (mid, sid, seq, sender, cid, ct, send_t, flag, content) = r
            msgs.append({
                "message_id": mid,
                "server_id": sid,
                "sequence": seq,
                "sender_id": sender,
                "sender": self.display_user(sender),
                "conversation_id": cid,
                "content_type": ct,
                "type_name": WECOM_MSG_TYPES.get(ct, f"type_{ct}"),
                "time": iso(send_t) if send_t else None,
                "ts": send_t if send_t else None,
                "flag": flag,
                "content": self.render_content(ct, content),
            })
        if not msgs:
            return {"error": f"会话 {conversation_id} 无消息"}
        return {
            "conversation_id": conversation_id,
            "display": self.display_session(conversation_id),
            "kind": self.session_kind(conversation_id),
            "count": len(msgs),
            "next_before": msgs[-1]["ts"] if msgs else None,
            "messages": msgs,
        }

    def recent_messages(self, limit=20):
        """跨会话最新消息（按 send_time 合并）"""
        if not self.available:
            return {"error": "企业微信明文库不可用"}
        pool = []
        try:
            for tbl in WECOM_MSG_TABLES:
                rows = self.msg.execute(
                    f'SELECT message_id, server_id, sequence, sender_id, conversation_id, '
                    f'content_type, send_time, flag, content FROM "{tbl}" '
                    f'ORDER BY send_time DESC LIMIT ?', (limit * 3,)).fetchall()
                for r in rows:
                    (mid, sid, seq, sender, cid, ct, send_t, flag, content) = r
                    pool.append({
                        "message_id": mid, "sequence": seq,
                        "sender_id": sender, "sender": self.display_user(sender),
                        "conversation_id": cid, "chat_display": self.display_session(cid),
                        "kind": self.session_kind(cid),
                        "content_type": ct, "type_name": WECOM_MSG_TYPES.get(ct, f"type_{ct}"),
                        "time": iso(send_t) if send_t else None,
                        "ts": send_t if send_t else None,
                        "content": self.render_content(ct, content),
                    })
        except sqlite3.Error:
            pass
        pool.sort(key=lambda m: (m["ts"] or 0, m["sequence"] or 0), reverse=True)
        return pool[:limit]

    def search_messages(self, query, limit=30):
        if not self.available:
            return {"error": "企业微信明文库不可用"}
        found = []
        q = query
        for tbl in WECOM_MSG_TABLES:
            try:
                for r in self.msg.execute(
                        f'SELECT message_id, server_id, sequence, sender_id, conversation_id, '
                        f'content_type, send_time, flag, content FROM "{tbl}" '
                        f'WHERE instr(content, ?) > 0 ORDER BY send_time DESC LIMIT ?', (q, limit)):
                    (mid, sid, seq, sender, cid, ct, send_t, flag, content) = r
                    found.append({
                        "message_id": mid, "sequence": seq,
                        "sender_id": sender, "sender": self.display_user(sender),
                        "conversation_id": cid, "chat_display": self.display_session(cid),
                        "kind": self.session_kind(cid),
                        "content_type": ct, "type_name": WECOM_MSG_TYPES.get(ct, f"type_{ct}"),
                        "time": iso(send_t) if send_t else None,
                        "content": self.render_content(ct, content),
                    })
            except sqlite3.Error:
                pass
        found.sort(key=lambda m: (m.get("time") or ""), reverse=True)
        return found[:limit]

    def search_contacts(self, query, limit=30):
        if not self.available or (not self.users and not self.nicks):
            return {"error": "企业微信联系人库不可用"}
        key = query.lower()
        out = []
        seen = set()
        for uid, disp in self.users.items():
            if key in disp.lower() or key in str(uid):
                out.append({"id": uid, "display": disp})
                seen.add(uid)
                if len(out) >= limit:
                    break
        if len(out) < limit:
            for uid, nick in sorted(self.nicks.items(), key=lambda x: x[0]):
                if uid in seen:
                    continue
                if key in nick.lower() or key in str(uid):
                    out.append({"id": uid, "display": nick})
                    if len(out) >= limit:
                        break
        return out


# ---------------------------------------------------------------- sync

def _maybe_sync():
    """plain/.updated 超过 SYNC_MAX_AGE 秒 -> 后台跑 sync.sh 再重建 Store"""
    stamp = os.path.join(PLAIN_DIR, ".updated")
    try:
        age = time.time() - os.path.getmtime(stamp) if os.path.exists(stamp) else 1e9
    except OSError:
        age = 1e9
    if age <= SYNC_MAX_AGE:
        return None
    try:
        proc = subprocess.run(["/bin/bash", SYNC_SCRIPT], timeout=SYNC_TIMEOUT,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return proc.returncode == 0
    except Exception:
        return False

def _maybe_wecom_sync():
    """plain_wecom/.updated 过期 -> 后台跑 sync-wecom.sh。无 keys.json 时静默跳过。"""
    stamp = os.path.join(WECOM_PLAIN_DIR, ".updated")
    try:
        age = time.time() - os.path.getmtime(stamp) if os.path.exists(stamp) else 1e9
    except OSError:
        age = 1e9
    if age <= SYNC_MAX_AGE:
        return None
    if not os.path.exists(os.path.join(BRIDGE_DIR, "wecom_keys.json")):
        return None
    try:
        subprocess.run(["/bin/bash", WECOM_SYNC_SCRIPT], timeout=SYNC_TIMEOUT,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return True
    except Exception:
        return False

# ---------------------------------------------------------------- send（UI 自动化）
# 微信 4.2.1 主窗口内容自绘、AX 树为空，只能用「菜单命令 + 剪贴板粘贴 + 坐标点击」驱动：
#   激活微信 → 窗口>聊天 → 编辑>搜索 → 粘贴会话名 → 打开首个结果 → 粘贴正文 → 点「发送」
# 输入框里按 return 是换行不发送，所以发送靠点击输入框右下角的绿色「发送」按钮。
# 发送后轮询 plain/message_0.db（launchd 每 30 秒同步一次）确认消息落库。

WECHAT_BUNDLE = "com.tencent.xinWeChat"
SEND_MAX_LEN = 4000
SEND_LOCK_FILE = os.path.join(BRIDGE_DIR, ".send.lock")
SEND_AUDIT_LOG = os.path.join(BRIDGE_DIR, "send-audit.log")  # 只记时间/收件人/字数/结果，不记正文
SEND_VERIFY_TIMEOUT = int(os.environ.get("WECHAT_SEND_VERIFY_TIMEOUT", "60"))
# 搜索框可搜到的联系人类型：1 好友/公众号，2 群，5-7 企业微信联系人（3 是群里的陌生人，搜不到）
SEND_SEARCHABLE_TYPES = (1, 2, 5, 6, 7)
SEND_ALIASES = {"文件传输助手": "filehelper", "filehelper": "filehelper"}
# 界面参数（单位 pt，相对主窗口），2026-11-28 在 4.2.1 上实测
# 发送流程是否已在本机校准（能在发送前核对目标会话）。未校准时 wechat_send_message 只允许 dry_run。
SEND_UI_CALIBRATED = os.environ.get("WECHAT_SEND_CALIBRATED") == "1"
SEND_UI = {
    "send_dx": 44, "send_dy": 35,        # 「发送」按钮中心 = (窗口右边 - 44, 窗口底边 - 35)
    "open_mode": "enter",                 # 搜索后打开首个结果：enter 回车 / click 点击 result_dx,dy
    "result_dx": 160, "result_dy": 110,
    "settle_activate": 0.8, "settle_search": 1.5, "settle_open": 1.2,
    "min_win_w": 400, "min_win_h": 450,   # 小于此尺寸视为只有登录窗（未登录）
}

WECHAT_SEND_JXA = r"""
ObjC.import('Cocoa');
ObjC.import('CoreGraphics');

function postMouse(type, x, y) {
  var e = $.CGEventCreateMouseEvent(null, type, {x: x, y: y}, $.kCGMouseButtonLeft);
  $.CGEventPost($.kCGHIDEventTap, e);
}
function click(x, y) {
  postMouse($.kCGEventMouseMoved, x, y); delay(0.1);
  postMouse($.kCGEventLeftMouseDown, x, y); delay(0.06);
  postMouse($.kCGEventLeftMouseUp, x, y);
}
function savePasteboard(pb) {
  var out = [];
  var items = pb.pasteboardItems;
  if (!items || items.isNil()) return out;
  for (var i = 0; i < items.count; i++) {
    var it = items.objectAtIndex(i), ts = it.types, entry = [];
    for (var j = 0; j < ts.count; j++) {
      var t = ts.objectAtIndex(j), d = it.dataForType(t);
      if (d && !d.isNil()) entry.push([t, d]);
    }
    out.push(entry);
  }
  return out;
}
function restorePasteboard(pb, saved) {
  pb.clearContents;
  if (!saved.length) return;
  var arr = [];
  saved.forEach(function (entry) {
    var it = $.NSPasteboardItem.alloc.init;
    entry.forEach(function (p) { it.setDataForType(p[1], p[0]); });
    arr.push(it);
  });
  pb.writeObjects($(arr));
}
function setClipboard(pb, s) {
  pb.clearContents;
  pb.setStringForType($(s), $.NSPasteboardTypeString);
}
function frontName(se) {
  try { return se.processes.whose({frontmost: true})[0].name(); } catch (e) { return ''; }
}
function ensureFront(se) {
  var n = frontName(se);
  if (n !== 'WeChat') throw new Error('微信不在前台（当前前台: ' + n + '），已中止，避免把内容输进别的程序');
}
function mainWindow(proc, cfg) {
  var best = null;
  proc.windows().forEach(function (w) {
    var p = w.position(), s = w.size();
    if (!best || s[0] * s[1] > best.w * best.h) best = {x: p[0], y: p[1], w: s[0], h: s[1]};
  });
  if (!best || best.w < cfg.min_win_w || best.h < cfg.min_win_h) return null;
  return best;
}
function menu(proc, top, item) {
  proc.menuBars[0].menuBarItems.byName(top).menus[0].menuItems.byName(item).click();
}

function drive(cfg, se, pb, step) {
  var proc = se.processes.byName('WeChat');
  if (!proc.exists()) return {ok: false, stage: 'precheck', error: '微信未运行'};
  if (cfg.mode === 'state') {
    var ws = proc.windows().map(function (w) { return [w.position(), w.size()]; });
    return {ok: true, windows: ws, main: mainWindow(proc, cfg)};
  }
  Application('com.tencent.xinWeChat').activate();
  delay(cfg.settle_activate);
  ensureFront(se);
  var win = mainWindow(proc, cfg);
  if (!win) return {ok: false, stage: 'precheck', error: '没找到微信主窗口（可能未登录，只剩登录窗）'};
  step('activated ' + JSON.stringify(win));

  // 先切到通讯录再切回聊天，把键盘焦点从当前会话的输入框挪走，避免搜索词误粘进别人的输入框
  menu(proc, '窗口', '通讯录'); delay(0.4);
  ensureFront(se); menu(proc, '窗口', '聊天'); delay(0.5);
  ensureFront(se); menu(proc, '编辑', '搜索'); delay(0.6);
  setClipboard(pb, cfg.keyword);
  ensureFront(se); se.keystroke('a', {using: 'command down'}); delay(0.1);
  ensureFront(se); se.keystroke('v', {using: 'command down'});
  delay(cfg.settle_search);
  step('search pasted');
  if (cfg.stop_after === 'search') return {ok: true, stage: 'search', window: win};

  ensureFront(se);
  if (cfg.open_mode === 'click') click(win.x + cfg.result_dx, win.y + cfg.result_dy);
  else se.keyCode(36);
  delay(cfg.settle_open);
  step('chat opened (' + cfg.open_mode + ')');
  if (cfg.stop_after === 'open') return {ok: true, stage: 'open', window: win};

  setClipboard(pb, cfg.text);
  ensureFront(se); se.keystroke('v', {using: 'command down'});
  delay(0.6);
  step('text pasted');
  if (cfg.stop_after === 'paste') return {ok: true, stage: 'paste', window: win};

  win = mainWindow(proc, cfg) || win;
  ensureFront(se);
  var bx = win.x + win.w - cfg.send_dx, by = win.y + win.h - cfg.send_dy;
  click(bx, by);
  step('send clicked at ' + bx + ',' + by);
  delay(0.6);
  return {ok: true, stage: 'sent', window: win, send_button: [bx, by]};
}

function run(argv) {
  var cfg = JSON.parse(argv[0]);
  var log = [], t0 = Date.now();
  function step(s) { log.push(((Date.now() - t0) / 1000).toFixed(2) + 's ' + s); }
  var se = Application('System Events');
  var pb = $.NSPasteboard.generalPasteboard;
  var saved = cfg.mode === 'state' ? null : savePasteboard(pb);
  var prevFront = null;
  try { prevFront = se.processes.whose({frontmost: true})[0].bundleIdentifier(); } catch (e) {}
  var m0 = $.CGEventGetLocation($.CGEventCreate(null));
  var result;
  try {
    result = drive(cfg, se, pb, step);
  } catch (e) {
    result = {ok: false, stage: 'ui', error: String(e && e.message || e)};
  } finally {
    if (saved !== null) {
      delay(0.3);
      try { restorePasteboard(pb, saved); } catch (e) { log.push('clipboard restore failed: ' + e); }
      postMouse($.kCGEventMouseMoved, m0.x, m0.y);
      if (prevFront && prevFront !== 'com.tencent.xinWeChat' && !cfg.stop_after) {
        try { Application(prevFront).activate(); } catch (e) {}
      }
    }
  }
  result.log = log;
  return JSON.stringify(result);
}
"""


def _run_send_jxa(cfg, timeout=60):
    full = dict(SEND_UI)
    full.update(cfg)
    try:
        r = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-", json.dumps(full, ensure_ascii=False)],
                           input=WECHAT_SEND_JXA, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"ok": False, "stage": "ui", "error": "界面自动化超时"}
    out = (r.stdout or "").strip()
    try:
        return json.loads(out.splitlines()[-1]) if out else {
            "ok": False, "stage": "ui", "error": (r.stderr or "osascript 无输出").strip()[-500:]}
    except json.JSONDecodeError:
        return {"ok": False, "stage": "ui", "error": out[-500:] or r.stderr[-500:]}


def _resolve_send_target(store, to):
    """收件人 -> {"username", "display", "keyword"}；找不到/有歧义/搜索会撞名时返回 error。

    只接受精确匹配（wxid、备注、昵称、微信号之一完全相等），绝不模糊猜收件人。
    界面上是按 keyword 搜索后打开首个结果，所以还要求 keyword 不被别的联系人/群名包含，
    否则首个结果可能不是目标。"""
    to = (to or "").strip()
    if not to:
        return {"error": "缺少收件人 to"}
    try:
        rows = store.ct.execute(
            "SELECT username, remark, nick_name, alias, local_type, delete_flag FROM contact").fetchall()
    except sqlite3.Error as e:
        return {"error": f"读联系人库失败: {e}"}
    info = {r[0]: r for r in rows}
    searchable = [r for r in rows if r[4] in SEND_SEARCHABLE_TYPES and not r[5]]

    if to in SEND_ALIASES:
        uname = SEND_ALIASES[to]
    elif to in info:
        uname = to
    else:
        exact = sorted({r[0] for r in searchable if to in (r[1] or "", r[2] or "", r[3] or "")})
        if len(exact) > 1:
            return {"ambiguous": [{"username": u, "display": store.display(u)} for u in exact[:10]],
                    "hint": "多个联系人同名，请改用 username（wxid）指定"}
        if not exact:
            near = [{"username": r[0], "display": store.display(r[0])} for r in searchable
                    if to.lower() in f"{r[1] or ''}|{r[2] or ''}|{r[3] or ''}".lower()][:10]
            return {"error": f"没有备注/昵称/微信号完全等于「{to}」的联系人或群",
                    "candidates": near, "hint": "确认收件人后用完整备注名或 username 重试"}
        uname = exact[0]

    row = info.get(uname)
    if row is None:
        return {"error": f"联系人库里没有 {uname}"}
    if row[4] not in SEND_SEARCHABLE_TYPES or row[5]:
        return {"error": f"{store.display(uname)}（{uname}）不是好友/群，微信搜索框搜不到，无法发送"}
    keyword = (row[1] or row[2] or "").strip()
    if not keyword:
        return {"error": f"{uname} 没有备注和昵称，无法在微信里搜索定位"}
    kw = keyword.lower()
    clash = [r for r in searchable if r[0] != uname
             and (kw in (r[1] or "").lower() or kw in (r[2] or "").lower())]
    if clash:
        return {"error": f"搜索「{keyword}」还会搜到其他联系人/群，首个结果不一定是目标，已拒绝发送",
                "conflicts": [{"username": r[0], "display": store.display(r[0])} for r in clash[:10]],
                "hint": "可在微信里给目标设一个独有的备注名后重试"}
    return {"username": uname, "display": store.display(uname), "keyword": keyword,
            "is_group": store.is_group(uname)}


def _run_cli(args_list, timeout=150):
    """调用 wechat-cli4x，返回其 stdout 最后一行的 JSON；失败返回 {"error": ...}。"""
    try:
        r = subprocess.run([WECHAT_CLI] + list(args_list),
                           capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"error": "wechat-cli4x 执行超时"}
    except OSError as e:
        return {"error": f"无法执行 wechat-cli4x（{WECHAT_CLI}）: {e}"}
    out = (r.stdout or "").strip()
    if not out:
        return {"error": f"wechat-cli4x 无输出: {(r.stderr or '')[-300:]}"}
    try:
        return json.loads(out.splitlines()[-1])
    except json.JSONDecodeError:
        return {"error": f"wechat-cli4x 输出不是 JSON: {out[-300:]}"}


def _msg_body(content):
    z = inflate_zstd(content)
    return (z if z is not None else _as_text(content)).replace("\r\n", "\n").strip()


def _find_sent(uname, text, since_ts):
    """在目标会话表里找本人 since_ts 之后发出、正文一致的消息；找不到返回 None。"""
    want = text.replace("\r\n", "\n").strip()
    table = "Msg_" + hashlib.md5(uname.encode("utf-8")).hexdigest()
    con = sqlite3.connect(f"file:{MSG_DB}?mode=ro", uri=True)
    try:
        rows = con.execute(
            f'SELECT local_id, create_time, real_sender_id, message_content FROM "{table}" '
            f'WHERE create_time >= ? ORDER BY create_time DESC, local_id DESC LIMIT 30',
            (since_ts - 5,)).fetchall()
    except sqlite3.OperationalError as e:
        if "no such table" in str(e):
            return None
        raise
    finally:
        con.close()
    for lid, ts, sid, content in rows:
        if sid == SELF_SENDER_ID and _msg_body(content) == want:
            return {"local_id": lid, "time": iso(ts), "table": table}
    return None


def _find_misdelivered(text, since_ts):
    """目标会话没找到时，扫全部会话看是否发错了地方。"""
    want = text.replace("\r\n", "\n").strip()
    con = sqlite3.connect(f"file:{MSG_DB}?mode=ro", uri=True)
    hits = []
    try:
        names = {}
        for uname, in con.execute("SELECT user_name FROM Name2Id"):
            names["Msg_" + hashlib.md5(uname.encode("utf-8")).hexdigest()] = uname
        for (t,) in con.execute("SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'Msg_%'"):
            try:
                for ts, sid, content in con.execute(
                        f'SELECT create_time, real_sender_id, message_content FROM "{t}" WHERE create_time >= ?',
                        (since_ts - 5,)):
                    if sid == SELF_SENDER_ID and _msg_body(content) == want:
                        hits.append({"chat": names.get(t, t), "time": iso(ts)})
            except sqlite3.Error:
                continue
    finally:
        con.close()
    return hits


def _verify_sent(uname, text, since_ts, timeout):
    deadline = time.time() + max(0, timeout)
    last_err = None
    while True:
        _maybe_sync()   # 有完全磁盘访问权限的环境会立即同步；否则靠 launchd 守护任务（30 秒一轮）
        try:
            hit = _find_sent(uname, text, since_ts)
            if hit:
                return {"verified": True, **hit}
        except sqlite3.Error as e:   # sync 正在覆盖明文库时可能读到半截文件，下一轮重试
            last_err = str(e)
        if time.time() >= deadline:
            break
        time.sleep(3)
    res = {"verified": False, "waited_s": timeout}
    if last_err:
        res["last_db_error"] = last_err
    try:
        wrong = _find_misdelivered(text, since_ts)
        if wrong:
            res["found_in_other_chats"] = wrong
    except sqlite3.Error:
        pass
    return res


def _audit(entry):
    try:
        with open(SEND_AUDIT_LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")
    except OSError:
        pass


def wechat_send_message(store, to, text, dry_run=False, verify_timeout=None, _stop_after=None):
    if not isinstance(text, str) or not text.strip():
        return {"sent": False, "error": "text 不能为空"}
    if len(text) > SEND_MAX_LEN:
        return {"sent": False, "error": f"text 超过 {SEND_MAX_LEN} 字，请拆分"}
    target = _resolve_send_target(store, to)
    if "username" not in target:
        return {"sent": False, **target}
    if dry_run:
        st = _run_cli(["status"], timeout=30)
        return {"sent": False, "dry_run": True, "target": target, **st,
                "note": "dry_run 只解析收件人并检查微信进程和主窗口，没有操作界面"}
    import fcntl
    lock = open(SEND_LOCK_FILE, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lock.close()
        return {"sent": False, "error": "另一条消息正在发送，请稍后再试"}
    try:
        since = int(time.time())
        # UI 驱动：wechat-cli4x send（搜索回车流 + 输入框粘贴 + 回车发送 + 回显校验）
        ui = _run_cli(["send", "--chat", target["keyword"], "--text", text,
                       "--request-id", str(since)], timeout=150)
        result = {"target": target, "ui": ui}
        echo_ok = ui.get("result") == "local_echo_confirmed"
        if ui.get("result") == "failed":
            detail = ui.get("detail") or ""
            if detail == "input_paste_failed":
                result.update(sent=False, error="文本没能粘贴进输入框，已放弃发送（未按回车）")
            elif detail == "search_box_focus_lost":
                result.update(sent=False, error=("焦点验证失败：搜索词没有进入搜索框（可能你当时正在微信里操作），"
                                                 "已中止且没有发送。残留文字已尝试清理，请检查微信输入框"))
            elif detail == "header_verify_failed":
                hdr = (ui.get("header") or "").strip()
                result.update(sent=False, error=("打开会话校验失败（当前窗口标题不是目标会话，"
                                                 f"疑似界面被其他操作干扰）。已中止且没有发送。{f'标题读到：{hdr}' if hdr else ''}"))
            else:
                result.update(sent=False, error=ui.get("detail") or ui.get("error") or "CLI 发送失败")
        else:
            vt = SEND_VERIFY_TIMEOUT if verify_timeout is None else int(verify_timeout)
            if vt > 0:
                v = _verify_sent(target["username"], text, since, vt)
                result["verify"] = v
                if echo_ok:
                    # 界面回显已确认；落库只作复核
                    result["sent"] = True
                    if not v["verified"]:
                        result["note"] = ("界面回显已确认发出，但本地库暂未确认到（同步延迟），"
                                          "稍后可用 chat_history 复核")
                elif v["verified"]:
                    result["sent"] = True
                else:
                    result["sent"] = False
                    result["error"] = ("未确认发出（界面无回显、库中未找到）。"
                                       "可能已发出，请先用 read_screen 或 chat_history 核实，勿盲目重发")
            else:
                result["sent"] = echo_ok
                result["note"] = "已点击发送，未等待落库确认"
        _audit({"time": iso(since), "to": target["username"], "display": target["display"],
                "chars": len(text), "stage": ui.get("result"), "sent": result.get("sent"),
                "error": result.get("error")})
        return result
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
        lock.close()

# ---------------------------------------------------------------- MCP

TOOLS = [
    {
        "name": "list_chats",
        "description": "列出微信会话清单（按消息数排序），含显示名、是否群聊、消息数、最后消息时间",
        "inputSchema": {"type": "object", "properties": {
            "limit": {"type": "integer", "description": "最多返回的会话数，默认 200"}}},
    },
    {
        "name": "recent_messages",
        "description": "跨所有会话的最新消息流（按时间倒序），可配合 before 翻页",
        "inputSchema": {"type": "object", "properties": {
            "limit": {"type": "integer", "description": "条数，默认 20"},
            "before": {"type": "string", "description": "只返回该时间之前的消息，格式 YYYY-MM-DD HH:MM:SS 或 unix 秒"}}},
    },
    {
        "name": "chat_history",
        "description": "指定会话的聊天记录（按时间倒序分页）。chat 可为 wxid 或备注/昵称",
        "inputSchema": {"type": "object", "required": ["chat"], "properties": {
            "chat": {"type": "string", "description": "会话 wxid 或显示名"},
            "limit": {"type": "integer", "description": "条数，默认 50"},
            "before": {"type": "string", "description": "翻页游标：上一页返回的 next_before，或时间字符串"}}},
    },
    {
        "name": "search_messages",
        "description": "全文搜索聊天消息内容（LIKE 匹配，按时间倒序）",
        "inputSchema": {"type": "object", "required": ["query"], "properties": {
            "query": {"type": "string", "description": "搜索关键词"},
            "limit": {"type": "integer", "description": "条数，默认 30"}}},
    },
    {
        "name": "search_contacts",
        "description": "搜索联系人（wxid/备注/昵称/微信号）",
        "inputSchema": {"type": "object", "required": ["query"], "properties": {
            "query": {"type": "string", "description": "搜索关键词"},
            "limit": {"type": "integer", "description": "条数，默认 30"}}},
    },
    {
        "name": "chat_media",
        "description": "列出指定会话的媒体消息（图片/视频/文件），每条附本地导出路径。path 非空即可用本机工具读取该文件",
        "inputSchema": {"type": "object", "required": ["chat"], "properties": {
            "chat": {"type": "string", "description": "会话 wxid 或显示名"},
            "type": {"type": "string", "description": "all|image|video|file，默认 all"},
            "limit": {"type": "integer", "description": "条数，默认 30"},
            "before": {"type": "string", "description": "翻页游标：上一页返回的 next_before"}}},
    },
    {
        "name": "get_media",
        "description": "按 local_id 取单条媒体消息（图片/视频/文件）的本地路径，供后续读取文件内容",
        "inputSchema": {"type": "object", "required": ["chat", "local_id"], "properties": {
            "chat": {"type": "string", "description": "会话 wxid 或显示名"},
            "local_id": {"type": "integer", "description": "chat_media/chat_history 返回的 local_id"}}},
    },
    {
        "name": "wechat_send_message",
        "description": ("用本机微信客户端给一个联系人或群发送一条文本消息（wechat-cli4x 驱动：激活微信窗口、搜索会话回车打开、"
                        "粘贴正文并回车发送，回显+本地库双重确认）。"
                        "仅用于用户明确要求发送时调用：发送前先向用户复述收件人和正文并得到确认；"
                        "不要自行决定发送，不要群发或批量发。收件人必须精确匹配（wxid/备注/昵称/微信号），"
                        "有歧义或搜索会撞名时会拒绝。发送后查本地库确认落库（sent=true 才算确认发出）。"
                        "可先用 dry_run=true 只检查收件人解析和微信状态"),
        "inputSchema": {"type": "object", "required": ["to", "text"], "properties": {
            "to": {"type": "string", "description": "收件人：username（wxid / xxx@chatroom / filehelper）或完整备注名/昵称/微信号；文件传输助手可写「文件传输助手」"},
            "text": {"type": "string", "description": "消息正文（纯文本，可多行，最多 4000 字）"},
            "dry_run": {"type": "boolean", "description": "true 时只解析收件人并检查微信状态，不操作界面，默认 false"},
            "verify_timeout": {"type": "integer", "description": "发送后等待本地库确认的秒数，默认 60，0 表示不等待"}}},
    },
    {
        "name": "wechat_status",
        "description": "微信桥接状态：微信是否在运行、主窗口位置、wechat-cli4x 是否可用、明文库同步新鲜度、发送是否被占用",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "wechat_read_screen",
        "description": ("通过 OCR 读取微信窗口中可见的聊天文字，无需本地聊天库。"
                        "省略 chat 读取当前会话，提供 chat 会操作微信界面以切换会话。"),
        "inputSchema": {"type": "object", "properties": {
            "chat": {"type": "string", "description": "会话备注名/昵称/username；为空读当前打开会话"},
            "limit": {"type": "integer", "description": "读取消息条数，默认 12"}}},
    },
    {
        "name": "wecom_list_chats",
        "description": "列出企业微信会话清单（按消息数排序），含显示名、类型（群聊/单聊/微信联系人）、最后消息时间",
        "inputSchema": {"type": "object", "properties": {
            "limit": {"type": "integer", "description": "最多返回的会话数，默认 100"}}},
    },
    {
        "name": "wecom_chat_history",
        "description": "企业微信指定会话的聊天记录（按 sequence 倒序分页）。conversation_id 形如 R:xxx(群聊)/S:xxx(单聊)/M:xxx(微信联系人)",
        "inputSchema": {"type": "object", "required": ["conversation_id"], "properties": {
            "conversation_id": {"type": "string", "description": "会话 ID，见 wecom_list_chats"},
            "limit": {"type": "integer", "description": "条数，默认 50"},
            "before": {"type": "string", "description": "翻页游标：上一页返回的 next_before，或时间字符串"}}},
    },
    {
        "name": "wecom_recent_messages",
        "description": "企业微信跨所有会话的最新消息流（按时间倒序）",
        "inputSchema": {"type": "object", "properties": {
            "limit": {"type": "integer", "description": "条数，默认 20"}}},
    },
    {
        "name": "wecom_search_messages",
        "description": "全文搜索企业微信聊天消息内容（LIKE 匹配，按时间倒序）",
        "inputSchema": {"type": "object", "required": ["query"], "properties": {
            "query": {"type": "string", "description": "搜索关键词"},
            "limit": {"type": "integer", "description": "条数，默认 30"}}},
    },
    {
        "name": "wecom_search_contacts",
        "description": "搜索企业微信联系人（姓名/备注/账号/公司）",
        "inputSchema": {"type": "object", "required": ["query"], "properties": {
            "query": {"type": "string", "description": "搜索关键词"},
            "limit": {"type": "integer", "description": "条数，默认 30"}}},
    },
]

SCREEN_TOOLS = [
    {
        "name": "wechat_status",
        "description": "检查微信窗口及读屏状态，不返回聊天文字。",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
    },
    {
        "name": "wechat_read_screen",
        "description": ("识别用户手动打开的微信会话中当前可见的文字。"
                        "不切换会话、不滚动、不发送消息，也不能检索历史。"),
        "inputSchema": {"type": "object", "properties": {
            "limit": {"type": "integer", "minimum": 1, "maximum": 50,
                      "description": "最多返回的可见文字行组数，默认 12"}},
            "additionalProperties": False},
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
    },
]
SCREEN_NAMES = {t["name"] for t in SCREEN_TOOLS}
TOOL_NAMES = {t["name"] for t in TOOLS}
SCREEN_HINTS = {
    "wechat_not_running": "请启动 Mac 微信并登录。",
    "no_window": "请在当前桌面显示微信主窗口，解除最小化。",
    "screen_permission_missing": "请在系统设置中给启动 MCP 的应用授予屏幕录制权限，然后退出并重开该应用。",
    "window_capture_blocked": "系统报告该微信窗口不允许共享，无法截图。可以手动复制愿意分享的文字给 AI。",
    "screenshot_failed": "请检查启动 MCP 的应用是否有屏幕录制权限，保持微信窗口可见后重试。",
    "no_visible_text": "未识别到可见文字。请检查微信是否被遮挡或不允许截图。",
    "logged_out_or_not_on_chats_tab": "请登录微信，打开中文版微信的聊天页，保持左上角搜索框可见。",
    "no_open_chat": "请手动选中一个会话，保持会话标题可见。",
}


def wechat_status():
    st = _run_cli(["status"], timeout=30)
    state = st.get("state", "cli_error")
    status = {
        "mode": "screen_only" if SCREEN_ONLY else "full",
        "cli_ok": "error" not in st,
        "state": state,
        "wechat_running": st.get("wechat_running", state == "ready"),
        "window": st.get("window"),
    }
    if "error" in st:
        status["error"] = st["error"]
    if state in SCREEN_HINTS:
        status["hint"] = SCREEN_HINTS[state]
    if SCREEN_ONLY:
        return status
    sync_age = None
    try:
        u = os.path.join(PLAIN_DIR, ".updated")
        if os.path.exists(u):
            sync_age = int(time.time() - os.path.getmtime(u))
    except OSError:
        pass
    return {
        **status,
        "cli": WECHAT_CLI,
        "db_missing": [os.path.basename(f) for f in (MSG_DB, CONTACT_DB) if not os.path.isfile(f)],
        "db_synced_seconds_ago": sync_age,
        "db_path": MSG_DB,
        "send_busy": os.path.exists(SEND_LOCK_FILE),
    }


def wechat_read_screen(chat=None, limit=12):
    args = ["read", "--limit", str(max(1, min(50, int(limit or 12))))]
    if chat:
        args += ["--chat", str(chat)]
    result = _run_cli(args, timeout=120)
    if result.get("error") in SCREEN_HINTS:
        result["hint"] = SCREEN_HINTS[result["error"]]
    return result


def _call_tool(name, args, store, wecom=None):
    fn = {
        "list_chats": lambda: store.list_chats(args.get("limit", 200)),
        "recent_messages": lambda: store.recent_messages(args.get("limit", 20), args.get("before")),
        "chat_history": lambda: store.chat_history(args.get("chat"), args.get("limit", 50), args.get("before")),
        "search_messages": lambda: store.search_messages(args.get("query"), args.get("limit", 30)),
        "search_contacts": lambda: store.search_contacts(args.get("query"), args.get("limit", 30)),
        "chat_media": lambda: store.chat_media(args.get("chat"), args.get("type", "all"),
                                              args.get("limit", 30), args.get("before")),
        "get_media": lambda: store.get_media(args.get("chat"), args.get("local_id")),
        "wechat_send_message": lambda: wechat_send_message(
            store, args.get("to"), args.get("text"), bool(args.get("dry_run", False)),
            args.get("verify_timeout")),
        "wechat_status": lambda: wechat_status(),
        "wechat_read_screen": lambda: wechat_read_screen(args.get("chat"), args.get("limit", 12)),
        "wecom_list_chats": lambda: (wecom or WeComStore()).list_chats(args.get("limit", 100)),
        "wecom_chat_history": lambda: (wecom or WeComStore()).chat_history(
            args.get("conversation_id"), args.get("limit", 50), args.get("before")),
        "wecom_recent_messages": lambda: (wecom or WeComStore()).recent_messages(args.get("limit", 20)),
        "wecom_search_messages": lambda: (wecom or WeComStore()).search_messages(
            args.get("query"), args.get("limit", 30)),
        "wecom_search_contacts": lambda: (wecom or WeComStore()).search_contacts(
            args.get("query"), args.get("limit", 30)),
    }.get(name)
    if fn is None:
        return {"error": f"unknown tool: {name}"}
    try:
        return fn()
    except Exception as e:
        return {"error": f"{type(e).__name__}: {e}"}

# ---------------------------------------------------------------- main

def call_tool(name, args):
    if PORTABLE is not None:
        return PORTABLE.call(name, args)
    if not isinstance(name, str) or name not in (SCREEN_NAMES if SCREEN_ONLY else TOOL_NAMES):
        return {"error": "当前模式不提供该工具。"}
    if not isinstance(args, dict):
        return {"error": "工具参数必须是 JSON 对象。"}
    if SCREEN_ONLY:
        allowed = {"limit"} if name == "wechat_read_screen" else set()
        if set(args) - allowed:
            return {"error": "窗口只读模式只能读取手动打开的会话，不接受 chat 或其他未列出的参数。"}
        limit = args.get("limit", 12)
        if type(limit) is not int or not 1 <= limit <= 50:
            return {"error": "limit 必须是 1 到 50 之间的整数。"}
    # Both UI tools must work before the first sync, even in full mode.
    if name in SCREEN_NAMES:
        return _call_tool(name, args, None)
    if name.startswith("wecom_"):
        _maybe_wecom_sync()
        return _call_tool(name, args, None, WeComStore())
    _maybe_sync()
    try:
        store = Store()
    except (RuntimeError, sqlite3.Error, OSError) as e:
        return {"error": str(e)}
    return _call_tool(name, args, store)


def handle(req):
    method = req.get("method")
    rid = req.get("id")
    if method == "initialize":
        return {"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "wechat-bridge", "version": "3.2.0"}}}
    if method == "notifications/initialized":
        return None
    if method == "tools/list":
        listing = PORTABLE_TOOLS if PORTABLE is not None else (SCREEN_TOOLS if SCREEN_ONLY else TOOLS)
        return {"jsonrpc": "2.0", "id": rid, "result": {"tools": listing}}
    if method == "tools/call":
        params = req.get("params")
        if not isinstance(params, dict):
            return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "invalid params"}}
        result = call_tool(params.get("name"), params.get("arguments", {}))
        body = {"content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}]}
        if isinstance(result, dict) and "error" in result:
            body["isError"] = True
        return {"jsonrpc": "2.0", "id": rid, "result": body}
    if method == "ping":
        return {"jsonrpc": "2.0", "id": rid, "result": {}}
    return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "method not found"}}

def main():
    global SCREEN_ONLY, WECHAT_CLI, PORTABLE, PORTABLE_TOOLS
    parser = argparse.ArgumentParser(allow_abbrev=False)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--screen-only", action="store_true", help="只检查微信状态并读取当前可见会话")
    group.add_argument("--full", action="store_true", help="微信界面历史、确认发送与已有可读快照")
    options = parser.parse_args()
    SCREEN_ONLY = options.screen_only
    if options.full:
        sys.path.insert(0, BRIDGE_DIR)  # -I excludes the script directory.
        from full_mode import FullMode, TOOLS as portable_tools
        from history_source import decode_frame
        def snapshot_text(raw, kind, needle):
            # Search the entire decoded text, even if the display excerpt is truncated.
            if isinstance(raw, bytes) and ZSTD_MAGIC in raw:
                raw = decode_frame(raw)
                if raw is None:
                    return "[未解码的压缩消息]", not needle, False
            text = _as_text(raw)
            excerpt = clean_content(text, kind)
            match = not needle or needle in text.casefold() or needle in excerpt.casefold()
            return excerpt, match, True
        PORTABLE = FullMode(BUNDLED_CLI, snapshot_text)
        PORTABLE_TOOLS = portable_tools
    if SCREEN_ONLY:
        # Bypass existing installations and their user-specific paths.
        WECHAT_CLI = BUNDLED_CLI
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue
        resp = handle(req)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()

if __name__ == "__main__":
    main()
