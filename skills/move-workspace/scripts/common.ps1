# 公共：定位可用的 Node/Electron 运行时（供 inspect / rebuild-header / verify / patch-workspace 共用）
# 优先级：DSH_NODE_EXECUTABLE → 从 DSH_INSTALL_DIR 推断 → 开始菜单快捷方式 → PATH 里的 node

function Resolve-DshNode {
    $cands = New-Object System.Collections.Generic.List[string]

    if ($env:DSH_NODE_EXECUTABLE) { $cands.Add($env:DSH_NODE_EXECUTABLE) }

    if ($env:DSH_INSTALL_DIR -and $env:DSH_INSTALL_DIR -match '^(.*?)\\resources\\app\.asar') {
        $cands.Add((Join-Path $Matches[1] 'DeepSeek Harness.exe'))
    }

    foreach ($dir in @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs')
    )) {
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $lnks = @(Get-ChildItem -LiteralPath $dir -Recurse -Filter '*DeepSeek*.lnk' -ErrorAction SilentlyContinue)
        foreach ($l in $lnks) {
            try {
                $sh = New-Object -ComObject WScript.Shell
                $t = $sh.CreateShortcut($l.FullName).TargetPath
                if ($t) { $cands.Add($t) }
            } catch { }
        }
    }

    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }

    $g = Get-Command node -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }

    return $null
}

function Get-DshNodeOrExit {
    $node = Resolve-DshNode
    if (-not $node) {
        Write-Output 'FATAL: 找不到 Node 运行环境。请设置 $env:DSH_NODE_EXECUTABLE（DSH 的 exe 路径），或在 DSH 内运行。'
        exit 1
    }
    return $node
}

# 统一启动一个临时 Node 脚本：
#   - 参数路径加引号（TEMP / 用户名含空格也不会被截断）
#   - 超时：WaitForExit 超时就 Kill，返回 TimedOut=$true
#   - 临时文件在 finally 里清理，环境变量也在 finally 里恢复
# 返回对象：ExitCode / StdOut / StdErr / TimedOut / TimeoutSec
# 调用前需先 Resolve-DshNode 并把路径传进来。
function Invoke-MwkNode {
    param(
        [Parameter(Mandatory = $true)][string]$Node,
        [Parameter(Mandatory = $true)][string]$Script,
        [string]$ArgsJson = '',
        [int]$TimeoutSec = 120
    )

    $tag = [guid]::NewGuid().ToString('N')
    $tmpJs = Join-Path $env:TEMP ('mwk-' + $tag + '.js')
    $tmpArgs = Join-Path $env:TEMP ('mwk-' + $tag + '.args.json')
    $tmpOut = Join-Path $env:TEMP ('mwk-' + $tag + '.out.txt')
    $tmpErr = Join-Path $env:TEMP ('mwk-' + $tag + '.err.txt')

    $savedAsNode = $env:ELECTRON_RUN_AS_NODE
    $savedLib = $env:MWK_LIB
    $out = ''
    $err = ''
    $exitCode = -1
    $timedOut = $false

    try {
        Set-Content -LiteralPath $tmpJs -Value $Script -Encoding utf8
        $argList = @('"' + $tmpJs + '"')
        if ($ArgsJson) {
            Set-Content -LiteralPath $tmpArgs -Value $ArgsJson -Encoding utf8
            $argList += '"' + $tmpArgs + '"'
        }

        $env:ELECTRON_RUN_AS_NODE = '1'
        $env:MWK_LIB = Join-Path $PSScriptRoot 'session-lib.js'

        $pr = Start-Process -FilePath $Node -ArgumentList $argList -NoNewWindow -PassThru `
                -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr

        if (-not $pr.WaitForExit($TimeoutSec * 1000)) {
            $timedOut = $true
            try { $pr.Kill() } catch { }
            try { $null = $pr.WaitForExit(5000) } catch { }
        } else {
            $exitCode = $pr.ExitCode
        }

        if (Test-Path -LiteralPath $tmpOut) {
            $t = Get-Content -LiteralPath $tmpOut -Raw -Encoding UTF8
            if ($null -ne $t) { $out = $t }
        }
        if (Test-Path -LiteralPath $tmpErr) {
            $t = Get-Content -LiteralPath $tmpErr -Raw -Encoding UTF8
            if ($null -ne $t) { $err = $t }
        }
    } finally {
        Remove-Item -LiteralPath $tmpJs, $tmpArgs, $tmpOut, $tmpErr -Force -ErrorAction SilentlyContinue
        if ($null -eq $savedAsNode) { Remove-Item Env:\ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue }
        else { $env:ELECTRON_RUN_AS_NODE = $savedAsNode }
        if ($null -eq $savedLib) { Remove-Item Env:\MWK_LIB -ErrorAction SilentlyContinue }
        else { $env:MWK_LIB = $savedLib }
    }

    return [pscustomobject]@{ ExitCode = $exitCode; StdOut = $out; StdErr = $err; TimedOut = $timedOut; TimeoutSec = $TimeoutSec }
}