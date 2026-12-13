"""Portable MCP for WeChat's visible UI and owner-selected SQLite snapshots."""

import fcntl
import json
import os
import sqlite3
import subprocess
from contextlib import contextmanager

from history_source import Snapshot, config_dir, configured


def tool(name, description, properties=None, required=(), read=True):
    schema = {"type": "object", "properties": properties or {}, "additionalProperties": False}
    if required:
        schema["required"] = list(required)
    return {"name": name, "description": description, "inputSchema": schema,
            "annotations": {"readOnlyHint": read, "destructiveHint": False}}


STRING = {"type": "string", "minLength": 1, "maxLength": 200}
LIMIT = {"type": "integer", "minimum": 1, "maximum": 100}
HISTORY = {"chat": STRING, "limit": LIMIT, "pages": {"type": "integer", "minimum": 1, "maximum": 12},
           "source": {"type": "string", "enum": ["auto", "ui", "snapshot"], "default": "auto"},
           "cursor": {"type": "string", "maxLength": 2048, "description": "快照翻页时原样传回 next_cursor，保留原筛选条件"},
           "since": {"type": "integer", "description": "仅快照，从该 Unix 秒开始（含）"},
           "before": {"type": "integer", "description": "仅快照，早于该 Unix 秒"}}
TOOLS = [
    tool("wechat_status", "分开检查窗口、辅助功能权限及本人选择的可读快照。"),
    tool("wechat_read_screen", "识别用户已打开的会话中可见的文字。", {"limit": LIMIT}),
    tool("chat_history", "默认在微信当前指定会话向上翻页读历史。快照可按时间读取。", HISTORY, ["chat"]),
    tool("search_messages", "按关键词检索，指定会话时优先查微信界面。跨会话检索使用本人绑定的快照。",
         {**HISTORY, "query": STRING}, ["query"]),
    tool("list_chats", "列出已授权快照中的会话。未配置快照时无法枚举所有会话。", {"limit": LIMIT}),
    tool("wechat_open_chat", "用完整且唯一的会话标题打开或复用独立窗口。可能改变排序和未读状态。只开窗，不输入或发送消息。",
         {"to": STRING}, ["to"], read=False),
    tool("wechat_download_file", "用 file_name 和来源会话全名 source_title 自动下载到微信缓存，可加 size_bytes。仅传 file_name 可另存复制的微信文件。快照方式传 chat、shard、local_id，可加 destination_dir。",
         {"file_name": {"type": "string", "minLength": 1, "maxLength": 255}, "chat": STRING,
          "source_title": STRING, "size_bytes": {"type": "integer", "minimum": 1, "maximum": 9007199254740991},
          "shard": STRING, "local_id": {"type": "integer", "minimum": 1},
          "destination_dir": {"type": "string", "minLength": 1, "maxLength": 4096}}, read=False),
    tool("wechat_send_file", "发送一个本地普通文件。to 为完整会话名，path 为绝对路径。默认只预检。本人确认后传 dry_run=false 及预检的 file.sha256，Mac 还会弹窗确认。结果不明禁止自动重发。",
         {"to": STRING, "path": {"type": "string", "minLength": 1, "maxLength": 4096},
          "sha256": {"type": "string", "minLength": 64, "maxLength": 64},
          "dry_run": {"type": "boolean", "default": True}}, ["to", "path"], read=False),
    tool("wechat_send_message", "单条纯文本发送。to 须为完整会话标题。默认只预检。实发按需自动开窗，不移动鼠标，会短暂切换焦点。"
         "实际发送会在本机显示收件人和全文供机主确认。结果未知时不要自动重发。",
         {"to": STRING, "text": {"type": "string", "minLength": 1, "maxLength": 4000},
          "dry_run": {"type": "boolean", "default": True}}, ["to", "text"], read=False),
]
SCHEMAS = {t["name"]: t["inputSchema"] for t in TOOLS}
HINTS = {
    "download_pending": "结果未确认，请核对微信中的下载状态，不要重复点击。",
    "download_visible": "已看到未下载标记消失。窗口版无实时消息摘要，未校验或另存文件。",
    "file_already_local": "微信未显示未下载标记。要另存时，可复制该文件并仅传 file_name。",
    "file_expired": "微信显示原件已过期或失效，无法恢复。",
    "file_search_not_unique": "未核对到唯一完整匹配的结果，已停止。",
    "file_window_busy": "已有聊天文件窗口或弹层，已保留原状态。",
    "wechat_not_running": "请在 Mac 上启动微信并登录。",
    "no_window": "请将微信主窗口放在当前桌面，取消最小化。",
    "window_tool_unavailable": "请核对下载内容、程序的执行权限和 macOS 的安全提示。",
    "screen_permission_missing": "给启动 MCP 的应用开屏幕录制权限，退出并重开。",
    "window_capture_blocked": "微信窗口不允许截图。可查询已绑定的快照。可预检自动开窗条件，无法读屏时在本机核对目标行。",
    "accessibility_missing": "给启动 MCP 的应用开辅助功能权限；不用授权完全磁盘访问。",
    "open_exact_chat": "请在微信手动打开目标并使用完整、唯一的会话标题。",
    "wechat_not_frontmost": "请将目标微信聊天窗口置于前台，操作期间不要切换窗口。",
    "open_detached_chat": "无法核对主窗口。请在微信左侧双击收件人的会话，保留独立窗口，再做预检。",
    "auto_open_available": "确认收件人和完整正文后，实发会自动开窗并复核。预检未操作微信。",
    "auto_open_ambiguous": "无法把搜索标题唯一对应到已确认的联系人。请核对完整备注名，或先打开对应的独立窗口。",
    "main_window_busy": "请保持微信主窗口可见，结束当前搜索或对话框。未输入消息。",
    "search_unavailable": "未找到微信的搜索菜单。可先打开目标会话的独立窗口。",
    "search_layout_unknown": "微信搜索窗口与已验证的布局不符，已停止。可手动打开独立窗口。",
    "query_not_verified": "无法核对完整搜索词，已停止。请检查微信搜索框。",
    "selection_not_verified": "会话顺序已变化，或本地会话索引未确认选中目标。未写入消息。可手动打开目标独立窗口。",
    "wechat_ui_busy": "另一个微信操作尚未完成。",
    "ambiguous_window": "存在多个同名微信窗口。请仅保留目标会话窗口。",
    "window_minimized": "请展开目标会话的独立窗口，保持它在当前桌面。",
    "window_not_verified": "无法核对窗口。请确认会话标题完整、唯一，独立窗口在当前桌面可见。",
    "window_changed": "微信焦点或会话已切换，已中止。请检查是否留有草稿。",
    "editor_unavailable": "请在独立聊天窗口中选中空白的消息输入框。",
    "user_input_detected": "检测到键盘或鼠标操作，已中止。请先核对是否留有草稿。",
    "clipboard_unavailable": "无法完整保存现有剪贴板，已中止操作。",
    "clipboard_changed": "剪贴板在操作中发生变化，已中止。请先检查输入框。",
    "existing_draft": "已保留当前草稿。请本人处理后再发送。",
    "draft_not_verified": "未按发送键。请本人检查输入框中可能留下的草稿。",
    "select_wechat_file": "请在 Mac 微信下载原件，复制单个文件并传入完整文件名。若微信未提供文件链接，可在访达中复制该微信原件。",
    "file_export_failed": "请检查微信原件及下载目录的访问权限和磁盘空间。",
    "file_preflight_required": "请先预检，并在确认收件人及文件后传回 file.sha256。",
    "file_changed": "文件已变，请重新预检并确认。",
    "send_outcome_unknown": "发送结果未知。请先在微信里查看，不要自动重发。",
    "snapshot_not_configured": "尚未绑定本人选定的可读快照。可指定 chat，在微信界面逐页查找。",
}


