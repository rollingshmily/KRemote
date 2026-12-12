# KRemote

KRemote 让 Kindle 上的 KOReader 支持蓝牙遥控翻页、语音输入和阅读问答。主要适配已越狱的 Kindle Paperwhite 6（MediaTek 平台，固件 5.17）与 Google Chromecast Voice Remote G9N9N。其他机型和兼容遥控器的功能以实测为准。

[下载正式版](https://github.com/rollingshmily/Kremote/releases/latest) · [中文更新记录](CHANGELOG.md) · [协议与架构](docs/PROTOCOL.md)

## 安装和配对

1. 在 Releases 下载 `Kindle_KRemote_KOReader_vX.Y.Z.zip` 和同名 `.sha256`。解压前可在下载目录执行 `shasum -a 256 -c 文件名.zip.sha256`。GitHub 自动生成的 Source code 压缩包没有可执行文件。
2. 退出 KOReader，备份旧插件和 `koreader/settings/kremote/`。把解压出来的 `kremote.koplugin` 放入 Kindle 的 `koreader/plugins/`，确认目录下直接包含 `main.lua`。
3. 重启 KOReader，打开「工具 → KRemote 遥控语音」，启动服务。插件会接管蓝牙，可能影响系统蓝牙音频设备。
4. 同时按住遥控器返回键和主页键约 3 秒，指示灯闪烁时点击「扫描配对」，选中设备并连接。

## 日常使用

- **按键映射**可在遥控器图上选择实体按键，分别配置单击与支持的长按动作。也可切换到列表。
- **语音识别**可配置硅基流动、Groq、OpenAI 或局域网 Whisper。先在「语音实测」确认硬件能力。部分兼容款仅支持按住说话，松手识别。
- **阅读问答**支持解读本页、翻译选段、连续追问与保存批注。在输入框内可直接语音输入。
- 语音识别服务会收到录音，AI 服务可能收到问题、选段、页面文字或批注。请按自己的隐私需求选择服务。不要上传个人配置、配对文件、录音和含有隐私的日志。

## 更新和回退

从 v0.6.4 及更早版本升级时，需手动安装一次带更新功能的版本。以后在面板顶部点击「检查更新」，阅读中文说明并确认。插件只检查正式版，下载和安装前分别核对 GitHub 资产的 SHA-256。请确保 Wi-Fi 可用，安装时不要连接 USB 存储或断电。完成后重启 KOReader。

公开仓库无需令牌。仓库私有时，可选择手动更新，或在 GitHub 创建仅限此仓库、Contents 只读、有到期时间的细粒度令牌。把令牌作为单行文本保存在 Kindle 的 `koreader/settings/kremote/github.token`，任何能访问该存储的人都能读取它。请勿使用账号密码或写入权限令牌。不要把它放入插件目录。转公开后删除该文件并撤销令牌。

个人设置保存在 `koreader/settings/kremote/`。在线更新保留上一版程序目录 `koreader/plugins/kremote.koplugin.previous`。若需回退，先退出 KOReader，将当前插件移出插件目录，再把备份改回 `kremote.koplugin`。备份只包含程序，不能还原新版对个人设置格式的变更。

## 构建和发布

开发依赖为 Go 1.22 或更高版本、Python 3、LuaJIT 和 POSIX shell。在仓库根目录运行 `sh build.sh`，执行 Go 竞态测试、Lua 界面测试、ARMv7 交叉编译，产出安装包与校验文件。

发布新版本时，先在 `CHANGELOG.md` 顶部写入对应的 `## vX.Y.Z` 和简短中文说明，再执行以下命令，版本号按实际情况替换。

```sh
python3 scripts/release.py bump 0.6.6
sh build.sh
```

将版本文件、源代码和更新记录一并提交到 main。GitHub Actions 会在插件元数据变更时测试、创建标签并发布 Release。也可在 Actions 手动运行「KRemote 中文发版」。工作流拒绝覆盖已发布版本，不需要额外配置个人令牌。

## 版权与许可

Copyright © 2026 rollingshmily。KRemote 采用 [GNU AGPL 第 3 版](LICENSE)（AGPL-3.0-only）。第三方声明见 [COPYRIGHT](COPYRIGHT)。
