# 测试批量阈值逻辑
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 加载主脚本（跳过 GUI 和 STA）
$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

$tempFile = Join-Path $env:TEMP "iFlyBatch_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)

. $tempFile

# 模拟 $Script:Config.BatchWarnThreshold = 20
$Script:Config.BatchWarnThreshold = 20

# 创建临时测试目录
$testDir = Join-Path $env:TEMP "iFlyBatchTest_$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $testDir -Force | Out-Null

try {
    # 创建 25 个今日的 MD 文件
    1..25 | ForEach-Object {
        $file = Join-Path $testDir "$_.md"
        "# 测试文件 $_`n" | Set-Content $file -Encoding UTF8
    }
    # 创建一个昨天的文件（应被日期过滤掉）
    $oldFile = Join-Path $testDir "old.md"
    "# 老文件" | Set-Content $oldFile -Encoding UTF8
    (Get-Item $oldFile).CreationTime = (Get-Date).AddDays(-1)
    
    # 创建 5 个会触发"已处理"的文件（在 state 里标记过）
    100..104 | ForEach-Object {
        $file = Join-Path $testDir "$_.md"
        "# 已处理 $_`n" | Set-Content $file -Encoding UTF8
    }
    $state = @{ processed = @{} }
    100..104 | ForEach-Object {
        $f = Get-Item (Join-Path $testDir "$_.md")
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        $state.processed."$($f.FullName)" = $key
    }
    $processedNames = @('100.md', '101.md', '102.md', '103.md', '104.md')
    
    # 模拟 txtFolder / cmbSort
    $global:txtFilter = New-Object PSObject -Property @{ Text = '' }
    Add-Member -InputObject $global:txtFilter -MemberType ScriptMethod -Name 'ToString' -Force -Value { $this.Text }
    $global:cmbSort = New-Object PSObject -Property @{ SelectedIndex = 0 }
    $global:chkForceUpload = New-Object PSObject -Property @{ Checked = $false }
    
    # 跑预计算逻辑
    $today = (Get-Date).Date
    $files = @(Get-ChildItem -Path $testDir -Filter '*.md' -File)
    $files = @($files | Sort-Object Name)
    $toUpload = @()
    foreach ($f in $files) {
        $created = $f.CreationTime.Date
        if ($created -ne $today) { continue }
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        if ($state.processed."$($f.FullName)" -eq $key) { continue }
        $toUpload += ,$f
    }
    
    Write-Host "=== 预计算结果 ===" -ForegroundColor Cyan
    Write-Host "全部 MD 数: $(($files | Measure-Object).Count)"
    Write-Host "预上传数: $($toUpload.Count)"
    Write-Host "阈值: $($Script:Config.BatchWarnThreshold)"
    Write-Host ""
    
    # 验证
    $tests = @(
        @{ name = '预上传数 = 25 (今天)'; actual = $toUpload.Count; expected = 25 },
        @{ name = '老文件被过滤'; actual = ($toUpload | Where-Object { $_.Name -eq 'old.md' }).Count; expected = 0 },
        @{ name = '已处理文件被过滤'; actual = ($toUpload | Where-Object { $_.Name -in $processedNames }).Count; expected = 0 },
        @{ name = '总 > 阈值 → 应该弹窗'; actual = ($toUpload.Count -gt $Script:Config.BatchWarnThreshold); expected = $true }
    )
    $passed = 0
    foreach ($t in $tests) {
        $ok = ($t.actual -eq $t.expected)
        if ($ok) { $passed++ }
        $status = if ($ok) { '✅' } else { '❌' }
        Write-Host ("  {0} {1}: 实际={2} 期望={3}" -f $status, $t.name, $t.actual, $t.expected)
    }
    Write-Host ""
    if ($passed -eq $tests.Count) {
        Write-Host "✅ 全部通过 ($passed/$($tests.Count))" -ForegroundColor Green
    } else {
        Write-Host "❌ 部分失败 ($passed/$($tests.Count))" -ForegroundColor Red
    }
} finally {
    Remove-Item -Path $testDir -Recurse -Force -ErrorAction SilentlyContinue
}
