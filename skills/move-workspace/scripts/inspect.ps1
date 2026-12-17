# 只读巡检：列出工作区、会话、帧结构状态。绝不修改任何文件。
# 用法: pwsh -File inspect.ps1 [-Target <工作区路径关键词>] [-Json]
#   -Json: 只输出机器可读的 JSON（供 verify.ps1 判定）；默认输出人读报告
param(
    [string]$Target = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$dsh = Join-Path $env:USERPROFILE '.dsh'
$node = Get-DshNodeOrExit

$wsPath = Join-Path $dsh 'storages\workspace.json'
if (-not (Test-Path -LiteralPath $wsPath)) { Write-Output "FATAL: 找不到 $wsPath"; exit 1 }

$js = @'
const fs=require('node:fs'),path=require('node:path'),zlib=require('node:zlib');
const {scanFrames,pickLog,projectKey}=require(process.env.MWK_LIB);
const DSH=path.join(process.env.USERPROFILE,'.dsh');

const ws=JSON.parse(fs.readFileSync(path.join(DSH,'storages','workspace.json'),'utf8'));
const out={workspaces:[],sessions:[],problems:[]};

for(const [wid,r] of Object.entries(ws.tables.workspaces)){
  let real=null, ok=false;
  try{ real=fs.realpathSync(r.path); ok=fs.statSync(real).isDirectory(); }catch(e){ }
  out.workspaces.push({
    id:wid, title:r.title, path:r.path, exists:ok,
    canonical:(real===r.path), sessionIds:r.sessionIds.length, sessions:r.sessionIds
  });
  if(!ok) out.problems.push('工作区目录不存在: '+r.title+' -> '+r.path);
}

const root=path.join(DSH,'sessions');
if(fs.existsSync(root)){
  for(const proj of fs.readdirSync(root,{withFileTypes:true})){
    if(!proj.isDirectory()) continue;
    for(const sd of fs.readdirSync(path.join(root,proj.name),{withFileTypes:true})){
      if(!sd.isDirectory()) continue;
      const sdir=path.join(root,proj.name,sd.name);
      const rec={id:sd.name, bucket:proj.name, log:null, generation:null,
                 size:null,frames:null,headerOneLine:null,cwd:null,formatVersion:null,ok:false};
      let sel=null;
      try{ sel=pickLog(sdir); }catch(e){ out.problems.push('读取日志失败: '+sd.name+' -> '+e.message); out.sessions.push(rec); continue; }
      if(!sel){ out.problems.push('会话无日志: '+proj.name+'/'+sd.name); out.sessions.push(rec); continue; }
      rec.log=sel.file; rec.generation=sel.version;
      if(sel.others && sel.others.length) rec.otherGenerations=sel.others;
      if(sel.uncompressed){ out.problems.push('会话使用未压缩 jsonl（本工具只支持 zstd）: '+sd.name); out.sessions.push(rec); continue; }
      const p=path.join(sdir,sel.file);
      rec.size=fs.statSync(p).size;
      try{
        const buf=fs.readFileSync(p);
        const sc=scanFrames(buf);
        rec.frames=sc.frames.length;
        if(sc.torn!==undefined) rec.tornTail=true;   // 不算问题：DSH 可自行恢复
        if(sc.frames.length===0){ out.problems.push('会话没有完整帧: '+sd.name); out.sessions.push(rec); continue; }
        const f0=buf.subarray(sc.frames[0].start,sc.frames[0].end);
        const pt=zlib.zstdDecompressSync(f0);
        rec.headerOneLine = pt.length>0 && pt.indexOf(0x0A)===pt.length-1;
        if(!rec.headerOneLine) out.problems.push('会话 header 帧不是恰好一行(已损坏): '+sd.name);
        const h=JSON.parse(pt.toString('utf8').split('\n')[0]);
        rec.cwd=h.cwd; rec.formatVersion=h.version;
        rec.headerId=h.id;
        rec.idMatches=(h.id===sd.name);
        if(!rec.idMatches) out.problems.push('会话目录名与 header.id 不符: 目录='+sd.name+' header.id='+h.id);
        const expectedBucket = h.cwd===undefined ? '--_no-cwd--' : projectKey(h.cwd);
        rec.bucketMatches = (expectedBucket===proj.name);
        if(!rec.bucketMatches) out.problems.push('分桶与 cwd 不符: '+sd.name+' 实际='+proj.name+' 期望='+expectedBucket);
        rec.ok = rec.headerOneLine && rec.bucketMatches && rec.idMatches;
      }catch(e){ out.problems.push('会话读取失败: '+sd.name+' -> '+e.message); }
      out.sessions.push(rec);
    }
  }
}

console.log(JSON.stringify(out,null,2));
'@

$r = Invoke-MwkNode -Node $node -Script $js -TimeoutSec 120
if ($r.TimedOut) { Write-Output ("FATAL: 巡检脚本超时（>{0} 秒）" -f $r.TimeoutSec); exit 1 }
if ($r.ExitCode -ne 0) { Write-Output ("FATAL: 巡检脚本失败 退出码=" + $r.ExitCode); Write-Output $r.StdErr; exit 1 }
if ($r.StdErr -and $r.StdErr.Trim()) { Write-Output '--- stderr ---'; Write-Output $r.StdErr }

$raw = $r.StdOut
$data = $raw | ConvertFrom-Json
$sessions = @($data.sessions)
$workspaces = @($data.workspaces)

if ($Json) {
    # 机器可读模式：原样输出 node 产出的 JSON
    Write-Output $raw
    exit 0
}

Write-Output '=== 工作区 ==='
foreach ($w in $workspaces) {
    $mark = if (-not $w.exists) { '!!' } elseif (-not $w.canonical) { '~~' } else { '  ' }
    Write-Output ("$mark {0,-24} {1}  会话={2}  canonical={3}" -f $w.title, $w.path, $w.sessionIds, $w.canonical)
}

Write-Output ''
Write-Output '=== 会话 ==='
foreach ($s in $sessions) {
    $mark = if (-not $s.ok) { '!!' } else { '  ' }
    Write-Output ("$mark {0,-42} 帧={1,-5} 大小={2,-9} 格式v{3} cwd={4}" -f $s.id, $s.frames, $s.size, $s.formatVersion, $s.cwd)
}

Write-Output ''
if (@($data.problems).Count -gt 0) {
    Write-Output '=== 问题 ==='
    foreach ($p in @($data.problems)) { Write-Output ("  ! " + $p) }
} else {
    Write-Output '=== 问题 ==='
    Write-Output '  无'
}

# 目标筛选（可选）
if ($Target) {
    Write-Output ''
    Write-Output "=== 匹配 '$Target' 的会话 ==="
    $hit = $sessions | Where-Object { $_.cwd -like "*$Target*" -or $_.bucket -like "*$Target*" }
    if (@($hit).Count -eq 0) { Write-Output '  无匹配' }
    else { foreach ($h in @($hit)) { Write-Output ("  {0}  cwd={1}" -f $h.id, $h.cwd) } }
}

Write-Output ''
Write-Output '巡检完成（全程只读，未修改任何文件）'