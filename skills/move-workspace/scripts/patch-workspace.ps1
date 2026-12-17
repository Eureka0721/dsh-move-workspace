# 安全修改 workspace.json 中某个工作区的 path。
# 只做一处字符串替换（经解析校验），绝不经过 ConvertTo-Json 重写整个文件。
#
# 用法:
#   预览（默认，不改文件）:
#     pwsh -File patch-workspace.ps1 -WorkspaceId <uuid> -NewPath "D:\test2\my-project"
#     pwsh -File patch-workspace.ps1 -WorkspaceTitle "my-project" -NewPath "D:\test2\my-project"
#   实际写入:
#     pwsh -File patch-workspace.ps1 -WorkspaceId <uuid> -NewPath "D:\test2\my-project" -Apply
#
# 安全性:
#   - 默认 dry-run，只打印将改什么
#   - -Apply 前强制检查 DSH 已退出
#   - 改前自动在 workspace.json 旁备份 workspace.json.bak-<时间戳>
#   - 只替换该工作区对象的 "path" 字面量；替换后解析全文并比对，除 path 外必须逐项一致
#   - 原子写回（临时文件 + rename）

param(
    [string]$WorkspaceId = '',
    [string]$WorkspaceTitle = '',
    [Parameter(Mandatory = $true)]
    [string]$NewPath,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

if (-not $WorkspaceId -and -not $WorkspaceTitle) {
    Write-Output 'FATAL: 需要 -WorkspaceId 或 -WorkspaceTitle 之一'; exit 1
}

. (Join-Path $PSScriptRoot 'common.ps1')
$dsh = Join-Path $env:USERPROFILE '.dsh'
$node = Get-DshNodeOrExit

# ---- 预检: 新路径必须是已存在的目录 ----
if (-not (Test-Path -LiteralPath $NewPath -PathType Container)) {
    Write-Output ('FATAL: 新路径不是已存在的目录: ' + $NewPath); exit 1
}

# ---- 预检: Apply 时 DSH 必须已退出 ----
if ($Apply) {
    $procs = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
        Write-Output ('FATAL: DSH 仍在运行 (PID: ' + ($procs.Id -join ',') + ')')
        Write-Output '必须先完全退出 DSH，否则修改会被内存内容写回覆盖。'
        exit 1
    }
    Write-Output '✓ 预检: DSH 已退出'
}

$js = @'
const fs=require('node:fs'), path=require('node:path');
const {writeAtomic}=require(process.env.MWK_LIB);
const args=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));
const DSH=path.join(process.env.USERPROFILE,'.dsh');
const wsPath=path.join(DSH,'storages','workspace.json');
const raw=fs.readFileSync(wsPath,'utf8');
const ws=JSON.parse(raw);                       // 只读解析，用于定位与校验；写回不经过它
const tables=(ws.tables && ws.tables.workspaces) || {};

let wid=args.workspaceId;
if(!wid){
  const hits=Object.entries(tables).filter(([k,v])=>v && v.title===args.workspaceTitle);
  if(hits.length!==1) throw new Error('按标题找不到唯一工作区: '+JSON.stringify(args.workspaceTitle)+'（命中 '+hits.length+' 个）');
  wid=hits[0][0];
}
const rec=tables[wid];
if(!rec) throw new Error('找不到工作区 id: '+wid);

const newPath=fs.realpathSync(args.newPath);
if(!fs.statSync(newPath).isDirectory()) throw new Error('新路径不是目录: '+newPath);
const oldPath=rec.path;
if(oldPath===newPath){
  console.log(JSON.stringify({workspaceId:wid,title:rec.title,oldPath,newPath,changed:false,status:'已是目标路径，跳过'}));
  process.exit(0);
}

// 不允许占用别的工作区的路径
for(const [k,v] of Object.entries(tables)){
  if(k===wid||!v) continue;
  let other=v.path; try{ other=fs.realpathSync(v.path); }catch{}
  if(other===newPath) throw new Error('新路径已被另一个工作区占用: '+v.title+' ('+k+')');
}

