# KRemote · 在 Kindle 上翻页、提问、记笔记

书读了一半，隔了几天才捡起来，想不起上次读到哪儿了？打开「工具 → 阅读 AI → 前情提要」。遇到记不清的人名，长按它，在词典里点「X-Ray」。**这些操作都可以直接点屏幕，不用遥控器。**

KRemote 也能让 Chromecast 遥控器变成 Kindle 的翻页器。把 Kindle 放在支架上，按右键翻页，用音量键调亮度。读到喜欢的一句话，还可以用遥控器选中它，把想法说出来，存成书里的批注。

这是一款 **KOReader 插件**，需要一台已越狱并装好 KOReader 的 Kindle。翻页、调亮度和画线只用蓝牙，**不用连 Wi-Fi，也不用申请 API 密钥**。

[下载最新版](https://github.com/rollingshmily/Kremote/releases/latest) · [查看更新记录](CHANGELOG.md) · [已有旧版，怎么升级？](#更新插件)

<p align="center">
  <img src="docs/images/remote.png" width="30%" alt="按键映射，点遥控器上的按键就能改功能">
  <img src="docs/images/selection.png" width="34%" alt="选中书里的一段话后，可以画线、记想法或提问">
  <img src="docs/images/chat.png" width="32%" alt="针对选段追问，把回答存为这段话的批注">
</p>

<p align="center">按键设置 · 选中书里的句子 · 针对这句话追问（书摘和回答为演示内容）</p>

## 安装到 Kindle

目前主要适配 **Kindle Paperwhite 6**（联发科平台，固件 5.17）和 **Google Chromecast 语音遥控器 G9N9N**。其他 Kindle 型号还需要实测。如果你用的是外形相同的兼容款，建议先试一下麦克风。有些型号能翻页，却不能录音。

1. **下载安装包。** 打开[下载页](https://github.com/rollingshmily/Kremote/releases/latest)，在 **Assets** 里选文件名以 `Kindle_KRemote_KOReader_` 开头的 `.zip`。解压后会看到一个叫 `kremote.koplugin` 的文件夹。
2. **把插件放进 Kindle。** 退出 KOReader，用 USB 线连接电脑。把整个 `kremote.koplugin` 文件夹复制到 Kindle 的 `koreader/plugins/` 里。安全弹出 Kindle，拔线，再打开 KOReader。
找不到 KRemote 菜单？在电脑上检查一下，文件路径应该是 `koreader/plugins/kremote.koplugin/main.lua`。解压时很容易多套一层文件夹。

## 不用遥控器，直接在书里提问

打开一本书，点顶部菜单里的「工具 → 阅读 AI」。第一次用，先连上 Wi-Fi，在「AI 设置」里选好模型、填好密钥，点「测连通」。已经在 KRemote 配过模型的话，可以直接用。蓝牙服务可以一直关着。

<img src="docs/images/reading.png" width="45%" alt="阅读 AI 菜单"> <img src="docs/images/ask.png" width="45%" alt="选中文字后点问 AI 的菜单">

- **没读懂这一页**，点「提问」，用屏幕键盘输入问题。想接着聊，点回答下方的「继续追问」。
- **只想问某一句**，用手指选中文字，点「问 AI」。你可以自己问，也可以直接选解读或翻译。点「存为该段批注」，下次读到这句话就能看到回答。
- **忘了人物关系**，点「X-Ray」。想接着上次的情节往下读，点「前情提要」。两者会把当前页和部分前文摘录发给你选的 AI 服务。摘录并不完整，模型也可能说错或剧透。
- **读完想整理笔记**，点「整理批注」。在「更多工具」里还能保存常用问题，或者打开隔天续读提醒。提醒默认关闭，打开后也要点确认才会发起回顾。

之前给 AI Assistant 绑过提问、X-Ray 或前情提要手势？停用它并重启 KOReader 后，KRemote 会接着用这些手势。模型和密钥仍以 KRemote 的设置为准。

### 换字体

点 KRemote 主面板顶部的「外观」，或从「阅读 AI → 更多工具 → 外观」进入。

- **界面字体**用于主面板、按键说明、菜单和弹窗，默认跟随 KOReader。
- **AI 正文字体**默认跟随阅读字体，可以单独换字体和调字号。两项设置互不影响，也不会改变书籍排版。
- 两个字体列表都会优先显示 Kindle 的 `fonts/` 里自己放的字体，接着列出 KOReader 的本地字体。同一字体有多个字重时，可以按文件分别选择。
- **下载开源字体**里可以按需下载以下八款字体。文泉驿微米黑按 Apache 2.0 许可提供，其余七款采用 SIL OFL 1.1。KRemote 会校验字体和许可文件，直接保存到 `koreader/fonts/`，不覆盖同名文件。

| 字体 | 下载量（约） |
| --- | ---: |
| [霞鹜文楷](https://github.com/lxgw/LxgwWenKai/releases/tag/v1.530) | 26 MB |
| [Noto 宋体（简中）](https://github.com/notofonts/noto-cjk/releases/tag/Serif2.003) | 25 MB |
| [朱雀仿宋（预览版）](https://github.com/TrionesType/zhuque/releases/tag/v0.212) | 6 MB |
| [霞鹜文楷屏幕阅读版](https://github.com/lxgw/LxgwWenKai-Screen/releases/tag/v1.530) | 26 MB |
| [思源黑体（简中）](https://github.com/adobe-fonts/source-han-sans) | 17 MB |
| [文泉驿微米黑](https://packages.debian.org/sid/fonts-wqy-microhei) | 2.4 MB |
| [得意黑（Smiley Sans，斜体）](https://github.com/atelier-anchor/smiley-sans/releases/tag/v2.0.1) | 6 MB |
| [更纱黑体 UI SC（简体中文，常规字重）](https://github.com/be5invis/Sarasa-Gothic/releases/tag/v1.0.44) | 12 MB |

下载后，回到「外观」选择要用在哪儿。若 KOReader 的书籍字体列表尚未显示新字体，重启 KOReader 即可。选用的字体被移除后，KRemote 会回到默认字体。

**想用其他字体？** 可以去厂商官网获取[阿里巴巴普惠体](https://www.alibabafonts.com/)、[OPPO Sans](https://www.coloros.com/article/A00000074/) 或 [HarmonyOS Sans](https://developer.huawei.com/consumer/cn/design/resource/)。请先查看随包许可。把解压后的常规字重文件（`.ttf` 或 `.otf`）放进 `koreader/fonts/`，重启 KOReader，再到「外观」选择已识别的字体。KRemote 不分发这三款字体。

## 连上遥控器，试试翻页

1. **让 Kindle 找到遥控器。** 在 KOReader 顶部菜单打开「工具 → KRemote 遥控语音」，点「启动服务」。同时按住遥控器上的**返回键和主页键**约 3 秒，等指示灯闪烁，再点屏幕上的「扫描配对」。
2. **翻一页试试。** 在扫描结果里找到 `Chromecast Remote`，点「配对连接」。看到「已连接」后，关掉面板，打开一本书。按 **→** 翻到下一页，再按 **←** 翻回来。

平时用 Kindle 听书的话，请留意 KRemote 运行时会接管蓝牙，可能影响蓝牙耳机的连接。

## 读书时，哪些键最有用？

下面是首次安装的默认按键。升级会保留你原来的映射，包括主动留空的按键。

| 按键 | 单击 | 长按 |
| --- | --- | --- |
| ← / → | 上一页 / 下一页 | — |
| ↑ / ↓ | 本页上一条 / 下一条划线或想法 | — |
| 音量 − / ＋ | 调暗 / 调亮前光 | 减少 / 增加暖光 |
| 主页键（小房子） | 开关前光 | — |
| OK | 打开主菜单，在弹窗里确认 | 清除屏幕残影 |
| 返回键 | 返回或关闭弹窗 | — |
| 静音键 | 打开章节目录 | 查看书籍简介 |
| YouTube | 添加或移除本页书签 | — |
| Netflix | 打开章节目录 | — |
| 信源 / 星号键 | 添加或移除本页书签 | 截屏 |
| 电源键 | 打开主菜单 | 休眠锁屏 |

习惯用下键翻页？打开「按键映射」，选「单击」，点遥控器图上的 **↓**，再选「翻页与跳转 → 下一页」。想给长按安排另一个功能，就切到「长按」再选一次。

## 读到喜欢的一句话，怎么画线？

先在「按键映射」里给选句安排一个按键。例如，切到「长按」，点主页键，选「书签与批注 → 开关遥控光标选词 / 选句」。回到书里，长按主页键就会选中一句话。这时方向键用来选文字。

- 按 **↑ / ↓** 找到想画线的那一句。
- 还想多选一句，就按 **→**。多选了就按 **←** 收回来一句。
- 按 **OK**，选「直接划线保存」。想退出选句，按返回键。

如果你已经配好了语音，也可以在按 OK 后选「划线并语音记想法」。按住语音键说出你的想法，松开后，识别出的文字会记在这段划线旁边。

## 用遥控器说话，怎么记笔记和提问？

先让 Kindle 连上 Wi-Fi。**只想把说的话变成文字，配好语音识别就够了。** 想让 AI 回答问题，再设置「AI 对话」。

### 先试试麦克风

打开「语音识别」，选择你用的服务（硅基流动、Groq、OpenAI 等），点「填写密钥」，填入对应的 API 密钥。也可以连接自己在局域网里搭建的 Whisper 服务。

点面板底部的「语音实测」。按住遥控器上**带四个圆点的黑色按钮**，说一句话再松开，看看屏幕上显示的文字对不对。部分兼容款只支持按住说话，不能单击免提。

打开书内搜索框，按住语音键说一个人名。松手后，人名就会填进搜索框。写批注时也可以这样用。

### 选中一段话，问问 AI

打开「AI 对话」，点「编辑」或「+ 新增」，选好服务和模型，填好密钥，保存后点「测连通」。回到书里，用上面设置的选句键选中一段话，直接按住语音键提问。

> 那年冬天，渡口最后一班船开走了，守灯人仍旧把岸边的灯一盏一盏点亮。

读到这句，可以问“船都开走了，他为什么还要点灯？”看完回答，再按语音键追问“如果删掉‘一盏一盏’，读起来有什么不同？”

想把这段回答留在书里，就点「存为该段批注」。

**哪些内容会发出去？** 语音识别服务会收到录音。向 AI 提问时，你选用的 AI 服务可能会收到问题、选中的段落、本页文字或批注。

## 更新插件

- **v0.6.4 及更早版本**需要手动升级一次。退出 KOReader，备份设置，把旧的 `kremote.koplugin` 文件夹移到电脑上，再按上面的安装步骤放入新版。
- **从 v0.6.5 起**，连上 Wi-Fi，点 KRemote 面板顶部的「检查更新」。看完中文更新说明，点「下载并安装」，完成后重启 KOReader。安装期间请保持供电，不要连接 USB 存储。

**仓库私有期间，Kindle 需要单独授权才能在线更新。** 你可以[给 Kindle 配置只读权限](docs/MAINTENANCE.md#私有仓库的在线更新)，也可以继续用电脑下载，接 USB 线手动升级。

[备份与回退](docs/MAINTENANCE.md#备份和回退) · [构建与发版](docs/MAINTENANCE.md#构建和发布) · [通信协议](docs/PROTOCOL.md)

© 2026 rollingshmily · [GNU AGPL v3.0](LICENSE)（AGPL-3.0-only）· [第三方版权声明](COPYRIGHT)
