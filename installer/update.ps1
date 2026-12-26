<#
.SYNOPSIS
    mpv-rukalazy 一键更新与个人配置迁移工具（支持在线轻量更新、离线 .zip/.7z 原地升级、yt-dlp 更新与一键回滚）。

.DESCRIPTION
    1. 分层更新：
       - 默认从 GitHub 最新稳定 Release 拉取轻量源码包（脚本/配置/着色器/工具/文档），几秒完成；
       - 可切换 -Channel main 获取最新开发版，或 -Tag 指定具体版本；
       - 支持 -Archive <路径>（或直接将 .zip/.7z 拖到 installer\update.bat 图标上）进行离线更新或完整 Release .7z 原地升级；
       - 若轻量更新检测到新版 runtimeEpoch 递增（底层 mpv.exe / Cookie 桥 / vs-plugins 升级），会自动提示下载整包 .7z 拖入升级。
    2. 个人配置保留：
       - 纯个人状态（saved-props.json、live-favorites.json、translate_config.json、sub_*color_presets.json、bilibili_danmaku_state.conf、_cache/watch_later/、com.mpv_lazy.cookie_bridge.json 等）与可选大组件（whisper/、DLC-vsNV、*.engine）绝对不覆盖、不删除；
       - 通过 portable_config/user.conf 长期解耦个人设置；首次升级自动将旧版 script-opts.conf / mpv.conf 中的代理端口与常见个人设置迁入 user.conf；
       - 检测到 input_uosc.conf / menu.conf / profiles.conf 存在本地修改时高亮提示差异与备份路径。
    3. 精准清理与一键回滚：
       - 仅清理官方已移除的托管文件与历史重构残留（如 bilibili_danmaku.lua），删除前全部纳入时间戳备份；
       - 每次更新自动生成 _backup\update-<时间戳>\rollback-manifest.json，支持一键完整回滚。

.EXAMPLE
    .\installer\update.ps1
    .\installer\update.ps1 -Channel stable -UpdateYtDlp
    .\installer\update.ps1 -Channel main -DryRun
    .\installer\update.ps1 -Archive "D:\Downloads\mpv-rukalazy-v2.3.0.7z"
    .\installer\update.ps1 -Rollback
#>
[CmdletBinding()]
param(
    [ValidateSet('', 'stable', 'main')]
    [string]$Channel = '',

    [string]$Tag = '',

    [string]$Archive = '',

    [switch]$UpdateYtDlp,

    [switch]$Rollback,

    [string]$BackupName = '',

    [string]$Proxy = '',

    [string]$Mirror = '',

    [string]$TargetRoot = '',

    [switch]$DryRun,

    [switch]$Yes,

    [switch]$Force
)

$ErrorActionPreference = 'Stop'

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
    # 忽略旧系统或高版本 .NET 已默认启用的情况
}

# ============================================================
# 常量与路径定义
# ============================================================
$RepoOwner = 'ruka810'
$RepoName  = 'mpv-rukalazy'

if ([string]::IsNullOrWhiteSpace($TargetRoot)) {
    $Root = (Get-Item -LiteralPath (Resolve-Path (Join-Path $PSScriptRoot '..')).Path).FullName
} else {
    $Root = (Get-Item -LiteralPath (Resolve-Path $TargetRoot).Path).FullName
}

$PortableDir    = Join-Path $Root 'portable_config'
$CacheDir       = Join-Path $PortableDir '_cache'
$StateFilePath  = Join-Path $CacheDir 'update_state.json'
$MetaFilePath   = Join-Path (Join-Path $Root 'installer') 'update-meta.json'
$BackupRootDir  = Join-Path $Root '_backup'
$Utf8NoBom      = New-Object System.Text.UTF8Encoding($false)

# 绝对受保护路径：任何模式（含整包 .7z 原地升级与废弃文件清理）绝不覆盖、绝不删除
$ProtectedPathRegex = @(
    '^portable_config\\user\.conf$',
    '^portable_config\\(saved-props\.json|live-favorites\.json|sub_color_presets\.json|sub_outline_color_presets\.json|bilibili_danmaku_state\.conf|translate_config\.json|playlist_temp\.mpl)$',
    '^portable_config\\scripts\\bilibili_danmaku_state\.conf$',
    '^portable_config\\(_cache|cache|watch_later)(\\|$)',
    '^portable_config\\tools\\.*\.lock$',
    '^portable_config\\tools\\chrome_cookie_bridge\\(com\.mpv_lazy\.cookie_bridge\.json|extension\.pem|extension\.crx)$',
    'cookies?\.(txt|json)$',
    '^(whisper|_backup|_release|\.git|\.trae|\.vscode|\.screenshots)(\\|$)',
    '^vs-plugins\\vsmlrt-cuda(\\|$)',
    '^vs-plugins\\(bilateralgpu_rtc|dfttest2_nvrtc|bm3dcuda_rtc)\.dll$',
    '\.(engine|engine\.cache|log|tmp|bak)$'
)

# 从源码包部署时跳过纯仓库开发元文件（避免把 .githooks / .gitignore 散落到普通用户目录）
$SourceOnlySkipRegex = @(
    '^\.git(ignore|attributes)$',
    '^\.githooks(\\|$)',
    '^\.github(\\|$)'
)

# 首次无基线升级时，mpv.conf 允许自动迁移至 user.conf 的常见个人化选项白名单
$PersonalMpvOptionWhitelist = @(
    'vo', 'gpu-context', 'd3d11-exclusive-fs', 'd3d11-flip',
    'hwdec', 'hwdec-codecs', 'd3d11-adapter', 'vulkan-device',
    'geometry', 'autofit', 'autofit-larger', 'autofit-smaller',
    'ontop', 'border', 'title-bar', 'snap-window', 'hidpi-window-scale',
    'keep-open', 'save-position-on-quit', 'pause', 'fullscreen',
    'audio-device', 'audio-exclusive', 'volume-max', 'audio-channels', 'alang',
    'video-sync', 'interpolation', 'tscale', 'cscale', 'scale', 'dscale',
    'icc-profile-auto', 'target-prim', 'target-trc', 'deband', 'deinterlace',
    'osd-font-size', 'osd-color', 'osd-outline-color', 'osd-duration',
    'sub-font', 'sub-font-size', 'sub-color', 'sub-outline-color',
    'sub-outline-size', 'sub-back-color', 'sub-blur', 'sub-shadow-offset',
    'sub-codepage', 'slang', 'sub-auto', 'sub-file-paths',
    'screenshot-format', 'screenshot-template', 'screenshot-jpeg-quality',
    'screenshot-png-compression', 'screenshot-high-bit-depth',
    'demuxer-max-bytes', 'demuxer-max-back-bytes'
)

# script-opts.conf 中属于框架内部衔接的键，无基线时不做自动迁移（避免旧路径/旧扩展名列表锁死新版）
$InternalScriptOptKeys = @(
    'ytdl_hook-ytdl_path',
    'contextmenu_plus-input_conf',
    'commands-history_path',
    'save_global_props-props',
    'uosc-video_types',
    'uosc-audio_types',
    'uosc-image_types',
    'uosc-subtitle_types'
)

