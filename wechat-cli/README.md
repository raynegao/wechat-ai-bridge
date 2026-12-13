# 微信 4.x 窗口工具

`src/wx4x/` 下的文件共同组成 macOS 上的 Swift 命令行程序，沿用 [OliviaY1/wechat-mcp-server](https://github.com/OliviaY1/wechat-mcp-server) 的本机交互思路。主窗口阅读使用截图和 Vision OCR。开窗使用微信菜单及定向到窗口编号的应用内双击。编辑器使用 macOS 辅助功能和进程定向按键，系统鼠标指针位置不变。

## 编译和检查

在仓库根目录执行以下命令即可编译当前架构的副本，保留仓库内的通用程序。

```bash
mkdir -p work
swiftc -O wechat-cli/src/wx4x/*.swift -o work/wechat-cli4x
work/wechat-cli4x status
```

分发版位于 `bin/wechat-cli4x`，支持 macOS 13 及以上的 Apple Silicon 和 Intel。窗口只读模式只调用 `status` 和不带会话参数的 `read`。其他读屏命令包括 `chats`、`read --chat <完整标题> --limit N` 和 `calibrate`。校准输出可能包含可见的聊天内容，请留在本机。

## 原生 MCP

`bin/wechat-cli4x mcp` 通过标准输入输出提供 9 个窗口工具，服务启动和枚举工具不需要登录微信。`MacMCP.swift` 负责协议与参数校验，`SearchPanel.swift` 核对搜索面板与群聊预览位置，`main.swift` 负责窗口操作。窗口版从不读取实时会话索引。无法通过可共享画面确定首行时，需要机主在本机核对。实际提交文字或文件都要求本机确认。`FileTransfer.swift` 负责文件身份校验、独立临时副本、剪贴板和防覆盖保存。支持范围见[保存和发送文件](../README.md#files)。

在仓库根目录执行 `bash install.sh --mac --dry-run` 可检查签名、文件完整性和工具握手。要测试自己编译的版本，请加 `--build`。只检查面板几何时可执行以下命令。

```bash
mkdir -p work
swiftc wechat-cli/src/wx4x/SearchPanel.swift tests/MacLayout.swift -o work/layout-test
work/layout-test
```

在合成目录和独立剪贴板上检查文件操作，不会打开微信或发送文件。

```bash
mkdir -p work
swiftc -D TEST_ATTACHMENTS wechat-cli/src/wx4x/*.swift tests/MacFiles.swift -o work/files-test
work/files-test
```

## 自动开窗与发送预检

原版和窗口版 MCP 都支持 `wechat_open_chat`，只打开或复用一个独立窗口。它只接受 `to`。选中聊天可能影响未读状态和列表排序。以下预检命令仅检查能力和已有窗口，不切换焦点、写入草稿或发出消息。

```bash
printf '%s\n' '{"chat":"文件传输助手","text":"发送预检","dry_run":true}' | bin/wechat-cli4x send-request
```

- `auto_open_available` 表示预检通过了自动开窗的前置检查，只有返回 `target_verified=true` 才表示窗口已核实。实发自动执行开窗步骤。
- `open-chat` 不接受消息正文。已安装的 `bin/wechat-cli4x` 通过标准输入向同一仓库的 `server.py --window-order` 核对账号和会话排序，不传递消息。需使用原版的 `plain/session.db`、联系人库和同步配置。开窗时只按需刷新这两个文件，无法确认唯一账号或最新排序时停止。请随仓库一起升级。
- Mac 微信 4.2.x 搜索框打开时会短暂占用前台。搜索标题以 Unicode 交给微信，使用剪贴板验证后恢复原内容。会话顺序确认和窗口双击在归还焦点后执行。每次选择都绑定原始进程和窗口，搜索框不按回车。切换窗口、列表插队、同名标题或草稿等情况会使自动流程中止。
- `status` 的 `state` 反映主窗口读屏状态。`keyboard_send` 表示进程具备辅助功能权限。是否找到目标以单次预检为准。
- `send-request` 通过标准输入接收 JSON。缺少明确的布尔值 `false` 时只预检。旧客户端的 `send` 命令也使用同一套窗口核对和按键逻辑。新客户端应使用标准输入，避免正文出现在进程参数中。
- 实际发送请从 MCP 发起，先向机主确认收件人和全文或具体文件。`--full` 使用 `portable` 命令并在 Mac 上额外确认。请保持回车发送设置，检查是否已有草稿或附件。
- 原版 MCP 使用 `send-session` 提交后，窗口程序立即尝试恢复前台和剪贴板，保留目标窗口引用，等待同一条进程管道上的本地记录核验结果。只有确认发出且输入框为空，才会操作原窗口的 `AXCloseButton`。重新打开的同名窗口不会被关闭。
- `window_cleanup` 与消息状态分别返回。只有 `closed` 表示已核对目标窗口消失。关闭失败不会重发消息。如果无法确认发出，包含窗口版独立窗口和单向旧接口，程序保留窗口供核对。

详见[安装说明](../README.md)和[发送状态与处理](../README.md#send-status)。
