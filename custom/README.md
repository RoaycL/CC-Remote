# CC-Remote 构建定制层

`brand.toml` 定义应用名、显示名、对外产物/公司名、macOS 组织名、Bundle ID、MSI UpgradeCode 种子和文档入口。
`apply.py` 在构建前修改当前脚本所在的 checkout，覆盖共享 Rust 品牌默认值，以及 macOS、Windows、Linux 的应用标识、打包资源和桌面集成。
应用名派生出主协议 `cc-remote://` 和 macOS 偏好目录 `~/Library/Preferences/com.mydesk.cc-remote/`。旧的 `mydesk://` 链接也可继续使用。
配置文件名按应用名生成，例如 `CC-Remote.toml` 和 `CC-Remote2.toml`。macOS Bundle ID 仍为 `com.mydesk.mydesk`。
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
签名、版本探测和打包步骤使用 `flutter/build/macos/Build/Products/Release/CC-Remote.app`，
GUI 可执行文件为 `Contents/MacOS/CC-Remote`，服务可执行文件为 `Contents/MacOS/service`。
上游 GitHub Actions 仍引用 `RustDesk.app`，使用此层的 CI 作业需要接入自己的 apply 步骤和对应产物路径。
Cargo 包名、原生可执行文件名 `rustdesk` 和 Flutter 链接的 `liblibrustdesk.dylib` 沿用现有构建约定。
`res/osx-dist.sh` 使用小写应用名生成 `cc-remote-$VERSION.dmg`，Flutter DMG 卷标使用 `<artifact_name> Installer`，版权信息使用 `windows_company`（默认取应用名）。
`build.py --flutter` 产出应用包，DMG 由后续打包步骤生成。旧 Sciter 包仍使用 Cargo bundle 的上游图标资源。
CI 和本地构建脚本在 `build.py` 拷入 `service` 后，从内向外执行 ad-hoc 签名。
最后给应用包应用 `Release.entitlements`，校验整个包的签名，并核对签名中的 entitlements。

上游把 CC-Remote 识别为定制客户端，跳过 RustDesk 官方自动更新。
macOS 更新使用小写应用名派生暂存路径、挂载路径、更新锁及失败标记。更新脚本、Rust 更新器和清理逻辑使用匹配的路径。
若分发带签名元数据的离线更新，客户端按自己的 Bundle ID 校验包标识。

### macOS 静默更新

安装支持静默更新的系统服务后，应用内更新和暂存应用的 `CC-Remote --update` 优先通过现有服务 IPC 安装。服务仅接受当前 macOS 控制台用户的请求，该用户可以是标准用户。多个 GUI 用户同时登录时会转入原有的管理员授权流程。

服务在 root 拥有的 0700 目录内校验副本。候选包必须通过严格签名校验，匹配已安装应用的 Bundle ID、指定签名要求、Team ID 和叶子证书，且签名证书须与正在运行的服务一致。版本按 `CFBundleShortVersionString+CFBundleVersion` 比较，必须高于已安装版本。ad-hoc 构建以及未增加版本号的本地构建仍使用管理员授权更新。

安装通过原子交换保留旧包，依次重启当前用户的 LaunchAgent 和系统 LaunchDaemon。两个进程的 IPC 均就绪后才删除旧包，安装失败时恢复旧包并重启服务。服务缺失、版本过旧或在交换前拒绝时，客户端使用原有的管理员授权流程。新版服务忙碌或已经开始事务时，客户端等待结果或报告失败，避免发起第二次安装。更新检查结果的 `silent` 字段表示当前可下载的版本可以尝试静默安装。

## Windows

在 Windows 的独立构建 checkout 中运行上述 apply 命令。
`python3 build.py --flutter` 生成 `CC-Remote.exe`，便携打包产物为 `cc-remote-<version>-install.exe`。
使用 `--skip-portable-pack` 可保留 Flutter 构建目录供 MSI 打包使用。
Runner、原生资源及托盘的 ICO 从 `custom/icons/icon-1024.png` 生成。`windows_company` 默认使用 `app_name`，并写入版本资源和 MSI 制造商字段；`artifact_name` 默认使用 `app_name`，并写入版本资源 `FileDescription` 与 CI 发布产物文件名。