# ============================================================
# 基础工具函数
# ============================================================
function Write-Step { param([string]$Message) Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Info { param([string]$Message) Write-Host "    $Message" -ForegroundColor Gray }
function Write-Ok   { param([string]$Message) Write-Host "  [OK] $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host "  [WARN] $Message" -ForegroundColor Yellow }
function Write-Err  { param([string]$Message) Write-Host "  [ERROR] $Message" -ForegroundColor Red }

function Normalize-RelPath {
    param([string]$PathValue)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return '' }
    return ($PathValue -replace '/', '\').TrimStart('\')
}

function Get-RelativePathStrict {
    param([string]$BaseDir, [string]$ChildPath)
    $canonBase = (Get-Item -LiteralPath $BaseDir).FullName.TrimEnd('\') + '\'
    $canonChild = (Get-Item -LiteralPath $ChildPath).FullName
    if (-not $canonChild.StartsWith($canonBase, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "路径越界或前缀不匹配：Base='$canonBase' Child='$canonChild'"
    }
    return Normalize-RelPath ($canonChild.Substring($canonBase.Length))
}

function Test-AnyRegex {
    param([string]$Value, [string[]]$Patterns)
    foreach ($p in $Patterns) {
        if ($Value -match $p) { return $true }
    }
    return $false
}

function Test-IsProtectedPath {
    param([string]$RelPath)
    $norm = Normalize-RelPath $RelPath
    return (Test-AnyRegex -Value $norm -Patterns $ProtectedPathRegex)
}

function Get-FileSha256 {
    param([string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) { return '' }
    return (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash.ToLower()
}

function Read-TextUtf8 {
    param([string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) { return '' }
    return [System.IO.File]::ReadAllText($FilePath, [System.Text.Encoding]::UTF8)
}

function Write-TextUtf8NoBom {
    param([string]$FilePath, [string]$Content)
    $parent = Split-Path -Parent $FilePath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($FilePath, $Content, $Utf8NoBom)
}

function Copy-FileWithDirs {
    param([string]$SourcePath, [string]$DestPath)
    $parent = Split-Path -Parent $DestPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    Copy-Item -LiteralPath $SourcePath -Destination $DestPath -Force
}

function Get-SevenZipPath {
    $local7z = Join-Path $Root '7z.exe'
    if (Test-Path -LiteralPath $local7z) { return $local7z }
    $scriptParent7z = Join-Path (Split-Path -Parent $PSScriptRoot) '7z.exe'
    if (Test-Path -LiteralPath $scriptParent7z) { return $scriptParent7z }
    $cmd = Get-Command 7z -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $pf7z = 'C:\Program Files\7-Zip\7z.exe'
    if (Test-Path -LiteralPath $pf7z) { return $pf7z }
    return $null
}

function Get-LocalMeta {
    if (Test-Path -LiteralPath $MetaFilePath) {
        try {
            return (Read-TextUtf8 $MetaFilePath | ConvertFrom-Json)
        } catch {
            Write-Warn "读取 installer\update-meta.json 失败：$($_.Exception.Message)"
        }
    }
    return $null
}

function Get-LocalState {
    if (Test-Path -LiteralPath $StateFilePath) {
        try {
            return (Read-TextUtf8 $StateFilePath | ConvertFrom-Json)
        } catch {
            Write-Warn "读取本地更新状态文件失败，将按首次更新处理：$($_.Exception.Message)"
        }
    }
    return $null
}

function Confirm-Action {
    param([string]$Prompt, [bool]$DefaultYes = $true)
    if ($Yes) { return $true }
    $hint = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    $ans = Read-Host "$Prompt $hint"
    if ([string]::IsNullOrWhiteSpace($ans)) { return $DefaultYes }
    return ($ans.Trim() -match '^(y|yes)$')
}

# ============================================================
# 配置文件解析（支持引号内 # 保留，如 "#C8B6FF"）
# ============================================================
function Strip-MpvInlineComment {
    param([string]$Line)
    if ($null -eq $Line) { return '' }
    $inSingle = $false
    $inDouble = $false
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $ch = $Line[$i]
        if ($ch -eq "'" -and -not $inDouble) {
            $inSingle = -not $inSingle
        } elseif ($ch -eq '"' -and -not $inSingle) {
            $inDouble = -not $inDouble
        } elseif ($ch -eq '#' -and -not $inSingle -and -not $inDouble) {
            break
        }
        [void]$sb.Append($ch)
    }
    return $sb.ToString().Trim()
}

function Parse-MpvConfOptions {
    param([string]$FilePath)
    $result = [ordered]@{}
    if (-not (Test-Path -LiteralPath $FilePath)) { return $result }

    $lines = [System.IO.File]::ReadAllLines($FilePath, [System.Text.Encoding]::UTF8)
    $inDefaultSection = $true

    foreach ($raw in $lines) {
        $clean = Strip-MpvInlineComment $raw
        if ([string]::IsNullOrWhiteSpace($clean)) { continue }

        if ($clean -match '^\[(.+)\]$') {
            $secName = $Matches[1].Trim()
            $inDefaultSection = ($secName -eq 'default')
            continue
        }
        if (-not $inDefaultSection) { continue }

        if ($clean -match '^([A-Za-z0-9_\-]+)\s*=\s*(.*)$') {
            $key = $Matches[1].Trim()
            $val = $Matches[2].Trim()
            if ($key -in @('include', 'input-conf')) { continue }
            if ($key -match '-(append|add|remove|clr|pre|set|toggle)$') { continue }
            $result[$key] = $val
        }
    }
    return $result
}

function Parse-ScriptOptsConf {
    param([string]$FilePath)
    $active = [ordered]@{}
    $commentedKeys = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)

    if (-not (Test-Path -LiteralPath $FilePath)) {
        return [PSCustomObject]@{
            Active        = $active
            CommentedKeys = $commentedKeys
        }
    }

    $lines = [System.IO.File]::ReadAllLines($FilePath, [System.Text.Encoding]::UTF8)
    foreach ($raw in $lines) {
        $trimmed = $raw.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }

        if ($trimmed.StartsWith('#')) {
            $uncommented = $trimmed.TrimStart('#').Trim()
            if ($uncommented -match '^script-opts(?:-append|-add)?\s*=\s*([A-Za-z0-9_\-\.]+)\s*=') {
                [void]$commentedKeys.Add($Matches[1].Trim())
            }
            continue
        }

        $clean = Strip-MpvInlineComment $trimmed
        if ($clean -match '^script-opts(?:-append|-add)?\s*=\s*([A-Za-z0-9_\-\.]+)\s*=\s*(.*)$') {
            $optKey = $Matches[1].Trim()
            $optVal = $Matches[2].Trim()
            $active[$optKey] = $optVal
        }
    }

    return [PSCustomObject]@{
        Active        = $active
        CommentedKeys = $commentedKeys
    }
}

function Get-EffectiveProxyFromConfigs {
    $userConf = Join-Path $PortableDir 'user.conf'
    $scriptOpts = Join-Path $PortableDir 'script-opts.conf'

    $userParsed = Parse-ScriptOptsConf $userConf
    if ($userParsed.Active.Contains('proxy_router-proxy')) {
        return $userParsed.Active['proxy_router-proxy']
    }

    $optsParsed = Parse-ScriptOptsConf $scriptOpts
    if ($optsParsed.Active.Contains('proxy_router-proxy')) {
        return $optsParsed.Active['proxy_router-proxy']
    }

    return ''
}

function Get-NormalizedEffectiveLines {
    param([string]$FilePath)
    $list = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $FilePath)) { return $list }
    $lines = [System.IO.File]::ReadAllLines($FilePath, [System.Text.Encoding]::UTF8)
    foreach ($raw in $lines) {
        $t = $raw.Trim()
        if ([string]::IsNullOrWhiteSpace($t) -or $t.StartsWith('#')) { continue }
        $norm = ($t -replace '\s+', ' ').Trim()
        if (-not [string]::IsNullOrWhiteSpace($norm)) {
            $list.Add($norm)
        }
    }
    return $list
}

# ============================================================
# 网络与智能代理探测
# ============================================================
function Test-ProxyUrlReachable {
    param([string]$ProxyUrl, [int]$TimeoutMs = 350)
    if ([string]::IsNullOrWhiteSpace($ProxyUrl)) { return $false }

    $candidate = $ProxyUrl.Trim()
    if ($candidate -notmatch '^[a-zA-Z]+://') {
        $candidate = "http://$candidate"
    }

    $uri = $null
    try {
        $uri = [System.Uri]$candidate
    } catch {
        return $false
    }

    # Windows PowerShell 5.1 (.NET Framework) WebProxy 仅原生支持 http/https 代理协议
    if ($uri.Scheme -notin @('http', 'https')) {
        return $false
    }

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($uri.Host, $uri.Port, $null, $null)
        $connected = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($connected -and $client.Connected) {
            $client.EndConnect($iar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Get-SystemProxyUrl {
    try {
        $sysProxy = [System.Net.WebRequest]::GetSystemWebProxy()
        if ($null -eq $sysProxy) { return '' }
        $testUri = [System.Uri]'https://api.github.com'
        if ($sysProxy.IsBypassed($testUri)) { return '' }
        $proxyUri = $sysProxy.GetProxy($testUri)
        if ($null -ne $proxyUri -and $proxyUri.AbsoluteUri -ne $testUri.AbsoluteUri) {
            return $proxyUri.AbsoluteUri.TrimEnd('/')
        }
    } catch {
        return ''
    }
    return ''
}

function Resolve-NetworkContext {
    # 优先级：1. 显式 -Proxy  2. 环境变量  3. Windows 系统代理  4. user.conf/script-opts.conf 的 proxy_router-proxy  5. 直连
    $candidates = New-Object System.Collections.Generic.List[object]

    if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
        $candidates.Add([PSCustomObject]@{ Url = $Proxy.Trim(); Source = '命令行参数 -Proxy'; ForceUse = $true })
    }
    if (-not [string]::IsNullOrWhiteSpace($env:HTTPS_PROXY)) {
        $candidates.Add([PSCustomObject]@{ Url = $env:HTTPS_PROXY.Trim(); Source = '环境变量 HTTPS_PROXY'; ForceUse = $false })
    } elseif (-not [string]::IsNullOrWhiteSpace($env:HTTP_PROXY)) {
        $candidates.Add([PSCustomObject]@{ Url = $env:HTTP_PROXY.Trim(); Source = '环境变量 HTTP_PROXY'; ForceUse = $false })
    }

    $sysProxy = Get-SystemProxyUrl
    if (-not [string]::IsNullOrWhiteSpace($sysProxy)) {
        $candidates.Add([PSCustomObject]@{ Url = $sysProxy; Source = 'Windows 系统代理'; ForceUse = $false })
    }

    $confProxy = Get-EffectiveProxyFromConfigs
    if (-not [string]::IsNullOrWhiteSpace($confProxy)) {
        $candidates.Add([PSCustomObject]@{ Url = $confProxy; Source = '配置 proxy_router-proxy'; ForceUse = $false })
    }

    $seen = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in $candidates) {
        if (-not $seen.Add($c.Url)) { continue }
        $normalized = if ($c.Url -match '^[a-zA-Z]+://') { $c.Url } else { "http://$($c.Url)" }

        if ($c.ForceUse) {
            return [PSCustomObject]@{
                ProxyUrl = $normalized
                Source   = $c.Source
                Mode     = 'proxy'
            }
        }
        if (Test-ProxyUrlReachable -ProxyUrl $normalized -TimeoutMs 350) {
            return [PSCustomObject]@{
                ProxyUrl = $normalized
                Source   = $c.Source
                Mode     = 'proxy'
            }
        }
    }

    return [PSCustomObject]@{
        ProxyUrl = ''
        Source   = '直连'
        Mode     = 'direct'
    }
}

function Format-DownloadUrl {
    param([string]$OriginalUrl)
    if ([string]::IsNullOrWhiteSpace($Mirror)) { return $OriginalUrl }
    $prefix = $Mirror.Trim()
    if (-not $prefix.EndsWith('/')) { $prefix += '/' }
    return "$prefix$OriginalUrl"
}

function Invoke-GitHubApi {
    param([string]$Url, [object]$NetCtx)
    $headers = @{
        'User-Agent' = "mpv-rukalazy-updater/1.0"
        'Accept'     = 'application/vnd.github+json'
    }

    $attempts = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($NetCtx.ProxyUrl)) {
        $attempts.Add($NetCtx.ProxyUrl)
    }
    $attempts.Add('') # 回退直连

    $lastError = $null
    foreach ($p in $attempts) {
        try {
            $params = @{
                Uri        = $Url
                Headers    = $headers
                TimeoutSec = 20
            }
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                $params['UseBasicParsing'] = $true
            }
            if (-not [string]::IsNullOrWhiteSpace($p)) {
                $params['Proxy'] = $p
            }
            return (Invoke-RestMethod @params)
        } catch {
            $lastError = $_
            if (-not [string]::IsNullOrWhiteSpace($p)) {
                Write-Warn "通过代理 ($p) 请求 GitHub API 失败，尝试直连..."
            }
        }
    }

    throw "无法连接 GitHub API ($Url)：$($lastError.Exception.Message)"
}

# GitHub 匿名 API 每 IP 每小时只有 60 次配额，热门版本发布后容易被刷成 403。
# 网页与订阅源不受该配额限制，这里作为发版高峰期的备用解析通道。
function Invoke-WebText {
    param([string]$Url, [object]$NetCtx)

    $headers = @{ 'User-Agent' = 'mpv-rukalazy-updater/1.0' }
    $attempts = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($NetCtx.ProxyUrl)) {
        $attempts.Add($NetCtx.ProxyUrl)
    }
    $attempts.Add('')

    $lastError = $null
    foreach ($p in $attempts) {
        try {
            $params = @{
                Uri        = $Url
                Headers    = $headers
                TimeoutSec = 20
            }
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                $params['UseBasicParsing'] = $true
            }
            if (-not [string]::IsNullOrWhiteSpace($p)) {
                $params['Proxy'] = $p
            }
            $response = Invoke-WebRequest @params
            return [string]$response.Content
        } catch {
            $lastError = $_
            if (-not [string]::IsNullOrWhiteSpace($p)) {
                Write-Warn "通过代理 ($p) 请求 $Url 失败，尝试直连..."
            }
        }
    }

    throw "无法访问 $Url：$($lastError.Exception.Message)"
}