// 定位该工作区对象：找到作为对象键出现的 "<wid>": { 。注意 workspaceIds 数组里也有一个相同的 uuid，
// 必须要求它后面紧跟冒号，才算对象键。
const idToken=JSON.stringify(wid);
let pos=-1;
let from=0;
while(true){
  const p=raw.indexOf(idToken, from);
  if(p<0) break;
  let q=p+idToken.length;
  while(q<raw.length && /\s/.test(raw[q])) q++;
  if(raw[q]===':'){ pos=p; break; }
  from=p+idToken.length;
}
if(pos<0) throw new Error('在文件中找不到作为对象键的工作区 id: '+wid);
let i=raw.indexOf('{', pos);
if(i<0) throw new Error('找不到工作区对象的起始 {');
let j=i+1;
while(j<raw.length && /\s/.test(raw[j])) j++;
if(!raw.startsWith('"path"', j)) throw new Error('该工作区对象的第一个字段不是 "path"，无法安全定位（不寻常的格式，已中止）');
j+='"path"'.length;
while(j<raw.length && /\s/.test(raw[j])) j++;
if(raw[j]!==':') throw new Error('path 字段后不是冒号');
j++;
while(j<raw.length && /\s/.test(raw[j])) j++;
if(raw[j]!=='"') throw new Error('path 值不是字符串');
let k=j+1;
while(k<raw.length){
  if(raw[k]==='\\'){ k+=2; continue; }
  if(raw[k]==='"'){ k++; break; }
  k++;
}
const oldLiteral=raw.slice(j,k);
if(JSON.parse(oldLiteral)!==oldPath) throw new Error('定位到的 path 字面量与解析值不一致');

const newLiteral=JSON.stringify(newPath);
const out=raw.slice(0,j)+newLiteral+raw.slice(k);

// 校验：除 path 外结构完全一致
const a=JSON.parse(raw), b=JSON.parse(out);
if(b.tables.workspaces[wid].path!==newPath) throw new Error('替换后 path 不是新路径');
a.tables.workspaces[wid].path='@'; b.tables.workspaces[wid].path='@';
if(JSON.stringify(a)!==JSON.stringify(b)) throw new Error('替换后除 path 外有其他字段发生变化，已中止');

if(args.apply){
  const stamp=new Date().toISOString().replace(/[:.]/g,'-');
  const bak=wsPath+'.bak-'+stamp;
  fs.copyFileSync(wsPath,bak);
  writeAtomic(wsPath,out);
  // 回读
  const chk=JSON.parse(fs.readFileSync(wsPath,'utf8'));
  if(chk.tables.workspaces[wid].path!==newPath) throw new Error('回读校验失败: path 不是新路径');
  console.log(JSON.stringify({workspaceId:wid,title:rec.title,oldPath,newPath,changed:true,written:true,backup:bak}));
} else {
  console.log(JSON.stringify({workspaceId:wid,title:rec.title,oldPath,newPath,changed:true,written:false,status:'预览通过（未写入）'}));
}
'@

$payload = @{ workspaceId = $WorkspaceId; workspaceTitle = $WorkspaceTitle; newPath = $NewPath; apply = [bool]$Apply } | ConvertTo-Json -Depth 5
$run = Invoke-MwkNode -Node $node -Script $js -ArgsJson $payload -TimeoutSec 60
if ($run.TimedOut) { Write-Output ("FATAL: patch-workspace 超时（>{0} 秒）" -f $run.TimeoutSec); exit 1 }
if ($run.ExitCode -ne 0) { Write-Output ("FATAL: patch-workspace 失败 退出码=" + $run.ExitCode); Write-Output $run.StdErr; exit 1 }
if ($run.StdErr -and $run.StdErr.Trim()) { Write-Output '--- stderr ---'; Write-Output $run.StdErr }

try { $res = $run.StdOut | ConvertFrom-Json } catch { Write-Output ('FATAL: 输出解析失败: ' + $_.Exception.Message); exit 1 }

# TOCTOU 缓解：-Apply 期间 DSH 若被重新打开，写出的状态可能随后被它内存里的旧快照写回。
$dshAfter = @()
if ($Apply) { $dshAfter = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue) }

Write-Output ''
Write-Output ('工作区: ' + $res.title + '  (' + $res.workspaceId + ')')
Write-Output ('path: ' + $res.oldPath)
Write-Output ('  ->  ' + $res.newPath)
if ($res.backup) { Write-Output ('已写入。原文件备份: ' + $res.backup) }
elseif ($res.status) { Write-Output ('状态: ' + $res.status) }
if ($res.written) { Write-Output '✓ 已原子写回并回读校验通过' }
elseif ($res.changed) { Write-Output '这是预览结果，未修改任何文件。确认无误后加 -Apply 执行。' }
if ($dshAfter.Count -gt 0) {
    Write-Output ''
    Write-Output ('WARNING: -Apply 期间检测到 DSH 被打开了（PID: ' + ($dshAfter.Id -join ',') + '），结果可能被它写回覆盖。')
    Write-Output '请完全关闭 DSH 后重跑 verify.ps1 确认；不要直接相信本次结果。'
    exit 1
}