在 Windows 上按 `res/msi/README.md` 的步骤预处理并构建 WiX 项目。默认分发目录为仓库根目录下的 `cc-remote/`，
也可用 `--dist-dir ../../flutter/build/windows/x64/runner/Release` 指向 x64 Flutter 产物。路径相对 `res/msi/`。
预处理程序使用 `app_name` 生成 WiX 产品名、服务名和协议注册，并用 UUIDv5 对 `urn:mydesk:msi:<msi_upgrade_code_seed>` 计算 UpgradeCode（`msi_upgrade_code_seed` 默认取小写 `app_name`，当前固定为 `mydesk`）。
同一 `msi_upgrade_code_seed` 共用此 UpgradeCode，改变种子会创建新的安装产品系列。现有 RustDesk MSI 需要单独维护或卸载。

EXE 安装器由运行时 `APP_NAME` 派生服务、安装目录、卸载注册表项和 `cc-remote://` 协议，并注册兼容协议 `mydesk://`。CC-Remote 跳过只适用于上游安装包的 Inno Setup GUID 查找。
窗口类由 Win32 Runner 与 Rust 使用同一构建时常量，窗口标题优先由运行时提供。
打印机驱动名称和 RuntimeBroker 辅助进程协议沿用上游约定。与 RustDesk 并存时仍需验证辅助进程和驱动的生命周期。

### Windows 静默更新

已安装新版 LocalSystem 服务的 x64 MSI 客户端可以从活动控制台会话发起静默更新。现有服务管道确认客户端会话和可执行文件路径，客户端检查管道归属 SYSTEM 及其 DACL。更新请求只包含版本和会话中断确认。服务自行从固定 GitHub Releases 地址获取 `latest.json` 并下载 MSI，校验 URL、文件大小和 SHA-256。暂存目录位于 Windows 系统配置文件目录中，只允许 SYSTEM 和管理员访问。服务检查暂存父路径并拒绝重解析点。

服务读取 Windows Installer 缓存及候选 MSI 的产品属性，核对 ProductName、UpgradeCode 和版本（含 CI 构建号）。若已安装 EXE 有 Authenticode 签名，候选 MSI 必须有同一证书的有效签名。未签名构建依赖 HTTPS 和发布仓库对清单及 MSI 的控制。SHA-256 校验能识别与清单不符的文件。拥有发布权限的一方可同时替换清单和 MSI。

服务串行处理安装请求，每分钟至多开始一次准备。在重新检查会话状态后，SYSTEM 子进程以 `/qn` 安装 MSI。它在原服务被 MSI 停止时继续执行，并在控制台用户会话中重新打开托盘和主窗口。安装沿用 MSI 登记的目录和快捷方式选项，包括 `setup.exe` 选定的自定义目录。MSI 退出码及恢复失败记录在系统配置文件目录下对应更新目录的 `result.log` 中。

检查结果的 `silent` 字段表示当前有可安装版本且支持静默更新的服务可连接。服务缺失、版本过旧、已停止或在安装前明确拒绝时，应用继续使用 UAC 授权的 MSI 流程。服务忙碌、会话未获中断确认或提交结果未知时，应用报告失败，避免重复启动安装。

## Linux

`app_name` 小写后作为可执行文件名、包名、systemd 单元名及 URL Scheme。
`linux_app_id` 默认使用 `<org>.<小写应用名>`，其中连字符转为下划线。CC-Remote 的 GTK 应用 ID 仍为 `com.mydesk.mydesk`，
Rust URL 转发在独立的 `com.mydesk.mydesk.ipc` D-Bus 名称上运行。
原生安装使用 `cc-remote.desktop` 和 `cc-remote-link.desktop`，与 Rust 运行时查找的桌面文件名一致。

Debian、RPM 和 Arch 打包将程序及私有库分别放在相应的 `/usr/share/cc-remote` 和 `/usr/lib/cc-remote` 路径，
并使用 `/usr/bin/cc-remote` 启动。构建脚本与 DRM 加载器共用 `/usr/lib/cc-remote/libdrmtap.so.0` 约定。
打包模板保留 `res/rustdesk*.desktop`、`res/rustdesk.service` 等源文件名，安装时写入品牌化的 launcher、协议处理器和单元。
Linux 包使用定制 SVG 和 256 px PNG。Cargo bundle 的公共 PNG 仍供旧 macOS 打包使用。

