# Antigravity 主持 · GPT 外审

**从反重力发起评审时，选 `gpt-cross-review`。** Gemini 主持并默认撰写结论，GPT 通过本机 Codex CLI 提交第二意见。若你在 Codex 里工作，请看 [Codex 主持 · Gemini 外审](codex/README.md)。

在 Antigravity 对话中输入“用 gpt-cross-review 请 GPT 快审这份方案，由 Gemini 总结分歧”。外审会把获准的材料发给 OpenAI，可能消耗账号额度。以下命令从仓库根目录运行。

---

## 核心特性

- **确定性讨论清单与闸门（`debate-manifest.ps1`）**：
  - 整场讨论分配唯一 `debate_id`，单次模型调用保留独立 `run_id`；
  - `manifest.json` 登记角色、轮次、相对路径、SHA-256 哈希、状态、会话映射，并分开记录**已提交（submitted）**与**已确认读取（confirmed_read）**（同名不同路径如 `TT/corner.csv` 与 `SS/corner.csv` 自动反歧义核对，拒绝模糊裸文件名）；
  - 依赖轮次（R2 / R3 / 快审 / 综合）要求 GPT 与 Gemini 双方统一先登记 `start-attempt` 冻结依赖与输入快照、完成时绑定同一 `run_id` 复核（上游或输入文件在运行中途变更标 `STALE` 退出 `2`，并发重试迟到旧任务归档为 `SUPERSEDED` 退出 `3` 而不覆盖新结果）；
  - 综合阶段严格按清单选定 `OK` 且哈希匹配的 Markdown 报告，取消 `01-*` 通配读取，重试失败时保留历史文件但禁止自动拿旧结果补位，同时阻断跨讨论文件误用与日志误读。
- **领域（`-Domain`）与轮次（`-Mode`）解耦**：
  - 新增 `-Domain layout|circuit|research|general`，可与 `debate-r1` / `debate-r2` / `debate-r3` / `synthesize` 自由组合，使双方在多轮辩论中加载同一份专业检查点且仅保留一套输出格式；
  - 保留旧版 `-Mode layout` / `circuit` / `research` / `general` 单向快审向后兼容。
- **证据可信度与共识分离**：
  - 关键判断使用稳定编号（`C1, C2...`）贯穿 R1 → R2 → R3 → 综合；
  - 最终综合强制采用 6 列主判定表（`编号｜待判定命题｜双方立场｜原始证据及适用条件｜验证状态｜下一步和放行条件`）；
  - 双方引用同一来源仅计为一份证据，严格区分**模型意见一致**、**原始证据充分**与**满足验收条件**；未验证项移交施工单时仅允许进入《待验证清单》，严禁标为已通过。
- **三档协作强度**：
  | 档位 | 适用场景 | 流程 |
  | :--- | :--- | :--- |
  | **`review`（单向快审）** | 小改动、单点核对、轻量红队排雷 | Gemini 独立预判（`precommit`）→ GPT 单次盲审（`review`）→ 仲裁 |
  | **`debate`（双盲交叉讨论，默认）** | 科研机理争议、论文推导、电路/版图权衡、架构评审 | R1 并行双盲 → R2 并行交叉质疑与共同盲点排查 → 综合归档 |
  | **`deep-debate`（三轮深入复核）** | 核心创新点压测、流片级架构/版图冻结、R2 仍有重大分歧 | R1 → R2 → R3 并行定向反驳或最小判别实验复核 → 综合（支持早停与可选执笔方） |
- **Windows 生产级封装护栏（`invoke-gpt-review.ps1`，兼容 PS 5.1 与 PS 7）**：
  - 自动定位最新版 Microsoft Store `OpenAI.Codex` Appx 内置 `codex.exe`（回退至 `PATH`，支持 `-CodexPath`）；
  - 启动前拦截 `CODEX_API_KEY` 并校验 `codex login status` 为 ChatGPT 订阅登录；
  - 展开清单后二次检查实质输入（拒绝仅含空白或注释的空清单），已声明文件缺失点名报错；
  - 仅在问题包限定模式下默认显式传 `-c web_search=disabled`（用户主动开启 `-WebSearch` 时传 `live`）；
  - 异步写 stdin 与等待退出共用单一截止时间，超时终止进程树并清理临时文件；
  - 续接强制要求返回 `thread_id` 非空且完全匹配，区分请求配置与可核实生效配置（继承项标 `inherited-unknown`）；容忍缺失 `usage.cached_input_tokens` 等可选统计字段；
  - 仅显式传 `-SaveRawLog` 时写出 `.raw.log`；默认失败仅保留脱敏错误类别、阶段、退出码与耗时。

