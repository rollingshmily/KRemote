# KRemote 更新与维护

[返回使用说明](../README.md) · [下载正式版](https://github.com/rollingshmily/Kremote/releases/latest) · [中文更新记录](../CHANGELOG.md)

## 备份和回退

手动升级前，先退出 KOReader，把以下文件和目录复制到电脑上。

| Kindle 上的位置 | 里面有什么 |
| --- | --- |
| `koreader/plugins/kremote.koplugin/` | 当前版本的插件程序 |
| `koreader/settings/kremote/` | 配置、服务密钥和遥控器配对信息 |
| `koreader/settings/kremote.lua`（如有） | 插件界面设置 |

安装新版时只替换程序目录，保留设置。备份中可能有密钥，请妥善保管。反馈问题时，请勿上传个人配置、配对文件、录音或含有隐私的日志。

在线更新会将上一版程序保存在 `koreader/plugins/kremote.koplugin.previous`。要换回上一版，先退出 KOReader，把当前的 `kremote.koplugin` 移到电脑上，再将 `kremote.koplugin.previous` 改名为 `kremote.koplugin`，最后重启 KOReader。手动更新的用户可以直接放回之前备份的程序目录。

换回旧程序不会还原个人设置。如果旧版读不了新版的配置，先另存当前设置，再从升级前的备份恢复。

## 私有仓库的在线更新

Kindle 无法沿用电脑浏览器的 GitHub 登录状态。如果只偶尔升级，用电脑下载并通过 USB 安装最简单。想直接在 Kindle 上更新，可以给它单独配置一个只读令牌。

1. 在 GitHub 的个人设置中打开 **Developer settings → Personal access tokens → Fine-grained tokens**，创建一个有到期时间的令牌。
2. 在 **Repository access** 中选 **Only select repositories**，只选 `rollingshmily/Kremote`。将仓库的 **Contents** 权限设为 **Read-only**，保留 GitHub 默认要求的只读权限即可。
3. 用纯文本编辑器把令牌保存为一行，文件名为 `github.token`。放到 Kindle 的 `koreader/settings/kremote/` 下，确认文件名没有多出 `.txt`。
4. 安全弹出 Kindle，拔线，连上 Wi-Fi。在 KRemote 面板点「检查更新」。

**任何能读取 Kindle 存储的人都能看到这个令牌。** 请勿使用账号密码或有写入权限的令牌，也不要把文件放进插件目录。如果设备丢失，请在 GitHub 撤销令牌。仓库转为公开后，在线更新无需令牌，届时请删除设备上的文件，并在 GitHub 撤销令牌。

## 校验安装包

在线更新只检查正式版，下载和安装前会核对 SHA-256。手动安装时，可以从同一条 Release 下载 ZIP 和同名的 `.zip.sha256` 文件，放在同一目录。在该目录打开终端，以 v0.6.5 为例运行以下命令。

```sh
shasum -a 256 -c Kindle_KRemote_KOReader_v0.6.5.zip.sha256
```

看到文件名后显示 `OK` 即可解压。如果校验失败，请重新下载并检查两个文件的版本号是否一致。GitHub 自动生成的 Source code 压缩包不包含编译好的程序。

## 构建和发布

准备 Go 1.22 或更高版本、Python 3、LuaJIT 和 POSIX shell。在仓库根目录执行 `sh build.sh`，脚本会运行 Go 竞态测试、交叉编译 ARMv7 程序、检查 Lua 语法和界面布局，并生成安装包和校验文件。

发布时，先在 [CHANGELOG.md](../CHANGELOG.md) 顶部增加 `## vX.Y.Z`，写清楚用户能感受到的变化和升级时要注意的事。然后同步版本号并在本地构建。以下以 v0.6.6 为例。

```sh
python3 scripts/release.py bump 0.6.6
sh build.sh
```

将版本文件、源代码和更新记录一并提交到 `main`。当 `koreader/kremote.koplugin/_meta.lua` 发生变化时，[GitHub Actions](../.github/workflows/release.yml) 会自动测试、打包、创建标签，并将对应版本的中文说明、安装包和校验文件发布到 Release。

也可以在 Actions 中选择「KRemote 中文发版」，从 `main` 手动运行。工作流使用 GitHub 提供的令牌，无需另配个人令牌。已发布的版本不会被覆盖。
