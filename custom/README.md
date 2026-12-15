# MyDesk 构建定制层

`brand.toml` 定义应用名、macOS 组织名、Bundle ID 和文档入口。
`apply.py` 在构建前修改当前脚本所在的 checkout，覆盖共享 Rust 品牌默认值，以及 macOS、Windows、Linux 的应用标识、打包资源和桌面集成。
应用名派生出 `mydesk://` 和 macOS 偏好目录 `~/Library/Preferences/com.mydesk.mydesk/`。
配置文件名仍按显示名生成，例如 `MyDesk.toml` 和 `MyDesk2.toml`。
launchd 标签按 `<org>.<app_name>_server`、`<org>.<app_name>_service` 生成，保留应用名大小写。plist 的 `AssociatedBundleIdentifiers` 使用应用的 Bundle ID。
目前两个文档链接都指向 `docs_url`。应用名须以大写 ASCII 字母开头，其余字符可用 ASCII 字母、数字和连字符。

## 本地构建与 CI

在 macOS、Windows 或 Linux 的独立构建 checkout 中使用 Python 3.11 或更新版本。macOS 还需要系统的 `sips` 和 `iconutil`。

```sh
git submodule update --init --recursive
python3 custom/apply.py --brand custom/brand.toml --check
python3 custom/apply.py --brand custom/brand.toml --dry-run
python3 custom/apply.py --brand custom/brand.toml
python3 build.py --flutter
```

`--check` 列出锚点状态，`--dry-run` 输出 unified diff 和二进制文件变更摘要，两者都只在临时目录生成检查用的图标。
脚本在校验全部锚点后才写入 checkout。用相同配置重跑时，脚本跳过内容相同的文件。
需要更换品牌参数或源图标时，从干净的构建 checkout 重新应用。
重新生成占位 PNG 可运行 `swift custom/icons/make_placeholder.swift`，替换图案时也更新 `custom/icons/icon.svg`。
macOS 使用 `sips` 从同一张 PNG 生成各平台所需尺寸。脚本封装 Windows ICO，`iconutil` 将 macOS 图标集转换为 ICNS。如果系统拒绝编码，脚本直接封装这些 PNG，并用 `iconutil` 逐尺寸解包验证。
Windows 和 Linux 会报告跳过 ICNS 生成与校验，并用 Python 标准库生成 Windows ICO 和 Linux PNG。供三个平台共用的 `icon-1024.png` 请使用非交错的 1024 × 1024、每通道 8 位 RGB 或 RGBA PNG。

在 macOS CI 作业中，使用已初始化子模块的 checkout，把上述 apply 步骤放在 Cargo 和 Flutter 编译前。
签名、版本探测和打包步骤使用 `flutter/build/macos/Build/Products/Release/MyDesk.app`，
GUI 可执行文件为 `Contents/MacOS/MyDesk`，服务可执行文件为 `Contents/MacOS/service`。
上游 GitHub Actions 仍引用 `RustDesk.app`，使用此层的 CI 作业需要接入自己的 apply 步骤和对应产物路径。
Cargo 包名、原生可执行文件名 `rustdesk` 和 Flutter 链接的 `liblibrustdesk.dylib` 沿用现有构建约定。
`res/osx-dist.sh` 使用小写应用名生成 `mydesk-$VERSION.dmg`，版权信息使用 `windows_company`，默认取应用名。
`build.py --flutter` 产出应用包，DMG 由后续打包步骤生成。旧 Sciter 包仍使用 Cargo bundle 的上游图标资源。
CI 和本地构建脚本在 `build.py` 拷入 `service` 后，从内向外执行 ad-hoc 签名。
最后给应用包应用 `Release.entitlements`，校验整个包的签名，并核对签名中的 entitlements。

上游把 MyDesk 识别为定制客户端，跳过 RustDesk 官方自动更新。
macOS 更新使用小写应用名派生暂存路径、挂载路径、更新锁及失败标记。更新脚本、Rust 更新器和清理逻辑使用匹配的路径。
若分发带签名元数据的离线更新，客户端按自己的 Bundle ID 校验包标识。

## Windows

在 Windows 的独立构建 checkout 中运行上述 apply 命令。
`python3 build.py --flutter` 生成 `MyDesk.exe`，便携打包产物为 `mydesk-<version>-install.exe`。
使用 `--skip-portable-pack` 可保留 Flutter 构建目录供 MSI 打包使用。
Runner、原生资源及托盘的 ICO 从 `custom/icons/icon-1024.png` 生成。`windows_company` 默认使用 `app_name`，并写入版本资源和 MSI 制造商字段。

在 Windows 上按 `res/msi/README.md` 的步骤预处理并构建 WiX 项目。默认分发目录为仓库根目录下的 `mydesk/`，
也可用 `--dist-dir ../../flutter/build/windows/x64/runner/Release` 指向 x64 Flutter 产物。路径相对 `res/msi/`。
预处理程序使用 `app_name` 生成 WiX 产品名、服务名和协议注册，并用 UUIDv5 对 `urn:mydesk:msi:<小写应用名>` 计算 UpgradeCode。
同名构建共用此 UpgradeCode，改名会创建新的安装产品系列。现有 RustDesk MSI 需要单独维护或卸载。

