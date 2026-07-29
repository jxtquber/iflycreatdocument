# 测试 Test-FileFilter 函数
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 加载主脚本（跳过 GUI 部分，但保留 Test-FileFilter 等函数）
$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
# 切到「# ============== 8. 事件处理 ==============」之前
$marker = '# ============== 8. 事件处理 =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

$tempFile = Join-Path $env:TEMP "iFlyFilter_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)

. $tempFile

# 模拟 UI 控件对象
$txtFilter = New-Object PSObject -Property @{ Text = '' }
$chkRegex = New-Object PSObject -Property @{ Checked = $false }

function Test-Match($name, $filter, $isRegex) {
    $script:txtFilter.Text = $filter
    $script:chkRegex.Checked = $isRegex
    return Test-FileFilter -Name $name
}

Write-Host '=== 通配符测试 ===' -ForegroundColor Cyan
$testFiles = @('AI日报.md', '工作日志.md', 'AI笔记.md', '111.md', 'test-AI-1.md', 'readme.MD', 'AI.md')

$filters = @('*', 'AI*', '*AI*', 'AI?.md', '*日报*', '111.md', 'AI[0-9].md')
foreach ($f in $filters) {
    Write-Host ""
    Write-Host "过滤器: [$f]" -ForegroundColor Yellow
    foreach ($file in $testFiles) {
        $matched = Test-Match $file $f $false
        $status = if ($matched) { '✅ 匹配' } else { '   跳过' }
        Write-Host ("  {0,-20} -> {1}" -f $file, $status)
    }
}

Write-Host ""
Write-Host '=== 正则测试 ===' -ForegroundColor Cyan
$regexFilters = @('.*', '^AI.*', '111\.md', '^AI.$', '\d+')
foreach ($f in $regexFilters) {
    Write-Host ""
    Write-Host "正则: [$f]" -ForegroundColor Yellow
    foreach ($file in $testFiles) {
        $matched = Test-Match $file $f $true
        $status = if ($matched) { '✅ 匹配' } else { '   跳过' }
        Write-Host ("  {0,-20} -> {1}" -f $file, $status)
    }
}
