# MyDesk CI

## 启用工作流

把这两个工作流提交到 `mydesk` 后，在 GitHub 将 `mydesk` 设为默认分支，即可让 `master` 继续作为上游镜像。GitHub 要求手动触发和定时触发的工作流文件位于默认分支。若默认分支仍是 `master`，只把文件推到 `mydesk` 时，手动构建和定时同步都不会启动。包含构建工作流的提交仍可通过标签触发构建。参见 [GitHub 工作流触发事件](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows)。

在仓库 **Settings → Actions → General → Workflow permissions** 启用 **Allow GitHub Actions to create and approve pull requests**。同步使用 GitHub 自动提供的 `GITHUB_TOKEN`。如果仓库规则限制向 `master` 或 `sync/upstream-*` 推送，需允许同步作业执行对应的普通推送。参见 [GitHub Actions 仓库设置](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/enabling-features-for-your-repository/managing-github-actions-settings-for-a-repository)。

## 构建 Secrets

在 **Settings → Secrets and variables → Actions** 创建所需的 Repository secrets。

| 名称 | 示例格式 | 必填？ |
| --- | --- | --- |
| `MYDESK_RENDEZVOUS_SERVER` | `rendezvous.example.invalid:21116` | 可选，默认 ID 服务器 |
| `MYDESK_RELAY_SERVER` | `relay.example.invalid:21117` | 可选，默认中继服务器 |
| `MYDESK_API_SERVER` | `https://api.example.invalid` | 可选，API 服务器回退地址 |
| `MYDESK_RS_PUB_KEY` | `FAKE_KEY_FOR_TEST` | 可选，服务器公钥 |
| `MYDESK_ARTIFACT_PASSWORD` | 密码管理器生成的长随机密码 | 注入上述任意一项时必填 |

## 构建与下载

- 手动构建时，打开 **Actions → MyDesk build → Run workflow**，选择 `mydesk`。勾选 `with_server`（默认）会读取已设置的服务器 Secrets，取消勾选则只应用品牌定制。
- 推送形如 `mydesk-v1.5.3` 的标签会自动构建，标签应指向包含该工作流的 MyDesk 提交。标签构建始终读取已设置的服务器 Secrets。
- 打开成功运行的页面，在 **Artifacts** 下载对应平台的 MyDesk 产物。产物保留 **7 天**，文件名中的版本来自 `Cargo.toml` 的 `[package].version`。macOS 应用包使用临时签名（ad-hoc），Windows MSI 未签名，Linux `.deb` 在 Ubuntu 22.04 上原生构建。
- 解开 GitHub 下载的外层 ZIP。只应用品牌定制时即可得到安装包。启用 `with_server` 但四项服务器 Secrets 全空时，也使用这一列的文件名。

| 平台 | 仅品牌定制 | 注入任意服务器配置 |
| --- | --- | --- |
| macOS arm64 | `MyDesk-<ver>-unconfigured-aarch64.dmg` | `MyDesk-<ver>-aarch64.7z` |
| Windows x64 | `MyDesk-<ver>-unconfigured-x86_64-windows.msi` | `MyDesk-<ver>-x86_64-windows.7z` |
| Linux x64 | `MyDesk-<ver>-unconfigured-x86_64-linux.deb` | `MyDesk-<ver>-x86_64-linux.7z` |

注入构建的 7z 内含对应的 `.dmg`、`.msi` 或 `.deb`，安装包与归档同名，仅扩展名不同。Windows 可用 7-Zip 的图形界面解压。用命令行时，在归档所在目录执行对应平台的命令，把 `<ver>` 换成实际版本，并在提示时输入 `MYDESK_ARTIFACT_PASSWORD`。macOS 可用 `brew install sevenzip` 安装 `7zz`。Ubuntu 22.04 可用 `sudo apt install p7zip-full` 安装 `7z`。

```sh
7zz x 'MyDesk-<ver>-aarch64.7z'
7z x 'MyDesk-<ver>-x86_64-windows.7z'
7z x 'MyDesk-<ver>-x86_64-linux.7z'
```

公开仓库的访问者可以下载加密包。7z 使用 AES-256 加密包内的文件和文件名，密码应通过私密渠道分享。解密后的安装包包含已注入的服务器配置。

## 上游同步

**MyDesk upstream sync** 每周一 03:23 UTC（台北时间 11:23）运行，也可以在 **Actions** 手动触发。它先把 `master` 快进到 `rustdesk/rustdesk` 的 `master`，再尝试将该提交合入从 `mydesk` 创建的 `sync/upstream-<UTC 时间戳>`。如果 `mydesk` 已包含该提交，流程结束。合并干净且定制锚点检查通过后，工作流推送同步分支并创建目标为 `mydesk` 的 PR。审核时用 **Create a merge commit** 合并 PR，以保留上游提交的祖先关系。

同步遇到以下问题时会报告失败，并更新对应的同名开放 Issue。修好后关闭 Issue。若该问题再次发生，流程会创建新的 Issue。

- **Upstream sync conflict**。Issue 列出冲突文件。以最新的 `origin/mydesk` 创建修复分支，把更新后的 `origin/master` 合进来，解决冲突并更新子模块。在 macOS 上执行 `python3 custom/apply.py --check`，再向 `mydesk` 提交修复 PR。
- **Overlay anchors drifted after upstream sync**。Issue 包含检查的标准错误。在独立 macOS checkout 合入最新的 `origin/master` 并递归更新子模块，按报错调整 `custom/apply.py` 的匹配文本、次数或资源指纹。用 `python3 custom/apply.py --check` 复查。若变动涉及服务器锚点，可用构建 Secrets 表中的占位值作为对应环境变量再跑一次，随后向 `mydesk` 提交修复 PR。
- **镜像无法快进或推送失败**。从运行日志检查分支历史、`GITHUB_TOKEN` 权限和分支规则。如果只有创建 PR 失败，可从已推送的同步分支手动创建 PR。
