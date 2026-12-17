# 重建会话日志 header 的 cwd：只重压第一帧，事件正文原样保留。
#
# 用法:
#   预览（默认，不改任何文件）:
#     pwsh -File rebuild-header.ps1 -SessionId <id> -NewCwd <新路径>
#   实际执行（必须先预览确认过）:
#     pwsh -File rebuild-header.ps1 -SessionId <id> -NewCwd <新路径> -BackupDir <备份目录> -Apply
#   批量（多个会话，全部预览；加 -Apply 才写）:
#     pwsh -File rebuild-header.ps1 -SessionIds <id1>,<id2> -NewCwd <新路径> -BackupDir <备份目录> [-Apply]
#
# 安全性：
#   - 默认 dry-run，只报告将要做什么
#   - -Apply 前强制检查 DSH 未运行、备份存在
#   - 四项校验任一失败即中止，不写该会话
#   - 先移分桶、后写 header；写失败会自动回滚目录移动
#   - 目标分桶已存在同名会话目录时拒绝处理（不覆盖）
#   - 原子替换（写临时文件 -> rename）

param(
    [string]$SessionId = '',
    [string]$SessionIds = '',
    [Parameter(Mandatory = $true)]
    [string]$NewCwd,
    [string]$BackupDir = '',
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

# 支持 -SessionId 单个；-SessionIds 逗号或分号分隔的字符串
$idList = [System.Collections.Generic.List[string]]::new()
if ($SessionId) { $idList.Add($SessionId.Trim()) }
if ($SessionIds) {
    foreach ($piece in ($SessionIds -split '[,;]')) {
        $t = $piece.Trim()
        if ($t) { $idList.Add($t) }
    }
}
$idsFinal = @($idList | Select-Object -Unique)
if ($idsFinal.Count -eq 0) { Write-Output 'FATAL: 需要 -SessionId 或 -SessionIds'; exit 1 }
Write-Output ('将处理 ' + $idsFinal.Count + ' 个会话: ' + ($idsFinal -join ', '))

. (Join-Path $PSScriptRoot 'common.ps1')
$dsh = Join-Path $env:USERPROFILE '.dsh'
$node = Get-DshNodeOrExit

# ---- 预检 1: 新路径必须是存在的目录 ----
try {
    $canon = [System.IO.Path]::GetFullPath($NewCwd)
    if (-not (Test-Path -LiteralPath $canon -PathType Container)) {
        Write-Output ("FATAL: 新路径不是已存在的目录: " + $canon); exit 1
    }
    Write-Output ("✓ 预检: 新路径存在 -> " + $canon)
} catch {
    Write-Output ("FATAL: 新路径无效: " + $_.Exception.Message); exit 1
}

# ---- 预检 2: 备份（仅 Apply 时强制）----
if ($Apply) {
    if (-not $BackupDir) {
        Write-Output 'FATAL: -Apply 必须提供 -BackupDir（含 workspace.json 和 sessions 备份）'
        exit 1
    }
    if (-not (Test-Path -LiteralPath $BackupDir)) { Write-Output ('FATAL: 备份目录不存在: ' + $BackupDir); exit 1 }
    $bkFiles = @(Get-ChildItem -LiteralPath $BackupDir -Recurse -File -ErrorAction SilentlyContinue)
    if ($bkFiles.Count -eq 0) { Write-Output ('FATAL: 备份目录为空: ' + $BackupDir); exit 1 }
    if (-not (Test-Path -LiteralPath (Join-Path $BackupDir 'workspace.json'))) {
        Write-Output ('FATAL: 备份中缺少 workspace.json: ' + $BackupDir); exit 1
    }
    if (-not (Test-Path -LiteralPath (Join-Path $BackupDir 'sessions'))) {
        Write-Output ('FATAL: 备份中缺少 sessions 目录: ' + (Join-Path $BackupDir 'sessions')); exit 1
    }
    Write-Output ("✓ 预检: 备份存在 (" + $bkFiles.Count + " 个文件) -> " + $BackupDir)
}

# ---- 预检 3: DSH 必须已退出（仅 Apply 时强制）----
if ($Apply) {
    $procs = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
        Write-Output ('FATAL: DSH 仍在运行 (PID: ' + ($procs.Id -join ',') + ')')
        Write-Output '必须先完全退出 DSH，否则 workspace.json 会被内存写回覆盖。'
        exit 1
    }
    Write-Output '✓ 预检: DSH 已退出'
}

