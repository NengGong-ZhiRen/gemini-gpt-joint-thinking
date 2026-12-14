---
name: gpt-cross-review
description: >-
  双 AI 跨模型对称讨论与独立交叉评审技能（Gemini Ultra / Antigravity + ChatGPT Pro 本机 Codex CLI）。
  默认调用本机 Codex 桌面端内置的官方 `codex.exe`，采用 `gpt-6.3-astra`（`max` + `fast` 加速）在只读沙箱中执行，
  支持 3 档强度：单向快审（review）、普通双盲交叉讨论（debate：并行盲答 R1 → 交叉质疑与共同盲点排查 R2 → 总结）、
  深入复核（deep-debate：追加 R3 定向反驳，支持指定 GPT 或 Gemini 总结并完整归档每轮原文）。
  当用户要求“让 GPT / Codex 交叉审一下”、“双 AI 讨论科研问题/论文推导/电路与版图规划”、
  “双盲交叉质疑”、“在画版图或 Computer Use 前互审注意事项”或“普通讨论 / 深入复核”时激活。
---

# GPT Cross-Review v2（Gemini Ultra × GPT-6.3-Astra Max Fast 双盲交叉协作流）

实现 **“上游双 AI 独立双盲 + 交叉质疑定方案 → 下游单 Agent / Computer Use 照单验收执行 → 踩坑回流沉淀”** 的完整科研与工程闭环。全程复用本机官方 **Google AI Ultra（Antigravity）** 与 **ChatGPT Pro（Codex 桌面端内置 `codex.exe`）** 订阅，零额外 API 费、零 OAuth 反代风险。

---

## 一、默认配置与安全护栏