function Resolve-LatestTagViaAtom {
    param([object]$NetCtx)
    $content = Invoke-WebText -Url "https://github.com/$RepoOwner/$RepoName/releases.atom" -NetCtx $NetCtx
    $match = [regex]::Match($content, '/releases/tag/([^"/]+)')
    if (-not $match.Success) { throw 'Release 订阅源中没有可用的 Tag' }
    return $match.Groups[1].Value
}

function Resolve-MainCommitViaAtom {
    param([object]$NetCtx)
    $content = Invoke-WebText -Url "https://github.com/$RepoOwner/$RepoName/commits/main.atom" -NetCtx $NetCtx
    $match = [regex]::Match($content, 'Grit::Commit/([0-9a-f]{7,40})')
    if (-not $match.Success) { throw '提交订阅源中没有可用的提交信息' }
    return $match.Groups[1].Value
}

function Invoke-FileDownload {
    param([string]$Url, [string]$OutFile, [object]$NetCtx)
    $finalUrl = Format-DownloadUrl $Url
    $headers = @{ 'User-Agent' = 'mpv-rukalazy-updater/1.0' }

    $attempts = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($NetCtx.ProxyUrl)) {
        $attempts.Add($NetCtx.ProxyUrl)
    }
    $attempts.Add('')

    $oldPref = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    $lastError = $null
    try {
        foreach ($p in $attempts) {
            try {
                if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
                $params = @{
                    Uri        = $finalUrl
                    OutFile    = $OutFile
                    Headers    = $headers
                    TimeoutSec = 180
                }
                if ($PSVersionTable.PSVersion.Major -lt 6) {
                    $params['UseBasicParsing'] = $true
                }
                if (-not [string]::IsNullOrWhiteSpace($p)) {
                    $params['Proxy'] = $p
                }
                Invoke-WebRequest @params | Out-Null
                if ((Test-Path -LiteralPath $OutFile) -and (Get-Item -LiteralPath $OutFile).Length -gt 0) {
                    return
                }
            } catch {
                $lastError = $_
                if (-not [string]::IsNullOrWhiteSpace($p)) {
                    Write-Warn "通过代理 ($p) 下载失败，尝试直连..."
                }
            }
        }
    } finally {
        $ProgressPreference = $oldPref
    }

    throw "下载更新包失败 ($finalUrl)：$($lastError.Exception.Message)"
}

function Resolve-OnlineTarget {
    param([string]$SelectedChannel, [string]$ExplicitTag, [object]$NetCtx)

    if (-not [string]::IsNullOrWhiteSpace($ExplicitTag)) {
        $tagName = if ($ExplicitTag.StartsWith('v')) { $ExplicitTag } else { "v$ExplicitTag" }
        return [PSCustomObject]@{
            Version     = $tagName
            Channel     = 'tag'
            DownloadUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/tags/$tagName.zip"
            ReleaseNote = ''
            PublishedAt = ''
        }
    }

    if ($SelectedChannel -eq 'main') {
        try {
            $commitInfo = Invoke-GitHubApi -Url "https://api.github.com/repos/$RepoOwner/$RepoName/commits/main" -NetCtx $NetCtx
            $shortSha = $commitInfo.sha.Substring(0, 7)
            $msgFirstLine = ($commitInfo.commit.message -split "`r?`n")[0]
            return [PSCustomObject]@{
                Version     = "main-$shortSha"
                Channel     = 'main'
                DownloadUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/heads/main.zip"
                ReleaseNote = $msgFirstLine
                PublishedAt = $commitInfo.commit.committer.date
            }
        } catch {
            Write-Warn "GitHub API 不可用（$($_.Exception.Message)），改用提交订阅源解析 main..."
            $sha = Resolve-MainCommitViaAtom -NetCtx $NetCtx
            $shortSha = $sha.Substring(0, 7)
            Write-Ok "已通过订阅源获取 main 最新提交：$shortSha"
            return [PSCustomObject]@{
                Version     = "main-$shortSha"
                Channel     = 'main'
                DownloadUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/heads/main.zip"
                ReleaseNote = ''
                PublishedAt = ''
            }
        }
    }

    # 默认 stable：先查 latest release，若无正式 Release 则回退查最新 Tag
    try {
        $rel = Invoke-GitHubApi -Url "https://api.github.com/repos/$RepoOwner/$RepoName/releases/latest" -NetCtx $NetCtx
        $tagName = $rel.tag_name
        return [PSCustomObject]@{
            Version     = $tagName
            Channel     = 'stable'
            DownloadUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/tags/$tagName.zip"
            ReleaseNote = $rel.name
            PublishedAt = $rel.published_at
        }
    } catch {
        $apiError = $_
        Write-Warn "GitHub API 不可用（$($apiError.Exception.Message)），改用 Release 订阅源解析最新版本..."
        try {
            $tagName = Resolve-LatestTagViaAtom -NetCtx $NetCtx
            Write-Ok "已通过订阅源获取最新版本：$tagName"
            return [PSCustomObject]@{
                Version     = $tagName
                Channel     = 'stable'
                DownloadUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/tags/$tagName.zip"
                ReleaseNote = ''
                PublishedAt = ''
            }
        } catch {
            Write-Warn "未获取到 Latest Release，回退查询最新 Git Tag..."
            try {
                $tags = Invoke-GitHubApi -Url "https://api.github.com/repos/$RepoOwner/$RepoName/tags?per_page=1" -NetCtx $NetCtx
            } catch {
                throw "无法获取最新版本信息：$($apiError.Exception.Message)。GitHub 匿名 API 可能已被限流，请稍后重试，或改用 [5] 离线压缩包更新。"
            }
            if ($null -eq $tags -or @($tags).Count -eq 0) {
                throw "仓库尚无可用 Release 或 Tag，请尝试 main 分支通道。"
            }
            $firstTag = @($tags)[0].name
            return [PSCustomObject]@{
                Version     = $firstTag
                Channel     = 'stable'
                DownloadUrl = "https://github.com/$RepoOwner/$RepoName/archive/refs/tags/$firstTag.zip"
                ReleaseNote = ''
                PublishedAt = ''
            }
        }
    }
}

# ============================================================
# 进程锁定检查（仅匹配当前安装目录内的进程）
# ============================================================
function Get-RunningAppProcesses {
    $watchNames = @('mpv.exe', 'mpv.com', 'mpv-cookie-bridge.exe', 'whisper-server.exe', 'yt-dlp.exe')
    $rootPrefix = $Root.TrimEnd('\') + '\'
    $found = New-Object System.Collections.Generic.List[object]

    try {
        $procs = Get-CimInstance -ClassName Win32_Process -ErrorAction Stop | Where-Object {
            $_.Name -and ($watchNames -contains $_.Name.ToLower()) -and $_.ExecutablePath
        }
        foreach ($p in $procs) {
            if ($p.ExecutablePath.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $found.Add([PSCustomObject]@{
                    Id   = $p.ProcessId
                    Name = $p.Name
                    Path = $p.ExecutablePath
                })
            }
        }
    } catch {
        # 回退到 Get-Process
        foreach ($n in @('mpv', 'mpv-cookie-bridge', 'whisper-server', 'yt-dlp')) {
            Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
                try {
                    if ($_.Path -and $_.Path.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $found.Add([PSCustomObject]@{ Id = $_.Id; Name = $_.ProcessName; Path = $_.Path })
                    }
                } catch {}
            }
        }
    }

    return $found
}

function Assert-NoLockedProcesses {
    if ($DryRun) { return }
    $running = Get-RunningAppProcesses
    if ($running.Count -eq 0) { return }

    Write-Warn "检测到当前目录下有正在运行的进程，可能锁定文件："
    foreach ($p in $running) {
        Write-Host ("      PID {0,-6} {1}" -f $p.Id, $p.Path) -ForegroundColor Yellow
    }

    if ($Yes) {
        if ($Force) {
            foreach ($p in $running) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
            Start-Sleep -Milliseconds 500
            return
        }
        throw "存在正在运行的 mpv/关联进程，请先关闭后重试，或使用 -Force 强制结束。"
    }

    $choice = Read-Host "请先关闭上述程序后按回车重试，或输入 K 自动关闭这些进程，输入 Q 取消"
    if ($choice -match '^(q|quit)$') {
        throw "用户取消更新。"
    }
    if ($choice -match '^(k|kill)$') {
        foreach ($p in $running) {
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        }
        Start-Sleep -Milliseconds 600
    }

    $still = Get-RunningAppProcesses
    if ($still.Count -gt 0) {
        throw "仍有进程未关闭，已中止更新以防止文件损坏。"
    }
}