$js = @'
const fs=require('node:fs'),path=require('node:path'),zlib=require('node:zlib');
const {scanFrames,pickLog,projectKey,sha,writeAtomic,CHECKSUM_OPTS}=require(process.env.MWK_LIB);

// 作为文件运行时 argv[0]=node, argv[1]=脚本路径, argv[2]=参数文件路径
const argsFile=process.argv[2];
const args=JSON.parse(fs.readFileSync(argsFile,'utf8'));
const DSH=path.join(process.env.USERPROFILE,'.dsh');
const root=path.join(DSH,'sessions');
const results=[];

// 新路径用 realpath 规范化（与 DSH 的 realpathNormalize 同口径），后续一律用 newCwd
let newCwd;
try { newCwd=fs.realpathSync(args.newCwd); }
catch(e){ console.log(JSON.stringify([{id:'(新路径)',error:'新路径 realpath 失败: '+e.message}])); process.exit(0); }

const backupRoot = args.backupDir ? path.join(args.backupDir,'sessions') : null;

function findSession(id, rootDir){
  const base=rootDir||root;
  const hits=[];
  for(const proj of fs.readdirSync(base,{withFileTypes:true})){
    if(!proj.isDirectory()) continue;
    const sdir=path.join(base,proj.name,id);
    if(!fs.existsSync(sdir)) continue;
    const sel=pickLog(sdir);
    if(!sel) continue;
    if(sel.uncompressed) throw new Error('会话使用未压缩 jsonl（'+sel.file+'），本脚本只支持 zstd 格式');
    hits.push({bucket:proj.name, dir:sdir, path:path.join(sdir,sel.file), logFile:sel.file, generation:sel.version, otherGenerations:sel.others});
  }
  if(hits.length===0) return null;
  if(hits.length>1){ const e=new Error('同一会话 id 出现在多个分桶中，DSH 会拒绝加载；请先人工确认保留哪一份: '+hits.map(h=>h.bucket).join(' | ')); e.duplicateBuckets=hits.map(h=>h.bucket); throw e; }
  return hits[0];
}

