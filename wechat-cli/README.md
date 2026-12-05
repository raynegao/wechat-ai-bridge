# wechat-cli（微信 4.x 适配版 CLI）

让 AI（MCP 客户端）驱动本机微信 4.x（macOS）读聊天、发消息。
上游 [OliviaY1/wechat-mcp-server](https://github.com/OliviaY1/wechat-mcp-server) + wechat-cli 依赖微信 3.8.10 英文版的 AX 树；微信 4.2.x 整个主进程只暴露 8 个 AX 节点，AX 方案失效。
本适配版改用 **窗口截图 + Vision OCR + CGEvent 模拟键鼠** 驱动微信 4.x 中文 UI，不注入、不改微信本体。

## 组成（2026-12-02 整合后）

- `src/wx4x/main.swift` → 编译产物 `wechat-cli4x`：CLI 驱动，4 个子命令（status/chats/read/send），stdout 输出 JSON。
- MCP 服务器已并入 `~/tools/wechat-ai-bridge/server.py`（v3 整合版，见该目录 README「发送消息」一节）。本目录不再有独立 MCP server（原 server.ts 已删）。
- 窗口只读模式使用仓库中的 `bin/wechat-cli4x`，仅调用 `status` 和不带 `--chat` 的 `read`。见 [安装说明](../README.md#agent-install)。
- 完整模式优先使用 `WECHAT_CLI` 指定的程序，其次为 `~/tools/wechat-cli/wechat-cli4x`，最后使用仓库自带的程序。

## 编译

```bash
swiftc -O src/wx4x/main.swift -o wechat-cli4x
```

## 用法

```bash
wechat-cli4x status                      # 微信是否运行 + 主窗口
wechat-cli4x chats                       # 左面板会话列表（OCR 行聚类）
wechat-cli4x read [--chat <聊天名>] [--limit N]   # 不带 --chat 读当前打开的会话
wechat-cli4x send --chat <聊天名> --text <内容> [--request-id ID]
wechat-cli4x status --debug-ocr [<聊天名>]        # dump 面板 OCR 行 / 搜索流探测，调布局用
```

## 已实机验证

- 2026-12-02 17:31 干净测试消息成功发到文件传输助手（回显 + 落库双重确认）。
- 已知限制：微信正被用户操作（打字/移窗）时点击粘贴会被打断，报 header_verify_failed；此时消息不会发出（粘贴校验不过不按回车）。
- 布局常量在 `main.swift` 顶部（搜索框、输入框 y≈0.84、发送键、消息区/输入框 OCR 分区）。微信改版导致坐标失效时，用 `status --debug-ocr <聊天名>` 探测后改常量重编译。