# ============================================================
# 压缩包解压与结构自动识别
# ============================================================
function Expand-UpdateArchive {
    param([string]$ArchivePath, [string]$ExtractDir)
    if (-not (Test-Path -LiteralPath $ArchivePath)) {
        throw "找不到压缩包：$ArchivePath"
    }

    $ext = [System.IO.Path]::GetExtension($ArchivePath).ToLower()
    New-Item -ItemType Directory -Path $ExtractDir -Force | Out-Null

    if ($ext -eq '.zip') {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($ArchivePath, $ExtractDir)
    } elseif ($ext -in @('.7z', '.001')) {
        $sevenZip = Get-SevenZipPath
        if (-not $sevenZip) {
            throw "解压 .7z 需要 7z.exe，但未在根目录或 PATH 中找到 7-Zip。"
        }
        & $sevenZip x $ArchivePath "-o$ExtractDir" -y | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "7z 解压失败，退出码：$LASTEXITCODE"
        }
    } else {
        throw "不支持的压缩包格式：$ext（仅支持 .zip / .7z）"
    }

    # 规范化长路径（避免 Windows 8.3 短路径如 ADMINI~1 与 Get-ChildItem 长路径长度不一致导致 Substring 错位）
    $ExtractDir = (Get-Item -LiteralPath $ExtractDir).FullName
    $contentRoot = $ExtractDir
    $topItems = @(Get-ChildItem -LiteralPath $ExtractDir -Force)
    if ($topItems.Count -eq 1 -and $topItems[0].PSIsContainer) {
        $candidate = $topItems[0].FullName
        if ((Test-Path -LiteralPath (Join-Path $candidate 'portable_config')) -or
            (Test-Path -LiteralPath (Join-Path $candidate 'vs-plugins'))) {
            $contentRoot = (Get-Item -LiteralPath $candidate).FullName
        }
    }

    $hasMpvConf = Test-Path -LiteralPath (Join-Path (Join-Path $contentRoot 'portable_config') 'mpv.conf')
    $hasMpvExe  = Test-Path -LiteralPath (Join-Path $contentRoot 'mpv.exe')
    $hasCudaDlc = Test-Path -LiteralPath (Join-Path (Join-Path $contentRoot 'vs-plugins') 'vsmlrt-cuda')

    $pkgType = 'unknown'
    if ($hasMpvConf -and $hasMpvExe) {
        $pkgType = 'full'
    } elseif ($hasMpvConf) {
        $pkgType = 'source'
    } elseif ($hasCudaDlc) {
        $pkgType = 'cuda-dlc'
    }

    $pkgMeta = $null
    $pkgMetaPath = Join-Path (Join-Path $contentRoot 'installer') 'update-meta.json'
    if (Test-Path -LiteralPath $pkgMetaPath) {
        try { $pkgMeta = (Read-TextUtf8 $pkgMetaPath | ConvertFrom-Json) } catch {}
    }

    return [PSCustomObject]@{
        ContentRoot = $contentRoot
        PackageType = $pkgType
        Meta        = $pkgMeta
    }
}

# ============================================================
# 智能配置迁移与差异检测
# ============================================================
function Build-ConfigMigrationPlan {
    param([string]$NewContentRoot, [object]$PrevState)

    $newPortable = Join-Path $NewContentRoot 'portable_config'
    $userConfPath = Join-Path $PortableDir 'user.conf'
    $newUserExamplePath = Join-Path $newPortable 'user.conf.example'

    $userConfExists = Test-Path -LiteralPath $userConfPath
    $userMpvOpts    = Parse-MpvConfOptions $userConfPath
    $userScriptOpts = (Parse-ScriptOptsConf $userConfPath).Active

    $oldOfficialMpv    = @{}
    $oldOfficialScript = @{}
    $oldConfHashes     = @{}

    if ($null -ne $PrevState -and $null -ne $PrevState.configBaselines) {
        if ($null -ne $PrevState.configBaselines.mpvOptions) {
            foreach ($prop in $PrevState.configBaselines.mpvOptions.PSObject.Properties) {
                $oldOfficialMpv[$prop.Name] = [string]$prop.Value
            }
        }
        if ($null -ne $PrevState.configBaselines.scriptOpts) {
            foreach ($prop in $PrevState.configBaselines.scriptOpts.PSObject.Properties) {
                $oldOfficialScript[$prop.Name] = [string]$prop.Value
            }
        }
        if ($null -ne $PrevState.configBaselines.fileHashes) {
            foreach ($prop in $PrevState.configBaselines.fileHashes.PSObject.Properties) {
                $oldConfHashes[$prop.Name] = [string]$prop.Value
            }
        }
    }
    $hasBaseline = ($oldOfficialMpv.Count -gt 0 -or $oldOfficialScript.Count -gt 0)

    $migratedLines = New-Object System.Collections.Generic.List[string]
    $migratedNotes = New-Object System.Collections.Generic.List[string]

    # ---------- 1. 分析 script-opts.conf ----------
    $curScriptPath = Join-Path $PortableDir 'script-opts.conf'
    $newScriptPath = Join-Path $newPortable 'script-opts.conf'
    $curScriptParsed = Parse-ScriptOptsConf $curScriptPath
    $newScriptParsed = Parse-ScriptOptsConf $newScriptPath

    # 1a. 特别处理 proxy_router-proxy（支持改端口、留空/注释禁用、甚至从极旧版 mpv.conf 迁移）
    if (-not $userScriptOpts.Contains('proxy_router-proxy')) {
        $newDefaultProxy = if ($newScriptParsed.Active.Contains('proxy_router-proxy')) {
            $newScriptParsed.Active['proxy_router-proxy']
        } else { '' }

        $curHasActiveProxy    = $curScriptParsed.Active.Contains('proxy_router-proxy')
        $curCommentedProxy    = $curScriptParsed.CommentedKeys.Contains('proxy_router-proxy')

        if ($curHasActiveProxy) {
            $curProxyVal = $curScriptParsed.Active['proxy_router-proxy']
            $oldBaseProxy = if ($oldOfficialScript.ContainsKey('proxy_router-proxy')) { $oldOfficialScript['proxy_router-proxy'] } else { $newDefaultProxy }
            if ($curProxyVal -ne $newDefaultProxy -and ($curProxyVal -ne $oldBaseProxy -or -not $hasBaseline)) {
                $migratedLines.Add("script-opts-append = proxy_router-proxy=$curProxyVal")
                $label = if ([string]::IsNullOrWhiteSpace($curProxyVal)) { '已禁用代理（直连）' } else { $curProxyVal }
                $migratedNotes.Add("代理设置 proxy_router-proxy -> $label")
            }
        } elseif ($curCommentedProxy -and -not [string]::IsNullOrWhiteSpace($newDefaultProxy)) {
            # 老用户把 proxy_router-proxy 注释掉了，表示明确不要代理
            $migratedLines.Add('script-opts-append = proxy_router-proxy=')
            $migratedNotes.Add('代理设置 proxy_router-proxy -> 已禁用代理（原配置已注释该行）')
        } else {
            # 兼容非常旧的仅在 mpv.conf 写了 proxy=... 的版本
            $curMpvRaw = Parse-MpvConfOptions (Join-Path $PortableDir 'mpv.conf')
            if ($curMpvRaw.Contains('proxy') -and -not [string]::IsNullOrWhiteSpace($curMpvRaw['proxy'])) {
                $legacyProxy = $curMpvRaw['proxy'].Trim('"').Trim("'")
                if ($legacyProxy -ne $newDefaultProxy) {
                    $migratedLines.Add("script-opts-append = proxy_router-proxy=$legacyProxy")
                    $migratedNotes.Add("旧版 mpv.conf 代理 -> proxy_router-proxy=$legacyProxy")
                }
            }
        }
    }

    # 1b. 处理其他 script-opts-append 个人修改
    foreach ($k in $curScriptParsed.Active.Keys) {
        if ($k -eq 'proxy_router-proxy') { continue }
        if ($userScriptOpts.Contains($k)) { continue }
        if (-not $hasBaseline -and ($InternalScriptOptKeys -contains $k)) { continue }

        $curVal = $curScriptParsed.Active[$k]
        $newVal = if ($newScriptParsed.Active.Contains($k)) { $newScriptParsed.Active[$k] } else { $null }

        if ($hasBaseline) {
            $baseVal = if ($oldOfficialScript.ContainsKey($k)) { $oldOfficialScript[$k] } else { $null }
            # 只有用户确实改偏离了旧官方基线，且与新官方值不同才迁移
            if ($curVal -ne $baseVal -and $curVal -ne $newVal) {
                $migratedLines.Add("script-opts-append = $k=$curVal")
                $migratedNotes.Add("脚本选项 $k=$curVal")
            }
        } else {
            if ($curVal -ne $newVal) {
                $migratedLines.Add("script-opts-append = $k=$curVal")
                $migratedNotes.Add("脚本选项 $k=$curVal")
            }
        }
    }

    # ---------- 2. 分析 mpv.conf ----------
    $curMpvPath = Join-Path $PortableDir 'mpv.conf'
    $newMpvPath = Join-Path $newPortable 'mpv.conf'
    $curMpvOpts = Parse-MpvConfOptions $curMpvPath
    $newMpvOpts = Parse-MpvConfOptions $newMpvPath

    foreach ($k in $curMpvOpts.Keys) {
        if ($k -eq 'proxy') { continue }
        if ($userMpvOpts.Contains($k)) { continue }

        $curVal = $curMpvOpts[$k]
        $newVal = if ($newMpvOpts.Contains($k)) { $newMpvOpts[$k] } else { $null }

        if ($hasBaseline) {
            $baseVal = if ($oldOfficialMpv.ContainsKey($k)) { $oldOfficialMpv[$k] } else { $null }
            if ($curVal -ne $baseVal -and $curVal -ne $newVal) {
                $migratedLines.Add("$k = $curVal")
                $migratedNotes.Add("主配置 $k = $curVal")
            }
        } else {
            if (($PersonalMpvOptionWhitelist -contains $k) -and ($curVal -ne $newVal)) {
                $migratedLines.Add("$k = $curVal")
                $migratedNotes.Add("主配置 $k = $curVal")
            }
        }
    }

    # ---------- 3. 检测 input_uosc.conf / menu.conf / profiles.conf 是否有本地修改 ----------
    $modifiedOtherConfs = New-Object System.Collections.Generic.List[object]
    foreach ($confName in @('input_uosc.conf', 'menu.conf', 'profiles.conf')) {
        $rel = "portable_config\$confName"
        $curFile = Join-Path $PortableDir $confName
        $newFile = Join-Path $newPortable $confName
        if (-not (Test-Path -LiteralPath $curFile) -or -not (Test-Path -LiteralPath $newFile)) { continue }

        $curHash = Get-FileSha256 $curFile
        $newHash = Get-FileSha256 $newFile
        if ($curHash -eq $newHash) { continue }

        $hasBaseHash = $oldConfHashes.ContainsKey($rel)
        if ($hasBaseHash -and ($curHash -eq $oldConfHashes[$rel])) {
            # 用户未改动过此文件，属于官方正常升级
            continue
        }

        $curLines = Get-NormalizedEffectiveLines $curFile
        $newLines = Get-NormalizedEffectiveLines $newFile
        $newLineSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::Ordinal)
        foreach ($nl in $newLines) { [void]$newLineSet.Add($nl) }

        $customOnly = New-Object System.Collections.Generic.List[string]
        foreach ($cl in $curLines) {
            if (-not $newLineSet.Contains($cl)) {
                $customOnly.Add($cl)
            }
        }

        if ($hasBaseHash -or $customOnly.Count -gt 0) {
            $reason = if ($hasBaseHash) { '检测到本地自定义修改' } else { '首次升级检测到与新版存在配置差异' }
            $preview = @($customOnly | Select-Object -First 6)
            $modifiedOtherConfs.Add([PSCustomObject]@{
                RelPath          = $rel
                Reason           = $reason
                DiffCount        = $customOnly.Count
                DiffPreviewLines = $preview
            })
        }
    }

    return [PSCustomObject]@{
        UserConfPath        = $userConfPath
        UserConfExists      = $userConfExists
        UserExampleSource   = $newUserExamplePath
        MigratedLines       = $migratedLines
        MigratedNotes       = $migratedNotes
        ModifiedOtherConfs  = $modifiedOtherConfs
        NewOfficialMpvOpts  = $newMpvOpts
        NewOfficialScript   = $newScriptParsed.Active
    }
}