---

## 目录结构

```text
gemini-gpt-joint-thinking/
├── plugin.json                                       # Antigravity Plugin 清单 (v2.1.3)
├── README.md                                         # 选择使用平台
├── ANTIGRAVITY.md                                    # 本指南
├── codex/                                            # 独立的 Codex 版，在 Codex 内安装
├── LICENSE                                           # MIT 协议
├── .gitignore                                        # 忽略临时文件、状态文件与 *.raw.log
├── assets/
│   └── logo.svg                                      # 插件图标
├── tests/
│   └── run-offline-regression.ps1                    # 可重复运行的离线回归测试套件（模拟 CLI + 合成材料）
└── skills/
    └── gpt-cross-review/
        ├── SKILL.md                                  # 技能主说明、窄化触发条件与清单流程
        ├── references/
        │   ├── review-prompts.md                     # 解耦的 MODE + DOMAIN 提示词库与共享铁律
        │   └── execution-spec-template.md            # 下游执行施工单（含待验证隔离表）与踩坑沉淀模板
        └── scripts/
            ├── debate-manifest.ps1                   # 确定性讨论清单、材料哈希与轮次/综合闸门脚本
            └── invoke-gpt-review.ps1                 # PowerShell 5.1 / 7 兼容的 Codex CLI 安全封装
```

---

## 环境要求

- **操作系统**：Windows 10 / 11（内置 Windows PowerShell 5.1 或 PowerShell 7+）
- **Antigravity**：支持 Plugin 或 User Skills
- **Codex CLI**：已安装 **OpenAI Codex Windows 桌面端**（内置 `codex.exe`）或全局 `codex` CLI，并已完成 ChatGPT 订阅登录（`codex login status` 显示 `Logged in using ChatGPT`）

---

## 安装方式

### 方式一：作为 Antigravity Plugin 安装（推荐）

```bash
agy plugin install https://github.com/NengGong-ZhiRen/gemini-gpt-joint-thinking
```

或将本仓库放置于本地插件目录：`~/.gemini/config/plugins/gpt-cross-review/`

### 方式二：仅安装为独立 Skill

将 `skills/gpt-cross-review` 目录复制到：`~/.gemini/config/skills/gpt-cross-review/`

---

## 快速使用与可复用示例

安装后，在 Antigravity 对话中明确提出跨模型评审、双盲辩论或 GPT 第二意见请求即可触发（单独说“普通讨论”或“深入复核”不会自动向外部服务发送资料）：

- **单向快审**：`"用 gpt-cross-review 让 GPT 独立红队快审一下这份电路设计方案"`
- **双盲交叉讨论**：`"让 GPT 和 Gemini 按版图领域双盲交叉讨论一下这个 Floorplan"`
- **三轮深入复核**：`"用 gpt-cross-review 让 GPT 和 Gemini 深入复核三轮，最后由 GPT 执笔总结"`

### 示例 1：单向快审（DryRun / 实际调用）

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File ".\skills\gpt-cross-review\scripts\invoke-gpt-review.ps1" `
  -Mode circuit `
  -BriefFile ".\demo\00-problem.md" `
  -OutputFile ".\demo\gpt-circuit-review.md" `
  -DryRun
```

### 示例 2：带图版图双盲辩论（初始化清单 → R1 带图调用）

```powershell
# 1. 初始化 debate_id 与 manifest.json（仅存在图片清单时传 -ImageListFile，无文本附件省略 -AttachListFile）
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File ".\skills\gpt-cross-review\scripts\debate-manifest.ps1" `
  -Action init `
  -RunDir ".\run-layout-demo" `
  -Workflow debate `
  -Domain layout `
  -BriefFile ".\run-layout-demo\input\00-problem.md" `
  -ImageListFile ".\run-layout-demo\input\image-list.txt"

