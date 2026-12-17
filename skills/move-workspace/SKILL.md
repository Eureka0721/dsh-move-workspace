---
name: move-workspace
description: 把一个 DSH 工作区连同它的会话迁移到新目录。处理 workspace.json 路径、会话日志 header 的 cwd、分桶目录名三处同步，并修复被整体重压损坏的会话日志。用在用户要搬工作区文件夹、会话没跟着走、会话打不开时报 header 帧校验失败、或说迁移/搬迁工作区时。
license: MIT
compatibility: Windows + PowerShell 7 (pwsh). Operates on DeepSeek Harness data under %USERPROFILE%\.dsh. Requires the DSH install directory so it can locate its bundled Node/Electron runtime.
metadata:
  author: Eureka0721
  version: "1.0.0"
  tested-with: "DeepSeek Harness 0.3.0-rc.3"
disable-model-invocation: true
---

# 迁移 DSH 工作区

DSH 没有"改工作区路径"的功能。搬文件夹不会带会话走。本 skill 把三处记录改一致，并保证会话日志不被破坏。

**这是高危操作**：会改写会话日志、修改工作区注册表。破坏后历史可能无法恢复。

## ⚠️ 动手前必读

- **改数据前必须完全退出 DSH**。`workspace.json` 由 DSH 内存持有，运行中改会被写回覆盖。
- **但 DSH 退出后，本助手也会跟着停**（助手的工具进程是 DSH 的子进程）。所以真正动盘的步骤只能：
  1. 在 DSH 里先做完巡检、预览、拿好 sessionId；
  2. 你关闭 DSH，在**外部 PowerShell** 里照本规程一步一步执行；或按「附录：脱离 DSH 执行」用 Windows 计划任务，让脚本等 DSH 退出后自动跑；
  3. 完成后重新打开 DSH。
- 顺利的话全程 **只关 1 次 DSH、开 1 次**。
- **不可中断区**：从步骤 3（挪文件夹）到步骤 6（改完 `workspace.json`）之间，**不要打开 DSH**。这时三处记录不一致，DSH 一启动就可能报目录缺失、过滤会话或把旧状态写回。
- 出问题先看「回滚：出事了怎么退回去（6 步）」，按步骤退，不要急着重跑。

## 术语（先看这一节）

| 词 | 白话 |
|---|---|
| header | 会话日志的第一行，记着会话 id、cwd、格式版本——像会话的"户口本第一页" |
| 分桶 | `~/.dsh/sessions/` 下面那层按路径编码的文件夹（如 `--D-test-my-project--`）。同一 cwd 的会话放一个桶 |
| realpath / 规范路径 | 把一个路径里多余的尾斜杠、`..`、符号链接都解开后的真实绝对路径 |
| canonical=True | 巡检里显示 `canonical=True` = 工作区记录的 path 已经是规范路径；行首带 `~~` 就是没对齐（尾斜杠、链接、大小写等） |
| 原子替换 | 先写临时文件、再一次改名换上去；中途失败不会留下半个文件 |

## 先讲清楚三处必须同步

| 位置 | 内容 |
|---|---|
| `~/.dsh/storages/workspace.json` | 工作区的 `path` 和 `sessionIds` |
| 会话日志首行 header | `cwd`（不可变，需改写） |
| 会话所在分桶目录名 | 由 `cwd` 编码，如 `--D-test-my-project--` |

会话归属判定：

```
属于该工作区 = workspace.json 的 sessionIds 含此 id
             且 header.cwd 经 realpath 后 == 工作区 path
```

只搬文件夹的后果：旧会话仍挂旧工作区；新位置添加工作区得到空工作区；旧会话发消息报 `WORKING_DIRECTORY_UNAVAILABLE`。

## 致命错误：整文件重压

会话日志是**拼接的多帧 zstd 容器**：

```
[帧1: 仅 header 一行] [帧2: 一批事件] [帧3: ...] ...
```

第一帧**必须恰好一行、以 `\n` 结尾**（`assertZstdHeaderFrame` 校验）。

**整文件解压再整体重压 = 把所有帧压成 1 帧 = 第一帧含全部内容 = 会话打不开。**

事件正文可能完好无损（sha256 一致），坏的只是帧封装。此错误已实际发生并损坏过多个会话。

**正确做法：只解压第一帧、只重压第一帧、其余字节原样拼接。** 用 `scripts/rebuild-header.ps1`，它实现了这个逻辑。不要自己写。

## 执行流程

全程先预览、后执行。每一步都先向用户报告再继续。

