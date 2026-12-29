# WeChat Explorer

简洁克制的原生 macOS（Swift 6 + SwiftUI）微信 4.x 聊天记录浏览、导出与只读 MCP 工具。

## 界面预览

| 会话浏览与图片解码 | 导出面板 |
| --- | --- |
| ![会话浏览界面](docs/screenshots/chat-view.jpg) | ![导出面板](docs/screenshots/export-sheet.jpg) |

## 下载与安装

前往 [Releases](https://github.com/Zephyr-Lyu/wechat-explorer/releases) 下载最新 Universal macOS（`arm64` + `x86_64`）压缩包，解压后将 `WeChatExplorer.app` 拖入 `/Applications`。

因安装包使用 ad-hoc 签名，首次打开若被 macOS Gatekeeper 拦截，可执行：

```bash
xattr -cr /Applications/WeChatExplorer.app
```

## 核心特性

- **零明文落盘**：通过 APFS `clonefile` 创建微信加密数据库的零拷贝快照，运行时由 SQLCipher 4 实时解密读取，不在磁盘保存明文数据库。
- **免 SIP / 免 sudo 密钥获取**：
  - 使用独立临时副本 + LLDB 捕获数据库主密钥（不修改原版 `/Applications/WeChat.app`），同时支持直接导入 `keys.json`。
  - 所有密钥与 MCP / OAuth 凭证均安全存储于 macOS Keychain。
- **图片离线秒解**：支持微信 4.x V2（AES-128-ECB + raw + XOR）、V1 与旧版 XOR `.dat` 图片解码，并从 `app_data/{net,ilink}/kvcomm/*.statistic` 离线推导 V2 图片密钥。
- **灵活导出**：支持单选/多选联系人与群聊，导出为 **Markdown / JSON / CSV**，并可选打包 `assets/` 媒体资源。
- **嵌入式只读 MCP 服务**：
  - 基于 Streamable HTTP 提供 7 个只读工具，并在源文件变化时自动刷新 APFS 快照，确保查询结果保持最新。
  - 同时兼容 **静态 Bearer Token**（本地客户端）与标准 **OAuth 2.1（Authorization Code + PKCE S256、RFC 9728 / RFC 8414 元数据发现、口令确认页）**。
  - 支持可选自动启停 `cloudflared` 临时隧道，方便接入远程 AI 客户端。

## 环境要求

- macOS 14.0+
- 微信 macOS 4.x 客户端
- Swift 6 / Xcode Command Line Tools（自动提取数据库密钥依赖 `/usr/bin/lldb`）
- 可选：`cloudflared`（用于公网 OAuth 隧道）

## 构建与运行

```bash
# 仅构建当前架构
./scripts/build_app.sh

# 构建 Universal（arm64 + x86_64）发行包
./scripts/build_app.sh --universal

open build/WeChatExplorer.app
```

脚本会编译 Release 版本、内嵌 `SQLCipher.framework` 并执行 ad-hoc 签名与校验。

## 运行测试

使用完整 Xcode：

```bash
swift test
```

仅安装 Command Line Tools 时需显式指定 `Testing` 框架路径：

```bash
swift test \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
```

## MCP 工具列表

| 工具 | 说明 |
| --- | --- |
| `list_contacts` | 搜索或按最近活跃顺序列出联系人与群聊 |
| `get_messages` | 按联系人或群聊分页拉取聊天记录 |
| `search_messages` | 跨会话或限定联系人按关键词搜索消息（支持 Zstd 压缩消息） |
| `get_message_context` | 按 `local_id` 获取目标消息前后 N 条对话上下文 |
| `list_files` | 列出聊天中的文件消息及本地可用状态 |
| `read_file` | 只读读取本地文件内容（PDF / Office / 文本 / ZIP 目录），或解码并返回图片 |
| `sync_snapshot` | 强制刷新一次本地 APFS 加密快照（只读工具在源文件变化时已自动刷新） |

### 鉴权方式

- **本地模式**：在应用「设置 → MCP」中开启服务并复制客户端配置（`http://127.0.0.1:<port>/mcp` + `Authorization: Bearer <token>`）。
- **OAuth 2.1 模式**：在「设置 → OAuth 与隧道」中查看 `Client ID`、`Client Secret` 与授权口令，并可一键随 MCP 自动启停 `cloudflared` 隧道。`/mcp` 同时放行静态 Token 与 OAuth `access_token`。

## 隐私与免责声明

- 本工具仅在本地只读解析用户自己的微信数据，不会上传任何聊天内容或密钥至第三方服务器（开启 `cloudflared` 隧道时除外，仅响应经鉴权的请求）。
- 本项目仅供个人本地备份、检索与学习研究使用，请严格遵守相关法律法规及软件服务条款。

## 许可证

[MIT License](LICENSE)
