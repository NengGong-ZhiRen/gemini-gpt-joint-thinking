---
name: gpt-cross-review
description: >-
  在用户要求 Gemini 与 GPT 交叉评审、独立盲答、多轮辩论、请本机 Codex 提供第二意见或明确点名
  gpt-cross-review 时使用。支持科研推导、电路、版图与工程方案。仅要求普通讨论、深入复核、单模型审阅
  或禁止向另一服务发送资料时，不自动启动跨模型调用。
---

# GPT Cross-Review v2.1.3（Gemini × 本机 Codex CLI 双盲交叉评审流）

实现 **“上游双 AI 独立双盲 + 领域专项交叉质疑 + 证据可追溯综合 → 下游单 Agent / Computer Use 照单验收执行 → 踩坑回流沉淀”** 的科研与工程闭环。全程复用本机官方 **Antigravity（Gemini）** 与 **ChatGPT 订阅（Codex 桌面端内置 `codex.exe` 或官方 CLI）**，零额外 API 费用。

---

## 一、核心脚本、默认配置与安全护栏

核心脚本位于 `<skill-dir>\scripts\`（`<skill-dir>` 为本 `SKILL.md` 所在目录，兼容 Plugin 与独立 Skill 目录；源码纯 ASCII，兼容 Windows PowerShell 5.1 与 PowerShell 7）：
- `scripts\debate-manifest.ps1`：维护整场讨论的 `debate_id` 与 `manifest.json`，负责材料哈希登记、“已提交 / 已确认读取（全部/部分/未确认，支持同名不同路径反歧义）”逐项核对、**GPT 与 Gemini 统一的 `start-attempt` → 同 `run_id` `record` 绑定**（冻结前置依赖与输入快照，中途上游或输入变更标 `STALE` 退出 `2`，并发重试迟到任务归档 `SUPERSEDED` 退出 `3`）、跨轮次图片完整性校验（支持 `add-evidence`）、会话绑定与综合选片。
- `scripts\invoke-gpt-review.ps1`：安全封装官方 `codex.exe`，自动定位最新版 `OpenAI.Codex` Appx 内置二进制（回退至 `PATH`，也支持 `-CodexPath`），单次读取文本原始字节并中转冻结全部图片快照，保证模型实际输入、`.status.json` 与 `manifest.json` 字节一致。

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-Mode` | `research` | `research` / `layout` / `circuit` / `general` / `debate-r1` / `debate-r2` / `debate-r3` / `synthesize` / `custom`（自动统一小写，模板块缺失直接报错） |
| `-Domain` | 可选 | `layout` / `circuit` / `research` / `general` / `none`；**与 `-Mode` 解耦**，如 `-Mode debate-r1 -Domain layout` 同时载入 R1 流程、版图 6 维检查点与共享铁律，且仅保留一套输出格式；旧版 `-Mode layout` 等继续兼容 |
| `-Model` | `gpt-6.3-astra` | 可按账号权限调整为任意 Codex 可用模型 |
| `-ReasoningEffort` | `max` | 单链深度推理；超大架构或流片终审可按需传 `ultra`；轻量核查可传 `high` |
| `-ServiceTier` | `fast` | 默认开启 Fast 加速；需省额度时传 `default` |
| `-Sandbox` | `read-only` | 默认纯只读（仅限制本地写入） |
| `-AttachFile` / `-AttachListFile` | 按需传入 | 外层读取文本内联注入 stdin；**仅存在文本附件时传入，无附件时省略**；空清单且无实质输入时拒绝调用 |
| `-Image` / `-ImageListFile` | 按需传入 | 传原理图/版图/波形图；**仅存在图片时传入，无图片时省略**；含逗号路径自动安全中转 |
| `-ManifestFile` / `-DebateId` / `-RunId` | 讨论模式推荐 | 接入 `manifest.json`：启动前校验快照签名（`-ExpectedSubmittedSig`）并执行原子 `start-attempt`，完成时绑定同一 `run_id` 自动登记 `OK`/`FAILED`/`STALE`(退出 `2`)/`SUPERSEDED`(退出 `3`) |
| `-KeepSession` / `-ResumeSessionId` | 讨论模式按需 | **首轮盲答（`debate-r1`/快审）与中立综合严禁续接历史会话**；仅允许 R2 续接本次 `r1`、R3 续接本次 `r2`，严格校验 UUID、清单绑定与返回 `thread_id` 非空且匹配；新建 `-KeepSession` 缺 ID 保留首答但标 `resumable=false` |
| `-WebSearch` | 默认关 | **未开启时显式传 `-c web_search=disabled`**（避免默认 `cached` 搜索）；用户主动要求联网时开启（传 `web_search=live`） |
| `-AllowDirRead` | 默认关 | 仅当确实需 Codex 扫目录时开启（补传 `-c windows.sandbox=elevated`） |
| `-SaveRawLog` | 默认关 | **仅显式开启时才写出 `.raw.log`**；默认失败仅记录脱敏错误类别、阶段、退出码与耗时（终端输出 `STATUS_FILE_NAME` 而非全路径），不回显原始回复、stderr 尾部或敏感路径 |
| `-TimeoutSec` | `900` | 从启动子进程起统一计时，异步写 stdin 并检测断管故障，共享截止时间；超时自动终止进程树并清理临时文件 |
| `-UseUserConfig` / `-DryRunPayloadFile` | 默认关 | 均为显式高级选项：`-UseUserConfig` 允许加载用户 `config.toml`（可能改变计费/提供方）；`-DryRunPayloadFile` 仅在 `-DryRun` 下导出完整提示词载荷（可能含敏感输入，用完及时清理） |