for(const id of args.ids){
  const r={id};
  let movedFrom=null, movedToDir=null;
  try{
    const found=findSession(id);
    if(!found){ r.error='找不到会话'; results.push(r); continue; }
    const buf=fs.readFileSync(found.path);
    const sc=scanFrames(buf);
    if(sc.frames.length===0){ r.error='没有可读帧'; results.push(r); continue; }
    r.framesBefore=sc.frames.length;
    r.sizeBefore=buf.length;
    r.bucketBefore=found.bucket;

    const f0=buf.subarray(sc.frames[0].start,sc.frames[0].end);
    const pt=zlib.zstdDecompressSync(f0);
    if(!(pt.length>0 && pt.indexOf(0x0A)===pt.length-1)){
      r.error='第一帧当前就不是恰好一行，源文件已损坏，拒绝处理';
      results.push(r); continue;
    }
    const hdr=JSON.parse(pt.toString('utf8').replace(/\n$/,''));
    if(hdr.id!==id){ r.error='header id 不匹配: '+hdr.id; results.push(r); continue; }
    r.oldCwd=hdr.cwd;
    r.newCwd=newCwd;

    r.newBucket=projectKey(newCwd);
    r.needsMove=(found.bucket!==r.newBucket);
    const cwdAlready=(hdr.cwd===newCwd);
    if(sc.tornStart!==undefined) r.tornTail=true;
    if(found.otherGenerations && found.otherGenerations.length) r.otherGenerations=found.otherGenerations;

    // 已经全对：不管是 cwd 还是分桶都无需动
    if(cwdAlready && !r.needsMove){
      r.status='已是目标路径且分桶正确，跳过';
      results.push(r); continue;
    }
    // -Apply: 先核对备份里的该会话文件与当前一致（sha256），确保有可靠回退点
    if(args.apply){
      if(!backupRoot) throw new Error('-Apply 需要备份目录');
      const bk=findSession(id, backupRoot);
      if(!bk) throw new Error('备份中找不到该会话的日志，拒绝 -Apply（备份不完整）');
      const bbuf=fs.readFileSync(bk.path);
      if(sha(bbuf)!==sha(buf)) throw new Error('备份中的会话日志与当前文件不一致（sha256 不同），备份可能已过期或被改动，拒绝 -Apply');
      r.backupVerified=true;
    }
    // 目标分桶已存在同名会话目录：拒绝，不覆盖
    if(r.needsMove){
      const targetExists=path.join(root,r.newBucket,id);
      if(fs.existsSync(targetExists)) throw new Error('目标分桶已存在同名会话目录，拒绝覆盖: '+path.relative(root,targetExists));
    }

    let rebuilt=buf;
    if(!cwdAlready){
      hdr.cwd=newCwd;
      const newHdrLine=JSON.stringify(hdr)+'\n';
      const newFrame0=zlib.zstdCompressSync(Buffer.from(newHdrLine,'utf8'),CHECKSUM_OPTS);
      // 第一帧之后的全部字节原样保留（含其余帧、含可能存在的 torn 尾帧）
      const rest = buf.subarray(sc.frames[0].end);
      rebuilt=Buffer.concat([newFrame0,rest]);

      const sc2=scanFrames(rebuilt);
      // 校验 1: 完整帧数不变
      if(sc2.frames.length!==sc.frames.length){
        r.error='校验失败: 帧数变化 '+sc.frames.length+' -> '+sc2.frames.length;
        results.push(r); continue;
      }
      // 校验 2: torn 状态一致
      if((sc2.tornStart===undefined)!==(sc.tornStart===undefined)){
        r.error='校验失败: 尾帧残缺状态发生变化';
        results.push(r); continue;
      }
      // 校验 3: 第一帧恰好一行
      const v0=zlib.zstdDecompressSync(rebuilt.subarray(sc2.frames[0].start,sc2.frames[0].end));
      if(!(v0.length>0 && v0.indexOf(0x0A)===v0.length-1)){
        r.error='校验失败: 新第一帧不是恰好一行';
        results.push(r); continue;
      }
      // 校验 4: 第一帧之后的所有字节（事件正文 + 可能的 torn 尾帧）逐字节一致
      if(!rebuilt.subarray(sc2.frames[0].end).equals(buf.subarray(sc.frames[0].end))){
        r.error='校验失败: 第一帧之后的字节不一致';
        results.push(r); continue;
      }
      // 校验 5: 新 header 的 cwd 正确
      if(JSON.parse(v0.toString('utf8').split('\n')[0]).cwd!==newCwd){
        r.error='校验失败: 新 header cwd 错误';
        results.push(r); continue;
      }
    } else {
      r.headerAlreadyTarget=true;  // 仅需挪桶
    }

    r.sizeAfter=rebuilt.length;
    r.bytesDelta=rebuilt.length-buf.length;
    r.verified=true;

    if(args.apply){
      if(r.needsMove){
        // 先移桶：把整个会话目录搬到新分桶
        const newDir=path.join(root,r.newBucket,id);
        fs.mkdirSync(path.dirname(newDir),{recursive:true});
        fs.renameSync(found.dir,newDir);
        movedFrom=found.dir; movedToDir=newDir;
        r.movedTo=path.relative(root,newDir);

        if(!cwdAlready){
          // 再在新位置写 header（外层 try 会兜底回滚目录移动）
          const target=path.join(newDir,path.basename(found.path));
          writeAtomic(target,rebuilt);
          r.written=true;
          r.status='已移动分桶并写入 header';
        } else {
          r.status='已移动分桶（header 已是目标路径，仅挪桶）';
        }
      } else {
        writeAtomic(found.path,rebuilt);
        r.written=true;
        r.status='已写入（无需移动分桶）';
      }
    } else {
      r.status='预览通过（未写入）';
    }
  }catch(e){
    r.error=e.message;
    // 若已经移动过目录而后面失败，尝试回滚目录移动
    if(movedToDir && movedFrom && fs.existsSync(movedToDir) && !fs.existsSync(movedFrom)){
      try{ fs.renameSync(movedToDir,movedFrom); r.rollback='已回滚目录移动'; }
      catch(e2){ r.rollbackError='回滚目录移动也失败: '+e2.message; }
    }
  }
  results.push(r);
}
console.log(JSON.stringify(results,null,2));
'@

