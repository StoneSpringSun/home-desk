# -*- coding: utf-8 -*-
<#
首页工作台 HomeDesk · 本地服务与 GitHub 更新守护
- 仅监听 127.0.0.1，零第三方依赖（Windows 自带 PowerShell 5.1）
- 定时检查 GitHub 产品库，支持一键检查 / 一键更新 / 安全备份
- 用户数据、配置、状态、日志、备份永不被更新覆盖
#>
param(
    [int]$Port = 8397,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'
[System.Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$Root   = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgFile    = Join-Path $Root '02 更新配置.json'
$VerFile    = Join-Path $Root '04 版本清单.json'
$StatusFile = Join-Path $Root '更新状态.json'
$DataFile   = Join-Path $Root '本地数据.json'
$LogFile    = Join-Path $Root '运行日志.md'
$FeedbackFile = Join-Path $Root '反馈记录.md'
$StopFile   = Join-Path $Root '.stop'

function Read-Json($path, $default) {
    try {
        if (Test-Path -LiteralPath $path) {
            $raw = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
            if ($raw.Trim()) { return ($raw | ConvertFrom-Json) }
        }
    } catch {}
    return $default
}
function Write-Json($path, $obj) {
    $txt = ($obj | ConvertTo-Json -Depth 12 -Compress)
    [IO.File]::WriteAllText($path, $txt, (New-Object Text.UTF8Encoding($false)))
}
function Log-Line($msg) {
    $line = ('- ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $msg)
    try { [IO.File]::AppendAllText($LogFile, $line + "`r`n", (New-Object Text.UTF8Encoding($false))) } catch {}
}
function Get-Config { return Read-Json $CfgFile (Read-Json (Join-Path $Root '02 更新配置.json') $null) }
function Get-Version { return Read-Json $VerFile @{ version = '0.0.0'; releasedAt = ''; notes = ''; files = @{} } }
function Get-Status {
    $d = Read-Json $StatusFile $null
    if ($d) { return $d }
    return [pscustomobject]@{
        checkedAt = ''; hasUpdate = $false; remoteVersion = ''; localVersion = '';
        releaseNotes = ''; releaseUrl = ''; downloadUrl = ''; state = 'idle';
        message = ''; updatedAt = ''; restartNeeded = $false; checkError = ''
    }
}
function Set-Prop($obj, $name, $value) {
    if ($obj -is [System.Collections.IDictionary]) { $obj[$name] = $value }
    else { $obj | Add-Member -Name $name -Value $value -MemberType NoteProperty -Force }
}
function Save-Status($s) {
    Set-Prop $s 'localVersion' (Get-Version).version
    Write-Json $StatusFile $s
}
function Compare-SemVer($a, $b) {
    # 1 = a > b, 0 = equal, -1 = a < b
    $pa = ([string]$a).TrimStart('v','V') -split '[.\-]'
    $pb = ([string]$b).TrimStart('v','V') -split '[.\-]'
    $n = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $xa = 0; $xb = 0
        if ($i -lt $pa.Count) { [int]::TryParse($pa[$i], [ref]$xa) | Out-Null }
        if ($i -lt $pb.Count) { [int]::TryParse($pb[$i], [ref]$xb) | Out-Null }
        if ($xa -gt $xb) { return 1 }
        if ($xa -lt $xb) { return -1 }
    }
    return 0
}
function Get-GithubHeaders($cfg) {
    $h = @{
        'User-Agent' = 'HomeDesk-Updater/1.0'
        'Accept'     = 'application/vnd.github+json'
    }
    $envName = $cfg.tokenEnv
    if ($envName) {
        $t = [Environment]::GetEnvironmentVariable($envName)
        if ($t) { $h['Authorization'] = 'Bearer ' + $t }
    }
    return $h
}
function Get-GithubJson($url, $hdr) {
    return Invoke-RestMethod -Uri $url -Headers $hdr -TimeoutSec 8
}
function Safe-Name($s) {
    return [regex]::Replace([string]$s, '[\\/:*?"<>|]', '_')
}
function Get-Whitelist($cfg) {
    $wl = @('01 首页.html', '04 版本清单.json', '05 使用说明.md', '06 妙招库.json')
    if ($cfg.whitelist) { $wl = @($cfg.whitelist) }
    $protected = @('本地数据.json', '02 更新配置.json', '更新状态.json', '运行日志.md', '反馈记录.md', '.stop')
    if ($cfg.protected) { $protected += @($cfg.protected) }
    return @($wl | Where-Object { $_ -and ($protected -notcontains $_) -and ($_ -notmatch '\.\.') -and ($_ -notmatch '[\\/]') })
}

function Check-Update {
    $cfg = Get-Config
    $st  = Get-Status
    $st.state = 'checking'
    $st.checkError = ''
    Save-Status $st
    try {
        $repo = [string]$cfg.repo
        $api  = ([string]$cfg.apiBase).TrimEnd('/')
        if (-not $repo -or $repo -notmatch '^[^/\s]+/[^/\s]+$') {
            throw '仓库名格式应为 owner/repo，请在「02 更新配置.json」中设置'
        }
        $hdr = Get-GithubHeaders $cfg
        $remoteVer = ''; $notes = ''; $relUrl = ''; $dlUrl = ''; $source = ''

        # 策略一：最新 Release
        try {
            $rel = Get-GithubJson "$api/repos/$repo/releases/latest" $hdr
            if ($rel -and $rel.tag_name) {
                $remoteVer = [string]$rel.tag_name
                $notes = [string]$rel.body
                $relUrl = [string]$rel.html_url
                foreach ($asset in @($rel.assets)) {
                    if (([string]$asset.name) -match '\.zip$') {
                        $dlUrl = [string]$asset.browser_download_url
                        break
                    }
                }
                $source = 'release'
            }
        } catch {
            # 无 Release 时回落到分支上的版本清单
        }

        # 策略二：分支上的版本清单文件（无需发 Release）
        $notFound = $false
        if (-not $remoteVer) {
            try {
                $mp = [string]$cfg.manifestPath
                if (-not $mp) { $mp = '04 版本清单.json' }
                $branch = [string]$cfg.branch
                if (-not $branch) { $branch = 'main' }
                $enc = [uri]::EscapeDataString($mp)
                $c = Get-GithubJson "$api/repos/$repo/contents/$enc`?ref=$branch" $hdr
                if ($c -and $c.content) {
                    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($c.content -replace '\s','')))
                    $m = $json | ConvertFrom-Json
                    $remoteVer = [string]$m.version
                    $notes = [string]$m.notes
                    $relUrl = [string]$c.html_url
                    $source = 'manifest'
                }
            } catch {
                if ($_.Exception.Message -match '404') { $notFound = $true }
                else { throw }
            }
        }
        if ($notFound) {
            Set-Prop $st 'state' 'unconfigured'
            Set-Prop $st 'hasUpdate' $false
            Set-Prop $st 'checkedAt' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            Set-Prop $st 'checkError' ''
            Set-Prop $st 'message' 'GitHub 产品库暂不可访问（404）：建库并发布 v1.x 后自动生效'
            Save-Status $st
            Log-Line "检查 GitHub [$repo]：仓库尚不存在或未发布版本"
            return $st
        }
        if (-not $remoteVer) { throw '仓库既没有 Release，也没有可用的版本清单文件' }

        if (-not $dlUrl) {
            $branch = [string]$cfg.branch
            if (-not $branch) { $branch = ($remoteVer -replace '^v','') }
            $dlUrl = "$api/repos/$repo/zipball/" + [uri]::EscapeDataString($branch)
        }

        $localVer = (Get-Version).version
        $newer = (Compare-SemVer $remoteVer $localVer) -gt 0
        Set-Prop $st 'checkedAt'     (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        Set-Prop $st 'remoteVersion' $remoteVer
        Set-Prop $st 'localVersion'  $localVer
        Set-Prop $st 'releaseNotes'  $notes
        Set-Prop $st 'releaseUrl'    $relUrl
        Set-Prop $st 'downloadUrl'   $dlUrl
        Set-Prop $st 'updateSource'  $source
        Set-Prop $st 'hasUpdate'     $newer
        Set-Prop $st 'state'         $(if ($newer) { 'available' } else { 'uptodate' })
        Set-Prop $st 'message'       $(if ($newer) { "发现新版本 $remoteVer（当前 $localVer）" } else { "已是最新版本 $localVer" })
        Set-Prop $st 'checkError'    ''
        Save-Status $st
        Log-Line "检查 GitHub [$repo]：$($st.message)"
        return $st
    } catch {
        $st.state = 'error'
        $st.checkError = $_.Exception.Message
        $st.checkedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        Save-Status $st
        Log-Line "检查更新失败：$($_.Exception.Message)"
        return $st
    }
}

function Apply-Update {
    $cfg = Get-Config
    $st  = Get-Status
    if (-not $st.hasUpdate) {
        $st.state = 'uptodate'; $st.message = '没有可安装的新版本'; Save-Status $st
        return $st
    }
    $tmp = Join-Path $env:TEMP ('homedesk-upd-' + (Get-Date -Format 'yyyyMMddHHmmss'))
    $zip = $tmp + '.zip'
    try {
        $st.state = 'downloading'; $st.message = '正在下载更新包…'; Save-Status $st
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $hdr = Get-GithubHeaders $cfg
        Invoke-WebRequest -Uri $st.downloadUrl -Headers $hdr -OutFile $zip -TimeoutSec 60 -UseBasicParsing
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)

        # 定位版本清单位于哪一层
        $manifestPath = [string]$cfg.manifestPath
        if (-not $manifestPath) { $manifestPath = '04 版本清单.json' }
        $found = Get-ChildItem -LiteralPath $tmp -Recurse -Filter ([IO.Path]::GetFileName($manifestPath)) -File | Select-Object -First 1
        if (-not $found) { throw '更新包中未找到版本清单，已中止以防损坏本地文件' }
        $srcDir = $found.Directory.FullName
        $remoteManifest = Read-Json $found.FullName $null
        if (-not $remoteManifest -or -not $remoteManifest.version) { throw '更新包中的版本清单无效' }
        if ((Compare-SemVer ([string]$remoteManifest.version) (Get-Version).version) -le 0) {
            throw '更新包版本不高于本地版本，已中止'
        }

        $wl = Get-Whitelist $cfg
        $backupDir = Join-Path $Root ('_备份\更新前_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

        # 校验远程清单里的文件哈希（如有）
        if ($remoteManifest.files -and $remoteManifest.files.PSObject.Properties.Count -gt 0) {
            foreach ($prop in $remoteManifest.files.PSObject.Properties) {
                $fn = $prop.Name
                $want = [string]$prop.Value
                if (-not $want) { continue }
                $p = Join-Path $srcDir $fn
                if (-not (Test-Path -LiteralPath $p)) { throw "更新包缺少文件：$fn" }
                $got = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($got -ne $want.ToLowerInvariant()) { throw "文件校验失败：$fn" }
            }
        }

        # 先备份，再逐个替换白名单文件
        $copied = @()
        foreach ($fn in $wl) {
            $src = Join-Path $srcDir $fn
            if (-not (Test-Path -LiteralPath $src)) { continue }
            $dst = Join-Path $Root $fn
            if (Test-Path -LiteralPath $dst) { Copy-Item -LiteralPath $dst -Destination (Join-Path $backupDir $fn) -Force }
            Copy-Item -LiteralPath $src -Destination $dst -Force
            $copied += $fn
        }
        if ($copied.Count -eq 0) { throw '更新包中没有匹配白名单的文件，未做任何修改' }

        Set-Prop $st 'state'         'updated'
        Set-Prop $st 'hasUpdate'     $false
        Set-Prop $st 'remoteVersion' ([string]$remoteManifest.version)
        Set-Prop $st 'localVersion'  ([string]$remoteManifest.version)
        Set-Prop $st 'updatedAt'     (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        Set-Prop $st 'backupDir'     $backupDir
        Set-Prop $st 'updatedFiles'  $copied
        Set-Prop $st 'restartNeeded' $true
        Set-Prop $st 'message'       "已更新到 $($remoteManifest.version)，替换 $($copied.Count) 个文件，原文件备份在 _备份"
        Save-Status $st
        Log-Line $st.message
        return $st
    } catch {
        Set-Prop $st 'state' 'error'
        Set-Prop $st 'message' ('更新失败：' + $_.Exception.Message)
        Save-Status $st
        Log-Line $st.message
        return $st
    } finally {
        try { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue } catch {}
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    }
}

function Write-Http($client, $code, $body, $ctype) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    $hdr = "HTTP/1.1 $code`r`nContent-Type: $ctype; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nAccess-Control-Allow-Origin: *`r`nAccess-Control-Allow-Methods: GET, POST, OPTIONS`r`nAccess-Control-Allow-Headers: Content-Type`r`nConnection: close`r`n`r`n"
    $hb = [Text.Encoding]::ASCII.GetBytes($hdr)
    $s = $client.GetStream()
    $s.Write($hb, 0, $hb.Length)
    $s.Write($bytes, 0, $bytes.Length)
    $s.Flush()
    $client.Close()
}
function Respond-Json($client, $code, $obj) {
    Write-Http $client $code ($obj | ConvertTo-Json -Depth 12 -Compress) 'application/json'
}
function Serve-Static($client, $name) {
    $safe = [IO.Path]::GetFileName($name)
    $allowed = @('01 首页.html', '06 妙招库.json', '04 版本清单.json', '02 更新配置.json')
    if ($allowed -notcontains $safe) { Respond-Json $client 403 @{ ok = $false; error = 'forbidden' }; return }
    $p = Join-Path $Root $safe
    if (-not (Test-Path -LiteralPath $p)) { Respond-Json $client 404 @{ ok = $false; error = 'not found' }; return }
    $txt = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
    $ct = if ($safe -match '\.html$') { 'text/html' } else { 'application/json' }
    Write-Http $client 200 $txt $ct
}
function Handle-Request($method, $path, $bodyText) {
    if ($method -eq 'OPTIONS') { return @{ code = 204; obj = @{ ok = $true } } }
    if ($path -eq '/' -or $path -eq '/index.html') { return @{ raw = (Join-Path $Root '01 首页.html') } }
    $q = [uri]::UnescapeDataString($path)
    $parts = $q.TrimStart('/') -split '\?'
    $route = $parts[0]

    switch ($route) {
        'api/health' { return @{ code = 200; obj = @{ ok = $true; port = $Port; root = $Root; version = (Get-Version).version } } }
        'api/status' {
            $s = Get-Status
            $s | Add-Member -Name 'config' -Value (Get-Config) -MemberType NoteProperty -Force
            $s | Add-Member -Name 'manifest' -Value (Get-Version) -MemberType NoteProperty -Force
            return @{ code = 200; obj = $s }
        }
        'api/check'  { return @{ code = 200; obj = (Check-Update) } }
        'api/update' { return @{ code = 200; obj = (Apply-Update) } }
        'api/restart' {
            # 启动新进程后让当前进程退出（页面会自动重连）
            $py = $MyInvocation.MyCommand.Path
            Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',"`"$py`"") -WindowStyle Hidden
            return @{ code = 200; obj = @{ ok = $true; message = '服务正在重启' } }
        }
        'api/config' {
            $b = $bodyText | ConvertFrom-Json
            $cfg = Get-Config
            foreach ($k in @('repo','branch','apiBase','checkIntervalHours','autoCheck','autoInstall','manifestPath','tokenEnv','feedbackEmail')) {
                if ($b.PSObject.Properties.Name -contains $k) { $cfg | Add-Member -Name $k -Value $b.$k -MemberType NoteProperty -Force }
            }
            Write-Json $CfgFile $cfg
            Log-Line '更新配置已修改'
            return @{ code = 200; obj = @{ ok = $true; config = $cfg } }
        }
        'api/data' {
            if ($method -eq 'GET') {
                $d = Read-Json $DataFile @{ tasks = @(); notes = @(); cards = @(); settings = @{} }
                return @{ code = 200; obj = $d }
            }
            if ($bodyText) {
                [IO.File]::WriteAllText($DataFile, $bodyText, (New-Object Text.UTF8Encoding($false)))
                return @{ code = 200; obj = @{ ok = $true } }
            }
            return @{ code = 400; obj = @{ ok = $false } }
        }
        'api/diag' {
            $st = Get-Status
            $logTail = ''
            if (Test-Path -LiteralPath $LogFile) {
                $logTail = ((Get-Content -LiteralPath $LogFile -Tail 6 -Encoding UTF8) -join "`n")
            }
            return @{ code = 200; obj = @{
                ok = $true; version = (Get-Version).version; state = [string]$st.state;
                checkedAt = [string]$st.checkedAt; checkError = [string]$st.checkError;
                logTail = $logTail
            } }
        }
        'api/feedback' {
            if ($method -ne 'POST') {
                $count = 0
                if (Test-Path -LiteralPath $FeedbackFile) {
                    $count = @((Get-Content -LiteralPath $FeedbackFile -Encoding UTF8) | Where-Object { $_ -like '### *' }).Count
                }
                return @{ code = 200; obj = @{ ok = $true; count = $count } }
            }
            $b = $bodyText | ConvertFrom-Json
            $content = [string]$b.content
            if (-not $content.Trim()) { return @{ code = 400; obj = @{ ok = $false; error = '反馈内容不能为空' } } }
            if ($content.Length -gt 4000) { $content = $content.Substring(0, 4000) + '…(已截断)' }
            $kind = [string]$b.type
            if (-not $kind) { $kind = '建议' }
            $contact = [string]$b.contact
            $at = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
            $bodyLines = ($content -replace "`r`n", "`n" -replace "`n", "`n> ")
            $lines = @(
                '',
                "### $at · $kind",
                "- 版本：v$((Get-Version).version)",
                "- 联系方式：$(if ($contact.Trim()) { $contact } else { '未填写' })",
                '- 内容：',
                "> $bodyLines",
                ''
            )
            $line = $lines -join "`r`n"
            [IO.File]::AppendAllText($FeedbackFile, $line, (New-Object Text.UTF8Encoding($false)))
            Log-Line '本机已留档一条用户反馈'
            return @{ code = 200; obj = @{ ok = $true; saved = $true; at = $at } }
        }
        'api/tool/hash' {
            $b = $bodyText | ConvertFrom-Json
            $res = @()
            foreach ($f in @($b.files)) {
                if (Test-Path -LiteralPath $f) {
                    $res += @{ file = $f; sha256 = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLowerInvariant(); size = (Get-Item -LiteralPath $f).Length }
                } else { $res += @{ file = $f; error = 'not found' } }
            }
            return @{ code = 200; obj = @{ ok = $true; results = $res } }
        }
        'api/workbench' {
            try {
                $w = Invoke-RestMethod -Uri 'http://127.0.0.1:8398/api/health' -TimeoutSec 2
                return @{ code = 200; obj = @{ ok = $true; online = $true; info = $w } }
            } catch {
                return @{ code = 200; obj = @{ ok = $true; online = $false } }
            }
        }
        default {
            if ($route -match '\.(html|json)$') { return @{ raw = (Join-Path $Root ([IO.Path]::GetFileName($route))) } }
            return @{ code = 404; obj = @{ ok = $false; error = 'unknown route' } }
        }
    }
}

function Read-HttpRequest($client) {
    $client.ReceiveTimeout = 4000
    $client.SendTimeout = 4000
    $stream = $client.GetStream()
    $buf = New-Object byte[] 8192
    $sb = New-Object Text.StringBuilder
    $headerDone = $false
    $contentLength = 0
    $bodyBytes = New-Object byte[] 0
    while ($true) {
        $n = $stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $n))
        if (-not $headerDone) {
            $text = $sb.ToString()
            $idx = $text.IndexOf("`r`n`r`n")
            if ($idx -ge 0) {
                $headerDone = $true
                $head = $text.Substring(0, $idx)
                $m = [regex]::Match($head, '(?im)^Content-Length:\s*(\d+)')
                if ($m.Success) { $contentLength = [int]$m.Groups[1].Value }
                if ($contentLength -gt 4194304) { throw 'request too large' }
                $extra = $text.Substring($idx + 4)
                if ($extra.Length) { $bodyBytes = [Text.Encoding]::UTF8.GetBytes($extra) }
            }
        } else {
            $bodyBytes += $buf[0..($n-1)]
        }
        if ($headerDone -and $bodyBytes.Length -ge $contentLength) { break }
        if ($sb.Length -gt 5000000) { throw 'header too large' }
    }
    $headText = $sb.ToString()
    $first = ($headText -split "`r`n")[0]
    $fm = [regex]::Match($first, '^(\S+)\s+(\S+)')
    return @{ method = $fm.Groups[1].Value; path = $fm.Groups[2].Value; body = [Text.Encoding]::UTF8.GetString($bodyBytes) }
}

