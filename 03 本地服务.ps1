# -*- coding: utf-8 -*-
<#
首页工作台 HomeDesk v2.0 · 本地服务 / 更新守护 / 本地文件夹桥接
- 仅监听 127.0.0.1:8397，零第三方依赖（Windows 自带 PowerShell 5.1）
- 定时检查 GitHub 产品库，支持一键检查 / 一键更新 / 安全备份 / 自动重启
- 本地文件夹扫描、浏览、只读预览、打开资源管理器（只在本机进行，不上传）
- 用户数据、配置、状态、日志、反馈、备份永不被更新覆盖
#>
param(
    [int]$Port = 8397,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'
[System.Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$Root         = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgFile      = Join-Path $Root '02 更新配置.json'
$VerFile      = Join-Path $Root '04 版本清单.json'
$StatusFile   = Join-Path $Root '更新状态.json'
$DataFile     = Join-Path $Root '本地数据.json'
$LogFile      = Join-Path $Root '运行日志.md'
$FeedbackFile = Join-Path $Root '反馈记录.md'
$StopFile     = Join-Path $Root '.stop'

$script:RestartRequested = $false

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
    try {
        if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile).Length -gt 400000)) {
            $tail = @(Get-Content -LiteralPath $LogFile -Tail 300 -Encoding UTF8)
            [IO.File]::WriteAllText($LogFile, ($tail -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
        }
        [IO.File]::AppendAllText($LogFile, $line + "`r`n", (New-Object Text.UTF8Encoding($false)))
    } catch {}
}
function Get-Config { return Read-Json $CfgFile $null }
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
        'User-Agent' = 'HomeDesk-Updater/2.0'
        'Accept'     = 'application/vnd.github+json'
    }
    $envName = [string]$cfg.tokenEnv
    if ($envName) {
        $t = [Environment]::GetEnvironmentVariable($envName)
        if ($t) { $h['Authorization'] = 'Bearer ' + $t }
    }
    return $h
}
function Get-GithubJson($url, $hdr) {
    return Invoke-RestMethod -Uri $url -Headers $hdr -TimeoutSec 10
}
function Get-Whitelist($cfg) {
    $defaults = @('00 启动首页.vbs', '01 首页.html', '03 本地服务.ps1', '04 版本清单.json', '05 使用说明.md', '06 妙招库.json')
    $wl = @($defaults)
    if ($cfg -and $cfg.whitelist) { $wl = @($wl + @($cfg.whitelist)) }
    $protected = @('本地数据.json', '02 更新配置.json', '更新状态.json', '运行日志.md', '反馈记录.md', '.stop', '_备份')
    if ($cfg -and $cfg.protected) { $protected += @($cfg.protected) }
    $out = @()
    foreach ($f in ($wl | Select-Object -Unique)) {
        if (-not $f) { continue }
        if ($protected -contains $f) { continue }
        if ($f -match '\.\.') { continue }
        if ($f -match '[\\/]') { continue }
        $out += $f
    }
    return $out
}

