# 修复已整文件重压损坏的会话日志

这不是常规操作，是**事故恢复**。只有会话日志已经坏了（第一帧包含多行、会话打不开）时才需要。

## 先确认是否真的坏了

```powershell
pwsh -File skills\move-workspace\scripts\inspect.ps1
```

看输出里有没有：

```
! 会话 header 帧不是恰好一行(已损坏): <session-id>
```

有 → 继续往下。没有 → 别走这条路。

## 为什么会坏

会话日志是多帧 zstd 拼接容器：

```
[帧1: 只有 header 一行] [帧2: 事件批] [帧3: 事件批] ...
```

DSH 读取时校验 `assertZstdHeaderFrame`：解压第一帧，结果必须**恰好一行且以换行结尾**。

只要有人把整个文件解压后整体重压（`zstdDecompressSync(整个文件)` → `zstdCompressSync(...)`），所有帧就合并成 1 帧，第一帧含全部内容 → 校验失败 → 会话打不开。

事件正文通常完好（sha256 一致），坏的只是帧封装。

## 恢复步骤

前提：**有一份损坏前的备份**（`workspace.json` + `sessions`）。没有备份就恢复不了，如实告诉用户。

1. **完全退出 DSH。**
2. 从备份里找到该会话**原始文件**（帧结构正常的那个）。
3. **先把它复制回 live 的 `~/.dsh/sessions/<分桶>/<会话id>/`** —— 脚本没有 `-Root` 之类的参数，只能处理 live 路径下的文件。
4. 对 live 的这份文件跑：

   ```powershell
   # 先预览
   pwsh -File skills\move-workspace\scripts\rebuild-header.ps1 `
     -SessionId <id> -NewCwd <新路径>

   # 确认后再写
   pwsh -File skills\move-workspace\scripts\rebuild-header.ps1 `
     -SessionId <id> -NewCwd <新路径> -BackupDir <备份目录> -Apply
   ```

5. 跑 `verify.ps1` 确认。

## 为什么不能"就地修复"

`rebuild-header.ps1` 检测到源文件第一帧非单行时会**主动拒绝处理**，防止二次破坏。它不会试图猜原来的帧边界 —— 那个信息在压平时就已经丢失了，只能从备份里找回来。

## 如果连备份都没有

帧边界确实丢失了，无法精确还原。可选项：

- 接受"整份历史压成一帧"的现状，会话仍然打不开；
- 用 SDK 的 `setWorkingDirectory` 让新会话可用，旧历史放弃；
- 从更早的备份、其他机器或云同步历史里找原始文件。

不要尝试"猜帧边界"的脚本：zstd 帧头里有校验和与字典 ID，盲猜极易产出更难恢复的文件。