**耗时与开关次数**：顺利的话全程只在步骤 1 关 DSH 一次、步骤 8 开一次。步骤 0（巡检）和步骤 4（dry-run）只读，DSH 开着也能跑；步骤 2–7 要读/写文件，必须在 DSH 退出后做。耗时没有固定分钟数，主要看会话数量和体积（备份要整份复制）；中途失败重来可能多开关一次。

### 步骤 0：巡检（只读）

```powershell
pwsh -File "<skill>/scripts/inspect.ps1"
```

列出工作区、会话、帧数、cwd、以及所有问题（目录缺失、分桶不符、日志损坏）。

把结果给用户看，确认要迁哪个工作区、涉及哪些会话。

**sessionId 去哪抄**：巡检输出「=== 会话 ===」里，每行开头那一串（多数以 `session-` 开头，也有纯 UUID 的）就是。要按工作区筛选，用 `-Target`（匹配 cwd 或分桶名里的关键词）：

```powershell
pwsh -File "<skill>/scripts/inspect.ps1" -Target my-project
```

它会在末尾多输出一段「=== 匹配 'my-project' 的会话 ===」，每行是 `id  cwd=...`。步骤 4/5 的 `-SessionIds` 就是把这些 id 用英文逗号连起来。

**若巡检报告"会话 header 帧不是恰好一行(已损坏)"**，说明会话已经坏过。跳到「修复已损坏会话」。

### 步骤 1：确认 DSH 已完全退出

```powershell
Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue
```

**输出必须为空。** `workspace.json` 由内存持有，运行中修改会被写回覆盖。

注意：助手自己的工具进程是 DSH 的子进程，无法在 DSH 退出后继续执行。若需要跨 DSH 退出操作，见「附录：脱离 DSH 执行」。

### 步骤 2：备份（不能省）

```powershell
$bak = "D:\backup\dsh-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
New-Item -ItemType Directory -Force -Path $bak | Out-Null
Copy-Item "$env:USERPROFILE\.dsh\storages\workspace.json" $bak
Copy-Item "$env:USERPROFILE\.dsh\sessions" $bak -Recurse
Write-Output "备份目录: $bak"
```

**记下回显的备份目录**（`$bak`）：步骤 5 的 `-BackupDir` 要填它，回滚也要用它。同一个 PowerShell 窗口里 `$bak` 变量还在，可以直接写 `$bak`；换了窗口就把路径原样贴进去。

备份必须含 `workspace.json` 和 `sessions` 全部内容。`rebuild-header.ps1 -Apply` 会强制检查备份存在且非空。

### 步骤 3：挪文件夹

> **不可中断区开始**：从这一步到步骤 6 改完 `workspace.json`，不要打开 DSH。

用系统的文件移动操作，把项目目录搬到新位置。示例（路径换成你的）：

```powershell
# 目标父目录要先存在
New-Item -ItemType Directory -Force -Path "D:\test2" | Out-Null
# 新位置不能有同名文件夹（输出 False 才行）
Test-Path "D:\test2\my-project"
# 搬
Move-Item -LiteralPath "D:\test\my-project" -Destination "D:\test2\my-project"
# 确认新位置在
Test-Path "D:\test2\my-project"
```

`Move-Item` 跨盘时会先复制再删旧的。跨盘请先 `Copy-Item` 复制、确认无损后，再手动删旧目录（删前先问用户）。

**不要用目录联接、符号链接、快捷方式、`mklink` 冒充改路径**。工作区唯一性按 `fs.realpath` 判定，链接会让旧记录和新真实路径对不上，旧会话被静默过滤出分组。

### 步骤 4：预览重建（dry-run）

```powershell
pwsh -File "<skill>/scripts/rebuild-header.ps1" `
  -SessionIds "<id1>,<id2>" `
  -NewCwd "D:\test2\my-project"
```

输出每个会话的：旧 cwd → 新 cwd、帧数（应不变）、大小变化、分桶是否需要移动。

**默认不写盘。** 把结果给用户确认。

### 步骤 5：执行重建

```powershell
pwsh -File "<skill>/scripts/rebuild-header.ps1" `
  -SessionIds "<id1>,<id2>" `
  -NewCwd "D:\test2\my-project" `
  -BackupDir $bak `
  -Apply
```

`-BackupDir` 填步骤 2 回显的那个目录：同一个 PowerShell 窗口里直接写 `$bak`；换了窗口就把路径贴进去（`-BackupDir "D:\backup\dsh-…"`）。

