# 微信 AI 桥接（macOS）

第一次在 Mac 上接入 Codex，建议用**窗口只读模式**。你在微信里选中会话，AI 按需识别窗口里看得到的文字。无需聊天备份或数据库密钥，不能搜索屏幕外的历史记录，也不能发消息。识别出的文字会交给 AI 客户端，请只打开你愿意分享的内容。

<a id="agent-install"></a>

## 复制给 Agent 安装

把下面整段复制给你 Mac 上的 Codex 或其他能操作本机终端的 Agent。

```text
请在我的 Mac 上为 Codex 安装并验证微信 MCP 的窗口只读模式。
仓库是 https://github.com/raynegao/wechat-ai-bridge 。

检查 macOS 13+、Python 3.9+ 和 Git。用 HTTPS 克隆到 ~/tools/wechat-ai-bridge。
已有仓库时，核对来源，仅在干净的 main 分支上用 git pull --ff-only 更新。
有本地改动或来源不符就保留原目录，另选空目录克隆。

先检查 install.sh 确实支持 --screen-only。旧版会忽略未知参数，请勿运行旧版。
在仓库根目录运行 bash install.sh --screen-only。保留原 wechat 条目，只新增 wechat_screen。
若找不到 Codex CLI，将脚本打印的配置合并到 Codex 的 config.toml，保留其他设置。
不要找备份、改微信签名、提取密钥、安装后台任务或发消息。

确认 wechat_screen 只列出 wechat_status 和 wechat_read_screen。
需要重启 Codex、登录微信或授权屏幕录制时，告诉我具体操作。
等我打开愿意分享的测试会话，再调用 wechat_status。
如果 state 是 ready，调用 wechat_read_screen，只传 {"limit":1}。
分别报告配置是否写入、Codex 是否连上、是否读到了可见文字。不要复述聊天内容。
失败时给出状态码和下一步。只列出工具不算读屏成功。
```

## 自己安装

需要 macOS 13+、Git、Python 3.9+ 和中文版桌面微信 4.x。随仓库提供的窗口工具支持 Apple Silicon 和 Intel，无需编译。安装脚本只检查 MCP 并注册 Codex，不会读取窗口。

```bash
git clone https://github.com/raynegao/wechat-ai-bridge.git &&
cd wechat-ai-bridge &&
bash install.sh --screen-only
```

注册后请保留仓库路径。其他 MCP 客户端可以运行 `bash install.sh --screen-only --dry-run`，按输出的 `command` 和 `args` 配置 stdio。窗口只读模式不需要辅助功能或完全磁盘访问权限。

### 怎样确认可以用了

1. 重启 Codex，确认 `wechat_screen` 下有 **2 个**工具。若看到的是原 `wechat` 下的 5 个工具，请检查服务名、启动路径和工具筛选设置。
2. 在 Mac 微信里手动打开测试会话。调用 `wechat_status`，检查 `mode=screen_only`、`state=ready`。
3. 调用 `wechat_read_screen`，只传 `{"limit":1}`。返回非空的 `messages` 且文字对应当前会话，才算读屏成功。OCR 可能漏字、错行或识别不准。

| 状态或报错 | 怎么处理 |
|---|---|
| `screen_permission_missing` | 在系统设置 → 隐私与安全性 → 屏幕录制（或“屏幕与系统音频录制”）里授权实际启动 MCP 的应用，再完全退出并重开它。终端和 Codex 桌面应用的授权可能不同。 |
| `window_capture_blocked` | 微信窗口不允许截图。重装 MCP 或寻找备份都不能解决。可以手动复制选中的文字给 AI。 |
| `no_window`、`no_open_chat`、`no_visible_text` | 显示微信主窗口，打开有文字的会话，让标题和消息区可见。窗口过宽时试着缩到普通聊天窗口大小。 |
| `logged_out_or_not_on_chats_tab` | 登录中文版微信，切回聊天页，检查左上角搜索框是否可见。 |
| 缺少 `message_0.db` 或 `contact.db` | 调用的是依赖聊天库的工具。窗口只读请选 `wechat_screen`，无需找 ZIP 或 Backup 目录。 |

