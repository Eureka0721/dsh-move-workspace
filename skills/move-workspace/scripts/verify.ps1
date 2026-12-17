# 验收：检查迁移后的工作区与会话是否一致。全程只读。
# 用法: pwsh -File verify.ps1 [-Target <新路径关键词>]
param(
    [string]$Target = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$dsh = Join-Path $env:USERPROFILE '.dsh'
$node = Get-DshNodeOrExit

$inspect = Join-Path $PSScriptRoot 'inspect.ps1'
if (-not (Test-Path -LiteralPath $inspect)) { Write-Output ('FATAL: 缺少 inspect.ps1: ' + $inspect); exit 1 }

# ---- 1. 结构巡检（复用 inspect.ps1）----
Write-Output '===== 结构巡检 ====='
$dispArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $inspect)
if ($Target) { $dispArgs += @('-Target', $Target) }
$report = & pwsh @dispArgs 2>&1 | Out-String
$inspectExit = $LASTEXITCODE
Write-Output $report
if ($inspectExit -ne 0) { Write-Output ('FATAL: 巡检脚本失败 退出码=' + $inspectExit); exit 1 }

# 同时取机器可读的巡检结果，用于判定（上面的人读报告只是展示）
$jsonArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $inspect, '-Json')
$jsonText = & pwsh @jsonArgs 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) { Write-Output 'FATAL: 巡检 JSON 输出失败'; exit 1 }
try { $insp = $jsonText | ConvertFrom-Json } catch { Write-Output ('FATAL: 巡检 JSON 解析失败: ' + $_.Exception.Message); exit 1 }
$problems = @($insp.problems)

# ---- 2. 用 DSH 自身后端加载全部会话 ----
Write-Output '===== 后端加载校验 ====='

# DSH_INSTALL_DIR 只在 DSH 进程内存在；退出 DSH 后在普通终端运行时要自行推断
if (-not $env:DSH_INSTALL_DIR) {
    $exeDir = Split-Path -Parent $node
    $asar = Join-Path $exeDir 'resources\app.asar'
    if (Test-Path -LiteralPath $asar) {
        $env:DSH_INSTALL_DIR = Join-Path $asar 'dsh\node_modules\@deepseek-ai\dsh'
        Write-Output ('  DSH_INSTALL_DIR 未设置，已按 DSH 安装目录推断: ' + $env:DSH_INSTALL_DIR)
    }
}
if (-not $env:DSH_INSTALL_DIR) {
    Write-Output 'FATAL: 无法确定 DSH 安装目录（DSH_INSTALL_DIR 未设置，且 node 不是 DSH 自带程序）。'
    Write-Output '  请设置 $env:DSH_INSTALL_DIR （形如 <安装目录>\resources\app.asar\dsh\node_modules\@deepseek-ai\dsh）后重试。'
    exit 1
}

$env:ELECTRON_RUN_AS_NODE = '1'
try {
    $js = @'
const path=require('node:path'),fs=require('node:fs');
const base=path.join(process.env.DSH_INSTALL_DIR||'', '..');
(async()=>{
  const { Context }=await import('file://'+path.join(base,'cordis','lib','index.js').replace(/\\/g,'/'));
  const mod=await import('file://'+path.join(base,'dsh-session-persistence-jsonl','lib','index.js').replace(/\\/g,'/'));
  const svc=new mod.JsonlSessionPersistence(new Context(),{root:path.join(process.env.USERPROFILE,'.dsh','sessions'),compression:'zstd'});
  const snaps=await svc.list();
  const out={total:snaps.length,ok:0,bad:[],ownership:[],dupPaths:[]};
  for(const s of snaps){
    try{
      const h=await svc.open(s.header.id,'read');
      const r=await h.read(0,1000000);
      const n=(Array.isArray(r)?r:(r&&r.events)||[]).length;
      if(h.close) await h.close();
      if(n<1) throw new Error('零事件');
      out.ok++;
    }catch(e){ out.bad.push({id:s.header.id,error:e.message}); }
  }
  // 归属校验: sessionIds 中的每个会话, header.cwd 经 realpath 后必须等于工作区 path
  try{
    const ws=JSON.parse(fs.readFileSync(path.join(process.env.USERPROFILE,'.dsh','storages','workspace.json'),'utf8'));
    const hdr=new Map(snaps.map(s=>[s.header.id,s.header]));
    // 重复路径：按 realpath 规范化后比较（大小写、尾斜杠、链接别名都算同一路径）
    const seenPaths=new Map();
    for(const [wid,w] of Object.entries(ws.tables.workspaces||{})){
      let key;
      try{ key=fs.realpathSync(w.path); }catch(e){ key=path.resolve(w.path); }
      if(process.platform==='win32') key=String(key).toLowerCase();
      if(seenPaths.has(key)){
        const prev=seenPaths.get(key);
        out.dupPaths.push({key,titles:prev.titles.concat(w.title),ids:prev.ids.concat(wid)});
      } else seenPaths.set(key,{titles:[w.title],ids:[wid]});
    }
    for(const [wid,w] of Object.entries(ws.tables.workspaces||{})){
      for(const sid of (w.sessionIds||[])){
        const h=hdr.get(sid);
        if(!h){ out.ownership.push({workspace:w.title,id:sid,error:'会话不在后端 list 中'}); continue; }
        let rp=null; try{ rp=fs.realpathSync(h.cwd); }catch(e){ rp=null; }
        if(rp!==w.path) out.ownership.push({workspace:w.title,id:sid,error:'header.cwd 解析为 '+JSON.stringify(rp)+' != '+JSON.stringify(w.path)});
      }
    }
  }catch(e){ out.ownership.push({workspace:'(读取 workspace.json 失败)',id:'',error:e.message}); }
  console.log(JSON.stringify(out));
})().catch(e=>{console.log(JSON.stringify({fatal:e.message+' @ '+base}));process.exit(1)});
'@
    $run = Invoke-MwkNode -Node $node -Script $js -TimeoutSec 300
    if ($run.TimedOut) { Write-Output ("FATAL: 后端校验超时（>{0} 秒）" -f $run.TimeoutSec); exit 1 }
    if ($run.ExitCode -ne 0) { Write-Output ('FATAL: 后端校验失败 ' + $run.StdErr); exit 1 }
    if ($run.StdErr -and $run.StdErr.Trim()) { Write-Output '--- stderr ---'; Write-Output $run.StdErr }
    $res = $run.StdOut | ConvertFrom-Json
} finally {
    Remove-Item Env:\ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue
}

