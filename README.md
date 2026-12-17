# move-workspace

**Move a DeepSeek Harness workspace — and its session history — to a new folder without breaking the sessions.**

> A Windows PowerShell skill for DeepSeek Harness (DSH). It rewrites the three places that record a workspace path, and rebuilds only the header frame of each session log so the rest of the file stays byte-identical.

---

## 快速开始

```powershell
# 1. 装 PowerShell 7（已装可跳过）
winget install --id Microsoft.PowerShell --source winget

# 2. 下载 Releases 里的 move-workspace-skill-v1.0.0.zip 并解压，
#    把 move-workspace 文件夹放进：
#    %USERPROFILE%\.dsh\skills\

# 3. 重启 DSH，输入 /move-workspace
```

**必须用 PowerShell 7（`pwsh`）**，系统自带的 5.1 跑不了，原因见下方「安装」末节。

详细步骤、三种安装方式见 [安装](#安装)；脚本清单见 [脚本清单](#脚本清单)；测试清单见 [docs/TESTING.md](docs/TESTING.md)。

---

## 为什么需要这个 skill

DSH（DeepSeek Harness）**没有"修改工作区路径"的按钮**。你在资源管理器里把项目文件夹拖到别处，会出现三个后果：

1. 旧会话仍然挂在旧工作区下面；
2. 在新位置添加工作区，得到的是一个空工作区；
3. 点旧会话发消息，报 `WORKING_DIRECTORY_UNAVAILABLE`。

原因是同一个路径被记录在**三个地方**，它们必须同时改：

| 位置 | 内容 |
|---|---|
| `~/.dsh/storages/workspace.json` | 工作区的 `path` 和 `sessionIds` |
| 每个会话日志的首行 header | `cwd` 字段 |
| 会话所在的分桶（bucket）目录名 | 由 `cwd` 编码而来，如 `--D-test-my-project--` |

这个 skill 就是把这三处改一致，并且**不破坏会话日志**。

## 最容易踩的坑：整文件重压

会话日志不是单个 zstd 文件，而是**多帧拼接**的容器：

```
[帧1: 只有 header 一行] [帧2: 一批事件] [帧3: ...] ...
```

第一帧必须**恰好一行、以换行结尾**，DSH 读取时会强校验（`assertZstdHeaderFrame`）。

如果你把整个文件解压再整体重压一次（很多"改 header"的脚本就是这么写的），所有帧会被压成 1 帧，第一帧就包含了全部内容 → **会话直接打不开**。

正确做法：**只解压第一帧、只重压第一帧、其余字节原样拼接**。本 skill 的 `rebuild-header.ps1` 就是这么实现的，并逐字节校验"第一帧之后完全没变"。

> 这个错误在真实使用中已经损坏过多个会话，事件正文完好无损、只有帧封装被压平。所以除非你在改这段逻辑，否则请直接用现成脚本，不要自己重写。

## 安装

### 方式一：下载压缩包（最快）

1. 打开 [Releases](https://github.com/Eureka0721/dsh-move-workspace/releases) 页面，在最新版本下面下载 `move-workspace-skill-v1.0.0.zip`
2. 解压，你会得到一个 `move-workspace` 文件夹（里面有 `SKILL.md`、`scripts/`、`references/`）
3. 把整个 `move-workspace` 文件夹复制到：

   ```
   %USERPROFILE%\.dsh\skills\
   ```

   最终路径应该是 `%USERPROFILE%\.dsh\skills\move-workspace\SKILL.md`。
   `%USERPROFILE%` 通常就是 `C:\Users\你的用户名`，直接在资源管理器地址栏里粘贴这个路径就能打开。

4. 重启 DSH。

### 方式二：clone 仓库

```powershell
git clone https://github.com/Eureka0721/dsh-move-workspace.git
New-Item -ItemType Directory -Force -Path "$env:USERPROFILE\.dsh\skills" | Out-Null
Copy-Item .\dsh-move-workspace\skills\move-workspace "$env:USERPROFILE\.dsh\skills\" -Recurse
```

### 方式三：只想要脚本，手动放

把仓库里的 `skills\move-workspace\` 整个目录复制到 `%USERPROFILE%\.dsh\skills\move-workspace\` 即可。目录名**必须是 `move-workspace`**，要和 `SKILL.md` 里的 `name` 一致。

### 装完怎么确认

在 DSH 里输入 `/move-workspace`（打斜杠会弹出建议列表，能看到它）。能列出来就说明装好了。

也可以直接验证脚本能不能跑：

```powershell
pwsh -File "$env:USERPROFILE\.dsh\skills\move-workspace\scripts\inspect.ps1"
```

正常会打印工作区、会话、帧数和问题清单。

### ⚠️ 必须用 PowerShell 7，不能用系统自带的 Windows PowerShell 5.1

Win11 / Win10 自带的 `powershell.exe` 是 **5.1**，跑这套脚本会**直接失败**，有两个原因：

1. **中文乱码导致语法错误**：脚本是无 BOM 的 UTF-8，5.1 默认按系统 ANSI 代码页读取，中文全变乱码，解析直接报 `Missing closing '}'` 之类。
2. **拿不到子进程退出码**：即使给文件补上 BOM，5.1 的 `Start-Process -PassThru` 返回对象上 `ExitCode` 是空的，脚本无法判断成功还是失败。

**请安装并使用 PowerShell 7**（命令是 `pwsh`，不是 `powershell`）：

```powershell
# 检查有没有装
Get-Command pwsh

# 没装的话用 winget 装（Windows 10 1809+ / Windows 11 自带 winget）
winget install --id Microsoft.PowerShell --source winget
```

装好后**打开 "PowerShell 7" 开始菜单项**，或者在任何终端里敲 `pwsh` 再执行命令。SKILL.md 里所有命令都是 `pwsh -File ...`。

### 其他 Agent Skills 客户端

本 skill 读取和修改的是 `~/.dsh/` 下的文件，**只在 DeepSeek Harness 上有意义**。虽然目录结构符合 [Agent Skills 规范](https://agentskills.io/specification)，但放到 Claude Code 等客户端里没有可操作的对象。

## 使用

````
/move-workspace
````

或者直接对 agent 说："把我的 `my-project` 工作区搬到 `D:\test2\`，会话要跟着走"。

skill 内部是 9 步流程（步骤 0–8），全程先预览、后执行：

| 步骤 | 做什么 | 会写盘吗 |
|---|---|---|
| 0 | 巡检：列出工作区、会话、帧数、cwd、所有问题 | 否 |
| 1 | 确认 DSH 已完全退出 | 否 |
| 2 | 备份 `workspace.json` + `sessions` 全部内容 | 是（只写备份） |
| 3 | 挪文件夹 | 是 |
| 4 | 预览重建（dry-run） | 否 |
| 5 | 执行重建：先移桶，再原子写 header | 是 |
| 6 | 改 `workspace.json` 的 path | 是 |
| 7 | 验收 `verify.ps1` | 否 |
| 8 | 重启 DSH 人工抽查 | — |

## ⚠️ 三条硬规矩

1. **必须在 DSH 完全退出后操作。** `workspace.json` 由 DSH 内存持有，运行中改会被写回覆盖。但 DSH 退出后 agent 也会一起停 —— 所以真正的写盘步骤要在外部 PowerShell 里跑，或者用 skill 附录里的 Windows 计划任务方案。
2. **不可中断区**：从"挪文件夹"到"改完 workspace.json"之间，不要打开 DSH。这时三处记录不一致，DSH 一启动就可能把旧状态写回去。
3. **不要用 junction / 符号链接 / 快捷方式 / `mklink` 冒充改路径。** 工作区唯一性按 `fs.realpath` 判定，链接会让旧记录和新真实路径对不上，旧会话被静默过滤掉。

## 脚本清单

`skills/move-workspace/scripts/`

| 脚本 | 作用 | 写盘 |
|---|---|---|
| `inspect.ps1` | 只读巡检；`-Json` 供 verify 判定；`-Target` 按关键词筛会话 | 否 |
| `rebuild-header.ps1` | 核心：只重压第一帧；先移桶后写 header，失败回滚 | 默认不写，加 `-Apply` 才写 |
| `patch-workspace.ps1` | 只替换 `workspace.json` 里某一处 `"path"` 字面量，不走 `ConvertTo-Json` | 默认不写，加 `-Apply` 才写 |
| `verify.ps1` | 验收：结构巡检 + DSH 后端加载 + 磁盘数与后端数比对 + 归属校验 + realpath 查重 | 否 |
| `common.ps1` | 公共：定位 Node/Electron 运行时；统一启动 Node（加引号、超时、finally 清理） | 否 |
| `session-lib.js` | 公共 Node 库：帧扫描、分桶编码、原子写、sha256 | — |

**为什么不用 PowerShell 的 `ConvertFrom-Json | ConvertTo-Json` 改 `workspace.json`**：`ConvertTo-Json` 默认 `depth 2`，会把 `workspaces.<uuid>` 这种嵌套对象压成字符串，直接毁掉 `sessionIds`。`patch-workspace.ps1` 专门避开这一点，只做一处字符串替换再解析校验。

## 验收与测试

`verify.ps1` 的检查项（任一项不过就 `exit 1`）：

- 结构巡检无问题（第一帧恰好一行、分桶与 cwd 相符、会话目录名与 header.id 相符）
- DSH 后端能加载全部会话
- **磁盘会话目录数 == 后端 `list()` 返回数**（不一致说明有会话被静默跳过）
- 归属校验：`sessionIds` 中每个会话的 `header.cwd` 经 realpath 后 == 对应工作区 path
- 无重复路径（按 realpath 规范化后比较）、所有工作区目录存在

回归测试清单见 [docs/TESTING.md](docs/TESTING.md)。

## 适用范围与限制

- **仅 Windows + PowerShell 7**（`pwsh`）。路径编码、进程名、目录 fsync 行为都是 Windows 语义。
  - 系统自带的 Windows PowerShell 5.1 **不能用**：无 BOM 的 UTF-8 会被当 ANSI 读成乱码；且其 `Start-Process -PassThru` 取不到子进程 `ExitCode`。详见[安装](#安装)末节。
- 只支持 **zstd 多帧**格式的会话日志；未压缩 `.jsonl` 会直接报错退出。
- `references/format.md` 里的格式说明以 **DSH 0.3.0-rc.3** 实测为准，DSH 升级后请对照安装目录里的源码复核。
- **目录 fsync 在 Windows 上做不到**：`fs.fsyncSync(目录)` 返回 `EPERM`。脚本只对文件本身 fsync，目录层面尽力而为（POSIX 上才生效）。
- 历史消息正文、工具输出、`AGENTS.md` 里的旧路径文本**不会自动改写**，需要手动更新。

## 为什么是 `disable-model-invocation: true`

这个 skill 会改写会话日志和 `workspace.json`，属于**高危且不可逆**的操作（破坏后历史可能无法恢复）。所以它被设为**只能人工调用**：模型不会在聊天里自动触发它，你必须显式输入 `/move-workspace`。

如果你的客户端不认识这个字段（它不是 Agent Skills 规范的必填项），删掉那一行即可 —— 但那会同时去掉"不自动触发"的保护，请自行权衡。

## License

MIT，见 [LICENSE](LICENSE)。