核心封装脚本：`<skill-dir>\scripts\invoke-gpt-review.ps1`（`<skill-dir>` 为本 `SKILL.md` 所在目录，兼容 Plugin 安装与独立 Skill 目录）（纯 ASCII 源码兼容 PowerShell 5.1；动态查找最新版 `OpenAI.Codex` Appx 内置 `codex.exe`）。

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-Model` | `gpt-6.3-astra` | 科研/IC/工程讨论主力模型 |
| `-ReasoningEffort` | `max` | 单链极致深度推理；多模块超大架构或流片终审可按需传 `ultra`；简单核查可传 `high` |
| `-ServiceTier` | `fast` | 默认开启 Fast 2x 加速；需省额度时传 `default` |
| `-Sandbox` | `read-only` | 默认纯只读 |
| `-AttachFile` / `-AttachListFile` | 默认推荐 | **外层直接读取文本文件内联注入 stdin**，彻底杜绝 Windows 沙箱拦读导致的“未读材料假评审” |
| `-Image` / `-ImageListFile` | 可选 | 传原理图/版图/波形截图；PowerShell `-File` 调多图请用分号拼接 `"a.png;b.png"` 或 `-ImageListFile`；含逗号路径自动安全中转 |
| `-KeepSession` / `-ResumeSessionId` | 讨论模式开启 | 严格校验 UUID 与返回 `thread_id` 一致，禁止静默新建会话 |
| `-AllowDirRead` | 默认关 | 仅当确实要让 Codex 扫目录时开启（自动补传 `-c windows.sandbox=elevated`） |
| `-WebSearch` | 默认关 | 需 GPT 联网查资料时开启；大范围文献综述建议改用网页端 Deep Research |

**内置强校验护栏**：
1. 启动前强制检查 `CODEX_API_KEY` 未设置，且 `codex login status` 明确包含 `Logged in using ChatGPT`，严防静默走 API 扣费。
2. 强制启用 `--json` + 临时输出文件原子发布：必须同时满足 `ExitCode == 0`、`turn.completed` 事件到达、非空正文、无 `turn.failed` 才生成正式报告，并写入脱敏元数据 `.status.json`（默认不落盘含敏感正文的原始日志）。
3. **IC 数据最小化原则**：`read-only`、`--ephemeral` 和数据外发是三件事；未确认授权前，不要把完整 PDK 原文或敏感模型文件整份塞进 `-AttachFile`，优先提炼为抽象约束与相对参数。

---

## 二、三档协作强度（按任务风险自动选用或由用户指定）

| 档位 | 适用场景 | 流程与并行阶段 | 模型调用次数 |
| :--- | :--- | :--- | :--- |
| **`review`（单向快审）** | 小改动、单点核对、已有成型方案快速排雷 | Gemini 先落盘独立预判 → GPT 红队盲审 → Gemini 对照仲裁 | 1 次 GPT + 1 次预判 |
| **`debate`（普通讨论，科研默认）** | 科研问题剖析、论文机理争议、电路拓扑权衡、版图规划定稿 | **R1 并行双盲** → **R2 并行交叉质疑与修订** → **最终整理**（并行仅需 ~2.5 阶段） | 共 5 次调用 |
| **`deep-debate`（深入复核）** | 核心论文创新点压测、流片级架构/版图冻结、R2 仍有重大分歧 | 在 `debate` 基础上增加 **R3 并行定向反驳** → **最终整理**（并行 ~3.5 阶段） | 共 7 次调用 |

* **早停规则**：在 `deep-debate` 中，若 R2 结束时双方核心结论与推导已完全收敛且共同盲点排查无新风险，直接汇报收敛结果并询问是否跳过 R3，避免无效耗时。
* **可选总结方**：`debate` 与 `deep-debate` 的最终整理默认由 Gemini 执笔，**用户也可随时指定由 GPT 执笔**（调用 `-Mode synthesize`，将双方全部轮次原文通过 `-AttachListFile` 喂给 GPT 综合整理），彻底消除单一裁判偏心。

---

## 三、标准执行流程（以 `debate` / `deep-debate` 为核心）

所有轮次原文强制归档到独立运行目录（如 `<Artifact Directory Path>/scratch/debate-<timestamp>/`），确保用户随时可核对每一轮双方的原始回答，绝不被总结掩盖。

### 第 0 步：构建去偏见问题包（`00-problem.md`）
将用户问题整理为**四段式中立问题包**（禁止夹带倾向性结论或引导语）：
1. **原始事实与约束**（保留原始数值、单位、公式、出处与适用条件，标注 `[实测/仿真]`/`[文献原话]`/`[估算/假设]`）
2. **待验证方案 / 核心问题**（隐藏提出者身份与主观偏好）
3. **假设与未知项**（尚未确认的工艺、边界条件、测量口径）
4. **验证目标**（什么证据能够支持或推翻方案）

如附带参考文本文件，整理到 `attach-list.txt`（每行一个绝对路径）；如附带原理图/版图/波形图，整理到 `image-list.txt`。

### 第 1 步：Round 1 真·双盲并行独立分析
**铁律：第 1 轮双方绝对不能看到对方的回答！** 在同一回合中**并行**拉起两路：
* **路 A（GPT-6.3-Astra Max Fast）**：用 `run_command`（`WaitMsBeforeAsync: 5000`, `NotificationTimeoutSeconds: 480`，放后台等待系统唤醒，禁止轮询）运行：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\invoke-gpt-review.ps1" `
    -Mode debate-r1 `
    -BriefFile "<run-dir>\00-problem.md" `
    -AttachListFile "<run-dir>\attach-list.txt" `
    -OutputFile "<run-dir>\01-gpt-r1.md" `
    -KeepSession
  ```
* **路 B（Gemini Ultra 零记忆独立分析）**：并行调用 `invoke_subagent`（`TypeName: "research"` 或 `"self"`，只读分析，Prompt **严禁**包含主会话偏好，仅提供 `00-problem.md`、附件路径与 `references/review-prompts.md` 中 `debate-r1` 规则），要求返回完整独立分析；主会话将其原文一字不改落盘为 `<run-dir>\01-gemini-r1.md`。
  *(注：若在 `review` 单向快审模式下，由主会话在触发 GPT 前先落盘自己的独立预判 `<run-dir>\01-gemini-precommit.md`，再启动 GPT 盲审。)*

### 第 2 步：Round 2 并行交叉质疑与修订（交换 R1 原文）
两路 R1 均完成后，**交换对方原始回答**，在同一回合再次**并行**拉起两路（严格执行 6 条铁律：① 审对方核心假设与推导；② 说明修改或坚持原观点的理由；③ 若双方一致则强制排查共同盲点；④ 证据不足保留分歧并提判别实验；⑤ 允许零 Blocker；⑥ 严禁虚构对方回答或仿真结果）：
* **路 A（GPT R2）**：可复用 R1 返回的 `SESSION_ID`（`-ResumeSessionId`）或新开干净会话并内联传入 `00-problem.md;01-gpt-r1.md;01-gemini-r1.md`，使用 `-Mode debate-r2` 输出 `<run-dir>\02-gpt-r2.md`。
* **路 B（Gemini R2）**：用 `send_message` 继续 R1 的 Gemini 子代理（或传入全部三份文件），要求按 `debate-r2` 规则输出，原文落盘 `<run-dir>\02-gemini-r2.md`。

### 第 3 步（仅 `deep-debate`）：Round 3 并行定向反驳
若为 `deep-debate` 且 R2 仍存在实质分歧或新反例，交换 `02-gpt-r2.md` 与 `02-gemini-r2.md`，并行拉起 `-Mode debate-r3` 与 Gemini 子代理，分别落盘 `<run-dir>\03-gpt-r3.md` 与 `<run-dir>\03-gemini-r3.md`。

### 第 4 步：综合整理与原始档案交付（`final-synthesis.md`）
* **由 Gemini 总结（默认）**：读取 `<run-dir>` 下全部 `01-*`、`02-*`（及 `03-*`），按 `synthesize` 结构输出 `<run-dir>\final-synthesis.md`。
* **由 GPT 总结（用户指定时）**：调用 `invoke-gpt-review.ps1 -Mode synthesize -BriefFile "<run-dir>\00-problem.md" -AttachListFile "<all-rounds-list.txt>" -OutputFile "<run-dir>\final-synthesis.md"`。
* 回复用户时给出精炼结论、**共识 / 保留分歧对照表 / 最小判别实验**，并附上全部原文文件链接供随时查验。

### 第 5 步：冻结施工单与下游闭环（IC 版图 / Computer Use / 共享目录交接）
等用户拍板后，若任务进入执行阶段（如远程桌面 Virtuoso 画版图或沿用现有共享文件夹工作流）：
1. 严格参照 [execution-spec-template.md](references/execution-spec-template.md) 将定稿压缩为**带前置检查、禁止事项、操作后回读、物理/PEX 验收与 L1/L2/L3 异常回流权限的《执行施工单》**，再移交单 Agent 执行。
2. 若下游出现 L3 异常（如 PEX 超预算、耦合失衡、工艺约束冲突），立即停机并带着最新截图/报告回流本技能做局部仲裁。
3. 经真实仿真/后仿/实验验证的踩坑教训，按模板沉淀至项目或全局 `lessons-learned.md`（未验证猜测严禁入库）。

---

## 四、模型档位与工具路由速查

| 任务场景 | 推荐配置 |
| :--- | :--- |
| 日常单模块科研推导、论文机理辩论、常规版图规划 | `gpt-6.3-astra` + `max` + `fast`（`debate` 普通讨论） |
| 简单公式/单位核对、轻量快查 | `gpt-6.3-astra` + `high` + `fast`（`review` 单向快审） |
| 多模块射频联合规划、流片前架构/版图终审 | `gpt-6.3-astra` + `ultra`（或 `max fast` 配 `deep-debate`） |
| 大范围文献查新、跨论文综述追踪 | 优先使用网页端 **ChatGPT Pro / Gemini Ultra Deep Research**，查完原始证据再导入本工作流辩论 |
| 与 `circuit-goldfish-review` 配合 | `circuit-goldfish-review` 侧重 Gemini 3 路专项并发排雷；重要节点可先/后叠加本技能完成跨厂商复核 |
