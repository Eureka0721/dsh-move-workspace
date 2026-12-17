# 会话日志格式与编码规则

会话格式 v4，文件 `session.v4.jsonl.zstd`。

> 实测基准：DSH 0.3.0-rc.3。DSH 升级后格式可能变；以实际安装目录里的源码为准（见文末「源码位置」）。

## 物理格式

拼接的多帧 zstd 容器：

```
[帧1: header 一行] [帧2: 事件批] [帧3: 事件批] ...
```

- 每帧独立可解压，带 checksum
- 第一帧**只含 header 那一行**，以 `\n` 结尾
- 读取时 `assertZstdHeaderFrame` 强校验：解压后必须 `indexOf('\n') === length - 1`
- 写入只追加，从不重写已有帧
- 文件末尾允许有一个被截断的帧（torn tail）：DSH 读取时会恢复其中的完整记录并截断坏尾。这不是损坏，工具应当原样保留它

### 帧结构（用于扫描边界）

```
4 字节  magic 0xFD2FB528（小端）
1 字节  frame header descriptor
          bit 7-6  contentSizeFlag
          bit 5    singleSegment
          bit 4    未用位，必须为 0
          bit 3    保留位，必须为 0      （代码检查 (d & 0x18) === 0 覆盖 bit4+bit3）
          bit 2    checksum
          bit 1-0  dictionaryID flag
N 字节  [window descriptor（singleSegment=0 时）]
        [dictionary ID]
        [content size]
循环    3 字节块头 + 块数据，直到 lastBlock 置位
        块头: bit0=lastBlock, bit1-2=blockType, 其余=blockSize
        blockType: 0=raw, 1=RLE(载荷固定1字节), 2=compressed, 3=保留(非法)
4 字节  checksum（若 checksum 位置位）
```

扫描时不需解压，只读字节结构即可确定帧边界。

## 分桶目录编码（`projectKey`）

由 `cwd` 生成单个目录名：

1. 分隔符 `/`、`\`、`:` 连续出现 → 合并为一个 `-`
2. `A-Za-z0-9._-` → 原样保留
3. 其它字符（中文、空格、`~` 等）→ `~` + 该字符 UTF-16 码元的大写 16 进制 4 位（`~` 本身也编码成 `~007E`）
4. 去掉结果开头的所有 `-`；若为空则用 `root`
5. 包成 `--{slug}--`；slug 超过 251 字符则截断

示例（按上面规则实际算得）：

```
D:\test\a-b          → D-test-a-b               → --D-test-a-b--
D:\测试\项目          → D-~6D4B~8BD5-~9879~76EE  → --D-~6D4B~8BD5-~9879~76EE--
C:\                  → C-                      → --C---
D:\test\my-project   → D-test-my-project       → --D-test-my-project--
```

注意：`C:\` 这类盘符根不会落到 `root`——只有去前导 `-` 后完全为空时才用 `root`。

### 路径身份校验

读取时会校验：文件实际路径 == 由 `header.cwd` 推导出的期望路径（`assertStoredIdentity`）。

**header.cwd 与分桶目录名必须同时改。** 只改一个 → 校验失败 → 会话消失或读成损坏。

## header 字段

当前格式（v4）首行：

```json
{
  "type": "session",
  "version": 4,
  "id": "session-xxx",
  "createdAt": 1797495630634,
  "cwd": "D:\\test\\my-project",
  "isSeeded": false,
  "delegationDepth": 0,
  "agentPreset": "standard",
  "parentSession": "session-yyy",
  "origin": "subagent"
}
```

必需：`type`、`version`、`id`、`createdAt`、`isSeeded`、`delegationDepth`
可选：`cwd`、`parentSession`、`origin`、`agentPreset`

**不要增删字段**，只改 `cwd` 的值。

已废弃字段 `sandboxMode`、`approvalPolicy` 若出现会导致整个文件被拒绝。

## workspace.json 结构

```json
{
  "unit": { "name": "workspace", "version": 2 },
  "global": {
    "initialized": true,
    "defaultWorkspaceId": "uuid",
    "workspaceIds": ["uuid1", "uuid2"],
    "archivedSessionIds": ["session-x"],
    "pinnedSessionIds": []
  },
  "tables": {
    "workspaces": {
      "uuid1": {
        "path": "D:\\test\\my-project",
        "title": "项目名",
        "sessionIds": ["session-a", "session-b"],
        "createdAt": "ISO-8601",
        "updatedAt": "ISO-8601"
      }
    }
  }
}
```

- `path` 是 `fs.realpath` 后的规范路径
- 同一路径只能有一条记录
- `workspaceIds` 决定显示顺序
- `sessionIds` 顺序即会话在界面中的顺序

## 会话归属规则

会话加入某工作区，需同时满足：

1. 该工作区的 `sessionIds` 包含此会话 id
2. 此会话 `header.cwd` 经 `realpath` 后等于该工作区 `path`

两个条件都是必要的。迁移时必须同时满足。

### 例外：目录缺失时保留归属

若 `header.cwd` 是完全限定路径但 `realpath`/`stat` 返回 `ENOENT`，已有候选**保留记账**。

这意味着：目录暂时搬走后，旧会话不会立刻从工作区消失（前提是它本来就在 `sessionIds` 里）。

但目录恢复后若路径变了，仍会失配。

## 源码位置

| 行为 | 文件 |
|---|---|
| 分桶编码 `projectKey` | `dsh-session-persistence-jsonl/src/format.ts` |
| 第一帧校验 `assertZstdHeaderFrame` | `dsh-session-persistence-jsonl/src/index.ts` |
| 路径身份校验 `assertStoredIdentity` | 同上 |
| 帧扫描 `scanZstdFrames` | `dsh-session-persistence-jsonl/src/zstd.ts` |
| 路径唯一性 `realpathNormalize` | `dsh-workspace/src/paths.ts` |
| 归属校验 `attachSession` | `dsh-workspace/src/entity.ts` |
| 首次归组 `bootstrap` | `dsh-workspace/src/index.ts` |
| 目录校验 `ensure` | `dsh-working-directory/src/index.ts` |

路径前缀：`<安装目录>/resources/app.asar/dsh/node_modules/@deepseek-ai/`