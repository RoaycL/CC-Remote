# NC0 · Rust state for the macOS main window

Move the CC远程 main-window state and its action handlers from Dart to Rust one surface at a time. Keep the existing AppKit, SwiftUI and WinUI renderers and their payloads. On macOS and Windows, the controller opts in at launch with the local option `md-native-core=Y`. With the option unset or off, the existing Dart producer and its native and Flutter fallbacks run as before. Session windows still start their own Flutter engines, including sessions with native chrome. Linux keeps Flutter.

## Integration status

Independent startup uses the native main window on macOS and Windows.
The main Flutter engine retains the session dispatcher and can mount
the full legacy home on demand. In legacy home the flag selects Rust producers
within the shell. An unset flag or `N` keeps the Dart producers, including on
Windows. WinUI startup recovery and SDK resource staging apply independently
of the flag.

| Milestone | Integrated scope |
| --- | --- |
| 1–2 | Both hosts consume the Assist and Devices sidebar sections, All Devices and Favorites. Flutter owns navigation, dialogs, connection launches and the Device Detail presentation. |
| 3 | Both hosts consume the account header and tool projection. They share the Dart bridge for the Rust auth, registration, profile, address book, directory and device service workers. Dart still renders most account and Device Detail rows and handles platform dialogs. |
| 4 | Both hosts consume Assist and incoming-session projections. The service reload notice and native lock cover are macOS-specific. Windows uses the Flutter lock cover. |
| 5 | Rust produces General, Keyboard, Security and Network form groups for the native Settings windows on both hosts. Existing Dart handlers still own language, setup, prompts and server-config orchestration. Flutter Settings remains available. |
| 6a | Rust projects the top bar and validates the global, account and peer menus on both hosts. Dart still executes the corresponding effects and supplies the complete fallback. |
| 6b | Rust runs the opted-in update lifecycle. AppKit and WinUI present updates and About using the existing native sheet channels, with Flutter presentation available if the native shell declines. |
| 6c (partial) | Both hosts start the Rust UI status task before attachment. Rust validates the Device Detail clipboard action and persists All Devices preferences. Standalone refresh, Profile, login, Settings, update and About use the existing models and platform presenters. |
| 6d | Both hosts start signed-in, signed-out, locked and incoming-only profiles without mounting Flutter home. The standalone window covers Assist, the Devices sidebar, All Devices, Favorites and Device Detail. The session dispatcher survives the handoff to the full home. |

Live desktop acceptance remains open. Session windows continue to use their
existing Flutter engines.

## Dart fallback baseline