Flutter、WiX、Debian、RPM 和 Arch 构建及安装验证应在各自平台进行。
上游发布工作流及 AppImage、Flatpak 等独立打包入口仍使用原有路径约定。

## 从 MyDesk 升级

首次启动时，CC-Remote 从旧配置目录复制设备身份和可用的持久设置。已有的 CC-Remote 身份和旧目录中的文件都会保留。Wake 锁文件和临时状态由运行进程重新创建。可选文件或 Windows 文件访问权限迁移失败时记录警告，旧设备身份无法迁移时记录错误并中止启动。

Windows MSI 沿用 MyDesk 的 UpgradeCode，并清理旧服务、防火墙规则及全局启动文件夹中的托盘快捷方式。macOS 在安装 CC-Remote 系统服务时清理旧的 launchd 任务和匹配 Bundle ID 的旧应用。Debian 包替换旧的 `mydesk` 包并停用旧的 `mydesk.service`。

从旧版 MyDesk 跨名称升级时，请手动运行对应平台的 CC-Remote 安装包。旧版应用内更新器依赖旧应用路径。

## MyDesk 桌面 UI

当 `ui = "mydesk"` 时，`patch_ui` 启用 MyDesk 首页、单标签时隐藏标签栏，并应用以下两处行为：

- `src/ui_interface.rs` 的 `set_peer_option` 在写入 `view_only` 时同步更新 `PeerConfig.view_only`。MyDesk 首页发起远控前写入观看模式或普通模式，会话登录从这个字段读取初始状态。已打开的远控会话仍由上游逻辑聚焦，当前模式由会话工具栏切换。
- `flutter/lib/main.dart` 导入 `ensureMyDeskMinSize`，并在恢复主窗口位置和尺寸后、显示窗口前调用。MyDesk 主窗口固定为 920 × 680（与 UU 一致，不可拉伸）。仅被控的上游首页保留原有窗口尺寸逻辑。

## 服务器默认值

CC-Remote 通过构建环境注入 ID 地址、公钥和账号 API 地址。内置 ID 地址默认启用，显式自建 ID 地址优先。关闭默认 ID 地址或切换到公共 ID 服务器时，本机 relay 设置会保留。环境变量及本机构建方式见 [构建文档](CI.md)。

在服务器设置中可单独填写自建 hbbr 和可选密钥。登录后，客户端通过 HTTPS 每 20 秒检查账号的 relay 设置。清空地址或密钥也会同步。账号设置服务需支持 T51 的 `PATCH`、`ETag` 和 `If-Match`。切换 ID 服务器时，可继续使用同一账号的 relay。

使用已升级的内置 hbbs 时，两个已登录的 CC-Remote 设备可跨账号协商 relay。如果被控端通告的 relay 无需密钥且能从被控端拨通，优先使用它。两端配置同一 relay 时直接使用发起端的地址与密钥配对。其余情况下，发起端的 relay 需通过公共单播地址及端口检查。该 relay 只用于当前连接。被控端会收到发起端的 hbbr 密钥，可用它连接该 hbbr，直至所有者轮换密钥。会话数据使用双方设备之间的加密连接。

IPv6 地址可写为 `[2001:db8::1]:21116`。已在构建目录注入配置时，从干净的 checkout 切换构建环境。预览和日志隐藏构建注入的值。

## 上游合并与还原

合并上游后，先在独立 checkout 更新子模块并跑 `--check`。失败消息会标出文件和锚点。
对照新版源码检查配置读取、打包路径和 launchd 安装、卸载、更新流程，再修改 `custom/apply.py` 中对应的原文、匹配次数或资源指纹。
然后重新检查 diff 和两次 apply 的结果。发布前，在测试机验证签名、安装、重启、更新、卸载、权限提示和 URL Scheme。

以下命令会丢弃父仓库和子模块的 tracked 改动。请先保留个人修改，并在专用构建 checkout 中执行：

```sh
git checkout -- . && git submodule foreach git checkout -- .
```

若 `flutter/assets/icon.png` 是定制层从无到有生成的，另行删除这个 untracked 文件。若该文件原本就有内容，请先确认其来源。

## 桌面远控原生化 TODO