**安全边界与能力边界诚实声明**：
1. **零 API 扣费保护**：启动前强制拦截已设置的 `CODEX_API_KEY`，并验证 `codex login status` 包含 `Logged in using ChatGPT`。
2. **三件不同的事——切勿混淆**：
   - **本地只读（`read-only`）**：仅限制 Codex 在本地文件系统执行写命令；
   - **本地会话留存（`--ephemeral` vs `-KeepSession`）**：仅控制本机是否保存 Codex 会话文件以供续接；
   - **云端资料发送**：无论是否只读或 ephemeral，提交给 GPT / Gemini 的问题包、内联附件与图片都会发送至对应云端服务。处理受 NDA/保密约束的工艺或 PDK 文件前，必须先脱敏并提炼为抽象约束与相对参数。
3. **续接配置可核实边界**：`codex exec resume` 不重传 `-s`、`-C`、`--ephemeral` 与 `windows.sandbox`（`-ServiceTier default` 亦不重传 `service_tier`），脚本会在输出与 `.status.json` 中严格区分“请求配置（requested）”与“可核实生效配置（effective）”，继承项明确标为 `inherited-unknown`。
4. **首轮隔离边界**：仅将双方输出放在不同目录或仅靠提示词约束（`prompt_only`）**均不足以**证明隔离；只有当运行环境具备受控白名单中的强制隔离机制（如 `workspace_acl`、`tool_policy_deny`、`container_mount`、`sandbox_isolated_worktree`）并由双方共同核实时才可标为已验证，否则清单自动标记为未验证，最终综合报告必须显式注明 **“首轮隔离未验证”**。

---

## 二、三档协作强度（按任务风险选用或由用户明确指定）

| 档位 | 适用场景 | 流程与并行阶段 | 清单验收必需项 |
| :--- | :--- | :--- | :--- |
| **`review`（单向快审）** | 小改动、单点核对、轻量红队排雷 | Gemini 独立预判（`precommit`）→ GPT 单次盲审（`review`）→ 仲裁 | `gemini:precommit` + `gpt:review` |
| **`debate`（双盲交叉讨论，默认）** | 科研机理争议、论文推导、电路/版图权衡、架构评审 | **R1 并行双盲** → **R2 并行交叉质疑与修订** → **综合归档** | 双方 `r1` + 双方 `r2` |
| **`deep-debate`（三轮深入复核）** | 核心创新点压测、流片级架构/版图冻结、R2 仍有重大分歧 | 在 `debate` 上增加 **R3 并行定向反驳** → **综合归档** | 双方 `r1` + `r2` + `r3`（早停记录除外） |

* **早停与缺数据止损**：在 `deep-debate` 中，若 R2 结束已收敛，或未决项仅缺同一份实测/PEX/最坏角数据且用户未强制要求三轮，应给出最小判别实验并调用 `debate-manifest.ps1 -Action mark-early-stop` 后直接综合；若用户明确要求跑满三轮，则 R3 用于交叉复核最小判别实验设计（防视图错绑与漏角）。
* **可选总结方**：默认由 Gemini 执笔综合；用户也可指定由 GPT 执笔（调用 `-Mode synthesize -ManifestFile ...`）。

---

## 三、标准执行流程（带确定性清单校验）

每次讨论在独立运行目录（如 `<Artifact Directory Path>/scratch/debate-<timestamp>/`）下分层组织：
`input/`（共享问题包与清单）、`gpt/`（GPT 输出）、`gemini/`（Gemini 输出）、`manifest.json`（主控唯一真相源）。