# ============================================================
# 执行受控部署、备份与废弃文件清理
# ============================================================
function Invoke-ApplyUpdate {
    param(
        [object]$PackageInfo,
        [string]$TargetVersion,
        [string]$SourceLabel
    )

    $contentRoot = $PackageInfo.ContentRoot
    $pkgType     = $PackageInfo.PackageType
    $remoteMeta  = $PackageInfo.Meta
    $localMeta   = Get-LocalMeta
    $prevState   = Get-LocalState

    if ($pkgType -eq 'cuda-dlc') {
        Write-Warn "检测到该压缩包是可选 N 卡 CUDA/TensorRT 扩展包（DLC-vsNV），并非主程序更新包。"
        if ($DryRun) {
            Write-Info "[DryRun] 若确认，可仅将 vs-plugins\ 内的 CUDA 文件叠加解压到根目录，不会触碰任何配置。"
            return
        }
        if (-not (Confirm-Action "是否将该 CUDA 扩展包直接叠加复制到当前根目录？" $true)) {
            Write-Info "已取消。"
            return
        }
        $dlcFiles = @(Get-ChildItem -LiteralPath $contentRoot -Recurse -File -Force)
        foreach ($f in $dlcFiles) {
            $rel = Get-RelativePathStrict -BaseDir $contentRoot -ChildPath $f.FullName
            if (Test-IsProtectedPath $rel -and -not ($rel -match '^vs-plugins\\')) { continue }
            $dest = Join-Path $Root $rel
            Copy-FileWithDirs -SourcePath $f.FullName -DestPath $dest
        }
        Write-Ok "已叠加安装 CUDA 扩展包（共 $($dlcFiles.Count) 个文件）。"
        return
    }

    if ($pkgType -eq 'unknown') {
        throw "无法识别的压缩包结构：未找到 portable_config\mpv.conf。请确认选择了正确的 mpv-rukalazy 压缩包。"
    }

    $modeDesc = if ($pkgType -eq 'full') { '完整包原地升级（含底层二进制 + 脚本/配置）' } else { '轻量功能层更新（脚本/配置/着色器/工具/文档）' }
    Write-Step "分析更新内容：$TargetVersion [$modeDesc]"

    # 扫描待部署文件列表
    $isGitRepo = Test-Path -LiteralPath (Join-Path $Root '.git')
    $allIncoming = @(Get-ChildItem -LiteralPath $contentRoot -Recurse -File -Force)
    $deployItems = New-Object System.Collections.Generic.List[object]
    $newManagedFiles = New-Object System.Collections.Generic.List[string]
    $skippedProtected = 0

    foreach ($file in $allIncoming) {
        $rel = Get-RelativePathStrict -BaseDir $contentRoot -ChildPath $file.FullName
        if ([string]::IsNullOrWhiteSpace($rel)) { continue }

        if (Test-IsProtectedPath $rel) {
            $skippedProtected++
            continue
        }
        if ($pkgType -eq 'source' -and -not $isGitRepo -and (Test-AnyRegex -Value $rel -Patterns $SourceOnlySkipRegex)) {
            continue
        }

        $destPath = Join-Path $Root $rel
        $existed  = Test-Path -LiteralPath $destPath
        $changed  = $true
        if ($existed) {
            $srcHash = Get-FileSha256 $file.FullName
            $dstHash = Get-FileSha256 $destPath
            $changed = ($srcHash -ne $dstHash)
        }

        $deployItems.Add([PSCustomObject]@{
            RelPath  = $rel
            SrcPath  = $file.FullName
            DestPath = $destPath
            Existed  = $existed
            Changed  = $changed
        })

        # 仅将功能层/官方托管路径纳入 managedFiles（整包升级时不把底层大二进制误删于下次轻量更新）
        if ($pkgType -eq 'source' -or ($rel -match '^(portable_config|installer|docs)\\' -or $rel -in @('README.MD', 'LICENSE.MD', 'umpv.conf'))) {
            $newManagedFiles.Add($rel)
        }
    }

    # 计算配置迁移方案
    $migPlan = Build-ConfigMigrationPlan -NewContentRoot $contentRoot -PrevState $prevState

    # 计算废弃文件清理列表
    $newManagedSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $newManagedFiles) { [void]$newManagedSet.Add($m) }

    $obsoleteCandidates = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $prevState -and $null -ne $prevState.managedFiles) {
        foreach ($oldRel in @($prevState.managedFiles)) {
            $norm = Normalize-RelPath ([string]$oldRel)
            if (-not [string]::IsNullOrWhiteSpace($norm) -and -not $newManagedSet.Contains($norm)) {
                [void]$obsoleteCandidates.Add($norm)
            }
        }
    }
    $effectiveMetaForObsolete = if ($null -ne $remoteMeta) { $remoteMeta } else { $localMeta }
    if ($null -ne $effectiveMetaForObsolete -and $null -ne $effectiveMetaForObsolete.legacyObsoleteFiles) {
        foreach ($leg in @($effectiveMetaForObsolete.legacyObsoleteFiles)) {
            $norm = Normalize-RelPath ([string]$leg)
            if (-not [string]::IsNullOrWhiteSpace($norm) -and -not $newManagedSet.Contains($norm)) {
                [void]$obsoleteCandidates.Add($norm)
            }
        }
    }

    $filesToRemove = New-Object System.Collections.Generic.List[string]
    foreach ($obs in $obsoleteCandidates) {
        if (Test-IsProtectedPath $obs) { continue }
        $fullObs = Join-Path $Root $obs
        if (Test-Path -LiteralPath $fullObs -PathType Leaf) {
            $filesToRemove.Add($obs)
        }
    }

    $toAddCount    = @($deployItems | Where-Object { -not $_.Existed }).Count
    $toUpdateCount = @($deployItems | Where-Object { $_.Existed -and $_.Changed }).Count
    $unchangedCount = @($deployItems | Where-Object { $_.Existed -and -not $_.Changed }).Count

    Write-Host ""
    Write-Host "  更新预览：" -ForegroundColor White
    Write-Host ("    来源：{0}" -f $SourceLabel)
    Write-Host ("    模式：{0}" -f $modeDesc)
    Write-Host ("    新增文件：{0} 个 | 更新文件：{1} 个 | 无变化：{2} 个 | 清理废弃：{3} 个" -f $toAddCount, $toUpdateCount, $unchangedCount, $filesToRemove.Count)
    Write-Host ("    已保护个人数据与扩展组件（跳过 {0} 个受保护路径匹配）" -f $skippedProtected) -ForegroundColor DarkGray

    if ($migPlan.MigratedNotes.Count -gt 0) {
        Write-Host "    将自动迁移到 portable_config\user.conf 的个人设置：" -ForegroundColor Green
        foreach ($n in $migPlan.MigratedNotes) {
            Write-Host "      + $n" -ForegroundColor Green
        }
    }
    if ($filesToRemove.Count -gt 0) {
        Write-Host "    将先备份再清理的官方废弃文件：" -ForegroundColor Yellow
        foreach ($r in $filesToRemove) {
            Write-Host "      - $r" -ForegroundColor Yellow
        }
    }
    if ($migPlan.ModifiedOtherConfs.Count -gt 0) {
        Write-Host "    检测到以下共享配置存在差异（更新前自动备份，更新后可按需合回）：" -ForegroundColor Yellow
        foreach ($mc in $migPlan.ModifiedOtherConfs) {
            Write-Host ("      ! {0}（{1}）" -f $mc.RelPath, $mc.Reason) -ForegroundColor Yellow
        }
    }

    if ($DryRun) {
        Write-Host "`n[DryRun] 演练完成，未修改当前目录任何文件。" -ForegroundColor Yellow
        return
    }

    if ($toAddCount -eq 0 -and $toUpdateCount -eq 0 -and $filesToRemove.Count -eq 0 -and $migPlan.MigratedLines.Count -eq 0 -and $migPlan.UserConfExists -and -not $Force) {
        Write-Ok "当前已是最新内容，无需写入任何变更。"
        return
    }

    if (-not (Confirm-Action "`n确认执行本次更新？（将先自动备份以便一键回滚）" $true)) {
        Write-Info "用户已取消更新。"
        return
    }

    Assert-NoLockedProcesses

    # ---------- 准备备份快照与回滚清单 ----------
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupDir = Join-Path $BackupRootDir "update-$stamp"
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

    $overwrittenFiles = New-Object System.Collections.Generic.List[string]
    $addedFiles       = New-Object System.Collections.Generic.List[string]
    $removedFiles     = New-Object System.Collections.Generic.List[string]

    Write-Step "备份旧文件并应用更新..."

    # 备份当前 update_state.json（如果存在）以便回滚
    $prevStateBackupRel = ''
    if (Test-Path -LiteralPath $StateFilePath) {
        $prevStateBackupRel = '__meta\update_state.json'
        Copy-FileWithDirs -SourcePath $StateFilePath -DestPath (Join-Path $backupDir $prevStateBackupRel)
    }

    # 备份 user.conf（如果存在），因为迁移步骤可能向其追加配置
    $userConfRel = 'portable_config\user.conf'
    $userConfWillTouch = (-not $migPlan.UserConfExists) -or ($migPlan.MigratedLines.Count -gt 0)
    if ($userConfWillTouch) {
        if ($migPlan.UserConfExists) {
            Copy-FileWithDirs -SourcePath $migPlan.UserConfPath -DestPath (Join-Path $backupDir $userConfRel)
            $overwrittenFiles.Add($userConfRel)
        } else {
            $addedFiles.Add($userConfRel)
        }
    }

    # 写入/更新文件
    foreach ($item in $deployItems) {
        if (-not $item.Existed) {
            Copy-FileWithDirs -SourcePath $item.SrcPath -DestPath $item.DestPath
            $addedFiles.Add($item.RelPath)
        } elseif ($item.Changed) {
            Copy-FileWithDirs -SourcePath $item.DestPath -DestPath (Join-Path $backupDir $item.RelPath)
            Copy-FileWithDirs -SourcePath $item.SrcPath -DestPath $item.DestPath
            $overwrittenFiles.Add($item.RelPath)
        }
    }

    # 初始化或迁移 user.conf
    if ($userConfWillTouch) {
        if (-not $migPlan.UserConfExists) {
            if (Test-Path -LiteralPath $migPlan.UserExampleSource) {
                $initialContent = Read-TextUtf8 $migPlan.UserExampleSource
            } else {
                $initialContent = "### mpv-rukalazy 个人覆盖配置（更新脚本不会覆盖）`r`n"
            }
            Write-TextUtf8NoBom -FilePath $migPlan.UserConfPath -Content $initialContent
        }

        if ($migPlan.MigratedLines.Count -gt 0) {
            $existingText = Read-TextUtf8 $migPlan.UserConfPath
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.Append($existingText.TrimEnd())
            [void]$sb.Append("`r`n`r`n# === [更新脚本自动迁移 $stamp] ===`r`n")
            foreach ($line in $migPlan.MigratedLines) {
                [void]$sb.AppendLine($line)
            }
            Write-TextUtf8NoBom -FilePath $migPlan.UserConfPath -Content $sb.ToString()
        }
    }

    # 备份并清理官方废弃文件
    foreach ($obsRel in $filesToRemove) {
        $obsFull = Join-Path $Root $obsRel
        if (Test-Path -LiteralPath $obsFull -PathType Leaf) {
            Copy-FileWithDirs -SourcePath $obsFull -DestPath (Join-Path $backupDir $obsRel)
            Remove-Item -LiteralPath $obsFull -Force
            $removedFiles.Add($obsRel)

            # 如果父目录因此为空且非顶层/受保护目录，顺手清理空目录
            $parentDir = Split-Path -Parent $obsFull
            while ($parentDir -and ($parentDir.Length -gt $Root.Length)) {
                $pRel = Normalize-RelPath ($parentDir.Substring($Root.Length))
                if (Test-IsProtectedPath $pRel) { break }
                if ($pRel -in @('portable_config', 'portable_config\scripts', 'portable_config\tools', 'installer', 'docs')) { break }
                $remain = @(Get-ChildItem -LiteralPath $parentDir -Force -ErrorAction SilentlyContinue)
                if ($remain.Count -eq 0) {
                    Remove-Item -LiteralPath $parentDir -Force -ErrorAction SilentlyContinue
                    $parentDir = Split-Path -Parent $parentDir
                } else {
                    break
                }
            }
        }
    }

    # 写入回滚清单
    $prevVersion = if ($null -ne $prevState -and $prevState.installedVersion) {
        [string]$prevState.installedVersion
    } elseif ($null -ne $localMeta -and $localMeta.version) {
        [string]$localMeta.version
    } else { 'unknown' }

    $rollbackManifest = [ordered]@{
        schemaVersion      = 1
        createdAt          = (Get-Date).ToString('o')
        fromVersion        = $prevVersion
        toVersion          = $TargetVersion
        mode               = $pkgType
        source             = $SourceLabel
        previousStateFile  = $prevStateBackupRel
        overwrittenFiles   = @($overwrittenFiles)
        addedFiles         = @($addedFiles)
        removedFiles       = @($removedFiles)
    }
    Write-TextUtf8NoBom -FilePath (Join-Path $backupDir 'rollback-manifest.json') -Content ($rollbackManifest | ConvertTo-Json -Depth 10)

    # 计算新的 runtimeEpoch（仅在完整包升级时推进本机 runtimeEpoch；首次无记录时按当前 meta 初始化）
    $localRuntimeEpoch = 1
    if ($null -ne $prevState -and $null -ne $prevState.runtimeEpoch) {
        $localRuntimeEpoch = [int]$prevState.runtimeEpoch
    } elseif ($null -ne $localMeta -and $null -ne $localMeta.runtimeEpoch) {
        $localRuntimeEpoch = [int]$localMeta.runtimeEpoch
    }

    $remoteRuntimeEpoch = if ($null -ne $remoteMeta -and $null -ne $remoteMeta.runtimeEpoch) {
        [int]$remoteMeta.runtimeEpoch
    } else { $localRuntimeEpoch }

    $recordedRuntimeEpoch = if ($pkgType -eq 'full') { $remoteRuntimeEpoch } else { $localRuntimeEpoch }

    # 保存新官方配置基线供下次三向比对
    $newConfHashes = [ordered]@{}
    foreach ($cf in @('mpv.conf', 'script-opts.conf', 'input_uosc.conf', 'menu.conf', 'profiles.conf')) {
        $cRel = "portable_config\$cf"
        $cPath = Join-Path $PortableDir $cf
        if (Test-Path -LiteralPath $cPath) {
            $newConfHashes[$cRel] = Get-FileSha256 $cPath
        }
    }

    $newState = [ordered]@{
        schemaVersion    = 1
        installedVersion = $TargetVersion
        runtimeEpoch     = $recordedRuntimeEpoch
        lastMode         = $pkgType
        updatedAt        = (Get-Date).ToString('o')
        lastBackup       = (Split-Path -Leaf $backupDir)
        managedFiles     = @($newManagedFiles)
        configBaselines  = [ordered]@{
            mpvOptions = $migPlan.NewOfficialMpvOpts
            scriptOpts = $migPlan.NewOfficialScript
            fileHashes = $newConfHashes
        }
    }
    Write-TextUtf8NoBom -FilePath $StateFilePath -Content ($newState | ConvertTo-Json -Depth 10)

    # ---------- 更新总结报告 ----------
    Write-Host ""
    Write-Ok "更新完成！版本：$prevVersion -> $TargetVersion"
    Write-Info ("变更统计：新增 {0} 个，更新 {1} 个，清理废弃 {2} 个" -f $addedFiles.Count, $overwrittenFiles.Count, $removedFiles.Count)
    Write-Info ("本次备份与回滚快照：{0}" -f $backupDir)

    if ($migPlan.MigratedNotes.Count -gt 0) {
        Write-Host "`n  已自动迁移并保留以下个人设置（位于 portable_config\user.conf）：" -ForegroundColor Green
        foreach ($n in $migPlan.MigratedNotes) {
            Write-Host "    * $n" -ForegroundColor Green
        }
    }

    if ($migPlan.ModifiedOtherConfs.Count -gt 0) {
        Write-Host "`n  [提示] 以下共享配置在更新前存在本地差异，已升级为新版以确保新功能可用：" -ForegroundColor Yellow
        foreach ($mc in $migPlan.ModifiedOtherConfs) {
            Write-Host ("    - {0}（旧版备份：{1}）" -f $mc.RelPath, (Join-Path $backupDir $mc.RelPath)) -ForegroundColor Yellow
            foreach ($dl in $mc.DiffPreviewLines) {
                Write-Host "        旧版独有: $dl" -ForegroundColor DarkYellow
            }
            if ($mc.DiffCount -gt $mc.DiffPreviewLines.Count) {
                Write-Host ("        ... 另有 {0} 行差异，可打开备份文件对比合回" -f ($mc.DiffCount - $mc.DiffPreviewLines.Count)) -ForegroundColor DarkYellow
            }
        }
    }

    if ($pkgType -eq 'source' -and $remoteRuntimeEpoch -gt $localRuntimeEpoch) {
        $note = if ($null -ne $remoteMeta -and $remoteMeta.runtimeNote) { $remoteMeta.runtimeNote } else { '底层运行件已升级' }
        Write-Host ""
        Write-Host "  ================================================================" -ForegroundColor Magenta
        Write-Host "  [重要提醒] 新版本包含底层运行件升级（Runtime Epoch: $localRuntimeEpoch -> $remoteRuntimeEpoch）" -ForegroundColor Magenta
        Write-Host "  变更说明：$note" -ForegroundColor Magenta
        Write-Host "  脚本与配置已更新完毕；建议前往 Releases 下载新版完整 .7z 压缩包，" -ForegroundColor Magenta
        Write-Host "  直接拖到 installer\update.bat 图标上即可原地完成底层升级（个人配置同样保留）。" -ForegroundColor Magenta
        Write-Host "  ================================================================" -ForegroundColor Magenta
    }
}

