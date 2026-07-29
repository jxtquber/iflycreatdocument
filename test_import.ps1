# 测试从 Doxent offline_info 导入 session
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

$tempFile = Join-Path $env:TEMP "iFlyImport_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)

& powershell -NoProfile -ExecutionPolicy Bypass -Command @"
& { . '$tempFile'
Write-Host '=== 测试 1: 导入 Doxent session ===' -ForegroundColor Cyan
`$result = Import-DoxentSession
if (`$result.ok) {
    Write-Host ('✅ ' + `$result.msg) -ForegroundColor Green
    Write-Host ('   userId: ' + `$Script:Session.userId) -ForegroundColor Green
    Write-Host ('   userToken: ' + `$Script:Session.userToken) -ForegroundColor Green
    Write-Host ('   accessToken: ' + `$Script:Session.accessToken.Substring(0, 20) + '...') -ForegroundColor Green
    Write-Host ('   sn: ' + `$Script:Session.sn) -ForegroundColor Green
    
    Write-Host ''
    Write-Host '=== 测试 2: 用导入的 session 列目录 ===' -ForegroundColor Cyan
    `$dirs = Get-AllDirs -UserId `$Script:Session.userId
    if (`$dirs -and `$dirs.code -eq 200) {
        Write-Host ('✅ 成功获取 ' + `$dirs.data.Count + ' 个目录') -ForegroundColor Green
    } else {
        Write-Host ('❌ 失败：' + (`$dirs | ConvertTo-Json -Depth 3 -Compress)) -ForegroundColor Red
    }
} else {
    Write-Host ('❌ 导入失败：' + `$result.msg) -ForegroundColor Red
}
}
"@ 2>&1 | Out-String -Width 4096
