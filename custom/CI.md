# CC-Remote CI

## 启用工作流

把这两个工作流提交到 `mydesk` 后，在 GitHub 将 `mydesk` 设为默认分支，即可让 `master` 继续作为上游镜像。GitHub 要求手动触发和定时触发的工作流文件位于默认分支。若默认分支仍是 `master`，只把文件推到 `mydesk` 时，手动构建和定时同步都不会启动。包含构建工作流的提交仍可通过标签触发构建。参见 [GitHub 工作流触发事件](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows)。

在仓库 **Settings → Actions → General → Workflow permissions** 启用 **Allow GitHub Actions to create and approve pull requests**。同步使用 GitHub 自动提供的 `GITHUB_TOKEN`。如果仓库规则限制向 `master` 或 `sync/upstream-*` 推送，需允许同步作业执行对应的普通推送。参见 [GitHub Actions 仓库设置](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/enabling-features-for-your-repository/managing-github-actions-settings-for-a-repository)。

## 服务器变量

内置服务器由仓库的 Actions **变量**（不是 Secrets）决定，位置是 **Settings → Secrets and variables → Actions → Variables**。这些值会写进安装包，本身不保密。fork 后改成自己的部署即可，不需要改代码。

| 变量 | 示例 | 说明 |
| --- | --- | --- |
| `MYDESK_RENDEZVOUS_SERVER` | `hbbs.example.com` | 内置 ID 服务器（hbbs），可带端口，默认 21116 |
| `MYDESK_RS_PUB_KEY` | `AbC…=` | hbbs 的公钥（服务器上的 `id_ed25519.pub`），必须和上一项一起设置 |
| `MYDESK_API_SERVER` | `https://api.example.com` | 账号与同步服务（`mydesk-server`） |

- 三项都不设：安装包不内置任何服务器，用户首次打开时在「服务器设置」里自己填写，也不会回落到 RustDesk 公共服务器。
- 只设 ID 服务器或只设公钥：构建直接报错，防止连接到被冒充的服务器。
- 中继服务器不内置，由用户自行部署并在设置中填写，登录后随账号同步到其他设备。
- 本机构建读取 `docs/server.env`（不在仓库内），变量名与上表相同。
- 设置了内置 ID 服务器和账号服务器时，内置 hbbs 开启账号门禁：发起端和被控端都必须登录。已填写自建 ID 服务器的设备不受影响。
- 用户设置中 `mydesk-use-public-server=N` 可停用内置 ID 服务器。

可以用 GitHub CLI 设置：

```bash
gh variable set MYDESK_RENDEZVOUS_SERVER --body hbbs.example.com
gh variable set MYDESK_RS_PUB_KEY --body 'AbC…='
gh variable set MYDESK_API_SERVER --body https://api.example.com
```

## 构建 Secrets

| 名称 | 示例格式 | 必填？ |
| --- | --- | --- |
| `MACOS_SIGN_P12_BASE64` | 包含签名证书及其私钥的 `.p12`，以 Base64 编码 | 启用 macOS 固定签名时必填 |
| `MACOS_SIGN_P12_PASSWORD` | 导出 `.p12` 时设置的密码 | 启用 macOS 固定签名时必填 |
| `MACOS_SIGN_IDENTITY` | `CC-Remote Signing` | 可选，默认为 `CC-Remote Signing` |

旧的 `MYDESK_RELAY_SERVER` 和 `MYDESK_ARTIFACT_PASSWORD` 已不再使用。

### 一次性配置 macOS 签名

1. 在 macOS 钥匙串访问的证书助理中创建名为 `CC-Remote Signing` 的自签名根证书，证书类型选 **代码签名**。将证书和私钥一起导出为带密码的 `.p12`，保留安全备份。后续版本须复用同一张证书，重新签发同名证书也会改变指纹。参见 [Apple 代码签名指南](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/Procedures/Procedures.html)。
2. 在仓库 **Settings → Secrets and variables → Actions** 中设置上述两个必填 secrets。可在 macOS 用 `base64 -i signing.p12 | pbcopy` 复制编码后的内容。若使用不同的证书名称，另设 `MACOS_SIGN_IDENTITY`。
3. 运行一次 **CC-Remote build**，在 macOS 签名步骤确认日志中的 designated requirement 包含 `certificate leaf = H"…"`，之后的版本应显示相同指纹。缺少任一必填 secret 时，CI 会警告并使用 ad-hoc 签名。
4. 本机需要固定签名时，导入同一份 `.p12`，将钥匙串加入搜索列表并解锁，然后设定 `MYDESK_SIGN_IDENTITY="CC-Remote Signing"` 后运行 `build-macos-local.sh`。若 macOS 拒绝使用自签名证书，在钥匙串访问中为该证书设置代码签名信任。未设定名称或找不到对应身份时，本机使用 ad-hoc 签名。