## 完整模式与工程说明

不带 `--screen-only` 的原版服务列出 **15 个**工具。历史查询需要本机对应账号的明文聊天库。原安装脚本会配置同步任务，不能靠注册 MCP 自动获得历史数据。窗口只读模式无需执行下文的完整模式步骤。

[移植适配](./移植适配.md) · [早期完整模式实测记录](./完整攻略.md)

### 原开发环境（2026-12-02）

- 微信 **4.2.1** 运行中；读走本地解密库（launchd 每 30s 同步），发走 `~/tools/wechat-cli/wechat-cli4x` 界面驱动（截图+OCR+CGEvent，已适配 4.2.x 无辅助功能树的情况）
- 数据目录：`~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/wxid_EXAMPLE/db_storage/`
- MCP 服务 15 个工具：读（list_chats / recent_messages / chat_history / search_messages / search_contacts / chat_media / get_media）、发（wechat_send_message）、状态兜底（wechat_status / wechat_read_screen）、企业微信（wecom_* 5 个）
- 本机接入清单：`~/AI共享进度/工具/mcp清单.json` 的 `wechat` 条目（env 带 `WECHAT_CLI`）

## 架构

```
微信加密库（db_storage/）
   │  一次性：wcdb-key-tool 提 passphrase + 逐库派生密钥并解密
   ▼
~/wechat-ai-bridge/plain/*.db   ← 明文库（只在本机，勿进 git、勿外传）
   │  launchd 守护每 30s 跑 sync.sh 刷新（用户域任务 300s 兜底）
   ▼
server.py（MCP stdio，零依赖）
   │  Codex: ~/.codex/config.toml  [mcp_servers.wechat]
   ▼  Claude: claude mcp add wechat -- python3 .../server.py
Codex CLI / Claude Code
```

## 一次性准备（约 10 分钟）

1. Xcode 命令行工具（本机已有）：`xcode-select --install`
2. 下载密钥工具到 `tools/`：
   `curl -L https://raw.githubusercontent.com/TANGandXue/wcdb-key-tool/main/wcdb_key_tool_macos.py -o ~/tools/wechat-ai-bridge/tools/wcdb_key_tool_macos.py`
   （wcdb-key-tool：LLDB 断点 CCKeyDerivationPBKDF 抓 passphrase → 每个库用自己的 salt 做 PBKDF2-HMAC-SHA512(256000轮) 派生 32 字节密钥 → HMAC 校验 → AES-256-CBC 逐页解密成标准 SQLite）
3. 重签微信（去掉 Hardened Runtime，让 lldb 能附加；不用关 SIP）：
   `sudo codesign --force --deep --sign - /Applications/WeChat.app`
4. 打开微信 → **退出登录 → 重新登录**（触发 passphrase 重新计算，断点才能命中；本地记录不会丢）
5. 提取 + 解密：
   `sudo python3 ~/tools/wechat-ai-bridge/tools/wcdb_key_tool_macos.py extract --decrypt`
   passphrase 缓存在 `~/.wcdb-key-tool/`（权限 600）。解密输出位置以工具 `--help`/输出为准。
6. 把解密出的明文库（`message_0.db`、`contact.db`、`session.db`）拷到 `~/wechat-ai-bridge/plain/`
7. 验证：`printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_chats","arguments":{"limit":5}}}' | python3 ~/tools/wechat-ai-bridge/server.py`

## 持续同步（每 5 分钟）

```bash
launchctl load ~/Library/LaunchAgents/com.wechat-bridge.sync.plist
```