# 2. 启动 GPT R1（同时加载 debate-r1 流程 + DOMAIN:layout 检查点 + 共享铁律）
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File ".\skills\gpt-cross-review\scripts\invoke-gpt-review.ps1" `
  -Mode debate-r1 `
  -Domain layout `
  -BriefFile ".\run-layout-demo\input\00-problem.md" `
  -ImageListFile ".\run-layout-demo\input\image-list.txt" `
  -WorkDir ".\run-layout-demo\input" `
  -ManifestFile ".\run-layout-demo\manifest.json" `
  -OutputFile ".\run-layout-demo\gpt\01-gpt-r1.md" `
  -KeepSession
```

### 常用参数速查（`invoke-gpt-review.ps1`）

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-Mode` | `research` | `research` / `layout` / `circuit` / `general` / `debate-r1` / `debate-r2` / `debate-r3` / `synthesize` / `custom`（大小写不敏感） |
| `-Domain` | 可选 | `layout` / `circuit` / `research` / `general` / `none`；多轮讨论挂载专项检查点 |
| `-Model` | `gpt-6.3-astra` | 可按账号权限调整为任意 Codex 可用模型 |
| `-ReasoningEffort` | `max` | `low` / `medium` / `high` / `xhigh` / `max` / `ultra` |
| `-ServiceTier` | `fast` | `fast`（加速）或 `default`（省额度） |
| `-Sandbox` | `read-only` | 默认纯只读（续接时继承值标为 `inherited-unknown`） |
| `-AttachFile` / `-AttachListFile` | 按需 | 内联注入参考文本文件（无附件时省略） |
| `-Image` / `-ImageListFile` | 按需 | 附加截图/图表（无图片时省略） |
| `-ManifestFile` / `-DebateId` / `-Round` | 可选 | 接入 `manifest.json` 执行轮次/材料/会话闸门与状态登记 |
| `-KeepSession` / `-ResumeSessionId` | 可选 | 多轮辩论会话复用与严格 `thread_id` 校验 |
| `-WebSearch` | 关（`disabled`） | 未指定时显式传 `web_search=disabled`；开启时传 `web_search=live` |
| `-SaveRawLog` | 关 | 仅显式传入时写出 `.raw.log`（默认失败输出脱敏 `STATUS_FILE_NAME` 与错误类别） |
| `-CodexPath` / `-PreferPathCodex` | 自动探测 | 可选指定自定义 `codex.exe`/模拟 CLI 路径，或跳过 Appx 优先使用 PATH 中的 `codex.exe`/`codex.cmd` |
| `-UseUserConfig` / `-DryRunPayloadFile` | 关 | 高级选项：`-UseUserConfig` 加载用户 `config.toml`；`-DryRunPayloadFile` 导出 DryRun 完整载荷（含敏感内容，请勿提交版本库） |

---

## 离线回归测试

仓库内置纯离线回归测试（使用合成材料与本地编译的模拟 CLI，不访问网络、不消耗真实模型额度、不使用真实保密数据）：

```powershell
# Windows PowerShell 5.1
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File ".\tests\run-offline-regression.ps1"

# PowerShell 7+（如本机已安装 pwsh）
pwsh.exe -NoProfile -ExecutionPolicy RemoteSigned -File ".\tests\run-offline-regression.ps1"
```

---

## 安全、隐私与能力边界

- **区分三件事**：
  1. **本地只读（`read-only`）**：只阻止 Codex 在本地修改文件；
  2. **本地会话留存（`--ephemeral` / `-KeepSession`）**：只决定本机磁盘是否留存 Codex 会话文件；
  3. **云端资料发送**：问题包、内联附件与图片内容仍会发送至 OpenAI / Google 云端模型。处理保密项目或受 NDA 保护的 PDK/工艺文件时，务必先脱敏并抽象为相对参数与约束。
- **首轮隔离边界**：仅分目录存放输出不足以证明运行时隔离；若运行环境无法证实工作区/工具级隔离，清单与最终报告将如实标明 **“首轮隔离未验证”**。
- **默认日志最小化**：脚本默认不落盘 `.raw.log`，失败状态文件仅保留错误类别、阶段、退出码、耗时与文件哈希摘要。
- **登录方式检查**：检测到 `CODEX_API_KEY` 环境变量或非 ChatGPT 订阅登录时立即阻断启动。
