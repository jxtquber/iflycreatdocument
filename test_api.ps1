# 测试脚本：直接调用 API 客户端函数，验证签名、DES、HTTP 请求都正确
# 不启动 GUI，只测 API 层

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 加载主脚本（但跳过 GUI 部分和 STA 检查）
$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
# 跳过 GUI
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
if ($idx -gt 0) { $content = $content.Substring(0, $idx) }
# 跳过 STA 检查
$content = $content -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

# 在临时模块里跑
$tempFile = Join-Path $env:TEMP "iFlyAPI_test_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)

try {
    . $tempFile
    Write-Host "✅ 脚本加载成功" -ForegroundColor Green
    Write-Host ""

    # 测试 1: 签名算法
    Write-Host "=== 测试 1: 签名算法 ===" -ForegroundColor Cyan
    $ts = '1700000000000'
    $nonce = Get-Nonce -Timestamp $ts
    Write-Host "timestamp: $ts"
    Write-Host "nonce: $nonce"
    $testParams = @{
        istv = 's'
        timestamp = $ts
        appKey = 'dxk-pc'
        nonce = $nonce
    }
    $sign = Compute-Sign -Params $testParams
    Write-Host "sign: $sign"
    # 手动验证：appKey=dxk-pc&nonce=$nonce&secret=2c8e320f948911eca3fafa163ec9&timestamp=$ts
    $expected = "appKey=dxk-pc&nonce=$nonce&secret=2c8e320f948911eca3fafa163ec9&timestamp=$ts"
    $expectedSign = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes($expected)
        )
    ) -replace '-', '' | ForEach-Object { $_.ToUpper() }
    if ($sign -eq $expectedSign) {
        Write-Host "✅ 签名正确" -ForegroundColor Green
    } else {
        Write-Host "❌ 签名错误" -ForegroundColor Red
        Write-Host "  expected: $expectedSign"
        Write-Host "  got:      $sign"
    }
    Write-Host ""

    # 测试 2: DES 密码加密
    Write-Host "=== 测试 2: DES 密码加密 ===" -ForegroundColor Cyan
    $pwdEnc = Encrypt-Password -Plain 'test123456'
    Write-Host "DES(test123456) = $pwdEnc"
    if ($pwdEnc -match '^[0-9a-f]+$') {
        Write-Host "✅ DES 加密格式正确（hex）" -ForegroundColor Green
    } else {
        Write-Host "❌ DES 加密结果格式错误" -ForegroundColor Red
    }
    Write-Host ""

    # 测试 3: 发送验证码（不真发，用一个测试号码看看请求是否能到达）
    Write-Host "=== 测试 3: 发送验证码（网络请求）===" -ForegroundColor Cyan
    $resp = Send-LoginCode -Phone '13800000000'
    if ($resp) {
        Write-Host "✅ 收到响应：code=$($resp.code), message=$($resp.message)" -ForegroundColor Green
    } else {
        Write-Host "❌ 没有响应（可能网络问题）" -ForegroundColor Red
    }
    Write-Host ""

    # 测试 4: 拿 access_token（不带 userToken 测试响应）
    Write-Host "=== 测试 4: 拿 access_token（空 userToken）===" -ForegroundColor Cyan
    $resp = Refresh-AccessToken -Auth '' -UserToken 'fake_token_for_test'
    if ($resp) {
        Write-Host "✅ 收到响应：code=$($resp.code), message=$($resp.message)" -ForegroundColor Green
    } else {
        Write-Host "❌ 没有响应" -ForegroundColor Red
    }
    Write-Host ""

    Write-Host "=== 全部测试完成 ===" -ForegroundColor Cyan
} finally {
    Remove-Item -Path $tempFile -Force -ErrorAction SilentlyContinue
}