脚本会：
1. 强制检查 DSH 已退出、备份存在，并逐会话核对备份里该日志的 sha256 与当前一致（不一致拒绝 `-Apply`）
2. **新路径用 `realpath` 规范化**（尾斜杠、`..`、链接都会被解掉），其后一律用规范化路径
3. 对每个会话校验：完整帧数不变、第一帧恰好一行、第一帧之后全部字节逐字节一致、新 cwd 正确
4. **先移分桶（若需要），再在新位置原子写 header**；写失败会自动回滚目录移动
5. 同一会话 id 出现在多个分桶、或目标分桶已有同名会话目录时 → 拒绝处理并报错
6. 任一步失败：打印原因（含是否已回滚）
7. header 已是目标路径但分桶还留在旧桶（旧 bug 留下的状态）→ 只挪桶，不改 header
8. 同目录有多个版本日志（v3、v4…）→ 取数值最大的那个（与 DSH 一致），旧代原样不动
9. 存在 torn 尾帧（文件末尾残缺的最后一个帧）→ 不视为错误，原样保留（DSH 可自行恢复）

`inspect.ps1` / `rebuild-header.ps1` / `verify.ps1` / `patch-workspace.ps1` 通过 `scripts/common.ps1` 自动找运行时：
`DSH_NODE_EXECUTABLE` → 从 `DSH_INSTALL_DIR` 推断 → 开始菜单快捷方式 → PATH 里的 `node`。不再硬编码安装路径。

### 步骤 6：改 workspace.json（用脚本，别手工改）

```powershell
pwsh -File "<skill>/scripts/patch-workspace.ps1" -WorkspaceTitle "my-project" -NewPath "D:\test2\my-project"
```

确认预览无误后加 `-Apply`。也可用 `-WorkspaceId <uuid>`。

脚本做的事：
- 只替换该工作区对象的 `"path"` 字面量，解析校验后原子写回
- 改前自动在同目录备份 `workspace.json.bak-<时间戳>`
- 校验"除 path 外其他字段完全一致"；新路径会用 `realpath` 规范化
- 新路径已被其它工作区占用 → 拒绝
- `-Apply` 前要求 DSH 已退出

**不要用 PowerShell 的 `ConvertFrom-Json | ConvertTo-Json` 手工重写整个文件**：`ConvertTo-Json` 默认深度 2 会把 `workspaces.<uuid>` 压成字符串，直接毁掉 sessionIds。`patch-workspace.ps1` 专门避开这一点。

若坚持手改：JSON 里路径的反斜杠要写两个（`D:\\test2\\my-project`），写一个会被当转义符（`\t` 变制表符）。

以下字段**原样保留**：工作区 id、显示标题、`sessionIds` 顺序、`workspaceIds` 全局顺序、`archivedSessionIds`、`pinnedSessionIds`、`defaultWorkspaceId`、`initialized`。

**两个工作区不可指向同一路径**——同一规范路径只能有一条记录，否则启动时判定损坏并拒绝加载。

> **不可中断区结束**：`workspace.json` 已改完。接着跑步骤 7 的 `verify.ps1`（只读），通过后再开 DSH。

### 步骤 7：验收

```powershell
pwsh -File "<skill>/scripts/verify.ps1"
```

检查项（任一项不过就 `exit 1`）：
- 结构巡检无问题（header 帧、分桶与 cwd 相符等）
- DSH 后端能加载全部会话
- 磁盘会话目录数 == 后端 `list()` 返回数（不够就说明有会话被静默跳过）
- 归属校验：`sessionIds` 中每个会话的 header.cwd 经 realpath 后 == 对应工作区 path
- 无重复路径、所有工作区目录存在

`verify.ps1` 在 DSH 退出后会自动按安装目录推断 `DSH_INSTALL_DIR`；若推断失败会提示手动设置。

全部通过才算完成。不通过时先看明细：可能是悬空 sessionId 这类数据问题，不一定是迁移出错。

### 步骤 7.5：如果 verify 失败

- 先**别急着还原**。读明细判断：是 header/分桶等迁移出错，还是原本就有的数据问题（例如 sessionIds 里有已删会话的悬空 id）。
- 确认是本次迁移造成的 → 按下面「回滚：出事了怎么退回去（6 步）」做。
- 确认迁移本身没错 → 修正那一条数据问题后重跑 verify。

### 步骤 8：重启 DSH 并人工抽查

重启后确认：
- 工作区正常加载，无"目录缺失"
- 每个旧会话能打开，历史完整
- 发一条测试消息成功
- 新会话当前目录是新路径

## 回滚：出事了怎么退回去（6 步）

**什么时候回滚**：`verify.ps1` 失败，且确认是本次迁移造成的；或者中途哪一步没走完。**先看 verify 明细**——悬空 sessionId 这类原本就有的数据问题，修那一条就行，不用回滚。

回滚也要在 **DSH 完全退出** 的状态下做（同步骤 1）。全程**不删东西**：把现在的数据改名留档，再把备份拷回来。

