# 端到端测试：用从 Doxent 日志里抓到的真实 token，验证创建笔记的完整链路
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 加载 API 客户端（跳过 GUI 和 STA 检查）
$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

$tempFile = Join-Path $env:TEMP "iFlyE2E_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)

try {
    . $tempFile

    # 用 Doxent 网络日志里的真实 token
    # 来源：network.log 第 30449 行附近
    $Script:Session = @{
        userId      = '211013000249619782'
        userToken   = '00c6a5093e934752b4158e68450ffd74'
        refreshToken = '0e5db0c867534cf3911bf157f5b85d44'
        sn          = 'nsn6c732d1bfd5140d78cfd00ad1f5187cc'
        accessToken = '638478f7aa924a73883011b2231ff963'
    }
    Write-Host "使用测试 token（来自 Doxent 网络日志）" -ForegroundColor Yellow
    Write-Host "  userId:    $($Script:Session.userId)"
    Write-Host "  userToken: $($Script:Session.userToken)"
    Write-Host "  accessToken: $($Script:Session.accessToken)"
    Write-Host ""

    # 1. 先刷 access_token 看看 token 是否还有效
    Write-Host "=== 1. 刷新 access_token ===" -ForegroundColor Cyan
    $authResp = Refresh-AccessToken -Auth '' -UserToken $Script:Session.userToken
    if ($authResp -and $authResp.code -eq 200) {
        $token = "$($authResp.data.access_token)"
        if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }
        $Script:Session.accessToken = $token
        Write-Host "✅ 拿到新 access_token: $token" -ForegroundColor Green
    } else {
        Write-Host "❌ 刷新失败: $($authResp.message) - token 可能已过期" -ForegroundColor Red
        Write-Host "尝试用现有 access_token 继续..." -ForegroundColor Yellow
    }
    Write-Host ""

    # 2. 列目录，查找或创建 "AI每日工作"
    Write-Host "=== 2. 查找/创建 'AI每日工作' 目录 ===" -ForegroundColor Cyan
    $dirsResp = Get-AllDirs -UserId $Script:Session.userId
    if ($dirsResp) {
        Write-Host "  列目录响应：code=$($dirsResp.code), message=$($dirsResp.message)"
        if ($dirsResp.data) {
            Write-Host "  已存在 $($dirsResp.data.Count) 个目录"
            $dirsResp.data | ForEach-Object {
                Write-Host "    - $($_.dirName) ($($_.dirId))"
            }
        }
    } else {
        Write-Host "  列目录返回 null" -ForegroundColor Red
    }
    Write-Host ""
    $dirId = Get-TargetDirId -UserId $Script:Session.userId -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
    if ($dirId) {
        Write-Host "✅ 目录 ID: $dirId" -ForegroundColor Green
    } else {
        Write-Host "❌ 获取目录失败" -ForegroundColor Red
        exit 1
    }
    Write-Host ""

    # 3. 创建一个测试笔记
    Write-Host "=== 3. 创建测试笔记 ===" -ForegroundColor Cyan
    $noteName = "iFlyNoteSync-test-$((Get-Date).ToString('HHmmss'))"
    $contentObj = @{
        type        = '1'
        contentText = "iFlyNoteSync 端到端测试 - $noteName"
        html        = "<h1 data-id=""$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"">$noteName</h1><p>这是从 PowerShell 客户端自动上传的测试笔记。</p>"
        attachments = @()
        noteVersion = '2'
        pages       = @()
        extContent  = @{}
    }
    $tmpJson = Join-Path $env:TEMP "test_note_$([Guid]::NewGuid().ToString('N')).json"
    $contentObj | ConvertTo-Json -Depth 10 -Compress | Set-Content -Path $tmpJson -Encoding UTF8

    $now = [string]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    $noteSN = 'local-' + [Guid]::NewGuid().ToString()
    $meta = @{
        noteName   = $noteName
        noteSN     = $noteSN
        tempId     = $noteSN
        userId     = $Script:Session.userId
        version    = ''
        oldNoteId  = ''
        isNew      = '0'
        tag        = ''
        createTime = $now
        updateTime = $now
        summary    = $contentObj.contentText
        syntime    = '0'
        dir        = $dirId
        dirName    = $Script:Config.TargetDirName
        isTop      = '0'
        topTime    = '0'
        appDel     = '0'
        isEncrypt  = '0'
        deviceSN   = "dxk-pc_$($Script:Session.sn)"
    }

    Write-Host "  笔记名: $noteName"
    Write-Host "  tempId: $noteSN"
    Write-Host "  目录: $dirId"
    $resp = New-SmallNote -ContentJsonPath $tmpJson -Meta $meta
    Remove-Item -Path $tmpJson -Force -ErrorAction SilentlyContinue

    if ($resp -and $resp.code -eq 200) {
        $newSn = $resp.data.noteSN
        Write-Host ""
        Write-Host "✅ 笔记创建成功！" -ForegroundColor Green
        Write-Host "  服务端 noteSN: $newSn"
        Write-Host "  笔记名: $($resp.data.noteName)"
        Write-Host "  类型: $($resp.data.type)"
        Write-Host "  创建时间: $($resp.data.createTime)"
    } else {
        Write-Host "❌ 创建失败: $($resp.message)" -ForegroundColor Red
        if ($resp) {
            Write-Host "  Response: $($resp | ConvertTo-Json -Depth 5 -Compress)"
        }
    }
} finally {
    Remove-Item -Path $tempFile -Force -ErrorAction SilentlyContinue
}
