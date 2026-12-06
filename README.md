<p align="center">
  <img src="custom/icons/icon-1024.png" alt="CC远程" width="112"><br>
  <b>CC远程（CC-Remote）</b><br>
  开箱即用、可自建服务器的远程控制工具
</p>

<p align="center">
  <a href="#功能">功能</a> •
  <a href="#截图">截图</a> •
  <a href="#自建服务器">自建服务器</a> •
  <a href="#从源码构建">从源码构建</a> •
  <a href="#项目结构">项目结构</a> •
  <a href="#许可证与致谢">许可证与致谢</a>
</p>

> [!Caution]
> **合法使用声明：** 本软件仅用于远程办公、远程协助等合法用途。严禁在未经授权的情况下访问、控制他人设备或侵犯他人隐私。因滥用造成的任何后果由使用者自行承担。

CC远程是基于开源项目 [RustDesk](https://github.com/rustdesk/rustdesk) 的定制版远程控制客户端，支持 macOS 和 Windows。它在 RustDesk 的远程桌面内核上，重新设计了更贴近原生系统的界面，并加入了账号设备管理、远程开机、局域网直连等功能。连接数据可以全部走你自己的服务器。

## 功能

- **我的设备**：登录同一账号的电脑自动出现在列表里，在线状态一目了然；同账号设备之间连接无需验证码。
- **远程协助**：把设备 ID 和一次性（或固定）验证码发给对方即可连接，也可设置为仅本机点击确认。
- **远程控制与常用工具**：远程桌面、文件传输、观看模式、远程终端、端口映射；支持多显示器切换、剪贴板同步、声音传输。
- **远程开机**：通过局域网内另一台在线设备唤醒已关机的电脑，并提供「远程开机准备」检查和一键修复。
- **局域网直连**：同一网络内的设备直接连接、不经服务器，并通过身份指纹防止冒充；也支持输入 IP 地址直连。
- **连接时自动解锁**：为对方电脑保存锁屏密码后，连接时自动解锁进入桌面（密码只保存在本机）。
- **连接质量信息**：实时显示帧率、延迟、丢包、编解码方式、连接建立耗时和近 1 分钟的卡顿情况。
- **原生界面**：macOS 版主窗口、设置窗口、菜单和弹窗采用系统原生控件，正逐步完成原生化。
- **自动更新**：应用内检查更新；安装了后台服务时支持静默更新。

## 截图

<p align="center">
  <img src="docs/screenshots/devices.png" alt="全部设备" width="720"><br>
  <sub>全部设备</sub>
</p>

<p align="center">
  <img src="docs/screenshots/device.png" alt="设备页" width="720"><br>
  <sub>设备页：一键进入桌面，常用工具就在下方</sub>
</p>

<p align="center">
  <img src="docs/screenshots/assist.png" alt="远程协助" width="720"><br>
  <sub>远程协助：本设备 ID 与验证码、连接伙伴设备</sub>
</p>

<p align="center">
  <img src="docs/screenshots/settings.png" alt="设置" width="460">
  <img src="docs/screenshots/wake.png" alt="远程开机准备" width="360"><br>
  <sub>原生设置窗口 · 远程开机准备</sub>
</p>

> 截图中的设备名称、ID 和验证码均为示例数据。

## 自建服务器

CC远程使用与 RustDesk 兼容的 ID 服务器（hbbs）和中继服务器（hbbr）。在「设置 › 网络」中填写你的服务器地址即可；应用内的「部署自己的中继服务器」指南提供了 Docker 部署步骤。中继只在两台设备无法直连时转发画面。

## 从源码构建

CC远程不直接修改上游源码，而是在构建前由定制层 `custom/apply.py` 对上游文件打补丁，并加入 `custom/` 下的自有代码；Flutter 界面位于 `flutter/lib/mydesk/`。这样可以持续同步上游 RustDesk 的更新。

依赖：Rust、Flutter、Python 3.11+，以及 RustDesk 构建所需的 vcpkg 依赖（libvpx、libyuv、opus、aom），参见 [RustDesk 构建文档](https://rustdesk.com/docs/en/dev/build/)。

```sh
git clone --recurse-submodules https://github.com/RoaycL/CC-Remote.git
cd CC-Remote
python3 custom/apply.py --brand custom/brand.toml --check   # 检查补丁锚点
python3 custom/apply.py --brand custom/brand.toml           # 应用定制层
python3 build.py --flutter                                  # 构建应用
```

品牌参数（应用名、Bundle ID、安装包名等）在 `custom/brand.toml` 中配置。各平台打包、签名和静默更新的细节见 [custom/README.md](custom/README.md)。

## 项目结构

| 目录 | 说明 |
|---|---|
| `custom/` | 定制层：`apply.py` 补丁脚本、品牌配置、自有 Rust 模块、macOS 原生界面（`custom/macos/`） |
| `flutter/lib/mydesk/` | CC远程的 Flutter 界面 |
| `src/` | Rust 主程序（来自 RustDesk，由定制层打补丁） |
| `libs/` | 屏幕采集、输入模拟、剪贴板等基础库（来自 RustDesk） |
| `flutter/` | 上游 Flutter 工程 |

## 许可证与致谢

本项目基于 [RustDesk](https://github.com/rustdesk/rustdesk) 开发，遵循 [GNU AGPL-3.0](LICENCE) 许可证发布。感谢 RustDesk 团队和所有贡献者。

CC远程是独立的定制版本，与 RustDesk 官方没有隶属关系。
