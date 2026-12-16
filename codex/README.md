# Codex 主持 · Gemini 外审

**从 Codex 发起评审时，选 `$gemini-cross-review`。** Codex 主持并默认撰写结论，Gemini 通过 Google 官方 Antigravity CLI（`agy`）独立提交意见。若你在反重力里工作，请看 [Antigravity 主持 · GPT 外审](https://github.com/NengGong-ZhiRen/gemini-gpt-joint-thinking/blob/main/ANTIGRAVITY.md)。

新用户请先看[安装步骤](#安装)。下文的相对路径以本指南所在的 `codex/` 目录为准。独立安装包则以解压后含 `install.ps1` 的目录为准。

本版基于 [NengGong-ZhiRen/gemini-gpt-joint-thinking v2.1.3 · 63356ed](https://github.com/NengGong-ZhiRen/gemini-gpt-joint-thinking/tree/63356ed40e9852a43885c438f183ccb855df27bf) 改写，保留 MIT 许可、领域检查项、轮次清单和执行验收模板。两个方向各有独立的运行目录和清单格式。

## 直接这样用

### 请 Gemini 核对一个结论

> $gemini-cross-review 请 Gemini 快审这张增益曲线。目标是 PEX 下 TT、FF、SS 均达到 20 dB。只允许发送这张脱敏图和目标。由 Codex 对照原图，指出能确认的结论和最少还需要补的仿真。

### 请双方交叉质疑

> $gemini-cross-review 对这份脱敏的 TIA + BUF 版图方案做两轮交叉评审。首轮各自从信号回流、差分对称、敏感节点和电感耦合判断。第二轮针对对方的原文逐项回应。请把仍有分歧的点，以及能判别它们的最小实验列出来。

### 指定跑满三轮

> $gemini-cross-review 请 Codex 和 Gemini 对下面的论文假设跑满三轮。第一轮独立推导，第二轮质疑边界条件，第三轮比较如何用对照实验区分两种机理。由 Codex 总结，附双方原始意见。

### 只核对材料，不外发

> $gemini-cross-review 只在本地准备两轮评审的第一轮材料清单，列出将发送的内容和范围，停在 Preview，不调用 Gemini。

## 选择讨论深度

| 需求 | 两位评审各做什么 | 默认 Gemini 外审次数 |
|---|---|---|
| 快审 `review` | Codex 先单独写稿，Gemini 只看题面和指定材料，最后对照 | 1 |
| 交叉讨论 `debate` | 第一轮各自作答，第二轮交换上一轮完整意见并回应 | 2 |
| 深入讨论 `deep-debate` | 第三轮复核剩余分歧、反例或验证方案 | 2 或 3 |

次数按完成流程且无重试计算。指定跑满三轮会锁定第三轮。若未强制，双方第二轮已收敛或仅缺同一项数据时可说明原因并早停。默认由 Codex 总结，指定 Gemini 执笔会额外调用一次。可选科研 `research`、电路 `circuit`、版图 `layout` 和通用工程 `general` 四类检查项。

## 得到的结果

- 先说明能否判断和结论适用的条件。按 C1、C2 等编号列出双方立场、证据出处、验证状态、下一项实验及验收阈值。
- 同一张曲线被两个模型引用仍是一份证据。前仿、后仿、实测要分开。未经验证的条目单列，禁止直接标记通过。
- 工作区保留题面与附件快照、`manifest.json`、`gpt` 与 `gemini` 原文。Gemini 的 `.status.json` 可核对实际型号、提交清单和读图记录。运行目录可能含敏感信息，请只分享需要的报告。
- 若外审没有成功，报告会注明缺失环节。重试使用新编号，迟到旧稿、内容已变更的稿件和失败稿件不能自动替代选定结果。

## 材料与账号

1. 仅在允许外发的范围内调用 Gemini。支持 UTF-8 文本和 PNG、JPEG、WebP 图片。请对 PDF、PPTX 或 EDA 工程先在本地提取必要的页图或摘录。文件名、外审所需的前轮原文也属于提交内容。涉及保密研究、工艺库、网表时优先使用获准的脱敏材料。
2. 外发前使用 `Preview` 核对清单，提交时传入对应哈希。各轮新建 agy 会话，在独立临时目录中传递题面和指定图片。首轮不互传对方意见。主会话可能已有背景，无法仅凭脚本证明完全双盲或服务端无留存。
3. 图片需要工具读取记录及模型确认，Codex 还应核对图中特有数值。文本只记录提交范围，不自动认定已读。缺少读取确认不能推断一定未读。
4. 快审、多轮外审和 Gemini 总结默认使用 **Gemini Neon Extra High**（`gemini-4-neon-xhigh`）。如需临时换档，可直接在请求中指定其他可用型号。所选型号不可用时会提示并停止，不自动降档。使用已有 Antigravity 账号，可能消耗相应额度。可查阅 [Google 无界面调用文档](https://antigravity.google/docs/cli/headless/) 和 [权限说明](https://antigravity.google/docs/permissions/?tab=cli)。

## 安装

Windows 用户首次安装时按下面的步骤操作。已安装的电脑可以直接在 Codex 里使用。

1. 准备 Windows PowerShell 5.1 或 PowerShell 7、Codex 和 [Google 官方 Antigravity CLI](https://antigravity.google/docs/getting-started/?tab=cli)。按官方说明完成登录。源码包不含 Google 可执行文件、账号、密钥或会话。
2. 解压后在能看到 `install.ps1` 的目录打开 PowerShell，核对来源和脚本后运行

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\install.ps1
```

安装程序只将技能目录的 10 个文件复制到 `%USERPROFILE%\.codex\skills\gemini-cross-review` 并核对哈希，遇到已有目录会停止。也可以手动复制 `skills\gemini-cross-review` 到个人 Codex 技能目录。受系统策略限制时请遵从本机可信脚本规则。

3. 本地检查入口和账号

```powershell
$entry = Join-Path $env:USERPROFILE '.codex\skills\gemini-cross-review\scripts\invoke-gemini-review.ps1'
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File $entry -Action Doctor
```

看到 `AGY_LOGIN=OK` 和 `DOCTOR=READY` 表示登录及模型查询可用。诊断不提交评审材料。若 Codex 沙箱无法读取 Windows 登录态，可为本次具体命令授权使用普通用户环境，不要把令牌复制到会话。若技能列表未刷新，可打开新对话输入 `$gemini-cross-review`。

## 开发和回归

- 入口 `skills/gemini-cross-review/SKILL.md`，命令参考 `skills/gemini-cross-review/references/commands.md`。内部角色名 `gpt` 对应 Codex，`gemini` 对应外审。
- `tests/run-offline.ps1` 用 Windows .NET Framework 自带的 C# 编译器构建测试替身。测试只使用合成数据，临时目录会保留便于排查。开发测试不依赖 agy、账号或网络。

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\tests\run-offline.ps1
pwsh.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\tests\run-offline.ps1
```

离线测试覆盖默认选择 Extra High、缺少指定型号时停止、三个评审流程、图片读取、输入快照、迟到重试、失败、早停和指定总结方。`Doctor` 只检查账号和型号可用性。离线测试和诊断都无法验证真实模型的回答质量。