if ($Once) {
    (Check-Update) | ConvertTo-Json -Depth 10
    exit 0
}

if (Test-Path -LiteralPath $StopFile) { Remove-Item -LiteralPath $StopFile -Force }
$listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Parse('127.0.0.1'), $Port)
try { $listener.Start() } catch {
    Log-Line "端口 $Port 已被占用，服务未启动：$($_.Exception.Message)"
    exit 1
}
Log-Line "服务启动，端口 $Port"
Save-Status (Get-Status)

$cfg = Get-Config
$intervalHours = 6
if ($cfg.checkIntervalHours) { $intervalHours = [double]$cfg.checkIntervalHours }
if ($intervalHours -lt 0.1) { $intervalHours = 0.1 }
$lastCheck = [DateTime]::MinValue
$st = Get-Status
if ($st.checkedAt) {
    try { $lastCheck = [datetime]::Parse($st.checkedAt) } catch {}
}
# 首次启动 20 秒后做一次检查；此后按配置间隔
if ($lastCheck -eq [DateTime]::MinValue) { $lastCheck = (Get-Date).AddSeconds(-$intervalHours * 3600 + 20) }

try {
    while ($true) {
        if (Test-Path -LiteralPath $StopFile) { Remove-Item -LiteralPath $StopFile -Force; break }
        if ($listener.Pending()) {
            try {
                $client = $listener.AcceptTcpClient()
                $req = Read-HttpRequest $client
                $res = Handle-Request $req.method $req.path $req.body
                if ($res.ContainsKey('raw')) { Serve-Static $client $res.raw }
                elseif ($res.ContainsKey('code')) { Respond-Json $client $res.code $res.obj }
                else { Respond-Json $client 200 $res }
            } catch {
                try { Respond-Json $client 500 @{ ok = $false; error = $_.Exception.Message } } catch {}
            }
        }
        $cfg = Get-Config
        $intervalHours = 6
        if ($cfg.checkIntervalHours) { $intervalHours = [double]$cfg.checkIntervalHours }
        if ($intervalHours -lt 0.1) { $intervalHours = 0.1 }
        $autoCheck = $true
        if ($cfg.PSObject.Properties.Name -contains 'autoCheck') { $autoCheck = [bool]$cfg.autoCheck }
        $autoInstall = $false
        if ($cfg.PSObject.Properties.Name -contains 'autoInstall') { $autoInstall = [bool]$cfg.autoInstall }
        if ($autoCheck -and ((Get-Date) - $lastCheck).TotalSeconds -ge ($intervalHours * 3600)) {
            $lastCheck = Get-Date
            $r = Check-Update
            if ($autoInstall -and $r.hasUpdate) { Apply-Update | Out-Null }
        }
        Start-Sleep -Milliseconds 200
    }
} finally {
    $listener.Stop()
    Log-Line '服务已停止'
}