从 ad-hoc 版切换到固定签名版时，macOS 可能要求重新授予屏幕录制、辅助功能与输入监控权限。安装固定签名版后，应用内更新要求相同的签名证书。自签名构建仍受 Gatekeeper 的分发限制。

## 构建与下载

- 手动构建时，打开 **Actions → CC-Remote build → Run workflow**，选择 `mydesk`。勾选 **Publish a GitHub Release** 时，同时发布三个平台的安装包、SHA-256 校验文件和 `latest.json`。
- Release 标签使用 `v<版本>-b<构建号>`，例如 `v1.5.3-b12`。推送这种标签时，版本必须与 `Cargo.toml` 相符，三个平台和发版作业统一使用标签中的构建号。手动触发时使用工作流运行编号。应用与 `latest.json` 的版本仍为 `1.5.3+12`，文件名使用 `1.5.3-12`，下载链接使用新标签。
- 平台作业全部成功后，发版作业在草稿中上传三份安装包和校验文件，最后上传 `latest.json`，核对资产大小后再公开。重跑时复用同一标签并覆盖资产。已发布的同标签版本会先转为草稿，较旧的构建不会取代较新的 Latest。此流程要求仓库允许编辑发布资产。
- 仍使用旧版标签校验的客户端需手动安装一次支持新格式的版本。
- 打开成功运行的页面，在 **Artifacts** 下载对应平台的产物，解开外层 ZIP 即得安装包。产物保留 **7 天**。macOS 应用包按上述配置签名，Windows MSI 未签名，Linux `.deb` 在 Ubuntu 22.04 上原生构建。

| 平台 | 文件名 |
| --- | --- |
| macOS arm64 | `CC-Remote-<ver>-aarch64.dmg` |
| Windows x64 | `CC-Remote-<ver>-x86_64-windows.msi` |
| Linux x64 | `CC-Remote-<ver>-x86_64-linux.deb` |

## 上游同步

**CC-Remote upstream sync** 每周一 03:23 UTC（台北时间 11:23）运行，也可以在 **Actions** 手动触发。它先把 `master` 快进到 `rustdesk/rustdesk` 的 `master`，再尝试将该提交合入从 `mydesk` 创建的 `sync/upstream-<UTC 时间戳>`。如果 `mydesk` 已包含该提交，流程结束。合并干净且定制锚点检查通过后，工作流推送同步分支并创建目标为 `mydesk` 的 PR。审核时用 **Create a merge commit** 合并 PR，以保留上游提交的祖先关系。

同步遇到以下问题时会报告失败，并更新对应的同名开放 Issue。修好后关闭 Issue。若该问题再次发生，流程会创建新的 Issue。

- **Upstream sync conflict**。Issue 列出冲突文件。以最新的 `origin/mydesk` 创建修复分支，把更新后的 `origin/master` 合进来，解决冲突并更新子模块。在 macOS 上执行 `python3 custom/apply.py --check`，再向 `mydesk` 提交修复 PR。
- **Overlay anchors drifted after upstream sync**。Issue 包含检查的标准错误。在独立 macOS checkout 合入最新的 `origin/master` 并递归更新子模块，按报错调整 `custom/apply.py` 的匹配文本、次数或资源指纹。用 `python3 custom/apply.py --check` 复查。随后向 `mydesk` 提交修复 PR。
- **镜像无法快进或推送失败**。从运行日志检查分支历史、`GITHUB_TOKEN` 权限和分支规则。如果只有创建 PR 失败，可从已推送的同步分支手动创建 PR。
