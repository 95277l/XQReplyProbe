# DouyinReplyProbe（抖音 AI 回复插件）v1.0.0

抖音私聊 / 评论 AI 回复建议插件。注入 dylib 后自动扫描界面：找到私聊或评论输入框时，在输入框上方右侧悬浮一个机器人图标；开启后输入框上方显示最多 3 条回复候选 +「换一批」。点击候选只填入输入框，**不自动发送**，确认后再自己点发送。

## 用法

- **三击机器人图标**（0.8 秒内连点 3 次）：开关 AI 建议。单击/双击无动作，不会误触。
- **长按机器人图标**（0.5 秒）：进设置。
- **填 Key**：设置里默认智谱接口 `https://open.bigmodel.cn/api/paas/v4` + 模型 `glm-4.7-flash`，把自己的 API Key 填进去即可（只存本机，不写死在代码里）。也可以换成任何 OpenAI 兼容接口（服务器地址 + 模型 ID + Key）。
- **回复风格**：全能嘴替 / 简短直接 / 高情商 / 幽默轻松 / 温柔暖心 / 犀利反击，另可填语气偏好。
- 没填 Key 时建议栏会提示去长按设置填写；生成失败会在候选区显示原因，点「换一批」重试。

## 原理与限制

- 通用 overlay 界面扫描，不依赖抖音私有类：0.3 秒定时扫描 keyWindow，识别下半屏可见的 `UITextField`/`UITextView`，按 placeholder/周边文字（发送消息/私信/评论/回复等）判断私聊还是评论；上下文取屏幕可见文字去重过滤后最近约 20 条拼 prompt。
- 私聊是标准 UIKit（`AWEIMConversationViewController` / `AWEIMInputTextBarView`），预期可用。
- **评论输入可能走 Lynx 层**：找不到标准输入框时插件不显示入口，需真机验证后再适配。
- **账号风险**：抖音对改包/注入检测比微信严，可能触发验证码、限流甚至封号。**先用小号试，不要直接上主号。**重签后推送/支付/登录态也可能异常。

## 编译

```bash
bash build.sh --public
# 产物：dist/public/DouyinReplyProbe.dylib + SHA256.txt（arm64，iOS 14+）
```

Codemagic workflow `DouyinReplyProbe dylib`（mac_mini_m2）同命令出包。

工程单文件：`Sources/DouyinReplyProbe.m`（机器人 18 帧动态图标、建议栏、设置页、生成请求都在里面）。
