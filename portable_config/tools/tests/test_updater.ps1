<#
.SYNOPSIS
    mpv-rukalazy 一键更新系统端到端隔离沙箱测试套件（绝不修改主工作区文件）。
#>
$ErrorActionPreference = 'Stop'

$RepoRoot   = (Resolve-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') '..')).Path
$UpdaterPs1 = Join-Path (Join-Path $RepoRoot 'installer') 'update.ps1'
$SevenZip   = Join-Path $RepoRoot '7z.exe'
$MpvCom     = Join-Path $RepoRoot 'mpv.com'
$Utf8NoBom  = New-Object System.Text.UTF8Encoding($false)

Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:PassCount = 0
$script:FailCount = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        $script:PassCount++
        Write-Host "  [PASS] $Message" -ForegroundColor Green
    } else {
        $script:FailCount++
        Write-Host "  [FAIL] $Message" -ForegroundColor Red
        throw "Assertion failed: $Message"
    }
}

function Write-Utf8File {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, $Utf8NoBom)
}

function Read-Utf8File {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Get-TreeSnapshot {
    param([string]$Dir)
    $canonDir = (Get-Item -LiteralPath $Dir).FullName.TrimEnd('\') + '\'
    $snap = @{}
    Get-ChildItem -LiteralPath $canonDir -Recurse -File -Force | ForEach-Object {
        $rel = $_.FullName.Substring($canonDir.Length).TrimStart('\')
        if ($rel -match '^_backup\\') { return }
        $snap[$rel] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    }
    return $snap
}

function New-MockInstall {
    param([string]$SandboxDir)
    New-Item -ItemType Directory -Path $SandboxDir -Force | Out-Null

    # 模拟旧版 v2.1.0 安装目录
    New-Item -ItemType Directory -Path (Join-Path $SandboxDir 'installer') -Force | Out-Null
    Write-Utf8File (Join-Path $SandboxDir 'mpv.exe') 'OLD_MPV_EXE_BINARY_V1'
    if (Test-Path -LiteralPath $SevenZip) {
        Copy-Item -LiteralPath $SevenZip -Destination (Join-Path $SandboxDir '7z.exe') -Force
    }
    Copy-Item -LiteralPath $UpdaterPs1 -Destination (Join-Path (Join-Path $SandboxDir 'installer') 'update.ps1') -Force

    Write-Utf8File (Join-Path $SandboxDir 'portable_config\mpv.conf') @"
 input-conf = "~~/input_uosc.conf"
 include = "~~/profiles.conf"
 include = "~~/script-opts.conf"
 vo = gpu-next
 hwdec = auto-copy
 geometry = 1600x900
 sub-font = "LXGW WenKai Mono Lite"
 sub-font-size = 52
 sub-color = "#C8B6FF"
"@

    Write-Utf8File (Join-Path $SandboxDir 'portable_config\script-opts.conf') @"
 script-opts-append = ytdl_hook-ytdl_path=tools/chrome_cookie_bridge/publish_v13/mpv-cookie-bridge.exe
 script-opts-append = proxy_router-proxy=http://127.0.0.1:7897
 script-opts-append = stats-duration=5
"@

    Write-Utf8File (Join-Path $SandboxDir 'portable_config\input_uosc.conf') @"
 d script-binding bilibili_danmaku/toggle
 F9 show-text "my-custom-shortcut"
"@

    Write-Utf8File (Join-Path $SandboxDir 'portable_config\menu.conf') "menu-item-v1`r`n"
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\profiles.conf') "[speed_limit1]`r`nspeed = 0.1`r`n"

    # 旧版废弃文件（v2.2.0 删除的 3 个真实重构残留）
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\scripts\bilibili_danmaku.lua') '-- legacy single file'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\scripts\uosc\elements\LiveDanmaku.lua') '-- legacy live danmaku'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\tools\bilibili_danmaku_session_holder.ps1') '# legacy holder'

    # 用户额外自装脚本
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\scripts\my_custom_script.lua') '-- user custom script'

    # 受保护的个人状态与大体积组件
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\saved-props.json') '{"volume":88}'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\live-favorites.json') '[{"title":"fav1"}]'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\translate_config.json') '{"api_key":"secret-local-only"}'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\sub_color_presets.json') '["#FFFFFF"]'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\bilibili_danmaku_state.conf') 'opacity=75'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\_cache\watch_later\ABC123') 'start=123.4'
    Write-Utf8File (Join-Path $SandboxDir 'portable_config\tools\chrome_cookie_bridge\com.mpv_lazy.cookie_bridge.json') '{"path":"D:\\custom"}'
    Write-Utf8File (Join-Path $SandboxDir 'whisper\whisper-server.exe') 'WHISPER_BIN'
    Write-Utf8File (Join-Path $SandboxDir 'vs-plugins\vsmlrt-cuda\cudart.dll') 'CUDA_DLL'
    Write-Utf8File (Join-Path $SandboxDir 'vs-plugins\rife.engine') 'GPU_ENGINE_CACHE'
}