EXE 安装器由运行时 `APP_NAME` 派生服务、安装目录、卸载注册表项和 `mydesk://` 协议。MyDesk 跳过只适用于上游安装包的 Inno Setup GUID 查找。
窗口类由 Win32 Runner 与 Rust 使用同一构建时常量，窗口标题优先由运行时提供。
打印机驱动名称和 RuntimeBroker 辅助进程协议沿用上游约定。与 RustDesk 并存时仍需验证辅助进程和驱动的生命周期。

## Linux

`app_name` 小写后作为可执行文件名、包名、systemd 单元名及 URL Scheme。
`linux_app_id` 默认使用 `<org>.<小写应用名>`，其中连字符转为下划线。MyDesk 的 GTK 应用 ID 为 `com.mydesk.mydesk`，
Rust URL 转发在独立的 `com.mydesk.mydesk.ipc` D-Bus 名称上运行。
原生安装继续使用 `mydesk.desktop` 和 `mydesk-link.desktop`，与 Rust 运行时查找的桌面文件名一致。

Debian、RPM 和 Arch 打包将程序及私有库分别放在相应的 `/usr/share/mydesk` 和 `/usr/lib/mydesk` 路径，
并使用 `/usr/bin/mydesk` 启动。构建脚本与 DRM 加载器共用 `/usr/lib/mydesk/libdrmtap.so.0` 约定。
打包模板保留 `res/rustdesk*.desktop`、`res/rustdesk.service` 等源文件名，安装时写入品牌化的 launcher、协议处理器和单元。
Linux 包使用定制 SVG 和 256 px PNG。Cargo bundle 的公共 PNG 仍供旧 macOS 打包使用。

Linux 包、服务配置和 Windows MSI 产品系列均使用新标识。改名不会自动迁移旧包、服务或配置。
Flutter、WiX、Debian、RPM 和 Arch 构建及安装验证应在各自平台进行。
上游发布工作流及 AppImage、Flatpak 等独立打包入口仍使用原有路径约定。

## MyDesk 桌面 UI

当 `ui = "mydesk"` 时，`patch_ui` 启用 MyDesk 首页、单标签时隐藏标签栏，并应用以下两处行为：

- `src/ui_interface.rs` 的 `set_peer_option` 在写入 `view_only` 时同步更新 `PeerConfig.view_only`。MyDesk 首页发起远控前写入观看模式或普通模式，会话登录从这个字段读取初始状态。已打开的远控会话仍由上游逻辑聚焦，当前模式由会话工具栏切换。
- `flutter/lib/main.dart` 导入 `ensureMyDeskMinSize`，并在恢复主窗口位置和尺寸后、显示窗口前调用。MyDesk 主窗口最小为 900 × 640，恢复的宽高按各自下限补足。仅被控的上游首页保留原有窗口尺寸逻辑。

「全部设备」在退出登录后显示登录入口，登录后恢复设备列表。头像弹层提供登录入口，或显示脱敏账号、个人中心、账号设备数、服务器设置和退出登录。
macOS 的右上工具栏和弹层使用玻璃样式，窗口按钮仍由系统绘制。Windows 和 Linux 的无边框主窗口在标题区显示应用图标和名称、最小化及关闭按钮。双击标题区可最大化或还原，窗口边缘仍可拖动缩放。应用设置从侧栏底部打开，打开额外标签时由上游标签栏提供窗口按钮。

## 服务器默认值

在 apply 步骤的环境中按需设置变量。示例格式中的域名和密钥均为占位值。

| 变量 | 写入位置和优先级 | 示例 |
| --- | --- | --- |
| `MYDESK_RENDEZVOUS_SERVER` | `RENDEZVOUS_SERVERS` 内置列表，保留客户端已有的优先级 | `rendezvous.example.invalid:21116` |
| `MYDESK_RELAY_SERVER` | `relay-server` 默认选项，优先使用客户端显式配置 | `relay.example.invalid:21117` |
| `MYDESK_API_SERVER` | API 最终回退，先使用显式 API 地址或由自定义 rendezvous 地址推导的 API 地址 | `https://api.example.invalid` |
| `MYDESK_RS_PUB_KEY` | `RS_PUB_KEY` 内置公钥，先使用客户端显式设置的公钥 | `FAKE_KEY_FOR_TEST` |

未设置的变量跳过，空字符串会报错。若同一 checkout 已经注入过值，取消变量后会保留该值。恢复默认值请从干净的 checkout 开始。
IPv6 地址使用方括号，例如 `[2001:db8::1]:21116`。
公钥及服务器默认值会进入构建产物，预览和日志会隐藏这些值。

## 上游合并与还原

合并上游后，先在独立 checkout 更新子模块并跑 `--check`。失败消息会标出文件和锚点。
对照新版源码检查配置读取、打包路径和 launchd 安装、卸载、更新流程，再修改 `custom/apply.py` 中对应的原文、匹配次数或资源指纹。
然后重新检查 diff 和两次 apply 的结果。发布前，在测试机验证签名、安装、重启、更新、卸载、权限提示和 URL Scheme。

以下命令会丢弃父仓库和子模块的 tracked 改动。请先保留个人修改，并在专用构建 checkout 中执行：

```sh
git checkout -- . && git submodule foreach git checkout -- .
```

若 `flutter/assets/icon.png` 是定制层从无到有生成的，另行删除这个 untracked 文件。若该文件原本就有内容，请先确认其来源。

## 其他平台 TODO

- Android 定制层仍为空，待接入应用名、application ID、资源、Intent Filter 和签名。
- iOS 定制层仍为空，待接入应用名、Bundle ID、资源、URL Scheme、entitlements 和签名。
