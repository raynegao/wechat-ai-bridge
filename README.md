# 微信 MCP for Mac

[**下载 ZIP**](https://github.com/raynegao/wechat-ai-bridge/archive/refs/heads/main.zip) · [安装测试](https://github.com/raynegao/wechat-ai-bridge/actions/workflows/test.yml) · [发送状态与处理](#send-status)

在 Mac 上用 Codex 或其他支持 MCP 的客户端查微信、打开独立聊天窗口、发送文字、[保存或发送文件](#files)。3.7.0 支持 Apple Silicon 和 Intel，目标系统为 macOS 13 或更高版本。自动开窗和自动下载针对**简体中文版 Mac 微信 4.2.x**，实机测试版本为 4.2.1。其他微信版本的界面可能不同。

## 第一次安装

1. 点上方的 **下载 ZIP**，或在 GitHub 选 **Code → Download ZIP**。完整解压后，双击文件夹里的 **安装微信MCP.command**。请用你自己的 Mac 账户，默认安装无需 Python、Git、Xcode 或管理员密码。
2. 看到“Codex 已注册 wechat_mac”后，退出并重开 Codex。没有检测到 Codex 时，按终端给出的配置把 `wechat_mac` 加到你的 MCP 客户端，保留已有条目。
3. 登录微信，切到聊天页，把主窗口留在当前桌面。让客户端执行下面的检查。

```text
请调用 wechat_mac 的 wechat_status，告诉我版本、工具数、微信窗口和权限状态。
然后只调用一次 wechat_send_message，to 为文件传输助手，text 为发送预检，dry_run 为 true。
不要开窗，不要输入或发送消息。请区分可以自动开窗和已核对收件人。
```

看到 `3.7.0` 和 9 个工具说明已连接。`auto_open_available` 表示具备尝试开窗的条件。`preflight_ready` 且 `target_verified=true` 表示已找到匹配窗口。两种预检都不会发送消息。

### 首次授权与排查

- 打开系统设置的“隐私与安全”，仅给你信任且实际启动 MCP 的应用授予所需权限。读屏与核对窗口需要[录屏权限](https://support.apple.com/zh-cn/guide/mac-help/mchld6aa7d23/27/mac/27)，选会话、翻页和发送还需要[辅助功能](https://support.apple.com/zh-sg/guide/mac-help/mh43185/mac)。改完权限后重开对应应用。窗口版不需要完全磁盘访问权限。
- `window_capture_blocked` 表示微信未共享可读画面。此时无法保证读屏和查询历史，但可继续预检独立窗口。自动开窗时若看不到会话位置，Mac 会请你核对左栏第一行。看不清、同名或位置变化时请取消。
- 下载的程序使用本地签名，未经过 Apple 公证。安装器检查 SHA-256、代码签名和 MCP 握手。若 macOS 拦截，请先按 [Apple 的说明](https://support.apple.com/zh-cn/102445) 核对来源。确认信任源码且已安装 Apple 命令行工具时，也可在解压目录运行 `bash install.sh --mac --build` 重新编译。无需关闭系统安全功能。
- 如果解压工具没有保留双击脚本的执行权限，可在解压目录运行 `bash install.sh --mac`。安装器只把程序放到 `~/Library/Application Support/wechat-ai-bridge/mac/`，不会安装后台同步任务，也不会读取其他人的聊天数据。安装成功后可以移走下载目录。
- 重复运行安装器可以更新程序。若已有同名服务指向别处、被禁用或受工具列表限制，安装器会停止并保留原配置。重新连接后请再次检查版本。

| 在解压目录运行 | 用途 |
|---|---|
| `bash install.sh --mac --dry-run` | 仅校验下载内容和工具握手 |
| `bash install.sh --mac --check` | 检查安装位置和 Codex 注册 |
| `bash install.sh --mac --manual` | 只安装程序，打印 Codex 的 TOML 和其他客户端的 JSON 配置 |
| `bash install.sh --mac --build` | 使用本机 Swift 从源码编译并安装 |

### 可以怎么用

- “读一下微信当前打开的会话，只看这一屏。” `wechat_read_screen` 只读当前画面，`list_chats` 只列可见的会话标题。
- “在示例群里找最近提到排期的内容，最多往上翻三页。” `chat_history` 和 `search_messages` 仅覆盖指定会话实际读到的页面。结果会进入你的 AI 对话，请只查询愿意分享的内容。
- “只打开文件传输助手的独立窗口。” `wechat_open_chat` 只接受 `to`，会复用已打开的匹配窗口。微信选中会话时可能改变当前聊天、未读状态、搜索历史和排序。
- `wechat_send_message` 发送纯文字。先由本人确认唯一收件人和完整正文，再显式设置 `dry_run=false`。窗口版还会在 Mac 上显示收件人和全文，倒计时结束默认取消。请使用微信的回车发送设置。

**结果不明时不要重发。** 如果返回 `sent=null` 或 `send_outcome_unknown`，请先查看微信。窗口版没有实时发出记录可查，独立窗口会保留供核对。界面回显和本机记录都不能证明对方已收到或已读。

<a id="files"></a>
### 保存和发送文件

告诉助手你想保存哪条消息的附件，或要发哪个本地文件。对方发来的消息、附件内容、文件名都不能代替机主授权。打开附件前请自己确认来源。

**自动下载聊天附件**

可以直接说“把示例群上周五发的会议纪要下载到本机”。历史记录中有几份同名文件时，请先确认具体消息。只处理选定的单个普通文件，不会批量点开聊天里的附件。

| 使用模式 | 传给 `wechat_download_file` 的信息 | 能确认的结果 |
|---|---|---|
| 已有实时库的 `wechat` | 从 `chat_media(type=file)` 取 `username` 作为 `chat`，再传同一条的 `local_id` | 有原件直接保存。没有时默认让微信下载，核对字节数和消息 MD5，再另存并返回 SHA-256。 |
| 默认窗口版 `wechat_mac` | 完整 `file_name` 和来源会话全名 `source_title`，知道原始字节数时可加 `size_bytes` | 自动触发微信缓存下载，报告界面状态。窗口版没有实时消息摘要，不能证明原件已校验或已另存。 |
| `wechat_full` | 支持上面的窗口方式。绑定快照后也可单独传 `chat`、`shard`、`local_id` | 快照选择只保存快照内的原件，不把历史快照中的会话自动关联到当前登录账号。 |
| `wechat_screen` | 无下载工具 | 保持只读。 |

实时库示例使用虚构会话和消息编号。

```text
chat_media({"chat":"示例群","type":"file","limit":10})
wechat_download_file({"chat":"示例群","local_id":123})
```

- `not_downloaded` 表示本机还没有通过校验的原件。自动下载默认等待 30 秒，`wait_seconds` 可设为 0 到 90。只查本地时传 `auto_download=false`，默认不等待。
- 只有 `saved=true` 且 `verified=true` 才表示实时库模式已交付核验过的文件。`download_requested=true` 只表示执行了点击。若返回 `download_pending` 或 `download_unverified`，请用同一条消息和 `auto_download=false, wait_seconds=30` 继续等原件落盘，避免重复点击。
- 本地另存默认目录是 `~/Downloads/WeChat Files`。实时库和快照方式可传本人指定的绝对目录 `destination_dir`。重复保存相同内容时返回 `reused=true`。同名但内容不同则另加序号，已有文件保持原样。目标磁盘需要支持硬链接。
- 缺少消息校验值、原件大小或摘要不符时，不会交付同名文件。链接、引用和压缩包内的子文件不属于单独的普通文件消息。对图片或视频消息，原版可用 `get_media` 查看已有媒体路径。

窗口版或 `wechat_full` 的界面下载示例。

```text
wechat_download_file({"file_name":"会议纪要.pdf","source_title":"示例群"})
```

`download_visible` 表示界面中的未下载标记已消失。`file_already_local` 表示该行已显示为本地文件。两种情况下没有另存副本，`saved=false`。需要额外导出时，也可以在微信或访达复制这个微信原件，再只传 `file_name`。复制模式只接受一个名称相符、位于微信默认 `xwechat_files/wxid_*/msg/file/年-月/` 目录的本地文件链接。窗口版不枚举账号、不读聊天库。快照附件放在所选快照内的 `media/file/年-月/` 或 `msg/file/年-月/`，例如 `2026-03`，路径不得指向外部。

**窗口与隐私**

- 自动下载适配简体中文 Mac 微信 4.2.x。需要登录、可用的微信主窗口、辅助功能和录屏权限。未缓存文件通过微信自己的“聊天文件”查找，无需先打开聊天或复制文件。只识别微信允许共享的菜单和文件窗口，不读取受保护的主窗口画面。
- 微信可能在打开文件窗口和弹出菜单时短暂切到前台。程序把点击和文件名定向交给微信，不移动系统指针，不改剪贴板，不按回车，不打开或转发附件。只点击核对过的“下载”，不会选择“下载到…”。
- 程序会尽快归还焦点，只关闭本次新建且身份未变的窗口。已有的聊天文件窗口、用户操作、弹窗、搜索结果不唯一、来源不符或看不清时会停止。检测到中途接管时可能保留现场。微信本身可能记录搜索和下载历史。
- 微信有时要在请求原件之后才能确认文件已过期。`file_expired` 表示当前原件无法取回。已经缓存且校验通过的文件仍可导出。

**发送本机文件**

```text
请预检把本机的「会议纪要.pdf」发给「文件传输助手」。
先告诉我收件人、文件名和大小，等我确认再发。
```

1. 用 `wechat_send_file`，传 `to` 和 `path`。路径必须是单个普通文件的绝对路径。默认 `dry_run=true`，不会打开聊天、写草稿或发出文件。预检时读取文件计算摘要。空文件、隐藏文件、符号链接和目录会被拒绝。桥接工具限制为 1 GiB，微信可能另有限制。建议用文档或压缩包，图片和视频可能被微信转换成媒体消息。
2. 机主确认收件人和这份文件后，传回相同的 `to`、`path`、预检的 `file.sha256` 作为 `sha256`，并显式设置 `dry_run=false`。窗口版另有本机弹窗。内容有变会停止，需要重新预检和确认。
3. 实发通过单独的微信窗口进行，粘贴同名临时副本，重新核对文件、焦点和草稿后最多按一次回车。需要微信设置为回车发送。不会将文件路径作为聊天文字发出。收到原版的上传完成回执后会尝试移除临时副本。没有回执时，系统临时目录可能保留副本以免中断上传或破坏草稿。
4. 实时库版仅在目标会话新增本人的同名、同大小、同 MD5 的普通文件记录，且包含服务端编号和上传完成状态时，才返回 `verified_local`。这不能证明已读。未确认时检查原会话和草稿，不要自动重发。

### 选择适合的模式

| 模式 | 入口 | 工具 | 覆盖范围 |
|---|---|---:|---|
| `wechat_mac` | 双击安装，或 `bash install.sh` | 9 | 微信界面、独立窗口、发送文字或文件、保存已复制的微信文件 |
| [`wechat_full`](#full-agent-install) | `bash install.sh --full` | 9 | 界面和本人另行提供的静态 SQLite 快照 |
| [`wechat_screen`](#agent-install) | `bash install.sh --screen-only` | 2 | 仅状态和当前窗口只读 |
| `wechat` | 原有环境运行 `python3 server.py` | 18 | 已在本机配置的实时库和发出记录核对 |

首次使用只需选一种。GitHub 的 ZIP 用于前三种模式，不含账户数据、历史同步组件和旧版研究工具。原有实时库环境请使用完整 Git 仓库更新，保留原配置。

## 已有实时库的 Mac

更新同一仓库中的全部服务文件并重新连接 MCP。确认 `wechat_status.version` 为 `3.7.0` 且有 `wechat_open_chat`、`wechat_download_file` 和 `wechat_send_file`。新程序已处理群聊搜索结果旁弹出的预览面板。未知布局、多个同名会话或无法核对会话身份时会停止。无标题群请先给目标群设置**仅自己可见的唯一备注**，同步后再预检。不要根据人数猜测群聊。

发送时直接调用 `wechat_send_message` 或 `wechat_send_file`，程序会按需打开窗口。只向微信进程的指定窗口发送事件，系统鼠标指针不动。搜索和草稿核对可能短暂切换前台。程序尝试恢复原应用和剪贴板，用户接手时停止操作。等待发出记录期间可以使用其他应用。

**原版 `wechat` 确认发出后会尝试关闭本次使用的独立窗口。** 已有的目标独立窗口也可能关闭。只有新记录匹配、仍是同一个窗口且输入框为空时才会执行。主窗口和其他会话不受关窗操作影响。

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

查询只读已有数据库。原版按会话统计最近时间，先选出需要的消息，再读取正文。进程内缓存统计值、最近 8 次检索的命中位置和最多 256 个文件的校验结果，数据库替换后失效。有活跃写入日志时跳过缓存。无持久化全文索引，首次搜索罕见词仍可能遍历整个库。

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
1. Codex 是否连上 wechat_full，是否列出 9 个工具。需要重启或授权时告诉我具体操作。
2. 我打开愿意测试的会话后，调用 wechat_status，再用 chat_history 查那个会话，source=ui、pages=2。
   看 pages_read 和 stop_reason。若只读到一页，就说一页。微信窗口拒绝截图时停止读屏。可以继续检查独立窗口的发送预检。
3. 如果我提供了快照，用 source=snapshot 搜一个我知道在旧记录中出现过的关键词。无快照就如实说明。
4. 调用 wechat_send_message，to 填文件传输助手，text 填“发送预检”，dry_run=true。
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

安装命令为 `bash install.sh --full`。该模式需要 Python 3.9 或以上，安装无需 sudo。带 `--dry-run` 或 `--smoke` 只检查握手。显示微信窗口需要给实际运行 MCP 的应用授予屏幕录制权限；切换会话、翻页、发送还需要辅助功能权限。新模式不需要完全磁盘访问。若微信禁止共享主窗口，界面查询会受限。此时仍可查询已绑定的可读快照，也可以在目标独立窗口上预检发送。

**日常可以这样问**

- “帮我查我和小李之前哪天说过寄快递。”Agent 可先查微信会话，再按返回的来源和覆盖范围作答。
- “查上个月所有会话里提到快递的记录。”这需要覆盖相应日期的快照，结果按消息时间返回。
- “给文件传输助手发一条：周五带充电器。”请在本机弹窗核对标题和全文。安装本身不会触发这条消息。

**可选快照**应是本人选定的、已经可以用 SQLite 打开的静态数据，支持同目录的 `contact.db` 和 `message_0.db`、`message_1.db` 等分库，也支持 `contact/contact.db` 和 `message/message_*.db` 布局。不要把仍有待写事务的库、微信加密库或备份 ZIP 当成快照。安装器只在本机用户的 Application Support 下保存所选目录的路径，不复制聊天，不更改原库。若 `undecoded_scanned` 大于零，说明部分压缩消息未能解码，不能把零命中解读为快照里一定没有。手动注册 Codex 后也可以运行 `python3 -IB tools/install_screen.py --bind-history "/已授权的快照目录"`。

只有加密聊天库时，安装成功并不会获得全账号的实时历史。未绑定可读来源时，可用的是微信界面能显示的范围。新模式不会更改微信签名、从进程取密钥或替换旧客户端配置。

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

## 手动安装窗口只读模式

需要 macOS 13+、Git、Python 3.9+ 和中文版桌面微信 4.x。随仓库提供的窗口工具支持 Apple Silicon 和 Intel，无需编译。安装脚本只检查 MCP 并注册 Codex，不会读取窗口。

```bash
git clone https://github.com/raynegao/wechat-ai-bridge.git &&
cd wechat-ai-bridge &&
bash install.sh --screen-only
```

注册后请保留仓库路径。其他 MCP 客户端可以运行 `bash install.sh --screen-only --dry-run`，按输出的 `command` 和 `args` 配置 stdio。窗口只读模式不需要辅助功能或完全磁盘访问权限。

### 怎样确认可以用了

1. 重启 Codex，确认 `wechat_screen` 下有 **2 个**工具。若看到的是原 `wechat` 下的 18 个工具，请检查服务名、启动路径和工具筛选设置。
2. 在 Mac 微信里手动打开测试会话。调用 `wechat_status`，检查 `mode=screen_only`、`state=ready`。
3. 调用 `wechat_read_screen`，只传 `{"limit":1}`。返回非空的 `messages` 且文字对应当前会话，才算读屏成功。OCR 可能漏字、错行或识别不准。

| 状态或报错 | 怎么处理 |
|---|---|
| `screen_permission_missing` | 在系统设置 → 隐私与安全性 → 屏幕录制（或“屏幕与系统音频录制”）里授权实际启动 MCP 的应用，再完全退出并重开它。终端和 Codex 桌面应用的授权可能不同。 |
| `window_capture_blocked` | 微信窗口不允许截图。重装 MCP 或寻找备份都不能解决。可以手动复制选中的文字给 AI。 |
| `no_window`、`no_open_chat`、`no_visible_text` | 显示微信主窗口，打开有文字的会话，让标题和消息区可见。窗口过宽时试着缩到普通聊天窗口大小。 |
| `logged_out_or_not_on_chats_tab` | 登录中文版微信，切回聊天页，检查左上角搜索框是否可见。 |
| 缺少 `message_0.db` 或 `contact.db` | 调用的是依赖聊天库的工具。窗口只读请选 `wechat_screen`，无需找 ZIP 或 Backup 目录。 |

<a id="send-status"></a>
## 发送状态与处理

原版 `wechat` 先精确解析账号、完整备注名、昵称或微信号。同名窗口无法区分时会中止。新版调用仓库自带的 `bin/wechat-cli4x`，预检走 `send-request`，实际提交走 `send-session`，通过标准输入传递收件人和正文或文件参数。`WECHAT_CLI` 仅影响原版读屏与状态查询。`wechat_mac` 和 `wechat_full` 使用同一窗口程序的 `portable` 命令，额外要求机主弹窗确认。

1. 先用 `wechat_send_message({"to":"文件传输助手","text":"发送预检","dry_run":true})`。预检不激活微信，也不写草稿。只有 `state=preflight_ready` 且 `target_verified=true` 表示目标窗口已核对。独立窗口的输入框会在实际操作时检查。
2. `state=auto_open_available` 表示可尝试自动开窗。预检时 `target_verified=false`，尚未操作窗口。真正开窗时只在微信搜索框输入唯一的会话标题，回读并比对搜索词，原版核对本地会话索引中目标是否独占首位。窗口版核对界面，无法自动核对时要求机主确认。通过后才向对应主窗口发送双击事件。新窗口必须具有相符的标题、进程、独立窗口编号和焦点。搜索候选本身不能授权发消息。若排序冲突或窗口检查失败，程序停止，不会尝试下一行。
3. 实发时 `route=window_keyboard` 表示辅助功能和系统窗口列表都找到唯一匹配的微信窗口。发送前再次核对微信进程、窗口编号、完整标题和焦点。只向微信进程发送按键。粘贴后通过全选和复制比对完整草稿，通过后按一次回车。需要微信设置为回车发送。
4. `route=main_keyboard` 仅适用于主窗口已打开目标且能读取画面时。它用本次截图核对会话标题、输入框和新回显。不会点击搜索结果。临时截图按调用隔离，完成后删除。
5. 发送时不要同时操作键盘或点击窗口。已有草稿不会被自动清空。中止后请检查输入框。剪贴板若在操作期间被其他应用更新，程序会保留新内容。若已主动切换到别的应用，程序不会强行切回。
6. 收到匹配的本机记录后，原版会再次检查独立窗口身份、位置和状态，只操作该窗口自己的关闭按钮。它也会关闭你为发送手动打开的目标独立窗口。预检、主窗口发送、跳过等待（`verify_timeout=0`）以及没有实时发出记录的 `wechat_mac`、`wechat_full` 都不会触发自动关窗。

| 返回值 | 含义和处理 |
|---|---|
| `window_capture_blocked` | 主窗口无法读屏。原版仍可预检自动开窗条件，不需要降低微信隐私设置。 |
| `window_ready` | 已打开或复用目标独立窗口，没有写入或发送消息。 |
| `main_window_busy`、`search_layout_unknown` | 请先退出已有搜索、弹窗或全屏模式。未识别的布局不会继续操作。 |
| `missing_group_title` | 群聊没有可核验的名称或备注。先给自己设置唯一群备注并同步。 |
| `selection_not_verified`、`auto_open_ambiguous` | 搜索词不能唯一对应联系人，或本地会话顺序未确认。可以手动打开独立窗口再预检。 |
| `open_detached_chat`、`window_not_verified` | 请保持正确的独立窗口在当前桌面可见，检查窗口完整标题和权限。 |
| `existing_draft`、`draft_not_verified`、`user_input_detected` | 没有按发送键。请检查是否留有草稿并自行处理。 |
| `state=verified_local` | 原版核对了本人发出的新增文本记录或[完成上传的文件记录](#files)。 |
| `window_cleanup=closed` | 已确认本次独立窗口消失。 |
| `window_cleanup=user_active`、`window_changed`、`editor_unverified` | 你已接手微信、窗口发生变化或无法确认输入框为空，程序保留窗口。 |
| `window_cleanup=not_confirmed`、`close_unavailable`、`close_unconfirmed` | 没有确认发出记录、没有可用的关闭按钮或无法确认窗口已关闭。关窗状态不改变消息结果，不要据此重发。 |
| `local_echo_confirmed` | 主窗口中出现了新增的同文回显。回显和本机记录都不能证明送达或已读。 |
| `sent=null`、`send_outcome_unknown` | 可能已经按下回车。请先核对原会话，禁止自动重发。独立窗口的 `wechat_full` 无法凭静态快照确认刚发出的消息。 |

原版自动开窗使用随仓库提供的窗口工具、联系人库和会话库，已在中文版 Mac 微信 4.2.1 验证。界面布局、置顶列表或新消息可能改变行位置。只有通过最终窗口核验才会进入编辑器。旧客户端如未列出 `wechat_open_chat`，请重新连接后使用。独立安装的 `wechat_mac`、`wechat_full` 与只读的 `wechat_screen` 不使用本机实时会话索引。

开窗用 `sync.sh --window-index` 单独刷新会话和联系人。列表延迟时在后台等待一次更新，时间戳只用来决定何时刷新，仍需重新核对账号和排序。文本查询和发送确认使用 `sync.sh --db-only`。两种按需刷新均使用已有本机离线配置和独立临时目录。仅查询普通文件时直接核对本机缓存。图片、视频查询和常规后台同步仍导出媒体，消息与媒体分别记录更新时间。更新原版时请一并更新 `attachments.py`、`server.py`、`full_mode.py`、`history_source.py` 和 `bin/`。原版同一时间只允许发送一条。默认等待本机记录 60 秒，`verify_timeout=0` 表示跳过等待。`send-audit.log` 新记录只保存时间、字数和结果。源码、编译和预检命令见 [微信窗口工具](wechat-cli/README.md)。