- `sync.sh`：拷贝加密库（含 -wal）→ 解密 → 刷新 `plain/`
- 刷新是原子替换（2026-11-30）：`sync.sh` / `sync-wecom.sh` 先在 `plain/`（`plain_wecom/`）同目录写临时文件 `<名>.db.tmp.<pid>`，WAL 合并和完整性校验都在临时文件上做，通过后 `mv -f` 覆盖，最后才写 `.updated`。读方只会看到完整的旧库或新库；校验失败且已有旧库时不替换。临时文件是没有 `-wal/-shm` 的 WAL 库，校验要用 `?mode=ro&immutable=1` 打开
- 注意：解密只覆盖主库文件，`-wal` 里最新几条消息要等微信 checkpoint（一般几分钟内）；passphrase 已缓存后同步不需要 sudo、不需要微信在线
- 停止：`launchctl unload ~/Library/LaunchAgents/com.wechat-bridge.sync.plist`

## 注册 MCP

**Codex** 请在 `~/.codex/config.toml` 中使用自己电脑上 `server.py` 的绝对路径。

```toml
[mcp_servers.wechat]
command = "python3"
args = ["/absolute/path/to/wechat-ai-bridge/server.py"]
```

**Claude Code** 请在仓库根目录运行。

```bash
claude mcp add wechat -- python3 "$PWD/server.py"
```

## 使用示例

- 「看看最近和小高的聊天」
- 「搜一下所有会话里提到『房租』的消息」
- 「列出我最常聊的 10 个会话」
- 「把和导师最近 30 条的聊天按时间列出来」

## 维护与注意

- 微信升级后解密失败 → 重跑「一次性准备」第 3/4/5 步（重签 + 重登 + 重提取）
- `plain/` 是聊天记录明文 + 涉及解密密钥，不要放进 git、不要外传；想恢复微信原签名就重装微信覆盖
- 提取的是你自己账号在自己机器上的数据；工具只在密钥计算瞬间读一次寄存器就 detach，不动微信行为
- 想"秒级实时"需要 hook 微信进程（Frida/注入），维护成本高、每次微信升级都要跟，MCP 查询模式 + 5 分钟同步对 AI 助手日常足够

## 备选工具（如主方案失效）

| 工具 | 特点 |
|---|---|
| wechat-mac-export (github.com/rmqg/wechat-mac-export) | 4.1.11 验证过，断点 CommonCrypto 提每库密钥，导出 text/HTML/CSV；需临时关 SIP；仅 Apple Silicon |
| wxkey + wechat-cli (github.com/r266-tech) | 影子微信路线，免关 SIP，持续管理 key；社区较新，未在本机验证 |
| chatlog (github.com/sjzar/chatlog) | 自带 HTTP API + MCP + 新消息 webhook；但 4.1.x macOS 上内存扫描提 key 会失效，不建议首选 |

## 验证记录

- 2026-11-27 14:28：**实机全链路验证通过**。一次性提取成功（plain/ 三库明文：message_0.db 89MB、contact.db 4.1MB、session.db 732KB）；server.py 按微信 4.1.x 真实 WCDB 结构重写（每会话 `Msg_<md5>` 表、Name2Id 会话清单、real_sender_id=3=本人、群消息 wxid 前缀发言人、复合消息/撤回/系统消息标签、二进制内容兜底）；5 个 MCP 工具实机全部正确返回（list_chats 会话清单带备注显示名、recent_messages 跨会话合并流、chat_history 带 before 翻页、search_messages 全库检索、search_contacts 联系人检索），群/单聊发送方向判定已用真实会话交叉验证。

## 低延迟同步架构（2026-11-27 15:05 最终版）

实测延迟链：微信 checkpoint 节奏约 1-2 分钟 + 同步 0.8 秒。最终两层架构：

1. **launchd 系统域任务（主通道）**：/Library/LaunchDaemons/com.wechat-bridge.sync.daemon.plist，root 身份每 30 秒全量同步（含 WAL 增量合并）。已获用户授予完全磁盘访问权限（/bin/bash），**独立于 DSH 会话运行**。日志 /tmp/wechat-sync-daemon.log。
2. **懒同步（读取时兜底）**：server.py 在每次 MCP 工具调用前检查 plain/.updated，超过 20 秒（env `WECHAT_SYNC_MAX_AGE` 可调）自动跑 sync.sh。

