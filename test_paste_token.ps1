# 测试 Do-PasteToken 的核心流程（不弹 GUI）
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker  = '# ============== 7. WinForms GUI =============='
$idx     = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

$tempFile = Join-Path $env:TEMP "iFlyPasteToken_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom  = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)
. $tempFile

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding           = [System.Text.Encoding]::UTF8
$Script:PollingFolder     = $null
$Script:PollingTimer      = $null
$Script:LogBox            = $null
$Script:PollingState      = @{}

# === 测试 1: oauth/token 对 userToken 不严格校验（这是已发现的事实） ===
Write-Host '=== 测试 1: oauth/token 端点不严格校验 userToken ===' -ForegroundColor Cyan
$resp = Refresh-AccessToken -Auth '' -UserToken 'fake_token_abc123_invalid'
if ($resp -and $resp.code -eq 200) {
    Write-Host "✅ 已确认: oauth/token 端点对 userToken 不严格（fake token 也能拿到 access_token）" -ForegroundColor Green
    Write-Host "   access_token 形如: $($resp.data.access_token.Substring(0, 30))..." -ForegroundColor Gray
} elseif ($resp -and $resp.code -ne 200) {
    Write-Host "✅ 严格校验: code=$($resp.code) message=$($resp.message)" -ForegroundColor Green
} else {
    Write-Host "❌ 没拿到响应" -ForegroundColor Red
}

# === 测试 2: 业务接口会严校验 userToken ===
Write-Host ''
Write-Host '=== 测试 2: 业务接口 /note/dir/getListAllByUserIdPc 严校验 userToken ===' -ForegroundColor Cyan
$fakeAt = ($resp.data.access_token -replace '^bearer ', '')
$checkResp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/note/dir/getListAllByUserIdPc" -Body @{ userId='99999'; synTime='0' } -Auth $fakeAt -UserToken 'fake_token_abc123_invalid'
if ($checkResp -and $checkResp.code -ne 200) {
    Write-Host "✅ 已确认: 业务接口拒绝 fake token，code=$($checkResp.code) message=$($checkResp.message)" -ForegroundColor Green
    if ($checkResp.code -eq 406) {
        Write-Host "   → 这就是 Do-PasteToken 二次验证要捕获的错误" -ForegroundColor Gray
    }
} else {
    Write-Host "❌ 业务接口居然接受了 fake token" -ForegroundColor Red
}

# === 测试 3: 解析 session.json 字段 ===
Write-Host ''
Write-Host '=== 测试 3: 解析模拟 session.json ===' -ForegroundColor Cyan
$mockJson = @'
{
  "userId": "123456789",
  "userToken": "mock_ut_xxxxxxxxxxxxxx",
  "refreshToken": "mock_rt_yyyyyyy",
  "sn": "mock_sn_zzz",
  "accessToken": "old_at"
}
'@
$mockFile = Join-Path $env:TEMP 'mock_session.json'
[System.IO.File]::WriteAllText($mockFile, $mockJson, [System.Text.UTF8Encoding]::new($true))
$obj = Get-Content $mockFile -Raw -Encoding UTF8 | ConvertFrom-Json
if ($obj.userId -eq '123456789' -and $obj.userToken -eq 'mock_ut_xxxxxxxxxxxxxx') {
    Write-Host '✅ session.json 解析 OK（userId/userToken/refreshToken/sn 都能拿到）' -ForegroundColor Green
} else {
    Write-Host '❌ 解析字段不对' -ForegroundColor Red
}

