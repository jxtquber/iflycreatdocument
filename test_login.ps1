# 测试：实际调一次登录接口，看真实的错误响应
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''
$tempFile = Join-Path $env:TEMP "iFlyLogin_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)

& powershell -NoProfile -ExecutionPolicy Bypass -Command @"
& { . '$tempFile'

Write-Host '=== 测试 1: 用一个空手机号发验证码 ===' -ForegroundColor Cyan
`$resp = Send-LoginCode -Phone ''
Write-Host ('Response: ' + (`$resp | ConvertTo-Json -Depth 3 -Compress))

Write-Host ''
Write-Host '=== 测试 2: 用一个假手机号发验证码 ===' -ForegroundColor Cyan
`$resp = Send-LoginCode -Phone '13900000000'
Write-Host ('Response: ' + (`$resp | ConvertTo-Json -Depth 3 -Compress))

Write-Host ''
Write-Host '=== 测试 3: 用假账号密码登录 ===' -ForegroundColor Cyan
`$resp = Login-ByPassword -Phone '13900000000' -Password 'wrong_password_123'
Write-Host ('Response: ' + (`$resp | ConvertTo-Json -Depth 3 -Compress))

Write-Host ''
Write-Host '=== 测试 4: 看 HTTP 详细信息 ===' -ForegroundColor Cyan
`$headers = @{
    'Content-Type' = 'application/x-www-form-urlencoded; charset=utf-8;'
    'ainoteVersion' = '5.0.0.5'
    'User-Agent' = 'iFlyNoteSync/1.0'
}
`$ts = [string]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
`$nonce = Get-Nonce -Timestamp `$ts
Write-Host 'Common fields:'
Write-Host '  timestamp:' `$ts
Write-Host '  appKey: dxk-pc'
Write-Host '  nonce:' `$nonce

# 不带任何业务参数，只发公共参数
`$signParams = @{ istv='s'; timestamp=`$ts; appKey='dxk-pc'; nonce=`$nonce }
`$sign = Compute-Sign -Params `$signParams
`$form = 'istv=s&timestamp=' + `$ts + '&appKey=dxk-pc&nonce=' + `$nonce + '&sign=' + `$sign
Write-Host 'Form body: ' `$form
try {
    `$r = Invoke-WebRequest -Method Post -Uri 'http://api.iflyink.com/xbew-api/user/dxkLogin' -Headers `$headers -Body `$form -TimeoutSec 15
    Write-Host 'Status:' `$r.StatusCode
    Write-Host 'Body:' `$r.Content.Substring(0, [Math]::Min(500, `$r.Content.Length))
} catch {
    Write-Host ('Error: ' + `$_.Exception.Message)
    if (`$_.Exception.Response) {
        `$stream = `$_.Exception.Response.GetResponseStream()
        `$reader = New-Object System.IO.StreamReader(`$stream)
        Write-Host 'Body:' `$reader.ReadToEnd()
    }
}
}
"@ 2>&1 | Out-String -Width 4096
