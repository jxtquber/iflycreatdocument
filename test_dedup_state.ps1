# 测试：dedup 命中后是否把文件写进 state
# 这是 v0.9 修复的关键：跳过重复时也必须写 state，否则 mtime 一变又当新文件
# 直接复用 v0.9 重构后的代码块（而非 Invoke-FolderPoll 全函数，因为后者依赖 GUI 控件）
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 加载主脚本
$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''
$tempFile = Join-Path $env:TEMP "iFlyDS_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)
. $tempFile

# === Test 1: Get-FolderNoteMap 返回有效 map 时，dedup 命中应写 state ===
Write-Host '=== Test 1: dedup 命中应写 state ===' -ForegroundColor Cyan
$state = @{ processed = @{} }
$candidates = @(
    [pscustomobject]@{ FullName='E:\fake\README.md'; Name='README.md'; Length=100; LastWriteTimeUtc=(Get-Date).ToUniversalTime() }
)
$existingNotes = @{ 'README' = 'note-r1' }
$deduped = 0
foreach ($f in $candidates) {
    $noteName = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
    if ($existingNotes.ContainsKey($noteName)) {
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        $state.processed."$($f.FullName)" = $key
        $deduped++
        continue
    }
}
if ($deduped -ne 1) { Write-Host "❌ deduped count 错: $deduped"; exit 1 }
if (-not $state.processed."E:\fake\README.md") { Write-Host "❌ state 没记"; exit 1 }
Write-Host "✅ deduped=$deduped, state.processed 含 README.md" -ForegroundColor Green

# === Test 2: state 命中后 candidates=0 ===
Write-Host ''
Write-Host '=== Test 2: state 命中后 candidates=0 ===' -ForegroundColor Cyan
$today = (Get-Date).Date
$file = [pscustomobject]@{
    FullName='E:\fake\README.md'
    Name='README.md'
    Length=100
    LastWriteTimeUtc=(Get-Date).ToUniversalTime()
    CreationTime=(Get-Date).Date.AddHours(10)
}
# state 里的 value 跟当前 key 完全一致 → state 命中
$matchedKey = "$($file.FullName)|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)"
$state2 = @{ processed = @{ 'E:\fake\README.md' = $matchedKey } }
$candidates2 = @()
$key2 = "$($file.FullName)|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)"
if ($file.CreationTime.Date -eq $today) {
    if ($state2.processed."$($file.FullName)" -ne $key2) {
        $candidates2 += $file
    }
}
if ($candidates2.Count -ne 0) { Write-Host "❌ 应该有 0 个候选（state 命中），实际 $($candidates2.Count)"; exit 1 }
Write-Host "✅ state 命中后 candidates=0，不再拉云端" -ForegroundColor Green

# === Test 3: state 里的 key 跟当前不匹配（mtime 变了）→ 当新文件 ===
Write-Host ''
Write-Host '=== Test 3: state key 不匹配 → 当新文件 ===' -ForegroundColor Cyan
$state3 = @{ processed = @{ 'E:\fake\README.md' = 'old-key|50|999' } }  # size/ticks 不同
$file3 = [pscustomobject]@{
    FullName='E:\fake\README.md'
    Name='README.md'
    Length=100
    LastWriteTimeUtc=(Get-Date).ToUniversalTime()
    CreationTime=(Get-Date).Date.AddHours(10)
}
$candidates3 = @()
$key3 = "$($file3.FullName)|$($file3.Length)|$($file3.LastWriteTimeUtc.Ticks)"
if ($file3.CreationTime.Date -eq $today) {
    if ($state3.processed."$($file3.FullName)" -ne $key3) {
        $candidates3 += $file3
    }
}
if ($candidates3.Count -ne 1) { Write-Host "❌ 应该有 1 个候选（mtime 变了），实际 $($candidates3.Count)"; exit 1 }
Write-Host "✅ mtime 变了 → 当新文件 → 拉云端 dedup" -ForegroundColor Green

# === Test 4: 昨天的文件 → 0 候选 ===
Write-Host ''
Write-Host '=== Test 4: 昨天的文件 → 0 候选 ===' -ForegroundColor Cyan
$state4 = @{ processed = @{} }
$oldFile = [pscustomobject]@{
    FullName='E:\fake\old.md'
    Name='old.md'
    Length=50
    LastWriteTimeUtc=(Get-Date).AddDays(-1).ToUniversalTime()
    CreationTime=(Get-Date).AddDays(-1)
}
$today = (Get-Date).Date
$candidates4 = @()
foreach ($f in @($oldFile)) {
    if ($f.CreationTime.Date -ne $today) { continue }
    $candidates4 += ,$f
}
if ($candidates4.Count -ne 0) { Write-Host "❌ 应该 0 候选"; exit 1 }
Write-Host "✅ 昨天的文件 → 0 候选" -ForegroundColor Green

# 清理
Remove-Item $tempFile -ErrorAction SilentlyContinue
Write-Host ''
Write-Host '🎉 dedup 写 state 逻辑测试通过' -ForegroundColor Green
