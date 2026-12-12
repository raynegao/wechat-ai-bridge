# 微信 AI 桥接（macOS）

想让 Codex 帮你查微信历史、发一条消息，请用下面的 **新 Mac 完整模式**。如果只希望 AI 读取当前屏幕，请用[窗口只读模式](#agent-install)。查询结果会进入 AI 聊天，仅授权你愿意分享的数据。

## 3.4.0 自动打开独立聊天窗口

**已使用原版 `wechat` 的 Mac** 可以沿用原来的启动命令和数据目录。更新整个仓库后重新连接 MCP，调用 `wechat_status` 核对 `version`。服务由多个 Python 文件组成，请一起更新。新装的 `wechat_full` 提供 6 个工具，`wechat_screen` 提供 2 个，原版 `wechat` 提供 16 个。

**发送默认只预检。** `wechat_send_message` 省略 `dry_run` 或传 `true` 都不会发消息。用户确认收件人和完整正文后，才可显式传布尔值 `false`。`wechat_full` 还会要求机主在 Mac 上确认。已开窗口会核对身份，没有独立窗口时会检查能否自动打开。若返回 `sent=null` 或 `send_outcome_unknown`，先核实原会话，禁止自动重发。界面回显和本机记录都不能证明对方已收到或已读。

**原版 `wechat` 可在 Mac 微信 4.2.x 中自动开窗。** 微信主窗口需在当前桌面可见，可以被其他应用遮挡。只想打开聊天时用 `wechat_open_chat({"to":"文件传输助手"})`。它不接收正文，已开窗口会复用。发消息时直接使用 `wechat_send_message`，确认发送后会按需打开窗口，不必另外调用开窗工具。

应用只向微信进程的指定窗口发送选择和双击事件，系统鼠标指针不动。搜索和核对消息输入框需要短暂切换前台。程序会恢复原应用和剪贴板，在后台核对会话顺序、打开和关闭独立窗口。选中会话会改变微信当前聊天，也可能改变未读标记、搜索历史和排序。请勿在操作中同时编辑微信。详见[发送状态与处理](#send-status)。

**原版 `wechat` 在确认本机发出记录后自动关闭本次使用的独立窗口。** 程序会先归还键盘焦点和剪贴板，再等记录更新。等待期间可继续使用其他应用。若你重新操作微信、窗口已换、输入框不确定为空，或消息结果未知，窗口会保留。主窗口和其他会话不会被关闭。更新后请重新连接 MCP，核对 `wechat_status.version`。

### 原版常用工具

| 需要 | 调用示例 |
|---|---|
| 只打开一个聊天 | `wechat_open_chat({"to":"文件传输助手"})`，返回 `opened=true` 表示新打开，`false` 表示复用。 |
| 找最近活跃的会话 | `list_chats({"order":"recent","limit":10})`，省略 `order` 仍按消息数排序。 |
| 限定会话和日期查词 | `search_messages({"chat":"示例群","query":"进度","since":"2026-03-01","before":"2026-04-01","paged":true})` |
| 查看命中前后的对话 | 将命中的 `chat` 和 `id` 传给 `chat_history`，例如 `{"chat":"示例群","around_id":42,"limit":9}`。返回结果含目标消息，按时间倒序。 |
| 找指定日期的文件 | `chat_media({"chat":"示例群","type":"file","since":"2026-03-01"})` |
| 连续读取最新消息 | `recent_messages({"limit":20,"paged":true})`，后续带上 `cursor`。 |

`since` 包含起点，`before` 不含终点。可传本地日期、带时区的 ISO 时间、Unix 秒或 13 位毫秒时间戳。无效日期或空区间会报错。查询词忽略大小写，百分号和下划线按字面匹配。搜索覆盖解码后的完整文字和格式化后的消息，长文本尽量显示命中附近的内容。部分复合消息会命中原始字段，显示摘要未必包含该词。

**精确翻页**时保留同一工具和筛选条件，把 `next_cursor` 原样传给下一次调用的 `cursor`，直到 `has_more=false`。游标同时记录时间、消息 ID、分库和会话，避免同一秒多条消息漏读。它只用于定位，不能固定正在更新的数据版本。请像保护会话 ID 一样保护游标。

- `recent_messages` 和 `search_messages` 默认仍返回数组。加 `paged=true` 返回含 `messages`、`has_more`、`next_cursor` 和 `undecoded_scanned` 的对象。
- `chat_history` 的普通分页和 `chat_media` 同时提供新游标与旧的 `next_before`。使用新游标时不要再把时间上限改为 `next_before`。`around_id` 单独使用。
- `wechat_full` 的快照查询也支持 `cursor`，时间参数用 Unix 秒。窗口 OCR 仍按页滚动。
- `undecoded_scanned` 大于零表示遇到无法解码的记录，零命中时尤其需要注意。单条压缩消息的解压上限为 8 MiB。

查询只读已有数据库。原版按会话统计最近时间，先选出需要的消息，再读取正文。进程内只缓存统计值和最近 8 次检索的命中位置，数据库替换后失效。有活跃写入日志时跳过缓存。无持久化全文索引，首次搜索罕见词仍可能遍历整个库。

回归测试使用合成 SQLite 数据、临时 HOME 和模拟窗口。在仓库根目录执行 `python3 -B -m unittest discover -s tests -v`，无需微信登录，也不会发送消息。

<a id="full-agent-install"></a>

## 复制给 Agent 安装完整模式

```text
请在我的 Mac 上安装并验证微信历史查询和发送功能。仓库是 https://github.com/raynegao/wechat-ai-bridge 。
检查 macOS 13+、Python 3.9+、Git 和中文版桌面微信 4.x。用 HTTPS 克隆到 ~/tools/wechat-ai-bridge。
已有同名目录时先核实远端，仅在干净的 main 分支上 git pull --ff-only。否则保留原目录，另找空目录克隆。
先查 bash install.sh --help 是否明确支持 --full；不支持就停止，旧脚本会忽略未知选项。
在仓库根目录运行 bash install.sh --full。保留原来的 wechat、wechat_screen 以及其他 MCP 配置。
若没有 Codex CLI，请用脚本打印的 command 和 args 合并到我的 Codex 配置。不要用旧安装流程或启动同步守护。

默认通过微信界面查指定会话的历史。如果我另行指定了自己的可读 SQLite 快照目录，
运行 bash install.sh --full --history-dir "我指定的绝对路径"。不要扫描其他账号、索要密钥或复制别人的聊天库。

请实际核对以下几项，并分别报告结果，不要复述私人聊天。
1. Codex 是否连上 wechat_full，是否列出 6 个工具。需要重启或授权时告诉我具体操作。
2. 我打开愿意测试的会话后，调用 wechat_status，再用 chat_history 查那个会话，source=ui、pages=2。
   看 pages_read 和 stop_reason。若只读到一页，就说一页。微信窗口拒绝截图时停止读屏。可以继续检查独立窗口的发送预检。
3. 如果我提供了快照，用 source=snapshot 搜一个我知道在旧记录中出现过的关键词。无快照就如实说明。
4. 我双击文件传输助手、打开独立窗口后，调用 wechat_send_message，to 填窗口完整标题，text 填“发送预检”，dry_run=true。
   安装验收只做预检，不实际发送。平时我要求发送时，再让我在本机弹窗核对收件人和全文并确认。
工具已加载、历史可查、发送预检通过、已实际发出是四个不同的结果，请分开告诉我。
```

### 能查多早，能否直接发

| 需求 | `wechat_full` 的做法 |
|---|---|
| 查一个会话更早的内容 | `chat_history`、`search_messages` 默认先在微信聊天页识别文字并向上滚动。可定位左栏唯一可见的同名会话，其他情况请手动打开。每次默认 4 页，最多 12 页，停在已查位置，可再查。零命中只覆盖已读到的页面。 |
| 搜所有会话或指定日期 | 绑定**自己的可读快照**后，按关键词跨会话搜索，或用 `since`（含）、`before`（不含）限定 Unix 秒。返回 `source=snapshot`，可搜索范围取决于快照内容和日期。旧快照不会自动获得今天的消息。 |
| 从日常提问自动选来源 | 默认 `source=auto`。指定会话时先查界面；界面报错或没有匹配，可用已绑定快照继续。只想用一种来源时显式选 `ui` 或 `snapshot`。跨会话或限定时间的查询直接使用快照。 |
| 给指定联系人发一条文字 | 先核对完整会话标题，由机主在 Mac 弹窗确认，随后检查空输入框并核对粘贴后的正文。发现已有草稿、窗口切换或用户操作就中止。独立窗口提交后没有实时记录可查时返回 `sent=null`，请直接查看会话，勿自动重发。 |

安装命令为 `bash install.sh --full`。新版无参数安装也走这条路径，不需要 sudo。带 `--dry-run` 或 `--smoke` 只检查握手。显示微信窗口需要给实际运行 MCP 的应用授予屏幕录制权限；切换会话、翻页、发送还需要辅助功能权限。新模式不需要完全磁盘访问。若微信禁止共享主窗口，界面查询会受限。此时仍可查询已绑定的可读快照，也可以在目标独立窗口上预检发送。

**日常可以这样问**

- “帮我查我和小李之前哪天说过寄快递。”Agent 可先查微信会话，再按返回的来源和覆盖范围作答。
- “查上个月所有会话里提到快递的记录。”这需要覆盖相应日期的快照，结果按消息时间返回。
- “给文件传输助手发一条：周五带充电器。”请在本机弹窗核对标题和全文。安装本身不会触发这条消息。

**可选快照**应是本人选定的、已经可以用 SQLite 打开的静态数据，支持同目录的 `contact.db` 和 `message_0.db`、`message_1.db` 等分库，也支持 `contact/contact.db` 和 `message/message_*.db` 布局。不要把仍有待写事务的库、微信加密库或备份 ZIP 当成快照。安装器只在本机用户的 Application Support 下保存所选目录的路径，不复制聊天，不更改原库。若 `undecoded_scanned` 大于零，说明部分压缩消息未能解码，不能把零命中解读为快照里一定没有。手动注册 Codex 后也可以运行 `python3 -IB tools/install_screen.py --bind-history "/已授权的快照目录"`。

**和已有全量同步环境的区别**：朋友只有加密聊天库时，安装成功并不会获得全账号的实时历史。未绑定可读来源时，可用的是微信界面能显示的范围。新模式不会更改微信签名、从进程取密钥或替换旧客户端配置。

<a id="agent-install"></a>

## 复制给 Agent 安装窗口只读模式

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

## 原版工程与原开发环境说明

原来不带参数启动的 `server.py` 列出 **16 个**工具，依赖原开发机已有的数据和同步环境。以下为历史工程记录。新 Mac 请使用页首的 `--full` 或 `--screen-only` 指令，无需执行下文步骤。

[移植适配](./移植适配.md) · [早期完整模式实测记录](./完整攻略.md)

### 原开发环境（2026-12-02）

- 微信 **4.2.1** 运行中；读走本地解密库（launchd 每 30s 同步），发走 `~/tools/wechat-cli/wechat-cli4x` 界面驱动（截图+OCR+CGEvent，已适配 4.2.x 无辅助功能树的情况）
- 数据目录：`~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/wxid_EXAMPLE/db_storage/`
- 当前 MCP 提供 16 个工具，包括读（list_chats / recent_messages / chat_history / search_messages / search_contacts / chat_media / get_media）、开窗和发送（wechat_open_chat / wechat_send_message）、状态兜底（wechat_status / wechat_read_screen）、企业微信（wecom_* 5 个）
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

<a id="send-status"></a>
## 发送状态与处理

原版 `wechat` 先精确解析账号、完整备注名、昵称或微信号。同名窗口无法区分时会中止。新版调用仓库自带的 `bin/wechat-cli4x`，预检走 `send-request`，实际提交走 `send-session`，通过标准输入传递收件人和正文。`WECHAT_CLI` 仅影响原版读屏与状态查询。`wechat_full` 使用同一窗口程序的 `portable` 命令，额外要求机主弹窗确认。

1. 先用 `wechat_send_message({"to":"文件传输助手","text":"发送预检","dry_run":true})`。预检不激活微信，也不写草稿。只有 `state=preflight_ready` 且 `target_verified=true` 表示目标窗口已核对。独立窗口的输入框会在实际操作时检查。
2. `state=auto_open_available` 表示可尝试自动开窗。预检时 `target_verified=false`，尚未操作窗口。真正开窗时只在微信搜索框输入唯一的会话标题，回读并比对搜索词，检查本地会话索引中目标是否独占首位，再向对应主窗口发送双击事件。新窗口必须具有相符的标题、进程、独立窗口编号和焦点。搜索候选本身不能授权发消息。若排序冲突或窗口检查失败，程序停止，不会尝试下一行。
3. 实发时 `route=window_keyboard` 表示辅助功能和系统窗口列表都找到唯一匹配的微信窗口。发送前再次核对微信进程、窗口编号、完整标题和焦点。只向微信进程发送按键。粘贴后通过全选和复制比对完整草稿，通过后按一次回车。需要微信设置为回车发送。
4. `route=main_keyboard` 仅适用于主窗口已打开目标且能读取画面时。它用本次截图核对会话标题、输入框和新回显。不会点击搜索结果。临时截图按调用隔离，完成后删除。
5. 发送时不要同时操作键盘或点击窗口。已有草稿不会被自动清空。中止后请检查输入框。剪贴板若在操作期间被其他应用更新，程序会保留新内容。若已主动切换到别的应用，程序不会强行切回。
6. 收到匹配的本机记录后，原版会再次检查独立窗口身份、位置和状态，只操作该窗口自己的关闭按钮。它也会关闭你为发送手动打开的目标独立窗口。预检、主窗口发送、跳过等待（`verify_timeout=0`）以及没有实时发出记录的 `wechat_full` 都不会触发自动关窗。

| 返回值 | 含义和处理 |
|---|---|
| `window_capture_blocked` | 主窗口无法读屏。原版仍可预检自动开窗条件，不需要降低微信隐私设置。 |
| `window_ready` | 已打开或复用目标独立窗口，没有写入或发送消息。 |
| `main_window_busy`、`search_layout_unknown` | 请先退出已有搜索、弹窗或全屏模式。未识别的布局不会继续操作。 |
| `selection_not_verified`、`auto_open_ambiguous` | 搜索词不能唯一对应联系人，或本地会话顺序未确认。可以手动打开独立窗口再预检。 |
| `open_detached_chat`、`window_not_verified` | 请保持正确的独立窗口在当前桌面可见，检查窗口完整标题和权限。 |
| `existing_draft`、`draft_not_verified`、`user_input_detected` | 没有按发送键。请检查是否留有草稿并自行处理。 |
| `state=verified_local` | 原版在指定会话中找到了发送后新增、本人发出、正文匹配的纯文本记录。 |
| `window_cleanup=closed` | 已确认本次独立窗口消失。 |
| `window_cleanup=user_active`、`window_changed`、`editor_unverified` | 你已接手微信、窗口发生变化或无法确认输入框为空，程序保留窗口。 |
| `window_cleanup=not_confirmed`、`close_unavailable`、`close_unconfirmed` | 没有确认发出记录、没有可用的关闭按钮或无法确认窗口已关闭。关窗状态不改变消息结果，不要据此重发。 |
| `local_echo_confirmed` | 主窗口中出现了新增的同文回显。回显和本机记录都不能证明送达或已读。 |
| `sent=null`、`send_outcome_unknown` | 可能已经按下回车。请先核对原会话，禁止自动重发。独立窗口的 `wechat_full` 无法凭静态快照确认刚发出的消息。 |

原版自动开窗使用随仓库提供的窗口工具、联系人库和会话库，已在中文版 Mac 微信 4.2.1 验证。界面布局、置顶列表或新消息可能改变行位置。只有通过最终窗口核验才会进入编辑器。旧客户端如未列出 `wechat_open_chat`，请重新连接后使用。独立安装的 `wechat_full` 与只读的 `wechat_screen` 不使用本机实时会话索引。

开窗用 `sync.sh --window-index` 单独刷新会话和联系人。列表延迟时在后台等待一次更新，时间戳只用来决定何时刷新，仍需重新核对账号和排序。文本查询和发送确认使用 `sync.sh --db-only`。两种按需刷新均使用已有本机离线配置和独立临时目录。附件查询和常规后台同步仍导出媒体，消息与媒体分别记录更新时间。原版同一时间只允许发送一条。默认等待本机记录 60 秒，`verify_timeout=0` 表示跳过等待。`send-audit.log` 新记录只保存时间、字数和结果。源码、编译和预检命令见 [微信窗口工具](wechat-cli/README.md)。
