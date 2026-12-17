# 回归测试清单

全部测试都在**临时 `USERPROFILE` 沙箱 + 真实会话副本**上跑，不碰真实 `.dsh` 数据。

## 前置

- PowerShell 7（`pwsh`）
- DSH 安装目录可推断（`DSH_NODE_EXECUTABLE` / `DSH_INSTALL_DIR` / 开始菜单快捷方式 / PATH 里的 `node`）
- 至少一份可用的真实会话日志作为副本来源

## 测试专用包装器

`rebuild-header.ps1` 和 `patch-workspace.ps1` 的 `-Apply` 会强制检查"DSH 已退出"。在沙箱里测试时，用这个包装器让 `Get-Process` 返回空：

```powershell
# _tmp/run-without-dsh.ps1
function global:Get-Process {
    [CmdletBinding()]
    param([string]$Name)
    return @()
}
& '<skill>/scripts/rebuild-header.ps1' @args
exit $LASTEXITCODE
```

**只用于测试环境，不要在真实迁移里用。**

## 正常路径

| # | 测试 | 期望 |
|---|---|---|
| 1 | 正常 `-Apply` 迁移 | 帧数不变；第一帧之后字节逐字节相等；cwd 是新路径；分桶正确移动 |
| 2 | `cwd` 已是目标、桶还是旧桶 | 只挪桶；header 字节完全没变；旧位置清空 |
| 3 | `-NewCwd` 带尾斜杠 | 写入的 cwd 无尾斜杠 |
| 4 | 幂等重跑 | 第二次显示"已是目标路径且分桶正确，跳过" |
| 5 | 同目录有 v3 + v4 日志 | 选版本号最大的 v4；v3 原样不动 |
| 6 | 带 torn 尾帧（截掉末尾几字节） | 识别 `tornTail`；提示"含残缺尾帧"；原样保留 |
| 7 | 大文件（几百帧 / MB 级） | 帧数不变、正文一致，端到端跑通 |

## 失败路径（每条都必须拒绝且不留痕）

| # | 测试 | 期望 |
|---|---|---|
| 8 | 备份被改 1 字节 | 拒绝 `-Apply`（sha256 不符）；源文件 sha 未变；分桶未动 |
| 9 | 备份缺 `sessions` 目录 | 预检 FATAL，exit 1 |
| 10 | 同一 id 出现在两个分桶 | 报错拒绝，列出两个桶名 |
| 11 | 目标分桶已有同名会话目录 | 拒绝覆盖；旧位置保留 |
| 12 | 源文件第一帧已损坏（整文件被压成 1 帧） | 拒绝处理，提示源文件已损坏 |
| 13 | DSH 运行中执行 `-Apply` | FATAL，exit 1 |
| 14 | 迁移中途 DSH 被打开（TOCTOU 模拟） | 打完写盘后复查发现 → WARNING + exit 1 |

## 校验类

| # | 测试 | 期望 |
|---|---|---|
| 15 | 把某个会话整文件压成 1 帧后跑 `verify` | exit 1；同时报"header 帧不是恰好一行"和"磁盘会话数与后端 list() 不一致" |
| 16 | 目录名与 `header.id` 不符 | `inspect` 报 problem；`ok=false` |
| 17 | 两个工作区指向同一路径（大小写/尾斜杠变体） | `verify` 按 realpath 规范化后报重复，exit 1 |
| 18 | 清空 DSH 环境变量后跑 `verify` | 自动推断安装目录，正常验收 |
| 19 | `patch-workspace` 同路径 | 提示"已是目标路径，跳过"，exit 0 |
| 20 | `patch-workspace` 目标路径被别的 Workspace 占用 | 拒绝，exit 1 |

## 环境健壮性

| # | 测试 | 期望 |
|---|---|---|
| 21 | `TEMP` 指向含空格的目录 | 所有脚本仍正常；临时文件无残留 |
| 22 | Node 脚本超时（例如 5 秒脚本配 1 秒超时） | `TimedOut=true`，进程被杀，临时文件清掉 |
| 23 | 路径含中文 + 空格 | 全流程正常 |
| 24 | 环境变量在脚本结束后还原 | `ELECTRON_RUN_AS_NODE` / `MWK_LIB` 恢复原值 |

## 本次实测记录（DSH 0.3.0-rc.3，Windows 11）

24 项中已完成 15 项核心回归，全部通过；其余为环境类抽查。此外在一份多工作区、多会话的真实数据集上跑过 `verify.ps1`，全部通过，`exit 0`（会话与工作区数量不在此列出）。

已知未覆盖：

- POSIX 平台的目录 fsync（脚本在 win32 上直接跳过）
- DSH 版本升级后的格式兼容（`references/format.md` 有复核指引）