### 第 0 步：构建去偏见问题包并初始化 `manifest.json`
1. 编写 `<run-dir>\input\00-problem.md`（四段式中立问题包，严禁夹带倾向性结论，并为每个关键待判定命题分配稳定编号 **`C1, C2, ...`**）：
   - **原始事实与约束**（保留数值、单位、视图/工艺角、出处，标 `[实测/仿真]` / `[文献原话]` / `[估算/假设]`）
   - **待判定命题与方案**（按 `C1, C2, ...` 编号，隐藏提出者身份）
   - **假设与未知项**（尚未确认的工艺、边界条件、测量口径）
   - **验证目标与放行条件**（明确需要什么视图、工艺角或实验才能签核）
2. 按实际材料准备清单（**没有对应材料就不创建也不传对应参数**）：
   - 有参考文本附件时，编写 `<run-dir>\input\attach-list.txt`（每行一个绝对路径）；
   - 有原理图/版图/波形图时，编写 `<run-dir>\input\image-list.txt`（每行一个绝对路径）。
3. 初始化 `manifest.json`（自动生成 `debate_id`、计算全部材料 SHA-256 并登记领域与工作流）：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\debate-manifest.ps1" `
     -Action init `
     -RunDir "<run-dir>" `
     -Workflow debate `
     -Domain layout `
     -BriefFile "<run-dir>\input\00-problem.md" `
     -ImageListFile "<run-dir>\input\image-list.txt"
   ```
   *(若同时有文本附件再补 `-AttachListFile "<run-dir>\input\attach-list.txt"`；无图片时省略 `-ImageListFile`。)*

### 第 1 步：Round 1 真·双盲并行独立分析
**铁律：双方完成后才交换原文！** 仅使用问题包材料时，GPT 端默认强制 `web_search=disabled`，Gemini 端同样禁止联网搜索（优先使用只读无网络沙箱的 `research` 子代理，或显式约束不调用 `search_web`/浏览器）。在同一回合中**并行**拉起两路：

* **路 A（GPT R1）**：按实际存在的附件/图片构造参数（无文本附件省略 `-AttachListFile`，无图片省略 `-ImageListFile`；下方示例展示带图无文本附件的版图辩论）：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\invoke-gpt-review.ps1" `
    -Mode debate-r1 `
    -Domain layout `
    -BriefFile "<run-dir>\input\00-problem.md" `
    -ImageListFile "<run-dir>\input\image-list.txt" `
    -WorkDir "<run-dir>\input" `
    -ManifestFile "<run-dir>\manifest.json" `
    -OutputFile "<run-dir>\gpt\01-gpt-r1.md" `
    -KeepSession
  ```
  *(脚本会在调用前通过 `manifest.json` 校验所有已声明图片/附件未漏传，调用后自动将 `OK/FAILED` 与 `run_id`、`session_id`、哈希写入 `manifest.json`。)*
* **路 B（Gemini R1 零记忆独立分析）**：并行调用 `invoke_subagent`（`TypeName: "research"` 优先，只读无网络；重跑 R1 时**必须新建全新零记忆子代理**，禁止复用已有 R1/R2 上下文；若需多模态看图且 `research` 不满足时在 Prompt 中严禁调用联网搜索工具并严禁读取 `<run-dir>\gpt\`），传入同一份 `input/00-problem.md`、同批附件/图片以及 `references/review-prompts.md` 中**相同的** `debate-r1` + `DOMAIN:<domain>` + `shared-rules` 块。建议启动前通过 `start-attempt` 冻结本次依赖与提交材料，完成后主会话将其原文一字不改落盘为 `<run-dir>\gemini\01-gemini-r1.md` 并登记至 `manifest.json`（图文混合时补传 `-SubmittedAttachListFile`，并分开记录实际确认读取的 `-ConfirmedRead`）：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\debate-manifest.ps1" `
    -Action record `
    -ManifestFile "<run-dir>\manifest.json" `
    -Role gemini -Round r1 -Status OK `
    -OutputFile "<run-dir>\gemini\01-gemini-r1.md" `
    -SubmittedBriefFile "<run-dir>\input\00-problem.md" `
    -SubmittedAttachListFile "<run-dir>\input\attach-list.txt" `
    -SubmittedImageListFile "<run-dir>\input\image-list.txt" `
    -ConfirmedRead "00-problem.md;fig1.png"
  ```
  *(注：无文本附件时省略 `-SubmittedAttachListFile`，无图片时省略 `-SubmittedImageListFile`；`-ConfirmedRead` 仅填写实际确认读过的文件，**遇到 `TT/corner.csv` 与 `SS/corner.csv` 等同名不同路径材料时必须传相对路径或完整路径**，仅传裸文件名会被判为歧义并触发 `AMBIGUOUS_READ_CONFIRMATIONS` 且两份均保持未确认；未确认不等于未读，但 `inspect` 会按项披露部分确认/未确认缺口。若后续轮次需补充新证据图片/附件，须先运行 `debate-manifest.ps1 -Action add-evidence` 显式登记，再传入 R2/R3/综合。若为 `review` 单向快审：Gemini 必须先落盘并登记 `-Role gemini -Round precommit`，再触发 GPT 单次盲审 `-Mode layout|circuit|research|general -ManifestFile ...`，脚本会自动执行 `-Stage review` 闸门校验预判存在且材料齐全。)*

