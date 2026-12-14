# KRemote 语音识别 API 申请指南

适用于 KRemote v0.10.5 · 中国大陆账号 · 2026 年 12 月 14 日核对

**只需选一家。** 想先试用遥控器查词、写批注，可以从默认的硅基流动开始。各平台额度和计费规则可能调整，使用前请在自己的控制台确认余量、有效期和后付费状态。

在 KOReader 打开 **KRemote → 语音识别 → 识别服务**，选好平台后点「填写密钥」。已配置过的服务点「修改密钥」。阅读 AI 在「AI 对话」里独立配置。

**用手机粘贴密钥。** 点选密钥字段，在标题旁点「远程输入」。用同一可信 Wi-Fi 下的手机扫码，或用电脑打开弹窗中的网址。默认免码，粘贴并发送后密钥直接填入当前字段，检查后在 Kindle 上保存。[详细步骤](../README.md#用手机或电脑给-kindle-打字)

## 查看剩余额度

在「语音识别」点服务名旁的**额度说明**。这里显示当前模型的公开规则。点「控制台二维码」用手机扫码，登录对应账号查看实际余量。二维码只包含平台公开网址。若手机端不支持，请在电脑上打开下表中的控制台。使用自定义接口时，请向实际服务商查询。

| 平台 | 去哪里查 |
|---|---|
| [豆包](https://console.volcengine.com/speech/app) | 在对应项目的「开通管理」看试用余量，在「我的资源」看资源包。可设置[余量预警](https://docs.volcengine.com/docs/doubao-voice/service-usage?lang=zh)。 |
| [阿里云百炼](https://bailian.console.aliyun.com/cn-beijing/costing-balance/free-quota) | 按模型 ID 查剩余额度、到期日及用完即停状态。 |
| [腾讯云](https://console.cloud.tencent.com/asr) | 在「资源包管理」分别查一句话识别、极速版和实时识别，支持[余量提醒](https://cloud.tencent.com/document/product/1093/90418)。 |
| [讯飞](https://console.xfyun.cn/) | 选择对应应用的语音听写（流式版），核对套餐、用量和授权日期。 |
| [硅基流动](https://cloud.siliconflow.cn/) | 在控制台查余额、账单。模型是否免费以[价格页](https://www.siliconflow.cn/pricing)为准。旧版 [`/user/info` 接口已停用](https://docs.siliconflow.cn/docs/release-notes/overview)。 |

百炼用户还可以在电脑上通过[官方 CLI 登录控制台](https://help.aliyun.com/zh/model-studio/cli/installation)，再用[免费额度查询命令](https://help.aliyun.com/zh/model-studio/cli/usage-quota)一次查看五个模型。只配置语音 API Key 不能执行这项查询。

```sh
bl usage free --model qwen-audio-3.1-asr-flash,qwen-audio-3.1-asr-flash-streaming,qwen3-asr-flash,qwen3-asr-flash-realtime,paraformer-realtime-v2
```

## 1. 豆包

1. 注册火山引擎并完成实名认证。按[新版控制台指引](https://docs.volcengine.com/docs/doubao-voice/quick-start-new-console?lang=zh)进入豆包语音，确认当前项目已开通**流式语音识别模型 2.0（小时版）**。
2. 在同一项目的 [API 管理](https://console.volcengine.com/speech/new/setting/apikeys?projectName=default)创建并复制 **API Key**。插件里的资源 ID 保持 `volc.seedasr.sauc.duration`。

豆包会边录边传。请用豆包语音新版密钥，别填火山方舟密钥或旧版 Access Token。新用户首次开通后可在「开通管理」查看试用额度，**用完可能自动转后付费**。[计费说明](https://docs.volcengine.com/docs/doubao-voice/billing-overview?lang=zh)

## 2. 阿里云百炼

1. 开通百炼，进入[华北 2（北京）API Key 页面](https://bailian.console.aliyun.com/cn-beijing/model/settings/api-key)，选择默认业务空间，创建并立即保存 **API Key**。插件默认使用北京接口，其他地域的密钥不能混用。[密钥说明](https://help.aliyun.com/zh/model-studio/get-api-key)
2. 在[免费额度](https://bailian.console.aliyun.com/cn-beijing/costing-balance/free-quota)中按下表的模型 ID 查余量和到期日期。想只用免费额度，请确认所选模型已开启「免费额度用完即停」。[用完即停说明](https://help.aliyun.com/zh/model-studio/new-free-quota)
3. 在「修改参数 → 识别模型」中选择对应项。五项共用一把百炼密钥，切换时自动匹配接口。实时模式会边录边传。插件记住你的选择，失败时不会自动换模型。

| 插件选项 | 控制台模型 ID | 北京地域免费额度 |
|---|---|---|
| [千问 3.1 · 录完上传](https://help.aliyun.com/zh/model-studio/qwen-audio-asr-http-api)（默认） | `qwen-audio-3.1-asr-flash` | 100 万 Token，90 天有效 |
| [千问 3.1 · 实时](https://help.aliyun.com/zh/model-studio/qwen-audio-asr-streaming-websocket-api) | `qwen-audio-3.1-asr-flash-streaming` | 100 万 Token，90 天有效 |
| [千问 3 · 录完上传](https://help.aliyun.com/zh/model-studio/qwen-asr-api-reference) | `qwen3-asr-flash` | 10 小时，90 天有效 |
| [千问 3 · 实时](https://help.aliyun.com/zh/model-studio/qwen-asr-realtime-interaction-process) | `qwen3-asr-flash-realtime` | 10 小时，90 天有效 |
| Paraformer · 实时 | `paraformer-realtime-v2` | 每月 10 小时，当月有效 |

**老账号也可能有新模型额度。** 千问的 90 天从开通百炼、模型发布、获批使用（如需审批）中最晚的日期起算。各模型单独计算，实际以控制台为准。[百炼模型价格与免费额度](https://help.aliyun.com/zh/model-studio/model-pricing)

遇到 `AllocationQuota.FreeTierOnly` 时，先核对密钥所属账号、地域和完整模型 ID。若仍显示有额度，保留「用完即停」，可手动选其他有额度的模型，或向百炼提供报错时间和任务 ID 排查。请勿提供密钥。

## 3. 腾讯云

1. 实名认证后，在[语音识别控制台](https://console.cloud.tencent.com/asr)开通服务，确认「一句话识别」和「录音文件识别极速版」均可用。
2. **AppID 填主账号的 APPID。** 用主账号打开[账号信息](https://console.cloud.tencent.com/developer)，复制「APPID」一栏的数字。主账号和子用户页面上的「账号 ID（UIN）」都不能填在这里。[字段说明](https://cloud.tencent.com/document/product/378/11245)
3. **SecretId 和 SecretKey 使用同一子用户的同一对密钥。** 用主账号进入[访问管理](https://console.cloud.tencent.com/cam) → 用户 → 用户列表，点击目标子用户的名称，确认已授予所需的[语音识别权限](https://cloud.tencent.com/document/product/1093/48421)。
4. 在该子用户的「用户详情」页点 **API 密钥 → 新建密钥**，不要从左侧「访问密钥 → API 密钥管理」直接新建。立即保存弹窗中的 SecretId 和 SecretKey，**SecretKey 只在创建时显示一次**。已有完整密钥对可直接使用。[子账号密钥操作指南](https://cloud.tencent.com/document/product/598/37140)

三项都填好，插件就会按录音时长自动选择。**不超过 60 秒**用一句话识别，每月免费 5,000 次。**超过 60 秒**用极速版，每月免费 5 小时。若在「修改参数」手动开启实时识别，则边录边传，另有每月 5 小时。三种额度分开计算。[额度与计费](https://cloud.tencent.com/document/product/1093/35693)

## 4. 科大讯飞

1. 登录[讯飞开放平台控制台](https://console.xfyun.cn/)，创建 **WebAPI** 应用，添加「语音听写（流式版）」。
2. 在该应用的「Websocket服务接口认证信息」中，按官网顺序找到 **APPID → APISecret → APIKey**，对照插件字段名填写。

单次录音最长 60 秒，适合短句听写。新应用默认每天可测试 500 次，方言等附加功能可能需要另行开通。[听写服务说明](https://www.xfyun.cn/doc/asr/voicedictation/API.html)

## 5. 硅基流动

登录[硅基流动 API 密钥管理](https://cloud.siliconflow.cn/me/account/ak)，点「新建 API 密钥」，用途可填 `KRemote`，复制 **API Key** 填入插件。保留默认接口和模型 `FunAudioLLM/SenseVoiceSmall` 即可。

录完后上传。官方[价格页](https://www.siliconflow.cn/pricing)目前将该模型列为免费，换模型前请重新确认价格。

## 6. 自定义

向服务提供方获取转写地址、模型 ID 和密钥，或使用自己的局域网服务。在「修改参数」里**先填接口 URL，再填模型和密钥**。更改接口的协议、主机或端口会清空旧密钥。

- 例如填写 `http://192.168.1.100:8080/v1`，插件会补上 `/audio/transcriptions`。请换成 Kindle 能访问的实际地址。公网使用 HTTPS。
- 服务需支持 multipart 上传 `file` 和 `model`，返回 `{"text":"识别结果"}` 或纯文本。密钥使用 Bearer 鉴权，免鉴权服务可留空。

## 填好后怎么验证

点「语音实测 → 测云端接口」，再用遥控器说一句短话，确认能看到文字。若鉴权失败，先检查密钥是否完整、服务是否开通、额度是否到期，以及 Kindle 的日期和时间是否准确。

**保护录音和密钥。** 云端识别会上传录音，实时模式在松开按键前就已开始上传。请勿分享含密钥的截图或设备配置文件，密钥泄露后应立即在平台禁用并重新创建。