function Check-Update {
    $cfg = Get-Config
    $st  = Get-Status
    $st.state = 'checking'
    $st.checkError = ''
    Save-Status $st
    try {
        if (-not $cfg) { throw '未找到 02 更新配置.json' }
        $repo = [string]$cfg.repo
        $api  = ([string]$cfg.apiBase).TrimEnd('/')
        if (-not $api) { $api = 'https://api.github.com' }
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
                if ($_.Exception.Message -match '404|Not Found') { $notFound = $true }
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
        Invoke-WebRequest -Uri $st.downloadUrl -Headers $hdr -OutFile $zip -TimeoutSec 90 -UseBasicParsing
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)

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

        $needRestart = $copied -contains '03 本地服务.ps1'
        Set-Prop $st 'state'         'updated'
        Set-Prop $st 'hasUpdate'     $false
        Set-Prop $st 'remoteVersion' ([string]$remoteManifest.version)
        Set-Prop $st 'localVersion'  ([string]$remoteManifest.version)
        Set-Prop $st 'updatedAt'     (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        Set-Prop $st 'backupDir'     $backupDir
        Set-Prop $st 'updatedFiles'  $copied
        Set-Prop $st 'restartNeeded' $needRestart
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
    $hdr = "HTTP/1.1 $code`r`nContent-Type: $ctype; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nAccess-Control-Allow-Origin: http://127.0.0.1:$Port`r`nAccess-Control-Allow-Methods: GET, POST, OPTIONS`r`nAccess-Control-Allow-Headers: Content-Type`r`nConnection: close`r`n`r`n"
    $hb = [Text.Encoding]::ASCII.GetBytes($hdr)
    $s = $client.GetStream()
    $s.Write($hb, 0, $hb.Length)
    $s.Write($bytes, 0, $bytes.Length)
    $s.Flush()
    $client.Close()
}
function Write-Empty($client, $code) {
    $hdr = "HTTP/1.1 $code`r`nContent-Length: 0`r`nConnection: close`r`n`r`n"
    $hb = [Text.Encoding]::ASCII.GetBytes($hdr)
    $s = $client.GetStream()
    $s.Write($hb, 0, $hb.Length)
    $s.Flush()
    $client.Close()
}
function Respond-Json($client, $code, $obj) {
    Write-Http $client $code ($obj | ConvertTo-Json -Depth 12 -Compress) 'application/json'
}
function Serve-File($client, $file) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Respond-Json $client 404 @{ ok = $false; error = 'not found' }; return }
    $bytes = [IO.File]::ReadAllBytes($file)
    $name = [IO.Path]::GetFileName($file)
    $ct = 'application/octet-stream'
    if ($name -match '\.html?$') { $ct = 'text/html' }
    elseif ($name -match '\.json$') { $ct = 'application/json' }
    elseif ($name -match '\.md$') { $ct = 'text/markdown' }
    elseif ($name -match '\.(png|jpg|jpeg|gif|webp|ico|svg)$') { $ct = 'image/' + ($matches[1] -replace 'jpg','jpeg') }
    $hdr = "HTTP/1.1 200 OK`r`nContent-Type: $ct; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nConnection: close`r`n`r`n"
    $hb = [Text.Encoding]::ASCII.GetBytes($hdr)
    $s = $client.GetStream()
    $s.Write($hb, 0, $hb.Length)
    $s.Write($bytes, 0, $bytes.Length)
    $s.Flush()
    $client.Close()
}
function QParam($query, $name) {
    if (-not $query) { return $null }
    foreach ($kv in ($query -split '&')) {
        $p = $kv -split '=', 2
        if ($p[0] -eq $name) {
            if ($p.Count -gt 1) { return [uri]::UnescapeDataString($p[1].Replace('+',' ')) }
            return ''
        }
    }
    return $null
}
function Clean-Path($p) {
    if ($null -eq $p) { return '' }
    return ([string]$p).Trim().Trim('"')
}

