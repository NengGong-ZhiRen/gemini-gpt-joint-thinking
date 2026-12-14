# Gemini × GPT 联合思考（`gemini-gpt-joint-thinking` / `gpt-cross-review`）

**Antigravity 双 AI 跨模型联合思考、对称盲审与交叉质疑插件**（Gemini Ultra × 本机 Codex CLI / ChatGPT Pro）。

通过复用本机官方 **Google AI Ultra（Antigravity）** 与 **ChatGPT Pro（OpenAI Codex 桌面端内置 `codex.exe` 或 `@openai/codex` CLI）** 订阅，实现零额外 API 费用、真·双盲独立分析、强制交叉质疑、共同盲点排查与完整原文归档的科研/工程协同工作流。

---

## 核心特性

- **真·双盲并行（Anti-Sycophancy）**：第 1 轮（R1）由 GPT 与零记忆 Gemini 子代理完全隔离并行作答，杜绝“顺着提问者或另一模型观点和稀泥”。
- **六条交叉质疑铁律（R2 / R3）**：
  1. 逐条审查对方最重要的物理/数学/工程假设与推导；
  2. 明确交代被哪条证据说服而修改，或给出反证坚持原判；
  3. **哪怕双方结论完全一致，也强制排查共同盲点与共享隐含前提**；
  4. 证据不足时禁止强行凑伪共识，保留分歧并给出最小判别实验；
  5. 允许零项 Blocker（绝不为了显得犀利强行挑刺）；
  6. 严禁虚构对方回答、未提供的仿真数据或工艺参数。
- **三档协作强度**：
  | 档位 | 适用场景 | 流程 |
  | :--- | :--- | :--- |
  | **`review`（单向快审）** | 小改动、单点核对、轻量红队排雷 | Gemini 独立预判 → GPT 盲审 → 仲裁 |
  | **`debate`（普通讨论，默认）** | 科研机理争议、论文推导、方案权衡、架构评审 | R1 并行双盲 → R2 并行交叉质疑 → 综合归档 |
  | **`deep-debate`（深入复核）** | 核心创新点压测、流片级架构/版图冻结、R2 仍有重大分歧 | R1 → R2 → R3 并行定向反驳 → 综合（可选由 GPT 或 Gemini 执笔） |
- **Windows 生产级封装护栏（`invoke-gpt-review.ps1`）**：
  - 自动定位最新版 Microsoft Store `OpenAI.Codex` Appx 内置 `codex.exe`（回退至 `PATH` 中的 `codex`）；
  - 启动前强制拦截 `CODEX_API_KEY` 环境变量并校验 `codex login status` 为 ChatGPT 订阅登录，防止静默走 API 扣费；
  - 外层直接读取 `-AttachFile` / `-AttachListFile` 文本内联注入 stdin，彻底回避 Windows 沙箱拦读导致的“假评审”；
  - 支持 `-Image` / `-ImageListFile` 传入原理图/版图/图表截图（含逗号路径自动安全中转）；
  - 支持 `-KeepSession` / `-ResumeSessionId` 严格校验会话续接，且 `--json` + 原子发布确保 `turn.completed` 后才落盘正式结果。
- **下游工程闭环模板**：内置 `references/execution-spec-template.md`，方便在双 AI 讨论定稿后冻结为带前置检查、禁区、回读、验收与 L1/L2/L3 异常回流的《执行施工单》。

---

## 目录结构

```text
gemini-gpt-joint-thinking/
├── plugin.json                                     # Antigravity Plugin 清单
├── README.md                                       # 说明文档
├── LICENSE                                         # MIT 协议
├── assets/
│   └── logo.svg                                    # 插件图标
└── skills/
    └── gpt-cross-review/
        ├── SKILL.md                                # 技能主说明与触发规范
        ├── references/
        │   ├── review-prompts.md                   # 9 种模式提示词库与共享铁律
        │   └── execution-spec-template.md          # 下游执行施工单与踩坑沉淀模板
        └── scripts/
            └── invoke-gpt-review.ps1               # PowerShell 5.1+ 官方 Codex CLI 安全封装
```

---

## 环境要求

- **操作系统**：Windows 10 / 11（内置 Windows PowerShell 5.1 或 PowerShell 7+）
- **Antigravity**：支持 Plugin 或 User Skills
- **Codex CLI**：已安装 **OpenAI Codex Windows 桌面端**（内置 `codex.exe`，无需单独 `npm i -g @openai/codex`）或已安装全局 `codex` CLI，并已完成 **ChatGPT Pro / Plus 账号登录**（`codex login status` 显示 `Logged in using ChatGPT`）

---

## 安装方式

### 方式一：作为 Antigravity Plugin 一键安装（推荐）

```bash
agy plugin install https://github.com/YouRuiHan/gemini-gpt-joint-thinking
```

或将本仓库克隆/下载至本地插件目录：

```text
~/.gemini/config/plugins/gpt-cross-review/
```

### 方式二：仅安装为独立 Skill

将 `skills/gpt-cross-review` 目录复制到：

```text
~/.gemini/config/skills/gpt-cross-review/
```

---

## 快速使用

安装后，在 Antigravity 对话中直接用自然语言触发即可：

- **单向快审**：`"用 gpt-cross-review 帮我快审一下这份设计方案有没有漏洞"`
- **双盲交叉讨论（默认）**：`"让 GPT 和 Gemini 双盲交叉讨论一下这个技术路线，按普通讨论模式走"`
- **深入复核（R3 + 指定总结方）**：`"用深入复核模式和 GPT 辩论三轮，最后让 GPT 执笔总结"`

### 手动调试脚本（DryRun）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ".\skills\gpt-cross-review\scripts\invoke-gpt-review.ps1" `
  -Mode debate-r1 `
  -Prompt "Sanity check" `
  -DryRun
```

### 常用参数速查

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-Mode` | `research` | `research` / `layout` / `circuit` / `general` / `debate-r1` / `debate-r2` / `debate-r3` / `synthesize` / `custom` |
| `-Model` | `gpt-6.3-astra` | 可按个人账号权限调整为任意 Codex 可用模型 |
| `-ReasoningEffort` | `max` | `low` / `medium` / `high` / `xhigh` / `max` / `ultra` |
| `-ServiceTier` | `fast` | `fast`（加速）或 `default`（省额度） |
| `-Sandbox` | `read-only` | 默认纯只读 |
| `-AttachFile` / `-AttachListFile` | 可选 | 内联注入参考文本文件（避开沙箱读文件失败） |
| `-Image` / `-ImageListFile` | 可选 | 附加截图/图表供多模态评审 |
| `-KeepSession` / `-ResumeSessionId` | 可选 | 多轮辩论复用上下文缓存 |

---

## 安全与隐私提示

- **数据最小化原则**：`read-only` 仅限制本地文件写入，文本/图片内容仍会发送至对应云端模型。处理保密项目或受 NDA 保护的工艺/PDK 文件时，请先提炼为抽象约束与相对参数后再提交评审。
- **零 API 扣费保护**：脚本默认禁止在存在 `CODEX_API_KEY` 环境变量时启动，确保严格走 ChatGPT 订阅通道。
