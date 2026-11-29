# Swivel Sync

简体中文 | [English](README.en.md)

Swivel Sync 基于 Joe Sunny 的 [Swivel](https://github.com/jspanji/Swivel) 修改，按 MIT 许可证使用。

一个 macOS 菜单栏应用：不用退出登录就能切换 Claude 桌面版账号，在不同账号之间同步 Code 模式的对话（默认开启，每次切换账号自动同步），切换第三方推理网关（Gateway），并在菜单栏面板里查看 Claude、CLI、CPA、API 的用量。Claude 页始终显示；CLI、CPA、API 页配置后才出现，它们的设置始终可以从齿轮菜单打开。

仅适用于 macOS 版 Claude 桌面程序，不涉及网页版 claude.ai、手机 App 和终端里的 Claude Code；文中的「Code 模式」指桌面版里的 Code 页面。

## 相对 Swivel 的改动

和原版 Swivel 相比，主要新增和修改了：

- **账号间对话同步**：Claude 桌面版 Code 模式的对话，在不同账号之间同步，切换账号后看到的是同一批对话。**默认开启**：每次切换账号都会先同步再切换，同步失败就取消这次切换；在某个账号里删掉的对话，其他账号也会删掉。这些都可以在 **同步设置…** 里关闭。
- **Gateway**：让 Claude 桌面版在第三方推理网关之间切换，并显示近期用量。
- **CLI / CPA / API 用量页**：可选的菜单栏页面，分别显示命令行工具额度、CPA 额度（支持快捷分组）和 API 密钥余额；另有对应的命令行查询（`claude-usage`、`cli-usage`、`cpa-usage`、`api-usage`）。
- **agy 多账号**：`agy-account` / `agy-auto`，用多个 Google 账号运行 Antigravity CLI（`agy`）。
- **通用设置**：通用设置窗口，可设置开机启动和菜单栏图标样式（默认循环箭头）。
- 独立的应用名和 Bundle ID（`Swivel Sync`、`com.uhovohu.swivel-sync`），可以和官方 Swivel 同时安装。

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

## 许可证

[MIT](LICENSE)。非官方工具，与 Anthropic 及它查询的其他服务商无关。