function Scan-Folder($rootPath) {
    $rootPath = Clean-Path $rootPath
    $res = @{
        ok = $false; exists = $false; path = $rootPath; name = ''; files = 0; folders = 0;
        size = [int64]0; byExt = @(); recent = @(); truncated = $false; scannedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); error = ''
    }
    if (-not $rootPath) { $res.error = '路径为空'; return $res }
    if (-not (Test-Path -LiteralPath $rootPath -PathType Container)) { $res.error = '文件夹不存在'; return $res }
    try {
        $rootFull = (Get-Item -LiteralPath $rootPath).FullName
        $res.path = $rootFull
        $res.name = [IO.Path]::GetFileName($rootFull.TrimEnd('\'))
        $res.exists = $true
    } catch { $res.error = $_.Exception.Message; return $res }

    $skip = @('.git', 'node_modules', '__pycache__', '.obsidian', '.workbuddy', '.idea', '.vs', '.next', 'venv', '.venv', 'dist', 'build')
    $stack = New-Object System.Collections.Stack
    $stack.Push(@($rootFull, 0))
    $all = New-Object System.Collections.ArrayList
    $extMap = @{}
    $extCnt = @{}
    $folderCount = 0
    $limit = 5000
    while ($stack.Count -gt 0) {
        $item = $stack.Pop()
        $dir = [string]$item[0]; $depth = [int]$item[1]
        try {
            $di = New-Object IO.DirectoryInfo($dir)
            foreach ($fi in $di.EnumerateFileSystemInfos()) {
                try {
                    if (($fi.Attributes -band [IO.FileAttributes]::Directory) -ne 0) {
                        $nm = $fi.Name.ToLower()
                        if ($skip -contains $nm) { continue }
                        $folderCount++
                        if ($depth -lt 7) { $stack.Push(@($fi.FullName, ($depth + 1))) }
                    } else {
                        $sz = [int64]$fi.Length
                        $ext = $fi.Extension.ToLower()
                        if (-not $ext) { $ext = '(其他)' }
                        if ($extMap.ContainsKey($ext)) {
                            $extMap[$ext] = [int64]$extMap[$ext] + $sz
                            $extCnt[$ext] = [int]$extCnt[$ext] + 1
                        } else {
                            $extMap[$ext] = $sz
                            $extCnt[$ext] = 1
                        }
                        $rel = $fi.FullName
                        if ($rel.Length -gt $rootFull.Length) { $rel = $rel.Substring($rootFull.Length).TrimStart('\') }
                        [void]$all.Add([pscustomobject]@{
                            name = $fi.Name; path = $fi.FullName; rel = $rel; size = $sz;
                            mtime = $fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm');
                            ext = $ext; ticks = $fi.LastWriteTime.Ticks
                        })
                        if ($all.Count -ge $limit) { $res.truncated = $true; break }
                    }
                } catch {}
            }
        } catch {}
        if ($all.Count -ge $limit) { break }
    }
    $total = [int64]0
    foreach ($v in $extMap.Values) { $total += [int64]$v }
    $res.files = $all.Count
    $res.folders = $folderCount
    $res.size = $total
    $byExt = @()
    foreach ($k in ($extMap.Keys | Sort-Object { [int64]$extMap[$_] } -Descending | Select-Object -First 6)) {
        $byExt += @{ ext = [string]$k; size = [int64]$extMap[$k]; count = [int]$extCnt[$k] }
    }
    $res.byExt = $byExt
    $recent = @()
    foreach ($x in ($all | Sort-Object ticks -Descending | Select-Object -First 8)) {
        $recent += @{ name = $x.name; path = $x.path; rel = $x.rel; size = [int64]$x.size; mtime = $x.mtime; ext = $x.ext }
    }
    $res.recent = $recent
    $res.ok = $true
    return $res
}

function List-Folder($path) {
    $path = Clean-Path $path
    $res = @{ ok = $false; path = $path; parent = ''; entries = @(); error = ''; truncated = $false }
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Container)) { $res.error = '文件夹不存在'; return $res }
    try {
        $full = (Get-Item -LiteralPath $path).FullName
        $res.path = $full
        $parent = Split-Path -Parent $full
        if ($parent) { $res.parent = $parent }
        $items = @()
        $di = New-Object IO.DirectoryInfo($full)
        foreach ($fi in $di.EnumerateFileSystemInfos()) {
            try {
                $isDir = (($fi.Attributes -band [IO.FileAttributes]::Directory) -ne 0)
                $size = 0
                if (-not $isDir) { $size = [int64]$fi.Length }
                $items += [pscustomobject]@{
                    name = $fi.Name; path = $fi.FullName; isDir = $isDir; size = $size;
                    mtime = $fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm');
                    ext = $(if ($isDir) { '' } else { $fi.Extension.ToLower() })
                }
            } catch {}
            if ($items.Count -ge 500) { $res.truncated = $true; break }
        }
        $sorted = @($items | Sort-Object @{ Expression = { if ($_.isDir) { 0 } else { 1 } } }, @{ Expression = { $_.name.ToLower() } })
        $entries = @()
        foreach ($it in $sorted) {
            $entries += @{ name = $it.name; path = $it.path; isDir = [bool]$it.isDir; size = [int64]$it.size; mtime = $it.mtime; ext = $it.ext }
        }
        $res.entries = $entries
        $res.ok = $true
        return $res
    } catch { $res.error = $_.Exception.Message; return $res }
}

function Read-TextFile($path) {
    $path = Clean-Path $path
    $res = @{ ok = $false; path = $path; name = ''; ext = ''; size = 0; mtime = ''; isText = $false; isImage = $false; content = ''; dataUrl = ''; truncated = $false; error = '' }
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { $res.error = '文件不存在'; return $res }
    try {
        $fi = Get-Item -LiteralPath $path
        $res.path = $fi.FullName; $res.name = $fi.Name; $res.ext = $fi.Extension.ToLower()
        $res.size = [int64]$fi.Length; $res.mtime = $fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
        $textExt = @('.md', '.markdown', '.txt', '.json', '.js', '.mjs', '.ts', '.jsx', '.tsx', '.html', '.htm', '.css', '.scss', '.py', '.ps1', '.vbs', '.bat', '.cmd', '.sh', '.yml', '.yaml', '.xml', '.csv', '.tsv', '.log', '.ini', '.cfg', '.conf', '.toml', '.java', '.c', '.cpp', '.h', '.hpp', '.go', '.rs', '.sql', '.vue', '.svelte')
        $imgExt = @('.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp', '.ico', '.svg')
        $nmLow = $fi.Name.ToLower()
        if (($textExt -contains $res.ext) -or $nmLow -eq '.gitignore' -or $nmLow -eq 'readme' -or $nmLow -eq 'license') {
            $maxRead = 250000
            if ($res.size -gt $maxRead) {
                $fs = [IO.File]::OpenRead($fi.FullName)
                $buf = New-Object byte[] $maxRead
                $n = $fs.Read($buf, 0, $buf.Length)
                $fs.Close()
                $res.content = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
                $res.truncated = $true
            } else {
                $res.content = [IO.File]::ReadAllText($fi.FullName, [Text.Encoding]::UTF8)
            }
            $res.isText = $true
            $res.ok = $true
            return $res
        }
        if ($imgExt -contains $res.ext) {
            if ($res.size -gt 1800000) { $res.error = '图片太大（超过 1.8MB），请用默认程序打开'; return $res }
            $mime = switch ($res.ext) {
                '.png' { 'image/png' } '.jpg' { 'image/jpeg' } '.jpeg' { 'image/jpeg' }
                '.gif' { 'image/gif' } '.webp' { 'image/webp' } '.bmp' { 'image/bmp' }
                '.ico' { 'image/x-icon' } '.svg' { 'image/svg+xml' } default { 'application/octet-stream' }
            }
            $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($fi.FullName))
            $res.dataUrl = 'data:' + $mime + ';base64,' + $b64
            $res.isImage = $true
            $res.ok = $true
            return $res
        }
        $res.error = '暂不支持预览此类型，请用默认程序打开'
        return $res
    } catch { $res.error = $_.Exception.Message; return $res }
}

