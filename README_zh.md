<h1 align="center">
  <img src="https://github.com/MetaCubeX/mihomo/raw/Meta/Meta.png" alt="Clash" width="200">
  <br>
  ClashX Meta
  <br>
</h1>

基于 [Mihomo](https://wiki.metacubex.one/) 的 macOS 规则代理工具。

## 注意
- ClashX / ClashX Pro / ClashX Meta 只是一个代理工具，不提供任何代理服务器。如果服务器不可用，或遇到续费相关问题，请联系你的服务提供商。
- ClashX / ClashX Pro / ClashX Meta 目前没有官网。凡是声称是官方站点的，都是骗子。

## 功能

- Mihomo Core
- 支持 Tun 模式
- 休眠唤醒和网络切换恢复：网络稳定后检查本地内核、系统代理和 TUN 状态，仅修复缺失资源，尊重手动关闭及 SSID 暂停设置。默认开启，可在控制台的配置 → 内核配置 → 网络中关闭。

内置 Web 面板随 ClashX Meta 一起更新，不通过面板里的升级按钮更新。

## 安装

本分支最低支持 **macOS 13 Ventura**。当前构建无法在 macOS 11 Big Sur 或 macOS 12 Monterey 上运行。

可以从本仓库的[最新发布页](https://github.com/erliangv/ClashX.Meta/releases/latest)下载 macOS 应用。

### 应用无法打开时

先区分 macOS 安全提示、应用启动即退出、以及应用已打开但显示 **API Connect Error**。反馈时请提供提示原文、macOS 版本和构建号、Intel 或 Apple 芯片、应用版本和构建号、下载来源及压缩包 SHA-256。启动即退出时，如「控制台」有对应的应用崩溃报告，请附上；控制器连接失败时，请附相关日志并说明选的是本地还是远程控制器。分享前请删去密码、订阅地址、令牌及个人路径。

本分支目前的 ZIP 发布流程不会向 Apple 提交公证。Sparkle 更新签名和 Gatekeeper 校验不是一回事。如果 macOS 拦截安装包，请保留系统安全保护，并先向发布者核实来源。

## 构建

- 安装 GH
  ```
  brew install gh
  ```

- 下载依赖
  ```
  bash install_dependency.sh
  ```

- 编译并运行。

### 本地打包 DMG

在 macOS 上，可以把已构建的应用或 Xcode 归档打包成 DMG：

```sh
./scripts/package-dmg.sh "archive/ClashX.xcarchive"
# 也可以直接传入 .app 并指定输出：
./scripts/package-dmg.sh "/path/to/ClashX Meta.app" "ClashX Meta.dmg"
```

默认输出到当前目录下的 `ClashX Meta.dmg`，包含应用和「应用程序」快捷入口。
脚本不会覆盖已有文件，不会重新签名输入应用或对镜像签名、公证，也不改变 ZIP 发布和 Sparkle 更新流程。

## 配置

默认配置目录是 `$HOME/.config/clash.meta`

默认配置文件名是 `config.yaml`。你也可以使用自定义配置名，并在菜单的 `Config` 栏中切换配置。

更多细节请查看 [Mihomo wiki](https://wiki.metacubex.one/)。

### 本地规则

选中本地控制器并使用规则模式。在原生仪表盘的「规则」页点「添加规则」，或在「连接」页右键某条连接，使用预填的域名、IP 网段或进程名。域名后缀默认保留完整主机名，需要匹配更多子域时可手动缩短。保存后用新连接验证匹配结果。

点工具栏的「+」添加规则。在规则主列表中，取消行首勾选即可禁用，再次勾选可恢复。清空搜索后选中一行，点击右侧箭头调整顺序。勾选、移动和删除先在列表中预览，点「应用」统一重载一次，点「撤销」放弃本批修改。请在切换配置前应用修改。右键本地规则可编辑或删除。

新规则默认放在最前面。排序和订阅规则的禁用状态按配置名保存，全局本地规则的启停对所有配置生效。临时规则在重新启动应用后失效。缺少目标策略组时跳过对应的本地规则。

持久规则保存在本机应用偏好设置里，更新订阅时会重新合并到运行配置。导出订阅原文件不会包含这些规则。

## 进阶配置

### 修改 ClashX 端口

请修改 ClashX 生成的 `config.yaml`，不要修改你自己创建或下载的其他配置文件。自定义配置文件里的 `General` 相关设置会被忽略。修改后重新启动 ClashX 生效。

### 修改状态栏图标

把图标文件放到 `~/.config/clash.meta/menuImage.png`，然后重启 ClashX。

### 修改默认系统忽略列表

- 菜单 -> Config -> Setting -> Bypass proxy settings for these Hosts & Domains

### URL Schemes

如果同时安装了其他 Clash 客户端，请用 `clashmeta://` 指定 ClashX Meta。
旧的 `clash://` 和 `clashx://` 仍然支持，但 macOS 可能把它们交给其他应用。

- 使用 URL Scheme 导入远程配置

  ```
  clashmeta://install-config?url=http%3A%2F%2Fexample.com&name=example
  ```

- 使用 URL Scheme 重新加载当前配置

  ```
  clashmeta://update-config
  ```

- 直达原生仪表盘页面（不改变默认面板设置）：
  ```
  clashmeta://dashboard?tab=connections
  ```
  页面标识：`overview`、`proxies`、`rules`、`connections`、`config`、`logs`。

## FAQ

- Q: 如何获取外网 IP 的 shell 命令？  
  A: 点击 ClashX 菜单图标，然后按 `Option-Command-C`

- Q: 「允许局域网代理连接」会把这台 Mac 变成透明网关吗？
  A: 不会。它允许其他设备连接 ClashX Meta 正在监听的代理端口。请在设备的代理设置中填写 Mac 的局域网地址和对应的 HTTP 或 SOCKS 代理端口，不需要把 Mac 设为默认网关。此选项和 TUN 都不会开启 macOS 的 IP 转发。

## 关闭 ClashX 通知

1. 在系统设置中关闭 ClashX 的通知权限。
2. 在菜单栏 -> Config -> More Settings 中勾选减少通知。

注意：强烈不建议这么做，这可能导致 ClashX 的很多重要错误提醒无法显示。

## 全局快捷键
- 在菜单栏 -> Config -> More Config 中，自定义对应功能的快捷键。（需要 v1.2.6 之后的版本）
- 使用 AppleScript 设置，详情见 [全局快捷键](Shortcuts.md)