if ($res.fatal) { Write-Output ('FATAL: ' + $res.fatal); exit 1 }
Write-Output ("  会话总数: " + $res.total)
Write-Output ("  加载成功: " + $res.ok)
if (@($res.bad).Count -gt 0) {
    Write-Output '  加载失败:'
    foreach ($b in @($res.bad)) { Write-Output ("    ✗ " + $b.id + " -> " + $b.error) }
} else {
    Write-Output '  加载失败: 0'
}

# 磁盘上的会话目录数（每个目录含至少一个 session*.jsonl[.zstd]）
$sessionsRoot = Join-Path $dsh 'sessions'
$diskSessions = 0
if (Test-Path -LiteralPath $sessionsRoot) {
    $logFiles = @(Get-ChildItem -LiteralPath $sessionsRoot -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^session.*\.jsonl(\.zstd)?$' })
    $diskSessions = @($logFiles | Select-Object -ExpandProperty DirectoryName -Unique).Count
}
Write-Output ("  磁盘会话目录数: " + $diskSessions)
$diskMismatch = ($diskSessions -ne $res.total)
if ($diskMismatch) { Write-Output '  ✗ 磁盘会话数与后端 list() 返回数不一致：可能有会话被静默跳过' }

# 归属校验
$ownMis = @($res.ownership)
if ($ownMis.Count -gt 0) {
    Write-Output '  归属校验失败:'
    foreach ($o in $ownMis) { Write-Output ("    ✗ [" + $o.workspace + "] " + $o.id + " -> " + $o.error) }
} else {
    Write-Output '  ✓ 归属校验通过（sessionIds 中每个会话的 header.cwd 均指向对应工作区）'
}

# 巡检 problems
if ($problems.Count -gt 0) {
    Write-Output '  巡检问题:'
    foreach ($p in $problems) { Write-Output ("    ! " + $p) }
} else {
    Write-Output '  巡检问题: 0'
}

# ---- 3. workspace.json 一致性 ----
Write-Output '===== 工作区一致性 ====='
$wsPath = Join-Path $dsh 'storages\workspace.json'
$ws = Get-Content -LiteralPath $wsPath -Raw -Encoding UTF8 | ConvertFrom-Json

$dup = @($res.dupPaths | Where-Object { $_ })
if ($dup.Count -gt 0) {
    Write-Output '  ✗ 存在重复路径（按 realpath 规范化后比较）:'
    foreach ($d in $dup) { Write-Output ("     " + $d.key + "  <- " + ($d.titles -join ' | ')) }
} else {
    Write-Output '  ✓ 无重复路径'
}

$missing = @()
foreach ($p in $ws.tables.workspaces.PSObject.Properties) {
    if (-not (Test-Path -LiteralPath $p.Value.path -PathType Container)) { $missing += $p.Value.path }
}
if ($missing.Count -gt 0) {
    Write-Output '  ✗ 目录不存在:'
    foreach ($m in $missing) { Write-Output ("     " + $m) }
} else {
    Write-Output '  ✓ 所有工作区目录存在'
}

Write-Output ''
Write-Output '===== 汇总 ====='
$pass = ($res.ok -eq $res.total) -and ($res.total -eq $diskSessions) -and ($ownMis.Count -eq 0) -and `
        ($dup.Count -eq 0) -and ($missing.Count -eq 0) -and ($problems.Count -eq 0)
if ($pass) {
    Write-Output '✓ 全部检查通过'
    exit 0
} else {
    $reasons = @()
    if ($res.ok -ne $res.total) { $reasons += '有会话加载失败' }
    if ($res.total -ne $diskSessions) { $reasons += '磁盘会话数比后端 list() 多（有会话被静默跳过）' }
    if ($ownMis.Count -gt 0) { $reasons += '有会话归属不符' }
    if ($dup.Count -gt 0) { $reasons += '有重复路径' }
    if ($missing.Count -gt 0) { $reasons += '有工作区目录不存在' }
    if ($problems.Count -gt 0) { $reasons += '巡检报告有问题' }
    Write-Output ('✗ 存在问题: ' + ($reasons -join '；'))
    exit 1
}