function Handle-Request($method, $route, $query, $bodyText, $headers) {
    if ($method -eq 'OPTIONS') { return @{ code = 204; obj = @{ ok = $true } } }
    $route = $route.TrimStart('/')

    switch ($route) {
        '' { return @{ raw = '01 首页.html' } }
        'index.html' { return @{ raw = '01 首页.html' } }
        'favicon.ico' { return @{ empty = 204 } }
        'api/health' { return @{ code = 200; obj = @{ ok = $true; port = $Port; root = $Root; version = (Get-Version).version; name = 'HomeDesk' } } }
        'api/status' {
            $s = Get-Status
            Set-Prop $s 'config' (Get-Config)
            Set-Prop $s 'manifest' (Get-Version)
            return @{ code = 200; obj = $s }
        }
        'api/check'  { return @{ code = 200; obj = (Check-Update) } }
        'api/update' { return @{ code = 200; obj = (Apply-Update) } }
        'api/restart' {
            $script:RestartRequested = $true
            Log-Line '收到重启请求，准备重启服务'
            return @{ code = 200; obj = @{ ok = $true; message = '服务正在重启' } }
        }
        'api/config' {
            if ($method -ne 'POST' -or -not $bodyText) { return @{ code = 400; obj = @{ ok = $false; error = 'bad request' } } }
            $b = $bodyText | ConvertFrom-Json
            $cfg = Get-Config
            foreach ($k in @('repo', 'branch', 'apiBase', 'checkIntervalHours', 'autoCheck', 'autoInstall', 'manifestPath', 'tokenEnv', 'feedbackEmail')) {
                if ($b.PSObject.Properties.Name -contains $k) { $cfg | Add-Member -Name $k -Value $b.$k -MemberType NoteProperty -Force }
            }
            Write-Json $CfgFile $cfg
            Log-Line '更新配置已修改'
            return @{ code = 200; obj = @{ ok = $true; config = $cfg } }
        }
        'api/data' {
            if ($method -eq 'GET') {
                $d = Read-Json $DataFile $null
                if ($null -eq $d) { return @{ code = 200; obj = @{ exists = $false } } }
                return @{ code = 200; obj = $d }
            }
            if ($bodyText) {
                try {
                    $null = $bodyText | ConvertFrom-Json
                    $tmp = $DataFile + '.tmp'
                    [IO.File]::WriteAllText($tmp, $bodyText, (New-Object Text.UTF8Encoding($false)))
                    if (Test-Path -LiteralPath $DataFile) { Remove-Item -LiteralPath $DataFile -Force }
                    Move-Item -LiteralPath $tmp -Destination $DataFile -Force
                    return @{ code = 200; obj = @{ ok = $true } }
                } catch { return @{ code = 400; obj = @{ ok = $false; error = $_.Exception.Message } } }
            }
            return @{ code = 400; obj = @{ ok = $false; error = 'empty body' } }
        }
        'api/diag' {
            $st = Get-Status
            $logTail = ''
            if (Test-Path -LiteralPath $LogFile) {
                $logTail = ((Get-Content -LiteralPath $LogFile -Tail 12 -Encoding UTF8) -join "`n")
            }
            return @{ code = 200; obj = @{
                ok = $true; version = (Get-Version).version; state = [string]$st.state;
                checkedAt = [string]$st.checkedAt; checkError = [string]$st.checkError;
                logTail = $logTail; root = $Root; port = $Port
            } }
        }
        'api/feedback' {
            if ($method -ne 'POST') {
                $count = 0
                if (Test-Path -LiteralPath $FeedbackFile) {
                    $count = @((Get-Content -LiteralPath $FeedbackFile -Encoding UTF8) | Where-Object { $_ -like '### *' }).Count
                }
                return @{ code = 200; obj = @{ ok = $true; count = $count; email = [string](Get-Config).feedbackEmail } }
            }
            if (-not $bodyText) { return @{ code = 400; obj = @{ ok = $false; error = '反馈内容不能为空' } } }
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
                '', "### $at · $kind", "- 版本：v$((Get-Version).version)",
                "- 联系方式：$(if ($contact.Trim()) { $contact } else { '未填写' })",
                '- 内容：', "> $bodyLines", ''
            )
            $line = ($lines -join "`r`n")
            [IO.File]::AppendAllText($FeedbackFile, $line, (New-Object Text.UTF8Encoding($false)))
            Log-Line '本机已留档一条用户反馈'
            return @{ code = 200; obj = @{ ok = $true; saved = $true; at = $at } }
        }
        'api/tool/hash' {
            if (-not $bodyText) { return @{ code = 400; obj = @{ ok = $false; error = 'empty body' } } }
            $b = $bodyText | ConvertFrom-Json
            $res = @()
            foreach ($f in @($b.files)) {
                $ff = Clean-Path $f
                if ($ff -and (Test-Path -LiteralPath $ff -PathType Leaf)) {
                    $res += @{ file = $ff; sha256 = (Get-FileHash -LiteralPath $ff -Algorithm SHA256).Hash.ToLowerInvariant(); size = [int64](Get-Item -LiteralPath $ff).Length }
                } else { $res += @{ file = $ff; error = 'not found' } }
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
        'api/fs/scan' {
            $p = QParam $query 'path'
            return @{ code = 200; obj = (Scan-Folder $p) }
        }
        'api/fs/list' {
            $p = QParam $query 'path'
            return @{ code = 200; obj = (List-Folder $p) }
        }
        'api/fs/read' {
            $p = QParam $query 'path'
            return @{ code = 200; obj = (Read-TextFile $p) }
        }
        'api/open' {
            if (-not $bodyText) { return @{ code = 400; obj = @{ ok = $false; error = 'empty body' } } }
            $b = $bodyText | ConvertFrom-Json
            $p = Clean-Path $b.path
            if (-not $p -or -not (Test-Path -LiteralPath $p)) { return @{ code = 404; obj = @{ ok = $false; error = '路径不存在' } } }
            try {
                if ($b.reveal -and -not (Test-Path -LiteralPath $p -PathType Container)) {
                    Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"' + $p + '"')
                } elseif (Test-Path -LiteralPath $p -PathType Container) {
                    Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $p + '"')
                } else {
                    Start-Process -FilePath $p
                }
                return @{ code = 200; obj = @{ ok = $true } }
            } catch { return @{ code = 200; obj = @{ ok = $false; error = $_.Exception.Message } } }
        }
        'api/pick-folder' {
            $id = [guid]::NewGuid().ToString('N')
            $jobFile = Join-Path $env:TEMP ('homedesk-pick-' + $id + '.txt')
            $q = $jobFile.Replace("'", "''")
            $code = "Add-Type -AssemblyName System.Windows.Forms; `$d = New-Object System.Windows.Forms.FolderBrowserDialog; `$d.Description = '选择要关联的项目文件夹'; `$d.ShowNewFolderButton = `$true; if (`$d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { [IO.File]::WriteAllText('$q', `$d.SelectedPath, [Text.Encoding]::UTF8) } else { [IO.File]::WriteAllText('$q', 'CANCEL', [Text.Encoding]::UTF8) }"
            try {
                Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', $code) -WindowStyle Hidden
            } catch { return @{ code = 500; obj = @{ ok = $false; error = $_.Exception.Message } } }
            return @{ code = 200; obj = @{ ok = $true; id = $id } }
        }
        'api/pick-folder/result' {
            $id = QParam $query 'id'
            if ($id -notmatch '^[a-f0-9]{32}$') { return @{ code = 400; obj = @{ ok = $false; error = 'bad id' } } }
            $f = Join-Path $env:TEMP ('homedesk-pick-' + $id + '.txt')
            if (-not (Test-Path -LiteralPath $f)) { return @{ code = 200; obj = @{ ok = $true; done = $false } } }
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8).Trim() } catch {}
            try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch {}
            if (-not $txt -or $txt -eq 'CANCEL') { return @{ code = 200; obj = @{ ok = $true; done = $true; cancelled = $true } } }
            return @{ code = 200; obj = @{ ok = $true; done = $true; cancelled = $false; path = $txt } }
        }
        default {
            if ($route -match '^(01 首页\.html|06 妙招库\.json|04 版本清单\.json)$') { return @{ raw = $route } }
            if ($route -match '\.(html|json)$') { return @{ raw = ([IO.Path]::GetFileName($route)) } }
            return @{ code = 404; obj = @{ ok = $false; error = 'unknown route' } }
        }
    }
}