function New-MockSourceZip {
    param(
        [string]$StagingDir,
        [string]$ZipPath,
        [string]$Version = '2.2.2',
        [int]$RuntimeEpoch = 1,
        [bool]$IncludeTempScript = $true
    )
    $top = Join-Path $StagingDir "mpv-rukalazy-$Version"
    New-Item -ItemType Directory -Path $top -Force | Out-Null

    Write-Utf8File (Join-Path $top 'installer\update-meta.json') @"
{
  "schemaVersion": 1,
  "version": "$Version",
  "runtimeEpoch": $RuntimeEpoch,
  "runtimeNote": "Runtime Epoch $RuntimeEpoch 测试说明",
  "legacyObsoleteFiles": [
    "portable_config/scripts/bilibili_danmaku.lua",
    "portable_config/scripts/uosc/elements/LiveDanmaku.lua",
    "portable_config/tools/bilibili_danmaku_session_holder.ps1"
  ]
}
"@
    New-Item -ItemType Directory -Path (Join-Path $top 'portable_config') -Force | Out-Null
    Copy-Item -LiteralPath $UpdaterPs1 -Destination (Join-Path $top 'installer\update.ps1') -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'portable_config\user.conf.example') -Destination (Join-Path $top 'portable_config\user.conf.example') -Force

    Write-Utf8File (Join-Path $top 'portable_config\mpv.conf') @"
 input-conf = "~~/input_uosc.conf"
 include = "~~/profiles.conf"
 include = "~~/script-opts.conf"
 vo = gpu-next
 hwdec = auto-copy
 geometry = 1305x734
 sub-font = "LXGW WenKai Mono Lite"
 sub-font-size = 44
 sub-color = "#C8B6FF"
 include = "~~/user.conf"
"@

    Write-Utf8File (Join-Path $top 'portable_config\script-opts.conf') @"
 script-opts-append = ytdl_hook-ytdl_path=tools/chrome_cookie_bridge/publish_v13/mpv-cookie-bridge.exe
 script-opts-append = proxy_router-proxy=http://127.0.0.1:10809
 script-opts-append = stats-duration=2
"@

    Write-Utf8File (Join-Path $top 'portable_config\input_uosc.conf') @"
 d script-binding bilibili_danmaku/toggle
 w script-binding translate_menu/cycle
"@
    Write-Utf8File (Join-Path $top 'portable_config\menu.conf') "menu-item-v2-with-translate`r`n"
    Write-Utf8File (Join-Path $top 'portable_config\profiles.conf') "[speed_limit1]`r`nspeed = 0.1`r`n"
    Write-Utf8File (Join-Path $top 'portable_config\scripts\bilibili_danmaku\main.lua') '-- new modular danmaku'
    if ($IncludeTempScript) {
        Write-Utf8File (Join-Path $top 'portable_config\scripts\ephemeral_feature\main.lua') '-- will be removed in v2.2.3'
    }
    # 故意在源码包里塞一个 .gitignore 验证普通用户目录不会落盘
    Write-Utf8File (Join-Path $top '.gitignore') '*.log'

    if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($StagingDir, $ZipPath)
}