$payload = @{
    ids = @($idsFinal)
    newCwd = $canon
    apply = [bool]$Apply
    backupDir = $BackupDir
} | ConvertTo-Json -Depth 5 -Compress

$r = Invoke-MwkNode -Node $node -Script $js -ArgsJson $payload -TimeoutSec 120
if ($r.TimedOut) { Write-Output ("FATAL: 重建脚本超时（>{0} 秒）" -f $r.TimeoutSec); exit 1 }
if ($r.ExitCode -ne 0) { Write-Output ("FATAL: 重建脚本失败 退出码=" + $r.ExitCode); Write-Output $r.StdErr; exit 1 }
if ($r.StdErr -and $r.StdErr.Trim()) { Write-Output '--- stderr ---'; Write-Output $r.StdErr }

$results = $r.StdOut | ConvertFrom-Json
$failed = 0

# TOCTOU 缓解：-Apply 期间 DSH 若被重新打开，写出的状态可能随后被它内存里的旧快照写回。
$dshAfter = @()
if ($Apply) { $dshAfter = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue) }

Write-Output ''
Write-Output ('模式: ' + $(if ($Apply) { '应用到磁盘' } else { '仅预览 (dry-run)' }))
Write-Output ''

foreach ($r in @($results)) {
    if ($r.error) {
        $failed++
        Write-Output ("✗ {0}" -f $r.id)
        Write-Output ("    {0}" -f $r.error)
        if ($r.rollback) { Write-Output ("    {0}" -f $r.rollback) }
        if ($r.rollbackError) { Write-Output ("    {0}" -f $r.rollbackError) }
        continue
    }
    Write-Output ("√ {0}" -f $r.id)
    Write-Output ("    cwd: {0}  ->  {1}" -f $r.oldCwd, $r.newCwd)
    if ($null -ne $r.framesBefore) {
        Write-Output ("    帧数: {0} (不变)   大小: {1} -> {2} ({3:+#;-#;0})" -f $r.framesBefore, $r.sizeBefore, $r.sizeAfter, $r.bytesDelta)
    }
    Write-Output ("    分桶: {0}{1}" -f $r.bucketBefore, $(if ($r.needsMove) { '  ->  ' + $r.newBucket } else { '  (无需移动)' }))
    Write-Output ("    状态: {0}{1}" -f $r.status, $(if ($r.movedTo) { ' ; 已移动到 ' + $r.movedTo } else { '' }))
    if ($r.tornTail) { Write-Output '    (含残缺尾帧：已原样保留，DSH 可自行恢复)' }
    if ($r.otherGenerations) { Write-Output ('    (另有旧代文件未改动: ' + ($r.otherGenerations -join ', ') + ')') }
}

Write-Output ''
if ($failed -gt 0) { Write-Output ("失败 {0} 个，成功 {1} 个" -f $failed, (@($results).Count - $failed)); exit 1 }
Write-Output ("全部 {0} 个会话处理完成" -f @($results).Count)
if (-not $Apply) { Write-Output '这是预览结果，未修改任何文件。确认无误后加 -Apply 执行。' }
if ($dshAfter.Count -gt 0) {
    Write-Output ''
    Write-Output ('WARNING: -Apply 期间检测到 DSH 被打开了（PID: ' + ($dshAfter.Id -join ',') + '），结果可能被它写回覆盖。')
    Write-Output '请完全关闭 DSH 后重跑 verify.ps1 确认；不要直接相信本次结果。'
    exit 1
}