function Read-HttpRequest($client) {
    $client.ReceiveTimeout = 6000
    $client.SendTimeout = 6000
    $stream = $client.GetStream()
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 8192
    $headerEnd = -1
    $contentLength = 0
    while ($true) {
        $n = $stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $ms.Write($buf, 0, $n)
        if ($headerEnd -lt 0) {
            $arr = $ms.ToArray()
            $s = [Text.Encoding]::ASCII.GetString($arr)
            $idx = $s.IndexOf("`r`n`r`n")
            if ($idx -ge 0) {
                $headerEnd = $idx + 4
                $head = $s.Substring(0, $idx)
                $m = [regex]::Match($head, '(?im)^Content-Length:\s*(\d+)')
                if ($m.Success) { $contentLength = [int]$m.Groups[1].Value }
                if ($contentLength -gt 8388608) { throw 'request too large' }
            }
        }
        if ($headerEnd -ge 0 -and (($ms.Length - $headerEnd) -ge $contentLength)) { break }
        if ($ms.Length -gt 9000000) { throw 'request too large' }
    }
    $all = $ms.ToArray()
    if ($headerEnd -lt 0) { throw 'bad request' }
    $headText = [Text.Encoding]::ASCII.GetString($all, 0, ($headerEnd - 4))
    $lines = $headText -split "`r`n"
    $fm = [regex]::Match($lines[0], '^(\S+)\s+(\S+)')
    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $hm = [regex]::Match($lines[$i], '^([^:]+):\s*(.*)$')
        if ($hm.Success) { $headers[$hm.Groups[1].Value.Trim().ToLower()] = $hm.Groups[2].Value.Trim() }
    }
    $bodyLen = $all.Length - $headerEnd
    if ($bodyLen -gt $contentLength) { $bodyLen = $contentLength }
    $body = ''
    if ($bodyLen -gt 0) { $body = [Text.Encoding]::UTF8.GetString($all, $headerEnd, $bodyLen) }
    return @{ method = $fm.Groups[1].Value.ToUpper(); path = $fm.Groups[2].Value; body = $body; headers = $headers }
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
Log-Line "服务启动 v$((Get-Version).version)，端口 $Port"
Save-Status (Get-Status)
$st0 = Get-Status
if ($st0.restartNeeded -or $st0.state -eq 'updated') {
    Set-Prop $st0 'restartNeeded' $false
    Set-Prop $st0 'state' 'uptodate'
    Set-Prop $st0 'hasUpdate' $false
    Set-Prop $st0 'message' ('已是最新版本 ' + (Get-Version).version)
    Save-Status $st0
}