以《CC-Remote B 画廊原型》的桌面设计为目标，直接复用新 UI 分支中的 SwiftUI/AppKit 和 WinUI 3/Win32 组件。Windows、macOS 最终均可独立构建、安装和运行，不依赖 Flutter 或 Dart。迁移期间稳定版继续维护，新增业务逻辑放在 Rust，旧版作为独立回退版本。每个会话只允许一个输入和命令入口。

### 多套界面交接记录

- [x] A. [风格注册表](native_core/ui_style.rs) 统一稳定 ID、菜单命令和按平台能力回退。保留当前分支的 Gallery 默认值，旧配置或未知值不回写。风格只存本机 `md-ui-style`，颜色独立沿用 `theme` 的跟随系统、浅色、深色语义，不随账号同步。
- [x] B. 主窗口切换（代码接入，待双端实机验收）。设置选择与快捷菜单共用同一个状态源，复用原生列表和画廊。保持导航和会话，独立远控、终端、传输窗口暂不随主窗口重建。
  - 在 `codex/native-experience` 的原生主窗口菜单或设置 → 常规 → 界面风格中操作。设备列表、收藏和协助切换布局，其他页面逐步补齐。macOS 端口映射复用现有画廊页。旧引擎没有风格目录时不显示切换入口。
  - 已通过 4 项 [状态测试](../flutter/test/md_ui_style_test.dart)，覆盖异常目录、第三套风格、重复动作和写入失败重试。已检查应用定制后的 Dart 源码和 Swift 语法。下一步用匹配该分支的桥接产物构建，实测会话连续性和输入框草稿。
- [x] C1. 桌面颜色接入。macOS 复用 MdAppearance 和动态色，Windows 经典主窗口采用 [独立色板](windows/md_winui/md_classic_palette.h)，画廊端口映射标题栏跟随系统。在隔离副本检查了项目 XML、34 个颜色字段和定制脚本。未完成逐页实机对照。
- [x] C2. 自动化回归。运行 `flutter test test/md_ui_style_test.dart`，并在启用 native_core 的 Rust 测试环境运行 `top_bar::tests` 和 `ui_style::tests`。覆盖三种语言、当前菜单拒绝重复选择、切换后重启恢复。本次隔离测试使用独立的账号桩验证菜单投影，不覆盖真实账号。浅 → 深 → 浅抽查了 macOS 动态色和 Windows 主文字与背景色值。
- [ ] C3. 实机回归。逐页验证两种风格 × 三种颜色模式、运行中切换系统外观、锁定及弹窗、重启恢复和旧版本回退。已打开的远控窗口须保持会话及渲染目标。
- [ ] 窗口尺寸建议（待确认）。主窗口可调整、设最小尺寸、记住上次尺寸。换屏后限制在可见工作区，切换风格时保留窗口外框，按可用宽度重排画廊列数。远控窗口独立管理缩放。
- [ ] D. 补齐两套独立页面，按功能拆分共享组件和风格专用视图。每增加风格需分配新 ID 和命令，接通两端渲染器再注册，缺页复用共享页面。
- [ ] E. Android 和 iOS。先把注册表从当前仅桌面编译的 native_core 接到共享 Rust 库，按各端实际支持的布局传入 resolve。Android 接系统夜间模式，iOS 接系统外观，分别验证旋转、分屏、安全区、触控、软键盘和前后台恢复。手机按窄屏导航、平板按可用宽度布局。桌面删除依赖前保留其他平台仍需的桥接代码。

每阶段更新此处并独立提交。下方纯原生里程碑仍需单独验收，混合版的切换成功不能证明已移除 Flutter。

### 1. 原生启动与设备列表

- [ ] 对齐 mydesk 最新修复，盘点原型 01–55 在两端的实现、Dart 调用和缺失状态。逐项记录 Windows 和 macOS 的验收结果。
- [ ] 在 [Native Core](native_core/mod.rs) 统一账号、设备、在线状态和会话接口。定义命令、事件、错误、会话标识、线程切换与资源释放规则，验证取消订阅后不会回调已关闭窗口。
- [ ] 两端建立独立应用入口和窗口生命周期，复用原生登录、设备列表和连接验证。验收时不启动 Flutter Engine，验证冷启动、登录恢复、设备上下线及从列表发起连接。

### 2. 首个端到端里程碑：纯原生远控