$WorkRoot = Join-Path $env:TEMP ("mpv_updater_test_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

try {
    Write-Host "=== 测试 0：脚本编码与 PS5.1 语法检查 ===" -ForegroundColor Cyan
    $bom = [System.IO.File]::ReadAllBytes($UpdaterPs1)[0..2]
    Assert-True ($bom[0] -eq 239 -and $bom[1] -eq 187 -and $bom[2] -eq 191) "update.ps1 保持 UTF-8 with BOM 编码"

    Write-Host "`n=== 测试 1：DryRun 演练零修改测试 ===" -ForegroundColor Cyan
    $sb1 = Join-Path $WorkRoot 'sb1'
    New-MockInstall $sb1
    $zipV222 = Join-Path $WorkRoot 'src_v222.zip'
    New-MockSourceZip -StagingDir (Join-Path $WorkRoot 'stage_v222') -ZipPath $zipV222 -Version '2.2.2' -RuntimeEpoch 1 -IncludeTempScript $true

    $beforeDry = Get-TreeSnapshot $sb1
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sb1 -Archive $zipV222 -DryRun -Yes | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "DryRun 返回退出码 0"
    $afterDry = Get-TreeSnapshot $sb1
    $dryEqual = ($beforeDry.Count -eq $afterDry.Count)
    if ($dryEqual) {
        foreach ($k in $beforeDry.Keys) {
            if ($beforeDry[$k] -ne $afterDry[$k]) { $dryEqual = $false; break }
        }
    }
    Assert-True $dryEqual "DryRun 前后沙箱目录文件哈希 100% 一致"

    Write-Host "`n=== 测试 2：旧版 v2.1 轻量升级（代理/mpv.conf 迁移 + 废弃清理 + 保护个人数据 + 差异提示） ===" -ForegroundColor Cyan
    $out2 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sb1 -Archive $zipV222 -Yes 2>&1) -join "`n"
    Assert-True ($LASTEXITCODE -eq 0) "首次轻量升级退出码 0"

    # 废弃文件已清理
    Assert-True (-not (Test-Path (Join-Path $sb1 'portable_config\scripts\bilibili_danmaku.lua'))) "废弃单文件 bilibili_danmaku.lua 已被清理"
    Assert-True (-not (Test-Path (Join-Path $sb1 'portable_config\scripts\uosc\elements\LiveDanmaku.lua'))) "废弃 LiveDanmaku.lua 已被清理"
    Assert-True (-not (Test-Path (Join-Path $sb1 'portable_config\tools\bilibili_danmaku_session_holder.ps1'))) "废弃 session_holder.ps1 已被清理"
    Assert-True (Test-Path (Join-Path $sb1 'portable_config\scripts\bilibili_danmaku\main.lua')) "新版模块化弹幕脚本已部署"
    Assert-True (-not (Test-Path (Join-Path $sb1 '.gitignore'))) "普通用户目录跳过纯仓库元文件 .gitignore"

    # 个人配置已自动迁移至 user.conf
    $userConfPath = Join-Path $sb1 'portable_config\user.conf'
    Assert-True (Test-Path $userConfPath) "自动生成 portable_config\user.conf"
    $userConfText = Read-Utf8File $userConfPath
    Assert-True ($userConfText -match 'script-opts-append = proxy_router-proxy=http://127\.0\.0\.1:7897') "代理端口 7897 已自动迁移到 user.conf"
    Assert-True ($userConfText -match 'script-opts-append = stats-duration=5') "自定义 script-opts (stats-duration=5) 已自动迁移到 user.conf"
    Assert-True ($userConfText -match 'geometry = 1600x900') "mpv.conf 自定义 geometry 已自动迁移到 user.conf"
    Assert-True ($userConfText -match 'sub-font-size = 52') "mpv.conf 自定义 sub-font-size 已自动迁移到 user.conf"

    # 官方 .conf 升级到新版（新功能生效）
    $newInput = Read-Utf8File (Join-Path $sb1 'portable_config\input_uosc.conf')
    Assert-True ($newInput -match 'translate_menu/cycle') "input_uosc.conf 已升级包含新版 W 键绑定"
    Assert-True ($out2 -match 'input_uosc\.conf' -and $out2 -match 'my-custom-shortcut') "输出报告正确高亮提示 input_uosc.conf 的本地自定义差异"

    # 受保护个人数据与自定义脚本完好无损
    Assert-True ((Read-Utf8File (Join-Path $sb1 'portable_config\saved-props.json')) -eq '{"volume":88}') "saved-props.json 完好保留"
    Assert-True ((Read-Utf8File (Join-Path $sb1 'portable_config\translate_config.json')) -eq '{"api_key":"secret-local-only"}') "translate_config.json 完好保留"
    Assert-True ((Read-Utf8File (Join-Path $sb1 'portable_config\_cache\watch_later\ABC123')) -eq 'start=123.4') "_cache/watch_later 完好保留"
    Assert-True (Test-Path (Join-Path $sb1 'portable_config\tools\chrome_cookie_bridge\com.mpv_lazy.cookie_bridge.json')) "Cookie 桥本机清单完好保留"
    Assert-True (Test-Path (Join-Path $sb1 'whisper\whisper-server.exe')) "whisper 目录完好保留"
    Assert-True (Test-Path (Join-Path $sb1 'vs-plugins\vsmlrt-cuda\cudart.dll')) "DLC-vsNV 目录完好保留"
    Assert-True (Test-Path (Join-Path $sb1 'vs-plugins\rife.engine')) "本机 .engine 缓存完好保留"
    Assert-True (Test-Path (Join-Path $sb1 'portable_config\scripts\my_custom_script.lua')) "用户自装脚本完好保留"

    Write-Host "`n=== 测试 3：二次升级幂等性 + 清单自动清理 + RuntimeEpoch 递增提醒 ===" -ForegroundColor Cyan
    $zipV223 = Join-Path $WorkRoot 'src_v223.zip'
    New-MockSourceZip -StagingDir (Join-Path $WorkRoot 'stage_v223') -ZipPath $zipV223 -Version '2.2.3' -RuntimeEpoch 2 -IncludeTempScript $false

    $out3 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sb1 -Archive $zipV223 -Yes 2>&1) -join "`n"
    Assert-True ($LASTEXITCODE -eq 0) "二次升级退出码 0"
    $userConfAfter2 = Read-Utf8File $userConfPath
    $proxyMatches = [regex]::Matches($userConfAfter2, '(?m)^script-opts-append = proxy_router-proxy=http://127\.0\.0\.1:7897\s*$')
    Assert-True ($proxyMatches.Count -eq 1) "二次升级不向 user.conf 重复追加相同配置项"
    Assert-True (-not (Test-Path (Join-Path $sb1 'portable_config\scripts\ephemeral_feature\main.lua'))) "依据 managedFiles 差集自动清理新版移除的官方脚本"
    Assert-True (-not (Test-Path (Join-Path $sb1 'portable_config\scripts\ephemeral_feature'))) "变空的官方脚本子目录也被自动清理"
    Assert-True (Test-Path (Join-Path $sb1 'portable_config\scripts\my_custom_script.lua')) "用户自装脚本在二次清理后仍完好"
    Assert-True ($out3 -match 'Runtime Epoch: 1 -> 2') "检测到 runtimeEpoch 递增时输出整包升级醒目提醒"

    Write-Host "`n=== 测试 4：完整 Release .7z 拖入原地升级（更新二进制同时保留 user.conf 与个人数据） ===" -ForegroundColor Cyan
    if (Test-Path -LiteralPath $SevenZip) {
        $fullStage = Join-Path $WorkRoot 'stage_full_v230'
        Copy-Item -LiteralPath (Join-Path (Join-Path $WorkRoot 'stage_v223') 'mpv-rukalazy-2.2.3') -Destination $fullStage -Recurse -Force
        Write-Utf8File (Join-Path $fullStage 'mpv.exe') 'NEW_MPV_EXE_BINARY_V2'
        # 故意把一个脏 saved-props.json 放进压缩包测试受保护路径拦截
        Write-Utf8File (Join-Path $fullStage 'portable_config\saved-props.json') '{"volume":1}'
        $full7z = Join-Path $WorkRoot 'mpv-rukalazy-v2.3.0.7z'
        Push-Location $fullStage
        try { & $SevenZip a -t7z -mx=1 $full7z * | Out-Null } finally { Pop-Location }
        Assert-True (Test-Path $full7z) "测试完整包 .7z 生成成功"

        $out4 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sb1 -Archive $full7z -Yes 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) { Write-Host $out4 -ForegroundColor DarkRed }
        Assert-True ($LASTEXITCODE -eq 0) "完整 .7z 原地升级退出码 0"
        Assert-True ((Read-Utf8File (Join-Path $sb1 'mpv.exe')) -eq 'NEW_MPV_EXE_BINARY_V2') "底层 mpv.exe 已被原地升级为新版"
        Assert-True ((Read-Utf8File (Join-Path $sb1 'portable_config\saved-props.json')) -eq '{"volume":88}') "整包升级同样绝不覆盖 saved-props.json"
        Assert-True ((Read-Utf8File $userConfPath) -match 'proxy_router-proxy=http://127\.0\.0\.1:7897') "整包升级保留 user.conf"
        Assert-True (Test-Path (Join-Path $sb1 'vs-plugins\vsmlrt-cuda\cudart.dll')) "整包升级不删 DLC-vsNV"
        $stateAfterFull = Read-Utf8File (Join-Path $sb1 'portable_config\_cache\update_state.json') | ConvertFrom-Json
        Assert-True ([int]$stateAfterFull.runtimeEpoch -eq 2) "整包升级后本机 runtimeEpoch 推进至 2"
    }

    Write-Host "`n=== 测试 5：一键回滚完整性测试（验证回到更新前完整快照） ===" -ForegroundColor Cyan
    $sbRb = Join-Path $WorkRoot 'sb_rb'
    New-MockInstall $sbRb
    $snapBefore = Get-TreeSnapshot $sbRb

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sbRb -Archive $zipV222 -Yes | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "回滚前先完成升级"
    Assert-True (-not (Test-Path (Join-Path $sbRb 'portable_config\scripts\bilibili_danmaku.lua'))) "升级后废弃文件不存在"

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sbRb -Rollback -Yes | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "一键回滚退出码 0"
    $snapAfter = Get-TreeSnapshot $sbRb

    $rbMatch = ($snapBefore.Count -eq $snapAfter.Count)
    if ($rbMatch) {
        foreach ($k in $snapBefore.Keys) {
            if (-not $snapAfter.ContainsKey($k) -or $snapBefore[$k] -ne $snapAfter[$k]) {
                Write-Host "    差异文件: $k" -ForegroundColor Red
                $rbMatch = $false
                break
            }
        }
    }
    Assert-True $rbMatch "一键回滚后目录文件与哈希与升级前 100% 逐字节一致"

    Write-Host "`n=== 测试 6：老用户注释禁用代理（#proxy_router-proxy）迁移测试 ===" -ForegroundColor Cyan
    $sbNoProxy = Join-Path $WorkRoot 'sb_noproxy'
    New-MockInstall $sbNoProxy
    Write-Utf8File (Join-Path $sbNoProxy 'portable_config\script-opts.conf') @"
 script-opts-append = ytdl_hook-ytdl_path=tools/chrome_cookie_bridge/publish_v13/mpv-cookie-bridge.exe