def validate(name, args):
    schema = SCHEMAS.get(name) if isinstance(name, str) else None
    if not schema or not isinstance(args, dict):
        raise ValueError("unknown_tool_or_invalid_arguments")
    props = schema["properties"]
    if args.keys() - props.keys() or set(schema.get("required", ())) - args.keys():
        raise ValueError("unexpected_or_missing_argument")
    for k, v in args.items():
        s = props[k]
        if s["type"] == "integer" and (type(v) is not int or
                not s.get("minimum", -(2**63)) <= v <= s.get("maximum", 2**63 - 1)):
            raise ValueError("invalid_" + k)
        if s["type"] == "boolean" and type(v) is not bool:
            raise ValueError("invalid_" + k)
        if s["type"] == "string" and (not isinstance(v, str) or not v.strip() or
                not s.get("minLength", 1) <= len(v) <= s.get("maxLength", 4000) or "\0" in v or ("enum" in s and v not in s["enum"])):
            raise ValueError("invalid_" + k)


@contextmanager
def ui_lock():
    path = config_dir()
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(path / "ui.lock", os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("wechat_ui_busy")
        yield


def snapshot_status():
    try:
        root = configured()
        if root is None:
            return {"state": "not_configured"}
        with Snapshot(root) as db:
            return {"state": "ready", "shards": len(db.parts)}
    except (ValueError, OSError, KeyError, sqlite3.Error) as e:
        return {"state": "unavailable", "error": str(e)}


class FullMode:
    def __init__(self, cli, decode):
        self.cli = cli
        self.decode = decode

    def native(self, payload):
        # Keep messages and contact names off the process command line and stderr.
        submitting = payload.get("action") in ("send", "send_file") and not payload.get("dry_run", True)
        try:
            proc = subprocess.run([self.cli, "portable"], input=json.dumps(payload),
                                  capture_output=True, text=True, timeout=115, check=False)
            result = json.loads(proc.stdout) if proc.returncode == 0 else None
            if not isinstance(result, dict):
                raise TypeError()
            hint = HINTS.get(result.get("error") or result.get("stop_reason") or result.get("state"))
            if hint:
                result["hint"] = hint
            return result
        except (subprocess.TimeoutExpired, ValueError, TypeError, OSError):
            if payload.get("action") == "download_file" and "source_title" in payload:
                return {"error": "download_unverified", "download_requested": None, "saved": False, "retry": False}
            if submitting:
                return {"error": "send_outcome_unknown", "sent": None, "retry": False}
            return {"error": "window_tool_unavailable"}

    def call(self, name, args):
        try:
            validate(name, args)
            limit = args.get("limit", 30)
            if name == "wechat_status":
                return {"mode": "full", "ui": self.native({"action": "status"}),
                        "snapshot": snapshot_status()}
            if name == "wechat_open_chat":
                with ui_lock():
                    reply = self.native({"action": "open", "chat": args["to"]})
                if reply.get("state") == "cancelled" and reply.get("sent") is False:
                    return {"state": "cancelled", "sent": False, "retry": False}
                if (reply.get("state") == "window_ready" and type(reply.get("opened")) is bool
                        and reply.get("sent") is False and reply.get("target_verified") is True
                        and not reply.get("error")):
                    return {"state": "window_ready", "opened": reply["opened"], "target_verified": True, "sent": False}
                code = reply.get("error")
                if not isinstance(code, str) or code not in HINTS:
                    code = "window_not_verified"
                return {"error": code, "sent": False, "target_verified": False, "retry": False, "hint": HINTS[code]}
            if name == "wechat_download_file":
                if (set(args) == {"file_name"} or
                        {"file_name", "source_title"} <= args.keys() <= {"file_name", "source_title", "size_bytes"}):
                    with ui_lock():
                        return self.native({"action": "download_file", **args})
                if (set(args) & {"file_name", "source_title", "size_bytes"}
                        or not {"chat", "shard", "local_id"} <= args.keys()):
                    return {"error": "invalid_download_selection", "saved": False}
                try:
                    with Snapshot(configured()) as db:
                        return db.download(**args)
                except (OSError, sqlite3.Error):
                    return {"error": "file_export_failed", "saved": False}
            if name == "wechat_send_file":
                dry = args.get("dry_run", True)
                if not dry and not args.get("sha256"):
                    return {"error": "file_preflight_required", "sent": False, "retry": False,
                            "hint": HINTS["file_preflight_required"]}
                payload = {"action": "send_file", "chat": args["to"], "path": args["path"], "dry_run": dry}
                if "sha256" in args:
                    payload["sha256"] = args["sha256"]
                with ui_lock():
                    return self.native(payload)
            if name == "wechat_send_message":
                with ui_lock():
                    return self.native({"action": "send", "chat": args["to"], "text": args["text"],
                                        "dry_run": args.get("dry_run", True)})
            if name == "wechat_read_screen":
                with ui_lock():
                    return self.native({"action": "read", "limit": min(50, limit)})
            if "since" in args and "before" in args and args["since"] >= args["before"]:
                raise ValueError("invalid_time_range")

            def snapshot():
                with Snapshot(configured()) as db:
                    return db.query(name, args.get("chat"), args.get("query"), limit,
                                    args.get("since"), args.get("before"), self.decode, args.get("cursor"))
            source = args.get("source", "auto")
            requires_snapshot = any(k in args for k in ("since", "before", "cursor"))
            if name == "list_chats" or source == "snapshot" or (
                    source == "auto" and (requires_snapshot or not args.get("chat"))):
                if "pages" in args:
                    raise ValueError("pages_only_for_ui")
                return snapshot()
            if not args.get("chat"):
                return {"error": "ui_requires_chat", "hint": "请打开目标会话并指定其标题。跨会话检索可显式选择 snapshot。"}
            if requires_snapshot:
                raise ValueError("time_range_only_for_snapshot")
            with ui_lock():
                ui = self.native({"action": "history", "chat": args["chat"], "limit": limit,
                                  "pages": args.get("pages", 4), "query": args.get("query", "")})
            if source == "auto" and ("error" in ui or not ui.get("messages")):
                try:
                    if configured() is not None:
                        result = snapshot()
                        result["ui_attempt"] = {k: ui[k] for k in ("error", "pages_read", "stop_reason") if k in ui}
                        return result
                except (ValueError, OSError, KeyError, sqlite3.Error) as e:
                    ui["snapshot_error"] = str(e)
            return ui
        except (ValueError, OSError, KeyError, sqlite3.Error) as e:
            code = str(e)
            return {"error": code, **({"hint": HINTS[code]} if code in HINTS else {})}