- [ ] 复用 Rust 认证、传输、编解码和被控端输入。原生窗口直接订阅会话事件，覆盖验证码、连接进度、失败取消、重连和断开。
- [ ] 从 Dart 提取坐标映射、默认自适应与 1:1 缩放、屏幕切换、按键和鼠标状态到 Rust。用同一批输入对比新旧结果，覆盖混合 DPI、副屏负坐标、黑边和窗口缩放。
- [ ] Windows 用 Win32、macOS 用 AppKit 接入输入。验证单击、双击、拖动、滚轮、触控板、快捷键、失焦释放及多标签切换。回归 Windows 标题栏松键停止拖动，以及被控 Mac 的 Duet 点击和隐私模式。
- [ ] 用 Direct3D 11 和 Metal 接收解码帧，替换 Flutter Texture。对照稳定版记录首帧时间、帧率、延迟及资源占用，验证软硬解切换、全屏、多显示器和窗口重建。
- [ ] 两端互为主控和被控，在不加载 Flutter 和 Dart 的情况下完成设备列表 → 连接 → 首帧 → 键鼠控制 → 断开 → 返回主页 → 再次连接，确认窗口和会话资源均释放。

#### 工具栏和控制中心（08–12、32–41）

正常启用原生标题栏时，Windows 的 WinUI 3 和 macOS 的 AppKit 已负责顶部按钮、标签页及控制中心菜单的显示。以下项目按实际界面和调用路径验收。

- [ ] 将菜单项生成、权限判断、勾选状态、快捷键和操作分发从 Dart 迁到共享接口。保留两端的原生菜单，验证打开菜单期间切换会话不会把命令发给其他设备。
- [ ] 将 macOS 全屏悬浮球、拖动吸附、显隐快捷键迁到 AppKit。弹出的菜单可复用已有原生菜单。
- [ ] 补齐 macOS 控制中心和全屏悬浮球的自定义码率及帧率编辑。Windows 已有原生表单，需验证原生面板不可用时的行为。
- [ ] 按设备能力验证请求提权、切换控制方向等二级弹窗，迁移仍由 Flutter 绘制的表单和确认框。
- [ ] 逐项验证网络详情、自定义画质、锁屏和重启确认的原生路径。原生组件不可用时，独立窗口需要能提示或恢复，不能依赖 Flutter 对话框。

代码入口包括 [远控窗口适配](../flutter/lib/mydesk/native/md_remote_chrome.dart)、[控制中心菜单](../flutter/lib/mydesk/remote/control_center_menu.dart)、[原生面板适配](../flutter/lib/mydesk/native/md_remote_panels.dart)、[Windows 标题栏](windows/md_winui/md_remote_chrome.cpp) 和 [macOS 标题栏](macos/MdRemoteChrome.swift)。

### 3. 按原型补齐桌面功能

- [ ] 01–07、22–31：补齐设备菜单、开机、协助、收藏、注册、授权、被控状态、安全锁定和身份异常。
- [ ] 13–16：文件传输、终端和端口映射。验证目录拖放、取消和多会话目标隔离。
- [ ] 17–21：常规、安全、键盘、网络和账号设置。验证配置兼容、权限提示、重启后持久化。
- [ ] 08–12、32–41：完成上方工具栏清单，验证观看模式、锁屏、暂停、断线、拖放、托盘唤起和退出确认。
- [ ] 42–55：安装、升级、授权、失败恢复、中继提示及会话内外通知。验证旧版升级后只打开一个主窗口，退出后其他设备及时显示离线。
- [ ] 两端对照原型检查浅色和深色、缩放、长文本及键盘操作。先发布预览包，验证保留配置回退到稳定版。

### 4. 移除桌面 Flutter 和 Dart 依赖

- [ ] 清理桌面 Dart 调度、MethodChannel、Flutter Rust Bridge、Texture、窗口插件及兼容入口。同步更新上方代码链接，保留其他平台仍使用的共享文件。
- [ ] 改造两端 CI、签名、打包和更新流程。在未安装 Flutter/Dart SDK 的干净环境构建，检查安装包和运行进程无对应运行时或资源。
- [ ] 两端分别验证全新安装、覆盖升级、启动、完整远控、退出和卸载，记录构建版本及回归结果后再切换正式发布流程。

## 其他平台 TODO

- Android 定制层仍为空，待接入应用名、application ID、资源、Intent Filter 和签名。
- iOS 定制层仍为空，待接入应用名、Bundle ID、资源、URL Scheme、entitlements 和签名。