### 第 2 步：Round 2 并行交叉质疑与修订（闸门放行后交换 R1 原文）
1. **先过确定性闸门**：确认双方 R1 均 `OK`、哈希匹配且输入材料一致。若任一方缺失或最新重试失败，闸门将点名缺失角色与轮次，此时**保留已有单方意见并暂停 R2**，禁止拿旧报告补位：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\debate-manifest.ps1" `
     -Action check-gate -Stage r2 -Role gpt -ManifestFile "<run-dir>\manifest.json"
   ```
2. **并行拉起两路 R2**（要求双方沿用编号 `C1, C2...` 与 R1 编号逐项记录【接受并修订】/【坚持原判】及共同盲点/同源证据核查）：
   - **路 A（GPT R2）**：
     - 若 R1 返回 `RESUMABLE=True` 且有有效 `SESSION_ID`：传 `-ResumeSessionId <SESSION_ID>` 并附对方原文 `-AttachFile "<run-dir>\gemini\01-gemini-r1.md"`（同时传 `-ManifestFile` 校验会话归属本次 `debate_id`）；
     - 若 R1 `RESUMABLE=False`（或改用干净新会话）：不传 `-ResumeSessionId`，传 `-BriefFile "<run-dir>\input\00-problem.md"` 及 `-AttachFile "<run-dir>\gpt\01-gpt-r1.md;<run-dir>\gemini\01-gemini-r1.md"`（必要时附原附件/图片），`-Mode debate-r2 -Domain <domain> -ManifestFile "<run-dir>\manifest.json"`，输出 `<run-dir>\gpt\02-gpt-r2.md`。
   - **路 B（Gemini R2，强制成对 `start-attempt` + 同 `run_id` `record`）**：**启动 Gemini R2 前必须先生成唯一 `$id` 并执行 `start-attempt`**（冻结当前 `gpt:r1`、`gemini:r1` 依赖及输入快照；并发重试时请使用含 `$id` 的独立输出文件名避免覆盖），再通过 `send_message` 续接 R1 子代理传入对方 `01-gpt-r1.md`（或新开子代理传入原问题+双方 R1），按 `debate-r2` + 同领域 `DOMAIN:<domain>` + `shared-rules` 输出，落盘 `<run-dir>\gemini\02-gemini-r2-$id.md` 并用**同一个 `$id`** 登记完成（无需重复传 `-Submitted*`）：
     ```powershell
     $id = "gem-r2-" + [guid]::NewGuid().ToString("N").Substring(0, 8)
     powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\debate-manifest.ps1" `
       -Action start-attempt -ManifestFile "<run-dir>\manifest.json" -Role gemini -Round r2 -RunId $id `
       -VerifyCandidates -CandidateFile "<run-dir>\input\00-problem.md;<run-dir>\gpt\01-gpt-r1.md;<run-dir>\gemini\01-gemini-r1.md" `
       -SubmittedBriefFile "<run-dir>\input\00-problem.md" `
       -SubmittedAttachFile "<run-dir>\gpt\01-gpt-r1.md;<run-dir>\gemini\01-gemini-r1.md"
     # ...运行 Gemini R2 并将原文落盘为 <run-dir>\gemini\02-gemini-r2-$id.md ...
     powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\debate-manifest.ps1" `
       -Action record -ManifestFile "<run-dir>\manifest.json" -Role gemini -Round r2 -RunId $id -Status OK `
       -OutputFile "<run-dir>\gemini\02-gemini-r2-$id.md" `
       -ConfirmedRead "input/00-problem.md;gpt/01-gpt-r1.md;gemini/01-gemini-r1.md"
     ```
     *(若未先 `start-attempt` 或未传同一 `-RunId`，脚本将直接拒绝 `START_ATTEMPT_REQUIRED` / `START_ATTEMPT_RUN_ID_MISMATCH`。若返回退出码 `2` 表示中途上游或输入已变化已被标为 `STALE`，退出码 `3` 表示已被更新重试取代归档为 `SUPERSEDED`——**均严禁再以 `FAILED` 覆盖**，如需重跑请基于新版材料重新 `start-attempt`。)*

### 第 3 步（仅 `deep-debate`）：Round 3 并行定向反驳或实验复核
若未触发早停，先通过 `check-gate -Stage r3` 确认双方 R2 均已就绪，再交换双方 R2 原文并行运行 `-Mode debate-r3 -Domain <domain>` 与 Gemini R3（**Gemini R3 同样必须成对执行 `start-attempt -Round r3 -RunId $id` 与同 `$id` 的 `record`**），分别落盘并登记 `gpt:r3` 与 `gemini:r3`。若仅缺实测/PEX 数据且触发早停，执行 `debate-manifest.ps1 -Action mark-early-stop`。

### 第 4 步：清单校验综合与原始档案交付（`final-synthesis.md`）
**严格禁止 `01-*` 等通配符读取！** 必须先通过综合闸门生成本次已验证的报告清单：
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\debate-manifest.ps1" `
  -Action check-gate -Stage synthesize `
  -ManifestFile "<run-dir>\manifest.json" `
  -WriteAttachList "<run-dir>\verified-synthesis-list.txt"
