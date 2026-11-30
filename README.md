# Swivel Sync

简体中文 | [English](README.en.md)

一个 macOS 菜单栏应用：切换 Claude 桌面版的账号和第三方网关，在账号之间同步 Code 模式的对话，并查看各项用量。

仅适用于 macOS 版 Claude 桌面程序，不涉及网页版 claude.ai、手机 App 和终端里的 Claude Code；文中的「Code 模式」指桌面版里的 Code 页面。

## 软件功能

### 一、切换：Claude 账号与第三方网关

**切换 Claude 账号**

Claude 桌面版同一时间只能登录一个账号。本软件为每个账号单独保存登录状态，在菜单栏面板中点击即可切换：自动退出 Claude、换入目标账号的登录状态，再重新打开 Claude，全程无需退出登录或重新输入账号。

**切换第三方网关**

Claude 桌面版也可以改用兼容 Anthropic 接口的第三方推理网关。网关与账号列在同一面板中，切换方式相同，也可以随时切回官方账号。

### 二、对话同步（默认开启）

**解决的问题**

Claude 桌面版 Code 模式的对话列表按账号分开存放：账号 A 中的对话，切换到账号 B 后不会显示，尽管对话内容仍保存在本机。

**同步方式**

每次切换账号前，先合并各账号的对话列表，再完成切换。无论切到哪个账号，看到的都是同一批对话。

**示例**

- 在账号 A 中开启对话「整理季度报表」，中途 A 的额度用尽。
- 切换到账号 B 后，列表中同样有「整理季度报表」，打开即可继续。
- 若在 B 中删除该对话，切回 A 时，A 中的这个对话也会一并删除。

**安全机制**

同步失败时取消本次切换并提示，不在同步未完成的状态下切换账号。每次同步前自动备份，可从备份恢复对话列表。

以上行为均可在「同步设置…」中关闭或调整，也支持随时手动同步。

### 三、用量查询

在菜单栏面板中按页面查看额度与余额：
- **Claude**：各账号的 5 小时额度和 7 天额度用量，以及各网关近 1 天、7 天的 token 用量。
- **CLI**：命令行工具（目前为 Antigravity CLI，即 agy）登录账号的订阅额度。附带 `agy-account`，可同时登录多个 Google 账号使用 agy。
- **CPA**：自建 CPA 服务中各订阅账号的额度。
- **API**：各家 API 的余额。

CLI、CPA、API 三页在配置后才显示。

### 四、终端查询

上述用量也可以在终端中查询，结果与面板一致：

| 命令 | 查询内容 |
| --- | --- |
| `claude-usage` | 各 Claude 账号用量 |
| `cli-usage` | 命令行工具账号额度 |
| `cpa-usage` | CPA 订阅额度 |
| `api-usage` | API 余额 |

命令随软件一起安装，首次启动时会自动放到 `~/.local/bin`。运行时会通知软件刷新数据；软件没开的时候，显示的是上一次查到的结果。

## 安装

需要 macOS 13 或更高版本，以及 Claude 桌面版。从源码构建需要 Swift 5.9 或更高版本；命令行用量脚本需要 Python 3。

### 下载安装包

1. 从 [GitHub Releases](https://github.com/uhovohu/swivel-sync-oss/releases) 下载最新的 `Swivel-Sync-X.Y.Z.dmg`。
2. 打开 dmg，把 `Swivel Sync.app` 拖进「应用程序」文件夹。
3. 第一次打开前，按下一节解除系统拦截。

软件没有自动更新，升级时下载新版本重新安装即可。

### 第一次打开：解除系统拦截

本项目没有 Apple 开发者证书，安装包只做了临时签名（ad-hoc），没有经过 Apple 公证。从网上下载的这种 App，macOS 会给它打上「隔离」标记，第一次打开时拦下来，提示「无法验证开发者」「Apple 无法检查其是否包含恶意软件」或「已损坏，无法打开」。App 本身没有坏，解除拦截就能正常使用。

**方法一：终端命令（推荐）**

把 App 拖进「应用程序」后，打开「终端」，运行：

```bash
xattr -dr com.apple.quarantine "/Applications/Swivel Sync.app"
```

这条命令去掉系统给这个 App 打的隔离标记，之后双击就能正常打开。它只影响 Swivel Sync 这一个 App，不改系统的安全设置。

**方法二：系统设置（不用终端）**

1. 双击打开 `Swivel Sync.app`，被拦下后点「完成」。
2. 打开「系统设置」→「隐私与安全性」，往下翻到「安全性」一栏，会看到 Swivel Sync 被阻止的提示，点旁边的「仍要打开」。
3. 按提示输入登录密码，再点「仍要打开」。

macOS 14 及更早版本也可以在「应用程序」里右键点 App，选「打开」，再在弹窗里点「打开」。macOS 15 起这个办法不再有效，请用上面两种方法。

**每次安装新版本后都要再做一次。**从源码自己构建的 App 没有隔离标记，不会被拦。

### 从源码构建

在仓库目录中运行：

```bash
./build-app.sh --install
open "/Applications/Swivel Sync.app"
```

## 文档

- [使用帮助（简体中文）](docs/help.zh-CN.md)
- [User Guide (English)](docs/help.en.md)
- [安全与威胁模型（英文）](SECURITY.md)
- [架构说明（英文）](docs/ARCHITECTURE.md)

## 参与贡献

见 [CONTRIBUTING.md](CONTRIBUTING.md)（英文）。Swift 包把可执行程序和 `SwivelCore` 库及其 Swift Testing 测试分开。

## 关于原版

本软件基于 Joe Sunny 的 [Swivel](https://github.com/jspanji/Swivel) 修改，按 MIT 许可证使用。软件名与 Bundle ID 均独立，可与原版同时安装。

## 许可证

[MIT](LICENSE)。非官方工具，与 Anthropic 及它查询的其他服务商无关。