# ============================================================
# 一键回滚
# ============================================================
function Invoke-Rollback {
    param([string]$RequestedBackupName)

    if (-not (Test-Path -LiteralPath $BackupRootDir)) {
        throw "未找到 _backup 目录，没有可回滚的更新快照。"
    }

    $snapshots = @(
        Get-ChildItem -LiteralPath $BackupRootDir -Directory -Filter 'update-*' |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'rollback-manifest.json') } |
            Sort-Object Name -Descending
    )

    if ($snapshots.Count -eq 0) {
        throw "未找到包含 rollback-manifest.json 的更新快照。"
    }

    $chosen = $null
    if (-not [string]::IsNullOrWhiteSpace($RequestedBackupName)) {
        $chosen = $snapshots | Where-Object { $_.Name -eq $RequestedBackupName } | Select-Object -First 1
        if ($null -eq $chosen) {
            throw "未找到指定的备份快照：$RequestedBackupName"
        }
    } elseif ($Yes) {
        $chosen = $snapshots[0]
    } else {
        Write-Step "可用的历史更新快照（按时间倒序）："
        for ($i = 0; $i -lt $snapshots.Count; $i++) {
            $mf = Read-TextUtf8 (Join-Path $snapshots[$i].FullName 'rollback-manifest.json') | ConvertFrom-Json
            Write-Host ("  [{0}] {1}  ({2} -> {3}, 模式: {4})" -f ($i + 1), $snapshots[$i].Name, $mf.fromVersion, $mf.toVersion, $mf.mode)
        }
        $sel = Read-Host "`n请输入要回滚的编号（默认 1，输入 0 取消）"
        if ([string]::IsNullOrWhiteSpace($sel)) { $sel = '1' }
        if ($sel -eq '0') { Write-Info "已取消回滚。"; return }
        $idx = 0
        if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $snapshots.Count) {
            throw "无效的编号：$sel"
        }
        $chosen = $snapshots[$idx - 1]
    }

    $manifestPath = Join-Path $chosen.FullName 'rollback-manifest.json'
    $manifest = Read-TextUtf8 $manifestPath | ConvertFrom-Json

    Write-Host ""
    Write-Host ("  将回滚快照：{0}" -f $chosen.Name) -ForegroundColor Cyan
    Write-Host ("  版本变化：{0} -> 还原至 {1}" -f $manifest.toVersion, $manifest.fromVersion)
    Write-Host ("  将恢复覆写文件 {0} 个、恢复已删文件 {1} 个、移除本次新增文件 {2} 个" -f @($manifest.overwrittenFiles).Count, @($manifest.removedFiles).Count, @($manifest.addedFiles).Count)

    if ($DryRun) {
        Write-Host "`n[DryRun] 回滚演练完成，未修改任何文件。" -ForegroundColor Yellow
        return
    }

    if (-not (Confirm-Action "`n确认执行一键回滚？" $true)) {
        Write-Info "已取消回滚。"
        return
    }

    Assert-NoLockedProcesses

    # 1. 移除本次更新新增的文件（并顺手清理由此变空的非核心子目录）
    foreach ($addedRel in @($manifest.addedFiles)) {
        $rel = Normalize-RelPath ([string]$addedRel)
        if ([string]::IsNullOrWhiteSpace($rel)) { continue }
        $full = Join-Path $Root $rel
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            Remove-Item -LiteralPath $full -Force
            $parentDir = Split-Path -Parent $full
            while ($parentDir -and ($parentDir.Length -gt $Root.Length)) {
                $pRel = Normalize-RelPath ($parentDir.Substring($Root.Length))
                if (Test-IsProtectedPath $pRel) { break }
                if ($pRel -in @('portable_config', 'portable_config\scripts', 'portable_config\tools', 'installer', 'docs')) { break }
                $remain = @(Get-ChildItem -LiteralPath $parentDir -Force -ErrorAction SilentlyContinue)
                if ($remain.Count -eq 0) {
                    Remove-Item -LiteralPath $parentDir -Force -ErrorAction SilentlyContinue
                    $parentDir = Split-Path -Parent $parentDir
                } else {
                    break
                }
            }
        }
    }

    # 2. 还原被覆写和被清理的文件
    $restoreList = New-Object System.Collections.Generic.List[string]
    foreach ($f in @($manifest.overwrittenFiles)) { $restoreList.Add((Normalize-RelPath ([string]$f))) }
    foreach ($f in @($manifest.removedFiles))     { $restoreList.Add((Normalize-RelPath ([string]$f))) }

    foreach ($rel in $restoreList) {
        if ([string]::IsNullOrWhiteSpace($rel)) { continue }
        $src = Join-Path $chosen.FullName $rel
        $dst = Join-Path $Root $rel
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            Copy-FileWithDirs -SourcePath $src -DestPath $dst
        }
    }

    # 3. 还原或清除 update_state.json
    if (-not [string]::IsNullOrWhiteSpace($manifest.previousStateFile)) {
        $prevStateSrc = Join-Path $chosen.FullName (Normalize-RelPath $manifest.previousStateFile)
        if (Test-Path -LiteralPath $prevStateSrc -PathType Leaf) {
            Copy-FileWithDirs -SourcePath $prevStateSrc -DestPath $StateFilePath
        }
    } else {
        if (Test-Path -LiteralPath $StateFilePath) {
            Remove-Item -LiteralPath $StateFilePath -Force
        }
    }

    Write-Ok "回滚完成！已恢复至 $($manifest.fromVersion)。"
}

