# Gemini × GPT 联合思考

**在反重力里请 GPT 评审，在 Codex 里请 Gemini 评审。** 按你发起对话的应用选择版本。Skill 名称里的 `gpt` 或 `gemini` 指受邀的外审模型。

| 你在哪儿提问 | 谁主持并默认总结 | 请谁外审 | 安装与使用 | 技能目录 |
|---|---|---|---|---|
| **Antigravity（反重力）** | Gemini | GPT，经 Codex CLI | [反重力版指南](ANTIGRAVITY.md) | [`gpt-cross-review`](skills/gpt-cross-review/) |
| **Codex** | Codex | Gemini，经 Antigravity CLI | [Codex 版指南](codex/README.md) | [`gemini-cross-review`](codex/skills/gemini-cross-review/) |

两版可在同一台 Windows 电脑上共存，各自只需安装在对应的应用里。已有用户可以继续使用原来的调用名。

## 在 Antigravity 里请 GPT 评审

先用 `codex login status` 确认本机 Codex CLI 已通过 ChatGPT 登录。再在终端运行以下命令安装反重力插件。

```powershell
agy plugin install https://github.com/NengGong-ZhiRen/gemini-gpt-joint-thinking
```

也可[下载源码](https://github.com/NengGong-ZhiRen/gemini-gpt-joint-thinking/archive/refs/heads/main.zip)，单独将 `skills\gpt-cross-review` 复制到 `%USERPROFILE%\.gemini\config\skills\gpt-cross-review`。两种安装方式选一种即可。

在 **Antigravity** 对话中输入

> 用 gpt-cross-review 请 GPT 独立评审这份电路方案，指出证据缺口。最后由 Gemini 汇总最少需要补做的仿真。

[查看反重力版的安装、参数和回归测试](ANTIGRAVITY.md)

## 在 Codex 里请 Gemini 评审

需要 [Google Antigravity CLI](https://antigravity.google/docs/getting-started/?tab=cli) 已登录。默认外审型号为 **Gemini Neon Extra High**（`gemini-4-neon-xhigh`）。可指定其他可用型号，默认型号不可用时会提示并停止。

[下载源码](https://github.com/NengGong-ZhiRen/gemini-gpt-joint-thinking/archive/refs/heads/main.zip)并解压。在包含 `plugin.json` 的仓库根目录打开 PowerShell，核对脚本后运行以下命令。

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\codex\install.ps1
```

安装程序只复制 `gemini-cross-review` 到 `%USERPROFILE%\.codex\skills\`。目标目录已存在时会停止，保留现有安装。

在 **Codex** 对话中输入

> $gemini-cross-review 请 Gemini 独立评审这份电路方案，指出证据缺口。最后由 Codex 汇总最少需要补做的仿真。

[查看 Codex 版的诊断、预览和回归测试](codex/README.md)

## 选哪种评审

| 想解决的问题 | 模式 | 交付内容 |
|---|---|---|
| 单个结论有没有依据 | 快审 `review` | 主审先写判断，再对照外审的独立意见 |
| 两种方案如何取舍 | 两轮 `debate` | 首轮分别作答，次轮交换原文，保留分歧 |
| 哪项实验能解决争议 | 深度复核 `deep-debate` | 第三轮核对反例和实验条件，可明确要求跑满三轮 |

两版都支持科研、通用工程、电路和版图。双方引用同一张图只算一份证据。例如，只有典型角前仿数据时，报告应将全角后仿指标标为“未验证”。

**材料范围**　外审会向对应服务发送获准的题面、附件、图片和所需的前轮意见，可能消耗账号额度。请先对保密材料脱敏。两版使用不同的评审清单，分别新建运行目录。首轮不互传答案，实际隔离程度以运行记录为准。

[MIT 许可](LICENSE)