- In a MyDesk overlay build, `patch_macos_native` appends the Swift sources to Runner's `MainFlutterWindow.swift` and wraps the main `FlutterViewController`. `MdNative.register` installs `mydesk/native` on each engine's messenger. Edit `custom/macos/` and the tracked MyDesk Dart files. Change upstream integration through `custom/apply.py`. [MainFlutterWindow.swift:58](../../flutter/macos/Runner/MainFlutterWindow.swift#L58) · [apply.py:5340](../../custom/apply.py#L5340) · [apply.py:5369](../../custom/apply.py#L5369) · [apply.py:5418](../../custom/apply.py#L5418) · [apply.py:12467](../../custom/apply.py#L12467)
- `MdHomeShell._report` passes a map to `MdShell.update`, which JSON-encodes for deduplication and sends the map over `shellUpdate`. Swift applies it and emits `shellEvent {type,id?,value?}`. Dart supplies `blocked` and `dim` from the route observer and asks Swift to hide Flutter with `hideFlutter`. Swift owns actual visibility, focus, click-through and `shellInsets {left,top,width,height}` for Flutter modals. A rejected shell or `shellFailed` can move the whole UI to Flutter. [home_shell.dart:209](../../flutter/lib/mydesk/home_shell.dart#L209) · [home_shell.dart:243](../../flutter/lib/mydesk/home_shell.dart#L243) · [md_shell.dart:154](../../flutter/lib/mydesk/native/md_shell.dart#L154) · [md_native.swift:140](../../custom/macos/md_native.swift#L140) · [md_shell.swift:309](../../custom/macos/md_shell.swift#L309) · [md_shell.swift:351](../../custom/macos/md_shell.swift#L351) · [md_shell.swift:600](../../custom/macos/md_shell.swift#L600)
- The wrapper requires macOS 11+ and uses `MdBridge` to read local `md-native-shell`. A value of `N` or a bridge error leaves Flutter unwrapped. The SwiftUI sidebar and four SwiftUI pages also check `MdBridge.isAvailable` and the macOS `UserDefaults` preference `md-swiftui`, enabled by default. AppKit implements all five pages plus the two covers. All Devices and Favorites alone track peers in the SwiftUI bridge store. It reads recent/favorite snapshots, subscribes to peer-file and rendezvous events, queries visible IDs in batches, and requests `page/reloadLocal` so Dart reloads recent/favorite models. That is a hybrid renderer, with Dart still supplying rows and resolving actions. [md_native.dart:85](../../flutter/lib/mydesk/native/md_native.dart#L85) · [md_native.swift:64](../../custom/macos/md_native.swift#L64) · [md_shell.swift:244](../../custom/macos/md_shell.swift#L244) · [md_shell.swift:139](../../custom/macos/md_shell.swift#L139) · [md_shell.swift:536](../../custom/macos/md_shell.swift#L536) · [MdSwiftPages.swift:5](../../custom/macos/MdSwiftPages.swift#L5) · [MdSwiftDevices.swift:94](../../custom/macos/MdSwiftDevices.swift#L94) · [MdSwiftDevices.swift:195](../../custom/macos/MdSwiftDevices.swift#L195) · [home_shell.dart:527](../../flutter/lib/mydesk/home_shell.dart#L527)
- `MdBridge.swift` resolves `md_bridge_version/call/free/set_callback` from the loaded Rust dylib. Swift copies callback JSON while it is borrowed and delivers the event on the main queue. The existing bridge already has peer reads, an online query worker and a cached account snapshot with a live paginated `/api/peers` reader. Dart's `bind.*` uses Flutter Rust Bridge through `src/flutter_ffi.rs`. [MdBridge.swift:248](../../custom/macos/MdBridge.swift#L248) · [MdBridge.swift:570](../../custom/macos/MdBridge.swift#L570) · [md_swift_bridge.rs:819](../../custom/md_swift_bridge.rs#L819) · [md_bridge_account.rs:372](../../custom/md_bridge_account.rs#L372) · [md_bridge_account.rs:390](../../custom/md_bridge_account.rs#L390) · [apply.py:10414](../../custom/apply.py#L10414) · [flutter_ffi.rs:1241](../../src/flutter_ffi.rs#L1241)

## Inventory

### Shell, pages and covers

Active macOS reports carry `on,blocked,dim,hideFlutter` plus `windowTitle?,sections?,bar?,tools?,banner?,notice?,page?,full?`. A normal report includes the sidebar and bar. Turning the shell off sends `{on:false}`. A cover report supplies `full`, with lock taking precedence over incoming. AppKit draws the lock as the full shell page and incoming as a separate animated overlay, above Flutter except while a Flutter modal blocks it. Images use `shellImage {key,name,bytes}` and the views use image keys. In the entries below, `page/…` means `type=page` with the following event ID. Dart bridge calls are written without the `bind.` prefix. [home_shell.dart:243](../../flutter/lib/mydesk/home_shell.dart#L243) · [md_shell.dart:189](../../flutter/lib/mydesk/native/md_shell.dart#L189) · [md_shell.dart:234](../../flutter/lib/mydesk/native/md_shell.dart#L234) · [md_shell.swift:351](../../custom/macos/md_shell.swift#L351) · [md_shell.swift:456](../../custom/macos/md_shell.swift#L456)

- **Sidebar.** `sections[].{id,title,symbol,fallback?,open,items}` with items `{id,kind,label,selected,symbol?,fallback?,online?,dim?,badge?,badgeTooltip?}`. `toggle/devices,assist` and `nav/all,assist,favorites,device:<id>`. Dart owns open state and navigation. `MdDevices` merges signed-in current AB, favorites, recent, then signed-in account peers by ID. Sidebar omits self and lists up to eight peers, stably partitioned by `p.online`, with `MdRemoteSessions` badges. Startup/refresh calls `mainLoadRecentPeers/mainLoadFavPeers/mainLoadLanPeers`. The merged list and its periodic `queryOnlines` exclude a separate LAN-discovery list. [home_shell.dart:368](../../flutter/lib/mydesk/home_shell.dart#L368) · [home_shell.dart:494](../../flutter/lib/mydesk/home_shell.dart#L494) · [devices.dart:51](../../flutter/lib/mydesk/devices.dart#L51) · [devices.dart:263](../../flutter/lib/mydesk/devices.dart#L263) · [MdSwiftShell.swift:28](../../custom/macos/MdSwiftShell.swift#L28) · [md_shell.swift:681](../../custom/macos/md_shell.swift#L681)
- **Window title, top bar and menus.** `windowTitle`, `bar.{title,status?,statusText?,dim?,peerMenu?,peerMenuTooltip?}` and `tools[].{id,symbol,tooltip,badge?,menu?}`. `tool/refresh,login,account,menu` uses numeric menu IDs when applicable. Account has profile/sign-out (`1/2`). The ≡ menu has Settings (opens General), Server Settings (opens Network), lock when available, update and About (`1–5`). `peerMenu` returns a positional index into Dart's refresh/rename/info/OS password/favorite/copy ID/delete menu. `isDisableAccount` gates the account tool. Dart supplies account labels/update badge, guards non-refresh top-bar tools against remote configuration, and dispatches peer actions through `MdDeviceActions`. Swift shows menus and returns the selected ID. [home_shell.dart:318](../../flutter/lib/mydesk/home_shell.dart#L318) · [home_shell.dart:426](../../flutter/lib/mydesk/home_shell.dart#L426) · [home_shell.dart:518](../../flutter/lib/mydesk/home_shell.dart#L518) · [home_shell.dart:549](../../flutter/lib/mydesk/home_shell.dart#L549) · [top_bar.dart:140](../../flutter/lib/mydesk/widgets/top_bar.dart#L140) · [server_settings_page.dart:86](../../flutter/lib/mydesk/pages/server_settings_page.dart#L86) · [md_shell.swift:1129](../../custom/macos/md_shell.swift#L1129)
- **Incoming banner and service reload notice.** `banner.{title,subtitle,tooltip}` emits `banner` to expand. `MdIncomingState` polls `mainGetConnectStatus` every 2 s and uses `video_conn_count` if a detailed `mydesk_incoming` snapshot is unavailable. Status also supplies self presence. `notice.{title,body,reload,later,busy}` emits `notice/reload,later`. `MdServiceReload` checks every 15 s, dismisses for the run and toasts the outcome. It uses direct Dart FFI `md_service_needs_reload/md_reload_services`, with reload in an isolate for the potentially interactive service operation. [home_shell.dart:290](../../flutter/lib/mydesk/home_shell.dart#L290) · [home_shell.dart:513](../../flutter/lib/mydesk/home_shell.dart#L513) · [incoming_banner.dart:78](../../flutter/lib/mydesk/widgets/incoming_banner.dart#L78) · [incoming_banner.dart:117](../../flutter/lib/mydesk/widgets/incoming_banner.dart#L117) · [service_reload_notice.dart:27](../../flutter/lib/mydesk/widgets/service_reload_notice.dart#L27) · [service_recovery_io.dart:5](../../flutter/lib/mydesk/service_recovery_io.dart#L5) · [macos_service_recovery.rs:463](../../custom/macos_service_recovery.rs#L463)
- **All Devices · 全部设备.** `{kind=allDevices,swiftUI?,tip?,empty,groups}`. `swiftUI` carries connect/online/offline labels. `tip` has `title,body,close` and `empty` has `title,hint`. Groups have `id,label,count,open,rows`, with rows `id,name,symbol,self,online,tag?,canConnect,useLocalName?,menu?,tooltip`. `page/tip,group,open,info,connect` plus SwiftUI `page/menu` with `[peerId,action]` and `page/reloadLocal`. Dart inserts or moves self first, buckets computers and phones/tablets, builds menu labels and persists tip/group state via `mainGetLocalOption/mainSetLocalOption`. Legacy `online:true` is display data and `canConnect` is a separate eligibility field. SwiftUI can substitute Rust's local names for signed-out, non-self rows. Its Connect button requires both `canConnect` and the bridge-resolved online state. Dart also rechecks `p.online`. SwiftUI right-click adds file transfer where visible. [all_devices_page.dart:21](../../flutter/lib/mydesk/pages/all_devices_page.dart#L21) · [all_devices_page.dart:38](../../flutter/lib/mydesk/pages/all_devices_page.dart#L38) · [all_devices_page.dart:101](../../flutter/lib/mydesk/pages/all_devices_page.dart#L101) · [device_groups.dart:56](../../flutter/lib/mydesk/devices/device_groups.dart#L56) · [MdSwiftDevices.swift:277](../../custom/macos/MdSwiftDevices.swift#L277)
- **Favorites · 收藏设备.** `{kind=favorites,add,connect,menu,rows:[{id,name,symbol}],empty,swiftUI?}`. `page/add,open,connect,menu` with `{peer,choice}` for menu rename/remove, plus SwiftUI `page/reloadLocal`. `mainGetFav/mainStoreFav/mainLoadFavPeers` update membership. `mainGetPeerOptionSync/mainSetPeerOptionSync` read/store/clear `mydesk-fav-code`, and renames use the alias path. SwiftUI reorders Dart's rows against Rust's favorite IDs and resolves presence from its store. [favorites_page.dart:21](../../flutter/lib/mydesk/pages/favorites_page.dart#L21) · [favorites_page.dart:47](../../flutter/lib/mydesk/pages/favorites_page.dart#L47) · [favorites_page.dart:69](../../flutter/lib/mydesk/pages/favorites_page.dart#L69) · [devices.dart:305](../../flutter/lib/mydesk/devices.dart#L305) · [MdSwiftPages.swift:94](../../custom/macos/MdSwiftPages.swift#L94)
- **Assist · 开始协助.** `{kind=assist,setup,device,partner}`. Setup rows have `symbol,title,body,action`. Device has `title,allow,service,idLabel,id,methodLabel,method,methods,temp,code,show,hide,codeSettings,codeMenu,share,change,copyId,caption`. Partner has `title,subtitle,label,placeholder,connect`. `page/setup(index),connect(peerId),service(bool),method(index),codeMenu(0),share,change,copyId`. Swift owns code reveal and partner text. Dart owns account-gated setup, entry/focus and permission polling, temporary code refresh (`mainUpdateTemporaryPassword`), service toggle/confirmation via `ServerModel`, code settings and copy/share. The setup cards check/prompt via `mainIsCanScreenRecording/mainIsProcessTrusted/mainIsCanInputMonitoring/mainIsInstalledDaemon` and can open macOS System Settings. [assist_page.dart:54](../../flutter/lib/mydesk/pages/assist_page.dart#L54) · [assist_page.dart:122](../../flutter/lib/mydesk/pages/assist_page.dart#L122) · [setup_cards.dart:59](../../flutter/lib/mydesk/widgets/setup_cards.dart#L59) · [setup_cards.dart:109](../../flutter/lib/mydesk/widgets/setup_cards.dart#L109) · [setup_cards.dart:134](../../flutter/lib/mydesk/widgets/setup_cards.dart#L134) · [server_model.dart:442](../../flutter/lib/models/server_model.dart#L442) · [md_shell.swift:2844](../../custom/macos/md_shell.swift#L2844)
- **Device detail.** `{kind=device,id,hero,tools,more,moreMenu,sessions?,swiftUI?}`. Hero has `platform,wallpaper?,online,self,connected,canWake,waking,caption,captionError,enter,connectedText,showWindow,selfText,powerTip`. Tools have `id,symbol,label,enabled`. Sessions have `title,headline,all,allBusy,elapsed,groups` with group `label,rows` and row `id,name,symbol,me?,type,since,busy,disconnect`. `page/enter,showWindow,wake,tool,more,moreMenu,disconnect,disconnectAll`. Menus use tool indices and `1000` for order editing. Dart owns capability/visibility, pinned order (local option), tool launch including `mainCreateShortcut`, wallpaper image cache/upload, Wake-on-LAN and power orchestration, session HTTP watch/disconnect and the 12 s pending indicator after a successful disconnect request. Native session rows format elapsed time from `since`. The current bridge uses `mainGetCommon/mainGetCommonSync` hooks for `md-wake:*` and `md-wallpaper:local`. [device_page_native.dart:70](../../flutter/lib/mydesk/pages/device_page_native.dart#L70) · [device_page_native.dart:137](../../flutter/lib/mydesk/pages/device_page_native.dart#L137) · [device_page_native.dart:167](../../flutter/lib/mydesk/pages/device_page_native.dart#L167) · [device_page_native.dart:215](../../flutter/lib/mydesk/pages/device_page_native.dart#L215) · [device_actions.dart:361](../../flutter/lib/mydesk/devices/device_actions.dart#L361) · [device_actions.dart:536](../../flutter/lib/mydesk/devices/device_actions.dart#L536) · [remote_sessions.dart:169](../../flutter/lib/mydesk/remote_sessions/remote_sessions.dart#L169) · [wallpaper_service.dart:320](../../flutter/lib/mydesk/wallpaper/wallpaper_service.dart#L320) · [wake_model.dart:1032](../../flutter/lib/mydesk/wake/wake_model.dart#L1032) · [power_model.dart:68](../../flutter/lib/mydesk/power/power_model.dart#L68)
- **Account · 我的.** `{kind=account,avatar?,initial,busy,avatarTip,avatarChange,avatarMenu?,name,nameTip,handle,retry?,signOut,sections,swiftUI?}`. Sections have `title,trailing?,empty?,rows`. Security row has `id,symbol,label,value` and device rows have `symbol,label,tag?,detail,online,status`. `page/avatar(0 pick, 1 remove),nickname,signOut,retry,row(password)`. Dart owns account-page entry/refresh, email lookup from `/api/user/info`, grouping by presence, avatar and nickname changes, and the account-center link. `UserModel` and `MdProfile` use local auth/profile options and `mainGetApiServer/mainGetMyId/mainGetUuid`. [account_page.dart:32](../../flutter/lib/mydesk/pages/account_page.dart#L32) · [account_page.dart:62](../../flutter/lib/mydesk/pages/account_page.dart#L62) · [account_page.dart:132](../../flutter/lib/mydesk/pages/account_page.dart#L132) · [account.dart:38](../../flutter/lib/mydesk/account.dart#L38) · [profile.dart:47](../../flutter/lib/mydesk/account/profile.dart#L47)
- **Client lock.** `full.{kind=lock,symbol,title,desc,unlock,busy,error?}` and `page/unlock`. `MdAppLock` uses `mainGetLocalOption/mainSetLocalOption` for `mydesk-app-locked`, `mainGetUnlockPin` for PIN and `callMainCheckSuperUserPermission` for OS authorization when there is no PIN. The lock cover's native PIN form is parented to the main window. The lock handler itself uses PIN or system authorization. Settings and session password actions have their own Touch ID branches. [lock_native.dart:26](../../flutter/lib/mydesk/security/lock_native.dart#L26) · [app_lock.dart:39](../../flutter/lib/mydesk/security/app_lock.dart#L39) · [app_lock.dart:78](../../flutter/lib/mydesk/security/app_lock.dart#L78) · [settings_model.dart:690](../../flutter/lib/mydesk/settings/settings_model.dart#L690) · [auto_unlock_ui.dart:328](../../flutter/lib/mydesk/remote/auto_unlock_ui.dart#L328)
- **Expanded incoming sessions.** `full.{kind=incoming,title,subtitle,collapse,disconnectAll?,busy,heading,notice?,sessions}` with rows `id,symbol,title,kind,duration,disconnect?,trailing?`. Count-only mode uses row `-1`, with no disconnect controls. A 1 s `shellIncomingTimers {title,durations}` update carries localized per-ID durations. `page/collapse,disconnectAll,disconnect(connId)`. Dart tracks starts, 6 s pending/error, remote-config permission and server instance changes. `mainSetCommon('mydesk-disconnect-incoming')` sends an IPC request with server instance and optional connection ID. Keep this peer-role state distinct from the account HTTP sessions on a device detail page. [incoming_banner.dart:150](../../flutter/lib/mydesk/widgets/incoming_banner.dart#L150) · [incoming_banner.dart:211](../../flutter/lib/mydesk/widgets/incoming_banner.dart#L211) · [incoming_banner.dart:782](../../flutter/lib/mydesk/widgets/incoming_banner.dart#L782) · [incoming_banner.dart:797](../../flutter/lib/mydesk/widgets/incoming_banner.dart#L797) · [incoming_banner.dart:839](../../flutter/lib/mydesk/widgets/incoming_banner.dart#L839) · [apply.py:3206](../../custom/apply.py#L3206) · [md_shell.swift:480](../../custom/macos/md_shell.swift#L480)

### Native Settings window

On macOS both menu entry points call `showMdSettings` with the desired tab.
`MdNativeSettings` sends `settingsShow/settingsUpdate` to the singleton
`MdSettingsWindow`. State is `{title,tab,tabs:[{id,label,symbol}],lock?:{text,button},groups}`.
Groups carry `header?,footer?,action?:{id,label},locked?,rows`, and rows
use `t=toggle` (`id,title,desc?,value`), `select` (`id,title,desc?,options,index`),
`button` (`title,desc?,muted?,allowWhileLocked?,buttons`), `field`
(`id,label,placeholder,value,rev,secure?`) or `keys` (`title,keys,empty,buttons`).
Buttons use `id,label,enabled,primary?`. `settingsEvent {id,value?}` carries
`_tab` with tab ID, `_closed`, `_unlock` or a row/group action. Toggles send a
bool, selects an index and form buttons the current `fields` map. `rev`
controls when Swift replaces the draft field value. Dart handles remote-config
checks, writes and relock on close. Some settings actions front the main
window before presenting. Only sheets that set `parent:'settings'` explicitly
request attachment to Settings. [home.dart:275](../../flutter/lib/mydesk/home.dart#L275) · [relay_guide.dart:42](../../flutter/lib/mydesk/widgets/relay_guide.dart#L42) · [settings_page.dart:46](../../flutter/lib/mydesk/settings/settings_page.dart#L46) · [settings_native.dart:35](../../flutter/lib/mydesk/settings/settings_native.dart#L35) · [settings_native.dart:167](../../flutter/lib/mydesk/settings/settings_native.dart#L167) · [settings_native.dart:218](../../flutter/lib/mydesk/settings/settings_native.dart#L218) · [md_shell.swift:4133](../../custom/macos/md_shell.swift#L4133) · [md_shell.swift:4316](../../custom/macos/md_shell.swift#L4316)

| Tab | State and action IDs | Existing storage, calls and Dart logic |
| --- | --- | --- |
| General `general` | Toggles `service,awakeIn,awakeOut,dragOverlay,wallpaper,wakeAgent`. Selects `closeWindow,idlePause,lang`. Buttons `install,wakeSetup`. | `mainIsInstalled/mainIsInstalledDaemon` for the service flow. Options through `mainGetOptionSync/mainSetOption` and `mainGetLocalOption/mainSetLocalOption`. `mainGetLangs/mainChangeLanguage` and Flutter locale/cache reload. Wake agent adds account-scoped preference, HTTP scheduling/backoff and Rust `md-wake:*` calls. [settings_native.dart:290](../../flutter/lib/mydesk/settings/settings_native.dart#L290) · [settings_model.dart:377](../../flutter/lib/mydesk/settings/settings_model.dart#L377) · [settings_model.dart:502](../../flutter/lib/mydesk/settings/settings_model.dart#L502) · [settings_model.dart:533](../../flutter/lib/mydesk/settings/settings_model.dart#L533) · [wake_model.dart:535](../../flutter/lib/mydesk/wake/wake_model.dart#L535) |
| Security `security` | Toggles `sameAccount,autoUnlock,remotePower,wallpaper,keyboard,clipboard,files,audio,camera,terminal,tunnel,restart,record,privacy,virtualDisplay,touchId` when supported. `blockInput` is Windows-only. Selects `approve,verify,tempLength`. Buttons `permanent,whitelist,pin,vaultCreate,vaultJoin,vaultUnlock,vaultReset,vaultChange,vaultLock,vaultReq_<id>`. | Main/local options plus `mainUpdateTemporaryPassword/mainGetUnlockPin/mainSetUnlockPin/mainSetPermanentPasswordWithResult/mainMdVault`. Dart applies fixed-option, access-mode, install/build and PIN rules, controls verification and vault forms, and shares the Settings PIN grant with Network. Touch ID uses Swift `LAContext`. [settings_native.dart:373](../../flutter/lib/mydesk/settings/settings_native.dart#L373) · [settings_native.dart:428](../../flutter/lib/mydesk/settings/settings_native.dart#L428) · [settings_model.dart:290](../../flutter/lib/mydesk/settings/settings_model.dart#L290) · [settings_model.dart:553](../../flutter/lib/mydesk/settings/settings_model.dart#L553) · [settings_model.dart:685](../../flutter/lib/mydesk/settings/settings_model.dart#L685) · [apply.py:7031](../../custom/apply.py#L7031) |
| Keyboard `keyboard` | Toggle `shortcuts`, select `keyboardMode`, actions `resetShortcuts,key:<id>,addLocalShortcut,addLocalShortcutRow,localKey:<i>,localDel:<i>`. | `mainGetDefaultKeyboardShortcuts/mainReloadKeyboardShortcuts`, `mainGetLocalOption/mainSetLocalOption` for both chord stores, `mainGetInputSource/mainGetUserDefaultOption/mainSetUserDefaultOption` for keyboard mode. Dart maps physical keys, formats keycaps, normalizes chords and resolves conflicts. [settings_native.dart:578](../../flutter/lib/mydesk/settings/settings_native.dart#L578) · [settings_model.dart:723](../../flutter/lib/mydesk/settings/settings_model.dart#L723) · [settings_model.dart:794](../../flutter/lib/mydesk/settings/settings_model.dart#L794) · [settings_model.dart:839](../../flutter/lib/mydesk/settings/settings_model.dart#L839) |
| Network `network` | Fields `relay,relayKey,idServer,key,api`, buttons `relayGuide,test,sync,save,clearProxy,proxy,copyFingerprint`, toggles `ipDirect,directAccess,tailnetOn`, Tailscale actions `tailnetLogout,tailnetVault,tailnetKey,tailnetWeb,tailnetRetry`. The relay key and server key fields are secure. | `mainGetOptions/mainSetOptions/mainSetOption/mainGetApiServer/mainTestIfValidServer/mainGetSocks/mainSetSocks/cmGetConfig('md-ip-direct-info')/mainMdTailnet`. Dart validates drafts, applies fixed-option and scope checks, syncs account/relay settings by HTTP, and manages Tailscale status/polling over Rust IPC. `proxy` opens the upstream Flutter SOCKS editor. [settings_native.dart:658](../../flutter/lib/mydesk/settings/settings_native.dart#L658) · [settings_native.dart:762](../../flutter/lib/mydesk/settings/settings_native.dart#L762) · [settings_model.dart:971](../../flutter/lib/mydesk/settings/settings_model.dart#L971) · [server_config.dart:157](../../flutter/lib/mydesk/server_config.dart#L157) · [relay_sync.dart:26](../../flutter/lib/mydesk/relay/relay_sync.dart#L26) · [apply.py:7049](../../custom/apply.py#L7049) |

### Native form sheets

`MdSheet` sends `sheetShow/sheetUpdate/sheetClose`. The common state includes
`sheet,replaceExisting?,parent?,title?,width?,maxHeight?,message?,busy?,groups?,error?,buttons?,capture?,update?`.
`parent:'settings'` selects the Preferences window. Fields and common form
rows reuse the Settings renderer. Sheets also use `info,step,capture,chips,code`
and image buttons. `sheetEvent {sheet,id,value?}` returns button IDs,
`{fields}` where applicable, `_field {id,fields}` for live fields, and
`_closed` or `_failed` for lifecycle. Dart serializes events for the current
token and some callers wait for an in-flight write on close. Swift keys
sheets by channel and token and enforces attachment/replacement policy.
[md_sheet.dart:55](../../flutter/lib/mydesk/native/md_sheet.dart#L55) · [md_sheet.dart:98](../../flutter/lib/mydesk/native/md_sheet.dart#L98) · [md_sheet.dart:140](../../flutter/lib/mydesk/native/md_sheet.dart#L140) · [md_shell.swift:3553](../../custom/macos/md_shell.swift#L3553) · [md_shell.swift:3712](../../custom/macos/md_shell.swift#L3712) · [md_shell.swift:4316](../../custom/macos/md_shell.swift#L4316) · [md_shell.swift:4426](../../custom/macos/md_shell.swift#L4426)

- **Login and email/2FA verification.** Fields `username,password` or `code`, with provider buttons `oidc:<provider>`. Actions `login,verify,back,cancel,register,retry,copy,oidc:<provider>`, plus live fields. `mainGetBuildinOption` controls password login. `mainGetMyId/mainGetUuid` and `UserModel` support credential/provider HTTP and local auth-state writes. `mainAccountAuth/mainAccountAuthCancel/mainAccountAuthResult` run OIDC in Rust. Dart manages challenges, provider polling, the browser and cancellation. [md_login_sheet.dart:47](../../flutter/lib/mydesk/account/md_login_sheet.dart#L47) · [md_login_sheet.dart:157](../../flutter/lib/mydesk/account/md_login_sheet.dart#L157) · [md_login_sheet.dart:211](../../flutter/lib/mydesk/account/md_login_sheet.dart#L211) · [md_login_controller.dart:28](../../flutter/lib/mydesk/account/md_login_controller.dart#L28) · [user_model.dart:193](../../flutter/lib/models/user_model.dart#L193)
- **Registration.** Fields `username,email,password,confirm,captchaAnswer`, with live drafts and a CAPTCHA field image button (`imageId,imageTip,imageEnabled,image/imageText`). Actions `register,captcha,web,login,cancel` plus live fields. Dart resolves API via `mainGetApiServer`, handles registration/CAPTCHA HTTP and expiry, rasterizes the SVG to PNG and manages return to login or browser. [md_register_sheet.dart:67](../../flutter/lib/mydesk/account/md_register_sheet.dart#L67) · [md_register_sheet.dart:100](../../flutter/lib/mydesk/account/md_register_sheet.dart#L100) · [md_register_sheet.dart:180](../../flutter/lib/mydesk/account/md_register_sheet.dart#L180) · [register_model.dart:68](../../flutter/lib/mydesk/account/register_model.dart#L68)
- **Sign-out progress.** Busy sheet with `title,width,busy,buttons:[]`. Dart waits for logout HTTP and clearing local auth/AB/group state, then closes it. `mainGetApiServer/mainGetMyId/mainGetUuid` and local auth options are used in `UserModel`. [account.dart:69](../../flutter/lib/mydesk/account.dart#L69) · [user_model.dart:138](../../flutter/lib/models/user_model.dart#L138)
- **Nickname, avatar and password link.** Nickname uses `name`, `rev`, optional error and `save/cancel`. Dart validates length and writes profile state through `MdProfile`. Avatar pick/remove and account password link share `title,message?,width,buttons` and `confirm/cancel`. Dart opens the platform file picker and prepares/uploads or removes the avatar, or opens the account-center URL. [profile_ui.dart:134](../../flutter/lib/mydesk/account/profile_ui.dart#L134) · [profile_ui.dart:172](../../flutter/lib/mydesk/account/profile_ui.dart#L172) · [profile_ui.dart:423](../../flutter/lib/mydesk/account/profile_ui.dart#L423) · [profile.dart:90](../../flutter/lib/mydesk/account/profile.dart#L90) · [profile.dart:262](../../flutter/lib/mydesk/account/profile.dart#L262) · [account.dart:13](../../flutter/lib/mydesk/account.dart#L13)
- **Add Favorite.** Fields `id,code,name` with optional error and `add/cancel`. Dart strips whitespace from ID, validates it and rejects self. `mainSetPeerOptionSync` creates the peer record and stores the optional code, then alias and favorite writes run. [favorites_page.dart:344](../../flutter/lib/mydesk/pages/favorites_page.dart#L344) · [favorites_page.dart:397](../../flutter/lib/mydesk/pages/favorites_page.dart#L397) · [device_actions.dart:610](../../flutter/lib/mydesk/devices/device_actions.dart#L610)
- **Device info.** `t=info` rows with `label,value,color?,buttons?`. Current buttons emit `done/rename`. The handler also accepts `copy`. Dart merges `mainGetPeerSync`, presence, account metadata and `MdDeviceInfo` (local `mainGetCommon('md-device-specs')` and account HTTP). It refreshes the form while open. [device_sheets.dart:258](../../flutter/lib/mydesk/widgets/device_sheets.dart#L258) · [device_sheets.dart:302](../../flutter/lib/mydesk/widgets/device_sheets.dart#L302) · [device_actions.dart:669](../../flutter/lib/mydesk/devices/device_actions.dart#L669) · [device_actions.dart:736](../../flutter/lib/mydesk/devices/device_actions.dart#L736) · [device_info_sync.dart:32](../../flutter/lib/mydesk/devices/device_info_sync.dart#L32)
- **Tool order.** Toggle rows with `pin:<tool>`, `value,enabled` and `up:<tool>/down:<tool>` buttons. `done/cancel` commits/discards the draft. Dart filters visible tools, caps pinned tools at four, and uses `mainGetLocalOption/mainSetLocalOption`. The general More Tools dialog is Flutter when the native menu isn't used. [device_sheets.dart:504](../../flutter/lib/mydesk/widgets/device_sheets.dart#L504) · [device_sheets.dart:526](../../flutter/lib/mydesk/widgets/device_sheets.dart#L526) · [device_actions.dart:192](../../flutter/lib/mydesk/devices/device_actions.dart#L192) · [device_actions.dart:536](../../flutter/lib/mydesk/devices/device_actions.dart#L536)
- **Custom code and PIN.** Live `code` field and `t=chips` rule indicators (`chips[].{text,on}`), with `_field/save/cancel`. Dart checks the active rules and PIN grant, then uses `mainGetCommon('permanent-password-set')` and `mainSetPermanentPasswordWithResult`. A separate strengths-based `mdNativePermanentPassword` sheet helper has no call sites. Set/change PIN uses secure live `pin,confirmation`, `_field/save/cancel` and accepts both fields empty to clear. Dart validates, authorizes and persists with `mainMaxEncryptLen/mainGetUnlockPin/mainSetUnlockPin` and system authorization. Check PIN uses secure `pin` and `ok/cancel` for Settings or the lock cover. [md_custom_code.dart:19](../../flutter/lib/mydesk/security/md_custom_code.dart#L19) · [md_custom_code.dart:64](../../flutter/lib/mydesk/security/md_custom_code.dart#L64) · [settings_model.dart:589](../../flutter/lib/mydesk/settings/settings_model.dart#L589) · [md_password_sheets.dart:32](../../flutter/lib/mydesk/security/md_password_sheets.dart#L32) · [md_password_sheets.dart:108](../../flutter/lib/mydesk/security/md_password_sheets.dart#L108) · [md_password_sheets.dart:169](../../flutter/lib/mydesk/security/md_password_sheets.dart#L169) · [md_password_forms.dart:21](../../flutter/lib/mydesk/security/md_password_forms.dart#L21)
- **Shortcut recorder.** `capture:true` and `t=capture` with `caps,empty,status,symbol?,symbolColor`. Swift sends `key {mods,keyCode?,chars?}` (modifiers alone are possible). `save/cancel` close it. Dart resolves physical keys and conflicts, then the Settings model writes the chosen functional or local-only chord. [shortcut_recorder.dart:19](../../flutter/lib/mydesk/widgets/shortcut_recorder.dart#L19) · [shortcut_recorder.dart:104](../../flutter/lib/mydesk/widgets/shortcut_recorder.dart#L104) · [shortcut_recorder.dart:163](../../flutter/lib/mydesk/widgets/shortcut_recorder.dart#L163) · [md_shell.swift:4380](../../custom/macos/md_shell.swift#L4380) · [settings_model.dart:794](../../flutter/lib/mydesk/settings/settings_model.dart#L794)
- **Relay guide and wake setup.** Relay has `t=step` with `n,title,desc,code?,copy?,copyLabel?` and `copy<i>/fill/close`. Dart owns snippets, clipboard and the Network Settings handoff. Wake has target/agent groups of `t=button` status rows with `title,desc?,symbol,symbolColor,badge?`, manual steps, and `recheck/fix/done`. Dart's `MdWakeReadiness` runs the macOS probe, parses `pmset` output and invokes the authorized fix. [relay_guide.dart:149](../../flutter/lib/mydesk/widgets/relay_guide.dart#L149) · [wake_setup_sheet.dart:12](../../flutter/lib/mydesk/widgets/wake_setup_sheet.dart#L12) · [wake_setup_sheet.dart:49](../../flutter/lib/mydesk/widgets/wake_setup_sheet.dart#L49) · [wake_readiness.dart:118](../../flutter/lib/mydesk/wake_setup/wake_readiness.dart#L118) · [macos_probe.dart:281](../../flutter/lib/mydesk/wake_setup/macos_probe.dart#L281)
- **Vault join.** `t=code` with `code` plus instructions and `cancel`. Attaches to Settings when open. Dart formats the pairing code, polls every 3 s, closes on approval/expiry and refreshes via `mainMdVault` (`join_start/join_poll/join_cancel`). [vault.dart:190](../../flutter/lib/mydesk/security/vault.dart#L190) · [vault.dart:232](../../flutter/lib/mydesk/security/vault.dart#L232) · [vault_client.rs:545](../../custom/vault_client.rs#L545)
- **Update.** Generic status sheets and the macOS `update.{title,subtitle,notes,progress?,progressText?,note?,noteTone?,spinner?}` variant rendered by `MdUpdateSheetView`. Actions `close,retry,download,cancelDownload,page,install,installWarned`. Dart's `MdUpdateModel` orchestrates checks, downloads, progress and active-session status, formats release notes for the sheet and opens the releases page as needed. The home listener prompts once per ready version. `mainGetVersion/mainGetCommon('cc-update:*')` call the Rust updater. [update.dart:124](../../flutter/lib/mydesk/update.dart#L124) · [update.dart:249](../../flutter/lib/mydesk/update.dart#L249) · [update.dart:314](../../flutter/lib/mydesk/update.dart#L314) · [update_model.dart:31](../../flutter/lib/mydesk/updater/update_model.dart#L31) · [update_model.dart:247](../../flutter/lib/mydesk/updater/update_model.dart#L247) · [home.dart:107](../../flutter/lib/mydesk/home.dart#L107) · [apply.py:4293](../../custom/apply.py#L4293)

### Alerts, menus and OS presentations

The `alert` channel takes `{id,title,message,buttons,style,cancel?,destructive?,checkbox?,checked?,input?,countdown?}`
with input `{secure,placeholder,value}`. Swift queues one alert per presenting
window, can attach over an existing form sheet, and replies with
`{button,text,checked}`. Buttons are positional and programmatic dismissal
returns `-1`. `dismissAlerts` can target IDs. [md_native.dart:171](../../flutter/lib/mydesk/native/md_native.dart#L171) · [md_native.dart:227](../../flutter/lib/mydesk/native/md_native.dart#L227) · [md_native.swift:146](../../custom/macos/md_native.swift#L146) · [md_native.swift:497](../../custom/macos/md_native.swift#L497)

- **Peer rename/remark, delete and power.** Text-input rename uses `mainGetPeerOption/mainSetPeerAlias` and may update the writable address book and synced names. Delete confirms, then uses `mainGetFav/mainStoreFav/mainPeerExists/mainRemovePeer/mainRemoveDiscovered` and applicable AB deletion. Restart/shutdown confirm and report Dart HTTP outcomes using local token and `mainGetApiServer`. OS password uses a secure save/cancel/optional clear alert, preserves password whitespace and uses `mainGetPeerOptionSync/mainSetPeerOptionSync` through the OS-password helpers. [device_sheets.dart:44](../../flutter/lib/mydesk/widgets/device_sheets.dart#L44) · [device_sheets.dart:149](../../flutter/lib/mydesk/widgets/device_sheets.dart#L149) · [device_actions.dart:594](../../flutter/lib/mydesk/devices/device_actions.dart#L594) · [device_actions.dart:628](../../flutter/lib/mydesk/devices/device_actions.dart#L628) · [power_model.dart:68](../../flutter/lib/mydesk/power/power_model.dart#L68) · [auto_unlock_ui.dart:40](../../flutter/lib/mydesk/remote/auto_unlock_ui.dart#L40) · [auto_unlock_ui.dart:278](../../flutter/lib/mydesk/remote/auto_unlock_ui.dart#L278)
- **Assist service, account sign-out and Network.** Assist and account use confirm/cancel before service or logout work. The Security whitelist uses text input, Dart address/CIDR validation and `mainSetOption`. Network confirms a server change that signs the user out and offers to upload local server settings to the account. [assist_page.dart:143](../../flutter/lib/mydesk/pages/assist_page.dart#L143) · [account.dart:61](../../flutter/lib/mydesk/account.dart#L61) · [settings_model.dart:641](../../flutter/lib/mydesk/settings/settings_model.dart#L641) · [server_config.dart:718](../../flutter/lib/mydesk/server_config.dart#L718) · [server_config.dart:733](../../flutter/lib/mydesk/server_config.dart#L733)
- **Vault and built-in Tailscale.** Vault create/unlock/change prompts use secure input, with repeat entry for a new passphrase. Reset and device approval/denial (including pairing code), success and errors use alerts. Dart sequences them and calls `mainMdVault` (`create,unlock,change_passphrase,reset,approve,deny,lock`); Rust owns keys/crypto and vault HTTP. Tailscale key entry uses the same secure alert, with vault-save, logout and error confirmations. Dart calls `mainMdTailnet` (`status,login,login_vault,logout`), opens the HTTPS login URL, and refreshes status/vault. [vault.dart:112](../../flutter/lib/mydesk/security/vault.dart#L112) · [vault.dart:144](../../flutter/lib/mydesk/security/vault.dart#L144) · [vault.dart:307](../../flutter/lib/mydesk/security/vault.dart#L307) · [vault.dart:347](../../flutter/lib/mydesk/security/vault.dart#L347) · [tailnet.dart:36](../../flutter/lib/mydesk/lan/tailnet.dart#L36) · [tailnet.dart:108](../../flutter/lib/mydesk/lan/tailnet.dart#L108) · [tailnet.dart:122](../../flutter/lib/mydesk/lan/tailnet.dart#L122)
- **Update and menu-result alerts.** The manual update check can show an up-to-date alert. SwiftUI All Devices can show a warning if a menu action throws. `showMdRelayRequired` defines a relay-required alert with guide, optional Network Settings and cancel, and has no active call site. Relay failures in sessions use the session dialog. [update.dart:25](../../flutter/lib/mydesk/update.dart#L25) · [all_devices_page.dart:137](../../flutter/lib/mydesk/pages/all_devices_page.dart#L137) · [relay_guide.dart:75](../../flutter/lib/mydesk/widgets/relay_guide.dart#L75) · [relay_guide.dart:212](../../flutter/lib/mydesk/widgets/relay_guide.dart#L212)
- **Menus and About.** In addition to the bar menus, the main renderer opens All Devices SwiftUI peer actions, Favorites rename/remove, Assist verification-method/refresh, device More Tools and account avatar menus. `MdNativeMenu` handles positional numeric IDs and separators, labels, symbols, hint/subtitle and enabled/checked/destructive flags. The Flutter fallback can request `popUpMenu` with items and an anchor rectangle. The shell About action calls `mainGetVersion` and passes `{name,version,credits}` to `aboutPanel`. The application menu's standard About and Edit/View/Window actions are AppKit. [MdSwiftDevices.swift:277](../../custom/macos/MdSwiftDevices.swift#L277) · [MdSwiftPages.swift:154](../../custom/macos/MdSwiftPages.swift#L154) · [md_native.dart:302](../../flutter/lib/mydesk/native/md_native.dart#L302) · [md_native.swift:275](../../custom/macos/md_native.swift#L275) · [md_native.swift:311](../../custom/macos/md_native.swift#L311) · [server_settings_page.dart:171](../../flutter/lib/mydesk/pages/server_settings_page.dart#L171) · [MainMenu.xib:25](../../flutter/macos/Runner/Base.lproj/MainMenu.xib#L25)
- **Toasts and platform effects.** `toast {text,seconds}` shows a timed Swift HUD. Dart provides translated text and falls back to a Flutter toast when the request fails and Flutter is visible. Touch ID availability uses a biometric probe. `touchIdVerify {reason}` uses device-owner authentication and returns `ok/cancel/unavailable`. The avatar file picker, browser launches, setup permission prompts, title-bar double-click and other window actions are host effects. [md_native.dart:108](../../flutter/lib/mydesk/native/md_native.dart#L108) · [md_native.swift:49](../../custom/macos/md_native.swift#L49) · [md_native.swift:120](../../custom/macos/md_native.swift#L120) · [md_native.swift:155](../../custom/macos/md_native.swift#L155) · [md_native.swift:438](../../custom/macos/md_native.swift#L438) · [profile.dart:262](../../flutter/lib/mydesk/account/profile.dart#L262)
- **Menu bar, Dock and Quit.** The separate macOS tray/agent menu already comes from Rust via the overlay. It has Show Main Window, Lock, Help and Feedback, and conditional Quit. Lock reaches the GUI through a tray link. Reopen uses the existing hidden main window. AppKit delegates user-initiated Quit to `MdQuit`. Rust's `md_confirm_quit` both localizes and presents its own `NSAlert`, and `md_quit_services_for_run` pauses services for this run. Keep the existing handling for system and programmatic quits. [apply.py:4659](../../custom/apply.py#L4659) · [apply.py:4734](../../custom/apply.py#L4734) · [tray_link.dart:23](../../flutter/lib/mydesk/tray_link.dart#L23) · [apply.py:5089](../../custom/apply.py#L5089) · [md_native.swift:757](../../custom/macos/md_native.swift#L757) · [macos_service_recovery.rs:763](../../custom/macos_service_recovery.rs#L763)

### Session-window boundary

Port Forward is reachable from Device Detail → More Tools. The main action
calls `MdDeviceActions.run` via `mdRunTool` with `MdTool.portForward` and hands off to
a session. The overlay installs `MdPortForwardView` in that session's page.
Its **Add mapping** native sheet has fields `name,local,host,remote`,
optional error and `ok/cancel`. Dart validates the rule and duplicate local
port, calls `sessionAddPortForward`, saves `mydesk-port-forward-names` with
`mainSetPeerOption` and rereads the peer configuration. Keep that sheet and
its event handler with the session engine. The Security tab's `tunnel` toggle
is the separate incoming permission. [device_page_native.dart:215](../../flutter/lib/mydesk/pages/device_page_native.dart#L215) · [device_sheets.dart:130](../../flutter/lib/mydesk/widgets/device_sheets.dart#L130) · [device_actions.dart:378](../../flutter/lib/mydesk/devices/device_actions.dart#L378) · [apply.py:3580](../../custom/apply.py#L3580) · [port_forward_view.dart:59](../../flutter/lib/mydesk/tools/port_forward_view.dart#L59) · [port_forward_view.dart:91](../../flutter/lib/mydesk/tools/port_forward_view.dart#L91) · [settings_native.dart:519](../../flutter/lib/mydesk/settings/settings_native.dart#L519)

Connection/LAN trust alerts, remote exit confirmations, remote display/security
panels, incoming Connection Manager and file-transfer windows belong to their
existing engines/hosts. Sessions can ask the main window to open login or the
Network tab via `md_open_login/md_open_relay_settings`. Forward those requests
to the owner of the main-window presentation. [main.dart:188](../../flutter/lib/main.dart#L188) · [main.dart:285](../../flutter/lib/main.dart#L285) · [apply.py:6827](../../custom/apply.py#L6827) · [md_native.swift:5](../../custom/macos/md_native.swift#L5) · [relay_guide.dart:39](../../flutter/lib/mydesk/widgets/relay_guide.dart#L39) · [apply.py:2999](../../custom/apply.py#L2999)

## Architecture

### Producer, transport and threads

- Keep reducers, state and validated actions in portable Rust. Host adapters own window presentation and OS effects. Swift resolves a separate versioned C ABI from the already loaded dylib via `dlsym`, copies each length-delimited JSON callback and posts it to the AppKit main queue. Swift applies the current renderer's dictionaries directly. The Flutter channel stays available for legacy state, legacy events/host effects and session traffic. Keep the existing `MdBridge` registrations for their current callers. WinUI consumes the same Rust ABI for its shell surfaces and delivers replies on the UI dispatcher. Both hosts receive Settings and sheet envelopes through the Flutter channel. [MdBridge.swift:248](../../custom/macos/MdBridge.swift#L248) · [MdBridge.swift:570](../../custom/macos/MdBridge.swift#L570) · [md_winui.cpp:3171](../../custom/windows/md_winui/md_winui.cpp#L3171) · [md_winui.cpp:3282](../../custom/windows/md_winui/md_winui.cpp#L3282) · [md_winui.cpp:3849](../../custom/windows/md_winui/md_winui.cpp#L3849) · [md_winui_host.cpp:3582](../../custom/windows/md_winui_host.cpp#L3582)
- Swift calls C on a serial bridge queue. AppKit, Flutter channel sends, focus and modal lifecycles stay on the main thread. M1 runs a synchronous, in-memory Rust reducer on the calling bridge queue. For later async surfaces, serialize results through a bounded controller queue and give it a handle supplied by a long-lived Rust app task whose lifetime covers the GUI. The FFI caller is an OS thread with no Tokio context to inherit. Use async service APIs on their owning runtime. Run blocking filesystem/crypto work through `spawn_blocking` or dedicated workers. Keep existing synchronous IPC wrappers that create a runtime via `#[tokio::main]` on dedicated non-Tokio threads until their callers can use async equivalents. Release locks before awaiting or calling Swift. Coalesce superseded state and retain ordered action results and presentation lifecycle. [ui_interface.rs:1340](../../src/ui_interface.rs#L1340) · [ipc.rs:1832](../../src/ipc.rs#L1832) · [md_swift_bridge.rs:240](../../custom/md_swift_bridge.rs#L240)
- A handle belongs to one main window. Version state/actions with renderer revisions and identify async requests and modals with IDs once introduced. Match IDs and revisions to the displayed peer, tab, menu and presentation. For image-bearing pages, use separate size-bounded byte messages keyed by the renderer image key, with the same generation checks. Teardown or fallback invalidates the active handle on the main thread before stop on the bridge queue. Stop detaches subscriptions and drains in-flight callbacks before releasing the retained Swift context. Queued main-thread deliveries validate the handle again. Hiding the window for reopen keeps the handle. [md_native.swift:188](../../custom/macos/md_native.swift#L188) · [md_native.swift:776](../../custom/macos/md_native.swift#L776)

### Coexistence, ownership and recovery

- During migration the attached main Flutter engine runs `runMainApp`, including connect-status initialization, cache load, service startup and the existing routes. It continues producing a complete legacy shell. Swift overlays only the fields owned by a ready Rust surface. Ownership follows the snapshot actually applied, including when `MdPressGuard` defers rendering. Apply the merge at the point of rendering, against the current Dart map. Treat `on:false` and full covers as priority inputs, and preserve the existing route observer, modal insets and `md-hide-flutter` behavior. The main engine handles legacy navigation for the mixed phase and acknowledges its route in the next shell report. [main.dart:133](../../flutter/lib/main.dart#L133) · [home.dart:123](../../flutter/lib/mydesk/home.dart#L123) · [home_shell.dart:243](../../flutter/lib/mydesk/home_shell.dart#L243) · [md_shell.swift:322](../../custom/macos/md_shell.swift#L322)
- Startup decline, a missing/incompatible symbol, invalid output or a producer failure restores the legacy payload and event sink together. Keep the last Dart state available while attaching Rust. For a migrated renderer failure, try the raw Dart payload first. Reserve `shellFailed` for actual shell failure, which already makes Flutter visible. Pin modal owner and parent from show through close, preserve field `rev` and close/relock before handing Settings back. After a possible mutation, read back the authoritative store before permitting another writer. Report uncertain results and require a fresh user action. Never retry a mutation just because presentation fell back. [md_shell.dart:154](../../flutter/lib/mydesk/native/md_shell.dart#L154) · [md_shell.swift:342](../../custom/macos/md_shell.swift#L342) · [settings_native.dart:209](../../flutter/lib/mydesk/settings/settings_native.dart#L209) · [md_shell.swift:4199](../../custom/macos/md_shell.swift#L4199)
- Use allowlisted effects for legacy dialogs, clipboard, browser, pickers and platform authorization. For session launches keep the existing Dart entry point during coexistence. `mdConnect` handles self-ID rejection, peer name hints and relay normalization with `mainGetMyId/mainHandleRelayId/mainSetPeerOptionSync` before `connect` and the existing open-or-focus window manager. Tool-specific launches may also use address-book credentials/aliases and connection options. Move bootstrap only after deep links, app/tray reopen and session-to-main calls work without Dart home listeners. [connect.dart:12](../../flutter/lib/mydesk/connect.dart#L12) · [device_actions.dart:407](../../flutter/lib/mydesk/devices/device_actions.dart#L407) · [common.dart:2602](../../flutter/lib/common.dart#L2602) · [multi_window_manager.dart:154](../../flutter/lib/utils/multi_window_manager.dart#L154) · [multi_window_manager.dart:274](../../flutter/lib/utils/multi_window_manager.dart#L274)

### Data, locale and settings

- **Peers.** Reuse `PeerConfig`, favorite/local configuration, file-change notifications and the existing rendezvous query worker. Preserve `MdDevices.all` precedence, local/synced aliases, AB credentials and the self row. The Swift bridge snapshot covers recent/favorite only. Flutter and Swift have distinct request paths in the macOS worker. Feed the new controller from shared results before transferring poll ownership, and retire the SwiftUI overlay reads only for the peer lists Rust then supplies. [devices.dart:243](../../flutter/lib/mydesk/devices.dart#L243) · [devices.dart:269](../../flutter/lib/mydesk/devices.dart#L269) · [md_swift_bridge.rs:460](../../custom/md_swift_bridge.rs#L460) · [md_bridge_events.rs:94](../../custom/md_bridge_events.rs#L94) · [md_bridge_onlines.rs:58](../../custom/md_bridge_onlines.rs#L58) · [apply.py:10448](../../custom/apply.py#L10448)
- **Account and device services.** Reuse Rust OIDC and the existing account snapshot and `/api/peers` parser. Port Dart password/email/2FA, registration, profile, legacy and personal/shared AB, group caches, account event feed, names/specs, wallpaper, session watch/disconnect, power and wake orchestration in feature slices. Preserve wire/cache formats, endpoint transport rules and cleanup. Key authenticated work by API/account/token, discard stale results and have one poll/writer per service with invalidations to legacy consumers. Reuse the Rust updater, vault and embedded Tailscale operations. [md_bridge_account.rs:390](../../custom/md_bridge_account.rs#L390) · [account.rs:362](../../src/hbbs_http/account.rs#L362) · [ab_model.dart:260](../../flutter/lib/models/ab_model.dart#L260) · [ab_model.dart:641](../../flutter/lib/models/ab_model.dart#L641) · [group_model.dart:39](../../flutter/lib/models/group_model.dart#L39) · [account_events.dart:23](../../flutter/lib/mydesk/sync/account_events.dart#L23) · [http_client.rs:278](../../src/hbbs_http/http_client.rs#L278) · [updater.rs:748](../../custom/updater.rs#L748)
- **Locale.** MyDesk `tr()` uses Simplified Chinese source keys, Traditional for `zh-TW/HK/MO/Hant`, and English for other non-Chinese locales. It reads the local `lang` option or follows the OS for default/empty, falls back to the source for missing keys and replaces numbered `{0}` placeholders after lookup. Rust's upstream `src/lang.rs` uses a different catalog. M1 takes Dart's effective locale and translates three strings in Rust with exact dictionary values. Before expanding, share catalog data or generate both tables from one source. Keep locale changes on the existing persist/readback, broadcast and reload path, then rebuild the current Rust presentations and any remaining Flutter windows. [i18n.dart:24](../../flutter/lib/mydesk/i18n/i18n.dart#L24) · [i18n.dart:59](../../flutter/lib/mydesk/i18n/i18n.dart#L59) · [i18n.dart:68](../../flutter/lib/mydesk/i18n/i18n.dart#L68) · [lang.rs:205](../../src/lang.rs#L205) · [settings_model.dart:533](../../flutter/lib/mydesk/settings/settings_model.dart#L533) · [flutter_ffi.rs:1656](../../src/flutter_ffi.rs#L1656)
- **Persistence and policy.** Reuse the current keys, encodings and stores. Local options use `LocalConfig`, keyboard mode uses `UserDefaultConfig`, peer fields use `PeerConfig`, and main/service options and SOCKS use the existing UI/IPC paths. Preserve option overrides, readback and notifications to active sessions. Serialize writes, recheck the fixed-option, remote-control permission/mouse-time, access-mode and PIN rules at action time, and preserve the shared Settings grant and server-instance checks. Keep stored PINs, passwords, tokens and vault keys in the service/model layer. Send newly entered secrets in the operation that needs them. Keep view-only secrets such as Assist's temporary code out of logs/fixtures. [ui_interface.rs:223](../../src/ui_interface.rs#L223) · [ui_interface.rs:257](../../src/ui_interface.rs#L257) · [ui_interface.rs:340](../../src/ui_interface.rs#L340) · [ui_interface.rs:1362](../../src/ui_interface.rs#L1362) · [flutter_ffi.rs:1027](../../src/flutter_ffi.rs#L1027) · [md_shell.dart:33](../../flutter/lib/mydesk/native/md_shell.dart#L33) · [common.dart:3178](../../flutter/lib/common.dart#L3178) · [settings_model.dart:317](../../flutter/lib/mydesk/settings/settings_model.dart#L317) · [settings_model.dart:355](../../flutter/lib/mydesk/settings/settings_model.dart#L355)

## Milestone 1 · Assist sidebar section

Replace only `sections[id=assist]` and handle its two tile clicks,
`nav/assist` and `nav/favorites`. Rust emits that section's existing JSON shape
and localized labels and validates each click. Dart still owns actual
navigation and section expansion, and supplies the selection and open bit.
Both renderers already read this section and call `MdShellController.send`.
The slice works for signed-in and signed-out profiles with the same inputs.
It reads the local opt-in at startup. Its only action is navigation. [home_shell.dart:368](../../flutter/lib/mydesk/home_shell.dart#L368) · [home_shell.dart:494](../../flutter/lib/mydesk/home_shell.dart#L494) · [md_shell.swift:681](../../custom/macos/md_shell.swift#L681) · [MdSwiftShell.swift:28](../../custom/macos/MdSwiftShell.swift#L28)

### Files and overlay order

| File | Change |
| --- | --- |
| Add `custom/native_core/mod.rs` | Assist section projection, locale table, context and action reducer. Put the unit tests in `native_core::tests` beside the code. |
| Add `custom/native_core/ffi.rs` and `ffi.h` | Four v1 exports and their C declarations. Gate start on `LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y"`. Store one opaque nonzero handle and callback context. [config.rs:2361](../../libs/hbb_common/src/config.rs#L2361) |
| Change `libs/base/src/config/keys.rs` | Declare the client option `OPTION_MD_NATIVE_CORE` with value `md-native-core`. The Rust entry point imports it from `base::config::keys`. [keys.rs:1](../../libs/base/src/config/keys.rs#L1) |
| Add `custom/macos/MdNativeCore.swift` | Optional symbol resolution and matching `@convention(c)` signatures, serial queue, JSON copy/decode and dispatch to the main thread. Keep the C header as the ABI reference for both hosts. |
| Change `custom/macos/md_shell.swift` and `custom/macos/md_native.swift` | Hook only the main shell's `update` and `send`. Apply and switch ownership after press deferral. Stop from the existing `releaseOnClose` cleanup when the closing window has an `MdShellController`. [md_shell.swift:322](../../custom/macos/md_shell.swift#L322) · [md_shell.swift:600](../../custom/macos/md_shell.swift#L600) · [md_native.swift:12](../../custom/macos/md_native.swift#L12) |
| Change `flutter/lib/mydesk/home_shell.dart` | In `shellInit` after a successful macOS shell probe, read the local opt-in once. An unset value or read error leaves the legacy initialization in control. When opted in, send context with the normal report. Accept the two allowlisted `nativeCoreNavigate` events through the existing `shellEvent` dispatcher and reuse the `nav` handler. [home_shell.dart:158](../../flutter/lib/mydesk/home_shell.dart#L158) · [home_shell.dart:243](../../flutter/lib/mydesk/home_shell.dart#L243) · [home_shell.dart:474](../../flutter/lib/mydesk/home_shell.dart#L474) |
| Change `custom/apply.py` | Add the Swift source to `patch_macos_native`'s existing content list before `// MYDESK_NATIVE_END`. Use the existing block and wrapper. `patch_ui` inserts the traffic-lights marker before `patch_macos_native` runs. The wrapper uses upstream `self.contentViewController = flutterViewController`. Extend `patch_macos_swift_bridge`'s existing `src/lib.rs` replacement with `#[cfg(all(target_os = "macos", feature = "flutter"))]`, `#[path = "../custom/native_core/mod.rs"]` and `mod native_core;`. The upstream anchor is `#[cfg(target_os = "macos")]\nmod manual_update;`. Recognize its current full replacement through `mod md_bridge_account;` as a `previous` form, as well as the older form already supported. Both patches already run in the MyDesk branch of the overlay. [apply.py:3504](../../custom/apply.py#L3504) · [apply.py:12412](../../custom/apply.py#L12412) · [apply.py:5340](../../custom/apply.py#L5340) · [apply.py:5366](../../custom/apply.py#L5366) · [MainFlutterWindow.swift:63](../../flutter/macos/Runner/MainFlutterWindow.swift#L63) · [apply.py:10414](../../custom/apply.py#L10414) · [lib.rs:34](../../src/lib.rs#L34) · [apply.py:12467](../../custom/apply.py#L12467) |

The overlay writes Runner and `src/lib.rs` at build time. The tracked implementation diff stays in the files above. The new producer uses the hand-written C ABI and current Flutter channel, so the Flutter Rust Bridge surface and generated bindings stay on the existing build path.

Implementation note for NC-M1. `patch_macos_swift_bridge` also writes the
option declaration into `libs/base/src/config/keys.rs` at overlay time to keep
the upstream option list under the same overlay rule as `src/lib.rs`.

### v1 C ABI and handoff

```c
#include <stddef.h>
#include <stdint.h>

typedef void (*md_native_core_callback)(uint64_t handle,
                                        const uint8_t *json, size_t len,
                                        void *ctx);
uint32_t md_native_core_abi_version(void);

int32_t md_native_core_start(md_native_core_callback callback, void *ctx,
                             uint64_t *out_handle);
int32_t md_native_core_event(uint64_t handle, const uint8_t *json, size_t len);
int32_t md_native_core_stop(uint64_t handle);
```

- ABI version `1`. Status codes are `0` success, `1` unavailable, disabled, or callback in progress, `2` invalid arguments/UTF-8/JSON/operation, `3` stale revision or stopped handle, `4` already started. `start` zeros the output on errors when the output pointer is valid, and publishes the handle on success without invoking the callback. Swift retains `ctx` until `stop` succeeds or reports a stale handle. Inputs are valid for the duration of the call and capped at 16 KiB in M1. For each successful M1 `event` call, Rust calls back once on the calling thread before returning, with borrowed UTF-8 bytes and no trailing NUL needed. The trampoline copies the bytes into the bridge queue's current reply slot. After the call, the adapter sends the copied reply to the main queue to decode and deliver. A rejected call produces no callback. If a callback is in progress, the host can retry `event` or `stop` after it returns. A successful stop guarantees no subsequent callbacks for the handle.
- In an enabled normal unblocked report, Dart adds `nativeCore {revision,locale,selected,open}`. `locale` is `MdI18n.current.name`, `selected` is `assist`, `favorites` or `other`, and `open` is the legacy Assist section's bit. Advance the revision when a projection input or eligibility changes, including entering and leaving blocked, shell-off or cover states. Keep revisions monotonic across home remounts in the main isolate. Ordinary badge or peer updates keep the same context. Ineligible reports keep the existing shape, with no `nativeCore` context. Swift sends one `context` message per new eligible revision for the handle. Rust receives `{"op":"context","revision":7,"payload":{"locale":"en","selected":"assist","open":true}}` via `event`, and replies `{"op":"snapshot","revision":7,"payload":{…}}` with the entire Assist section. Switch only when a valid matching snapshot is applied. While waiting, render the complete Dart report. [home_shell.dart:243](../../flutter/lib/mydesk/home_shell.dart#L243) · [home_shell.dart:400](../../flutter/lib/mydesk/home_shell.dart#L400)
- Intercept the two tile actions only while that revision owns the displayed section. Send `{"op":"activate","revision":7,"payload":{"id":"favorites"}}`. Validate active revision, row ID and open state in Rust, then return `{"op":"navigate","revision":7,"payload":{"id":"favorites"}}`. Swift rechecks the handle, displayed revision, latest context and window attachment or modal state when delivering the result. It sends `shellEvent {type:"nativeCoreNavigate",id:"favorites",value:7}` to Dart. Dart checks the live home context (including selection, open bit and locale), revision and modal/cover state before calling the existing navigation handler. Normal `toggle/assist` remains Dart's source for the next open bit. A stale result drops the click. [md_shell.dart:132](../../flutter/lib/mydesk/native/md_shell.dart#L132) · [home_shell.dart:474](../../flutter/lib/mydesk/home_shell.dart#L474) · [md_shell.swift:600](../../custom/macos/md_shell.swift#L600)
- Cache the latest raw Dart state before press deferral. When deferred work runs, merge with that latest eligible context and commit the displayed revision only after apply succeeds. A cover or blocked report immediately suppresses clicks from the outgoing revision, even if press deferral delays the visual swap. `on:false` releases the handle and a later eligible report may start a new one after stop. Discard late replies from retired handles and contexts. On startup, protocol or merge failure, disable the slice for that window run and apply the latest raw Dart state. Its legacy click routing resumes after apply succeeds. Return the raw apply result to the pending `shellUpdate` call when there is one. For a failed raw apply during callback delivery, emit the existing `shellFailed` event to show Flutter. [md_shell.swift:322](../../custom/macos/md_shell.swift#L322) · [md_shell.swift:342](../../custom/macos/md_shell.swift#L342) · [md_shell.dart:176](../../flutter/lib/mydesk/native/md_shell.dart#L176)

### Tests and manual acceptance

Add three Rust unit tests in `native_core::tests` using in-memory input and
a callback recorder. The fixture projection for `zhCN/zhTW/en` must match
the current title and tile labels (`远程协助/开始协助/收藏设备`,
`遠端協助/開始協助/收藏裝置`, `Remote assistance/Assist/Favorites`),
including selection, open bit, IDs, symbols and fallback. The action test
checks both valid navigation replies and rejection of a closed section,
stale revision and unknown ID. The ABI test checks disabled startup,
successful start/context, stop and rejection of a late event with no callback,
using the same start logic with an in-memory flag value. [en.dart:23](../../flutter/lib/mydesk/i18n/en.dart#L23) · [en.dart:615](../../flutter/lib/mydesk/i18n/en.dart#L615) · [zh_tw.dart:26](../../flutter/lib/mydesk/i18n/zh_tw.dart#L26) · [zh_tw.dart:522](../../flutter/lib/mydesk/i18n/zh_tw.dart#L522)

1. In a prepared macOS build checkout, check/apply the overlay and rerun the check on the applied checkout. Run the Rust tests and build the in-place branded app. Inspect the dylib for the four exports. Set debugger breakpoints on `md_native_core_start` and `md_native_core_event` and at the Swift snapshot apply so the parity checks also verify ownership.
2. With `md-native-core` unset and then `N`, switch between Assist and Favorites, collapse/reopen the section and open Settings or the login sheet. Verify legacy paint, clicks and keyboard focus, with no Rust controller started. With `md-native-shell=N` and `md-native-core=Y`, exercise the Flutter home.
3. Run with `md-native-core=Y` under both default SwiftUI and the AppKit path (`defaults write com.mydesk.mydesk md-swiftui -bool NO` in the test profile). Confirm a Rust snapshot is applied and both tile clicks reach `activate`. Verify selection/collapse and keep both labels in sync across a live language change in General, including Traditional Chinese and Follow system. Confirm a modal or lock/incoming cover blocks navigation and restores the previous route when dismissed. Exercise rapid clicks or a held press during a state update.
4. Hide and reopen the main window via the menu bar. Launch and refocus a session through the existing action and return to the main window. Confirm the two opted-in tiles and the session still work.
5. Run a local verification build with the ABI version temporarily mismatched, and exercise the legacy section actions. For a post-attach failure, use a local verification build that discards the next Rust reply after the first valid snapshot. Verify the latest Dart section and its click/focus behavior return together, without a repeated navigation. Restore the test edits before reviewing the implementation diff.

Future implementation checks from the prepared checkout root.

```sh
python3 custom/apply.py --brand custom/brand.toml --check
python3 custom/apply.py --brand custom/brand.toml
python3 custom/apply.py --brand custom/brand.toml --check
cargo test --locked --offline --lib --features flutter native_core::tests
CARGO_TARGET_DIR="$PWD/target" CARGO_NET_OFFLINE=true python3 build.py --flutter
nm -gU target/release/liblibrustdesk.dylib | rg ' _md_native_core_(abi_version|start|event|stop)$'
```

Use initialized submodules, cached dependencies, Xcode/CocoaPods and
matching CI-generated bridge files. The M1 build stages the host-architecture
Rust dylib under `target/release` and uses `flutter/build/macos/Build/Products/Release/CC-Remote.app`.
Test the bundle in place with an isolated profile. Set `md-native-core = "Y"`
under `[options]` in the profile's `CC-Remote_local.toml` before launch, and
restart to test off. [custom/README.md:10](../../custom/README.md#L10) · [custom/README.md:29](../../custom/README.md#L29) · [mydesk-build.yml:152](../../.github/workflows/mydesk-build.yml#L152) · [build.py:831](../../build.py#L831) · [project.pbxproj:77](../../flutter/macos/Runner.xcodeproj/project.pbxproj#L77) · [config.rs:2303](../../libs/hbb_common/src/config.rs#L2303) · [config.rs:900](../../libs/hbb_common/src/config.rs#L900)

## Milestone 2a · Local Devices sidebar

- Under `md-native-core=Y`, an eligible signed-out macOS report adds a revisioned Devices context alongside Assist. Dart supplies the effective locale, self ID, selection, expansion and the ordered favorite and recent model records with their current presence and session counts. The existing model loaders, presence polling, and complete Dart report stay in use. Wire the Dart additions into the home shell through the overlay.
- Rust projects `sections[id=devices]`. It skips empty IDs and self, keeps the first occurrence across favorites then recents, stably puts online peers first, and takes eight. It maps platform symbols, chooses alias then hostname then the localized default, and emits the existing badge, selection and All Devices tile fields.
- Add `devices_context` and `devices_activate` operations to the v1 handle. Devices revisions advance independently of Assist. Rust accepts the header toggle at the current revision and accepts `all` or a projected `device:<id>` only while open. Swift uses the common sidebar update and click dispatch for both renderers. It adopts the snapshot after a successful apply, drops stale clicks during a pending swap, and returns validated actions to the existing Dart navigation and toggle handlers after live context checks.
- Apply the Rust section when it matches the legacy section at the current revision. Use the Dart section during startup, when signed in or blocked, or if the Devices operation fails, including a report beyond the v1 size limit. A Devices failure leaves Assist available. All Devices and Favorites page state still comes from their existing producers.
- Test the projection and click validation against local fixtures, including duplicate and self precedence, presence order, truncation, locales and selection. In a clean scratch copy, apply the overlay twice, check it, run the Rust tests offline, and type-check Runner. In an isolated app profile, compare both renderers with the flag off and on, then exercise sign-in, modal and cover transitions, and sidebar clicks during a refresh.

## Milestone 2b · Local All Devices page

- On the signed-out macOS All Devices route with `md-native-core=Y`, add a revisioned page context through the overlay. Feed Rust the ordered favorites and recents, the self record, the existing tip and group preferences, menu capability flags, and labels from the shared Dart catalog. Keep the complete Dart page in each report.
- Rust projects `page[kind=allDevices]` through `all_devices_context` on ABI v1. It filters empty and duplicate IDs, prefers favorites, moves or inserts self first, and preserves source order within the computer and mobile groups. It builds the tip, empty state, row names, symbols, self tag, connect eligibility and SwiftUI menu. The page has no search field, row selection or session counts. Selection and session badges come from the sidebar. Keep SwiftUI's existing local-name and presence resolution.
- Adopt the page in both renderers after it matches the Dart page and applies successfully. Keep the Dart page and click handler during startup, sign-in, covers, blocked state or a page-specific failure. Allow 256 KiB for the page context and 1 MiB for its reply. Keep the existing limits for sidebar operations.
- Route clicks from the applied page revision through `all_devices_activate`. Rust checks the tip, group, row, connect and menu controls in that projection. Dart rechecks live inputs and routes, then executes the existing handlers and preference writes. Preserve the existing double-click follow-through to Connect when the first click opens that peer's detail.
- Test the projection and action rules against Dart fixtures for both renderers. Verify the overlay twice and with `--check` on a clean scratch copy, run the Rust harness offline, and type-check the concatenated Runner sources. Manually compare the flag-off and flag-on pages and exercise reloads, language changes, modal transitions and fallback in an isolated app profile.

## Milestone 2c · Local Favorites page

- For the signed-out macOS Favorites route with `md-native-core=Y`, send a revisioned context through the home shell overlay alongside the complete Dart report. Pass favorite records in model order using their effective aliases, hostnames and platforms, plus the localized labels and renderer choice.
- Add `favorites_context` and `favorites_activate` to v1 with the All Devices page size limits. Rust projects the flat list, add and connect labels, rename and remove menu, empty state and SwiftUI presence labels. Swift applies it in either renderer after parity with the Dart report. SwiftUI continues to resolve favorite order and presence through its peer store. Opening a row uses the existing detail page and its peer menu. Grouping and tip preferences belong to All Devices. Selection and session badges belong to the sidebar.
- Validate Add, Open, Connect and both menu choices against the applied revision. Recheck live eligibility and inputs in Dart before calling the existing handlers, including Connect with a saved code and the double-click continuation from that row's detail. Keep the Dart page and action routing available during startup, sign-in, covers, modals and Favorites-specific failure.
- Exercise both renderer payloads, empty and never-connected favorites, and click validation with Rust fixtures. Apply the overlay twice and check it in a clean scratch copy, run the Rust harness offline, and type-check Runner. Compare both renderers, saved-code connection, favorite edits and fallback in an isolated app profile during manual acceptance.

## Windows parity (W1)

- With `md-native-core=Y`, the Windows main shell uses the same Rust v1 ABI for the Assist and Devices sidebar sections and for the All Devices and Favorites pages. Dart sends the full WinUI report and the same revisioned inputs as macOS, using the non-SwiftUI page payloads. The signed-in, modal and cover eligibility rules still apply.
- The WinUI adapter resolves the four exports from the loaded `librustdesk.dll`. It serializes calls on a worker thread, copies the callback bytes before returning to Rust and delivers replies through the shell's DispatcherQueue. The adapter adopts each matching snapshot after the existing renderer accepts it. A rejected Devices or page operation falls back independently. An ABI or renderer failure restores the latest Dart report. The adapter stops its handle when the shell turns off or detaches. An unset or off option sends no native-core context and starts no adapter work.
- WinUI validates actions against the revision of the rendered control and discards stale actions. Dart rechecks the live context and executes navigation, preferences and session actions through its existing handlers. Keep the WinUI single- and double-click timing and the continuation from a list row to its device details.
- On Windows, verify the DLL exports and compare all four surfaces with the option unset, off and on. Exercise sign-in, dialogs and covers, shell shutdown, rapid clicks across a refresh, and recovery with a missing or mismatched ABI or a rejected snapshot.

## Milestone 3 plan

Run each cut with `md-native-core=Y` on macOS (AppKit and SwiftUI) and
Windows (WinUI). Compare the flag-on output and actions with the Dart producer
using the same fixtures. Smoke-test the unset and `N` paths on every cut.
Keep the Dart report available during rollout and fall back per surface.

| Cut | Ownership and HTTP endpoints | Parity cases |
| --- | --- | --- |
| **3a · Cached account state** | Rust reads the current user from the existing local options and projects the account tool and account page header. Dart still calls `POST /api/currentUser`, `GET /api/user/info`, `POST /api/login`, `POST /api/logout`, `POST /api/user/profile` and `POST /api/user/avatar`. It supplies live email lookup and edit state and delivers the existing avatar image bytes to the hosts. | Signed out, account disabled, cached sign-in at launch, missing or invalid cache, nickname and avatar changes, localized labels, email lookup states, sign-out and account changes while a snapshot is queued. |
| **3b · Live profile** | Move profile reads and writes to one Rust service using `POST /api/currentUser`, `GET /api/user/info`, `POST /api/user/profile` and `POST /api/user/avatar`. Keep file picking and account-center presentation on the host. Publish cache changes to the remaining Dart consumers. | Offline cached launch, loading/empty/failed email and retry, malformed replies, name mismatches, `400/401`, mutation validation and size errors, and a profile change or sign-out during a request. |
| **3c · Sign-in and sign-out** | Move `POST /api/login` (including email and two-factor challenges), `GET /api/login-options` and `POST /api/logout`. Reuse Rust OIDC (`POST /api/oidc/auth`, `GET /api/oidc/auth-query`). | Password login, OIDC completion and cancellation, email/2FA verification, API switch during login, and local sign-out after a timeout. |
| **3d · Registration** | Move `GET /api/mydesk/auth/captcha` and `POST /api/mydesk/auth/register` with the existing server policy checks. | CAPTCHA expiry and retry, validation errors, unsupported registration, and API switch while a challenge is open. |
| **3e · Address book reads** | Move `GET /api/ab` and the POST reads at `/api/ab/settings`, `/api/ab/personal`, `/api/ab/shared/profiles`, `/api/ab/peers` and `/api/ab/tags/{guid}`. | Legacy and newer server shapes, current-book selection, compression and pagination, cached startup, and partial pulls. |
| **3f · Address book writes** | Move `POST /api/ab` for legacy books. For shared and personal books, move `POST /api/ab/{peer,tag}/add/{guid}`, `PUT /api/ab/peer/update/{guid}`, `PUT /api/ab/tag/{rename,update}/{guid}` and `DELETE /api/ab/{peer,tag}/{guid}`. | Shared-book permissions, credential and alias precedence, expiry during a write, and mutation readback. |
| **3g · Groups and signed-in devices** | Move `GET /api/device-group/accessible`, `GET /api/users` and `GET /api/peers` for groups, and `GET /api/peers` with MyDesk's owned-device filters. Reuse the Rust bridge reader where the contracts match. Adopt signed-in lists after merged order and presence agree. | Group access and user labels, paginated and empty lists, ownership filtering for admins, duplicate IDs, self and presence, and AB/favorite/recent/account precedence. |
| **3h · Account event feed** | Move `GET /api/mydesk/events` (ETag and long poll) and `POST /api/mydesk/events` (topic bump). Keep one poll per account on this device. Deliver its invalidations to Dart consumers until their reads and fallback scheduling move in later cuts. | First baseline, `304`, epoch and topic changes, unavailable feed with periodic refresh, auth failure and API switch mid-poll. |
| **3i · Device names and specs** | Move `GET /api/mydesk/device-names` and `GET /api/mydesk/device-info`, plus the `PUT` to each route's `/{id}` child. | Local and synced name precedence, hardware formatting, empty results, and scope changes during publication. |
| **3j · Device wallpaper** | Move `GET/DELETE /api/mydesk/devices/{id}/wallpaper` and coordinate with the existing Rust publisher. | Cache and ETags, removal, unsupported servers, and account changes during image loads. |
| **3k · Remote sessions** | Move `GET /api/mydesk/sessions`, `POST /api/mydesk/devices/{id}/sessions/ended` and `POST /api/mydesk/devices/{id}/disconnect`. | Watch results, disconnect one or all, pending timeout, and scope change during a request. |
| **3l · Power and wake** | Move `POST /api/mydesk/devices/{id}/power`, then the remaining Dart wake paths under `/api/mydesk`. Move the metadata reads `GET devices/network` and `GET wake/availability` and the write `PUT devices/{id}/network`. Reuse the Rust wake agent for `PUT wake-agent`, `GET wake-agent/poll` and `POST wake/{job}/result`. Move `POST wake` and `GET wake/{job}` for job submission and readback. | Power outcomes, wake permissions and rate limits, job expiry and local cancellation, and account change mid-operation. |

3a reads the existing `LocalConfig` options under one lock and projects
`user_info` only while the opaque `access_token` is set. The shell receives
token presence as a boolean. Completed cache writes from Dart and Rust OIDC
request a fresh snapshot. The Dart fallback uses the same presence check, so
the account tool and page lose their previous name and avatar as soon as the
token clears. An unusable profile or a mismatched snapshot leaves the current
Dart report in control. An expired or invalid token follows Dart's existing
server-driven reset. 3a uses Dart's live email state and Unicode avatar
initial, and verifies the avatar reference against the cached profile.

For HTTP cuts, scope requests and caches to the effective API, account and
token, and discard obsolete completions before publishing or writing. Preserve
`/api/currentUser`'s local reset on `400` and the additional AB/group reset
on `401`. A transport or decode failure preserves the cached profile and
offers the existing retry. Keep endpoint-specific `401/403` behavior, such as
the event feed backing off and profile edits reporting an authorization
error. Preserve AB/group cache formats and the existing token-match check.
Switch one writer or polling loop at a time. In 3b, route Dart's existing
profile refresh through the Rust service before switching the profile
editors. In 3c, move token lifecycle onto the same cache publication path.
Read back uncertain mutations before accepting another write. Keep tokens,
emails and names out of logs.
[user_model.dart](../../flutter/lib/models/user_model.dart) · [profile.dart](../../flutter/lib/mydesk/account/profile.dart) · [account.dart](../../flutter/lib/mydesk/account.dart) · [register_model.dart](../../flutter/lib/mydesk/account/register_model.dart) · [ab_model.dart](../../flutter/lib/models/ab_model.dart) · [group_model.dart](../../flutter/lib/models/group_model.dart) · [account_devices.dart](../../flutter/lib/mydesk/account_devices.dart) · [account_events.dart](../../flutter/lib/mydesk/sync/account_events.dart)

### Milestone 3c and 3d implementation

- **3c.** With `md-native-core=Y` on macOS and Windows, Rust handles password
  login, email and 2FA verification, provider discovery and logout. The
  existing Rust OIDC worker runs scoped attempts with their own session
  state. Closing a form, canceling an attempt or changing API or account
  invalidates pending results. Rust writes the token and profile cache
  together and publishes through the 3b cache path. Logout clears local
  credentials after the two-second HTTP deadline and resets address book
  and group state. For server changes, Settings signs out against the current
  API before installing options that would change the effective destination.
  The Rust worker checks that destination against the request's account scope.
  [auth.rs](../../custom/native_core/auth.rs) · [auth_oidc.rs](../../custom/native_core/auth_oidc.rs)
- **3d.** The registration form uses Rust for both the CAPTCHA GET and
  registration POST. Rust checks the requested endpoint against the
  effective API and applies the public-server exclusion. The Dart form
  continues to validate the fields, apply server policy and Retry-After
  responses, and refresh expired CAPTCHA challenges. A server change
  requires a fresh challenge before the form sends credentials. [registration.rs](../../custom/native_core/registration.rs) · [register_model.dart](../../flutter/lib/mydesk/account/register_model.dart)
- AppKit, SwiftUI and WinUI use the same Dart sheet controller and fallback
  presentation. An unset flag, `N` or an unavailable service selects the
  Dart backend. Scoped HTTP retains the configured proxy and raw TCP route
  selection. Writes can fall back following a connection failure before
  transmission. [auth_http.rs](../../custom/native_core/auth_http.rs) · [apply.py](../../custom/apply.py)

Offline verification covers clean overlay reapplication, the Rust harness
with real workspace crates, shared Dart fixtures, Runner type-checking and
a WinUI adapter smoke test. Live account-server acceptance on all three
renderers remains open. [auth fixtures](../../custom/native_core/auth_fixtures.json) · [registration fixtures](../../custom/native_core/registration_fixtures.json)

### Milestone 3e–3g implementation

- **3e.** On macOS and Windows, the opt-in account service loads the address-book catalog, legacy book, and personal or shared peers and tags. It handles the legacy nested JSON and gzip response, partial newer pulls and endpoint-specific expiry. Dart keeps current-book selection, loading state and model publication. The encrypted cache retains its token check and accepts older files. Native saves also record the API/account scope. [address_book.rs](../../custom/native_core/address_book.rs) · [ab_model_native.dart](../../custom/native_core/ab_model_native.dart)
- **3f.** Rust serializes the address-book HTTP mutations and reads back the book after each attempted edit. It checks the catalog permissions, preserves the personal hash and shared password rules, and reconciles an uncertain write before it accepts another mutation for that book. Dart keeps the edit forms and builds a private draft for legacy whole-book writes. [address_book_write.rs](../../custom/native_core/address_book_write.rs) · [ab_model_native_writes.dart](../../custom/native_core/ab_model_native_writes.dart)
- **3g.** Rust loads accessible groups, users and peers and reads MyDesk's owned-device directory. The owned reader shares URL construction, filtering and platform mapping with the macOS bridge. The Devices sidebar and All Devices page adopt the signed-in snapshots on AppKit, SwiftUI and WinUI when the merged order and presence match the complete Dart report. The active account scope contributes to the Dart context revisions. [directory.rs](../../custom/native_core/directory.rs) · [devices.rs](../../custom/native_core/devices.rs) · [all_devices.rs](../../custom/native_core/all_devices.rs)

Live signed-in acceptance on the three renderers remains.

### Milestone 3 device services

Implemented 3h through 3l on the existing GUI Tokio runtime for macOS and
Windows. The overlay uses the existing Flutter bridge for requests, scoped
replies and invalidations. The Dart models keep producing the same shell
reports and images for AppKit, SwiftUI, WinUI and the Flutter fallback. The
unset and `N` settings select the original Dart HTTP paths.

- **3h.** Rust owns one account event poll and sends topic bumps. Dart
  dispatches invalidations and uses feed health to pace its periodic refreshes.
- **3i.** Rust serializes name reads and writes and publishes the self device's
  hardware details. The synced-name local option retains its account hash and
  name map for older clients. The native path also requires an API hash. On
  the first native run, older cache entries without that hash use local aliases
  until a successful sync.
- **3j.** Rust handles remote image requests and sharing removal. Dart retains
  disk caching, ETag revalidation and image delivery. Foreground removal and
  background publication share a per-user write lock when opted in.
- **3k.** Rust watches the account index while a Dart consumer is subscribed
  and handles disconnect and session-ended requests. Dart retains offline
  filtering, the local self-close mark and the 12 s pending indicator.
- **3l.** Rust submits power commands and reads back queued outcomes. Rust also
  sends wake metadata, job and foreground agent requests. The foreground path
  uses the existing Rust agent's owner lock and HTTP status handling. Dart
  retains availability and wake-attempt presentation, expiry and scheduling.

The fixtures in `custom/native_core` cover the legacy wire and result
contracts. Live acceptance with an authenticated server and both native hosts
remains for the rollout, including a server switch during a poll or mutation,
wallpaper sharing toggles, session disconnect timeout, and wake rate limits.

## Milestone 4 plan

1. **NC-M4a · Assist page.** Project the local device, verification mode, allow-remote switch, setup rows and partner connection form on macOS and Windows. Use the live `ServerModel`, verification and service options, `MdSetupState` and the Dart locale catalog. Preserve the order of the sign-in, macOS permission and service-install rows. Bind the live temporary code at render time and release it when a cover takes over. Keep it out of the revisioned context, action messages and logs. Validate Rust-owned actions against the displayed revision and recheck both Rust and Dart fallback actions against live inputs before dispatching to the existing handlers. Keep the complete Dart page for startup and fallback. Compare all three verification modes and locales, service confirmation, setup changes and a cover arriving during an action on both hosts.
2. **NC-M4b · Service reload notice.** Move availability, run-scoped dismissal and busy state for the macOS notice. Reuse the existing service check and reload operation, including OS authorization, readback and the result toast.
3. **NC-M4c · Incoming banner and expanded view.** Move the count and detailed sessions, elapsed display and collapse state together. Preserve count-only display without disconnect controls, the Windows page-area overlay and the macOS cover. Recheck remote-config permission and the server instance for disconnect-one and disconnect-all, including after a service restart.
4. **NC-M4d · Lock cover.** Move the lock state and unlock form while retaining the existing PIN and system authorization paths. Keep the Windows Flutter lock screen until its native host supports the cover. Verify locked startup, lock precedence over incoming sessions and restoration of the previous page after unlock.

### NC-M4a–d implementation

- **NC-M4a.** AppKit and WinUI consume the same revisioned Assist page. Dart supplies setup, service and verification inputs, and the hosts bind the live temporary code when rendering. Rust validates actions against the displayed revision. Dart rechecks live state before executing service, settings and connection effects.
- **NC-M4b.** AppKit and SwiftUI adopt the Rust notice after comparing it with the Dart card. The existing service check supplies availability. The run-scoped dismissal and reload lifecycle are reflected in each revision. The validated Reload and Later actions use the same model as the Flutter fallback, including the authorization prompt, service readback and result toast.
- **NC-M4c.** Rust projects the compact banner and the detailed or count-only view. macOS retains its full-window overlay and WinUI retains its page-area overlay and sidebar. Timer samples use the displayed revision and update the labels in place. Dart rechecks the live route, remote-config permission and server instance before requesting either disconnect. The existing local IPC still checks the target instance at the server.
- **NC-M4d.** macOS can start the ABI with a lock-cover context alone. The lock takes precedence over incoming sessions and the current route is used again after unlock. The validated Unlock action retains the existing window-parented PIN sheet and system authorization. PINs are outside the revisioned context and action messages. WinUI continues to show the Flutter lock screen.

The full Dart reports and validated fallback actions remain available for all three cuts. HTTP consumers keep their existing requests and scheduling.
Live desktop acceptance remains for flag-off and flag-on startup, the macOS authorization and service-reload outcomes, and incoming transitions and disconnects on both hosts, including a service restart.

## Later milestones

Each cutover is a buildable flag-on slice with an off-path smoke test. Use
both macOS renderers where applicable and compare with the legacy producer
against the same data.

2. **Local peers.** Transfer the Devices sidebar, All Devices and Favorites in separate cuts. Preserve self and duplicate precedence, tips/group preferences, peer-menu/info/rename/delete, never-connected favorites and saved codes. Move local Device Detail and tool order after the lists. Test disabled tools and session launch/focus through the original dispatcher.
3. **Account and signed-in devices.** See the [Milestone 3 plan](#milestone-3-plan).
4. **Assist, sidebar notices and covers.** See the [Milestone 4 plan](#milestone-4-plan).
5. **Settings.** See the [Milestone 5 plan](#milestone-5-plan).
6. **Main-shell cutover.** Move the top bar, menu dispatch, update lifecycle, About and remaining main-window effects. Start the flag-on Swift/Rust main UI independently of Dart home state. Keep a usable legacy bootstrap for recovery and keep the session dispatcher. Verify launch, reopen, deep links, update warnings with active sessions and session-to-main requests before making this path available.

## Milestone 5 plan

Run each cut on AppKit and WinUI with `md-native-core` unset, `N` and `Y`.
Compare against the Dart producer with the same inputs, including live language
changes. Keep the existing Settings channel and Dart fallback during rollout.

1. **M5a · General.** Produce the existing General groups in Rust. Dart supplies
   live service and wake status and the selected language with its choices.
   Autostart, installation, wake locks, window close behavior, wake-agent
   actions and language changes use the existing Dart handlers. Serialize
   General writes with the Settings model and check the remote guard and PIN
   when the queued action runs. Use the existing local store for idle pause
   and single-option IPC with host readback for drag overlay and wallpaper.
   Exercise fixed and unsupported options, rejected writes, rapid edits and
   switching tabs with a pending action.
2. **M5b · Keyboard.** Move shortcut and keyboard-mode state and validated
   writes to their existing stores. Keep the existing recording presentation
   and verify keycaps, normalization, conflicts and reloads in active sessions.
3. **M5c · Security.** Move the shared Settings unlock grant first. Carry over
   Security rows, writes, sheets and alerts with the existing authorization
   rules. Verify fixed and access-mode settings, field revisions and focus,
   PIN relock on close or fallback, and vault join and cancel. Keep secrets
   scoped to the operations that need them.
4. **M5d · Network.** Move Network onto the same grant with its forms and alerts,
   then migrate the legacy SOCKS editor. Verify server and proxy readback,
   field revisions and focus, and Tailscale login and logout.

### M5a–M5d implementation

Keyboard, Security and Network use the Settings channel through the same
Dart-to-Rust bridge as General. AppKit and WinUI receive the existing form
schema. Rust produces the groups, and Dart translates labels from the
existing catalog and binds actions to the rendered tab and revision. The
Dart producer also serves Flutter and supplies the native window's fallback
form. The shared Settings grant ends when its window closes or the producer
falls back. A PIN change invalidates existing authorization. PIN entry,
Touch ID, field focus and presentation use the existing host channels.

- **General.** Rust projects the groups and confirms drag overlay and wallpaper
  writes through native-only IPC requests. Idle pause uses the local store.
  The Dart handlers retain the service, wake, close behavior and locale flows.
- **Keyboard.** Rust reads the two existing chord stores and the user-default
  keyboard mode. A write checks the configuration that produced the displayed
  revision. Local-only chord replacement can update both chord lists in one
  store write. Function changes reload the active shortcut matcher. The
  AppKit and WinUI recording sheet keeps its physical-key and conflict preview.
- **Security.** Rust projects the access-mode and verification rows, commits
  existing Settings options with service readback, and verifies a PIN
  during its check operation. The separate fixed-code prompt grants access
  to its editor. Vault operations use the existing transport, prompts,
  polling and cancellation, with the Settings grant checked at dispatch and
  after prompts. Both hosts can display the native Vault join sheet.
- **Network.** Rust projects the forms and Tailscale status. The shared
  grant protects the server, relay, proxy and Tailscale controls.
  The existing server-config model supplies the
  effective field values and revisions and owns the account and relay HTTP
  operations. HTTPS policy, conditional updates, sign-out ordering and
  readback stay in that model. The native SOCKS sheet reads credentials when
  opened and validates and confirms changes through the host configuration.
  Its Flutter fallback uses the same writer while native Settings owns the
  grant. Tailscale uses the existing worker and its login, vault-key, URL
  and logout flows.

Manual acceptance remains on both desktops with the flag unset, `N` and `Y`.
Exercise active-session shortcut reload, Touch ID and PIN sheets, Vault join
and cancel, draft focus and server/proxy readback, and Tailscale login and
logout in an isolated profile.

## Milestone 6 plan

1. **M6a · Top bar and menus.** Project the title bar and menus through
   ABI v1. Validate selections against the applied revision and route them
   to the current effects until their native replacements are ready. Check
   parity against the Dart report on both hosts.
2. **M6b · Update and About.** Run checks, downloads, cancellation and
   installation through the existing updater. Keep its feed routing,
   verification and background staging semantics, the once-per-version
   prompt, and the active-session warning. Render the update and About
   presentations on both hosts.
3. **M6c · Main effects.** Move the remaining routes, dialogs and platform
   effects off Dart home. Preserve the Milestone 3 endpoint, proxy, auth,
   cache, polling and mutation rules. Reuse the handle from the reconnecting
   Rust UI status task (`check_connect_status_`) and start that task before
   native main attaches. Keep blocking IPC on its existing worker threads.
4. **M6d · Bootstrap.** Initially retain the session-only Flutter
   bootstrap as the owner of the multi-window dispatcher. Route native
   launches, deep links and session-to-main requests through it. Keep
   the existing open-or-focus behavior and consume launch credentials once.
   Start the native main independently, with the legacy main available
   on startup decline or recovery. Verify reopen and active sessions on
   both hosts before switching startup.

The existing MyDesk Dart dictionaries are the locale source. Generate the
Rust catalog in the overlay from those dictionaries and verify lookups
against Dart fixtures, using the effective locale and numbered substitution
rules in the architecture above. Until native startup takes over, the
coexisting producers can use the same translated inputs.

### M6a implementation

AppKit and WinUI compare the title, status, captions and tools against the
Dart report before adopting a Rust revision. SwiftUI shares the same AppKit
top bar. Rust reuses the account-cache projection and validates menu choices
against the controls in that revision. Dart checks the live route, peer and
account before dispatch, and checks again after the remote-config guard
returns. Windows retains its legacy toolbar actions over the page-area
incoming cover. A rejected or unavailable snapshot leaves the Dart report
and its handlers in control.

The fixtures cover all three locales, the split between the Windows title
bar and device header, account visibility, the update badge and positional
peer menus.

### M6b implementation

With `md-native-core=Y`, the main bootstrap activates the Rust update
controller. Its automatic check and session watch use the reconnecting UI
status runtime. The updater's existing blocking commands own the feed,
installer verification, staging and installation. An in-flight download
can be cancelled while those commands are busy. Rust publishes the ready
prompt once for the version and requires the displayed warning revision
to authorize interrupting active sessions. It rechecks sessions before an
unconfirmed install.

Dart translates and presents the Rust state through the existing AppKit
update sheet and the WinUI form sheet. WinUI offers progress, cancellation
and one-step download and restart. About uses the current updater version
with the existing AppKit panel and a WinUI sheet. Flutter can present the
same state if native presentation fails. The unset and `N` options keep
the Dart update lifecycle.

### M6c implementation to date

The opted-in main process starts the reconnecting UI status task before
the native host attaches. Windows calls the optional startup hook after
instance routing. The hook reuses the task's existing lifetime and Tokio
handle. The existing account and update consumers still subscribe when
they are ready. Their HTTP and mutation paths are unchanged.

The Device Detail Copy Device ID menu item now sends a clipboard effect
from the applied top-bar revision. Dart supplies the same formatted ID
used by its fallback. Both hosts check the revision, window and modal
state before writing to the clipboard and showing a localized result.
The existing Dart handler remains available when the native projection
declines or the effect cannot start. The overlay generates the Rust
catalog from both Dart dictionaries. While Flutter home supplies the
effective locale, Rust handles missing keys and numbered substitutions.
[Peer copy fixtures](../../custom/native_core/peer_copy_fixtures.json) · [Locale fixtures](../../custom/native_core/locale_fixtures.json)

In All Devices, the applied Rust revision validates tip dismissal and group
expansion or collapse. Rust writes the same local options as the Flutter page
and requests readback through the existing action reply. Repeated clicks on
one revision request the same stored value. Dart reads the store after
acknowledgement and on subsequent renders, including after a route or modal
change drops an acknowledgement. Its original handlers still write the
preferences when the native projection declines. [Preference fixtures](../../custom/native_core/all_devices_preference_fixtures.json)

The standalone shell opens Profile, login, sign-out, General and Network
Settings, update and About from the native chrome. Profile uses the existing
native page renderer and Dart detail report. The cached account menu comes
from Rust. The same account, Settings and update models handle the effects,
including their authorization, HTTP transport and readback rules. Flutter
dialogs can use the main navigator during standalone startup. Session
requests for login and Network use it as well. The background update prompt
waits until the main window is visible and unlocked, then claims the existing
once-per-version prompt. On macOS the standalone sidebar also renders the
existing service reload notice and keeps its run-scoped dismissal.

Standalone device actions use the existing Dart sheets and models for device
information, renaming, deleting, adding Favorites, saved passwords and tool
order. Wake, power, wallpaper and disconnect keep the scoped Milestone 3
service paths. The standalone shell subscribes to the existing session watch
for sidebar badges and Device Detail. Its subscription ends on recovery.
Incoming-only profiles can reach their policy-specific Settings through the
legacy home. Additional form and dialog migrations and live desktop acceptance
remain for M6c. The M6b updater and About flows still need live acceptance.

### M6d implementation

With `md-native-core=Y`, AppKit and WinUI can render Assist or the lock
cover before Flutter home mounts. The optional ABI v1 startup export projects
the effective locale, live setup and service options, incoming sessions and
lock state into the existing shell schema. It uses a handle-zero reply.
Rust validates Assist actions against the live inputs after Dart checks the
rendered revision. The temporary code is bound only to the visible device
card. The lock takes precedence over incoming sessions, and unlock uses the
existing PIN or system-authorization flow. Incoming-only startup keeps the
local device card and incoming cover and suppresses outgoing launch controls.
Incoming actions carry the displayed revision and recheck the server instance
after the remote-configuration guard returns.

The Flutter main engine attaches a minimal app for plugin, modal and session
dispatch. Native connection requests, command-line launches, links and
multi-window calls use the existing open-or-focus lookup in order. Launch
credentials go only to the requested session, and the dispatcher consumes
cold arguments before any handoff. The same native window is the reopen target.

**Show main window**, a declined attachment, a later host failure or
`--md-legacy-home` brings up legacy home. The dispatcher and navigator survive
an in-process handoff. Incoming-only recovery restores its compact Flutter
layout and honors the persisted lock. The updater, service and wake agent
retain their startup calls. Server-config startup waits for unlock in the
standalone shell so account confirmations cannot cover the lock.

Shared Dart and Rust fixtures cover the startup labels in all three locales.
Live desktop acceptance remains for locked startup and unlock, incoming-only
policy, cold and warm links, reopen, active-session update warnings, and
recovery from a failed native attachment on both hosts.

Unlocked outgoing profiles can open All Devices, Favorites and Device Detail
from the standalone sidebar. The existing Devices, All Devices and Favorites
controllers compare Rust snapshots with the Dart reports on AppKit, SwiftUI and
WinUI. Signed-in lists retain address-book, favorite, recent and owned-device
precedence. If the scoped account directory is still loading, the sidebar and
All Devices can use their Dart reports. Favorites keep saved codes in the
existing connection handler. List actions preserve the double-click handoff
to the detail row's connection and All Devices preference readback.

Device Detail uses the handle-zero startup projection with the current Dart
device capabilities, wallpaper keys, tools and session rows. The hosts stamp
device actions with the rendered revision. Dart rechecks the route, scope and
live report before dispatching. Rust checks the available hero, tool and
disconnect controls and supplies the peer-menu clipboard effect through the
existing title-bar controller. A rejected projection keeps the Dart report.
The startup request carries no saved connection credentials. The legacy
bootstrap remains available from the native toolbar and on attachment failure.
[Startup fixtures](../../custom/native_core/bootstrap_fixtures.json) · [Device Detail](../../custom/native_core/device_detail.rs)