```powershell
# 第 1 步：确认 DSH 已完全退出（输出必须为空）
Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue

# 第 2 步：把现有数据改名留档（不删）
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
Rename-Item "$env:USERPROFILE\.dsh\sessions" "sessions.failed-$ts"
Rename-Item "$env:USERPROFILE\.dsh\storages\workspace.json" "workspace.json.failed-$ts"

# 第 3 步：从备份拷回 sessions 和 workspace.json
$bak = "D:\backup\dsh-<时间戳>"   # 换成步骤 2 回显的那个路径
Copy-Item "$bak\sessions" "$env:USERPROFILE\.dsh\sessions" -Recurse
Copy-Item "$bak\workspace.json" "$env:USERPROFILE\.dsh\storages\workspace.json"

# 第 4 步：把项目文件夹搬回原位置（步骤 3 的逆操作；没挪过就跳过）
Move-Item -LiteralPath "D:\test2\my-project" -Destination "D:\test\my-project"

# 第 5 步：验收（全绿 = 回到迁移前）
pwsh -File "<skill>/scripts/verify.ps1"
```

**第 6 步**：重启 DSH，抽查旧会话能打开、历史完整（同步骤 8）。

- `sessions` 和 `workspace.json` 要**成对还原**，只还原一半还是不一致状态。
- 回滚后 `verify.ps1` 全绿 = 回到迁移前——前提是迁移前巡检就没有问题；原来就有问题的话，对照迁移前的巡检结果看。
- 备份先别删。确认回滚成功、不再需要 `sessions.failed-*` / `workspace.json.failed-*` 了，再问用户要不要清。

## 修复已损坏会话

若会话日志已被整文件重压损坏（第一帧含多行），需要从备份恢复。

`scripts/rebuild-header.ps1` 检测到源文件第一帧非单行时会**拒绝处理**（防止二次破坏）。此时：

1. 关闭 DSH。从备份里取该会话**原始文件**（帧结构正常的那个分桶/会话目录），**先复制回 live 的 sessions 下**（它原来的分桶）
2. 再对 live 的这份文件运行 `rebuild-header.ps1`：先 dry-run，再加 `-Apply`（脚本会改 cwd 并保持帧结构，同时把分桶挪对）
3. 用 `verify.ps1` 确认

脚本没有 `-Root` 之类的参数，只能处理 live 的 `~/.dsh/sessions` 下的文件——所以一定要先复制回 live 再跑。
若没有备份，无法修复——告知用户。

## 派生数据（可选）

| 数据 | 处理 |
|---|---|
| `session_projcache/sessions/<id>.json` | 含 `identity.cwd`，不改会失配重算，不影响正确性 |
| 全文检索索引 | 纯派生，自动对账，不用管 |
| `dsh-context/overview-cache.v3/` | 第三方插件缓存，可留可删 |

## 验收后清理

告知用户备份位置和体积，询问是否删除。**不要自行删除备份**——这是唯一的回滚点。

## 常见错误

| 错误 | 后果 |
|---|---|
| 整文件解压重压 | 帧结构压平，会话打不开（最致命） |
| DSH 运行中修改 | `workspace.json` 被写回，白工 |
| 用 junction/符号链接 | `realpath` 不匹配，会话被过滤 |
| 只删日志不删 workspace.json 引用 | 留悬空 id，启动警告并过滤 |
| 自己写重建脚本 | 极易重蹈整文件重压的覆辙，用现成脚本 |

其他注意：

- 终端进程保留各自目录，不跟随迁移
- 历史消息、工具输出、`AGENTS.md` 中的旧路径文本**不会自动改写**，需手动更新 `AGENTS.md`

## 替代方案：只想让旧会话能用

如果用户不在乎分组归属，只是想让旧会话能正常对话：用 SDK `setWorkingDirectory`（Python `set_working_directory`）指向新绝对路径。

- 只向日志追加 `workspace-root/change` 事件
- 不改 header、不改日志封装、不改分组
- 零风险

## 附录：脱离 DSH 执行

助手进程是 DSH 的子进程，DSH 退出时会被连带杀死。需要"等 DSH 退出后自动执行"时：

1. 用 **Windows 计划任务**启动脚本（`schtasks /Create /Run`），由 `svchost.exe` 托管，不在 DSH 进程树内。
2. Electron 是 GUI 子系统程序，`& $node $file` 拿不到输出。必须用 `Start-Process -Wait -RedirectStandardOutput` 才能取得 stdout 和退出码。
3. 脚本内轮询 `Get-Process -Name 'DeepSeek Harness'` 直到为空，再执行，末尾自动重启 DSH。

详细格式与编码规则见 `references/format.md`。