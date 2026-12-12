# 微信 4.x 窗口工具

`src/wx4x/main.swift` 是 macOS 上的 Swift 命令行程序，沿用 [OliviaY1/wechat-mcp-server](https://github.com/OliviaY1/wechat-mcp-server) 的本机交互思路。主窗口阅读使用截图和 Vision OCR。独立聊天窗口发送使用 macOS 辅助功能和进程定向按键，无需移动或点击鼠标。

## 编译和检查

在仓库根目录执行以下命令即可编译当前架构的副本，保留仓库内的通用程序。

```bash
mkdir -p work
swiftc -O wechat-cli/src/wx4x/main.swift -o work/wechat-cli4x
work/wechat-cli4x status
```

分发版位于 `bin/wechat-cli4x`，支持 macOS 13 及以上的 Apple Silicon 和 Intel。窗口只读模式只调用 `status` 和不带会话参数的 `read`。其他读屏命令包括 `chats`、`read --chat <完整标题> --limit N` 和 `calibrate`。校准输出可能包含可见的聊天内容，请留在本机。

## 无鼠标发送预检

在微信左侧双击文件传输助手，保留独立聊天窗口。下面的命令只检查窗口，不切换焦点、写入草稿或发出消息。

```bash
printf '%s\n' '{"chat":"文件传输助手","text":"发送预检","dry_run":true}' | bin/wechat-cli4x send-request
```

- `status` 的 `state` 反映主窗口读屏状态。`keyboard_send` 表示进程具备辅助功能权限。是否找到目标以单次预检为准。
- `send-request` 通过标准输入接收 JSON。缺少明确的布尔值 `false` 时只预检。旧客户端的 `send` 命令也使用同一套窗口核对和按键逻辑。新客户端应使用标准输入，避免正文出现在进程参数中。
- 实际发送请从 MCP 发起，先向机主确认收件人和全文。`--full` 使用 `portable` 命令并在 Mac 上额外确认。请保持回车发送设置，检查是否已有草稿或附件。
- 原版 MCP 使用 `send-session` 提交后，窗口程序立即尝试恢复前台和剪贴板，保留目标窗口引用，等待同一条进程管道上的本地记录核验结果。只有确认发出且输入框为空，才会操作原窗口的 `AXCloseButton`。重新打开的同名窗口不会被关闭。
- `window_cleanup` 与消息状态分别返回。只有 `closed` 表示已核对目标窗口消失。关闭失败不会重发消息。如果无法确认发出，包含 `--full` 独立窗口和单向旧接口，程序保留窗口供核对。

详见[安装说明](../README.md#agent-install)和[发送状态与处理](../README.md#send-status)。
