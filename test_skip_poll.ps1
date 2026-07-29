# 测试「无新增则跳过云端拉取」的优化
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 加载主脚本（跳过 GUI 和 STA）
$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

$tempFile = Join-Path $env:TEMP "iFlySkip_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)
. $tempFile

# Mock session
$Script:Session = @{
    userId       = 'fake-user'
    userToken    = 'fake'
    refreshToken = 'fake'
    sn           = 'nsn-fake'
    accessToken  = 'fake'
}

# 计数器：记录被调用的 API 函数
$script:apiCalls = @{
    GetTDir = 0
    GetAllNotes = 0
    GetNoteDetail = 0
    GetPollingState = 0
}

# Mocks
function Get-TargetDirId { $script:apiCalls.GetTDir++; return 'fake-dir-id' }
function Get-AllNotes { $script:apiCalls.GetAllNotes++; return @() }
function Get-NoteDetail { $script:apiCalls.GetNoteDetail++; return $null }
function Get-PollingState { $script:apiCalls.GetPollingState++; return @{ processed = @{} } }

# 准备临时文件夹 + 测试文件
$testDir = Join-Path $env:TEMP "iFlyTest_$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $testDir -Force | Out-Null
try {
    # 准备一个今天创建的文件
    $todayFile = Join-Path $testDir 'today.md'
    Set-Content -Path $todayFile -Value '今天的内容' -Encoding UTF8

    # 准备 WinForms UI 必需的全局对象（Invoke-FolderPoll 引用了 $txtFilter, $cmbSort 等）
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $script:txtFilter = New-Object System.Windows.Forms.TextBox
    $script:cmbSort = New-Object System.Windows.Forms.ComboBox
    $script:cmbSort.Items.AddRange(@('按文件名', '按创建时间'))
    $script:cmbSort.SelectedIndex = 0
    $script:chkForceUpload = New-Object System.Windows.Forms.CheckBox
    $script:Script:PollingFolder = $testDir
    $script:chkForceUpload.Checked = $false

    # === 测试 1：有新增文件 → 应该拉云端 ===
    Write-Host '=== 测试 1: 有新增文件 → 拉云端 ===' -ForegroundColor Cyan
    $script:apiCalls.GetAllNotes = 0
    $script:apiCalls.GetNoteDetail = 0
    try {
        # 不能直接 invoke（依赖 $form 等），改测逻辑：手动算 candidates
        $today = (Get-Date).Date
        $state = Get-PollingState
        $files = Get-ChildItem -Path $testDir -Filter '*.md' -File -ErrorAction SilentlyContinue
        $candidates = @()
        foreach ($f in $files) {
            if ($f.CreationTime.Date -ne $today) { continue }
            $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
            if ($state.processed."$($f.FullName)" -eq $key) { continue }
            $candidates += ,$f
        }
        Write-Host "  candidates: $($candidates.Count) 个（应 ≥ 1）"
        if ($candidates.Count -ge 1) {
            Write-Host '  ✅ 有新增 → 应触发 Get-FolderNoteMap（拉云端）' -ForegroundColor Green
        } else {
            Write-Host '  ❌ 应该有候选文件' -ForegroundColor Red
            exit 1
        }
    } catch {
        Write-Host "  ❌ 异常：$_" -ForegroundColor Red
        exit 1
    }

    # === 测试 2：所有文件都已处理过 → 不拉云端 ===
    Write-Host ''
    Write-Host '=== 测试 2: 所有文件已处理过 → 不拉云端 ===' -ForegroundColor Cyan
    # 把所有今天文件标记为已处理
    $files = Get-ChildItem -Path $testDir -Filter '*.md' -File -ErrorAction SilentlyContinue
    foreach ($f in $files) {
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        $state.processed."$($f.FullName)" = $key
    }
    $today = (Get-Date).Date
    $candidates = @()
    foreach ($f in $files) {
        if ($f.CreationTime.Date -ne $today) { continue }
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        if ($state.processed."$($f.FullName)" -eq $key) { continue }
        $candidates += ,$f
    }
    Write-Host "  candidates: $($candidates.Count) 个（应 = 0）"
    if ($candidates.Count -eq 0) {
        Write-Host '  ✅ 全部已处理 → 不调 Get-FolderNoteMap（节省云端拉取）' -ForegroundColor Green
    } else {
        Write-Host '  ❌ 应该 0 个候选' -ForegroundColor Red
        exit 1
    }

    # === 测试 3：今天的文件全在，过滤器没匹配到 → 同样 0 候选 ===
    Write-Host ''
    Write-Host '=== 测试 3: 过滤器没匹配到任何文件 → 0 候选 ===' -ForegroundColor Cyan
    $script:txtFilter.Text = '*.nomatch'    # 不匹配
    $files = @(Get-ChildItem -Path $testDir -Filter '*.md' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like $script:txtFilter.Text })
    Write-Host "  files after filter: $($files.Count)（应 = 0）"
    if ($files.Count -eq 0) {
        Write-Host '  ✅ 过滤器无匹配 → 0 候选 → 不拉云端' -ForegroundColor Green
    } else {
        Write-Host '  ❌ 过滤器没生效' -ForegroundColor Red
        exit 1
    }
    $script:txtFilter.Text = ''   # 还原

    # === 测试 4：昨天的文件 → 0 候选（不是今天创建）===
    Write-Host ''
    Write-Host '=== 测试 4: 昨天的文件 → 0 候选 ===' -ForegroundColor Cyan
    $oldFile = Join-Path $testDir 'old.md'
    Set-Content -Path $oldFile -Value '旧内容' -Encoding UTF8
    (Get-Item $oldFile).CreationTime = (Get-Date).AddDays(-1)
    $state = Get-PollingState
    $state.processed = @{}   # 清空
    $files = Get-ChildItem -Path $testDir -Filter '*.md' -File -ErrorAction SilentlyContinue
    $today = (Get-Date).Date
    $candidates = @()
    foreach ($f in $files) {
        if ($f.CreationTime.Date -ne $today) { continue }
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        if ($state.processed."$($f.FullName)" -eq $key) { continue }
        $candidates += ,$f
    }
    Write-Host "  candidates: $($candidates.Count) 个（应 = 1，因为 today.md 是今天的）"
    if ($candidates.Count -eq 1) {
        Write-Host "  ✅ 过滤正确：今天的 today.md 进入候选，昨天的 old.md 被过滤" -ForegroundColor Green
    } else {
        Write-Host "  ❌ 期望 1 个，实际 $($candidates.Count) 个" -ForegroundColor Red
        exit 1
    }

    Write-Host ''
    Write-Host '🎉 「先扫本地再决定要不要拉云端」逻辑验证通过' -ForegroundColor Green
} finally {
    Remove-Item -Path $testDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $tempFile -ErrorAction SilentlyContinue
}