# === 测试 4: Save-Session / Get-Session 序列化 ===
Write-Host ''
Write-Host '=== 测试 4: Save-Session + Get-Session 序列化 ===' -ForegroundColor Cyan
$mockSession = @{
    userId       = '99999'
    userToken    = 'test_ut'
    refreshToken = 'test_rt'
    sn           = 'test_sn'
    accessToken  = 'test_at_with_bearer_test'
    loginAt      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
}
$bak = $Script:Session
try {
    Save-Session -Session $mockSession
    $loaded = Get-Session
    if ($loaded.userId -eq '99999' -and $loaded.userToken -eq 'test_ut' -and $loaded.accessToken -eq 'test_at_with_bearer_test') {
        Write-Host '✅ Save/Get 序列化字段完整' -ForegroundColor Green
    } else {
        Write-Host '❌ 字段不一致' -ForegroundColor Red
        $loaded | ConvertTo-Json -Depth 3
    }
} finally {
    $Script:Session = $bak
}

# === 测试 5: bearer 前缀处理 ===
Write-Host ''
Write-Host '=== 测试 5: bearer 前缀处理 ===' -ForegroundColor Cyan
$token = 'bearer abc123def456'
if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }
if ($token -eq 'abc123def456') { Write-Host '✅ bearer 前缀正确去除' -ForegroundColor Green }
else { Write-Host '❌ bearer 处理不对' -ForegroundColor Red }

# === 测试 6: 限制已去掉（三个登录函数能真正发出去） ===
Write-Host ''
Write-Host '=== 测试 6: 限制已去掉 - 三个登录函数都真的发 HTTP ===' -ForegroundColor Cyan
$r1 = Send-LoginCode -Phone '13900000000'
if ($r1 -and $r1.code -eq 401) { Write-Host '✅ Send-LoginCode 真发出去了，401 token验证失败（预期）' -ForegroundColor Green }
elseif ($null -eq $r1) { Write-Host '❌ 仍然 return null，限制没去掉？' -ForegroundColor Red }
else { Write-Host "✅ Send-LoginCode 发出去了，code=$($r1.code)" -ForegroundColor Green }
$r2 = Login-ByPassword -Phone '13900000000' -Password 'test'
if ($r2 -and $r2.code -eq 401) { Write-Host '✅ Login-ByPassword 真发出去了，401 token验证失败（预期）' -ForegroundColor Green }
elseif ($null -eq $r2) { Write-Host '❌ 仍然 return null，限制没去掉？' -ForegroundColor Red }
else { Write-Host "✅ Login-ByPassword 发出去了，code=$($r2.code)" -ForegroundColor Green }
$r3 = Login-ByCode -Phone '13900000000' -Code '123456'
if ($r3 -and $r3.code -eq 401) { Write-Host '✅ Login-ByCode 真发出去了，401 token验证失败（预期）' -ForegroundColor Green }
elseif ($null -eq $r3) { Write-Host '❌ 仍然 return null，限制没去掉？' -ForegroundColor Red }
else { Write-Host "✅ Login-ByCode 发出去了，code=$($r3.code)" -ForegroundColor Green }

# === 测试 7: Do-Login 不再弹"首次登录引导" ===
Write-Host ''
Write-Host '=== 测试 7: Do-Login 不再因无 userToken 而拦截 ===' -ForegroundColor Cyan
$Script:Session = $null
# 重新 source 取出 Do-Login 函数体（无法直接跑 GUI，只能通过调用 Login-ByPassword 间接验证）
# 这里验证去掉限制后 Do-Login 里那段 return 已经移除
$raw = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$doLoginIdx = $raw.IndexOf('function Do-Login')
$nextFnIdx  = $raw.IndexOf('function Do-ImportDoxent')
$doLoginBody = $raw.Substring($doLoginIdx, $nextFnIdx - $doLoginIdx)
if ($doLoginBody -notmatch "没有 userToken.*点「导入Doxent」") {
    Write-Host '✅ Do-Login 中"没有 userToken 就弹引导"的强制拦截已移除' -ForegroundColor Green
} else {
    Write-Host '❌ 仍存在强制拦截逻辑' -ForegroundColor Red
}

Write-Host ''
Write-Host '=== 全部测试完成 ===' -ForegroundColor Cyan