```
* 仅当闸门返回 `GATE_STATUS=PASSED` 时，才可输出完整双审结论；若存在缺项或重试失败，仅交付已保留的单方/前轮意见并明确标注范围缺口。
* **由 Gemini 总结（默认）**：必须同时读取**原始问题包（`<run-dir>\input\00-problem.md`，核对验收阈值与边界条件）**、`debate-manifest.ps1 -Action inspect` 输出的**隔离状态与读取确认缺口**、`verified-synthesis-list.txt` 中列出的全部成功报告，以及（必要时）经哈希核验的原始图片/关键附件；严格按 `review-prompts.md` 中 `synthesize` 块输出 `<run-dir>\final-synthesis.md`（必须包含 6 列主判定表：`编号｜待判定命题｜双方立场｜原始证据及适用条件｜验证状态｜下一步和放行条件`；若 `R1_ISOLATION_VERIFIED=False` 必须显式注明 **“首轮隔离未验证”**）。
* **由 GPT 总结（用户指定时）**：`synthesize` 保持中立整理角色（不拼接主动红队 `DOMAIN:*` 块，并自动注入 `DEBATE_ID`、`R1_ISOLATION_STATUS` 等结构化元数据）；若本场讨论含关键截图/附件，请同时传 `-ImageListFile`（或关键原始附件）以便综合者直接核对原始证据：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>\scripts\invoke-gpt-review.ps1" `
    -Mode synthesize `
    -BriefFile "<run-dir>\input\00-problem.md" `
    -AttachListFile "<run-dir>\verified-synthesis-list.txt" `
    -ManifestFile "<run-dir>\manifest.json" `
    -OutputFile "<run-dir>\final-synthesis.md"
  ```
* 回复用户时给出精炼结论、6 列主判定表摘要与最小判别实验，并附上全部原文文件链接。

### 第 5 步：冻结施工单与下游闭环
等用户拍板后，参照 [execution-spec-template.md](references/execution-spec-template.md) 生成带 `debate_id`、前置检查、禁区、幂等回读、验收门槛与 L1/L2/L3 回流权限的《执行施工单》。**凡综合表中验证状态不为 `已验证且满足验收条件` 的编号项，只能列入施工单的《待验证清单》，严禁标记为已通过。**

---

## 四、模型档位与工具路由速查

| 任务场景 | 推荐配置 |
| :--- | :--- |
| 日常单模块科研推导、论文机理辩论、常规版图/电路规划 | `gpt-6.3-astra` + `max` + `fast`（`debate` + 对应 `-Domain`） |
| 简单公式/单位核对、轻量快查 | `gpt-6.3-astra` + `high` + `fast`（`review` 单向快审） |
| 多模块射频联合规划、流片前架构/版图终审 | `gpt-6.3-astra` + `ultra`（或 `max fast` 配 `deep-debate` + `-Domain layout/circuit`） |
| 大范围文献查新、跨论文综述追踪 | 优先使用网页端 Deep Research 获取原始文献证据，再导入本工作流辩论 |
| 与 `circuit-goldfish-review` 配合 | `circuit-goldfish-review` 侧重单厂商 3 路并发排雷；关键流片节点可叠加本技能做跨模型复核 |