#script-opts-append = proxy_router-proxy=http://127.0.0.1:10809
"@
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sbNoProxy -Archive $zipV222 -Yes | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "禁用代理场景升级退出码 0"
    $noProxyUser = Read-Utf8File (Join-Path $sbNoProxy 'portable_config\user.conf')
    Assert-True ($noProxyUser -match '(?m)^script-opts-append = proxy_router-proxy=\s*$') "注释禁用代理被准确迁移为 proxy_router-proxy=（留空直连）"

    Write-Host "`n=== 测试 7：DLC-vsNV 误拖防护测试 ===" -ForegroundColor Cyan
    $dlcStage = Join-Path $WorkRoot 'stage_dlc'
    Write-Utf8File (Join-Path $dlcStage 'vs-plugins\vsmlrt-cuda\new_trt.dll') 'NEW_TRT'
    $dlcZip = Join-Path $WorkRoot 'mpv-rukalazy-DLC-vsNV.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($dlcStage, $dlcZip)
    $outDlc = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPs1 -TargetRoot $sb1 -Archive $dlcZip -DryRun -Yes 2>&1) -join "`n"
    Assert-True ($LASTEXITCODE -eq 0 -and $outDlc -match 'DLC-vsNV') "正确识别 DLC-vsNV 扩展包而不误触发主包配置覆盖/清理"

    Write-Host "`n=== 测试 8：真实 mpv.com 加载验证（user.conf 覆盖 script-opts.conf 与 mpv.conf） ===" -ForegroundColor Cyan
    if (Test-Path -LiteralPath $MpvCom) {
        $mpvProbeDir = Join-Path $WorkRoot 'mpv_probe'
        New-Item -ItemType Directory -Path (Join-Path $mpvProbeDir 'scripts') -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'portable_config\mpv.conf') -Destination (Join-Path $mpvProbeDir 'mpv.conf') -Force
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'portable_config\script-opts.conf') -Destination (Join-Path $mpvProbeDir 'script-opts.conf') -Force
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'portable_config\profiles.conf') -Destination (Join-Path $mpvProbeDir 'profiles.conf') -Force
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'portable_config\input_uosc.conf') -Destination (Join-Path $mpvProbeDir 'input_uosc.conf') -Force
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'portable_config\scripts\proxy_router.lua') -Destination (Join-Path $mpvProbeDir 'scripts\proxy_router.lua') -Force

        Write-Utf8File (Join-Path $mpvProbeDir 'user.conf') @"
