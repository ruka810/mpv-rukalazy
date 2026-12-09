<#
.SYNOPSIS
    为 mpv-rukalazy 构建干净的 GitHub Release 压缩包（支持标准单卷版 / 轻量版 / N 卡 CUDA 扩展包）。

.DESCRIPTION
    默认 (-Mode standard) 打包完整可运行的便携 mpv 懒人包，并自动剔除：
      - 3.5 GB 的可选 NVIDIA CUDA/TensorRT 运行库 (vs-plugins/vsmlrt-cuda) 及大型 CUDA 专属滤镜 DLL
      - 本机显卡编译的 TensorRT 缓存 (*.engine / *.engine.cache，换卡不可用)
      - C# 编译中间产物 (chrome_cookie_bridge/host/bin|obj) 与扩展签名私钥
      - 个人运行时数据 (saved-props.json、live-favorites.json、sub_*color_presets.json、bilibili_danmaku_state.conf、translate_config.json、_cache、日志、_backup)
      - Git / 编辑器目录 (.git、.trae、.vscode、.screenshots、_release)

    因此标准版无需分卷即可远低于 GitHub Release 2 GiB 单文件限制；
    需要 RIFE_RTX / DRBA_RTX / UAI_RTX 的 NVIDIA 用户可叠加 -Mode cuda-dlc 扩展包或上游 DLC-vsNV。

.EXAMPLE
    .\installer\pack-release.ps1 -Version v1.1.0 -DryRun
    .\installer\pack-release.ps1 -Version v1.1.0
    .\installer\pack-release.ps1 -Version v1.1.0 -Mode lite
    .\installer\pack-release.ps1 -Version v1.1.0 -Mode cuda-dlc
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^v?\d+\.\d+\.\d+([\-+][0-9A-Za-z\.\-]+)?$')]
    [string]$Version,

    [ValidateSet('standard', 'lite', 'cuda-dlc')]
    [string]$Mode = 'standard',

    [string]$OutDir = '',

    [int]$CompressionLevel = 7,

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not (Test-Path (Join-Path $Root 'mpv.exe'))) {
    throw "未在项目根目录找到 mpv.exe：$Root"
}

$SevenZip = Join-Path $Root '7z.exe'
if (-not (Test-Path $SevenZip)) {
    $cmd = Get-Command 7z -ErrorAction SilentlyContinue
    if ($cmd) { $SevenZip = $cmd.Source }
}
if (-not $DryRun -and -not (Test-Path $SevenZip)) {
    throw '未找到 7z.exe，请确保根目录存在 7z.exe 或已将 7-Zip 加入 PATH。'
}

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $Root '_release'
}

$Tag = if ($Version.StartsWith('v')) { $Version } else { "v$Version" }
$ArchiveName = switch ($Mode) {
    'standard' { "mpv-rukalazy-$Tag.7z" }
    'lite'     { "mpv-rukalazy-$Tag-lite.7z" }
    'cuda-dlc' { "mpv-rukalazy-$Tag-DLC-vsNV.7z" }
}
$ArchivePath = Join-Path $OutDir $ArchiveName

# 绝对禁止进入任何 Release 包的隐私、缓存、构建产物与显卡专属引擎文件
$AlwaysExcludeRegex = @(
    '^(\.git|\.githooks|\.trae|\.vscode|\.screenshots|_backup|_release)\\',
    '\\__pycache__\\',
    '\\(\.devcontainer|\.github)\\',
    '\.(engine|engine\.cache|log|tmp|pdb|pem|crx|bak|orig|rej|pptx|pyc|pyo)$',
    'tsconfig\.tsbuildinfo$',
    '^portable_config\\(_cache|cache|watch_later)\\',
    '^portable_config\\(user\.conf|saved-props\.json|live-favorites\.json|sub_color_presets\.json|sub_outline_color_presets\.json|bilibili_danmaku_state\.conf|translate_config\.json|playlist_temp\.mpl)$',
    '^portable_config\\scripts\\bilibili_danmaku_state\.conf$',
    '^portable_config\\tools\\.*\.lock$',
    '^portable_config\\.*\.(zip|7z|rar)$',
    'cookies?\.(txt|json)$',
    '^portable_config\\tools\\chrome_cookie_bridge\\(host\\(bin|obj)\\|com\.mpv_lazy\.cookie_bridge\.json$)',
    '^test_speech\.mp4$'
)

# 可选 NVIDIA CUDA/TensorRT 扩展包归属文件（不进 standard/lite，只进 cuda-dlc）
$CudaDlcRegex = @(
    '^vs-plugins\\vsmlrt-cuda\\',
    '^vs-plugins\\(bilateralgpu_rtc|dfttest2_nvrtc|bm3dcuda_rtc)\.dll$'
)