已退役：nohup 30 秒循环（依赖 DSH 会话）、DSH 定时任务（被 launchd 取代）。

### WAL 增量合并（tools/decrypt_wal.py）

微信加密 WAL 结构实测：32B 明文头 + 每帧固定 4120 字节（24B 明文帧头：pgno/db_size 大端 + 4096B 加密帧体，commit 帧也有帧体）。帧体 = SQLCipher4 页格式（密文4016+IV16+HMAC64）。合并时校验帧头 salt 与明文 db 头 WAL salt（24-32 字节），不同世代的残留帧自动跳过，绝不回退数据。已集成进 sync.sh：解密后对 message/contact/session 三库自动合并实时 wal 增量（微信尚未 checkpoint 的新页）。

## 发送消息：wechat_send_message（2026-12-02 v3 整合版，DSH）

微信 4.2.x 主窗口内容自绘、辅助功能树为空，读不到按钮，所以发送由 **wechat-cli4x** 驱动界面（`~/tools/wechat-cli/wechat-cli4x`，源码 `~/tools/wechat-cli/src/wx4x/main.swift`，Swift + `screencapture -l` 截图 + Vision OCR + CGEvent 键鼠）。server.py 通过环境变量 `WECHAT_CLI` 找到它（默认路径如上）。流程：

1. 激活微信；截图定位主窗口（动态查窗口坐标，窗口移动也能跟上）。
2. 点击搜索框 → Cmd+A → 粘贴收件人 keyword → 回车，OCR 校验右面板标题确实是目标（bigram 模糊匹配，容忍 OCR 错字）；标题不对就中止。
3. 点击消息输入框（底部图标条上方，实测 y≈0.84）→ 粘贴正文 → OCR 校验文本确实进了输入框（没进就不按回车，安全中止）→ 回车发送。
4. 截图校验消息区回显 + 恢复原剪贴板；最后轮询 `plain/message_0.db` 确认落库（`_verify_sent` + `_find_misdelivered` 防发错人）。

安全约束（沿用 11-28 版）：

- 收件人只接受精确匹配（username、备注、昵称、微信号之一完全相等）；同名、找不到、或搜索词会被别的好友/群名包含（首个结果可能不是目标）一律拒绝。
- `dry_run=true` 只解析收件人、检查微信进程和主窗口，不碰界面。
- 同一时间只允许一条发送（`.send.lock`）。每次发送在 `send-audit.log` 记时间、收件人、字数、结果，不记正文。
- MCP 客户端的辅助功能权限和屏幕录制权限必须已授权（CGEvent 键鼠和截图都依赖它）。

### 2026-12-02 现状与已知限制（DSH）

- **真实发送已实机验证**：2026-12-02 17:31 成功把干净测试消息发到文件传输助手（回显+落库双重确认）；wechat4x CLI 阶段还有一次 17:21 带残留前缀的成功发送。
- **与用户操作竞争时失败**：用户在微信里正打字/移动窗口时，CLI 的点击和 Cmd+V 会被用户动作打断，报 `header_verify_failed`。发送应在用户没在用微信/电脑时执行；失败后先用 `wechat_read_screen` 或 `chat_history` 核实是否真没发出，再决定重发（CLI 校验失败时不按回车，正文不会发出）。
- 11-28 的 `SEND_UI_CALIBRATED` 锁已移除，JXA 发送实现（`WECHAT_SEND_JXA`）保留在 server.py 中但不再使用。
- 界面参数在 `~/tools/wechat-cli/src/wx4x/main.swift` 顶部布局常量（搜索框、输入框、发送键、各区 OCR 阈值）。微信改版导致坐标失效时，用 `wechat-cli4x status --debug-ocr <聊天名>` 探测真实布局后改常量。
- `wechat_read_screen`：OCR 实时读屏兜底（同步延迟/验证发送时用），会短暂激活微信窗口；`chat` 为空时读当前打开的会话。