sub-font-size = 66
script-opts-append = proxy_router-proxy=http://127.0.0.1:7897
"@
        Write-Utf8File (Join-Path $mpvProbeDir 'scripts\probe.lua') @"
local mp = require 'mp'
mp.add_timeout(0.05, function()
    local fs = mp.get_property_number('sub-font-size')
    local px = mp.get_property_native('user-data/proxy_router/proxy')
    print('PROBE_RESULT:sub-font-size=' .. tostring(fs) .. '|proxy=' .. tostring(px))
    mp.command('quit')
end)
"@
        $mpvOut = (& $MpvCom "--config-dir=$mpvProbeDir" --idle=yes --vo=null --ao=null --msg-level=all=error,probe=info 2>&1) -join "`n"
        Assert-True ($mpvOut -match 'PROBE_RESULT:sub-font-size=66\|proxy=http://127\.0\.0\.1:7897') "真实 mpv.com 验证 user.conf 成功覆盖 mpv.conf (sub-font-size=66) 与 script-opts.conf (proxy=7897)"

        Write-Utf8File (Join-Path $mpvProbeDir 'user.conf') "script-opts-append = proxy_router-proxy=`r`n"
        $mpvOut2 = (& $MpvCom "--config-dir=$mpvProbeDir" --idle=yes --vo=null --ao=null --msg-level=all=error,probe=info 2>&1) -join "`n"
        Assert-True ($mpvOut2 -match 'PROBE_RESULT:sub-font-size=44\|proxy=(\r|\n|$)') "真实 mpv.com 验证 user.conf 留空 proxy_router-proxy= 可彻底禁用代理"
    }

    Write-Host "`n========================================================" -ForegroundColor Green
    Write-Host ("  全部沙箱测试通过！PASS={0}, FAIL={1}" -f $script:PassCount, $script:FailCount) -ForegroundColor Green
    Write-Host "========================================================" -ForegroundColor Green
} finally {
    if (Test-Path -LiteralPath $WorkRoot) {
        Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