function Test-AnyRegex {
    param([string]$Value, [string[]]$Patterns)
    foreach ($p in $Patterns) {
        if ($Value -match $p) { return $true }
    }
    return $false
}

Write-Host "扫描目录：$Root" -ForegroundColor Cyan
$AllFiles = Get-ChildItem -Path $Root -Recurse -File -Force -ErrorAction SilentlyContinue
$Selected = New-Object System.Collections.Generic.List[string]
[long]$TotalBytes = 0
[int]$SkippedPrivacy = 0
[int]$SkippedCuda = 0
[int]$SkippedModels = 0

foreach ($file in $AllFiles) {
    $rel = $file.FullName.Substring($Root.Length).TrimStart('\')

    if (Test-AnyRegex -Value $rel -Patterns $AlwaysExcludeRegex) {
        $SkippedPrivacy++
        continue
    }

    $isCuda = Test-AnyRegex -Value $rel -Patterns $CudaDlcRegex
    if ($Mode -eq 'cuda-dlc') {
        if (-not $isCuda) { continue }
    } else {
        if ($isCuda) {
            $SkippedCuda++
            continue
        }
        if ($Mode -eq 'lite' -and $rel -match '^vs-plugins\\models\\') {
            $SkippedModels++
            continue
        }
    }

    $Selected.Add($rel)
    $TotalBytes += $file.Length
}

Write-Host ""
Write-Host "=== 打包清单摘要 ($Mode) ===" -ForegroundColor Green
Write-Host ("  目标产物：{0}" -f $ArchivePath)
Write-Host ("  纳入文件：{0:N0} 个" -f $Selected.Count)
Write-Host ("  未压缩体积：{0:N1} MB" -f ($TotalBytes / 1MB))
Write-Host ("  已自动剔除：{0} 个缓存/隐私/引擎文件，{1} 个 CUDA DLC 文件，{2} 个 ONNX 模型文件" -f $SkippedPrivacy, $SkippedCuda, $SkippedModels)

# 体积分布 Top 8
$groups = $Selected | ForEach-Object {
    $top = if ($_ -match '\\') { ($_ -split '\\')[0] } else { '(root)' }
    $len = (Get-Item (Join-Path $Root $_)).Length
    [PSCustomObject]@{ Group = $top; Bytes = $len }
} | Group-Object Group | ForEach-Object {
    [PSCustomObject]@{
        Group = $_.Name
        Count = $_.Count
        MB    = (($_.Group | Measure-Object Bytes -Sum).Sum / 1MB)
    }
} | Sort-Object MB -Descending

Write-Host "`n  体积构成："
$groups | Select-Object -First 10 | ForEach-Object {
    Write-Host ("    {0,7:N1} MB  ({1,5} files)  {2}" -f $_.MB, $_.Count, $_.Group)
}

if ($DryRun) {
    Write-Host "`n[DryRun] 未执行实际压缩。去掉 -DryRun 即可生成 Release 压缩包。" -ForegroundColor Yellow
    exit 0
}

if ($Selected.Count -eq 0) {
    throw "未匹配到任何可打包文件（Mode=$Mode）。"
}

New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
Get-ChildItem -Path $OutDir -Filter "$ArchiveName*" -ErrorAction SilentlyContinue | Remove-Item -Force

$ListFile = Join-Path $env:TEMP ("mpv_release_list_" + [guid]::NewGuid().ToString('N') + ".txt")
try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllLines($ListFile, $Selected, $utf8NoBom)

    $7zArgs = @(
        'a', '-t7z', "-mx=$CompressionLevel", '-mmt=on', '-scsUTF-8',
        $ArchivePath, "@$ListFile"
    )
    # 仅在未压缩体积超过 2.1 GB（如 CUDA DLC）时启用 1900m 分卷以适配 GitHub 2 GiB 上限
    if ($TotalBytes -gt 2100MB) {
        $7zArgs = @('a', '-t7z', "-mx=$CompressionLevel", '-mmt=on', '-v1900m', '-scsUTF-8', $ArchivePath, "@$ListFile")
        Write-Host "`n体积较大，已自动启用 1900m 分卷以适配 GitHub Release 单文件 2 GiB 限制..." -ForegroundColor Yellow
    }

    Push-Location $Root
    try {
        & $SevenZip @7zArgs
        if ($LASTEXITCODE -ne 0) {
            throw "7z 打包失败，退出码：$LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }

    Write-Host "`n=== 打包完成 ===" -ForegroundColor Green
    Get-ChildItem -Path $OutDir -Filter "$ArchiveName*" | ForEach-Object {
        $hash = (Get-FileHash -Path $_.FullName -Algorithm SHA256).Hash.ToLower()
        Write-Host ("  {0}  ({1:N1} MB)  SHA256: {2}" -f $_.Name, ($_.Length / 1MB), $hash)
    }
} finally {
    Remove-Item $ListFile -Force -ErrorAction SilentlyContinue
}