# ============================================================
# 更新 yt-dlp.exe
# ============================================================
function Invoke-UpdateYtDlp {
    param([object]$NetCtx)
    $ytdlpPath = Join-Path $Root 'yt-dlp.exe'
    if (-not (Test-Path -LiteralPath $ytdlpPath)) {
        Write-Warn "未在根目录找到 yt-dlp.exe，跳过解析器更新。"
        return
    }

    Write-Step "更新视频解析器 yt-dlp.exe..."
    if ($DryRun) {
        Write-Info "[DryRun] 将执行：$ytdlpPath -U"
        return
    }

    $argsList = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($NetCtx.ProxyUrl)) {
        $argsList.Add('--proxy')
        $argsList.Add($NetCtx.ProxyUrl)
        Write-Info "使用代理：$($NetCtx.ProxyUrl)"
    }
    $argsList.Add('-U')

    & $ytdlpPath @argsList
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "yt-dlp 检查/更新完成。"
    } else {
        Write-Warn "yt-dlp 更新返回退出码 $LASTEXITCODE（可能是网络不通，不影响 mpv 使用）。"
    }

    Update-VendoredYtDlp -NetCtx $NetCtx
}

# ============================================================
# 同步更新 Cookie 桥内置的 Python 版 yt-dlp
# ============================================================
function Update-VendoredYtDlp {
    param([object]$NetCtx)

    # mpv 播放 YouTube 时 ytdl_path 指向 Cookie 桥，桥再调用内置 Python 与 vendor/yt_dlp。
    # 只更新根目录 yt-dlp.exe 不会改变实际解析行为，因此这里把 vendor 一起刷新。
    $python = Join-Path $Root 'python.exe'
    $vendor = Join-Path $Root 'portable_config\tools\chrome_cookie_bridge\vendor'
    $versionFile = Join-Path $vendor 'yt_dlp\version.py'
    if (-not (Test-Path -LiteralPath $python) -or -not (Test-Path -LiteralPath $versionFile)) {
        Write-Warn "未找到内置 Python 或 vendor/yt_dlp，跳过 Python 版解析器更新。"
        return
    }

    if ($DryRun) {
        Write-Info "[DryRun] 将同步升级 vendor\yt_dlp（Python 版 yt-dlp）"
        return
    }

    $current = ''
    $rawVersion = Get-Content -LiteralPath $versionFile -Raw -ErrorAction SilentlyContinue
    if (-not [string]::IsNullOrWhiteSpace($rawVersion) -and $rawVersion -match "__version__\s*=\s*'([^']+)'") {
        $current = $Matches[1]
    }

    $tempDir = Join-Path $env:TEMP ('mpv_rukalazy_ytdlp_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        $pipArgs = @('-m', 'pip', 'download', 'yt-dlp', '--no-deps', '--no-cache-dir', '-d', $tempDir)
        if (-not [string]::IsNullOrWhiteSpace($NetCtx.ProxyUrl)) {
            $pipArgs += @('--proxy', $NetCtx.ProxyUrl)
            Write-Info "使用代理下载 Python 版解析器：$($NetCtx.ProxyUrl)"
        }
        & $python @pipArgs | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warn "Python 版解析器下载失败（可能是网络不通），保持现有版本。"
            return
        }

        $wheel = Get-ChildItem -LiteralPath $tempDir -Filter 'yt_dlp-*.whl' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -First 1
        if ($null -eq $wheel) {
            Write-Warn "未下载到 yt-dlp wheel，保持现有版本。"
            return
        }

        $unpackDir = Join-Path $tempDir 'unpacked'
        Copy-Item -LiteralPath $wheel.FullName -Destination (Join-Path $tempDir 'package.zip') -Force
        Expand-Archive -Path (Join-Path $tempDir 'package.zip') -DestinationPath $unpackDir -Force

        $incoming = ''
        $rawIncoming = Get-Content -LiteralPath (Join-Path $unpackDir 'yt_dlp\version.py') -Raw -ErrorAction SilentlyContinue
        if (-not [string]::IsNullOrWhiteSpace($rawIncoming) -and $rawIncoming -match "__version__\s*=\s*'([^']+)'") {
            $incoming = $Matches[1]
        }
        if ([string]::IsNullOrWhiteSpace($incoming)) {
            Write-Warn "无法识别新的 yt-dlp 版本，保持现有版本。"
            return
        }
        if (-not [string]::IsNullOrWhiteSpace($current) -and $current -eq $incoming) {
            Write-Ok "Python 版 yt-dlp 已是最新（$current）。"
            return
        }

        Get-ChildItem -LiteralPath $vendor -Directory -Filter 'yt_dlp' -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
        Get-ChildItem -LiteralPath $vendor -Directory -Filter 'yt_dlp-*.dist-info' -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
        Copy-Item -LiteralPath (Join-Path $unpackDir 'yt_dlp') -Destination $vendor -Recurse -Force
        Get-ChildItem -LiteralPath $unpackDir -Directory -Filter 'yt_dlp-*.dist-info' -ErrorAction SilentlyContinue |
            ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $vendor -Recurse -Force }
        Write-Ok "Python 版 yt-dlp 已从 $current 升级到 $incoming。"
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================
# 在线/离线更新调度
# ============================================================
function Start-ArchiveUpdate {
    param([string]$ArchivePath)
    $resolvedArchive = (Resolve-Path -LiteralPath $ArchivePath).Path
    $tempDir = Join-Path $env:TEMP ("mpv_rukalazy_upd_" + [guid]::NewGuid().ToString('N'))
    try {
        Write-Step "解压本地更新包：$resolvedArchive"
        $pkgInfo = Expand-UpdateArchive -ArchivePath $resolvedArchive -ExtractDir $tempDir
        $targetVer = if ($null -ne $pkgInfo.Meta -and $pkgInfo.Meta.version) {
            "v" + ($pkgInfo.Meta.version.TrimStart('v'))
        } else {
            [System.IO.Path]::GetFileNameWithoutExtension($resolvedArchive)
        }
        Invoke-ApplyUpdate -PackageInfo $pkgInfo -TargetVersion $targetVer -SourceLabel "本地压缩包 ($resolvedArchive)"
    } finally {
        if (Test-Path -LiteralPath $tempDir) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Start-OnlineUpdate {
    param([string]$SelectedChannel, [string]$ExplicitTag, [object]$NetCtx)

    Write-Step "检查 GitHub 最新版本（通道：$SelectedChannel，网络：$($NetCtx.Source)）..."
    try {
        $target = Resolve-OnlineTarget -SelectedChannel $SelectedChannel -ExplicitTag $ExplicitTag -NetCtx $NetCtx
    } catch {
        Write-Err $_.Exception.Message
        Write-Host ""
        Write-Host "  排查与离线兜底方案：" -ForegroundColor Yellow
        Write-Host "    1. 若当前在国内网络，请开启 Clash/代理软件后重试（脚本会自动探活系统代理与 proxy_router-proxy）；" -ForegroundColor Yellow
        Write-Host "    2. 或手动传参指定代理：.\installer\update.ps1 -Proxy http://127.0.0.1:7897" -ForegroundColor Yellow
        Write-Host "    3. 或在浏览器手动下载仓库 ZIP / Release .7z 后，直接拖到 installer\update.bat 图标上离线更新！" -ForegroundColor Yellow
        throw
    }

    Write-Info ("目标版本：{0}" -f $target.Version)
    if (-not [string]::IsNullOrWhiteSpace($target.ReleaseNote)) {
        Write-Info ("版本说明：{0}" -f $target.ReleaseNote)
    }

    $prevState = Get-LocalState
    if (-not $Force -and $null -ne $prevState -and $prevState.installedVersion -eq $target.Version) {
        Write-Ok "当前已安装 $($target.Version)，无需重复下载（加 -Force 可强制重装覆盖）。"
        return
    }

    $tempDir = Join-Path $env:TEMP ("mpv_rukalazy_upd_" + [guid]::NewGuid().ToString('N'))
    $zipFile = Join-Path $tempDir 'package.zip'
    $extractDir = Join-Path $tempDir 'extracted'
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    try {
        Write-Step "下载更新包：$($target.DownloadUrl)"
        Invoke-FileDownload -Url $target.DownloadUrl -OutFile $zipFile -NetCtx $NetCtx
        $sizeMB = (Get-Item -LiteralPath $zipFile).Length / 1MB
        Write-Ok ("下载完成（{0:N2} MB）" -f $sizeMB)

        $pkgInfo = Expand-UpdateArchive -ArchivePath $zipFile -ExtractDir $extractDir
        Invoke-ApplyUpdate -PackageInfo $pkgInfo -TargetVersion $target.Version -SourceLabel "GitHub ($($target.Channel))"
    } finally {
        if (Test-Path -LiteralPath $tempDir) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================
# 主入口
# ============================================================
if (-not (Test-Path -LiteralPath (Join-Path $PortableDir 'mpv.conf'))) {
    Write-Err "未在目录 $Root 下找到 portable_config\mpv.conf，请确认脚本位于 mpv-rukalazy\installer\ 目录中。"
    exit 1
}

try {
    # 1. 回滚模式
    if ($Rollback) {
        Invoke-Rollback -RequestedBackupName $BackupName
        exit 0
    }

    $netCtx = Resolve-NetworkContext

    # 2. 离线包模式（参数或拖放）
    if (-not [string]::IsNullOrWhiteSpace($Archive)) {
        Start-ArchiveUpdate -ArchivePath $Archive
        if ($UpdateYtDlp) { Invoke-UpdateYtDlp -NetCtx $netCtx }
        exit 0
    }

    # 3. 命令行直接模式
    if (-not [string]::IsNullOrWhiteSpace($Channel) -or -not [string]::IsNullOrWhiteSpace($Tag)) {
        $effectiveChannel = if ([string]::IsNullOrWhiteSpace($Channel)) { 'stable' } else { $Channel }
        Start-OnlineUpdate -SelectedChannel $effectiveChannel -ExplicitTag $Tag -NetCtx $netCtx
        if ($UpdateYtDlp) { Invoke-UpdateYtDlp -NetCtx $netCtx }
        exit 0
    }

    if ($UpdateYtDlp) {
        Invoke-UpdateYtDlp -NetCtx $netCtx
        exit 0
    }

    # 4. 交互式菜单模式（无参数双击 update.bat）
    $localState = Get-LocalState
    $localMeta  = Get-LocalMeta
    $curVer = if ($null -ne $localState -and $localState.installedVersion) {
        [string]$localState.installedVersion
    } elseif ($null -ne $localMeta -and $localMeta.version) {
        "v" + ($localMeta.version.TrimStart('v'))
    } else { '旧版（未记录版本）' }

    $curEpoch = if ($null -ne $localState -and $null -ne $localState.runtimeEpoch) {
        [int]$localState.runtimeEpoch
    } elseif ($null -ne $localMeta -and $null -ne $localMeta.runtimeEpoch) {
        [int]$localMeta.runtimeEpoch
    } else { 1 }

    $netSummary = if ($netCtx.Mode -eq 'proxy') { "$($netCtx.Source) ($($netCtx.ProxyUrl))" } else { '直连（未检测到活跃本机代理）' }

    Write-Host "========================================================" -ForegroundColor Cyan
    Write-Host "          mpv-rukalazy 一键更新与配置迁移工具" -ForegroundColor Cyan
    Write-Host "========================================================" -ForegroundColor Cyan
    Write-Host ("  安装目录：{0}" -f $Root)
    Write-Host ("  当前版本：{0}  (Runtime Epoch: {1})" -f $curVer, $curEpoch)
    Write-Host ("  网络状态：{0}" -f $netSummary)
    Write-Host "--------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  [1] 检查并更新到最新稳定版（GitHub Release，推荐）" -ForegroundColor Green
    Write-Host "  [2] 更新到最新开发版（main 分支最新提交）"
    Write-Host "  [3] 仅更新视频解析器（yt-dlp.exe -U）"
    Write-Host "  [4] 从历史备份一键回滚"
    Write-Host "  [5] 使用本地 .zip / .7z 压缩包离线更新（也可直接拖到 update.bat）"
    Write-Host "  [0] 退出"
    Write-Host "--------------------------------------------------------" -ForegroundColor DarkGray

    $pick = (Read-Host "请选择操作 [默认 1]").Trim()
    if ([string]::IsNullOrWhiteSpace($pick)) { $pick = '1' }

    switch ($pick) {
        '1' {
            Start-OnlineUpdate -SelectedChannel 'stable' -ExplicitTag '' -NetCtx $netCtx
            if (Confirm-Action "`n是否顺带更新视频解析器 yt-dlp.exe？" $false) {
                Invoke-UpdateYtDlp -NetCtx $netCtx
            }
        }
        '2' {
            Start-OnlineUpdate -SelectedChannel 'main' -ExplicitTag '' -NetCtx $netCtx
            if (Confirm-Action "`n是否顺带更新视频解析器 yt-dlp.exe？" $false) {
                Invoke-UpdateYtDlp -NetCtx $netCtx
            }
        }
        '3' {
            Invoke-UpdateYtDlp -NetCtx $netCtx
        }
        '4' {
            Invoke-Rollback -RequestedBackupName ''
        }
        '5' {
            $pathInput = (Read-Host "请输入或拖入本地 .zip / .7z 压缩包路径").Trim().Trim('"')
            if ([string]::IsNullOrWhiteSpace($pathInput)) {
                Write-Info "未输入路径，已取消。"
            } else {
                Start-ArchiveUpdate -ArchivePath $pathInput
            }
        }
        '0' {
            Write-Info "已退出。"
        }
        default {
            Write-Warn "无效选项：$pick"
        }
    }
} catch {
    Write-Err $_.Exception.Message
    exit 1
}