$lastCheck = [DateTime]::MinValue
$st = Get-Status
if ($st.checkedAt) {
    try { $lastCheck = [datetime]::Parse($st.checkedAt) } catch {}
}
$initCfg = Get-Config
$initInterval = 6
if ($initCfg -and $initCfg.checkIntervalHours) { $initInterval = [double]$initCfg.checkIntervalHours }
if ($initInterval -lt 0.1) { $initInterval = 0.1 }
if ($lastCheck -eq [DateTime]::MinValue) { $lastCheck = (Get-Date).AddSeconds(-($initInterval * 3600) + 20) }

try {
    while ($true) {
        if (Test-Path -LiteralPath $StopFile) { Remove-Item -LiteralPath $StopFile -Force; break }
        if ($listener.Pending()) {
            $client = $null
            try {
                $client = $listener.AcceptTcpClient()
                $req = Read-HttpRequest $client
                $rawPath = [string]$req.path
                $qi = $rawPath.IndexOf('?')
                $routePart = $rawPath
                $query = ''
                if ($qi -ge 0) { $routePart = $rawPath.Substring(0, $qi); $query = $rawPath.Substring($qi + 1) }
                $route = [uri]::UnescapeDataString($routePart)
                $origin = ''
                if ($req.headers.ContainsKey('origin')) { $origin = [string]$req.headers['origin'] }
                if ($route.StartsWith('/api/') -and $origin -and $origin -ne "http://127.0.0.1:$Port" -and $origin -ne "http://localhost:$Port") {
                    Respond-Json $client 403 @{ ok = $false; error = 'forbidden origin' }
                } else {
                    $res = Handle-Request $req.method $route $query $req.body $req.headers
                    if ($res.ContainsKey('raw')) { Serve-File $client (Join-Path $Root $res.raw) }
                    elseif ($res.ContainsKey('empty')) { Write-Empty $client $res.empty }
                    elseif ($res.ContainsKey('code')) { Respond-Json $client $res.code $res.obj }
                    else { Respond-Json $client 200 $res }
                }
            } catch {
                try { if ($client) { Respond-Json $client 500 @{ ok = $false; error = $_.Exception.Message } } } catch {}
            } finally {
                try { if ($client) { $client.Close() } } catch {}
            }
            if ($script:RestartRequested) { break }
        }
        $cfg = Get-Config
        $intervalHours = 6
        if ($cfg -and $cfg.checkIntervalHours) { $intervalHours = [double]$cfg.checkIntervalHours }
        if ($intervalHours -lt 0.1) { $intervalHours = 0.1 }
        $autoCheck = $true
        if ($cfg -and ($cfg.PSObject.Properties.Name -contains 'autoCheck')) { $autoCheck = [bool]$cfg.autoCheck }
        $autoInstall = $false
        if ($cfg -and ($cfg.PSObject.Properties.Name -contains 'autoInstall')) { $autoInstall = [bool]$cfg.autoInstall }
        if ($autoCheck -and ((Get-Date) - $lastCheck).TotalSeconds -ge ($intervalHours * 3600)) {
            if ((Get-Date) -ge $lastCheck) {
                $lastCheck = Get-Date
                $r = Check-Update
                if ($autoInstall -and $r.hasUpdate) { Apply-Update | Out-Null }
            }
        }
        Start-Sleep -Milliseconds 120
    }
} finally {
    try { $listener.Stop() } catch {}
    Log-Line '服务已停止'
    if ($script:RestartRequested) {
        Start-Sleep -Milliseconds 500
        $svcPath = $PSCommandPath
        if (-not $svcPath) { $svcPath = $MyInvocation.MyCommand.Path }
        $argStr = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $svcPath + '"'
        $ok = $false
        try {
            $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = ('powershell.exe ' + $argStr); CurrentDirectory = $Root }
            if ($r -and $r.ReturnValue -eq 0) { $ok = $true; Log-Line '已发起重启新进程（WMI）' }
        } catch {}
        if (-not $ok) {
            try {
                Start-Process -FilePath 'powershell.exe' -ArgumentList $argStr -WindowStyle Hidden -WorkingDirectory $Root -ErrorAction Stop
                Log-Line '已发起重启新进程'
            } catch {
                Log-Line ('重启失败：' + $_.Exception.Message)
            }
        }
        # 确认新进程是否已接手监听；若未接手则在本进程内重新加载服务脚本（不依赖子进程）
        $up = $false
        for ($i = 0; $i -lt 8; $i++) {
            Start-Sleep -Milliseconds 300
            try {
                $tcp = New-Object Net.Sockets.TcpClient
                $iar = $tcp.BeginConnect('127.0.0.1', $Port, $null, $null)
                if ($iar.AsyncWaitHandle.WaitOne(200)) {
                    $tcp.EndConnect($iar)
                    $up = $true
                }
                $tcp.Close()
                if ($up) { break }
            } catch {}
        }
        if (-not $up) {
            Log-Line '外部重启未生效，改为进程内重新加载服务脚本'
            try { & $svcPath } catch { Log-Line ('进程内重启失败：' + $_.Exception.Message) }
        }
    }
}
