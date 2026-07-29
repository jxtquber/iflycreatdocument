<#
.SYNOPSIS
    iFlyNoteSync - 讯飞读写（Doxent）云笔记同步工具

.DESCRIPTION
    1. 登录讯飞读写（密码 / 短信验证码）
    2. 轮询本地文件夹中的 .md 文件（今天创建）
    3. 在云端"AI每日工作"子文件夹下创建对应笔记
#>

# 强制 STA 模式（WinForms 需要）
if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    Write-Host "请使用 STA 模式运行此脚本 (powershell -STA) 或双击 run.bat" -ForegroundColor Yellow
    exit 1
}

# ============== 1. 全局配置 ==============
$Script:Config = @{
    AppKey       = 'dxk-pc'
    AppSecret    = '2c8e320f948911eca3fafa163ec9'
    PasswordKey  = 'CYS-b8f8'                   # DES 密钥（密码登录用）
    BaseApi      = 'http://api.iflyink.com/xbew-api'
    BaseWeb      = 'http://biji.iflyink.com/xbew-webserver'
    SessionFile  = Join-Path $env:USERPROFILE '.iFlyNoteSync\session.json'
    StateFile    = Join-Path $env:USERPROFILE '.iFlyNoteSync\state.json'   # 轮询状态
    LogFile      = Join-Path $env:USERPROFILE '.iFlyNoteSync\app.log'
    TargetDirName = 'AI每日工作'                 # 云端子文件夹名
    UserAgent    = 'iFlyNoteSync/1.0 (Windows PowerShell)'
    BatchWarnThreshold = 20                       # 单次上传 > 此值时弹窗确认，默认「否」
    SmsFallbackCooldownMinutes = 5                # Token 全失效后自动发码的防重复间隔
}

# ============== 2. 工具函数 ==============
function Write-Log {
    param([string]$Level, [string]$Message)
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    $line = "[$ts] [$Level] $Message"
    try {
        $logDir = Split-Path -Parent $Script:Config.LogFile
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        Add-Content -Path $Script:Config.LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
    # 同步到 UI（如果已就绪）
    if ($Script:LogBox) {
        try {
            $Script:LogBox.Invoke([Action]{ $Script:LogBox.AppendText($line + [Environment]::NewLine) })
        } catch {}
    }
}

function Ensure-DataDir {
    $dir = Split-Path -Parent $Script:Config.SessionFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}

function Get-Nonce {
    param([string]$Timestamp)
    $rand = -join ((1..10) | ForEach-Object { [char[]]('0123456789') | Get-Random })
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Timestamp + $rand)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hash = $md5.ComputeHash($bytes)
    ($hash | ForEach-Object { $_.ToString('x2') }) -join ''
}

function New-CommonSignFields {
    $ts = [string]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    @{
        istv      = 's'
        timestamp = $ts
        appKey    = $Script:Config.AppKey
        nonce     = Get-Nonce -Timestamp $ts
    }
}

function Compute-Sign {
    # 签名：按 key 排序，跳过 sign 和空值，最后拼 secret，SHA-256 大写
    param(
        [Parameter(Mandatory)][hashtable]$Params
    )
    $items = New-Object System.Collections.Generic.List[string]
    foreach ($key in ($Params.Keys | Sort-Object)) {
        if ($key -eq 'sign') { continue }
        $val = $Params[$key]
        if ($null -eq $val -or "$val" -eq '') { continue }
        $items.Add("$key=$val") | Out-Null
    }
    $items.Add("secret=$($Script:Config.AppSecret)") | Out-Null
    $raw = $items -join '&'
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($raw)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash($bytes)
    ($hash | ForEach-Object { $_.ToString('x2') }) -join '' | ForEach-Object { $_.ToUpper() }
}

function Encrypt-Password {
    # DES/ECB/PKCS5Padding
    param([Parameter(Mandatory)][string]$Plain)
    $key = [System.Text.Encoding]::UTF8.GetBytes($Script:Config.PasswordKey)
    $des = [System.Security.Cryptography.DES]::Create()
    $des.Key = $key
    $des.Mode = [System.Security.Cryptography.CipherMode]::ECB
    $des.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $data = [System.Text.Encoding]::UTF8.GetBytes($Plain)
    $enc = $des.CreateEncryptor()
    $bytes = $enc.TransformFinalBlock($data, 0, $data.Length)
    ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
}

function Get-ApiField {
    param(
        [Parameter(Mandatory)]$Response,
        [Parameter(Mandatory)][string[]]$Names
    )
    $containers = @($Response)
    if ($Response.data) {
        $containers += $Response.data
        if ($Response.data.detail) { $containers += $Response.data.detail }
    }
    foreach ($container in $containers) {
        foreach ($name in $Names) {
            $property = $container.PSObject.Properties[$name]
            if ($property -and "$($property.Value)") { return "$($property.Value)" }
        }
    }
    return ''
}

function New-SignedFormBody {
    # 用于普通 urlencoded POST
    param([hashtable]$BusinessParams)
    $all = New-CommonSignFields
    foreach ($k in $BusinessParams.Keys) { $all[$k] = $BusinessParams[$k] }
    $all['sign'] = Compute-Sign -Params $all
    $all
}

function ConvertTo-UrlEncoded {
    param([hashtable]$Params)
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($key in $Params.Keys) {
        $val = "$($Params[$key])"
        $parts.Add("$key=$([System.Web.HttpUtility]::UrlEncode($val))") | Out-Null
    }
    $parts -join '&'
}

# .NET HttpUtility（PowerShell 5.1 内置 .NET 4，需要 System.Web）
Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue

function Test-ButtonOverlap {
    # 检测同一容器内的按钮是否位置重叠（启动时跑一次）
    # 不同 GroupBox/Form 之间的按钮坐标上看可能重叠但视觉上不重叠，所以按 Parent 分组
    $buttons = @(
        $script:btnLogin, $script:btnImport, $script:btnTest, $script:btnSendCode,
        $script:btnBrowse, $script:btnStart, $script:btnStop, $script:btnManual,
        $script:btnFilterTest, $script:btnExport, $script:btnOpenLog, $script:btnClear
    ) | Where-Object { $_ -ne $null }
    $overlaps = @()
    # 按父容器分组
    $groups = $buttons | Group-Object -Property { $_.Parent.Name }
    foreach ($group in $groups) {
        $g = $group.Group
        for ($i = 0; $i -lt $g.Count; $i++) {
            for ($j = $i + 1; $j -lt $g.Count; $j++) {
                $a = $g[$i]
                $b = $g[$j]
                $ax1 = $a.Location.X; $ay1 = $a.Location.Y
                $ax2 = $ax1 + $a.Size.Width; $ay2 = $ay1 + $a.Size.Height
                $bx1 = $b.Location.X; $by1 = $b.Location.Y
                $bx2 = $bx1 + $b.Size.Width; $by2 = $by1 + $b.Size.Height
                # 矩形相交（X*Y 都要交）
                if ($ax1 -lt $bx2 -and $ax2 -gt $bx1 -and $ay1 -lt $by2 -and $ay2 -gt $by1) {
                    $overlaps += "  - [$($group.Name)] [$($a.Text)] 跟 [$($b.Text)] 在 (${ax1},${ay1})-(${ax2},${ay2}) ∩ (${bx1},${by1})-(${bx2},${by2})"
                }
            }
        }
    }
    if ($overlaps.Count -gt 0) {
        Write-Log 'WARN' "⚠️ 检测到 $($overlaps.Count) 处同组按钮重叠：`n$($overlaps -join "`n")"
    } else {
        Write-Log 'INFO' "✅ 按钮位置自检通过（$($buttons.Count) 个按钮，$($groups.Count) 个分组）"
    }
    return ,$overlaps
}

# ============== 3. Session 管理 ==============
function Get-Session {
    Ensure-DataDir
    if (Test-Path $Script:Config.SessionFile) {
        try {
            $raw = Get-Content -Path $Script:Config.SessionFile -Raw -Encoding UTF8
            $obj = $raw | ConvertFrom-Json
            return $obj
        } catch {
            Write-Log 'WARN' "Session 文件解析失败：$_"
        }
    }
    return $null
}

function Save-Session {
    param($Session)
    Ensure-DataDir
    $Session | ConvertTo-Json -Depth 5 | Set-Content -Path $Script:Config.SessionFile -Encoding UTF8
}

function Clear-Session {
    if (Test-Path $Script:Config.SessionFile) {
        Remove-Item -Path $Script:Config.SessionFile -Force
    }
    $Script:Session = $null
}

function Import-DoxentSession {
    # 从 Doxent 桌面端的 offline_info 文件导入 session
    # 解决服务端拒绝重复登录的问题
    $doxentOffline = Join-Path $env:APPDATA 'doxent\offline_info'
    if (-not (Test-Path $doxentOffline)) {
        return @{ ok = $false; msg = "未找到 Doxent 的 offline_info：$doxentOffline" }
    }
    try {
        $raw = Get-Content $doxentOffline -Raw -Encoding UTF8
        $obj = $raw | ConvertFrom-Json
        $userToken   = "$($obj.userToken)"
        $refreshToken = "$($obj.refreshToken)"
        $sn          = "$($obj.sn)"
        $userId      = "$($obj.userId)"
        $oldToken    = "$($obj.token)"  # 旧 access_token（已过期）
        if (-not $userToken -or -not $userId) {
            return @{ ok = $false; msg = "offline_info 内容不完整" }
        }
        # 步骤 1: 先用 userToken 刷 access_token（可能失败因为 userToken 过期）
        $authResp = Refresh-AccessToken -Auth $oldToken -UserToken $userToken
        $newAuth = ''
        if ($authResp -and $authResp.code -eq 200) {
            $newAuth = "$($authResp.data.access_token)"
            if ($newAuth.StartsWith('bearer ')) { $newAuth = $newAuth.Substring(7) }
        }
        # 步骤 2: 验证 userToken 是否还有效（拿个新 access_token 调列目录）
        $userTokenValid = $false
        if ($newAuth) {
            $testResp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/note/dir/getListAllByUserIdPc" -Body @{userId=$userId; synTime='0'} -Auth $newAuth -UserToken $userToken
            if ($testResp -and $testResp.code -eq 200) {
                $userTokenValid = $true
            }
        }
        # 步骤 3: userToken 失效，用 refreshToken 刷一个新的
        if (-not $userTokenValid) {
            Write-Log 'INFO' "userToken 过期，尝试用 refreshToken 刷新..."
            # /user/refreshToken 端点需要 access_token，但 access_token 可能已过期
            # 我们循环几次用刚拿到的（或新一轮的）access_token + 旧 userToken 试
            $tries = 0
            while ($tries -lt 3 -and -not $userTokenValid) {
                $tries++
                if (-not $newAuth) {
                    # 再试一次拿 access_token（用刚刷出来的新 userToken？不对，userToken 失效了）
                    # 这里有个死循环：拿 access_token 要 userToken，刷 userToken 要 access_token
                    # 但实际上 /user/refreshToken 的实际行为可能是：只需要 refreshToken，不需要 access_token
                    break
                }
                $refreshResp = Refresh-UserToken -UserId $userId -RefreshToken $refreshToken -Sn $sn -Auth $newAuth -UserToken $userToken
                if ($refreshResp -and $refreshResp.code -eq 200) {
                    $userToken = "$($refreshResp.data.userToken)"
                    $newRefreshToken = "$($refreshResp.data.refreshToken)"
                    if ($newRefreshToken) { $refreshToken = $newRefreshToken }
                    # 拿新 access_token
                    $authResp = Refresh-AccessToken -Auth $newAuth -UserToken $userToken
                    if ($authResp -and $authResp.code -eq 200) {
                        $newAuth = "$($authResp.data.access_token)"
                        if ($newAuth.StartsWith('bearer ')) { $newAuth = $newAuth.Substring(7) }
                        $testResp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/note/dir/getListAllByUserIdPc" -Body @{userId=$userId; synTime='0'} -Auth $newAuth -UserToken $userToken
                        if ($testResp -and $testResp.code -eq 200) {
                            $userTokenValid = $true
                            break
                        }
                    }
                } else {
                    break
                }
            }
        }
        if (-not $newAuth) {
            return @{ ok = $false; msg = "刷新 access_token 失败：$($authResp.message)" }
        }
        if (-not $userTokenValid) {
            return @{ ok = $false; msg = "userToken 仍无效，可能 refreshToken 也过期了，请重新登录 Doxent 客户端后再试" }
        }
        $Script:Session = @{
            userId      = $userId
            userToken   = $userToken
            refreshToken = $refreshToken
            sn          = $sn
            accessToken = $newAuth
            loginAt     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        }
        Save-Session -Session $Script:Session
        return @{ ok = $true; msg = "已导入 Doxent session（userId=$userId）" }
    } catch {
        return @{ ok = $false; msg = "解析失败：$_" }
    }
}

# ============== 4. API 客户端 ==============
function Invoke-ApiPost {
    # 普通 urlencoded POST
    param(
        [Parameter(Mandatory)][string]$Url,
        [hashtable]$Body = @{},
        [string]$Auth = '',
        [string]$UserToken = '',
        [switch]$BeforeLogin
    )
    $signed = New-SignedFormBody -BusinessParams $Body
    $form = ConvertTo-UrlEncoded -Params $signed

    # 登录端点必须按官方客户端的 postBeforeLogin 行为调用：可以带已有
    # Authorization，但绝不能带 userToken。空凭据也不能变成非法的 "bearer "。
    $authorization = "$Auth".Trim()
    if ($authorization -and -not $authorization.StartsWith('bearer ', [StringComparison]::OrdinalIgnoreCase)) {
        $authorization = "bearer $authorization"
    }

    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    $request = New-Object System.Net.Http.HttpRequestMessage
    $request.Method = [System.Net.Http.HttpMethod]::Post
    $request.RequestUri = New-Object System.Uri $Url
    $request.Content = New-Object System.Net.Http.StringContent($form, [System.Text.Encoding]::UTF8, 'application/x-www-form-urlencoded')
    $request.Headers.TryAddWithoutValidation('User-Agent', $Script:Config.UserAgent) | Out-Null
    if (-not $BeforeLogin) {
        $request.Headers.TryAddWithoutValidation('ainoteVersion', '5.0.0.5') | Out-Null
    }
    if ($authorization) {
        $request.Headers.TryAddWithoutValidation('Authorization', $authorization) | Out-Null
    }
    if (-not $BeforeLogin -and $UserToken) {
        $request.Headers.TryAddWithoutValidation('userToken', $UserToken) | Out-Null
    }

    try {
        $httpResponse = $client.SendAsync($request).Result
        $raw = $httpResponse.Content.ReadAsStringAsync().Result
        try {
            return ($raw | ConvertFrom-Json)
        } catch {
            return [pscustomobject]@{
                code = [int]$httpResponse.StatusCode
                message = if ($raw) { $raw } else { $httpResponse.ReasonPhrase }
                raw = $raw
            }
        }
    } catch {
        Write-Log 'ERROR' "POST $Url 失败：$_"
        return $null
    } finally {
        $request.Dispose()
        $client.Dispose()
    }
}

function Invoke-ApiMultipart {
    # 写笔记的 multipart/form-data 上传
    # 签名规则：只签 appKey/nonce/timestamp + secret（**不**包含 istv，也不包含业务字段）
    # —— 与桌面端 requestData 函数行为一致
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][hashtable]$FormFields,  # 含 file 路径
        [string]$Auth = '',
        [string]$UserToken = ''
    )
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(60)
    $content = New-Object System.Net.Http.MultipartFormDataContent

    # 签名（仅 timestamp + appKey + nonce + secret，**不**含 istv，不含业务字段）
    $ts = [string]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    $signFields = @{
        timestamp = $ts
        appKey    = $Script:Config.AppKey
        nonce     = Get-Nonce -Timestamp $ts
    }
    $signFields['sign'] = Compute-Sign -Params $signFields

    # 业务字段（注意 file 是文件字段，单独加）
    foreach ($k in $FormFields.Keys) {
        if ($k -eq 'file') { continue }
        $v = "$($FormFields[$k])"
        $sc = New-Object System.Net.Http.StringContent $v
        $sc.Headers.ContentDisposition = $null
        $content.Add($sc, $k) | Out-Null
    }

    # 添加签名公共字段（istv / timestamp / appKey / nonce / sign）
    $sc = New-Object System.Net.Http.StringContent 's'
    $sc.Headers.ContentDisposition = $null
    $content.Add($sc, 'istv') | Out-Null
    foreach ($k in 'timestamp','appKey','nonce','sign') {
        $sc = New-Object System.Net.Http.StringContent "$($signFields[$k])"
        $sc.Headers.ContentDisposition = $null
        $content.Add($sc, $k) | Out-Null
    }

    # 添加文件
    if ($FormFields.ContainsKey('file') -and (Test-Path $FormFields['file'])) {
        $filePath = $FormFields['file']
        $fileName = Split-Path -Leaf $filePath
        $fs = [System.IO.File]::OpenRead($filePath)
        $fc = New-Object System.Net.Http.StreamContent $fs
        $fc.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json')
        $content.Add($fc, 'file', $fileName) | Out-Null
    }

    # Headers（v0.15：跟 ArkTS 对齐，Authorization / userToken 无条件发送）
    $req = New-Object System.Net.Http.HttpRequestMessage
    $req.Method = [System.Net.Http.HttpMethod]::Post
    $req.RequestUri = New-Object System.Uri $Url
    $req.Content = $content
    $req.Headers.Add('ainoteVersion', '5.0.0.5') | Out-Null
    $req.Headers.Add('User-Agent', $Script:Config.UserAgent) | Out-Null
    $req.Headers.Add('Authorization', "bearer $Auth") | Out-Null
    $req.Headers.Add('userToken', $UserToken) | Out-Null

    try {
        $resp = $client.SendAsync($req).Result
        $body = $resp.Content.ReadAsStringAsync().Result
        $client.Dispose()
        if ($fs) { $fs.Dispose() }
        try {
            return ($body | ConvertFrom-Json)
        } catch {
            if (-not $resp.IsSuccessStatusCode) {
                Write-Log 'ERROR' "POST $Url HTTP $($resp.StatusCode): $body"
            }
            return [pscustomobject]@{
                code = [int]$resp.StatusCode
                message = if ($body) { $body } else { $resp.ReasonPhrase }
                raw = $body
            }
        }
    } catch {
        Write-Log 'ERROR' "POST $Url 失败：$_"
        $client.Dispose()
        if ($fs) { $fs.Dispose() }
        return $null
    }
}

# --- 登录 ---
function Send-LoginCode {
    # 登录前请求允许携带已有 access_token，但必须清空 userToken。
    # 如果 access_token 过期了，401 -> 自动 refresh -> 重试。
    param([string]$Phone)
    $auth = if ($Script:Session) { $Script:Session.accessToken } else { '' }
    $ut   = if ($Script:Session) { $Script:Session.userToken }   else { '' }
    $body = @{ mobile = $Phone }
    $resp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/common/sms/pushLogin" -Body $body -Auth $auth -UserToken $ut -BeforeLogin
    # 401 → access_token 过期，刷一次再试
    if ($resp -and $resp.code -eq 401) {
        Write-Log 'WARN' "pushLogin 返回 401，尝试刷新 access_token..."
        $newAuth = Refresh-IfPossible
        if ($newAuth) {
            $resp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/common/sms/pushLogin" -Body $body -Auth $newAuth -UserToken $ut -BeforeLogin
        }
    }
    return $resp
}

function Login-ByPassword {
    # 与官方客户端 postBeforeLogin 一致：请求层会强制省略 userToken。
    param([string]$Phone, [string]$Password)
    $auth = if ($Script:Session) { $Script:Session.accessToken } else { '' }
    $ut   = if ($Script:Session) { $Script:Session.userToken }   else { '' }
    $pwd = Encrypt-Password -Plain $Password
    $body = @{ account = $Phone; pwd = $pwd }
    $resp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/user/dxkLogin" -Body $body -Auth $auth -UserToken $ut -BeforeLogin
    if ($resp -and $resp.code -eq 401) {
        Write-Log 'WARN' "dxkLogin 返回 401，尝试刷新 access_token..."
        $newAuth = Refresh-IfPossible
        if ($newAuth) {
            $resp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/user/dxkLogin" -Body $body -Auth $newAuth -UserToken $ut -BeforeLogin
        }
    }
    return $resp
}

function Login-ByCode {
    # 与官方客户端 postBeforeLogin 一致：请求层会强制省略 userToken。
    param([string]$Phone, [string]$Code)
    $auth = if ($Script:Session) { $Script:Session.accessToken } else { '' }
    $ut   = if ($Script:Session) { $Script:Session.userToken }   else { '' }
    $body = @{ account = $Phone; code = $Code }
    $resp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/user/codeLogin" -Body $body -Auth $auth -UserToken $ut -BeforeLogin
    if ($resp -and $resp.code -eq 401) {
        Write-Log 'WARN' "codeLogin 返回 401，尝试刷新 access_token..."
        $newAuth = Refresh-IfPossible
        if ($newAuth) {
            $resp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/user/codeLogin" -Body $body -Auth $newAuth -UserToken $ut -BeforeLogin
        }
    }
    return $resp
}

function Refresh-IfPossible {
    # 用 userToken 调 oauth/token 拿新 access_token，存到 $Script:Session
    if (-not $Script:Session -or -not $Script:Session.userToken) { return $null }
    $authResp = Refresh-AccessToken -Auth '' -UserToken $Script:Session.userToken
    if ($authResp -and $authResp.code -eq 200) {
        $token = Get-ApiField -Response $authResp -Names @('access_token', 'token')
        if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }
        $Script:Session.accessToken = $token
        Save-Session -Session $Script:Session
        Write-Log 'INFO' "✅ access_token 已自动刷新"
        return $token
    } else {
        Write-Log 'ERROR' "❌ 刷新 access_token 失败：$($authResp.message)。userToken 可能也过期了，请点「导入Doxent」重新导入。"
        return $null
    }
}

function Test-ServerReachable {
    # 测试能否连到服务器（不签名，简单 GET 主页）
    try {
        $r = Invoke-WebRequest -Uri $Script:Config.BaseApi -Method Get -TimeoutSec 10 -UseBasicParsing
        Write-Log 'INFO' "✅ 服务器可达：$($r.StatusCode)"
        return $true
    } catch {
        Write-Log 'ERROR' "❌ 服务器不可达：$($_.Exception.Message)"
        return $false
    }
}

function Test-ServerReachable {
    # 测试能否连到服务器（不签名，简单 GET 主页）
    try {
        $r = Invoke-WebRequest -Uri $Script:Config.BaseApi -Method Get -TimeoutSec 10 -UseBasicParsing
        Write-Log 'INFO' "✅ 服务器可达：$($r.StatusCode)"
        return $true
    } catch {
        Write-Log 'ERROR' "❌ 服务器不可达：$($_.Exception.Message)"
        return $false
    }
}

function Refresh-AccessToken {
    param([string]$Auth, [string]$UserToken)
    $url = "$($Script:Config.BaseApi)/auth/oauth/token"
    $headers = @{
        'Content-Type'  = 'application/x-www-form-urlencoded; charset=utf-8;'
        'ainoteVersion' = '5.0.0.5'
        'User-Agent'    = $Script:Config.UserAgent
    }
    if ($Auth)      { $headers['Authorization'] = "bearer $Auth" }
    if ($UserToken) { $headers['userToken']      = $UserToken }
    $signed = New-SignedFormBody -BusinessParams @{}
    $form = ConvertTo-UrlEncoded -Params $signed
    try {
        $resp = Invoke-RestMethod -Method Post -Uri $url -Headers $headers -Body $form -TimeoutSec 30
        return $resp
    } catch {
        Write-Log 'ERROR' "刷新 access_token 失败：$_"
        return $null
    }
}

function Refresh-UserToken {
    param([string]$UserId, [string]$RefreshToken, [string]$Sn, [string]$Auth, [string]$UserToken)
    $body = @{
        userId      = $UserId
        refreshToken = $RefreshToken
        sn          = $Sn
    }
    $resp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/user/refreshToken" -Body $body -Auth $Auth -UserToken $UserToken
    return $resp
}

function Update-SessionAccessToken {
    if (-not $Script:Session -or -not $Script:Session.userToken) { return $false }
    $authResp = Refresh-AccessToken -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
    if (-not $authResp -or $authResp.code -ne 200) { return $false }
    $token = Get-ApiField -Response $authResp -Names @('access_token', 'token')
    $token = $token -replace '(?i)^bearer\s+', ''
    if (-not $token) { return $false }
    $Script:Session.accessToken = $token
    Save-Session -Session $Script:Session
    Write-Log 'INFO' 'access_token 已自动续期'
    return $true
}

function Update-SessionUserToken {
    if (-not $Script:Session -or -not $Script:Session.userId -or
        -not $Script:Session.refreshToken -or -not $Script:Session.sn) { return $false }
    $resp = Refresh-UserToken `
        -UserId $Script:Session.userId `
        -RefreshToken $Script:Session.refreshToken `
        -Sn $Script:Session.sn `
        -Auth $Script:Session.accessToken `
        -UserToken $Script:Session.userToken
    if (-not $resp -or $resp.code -ne 200) { return $false }
    $userToken = Get-ApiField -Response $resp -Names @('userToken')
    if (-not $userToken) { return $false }
    $Script:Session.userToken = $userToken
    $newRefreshToken = Get-ApiField -Response $resp -Names @('refreshToken')
    $newSn = Get-ApiField -Response $resp -Names @('sn')
    if ($newRefreshToken) { $Script:Session.refreshToken = $newRefreshToken }
    if ($newSn) { $Script:Session.sn = $newSn }
    Save-Session -Session $Script:Session
    Write-Log 'INFO' 'userToken 已自动续期'
    return (Update-SessionAccessToken)
}

function Test-AuthFailure {
    param($Response)
    return ($Response -and ($Response.code -eq 401 -or $Response.code -eq 406))
}

function Request-ReauthenticationCode {
    if (-not $Script:Session -or -not $Script:Session.phone) {
        Write-Log 'ERROR' 'Token 已完全失效，但会话中没有手机号，无法自动发送验证码'
        return $false
    }
    $now = Get-Date
    if ($Script:LastReauthSmsAt) {
        $elapsed = $now - $Script:LastReauthSmsAt
        if ($elapsed.TotalMinutes -lt $Script:Config.SmsFallbackCooldownMinutes) {
            Write-Log 'WARN' 'Token 已失效，验证码刚刚发送过，等待用户处理'
            return $false
        }
    }

    # 不携带已经失效的 Authorization/userToken，按首次登录请求发送验证码。
    $resp = Invoke-ApiPost `
        -Url "$($Script:Config.BaseApi)/common/sms/pushLogin" `
        -Body @{ mobile = "$($Script:Session.phone)" } `
        -Auth '' -UserToken '' -BeforeLogin
    if ($resp -and $resp.code -eq 200) {
        $Script:LastReauthSmsAt = $now
        Write-Log 'WARN' "Token 已完全失效，登录验证码已发送到 $($Script:Session.phone)，请在界面选择验证码登录"
        return $true
    }
    Write-Log 'ERROR' "Token 已完全失效，自动发送验证码也失败：$($resp.message)"
    return $false
}

function Invoke-AuthenticatedPost {
    param(
        [Parameter(Mandatory)][string]$Url,
        [hashtable]$Body = @{}
    )
    if (-not $Script:Session) { return $null }
    $resp = Invoke-ApiPost -Url $Url -Body $Body -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
    if (-not (Test-AuthFailure $resp)) { return $resp }

    Write-Log 'WARN' "请求鉴权失败（code=$($resp.code)），正在刷新 access_token..."
    if (Update-SessionAccessToken) {
        $resp = Invoke-ApiPost -Url $Url -Body $Body -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
        if (-not (Test-AuthFailure $resp)) { return $resp }
    }

    Write-Log 'WARN' 'access_token 刷新后仍失败，正在刷新 userToken...'
    if (Update-SessionUserToken) {
        return Invoke-ApiPost -Url $Url -Body $Body -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
    }
    Write-Log 'ERROR' '登录凭据已全部失效，请重新登录'
    Request-ReauthenticationCode | Out-Null
    return $resp
}

function Invoke-AuthenticatedMultipart {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][hashtable]$FormFields
    )
    if (-not $Script:Session) { return $null }
    $resp = Invoke-ApiMultipart -Url $Url -FormFields $FormFields -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
    if (-not (Test-AuthFailure $resp)) { return $resp }
    if (Update-SessionAccessToken) {
        $resp = Invoke-ApiMultipart -Url $Url -FormFields $FormFields -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
        if (-not (Test-AuthFailure $resp)) { return $resp }
    }
    if (Update-SessionUserToken) {
        return Invoke-ApiMultipart -Url $Url -FormFields $FormFields -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
    }
    Write-Log 'ERROR' '上传鉴权失败，登录凭据已全部失效'
    Request-ReauthenticationCode | Out-Null
    return $resp
}

# --- 目录 ---
function Get-AllDirs {
    param([string]$UserId)
    $body = @{
        userId    = $UserId
        orderField = 'create_time'
        orderType  = 'desc'
        synTime   = '0'
    }
    $resp = Invoke-AuthenticatedPost -Url "$($Script:Config.BaseApi)/note/dir/getListAllByUserIdPc" -Body $body
    return $resp
}

function New-Dir {
    param(
        [string]$UserId,
        [string]$DirName,
        [string]$Auth,
        [string]$UserToken
    )
    $tempId = 'local-' + [Guid]::NewGuid().ToString()
    $ts = [string]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    $body = @{
        userId    = $UserId
        dirName   = $DirName
        sort      = '0'
        encrypt   = '0'
        dirId     = ''
        tempId    = $tempId
        createTime = $ts
    }
    $resp = Invoke-AuthenticatedPost -Url "$($Script:Config.BaseApi)/note/dir/updateDir" -Body $body
    return $resp
}

# --- 笔记 ---
function Get-AllNotes {
    param([string]$UserId, [string]$Syntime = '0')
    # 先拿总页数
    $pagesBody = @{
        userId      = $UserId
        syntime     = $Syntime
        supportType = '1,2,10,21,20'
    }
    $pagesResp = Invoke-AuthenticatedPost -Url "$($Script:Config.BaseApi)/note/dxk/getAllNotePages" -Body $pagesBody
    if (-not $pagesResp -or $pagesResp.code -ne 200) { return $null }
    $pages = [int]$pagesResp.data.pages
    $allNotes = @()
    for ($i = 1; $i -le $pages; $i++) {
        $body = @{
            userId      = $UserId
            page        = "$i"
            sn          = $Script:Session.sn
            syntime     = $Syntime
            supportType = '1,2,10,21,20'
        }
        $resp = Invoke-AuthenticatedPost -Url "$($Script:Config.BaseApi)/note/dxk/getAllNoteByPage" -Body $body
        if ($resp -and $resp.code -eq 200 -and $resp.data) {
            $allNotes += $resp.data
        }
    }
    # 用 -NoEnumerate 防止空 array 通过 pipeline 变 null
    Write-Output $allNotes -NoEnumerate
}

function Get-NoteDetail {
    # 拿单条笔记的详细信息（含 noteName）
    # getAllNoteByPage 不返回 noteName，必须逐条拿
    # 注意：Doxent 用的字段是 id（不是 noteId）
    param(
        [string]$UserId,
        [string]$NoteId
    )
    $body = @{
        userId = $UserId
        id     = $NoteId
    }
    $resp = Invoke-AuthenticatedPost -Url "$($Script:Config.BaseApi)/note/dxk/getNoteDetail" -Body $body
    if ($resp -and $resp.code -eq 200 -and $resp.data) {
        return $resp.data
    }
    return $null
}

function Get-FolderNoteMap {
    # 拿云端**指定目录**下所有未删除的笔记，返回 hashtable: noteName -> noteId
    # 用于目录内去重检查（不跨目录）
    # 返回值：$null = API 失败（调用方应中断轮询）；hashtable = 成功（可能为空）
    param(
        [string]$UserId,
        [string]$DirId
    )
    $allNotes = Get-AllNotes -UserId $UserId
    if ($null -eq $allNotes) { return $null }

    # 收集目标目录下未删除的 noteId
    $targetNoteIds = @()
    foreach ($n in $allNotes) {
        if ("$($n.dir)" -ne $DirId) { continue }
        if ("$($n.appDel)" -eq "1") { continue }
        $targetNoteIds += "$($n.noteId)"
    }

    # 对每篇调 getNoteDetail 拿 noteName（getAllNoteByPage 不返回标题）
    $map = @{}
    foreach ($noteId in $targetNoteIds) {
        $detail = Get-NoteDetail -UserId $UserId -NoteId $noteId
        if ($detail) {
            $noteName = "$($detail.noteName)"
            if ($noteName -and -not $map.ContainsKey($noteName)) {
                $map[$noteName] = $noteId
            }
        }
    }
    # 用 NoEnumerate 保留 hashtable 不被 PowerShell 展开
    Write-Output $map -NoEnumerate
}

function New-SmallNote {
    # 调用 /small/parseNoteFileToDxkNoteJson
    param(
        [string]$ContentJsonPath,
        [hashtable]$Meta
    )
    $url = "$($Script:Config.BaseWeb)/small/parseNoteFileToDxkNoteJson?appKey=$($Script:Config.AppKey)"
    $form = @{
        file       = $ContentJsonPath
        noteName   = $Meta.noteName
        noteSN     = $Meta.noteSN
        tempId     = $Meta.tempId
        userId     = $Meta.userId
        version    = $Meta.version
        oldNoteId  = $Meta.oldNoteId
        isNew      = $Meta.isNew
        tag        = $Meta.tag
        createTime = $Meta.createTime
        updateTime = $Meta.updateTime
        summary    = $Meta.summary
        syntime    = $Meta.syntime
        dir        = $Meta.dir
        dirName    = $Meta.dirName
        isTop      = $Meta.isTop
        topTime    = $Meta.topTime
        appDel     = $Meta.appDel
        isEncrypt  = $Meta.isEncrypt
        sn         = $Meta.deviceSN
    }
    $resp = Invoke-AuthenticatedMultipart -Url $url -FormFields $form
    return $resp
}

# ============== 5. MD 转换 ==============
function ConvertTo-NoteContent {
    # 把 .md 文本转成 note content 所需结构
    param(
        [Parameter(Mandatory)][string]$Markdown,
        [Parameter(Mandatory)][string]$NoteName
    )
    # 简单 MD -> HTML
    $html = $Markdown
    # 代码块
    $html = [regex]::Replace($html, '(?ms)```(\w*)\n(.*?)\n```', {
        param($m)
        $lang = $m.Groups[1].Value
        $code = [System.Web.HttpUtility]::HtmlEncode($m.Groups[2].Value)
        return "<pre data-id=""$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())""><code class=""language-$lang"">$code</code></pre>"
    })
    # 标题
    $html = [regex]::Replace($html, '(?m)^######\s+(.+)$', '<h6 data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</h6>')
    $html = [regex]::Replace($html, '(?m)^#####\s+(.+)$',  '<h5 data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</h5>')
    $html = [regex]::Replace($html, '(?m)^####\s+(.+)$',   '<h4 data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</h4>')
    $html = [regex]::Replace($html, '(?m)^###\s+(.+)$',    '<h3 data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</h3>')
    $html = [regex]::Replace($html, '(?m)^##\s+(.+)$',     '<h2 data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</h2>')
    $html = [regex]::Replace($html, '(?m)^#\s+(.+)$',      '<h1 data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</h1>')
    # 引用
    $html = [regex]::Replace($html, '(?m)^>\s+(.+)$', '<blockquote data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</blockquote>')
    # 列表
    $html = [regex]::Replace($html, '(?m)^[-*]\s+(.+)$', '<li data-id="$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())">$1</li>')
    # 段落（空行分隔）
    $paragraphs = $html -split "`n`n"
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in $paragraphs) {
        $p = $p.Trim()
        if (-not $p) { continue }
        if ($p -match '^<(h\d|pre|blockquote|ul|ol|li)') {
            $out.Add($p) | Out-Null
        } else {
            $escaped = [System.Web.HttpUtility]::HtmlEncode($p) -replace "`n", '<br/>'
            $out.Add("<p data-id=""$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"">$escaped</p>") | Out-Null
        }
    }
    $finalHtml = ($out -join "`n")

    # 摘要
    $plain = ($Markdown -replace '`{1,3}.*?`{1,3}', '') -replace '[#*>`]+', '' -replace '\s+', ' '
    $plain = $plain.Trim()
    if ($plain.Length -gt 200) { $plain = $plain.Substring(0, 200) }

    $contentObj = @{
        type        = '1'                                          # RICH type
        contentText = $plain
        html        = $finalHtml
        attachments = @()
        noteVersion = '2'
        pages       = @()
        extContent  = @{}
    }
    return $contentObj
}

# ============== 6. 文件轮询 ==============
function Get-PollingState {
    Ensure-DataDir
    if (Test-Path $Script:Config.StateFile) {
        try {
            $raw = Get-Content -Path $Script:Config.StateFile -Raw -Encoding UTF8
            return ($raw | ConvertFrom-Json)
        } catch {}
    }
    return @{ processed = @{} }
}

function Save-PollingState {
    param($State)
    $State | ConvertTo-Json -Depth 5 | Set-Content -Path $Script:Config.StateFile -Encoding UTF8
}

function Get-TargetDirId {
    # 在云端查找"AI每日工作"目录，不存在则创建
    param([string]$UserId, [string]$Auth, [string]$UserToken)
    $resp = Get-AllDirs -UserId $UserId
    if ($resp -and $resp.code -eq 200 -and $resp.data) {
        $existing = $resp.data | Where-Object { $_.dirName -eq $Script:Config.TargetDirName } | Select-Object -First 1
        if ($existing) { return $existing.dirId }
    }
    # Get-AllDirs 失败的具体原因
    if ($resp -and $resp.code -ne 200) {
        Write-Log 'ERROR' "拉取目录列表失败：$($resp.code) - $($resp.message)。本工具依赖有效 session，请点「导入Doxent」重新拿 token。"
        return $null
    }
    # 目录不存在，尝试创建
    $createResp = New-Dir -UserId $UserId -DirName $Script:Config.TargetDirName -Auth $Auth -UserToken $UserToken
    if ($createResp -and $createResp.code -eq 200) {
        $newId = $createResp.data.dirId
        Write-Log 'INFO' "已创建云端目录 $($Script:Config.TargetDirName) ($newId)"
        return $newId
    }
    Write-Log 'ERROR' "创建云端目录失败：$($createResp.message)。session 可能失效，请点「导入Doxent」重新拿 token。"
    return $null
}

function Process-MarkdownFile {
    param(
        [Parameter(Mandatory)][System.IO.FileInfo]$File,
        [Parameter(Mandatory)][string]$DirId,
        [hashtable]$ExistingNotes = @{},   # noteName -> noteSN，云端已存在的笔记
        [bool]$ForceUpload = $false        # 强制上传（跳过去重）
    )
    $noteName = [System.IO.Path]::GetFileNameWithoutExtension($File.Name)

    # 1. 去重检查：云端已有同名笔记 → 跳过
    if (-not $ForceUpload -and $ExistingNotes.ContainsKey($noteName)) {
        $existingSn = $ExistingNotes[$noteName]
        Write-Log 'INFO' "⏭ 跳过重复笔记 '$noteName'：云端已存在 (noteSN=$existingSn)。如要覆盖请勾选「强制上传」。"
        return "DEDUP:$existingSn"
    }

    $mdText = Get-Content -Path $File.FullName -Raw -Encoding UTF8
    $content = ConvertTo-NoteContent -Markdown $mdText -NoteName $noteName
    $tmpJson = Join-Path $env:TEMP "iFlyNoteSync_$([Guid]::NewGuid().ToString('N')).json"
    $content | ConvertTo-Json -Depth 10 -Compress | Set-Content -Path $tmpJson -Encoding UTF8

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
        summary    = $content.contentText
        syntime    = '0'
        dir        = $DirId
        dirName    = $Script:Config.TargetDirName
        isTop      = '0'
        topTime    = '0'
        appDel     = '0'
        isEncrypt  = '0'
        deviceSN   = "dxk-pc_$($Script:Session.sn)"
    }
    $resp = New-SmallNote -ContentJsonPath $tmpJson -Meta $meta
    Remove-Item -Path $tmpJson -Force -ErrorAction SilentlyContinue
    if ($resp -and $resp.code -eq 200) {
        $newSn = $resp.data.noteSN
        Write-Log 'INFO' "✅ 笔记已创建：$noteName -> $newSn (dirId=$DirId)"
        return $newSn
    } else {
        Write-Log 'ERROR' "❌ 笔记创建失败：$noteName - $($resp.message)"
        return $null
    }
}

function Invoke-FolderPoll {
    # 一次轮询：扫描文件夹，把今天创建的新 .md 转成笔记
    if (-not $Script:Session) { Write-Log 'WARN' "未登录，跳过本次轮询"; return }
    $folder = $Script:PollingFolder
    if (-not $folder -or -not (Test-Path $folder)) {
        Write-Log 'WARN' "轮询目录不存在：$folder"
        return
    }
    $today = (Get-Date).Date
    $state = Get-PollingState
    $dirId = Get-TargetDirId -UserId $Script:Session.userId -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
    if (-not $dirId) { Write-Log 'WARN' "⏭ 拿不到目标目录 ID，跳过本轮"; return }

    # 1. 先扫本地 + 过滤（日期 / 已处理），拿到「未处理过的新文件」候选
    $files = Get-ChildItem -Path $folder -Filter '*.md' -File -ErrorAction SilentlyContinue
    $files = @($files | Where-Object { Test-FileFilter -Name $_.Name })
    # 按用户选择的方式排序
    if ($cmbSort.SelectedIndex -eq 1) {
        $files = @($files | Sort-Object CreationTime)
    } else {
        $files = @($files | Sort-Object Name)
    }

    $candidates = @()    # 日期+未处理 过滤后待上传
    foreach ($f in $files) {
        $created = $f.CreationTime.Date
        if ($created -ne $today) { continue }
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        if ($state.processed."$($f.FullName)" -eq $key) { continue }
        $candidates += ,$f
    }

    # 2. 没有新文件 → 直接跳过本轮，不拉云端
    if ($candidates.Count -eq 0) {
        Write-Log 'INFO' "⏭  本轮无新增文件（已处理过或不是今天创建），跳过云端拉取"
        return
    }
    Write-Log 'INFO' "🔎 本地发现 $($candidates.Count) 个待处理新文件"

    # 3. 拉云端做去重（仅在有候选文件时才拉）
    $existingNotes = @{}
    $forceUpload = $false
    if ($chkForceUpload.Checked) {
        $forceUpload = $true
        Write-Log 'INFO' '⚡ 强制上传模式：跳过云端去重检查'
    } else {
        Write-Log 'INFO' "🔍 拉取云端「$($Script:Config.TargetDirName)」目录笔记做去重检查..."
        try {
            $existingNotes = Get-FolderNoteMap -UserId $Script:Session.userId -DirId $dirId
            if ($null -eq $existingNotes) {
                Write-Log 'ERROR' "❌ 拉取云端笔记失败，无法做去重检查；为避免重复上传，本次轮询中止。请检查网络/session 后重试。"
                return
            }
            Write-Log 'INFO' "   「$($Script:Config.TargetDirName)」目录已有 $($existingNotes.Count) 篇笔记"
        } catch {
            Write-Log 'ERROR' "❌ 拉取云端笔记异常：$_；为避免重复上传，本次轮询中止。"
            return
        }
    }

    # 4. 用云端 map 过滤掉重复。**关键：跳过的也要写 state**，不然文件 mtime 一变
    #    又会被当作"新文件"重复触发拉云端
    $toUpload = @()
    $deduped = 0
    if ($forceUpload) {
        $toUpload = $candidates
    } else {
        foreach ($f in $candidates) {
            $noteName = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
            if ($existingNotes.ContainsKey($noteName)) {
                $existingSn = $existingNotes[$noteName]
                Write-Log 'INFO' "⏭ 跳过重复（云端已有同名）：$($f.Name) → noteName='$noteName' (noteSN=$existingSn)"
                # 写 state，避免下次轮询还把它当新文件
                $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
                $state.processed."$($f.FullName)" = $key
                $deduped++
                continue
            }
            $toUpload += ,$f
        }
        if ($deduped -gt 0) {
            Save-PollingState -State $state
            Write-Log 'INFO' "📌 已把 $deduped 个跳过文件记入 state，下次轮询不再重复拉云端"
        }
    }

    # 批量上限确认：> 20 个文件时弹窗，默认「否」
    if ($toUpload.Count -gt $Script:Config.BatchWarnThreshold) {
        $sample = ($toUpload | Select-Object -First 10 | ForEach-Object { '  - ' + $_.Name }) -join "`n"
        if ($toUpload.Count -gt 10) { $sample += "`n  ... 还有 $($toUpload.Count - 10) 个文件" }
        $msg = "检测到 $($toUpload.Count) 个文件需要上传（阈值 $($Script:Config.BatchWarnThreshold)）。`n`n"
        $msg += "前 10 个：`n$sample`n`n"
        $msg += "⚠️ 大量文件批量上传可能触发服务端限流。`n`n"
        $msg += "【是】继续上传`n"
        $msg += "【否】取消（默认）"
        $result = [System.Windows.Forms.MessageBox]::Show($msg, '批量上传确认', 'YesNo', 'Warning', 'No')
        if ($result -ne 'Yes') {
            Write-Log 'WARN' "用户取消批量上传：$($toUpload.Count) 个文件未处理"
            return
        }
        Write-Log 'INFO' "✅ 用户确认批量上传 $((toUpload.Count)) 个文件"
    }

    # 间隔（秒）
    $noteDelay = [int]$numNoteDelay.Value
    $isFirst = $true
    $deduped = 0
    $uploaded = 0
    foreach ($f in $toUpload) {
        $key = "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        # 笔记间隔：第一个不等，之后每篇之间等
        if (-not $isFirst -and $noteDelay -gt 0) {
            Write-Log 'INFO' "⏱ 等待 ${noteDelay} 秒后继续..."
            Start-Sleep -Seconds $noteDelay
        }
        $isFirst = $false
        $noteName = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
        if (-not $forceUpload -and $existingNotes.ContainsKey($noteName)) {
            # 重复笔记：直接标记为已处理，不调 API（预计算时已过滤，理论上走不到这里）
            $existingSn = $existingNotes[$noteName]
            Write-Log 'INFO' "⏭ 跳过重复：$($f.Name) → 云端已有同名笔记 '$noteName' (noteSN=$existingSn)"
            $state.processed."$($f.FullName)" = $key
            Save-PollingState -State $state
            $deduped++
            continue
        }
        Write-Log 'INFO' "发现今日 MD：$($f.Name)"
        $newSn = Process-MarkdownFile -File $f -DirId $dirId -ExistingNotes $existingNotes -ForceUpload $forceUpload
        if ($newSn) {
            $state.processed."$($f.FullName)" = $key
            Save-PollingState -State $state
            $uploaded++
        }
    }
    if ($deduped -gt 0) {
        Write-Log 'INFO' "📊 本轮：上传 $uploaded 篇，跳过重复 $deduped 篇"
    }
}

# ============== 7. WinForms GUI ==============
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 加载已有 session
$Script:Session = Get-Session
$Script:PollingFolder = ''
$Script:PollingTimer = $null
$Script:LogBox = $null
$Script:TargetDirId = $null

$form = New-Object System.Windows.Forms.Form
$form.Text = 'iFlyNoteSync - 讯飞读写笔记同步'
$form.Size = New-Object System.Drawing.Size(800, 650)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false

# --- 登录区域 ---
$grpLogin = New-Object System.Windows.Forms.GroupBox
$grpLogin.Text = '登录讯飞读写'
$grpLogin.Location = New-Object System.Drawing.Point(12, 12)
$grpLogin.Size = New-Object System.Drawing.Size(780, 150)

$lblPhone = New-Object System.Windows.Forms.Label
$lblPhone.Text = '手机号：'
$lblPhone.Location = New-Object System.Drawing.Point(15, 30)
$lblPhone.AutoSize = $true

$txtPhone = New-Object System.Windows.Forms.TextBox
$txtPhone.Location = New-Object System.Drawing.Point(90, 27)
$txtPhone.Size = New-Object System.Drawing.Size(200, 23)

$optPwd = New-Object System.Windows.Forms.RadioButton
$optPwd.Text = '密码登录'
$optPwd.Location = New-Object System.Drawing.Point(310, 28)
$optPwd.AutoSize = $true
$optPwd.Checked = $true

$optCode = New-Object System.Windows.Forms.RadioButton
$optCode.Text = '验证码登录'
$optCode.Location = New-Object System.Drawing.Point(420, 28)
$optCode.AutoSize = $true

$lblPwd = New-Object System.Windows.Forms.Label
$lblPwd.Text = '密码：'
$lblPwd.Location = New-Object System.Drawing.Point(15, 65)
$lblPwd.AutoSize = $true

$txtPwd = New-Object System.Windows.Forms.TextBox
$txtPwd.Location = New-Object System.Drawing.Point(90, 62)
$txtPwd.Size = New-Object System.Drawing.Size(200, 23)
$txtPwd.UseSystemPasswordChar = $true

$lblCode = New-Object System.Windows.Forms.Label
$lblCode.Text = '验证码：'
$lblCode.Location = New-Object System.Drawing.Point(15, 100)
$lblCode.AutoSize = $true
$lblCode.Visible = $false

$txtCode = New-Object System.Windows.Forms.TextBox
$txtCode.Location = New-Object System.Drawing.Point(90, 97)
$txtCode.Size = New-Object System.Drawing.Size(120, 23)
$txtCode.Visible = $false

$btnSendCode = New-Object System.Windows.Forms.Button
$btnSendCode.Text = '发送验证码'
$btnSendCode.Location = New-Object System.Drawing.Point(220, 95)
$btnSendCode.Size = New-Object System.Drawing.Size(95, 25)
$btnSendCode.Visible = $false

$btnLogin = New-Object System.Windows.Forms.Button
$btnLogin.Text = '登录'
$btnLogin.Location = New-Object System.Drawing.Point(420, 60)
$btnLogin.Size = New-Object System.Drawing.Size(70, 30)
$btnLogin.Enabled = $true

$btnImport = New-Object System.Windows.Forms.Button
$btnImport.Text = '导入Doxent'
$btnImport.Location = New-Object System.Drawing.Point(495, 60)
$btnImport.Size = New-Object System.Drawing.Size(90, 30)
$btnImport.ForeColor = [System.Drawing.Color]::DarkMagenta

$btnPasteToken = New-Object System.Windows.Forms.Button
$btnPasteToken.Text = '粘贴Token'
$btnPasteToken.Location = New-Object System.Drawing.Point(590, 60)
$btnPasteToken.Size = New-Object System.Drawing.Size(80, 30)
$btnPasteToken.ForeColor = [System.Drawing.Color]::DarkOrange
$btnPasteToken.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat

$btnTest = New-Object System.Windows.Forms.Button
$btnTest.Text = '测试连接'
$btnTest.Location = New-Object System.Drawing.Point(675, 60)
$btnTest.Size = New-Object System.Drawing.Size(85, 30)
$btnTest.ForeColor = [System.Drawing.Color]::DarkCyan

# 注销按钮已删除（云端不支持，本地登出没意义；用户直接关应用或用 Doxent 即可）

$lblLoginStatus = New-Object System.Windows.Forms.Label
$lblLoginStatus.Location = New-Object System.Drawing.Point(15, 125)
$lblLoginStatus.AutoSize = $true
$lblLoginStatus.ForeColor = [System.Drawing.Color]::Gray

$grpLogin.Controls.AddRange(@(
    $lblPhone, $txtPhone, $optPwd, $optCode,
    $lblPwd, $txtPwd,
    $lblCode, $txtCode, $btnSendCode,
    $btnLogin, $btnImport, $btnPasteToken, $btnTest, $lblLoginStatus
))

# 模式切换
$optPwd.Add_CheckedChanged({
    $isPwd = $optPwd.Checked
    $lblPwd.Visible = $isPwd
    $txtPwd.Visible = $isPwd
    $lblCode.Visible = -not $isPwd
    $txtCode.Visible = -not $isPwd
    $btnSendCode.Visible = -not $isPwd
})

# --- 轮询区域 ---
$grpPoll = New-Object System.Windows.Forms.GroupBox
$grpPoll.Text = '文件夹轮询'
$grpPoll.Location = New-Object System.Drawing.Point(12, 175)
$grpPoll.Size = New-Object System.Drawing.Size(780, 145)

$lblFolder = New-Object System.Windows.Forms.Label
$lblFolder.Text = '本地目录：'
$lblFolder.Location = New-Object System.Drawing.Point(15, 28)
$lblFolder.AutoSize = $true

$txtFolder = New-Object System.Windows.Forms.TextBox
$txtFolder.Location = New-Object System.Drawing.Point(90, 25)
$txtFolder.Size = New-Object System.Drawing.Size(450, 23)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = '选择...'
$btnBrowse.Location = New-Object System.Drawing.Point(550, 23)
$btnBrowse.Size = New-Object System.Drawing.Size(60, 27)

$lblFilter = New-Object System.Windows.Forms.Label
$lblFilter.Text = '文件过滤：'
$lblFilter.Location = New-Object System.Drawing.Point(15, 58)
$lblFilter.AutoSize = $true

$txtFilter = New-Object System.Windows.Forms.TextBox
$txtFilter.Location = New-Object System.Drawing.Point(90, 55)
$txtFilter.Size = New-Object System.Drawing.Size(380, 23)

$chkRegex = New-Object System.Windows.Forms.CheckBox
$chkRegex.Text = '正则'
$chkRegex.Location = New-Object System.Drawing.Point(478, 56)
$chkRegex.AutoSize = $true

# 用标准 ToolTip 组件挂提示（部分环境 ToolTipText property 不可用）
$tipFilter = New-Object System.Windows.Forms.ToolTip
$tipFilter.SetToolTip($txtFilter, '支持通配符（如 AI*、*日报*）和正则（如 ^AI.*\.md$）。留空 = 全部')
$tipFilter.SetToolTip($chkRegex, '勾选后用正则匹配文件名（默认通配符）')

$btnFilterTest = New-Object System.Windows.Forms.Button
$btnFilterTest.Text = '测试'
$btnFilterTest.Location = New-Object System.Drawing.Point(550, 53)
$btnFilterTest.Size = New-Object System.Drawing.Size(60, 27)

$lblInterval = New-Object System.Windows.Forms.Label
$lblInterval.Text = '轮询(秒)：'
$lblInterval.Location = New-Object System.Drawing.Point(15, 88)
$lblInterval.AutoSize = $true

$numInterval = New-Object System.Windows.Forms.NumericUpDown
$numInterval.Location = New-Object System.Drawing.Point(85, 85)
$numInterval.Size = New-Object System.Drawing.Size(55, 23)
$numInterval.Minimum = 5
$numInterval.Maximum = 3600
$numInterval.Value = 30

$lblNoteDelay = New-Object System.Windows.Forms.Label
$lblNoteDelay.Text = '笔记间隔(秒)：'
$lblNoteDelay.Location = New-Object System.Drawing.Point(150, 88)
$lblNoteDelay.AutoSize = $true

$numNoteDelay = New-Object System.Windows.Forms.NumericUpDown
$numNoteDelay.Location = New-Object System.Drawing.Point(245, 85)
$numNoteDelay.Size = New-Object System.Drawing.Size(50, 23)
$numNoteDelay.Minimum = 0
$numNoteDelay.Maximum = 120
$numNoteDelay.Value = 10   # 默认 10 秒
$tipNoteDelay = New-Object System.Windows.Forms.ToolTip
$tipNoteDelay.SetToolTip($numNoteDelay, '每篇笔记创建后等待的秒数。0 = 不等。默认 10 秒可避免触发服务端限流。')

$lblSort = New-Object System.Windows.Forms.Label
$lblSort.Text = '排序：'
$lblSort.Location = New-Object System.Drawing.Point(305, 88)
$lblSort.AutoSize = $true

$cmbSort = New-Object System.Windows.Forms.ComboBox
$cmbSort.Location = New-Object System.Drawing.Point(345, 85)
$cmbSort.Size = New-Object System.Drawing.Size(80, 23)
$cmbSort.DropDownStyle = 'DropDownList'
[void]$cmbSort.Items.AddRange(@('按文件名', '按创建时间'))
$cmbSort.SelectedIndex = 0
$tipSort = New-Object System.Windows.Forms.ToolTip
$tipSort.SetToolTip($cmbSort, '处理顺序：按文件名（字母序）或按文件创建时间（旧→新）')

$chkForceUpload = New-Object System.Windows.Forms.CheckBox
$chkForceUpload.Text = '强制上传'
$chkForceUpload.Location = New-Object System.Drawing.Point(435, 86)
$chkForceUpload.AutoSize = $true
$tipForce = New-Object System.Windows.Forms.ToolTip
$tipForce.SetToolTip($chkForceUpload, '勾选后忽略云端重复检查，所有 MD 都强制创建新笔记（会跟现有笔记并存）')

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '开始轮询'
$btnStart.Location = New-Object System.Drawing.Point(170, 115)
$btnStart.Size = New-Object System.Drawing.Size(80, 27)
$btnStart.Enabled = $false

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止'
$btnStop.Location = New-Object System.Drawing.Point(260, 115)
$btnStop.Size = New-Object System.Drawing.Size(80, 27)
$btnStop.Enabled = $false

$btnManual = New-Object System.Windows.Forms.Button
$btnManual.Text = '立即扫描'
$btnManual.Location = New-Object System.Drawing.Point(350, 115)
$btnManual.Size = New-Object System.Drawing.Size(80, 27)
$btnManual.Enabled = $false

$grpPoll.Controls.AddRange(@(
    $lblFolder, $txtFolder, $btnBrowse,
    $lblFilter, $txtFilter, $chkRegex, $btnFilterTest,
    $lblInterval, $numInterval, $lblNoteDelay, $numNoteDelay, $lblSort, $cmbSort, $chkForceUpload,
    $btnStart, $btnStop, $btnManual
))

# --- 日志区域 ---
$grpLog = New-Object System.Windows.Forms.GroupBox
$grpLog.Text = '运行日志'
$grpLog.Location = New-Object System.Drawing.Point(12, 328)
$grpLog.Size = New-Object System.Drawing.Size(780, 280)

$Script:LogBox = New-Object System.Windows.Forms.RichTextBox
$Script:LogBox.Location = New-Object System.Drawing.Point(10, 20)
$Script:LogBox.Size = New-Object System.Drawing.Size(660, 220)
$Script:LogBox.ReadOnly = $true
$Script:LogBox.Font = New-Object System.Drawing.Font('Consolas', 9)
$Script:LogBox.BackColor = [System.Drawing.Color]::FromArgb(20, 20, 30)
$Script:LogBox.ForeColor = [System.Drawing.Color]::FromArgb(220, 220, 220)

$btnExport = New-Object System.Windows.Forms.Button
$btnExport.Text = '导出日志'
$btnExport.Location = New-Object System.Drawing.Point(400, 245)
$btnExport.Size = New-Object System.Drawing.Size(80, 25)

$btnOpenLog = New-Object System.Windows.Forms.Button
$btnOpenLog.Text = '打开目录'
$btnOpenLog.Location = New-Object System.Drawing.Point(490, 245)
$btnOpenLog.Size = New-Object System.Drawing.Size(80, 25)

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = '清空日志'
$btnClear.Location = New-Object System.Drawing.Point(580, 245)
$btnClear.Size = New-Object System.Drawing.Size(80, 25)

$grpLog.Controls.AddRange(@($Script:LogBox, $btnExport, $btnOpenLog, $btnClear))

$form.Controls.AddRange(@($grpLogin, $grpPoll, $grpLog))

# ============== 8. 事件处理 ==============
function Update-LoginStatusUI {
    if ($Script:Session) {
        $lblLoginStatus.Text = "✅ 已登录：$($Script:Session.userId) (上次：$($Script:Session.loginAt))"
        $lblLoginStatus.ForeColor = [System.Drawing.Color]::Green
        $btnStart.Enabled = $true
        $btnManual.Enabled = $true
    } else {
        $lblLoginStatus.Text = '未登录'
        $lblLoginStatus.ForeColor = [System.Drawing.Color]::Gray
        $btnLogin.Enabled = $true
        $btnStart.Enabled = $false
        $btnManual.Enabled = $false
    }
    # 已有 session 也允许重新登录或切换账号；仅 Do-Login 执行期间临时禁用。
    $btnLogin.Enabled = $true
}

function Do-Login {
    $phone = $txtPhone.Text.Trim()
    if (-not $phone) { [System.Windows.Forms.MessageBox]::Show('请输入手机号') | Out-Null; return }

    # 登录请求使用独立的登录前请求路径，不依赖已有 userToken。
    $btnLogin.Enabled = $false
    $btnLogin.Text = '登录中...'
    try {
        $resp = $null
        if ($optPwd.Checked) {
            $pwd = $txtPwd.Text
            if (-not $pwd) { [System.Windows.Forms.MessageBox]::Show('请输入密码') | Out-Null; return }
            $resp = Login-ByPassword -Phone $phone -Password $pwd
        } else {
            $code = $txtCode.Text.Trim()
            if (-not $code) { [System.Windows.Forms.MessageBox]::Show('请输入验证码') | Out-Null; return }
            $resp = Login-ByCode -Phone $phone -Code $code
        }
        if (-not $resp -or $resp.code -ne 200) {
            # 打印完整响应方便排查
            $respJson = if ($resp) { $resp | ConvertTo-Json -Depth 5 -Compress } else { '<null: 网络/SDK 失败>' }
            Write-Log 'ERROR' "登录失败响应：$respJson"
            $msg = "登录失败：$($resp.message)`n`n"
            if (-not $resp) {
                $msg = "登录请求未返回响应。`n`n"
                $msg += "可能原因：`n"
                $msg += "1. 网络不通（点「测试连接」验证）`n"
                $msg += "2. PowerShell / .NET 配置问题（新机器环境？）`n"
                $msg += "3. URL 或代理设置不对`n`n"
                $msg += "【诊断】响应：$respJson"
            } elseif ($resp.message -match 'token' -or $resp.code -eq 401 -or $resp.code -eq 406) {
                $msg += "━━━ 原因 ━━━`n"
                $msg += "服务端拒绝了当前登录凭据，或已有 access_token 已过期且刷新失败。`n`n"
                $msg += "请重试账号密码登录；也可以使用验证码登录。`n"
                $msg += "若该账号已登录 Doxent，可用「导入Doxent」恢复会话。"
            } elseif ($resp.message -match '密码' -or $resp.message -match 'password') {
                $msg += "━━━ 可能原因 ━━━`n"
                $msg += "密码错误，或者 DES 加密兼容性问题。`n"
                $msg += "可以试一下「验证码登录」。"
            } else {
                $msg += "请检查网络或联系开发者。`n`n"
                $msg += "【诊断】完整响应：$respJson"
            }
            [System.Windows.Forms.MessageBox]::Show($msg, '登录失败', 'OK', 'Warning') | Out-Null
            return
        }
        $userId = Get-ApiField -Response $resp -Names @('userId', 'id')
        $userToken = Get-ApiField -Response $resp -Names @('userToken')
        $refreshToken = Get-ApiField -Response $resp -Names @('refreshToken')
        $sn = Get-ApiField -Response $resp -Names @('sn')
        if (-not $userId -or -not $userToken) {
            throw '登录接口返回 200，但响应中缺少 userId 或 userToken'
        }
        $Script:Session = @{
            phone       = $phone
            userId      = $userId
            userToken   = $userToken
            refreshToken = $refreshToken
            sn          = $sn
            accessToken = ''
            loginAt     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        }
        # 拿 access_token
        $authResp = Refresh-AccessToken -Auth '' -UserToken $userToken
        if ($authResp -and $authResp.code -eq 200) {
            # 服务端版本不同，access_token 可能位于根节点、data 或 data.detail。
            $token = Get-ApiField -Response $authResp -Names @('access_token', 'token')
            if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }
            $Script:Session.accessToken = $token
        }
        if (-not $Script:Session.accessToken) {
            throw '账号密码校验成功，但获取 access_token 失败'
        }
        Save-Session -Session $Script:Session
        Write-Log 'INFO' "登录成功：userId=$userId"
        Update-LoginStatusUI
    } catch {
        $Script:Session = $null
        Write-Log 'ERROR' "登录处理失败：$($_.Exception.Message)"
        [System.Windows.Forms.MessageBox]::Show("登录失败：$($_.Exception.Message)", '登录失败', 'OK', 'Warning') | Out-Null
    } finally {
        $btnLogin.Text = '登录'
        $btnLogin.Enabled = $true
    }
}

function Do-ImportDoxent {
    Write-Log 'INFO' '正在从 Doxent 导入 session...'
    $result = Import-DoxentSession
    if ($result.ok) {
        Write-Log 'INFO' "✅ $($result.msg)"
        Update-LoginStatusUI
        [System.Windows.Forms.MessageBox]::Show("导入成功！$($result.msg)") | Out-Null
    } else {
        Write-Log 'ERROR' "❌ 导入失败：$($result.msg)"
        [System.Windows.Forms.MessageBox]::Show("导入失败：`n$($result.msg)") | Out-Null
    }
}

function Do-PasteToken {
    # v0.14 新增：从任意来源拿 userToken，不依赖 Doxent
    # 两种入口：① 从另一台机器拷过来的 session.json；② 手动粘贴 userToken + userId
    $choice = [System.Windows.Forms.MessageBox]::Show(
        "选择 userToken 来源：`n`n" +
        "【是】从另一台机器复制 session.json 文件（推荐）`n" +
        "【否】手动粘贴 userToken + userId（适合从手机 App / 网页抓包）`n`n" +
        "userToken 是一长串字母数字，`n" +
        "在另一台已登录的机器上 `%USERPROFILE%\.iFlyNoteSync\session.json` 里能找到。",
        '粘贴Token - 选择来源',
        'YesNoCancel',
        'Question'
    )
    if ($choice -eq 'Cancel') { return }

    $userId       = $null
    $userToken    = $null
    $refreshToken = $null
    $sn           = $null

    if ($choice -eq 'Yes') {
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Filter = 'JSON 文件 (*.json)|*.json|所有文件 (*.*)|*.*'
        $dlg.Title = '选择 session.json'
        if ($dlg.ShowDialog() -ne 'OK') { return }
        try {
            $obj = Get-Content $dlg.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
            $userId       = "$($obj.userId)"
            $userToken    = "$($obj.userToken)"
            $refreshToken = "$($obj.refreshToken)"
            $sn           = "$($obj.sn)"
        } catch {
            [System.Windows.Forms.MessageBox]::Show("解析 session.json 失败：`n$_", '粘贴Token', 'OK', 'Warning') | Out-Null
            return
        }
    } else {
        Add-Type -AssemblyName Microsoft.VisualBasic
        $userToken = [Microsoft.VisualBasic.Interaction]::InputBox(
            '粘贴 userToken（一长串字母数字）',
            '粘贴Token',
            ''
        ).Trim()
        if (-not $userToken) { return }
        $userId = [Microsoft.VisualBasic.Interaction]::InputBox(
            '粘贴 userId（纯数字）',
            '粘贴Token',
            ''
        ).Trim()
        if (-not $userId) { return }
    }

    if (-not $userToken) {
        [System.Windows.Forms.MessageBox]::Show('userToken 不能为空', '粘贴Token', 'OK', 'Warning') | Out-Null
        return
    }
    if (-not $userId) {
        [System.Windows.Forms.MessageBox]::Show('userId 不能为空', '粘贴Token', 'OK', 'Warning') | Out-Null
        return
    }

    # 验证 userToken 有效性
    # 关键发现：/auth/oauth/token 端点对 userToken 不严格校验（fake token 也能换 access_token），
    # 但 /note/dir/getListAllByUserIdPc 业务接口会严校验。所以拿完 access_token 必须再调一次业务接口确认。
    Write-Log 'INFO' '正在验证 userToken 有效性...'
    $authResp = Refresh-AccessToken -Auth '' -UserToken $userToken
    if (-not $authResp -or $authResp.code -ne 200) {
        $err = if ($authResp) { $authResp.message } else { '网络失败' }
        $msg = "userToken 验证失败：$err`n`n" +
               "可能原因：`n" +
               "1. userToken 抄错了（注意大小写、没空格）`n" +
               "2. userToken 已过期（云端会定期失效，需要从已登录的设备重新拿）`n" +
               "3. 网络问题（点「测试连接」验证）"
        Write-Log 'ERROR' "❌ 粘贴Token 验证失败：$err"
        [System.Windows.Forms.MessageBox]::Show($msg, '粘贴Token', 'OK', 'Warning') | Out-Null
        return
    }
    $token = "$($authResp.data.access_token)"
    if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }

    # 业务接口二次确认：拿这个 access_token + userToken 调一次列目录
    # 200 = 成功；406 "无效的userToken" = userToken 假或 userId 不匹配；其他 = 异常
    $checkResp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/note/dir/getListAllByUserIdPc" -Body @{ userId = $userId; synTime = '0' } -Auth $token -UserToken $userToken
    if (-not $checkResp -or $checkResp.code -ne 200) {
        $err = if ($checkResp) { $checkResp.message } else { '网络失败' }
        $msg = "userToken 通过 oauth/token 但业务接口拒绝：$err`n`n" +
               "最可能原因：userToken 抄错了，或者跟 userId 不匹配（userToken 必须用同一账号的）。`n`n" +
               "请确认：userToken 和 userId 是**同一账号**的。"
        Write-Log 'ERROR' "❌ 业务接口验证失败：$err"
        [System.Windows.Forms.MessageBox]::Show($msg, '粘贴Token', 'OK', 'Warning') | Out-Null
        return
    }

    $Script:Session = @{
        userId       = $userId
        userToken    = $userToken
        refreshToken = $refreshToken
        sn           = $sn
        accessToken  = $token
        loginAt      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    }
    Save-Session -Session $Script:Session
    Write-Log 'INFO' "✅ Token 导入成功：userId=$userId"
    Update-LoginStatusUI
    [System.Windows.Forms.MessageBox]::Show(
        "✅ Token 导入成功！`n`nuserId = $userId`naccessToken 已自动获取`n`n下次启动会自动续期。`n现在你也能用密码/验证码登录其他账号了。",
        '粘贴Token',
        'OK',
        'Information'
    ) | Out-Null
}

function Do-TestSession {
    # 验证当前 session 是否还有效
    if (-not $Script:Session) {
        [System.Windows.Forms.MessageBox]::Show('没有保存的 session，请先登录或导入 Doxent') | Out-Null
        return
    }
    $btnTest.Enabled = $false
    $btnTest.Text = '测试中...'
    try {
        Write-Log 'INFO' "测试 session：userId=$($Script:Session.userId)"
        # 先刷 access_token
        $authResp = Refresh-AccessToken -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
        if ($authResp -and $authResp.code -eq 200) {
            $token = Get-ApiField -Response $authResp -Names @('access_token', 'token')
            if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }
            $Script:Session.accessToken = $token
            Save-Session -Session $Script:Session
        } else {
            # access_token 拿不到，尝试刷 userToken
            Write-Log 'WARN' "access_token 刷新失败：$($authResp.message)，尝试刷 userToken..."
            $refreshResp = Refresh-UserToken -UserId $Script:Session.userId -RefreshToken $Script:Session.refreshToken -Sn $Script:Session.sn -Auth '' -UserToken $Script:Session.userToken
            if ($refreshResp -and $refreshResp.code -eq 200) {
                $Script:Session.userToken = "$($refreshResp.data.userToken)"
                if ("$($refreshResp.data.refreshToken)") { $Script:Session.refreshToken = "$($refreshResp.data.refreshToken)" }
                $authResp = Refresh-AccessToken -Auth '' -UserToken $Script:Session.userToken
                if ($authResp -and $authResp.code -eq 200) {
                    $token = "$($authResp.data.access_token)"
                    if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }
                    $Script:Session.accessToken = $token
                    Save-Session -Session $Script:Session
                }
            }
        }
        if (-not $Script:Session.accessToken) {
            Write-Log 'ERROR' '❌ session 已失效，请重新登录或导入 Doxent'
            [System.Windows.Forms.MessageBox]::Show('session 已失效，请重新登录或导入 Doxent') | Out-Null
            return
        }
        # 实际跑一个 API 调用确认
        $testResp = Invoke-ApiPost -Url "$($Script:Config.BaseApi)/note/dir/getListAllByUserIdPc" -Body @{
            userId    = $Script:Session.userId
            orderField = 'create_time'
            orderType  = 'desc'
            synTime   = '0'
        } -Auth $Script:Session.accessToken -UserToken $Script:Session.userToken
        if ($testResp -and $testResp.code -eq 200) {
            $dirCount = 0
            if ($testResp.data) { $dirCount = $testResp.data.Count }
            Write-Log 'INFO' "✅ session 有效！云端有 $dirCount 个目录"
            [System.Windows.Forms.MessageBox]::Show("✅ session 有效！`n云端共 $dirCount 个目录") | Out-Null
        } else {
            Write-Log 'ERROR' "❌ session 测试失败：$($testResp.message)"
            [System.Windows.Forms.MessageBox]::Show("session 测试失败：$($testResp.message)") | Out-Null
        }
    } finally {
        $btnTest.Text = '测试连接'
        $btnTest.Enabled = $true
    }
}

function Do-ExportLogs {
    # 导出运行日志到文件
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter = '日志文件 (*.log)|*.log|文本文件 (*.txt)|*.txt|所有文件 (*.*)|*.*'
    $dlg.FileName = "iFlyNoteSync_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
    $dlg.InitialDirectory = $env:USERPROFILE
    if ($dlg.ShowDialog() -ne 'OK') { return }
    $path = $dlg.FileName
    try {
        $content = $Script:LogBox.Text
        # 加上文件头
        $header = "iFlyNoteSync 导出的日志`n导出时间: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')`n"
        $header += "userId: $($Script:Session.userId)`n"
        $header += "accessToken: $($Script:Session.accessToken.Substring(0, 20))...`n"
        $header += "-" * 60 + "`n`n"
        $content = $header + $content
        [System.IO.File]::WriteAllText($path, $content, [System.Text.Encoding]::UTF8)
        Write-Log 'INFO' "日志已导出到：$path"
        $result = [System.Windows.Forms.MessageBox]::Show("日志已导出到：`n$path`n`n是否打开所在文件夹？", '导出成功', 'YesNo', 'Information')
        if ($result -eq 'Yes') {
            Start-Process explorer.exe "/select,`"$path`""
        }
    } catch {
        Write-Log 'ERROR' "导出日志失败：$_"
        [System.Windows.Forms.MessageBox]::Show("导出失败：$_") | Out-Null
    }
}

function Do-OpenLogDir {
    $dir = Split-Path -Parent $Script:Config.LogFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Start-Process explorer.exe $dir
}

function Test-FileFilter {
    # 返回 true 表示文件名匹配过滤器
    param([string]$Name)
    $filter = $txtFilter.Text.Trim()
    if (-not $filter) { return $true }
    if ($chkRegex.Checked) {
        try { return [regex]::IsMatch($Name, $filter) } catch { return $true }
    } else {
        # 通配符匹配（-like 运算符）
        return $Name -like $filter
    }
}

function Do-TestFilter {
    # 测一下当前过滤器能匹配到哪些文件
    $folder = $Script:PollingFolder
    if (-not $folder -or -not (Test-Path $folder)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择有效目录') | Out-Null
        return
    }
    $filter = $txtFilter.Text.Trim()
    if (-not $filter) {
        Write-Log 'INFO' "当前无过滤器，将处理所有 .md 文件"
        return
    }
    $allFiles = @(Get-ChildItem -Path $folder -Filter '*.md' -File -ErrorAction SilentlyContinue)
    $matched = @($allFiles | Where-Object { Test-FileFilter -Name $_.Name })
    $mode = if ($chkRegex.Checked) { '正则' } else { '通配符' }
    Write-Log 'INFO' "过滤器 [$filter] ($mode)：匹配 $(${$matched.Count}) / ${$allFiles.Count} 个 .md 文件"
    if ($matched.Count -gt 0) {
        $sample = ($matched | Select-Object -First 5 | ForEach-Object { $_.Name }) -join ', '
        Write-Log 'INFO' "  示例：$sample"
    }
    [System.Windows.Forms.MessageBox]::Show("$($matched.Count) / $($allFiles.Count) 个 .md 文件匹配`n`n示例：`n$($matched | Select-Object -First 10 | ForEach-Object { $_.Name } -join \"`n\")") | Out-Null
}

function Do-SendCode {
    $phone = $txtPhone.Text.Trim()
    if (-not $phone) { [System.Windows.Forms.MessageBox]::Show('请输入手机号') | Out-Null; return }

    # 同样：没 userToken 时引导
    if (-not $Script:Session -or -not $Script:Session.userToken) {
        Write-Log 'WARN' '没有 userToken：请先点「导入Doxent」从 Doxent 桌面端拿 session。'
        $msg = "⚠️ 首次发送验证码需要先有 userToken`n`n"
        $msg += "请先点「**导入Doxent**」（在 Doxent 桌面端登录一次后）。`n`n"
        $msg += "导入成功后，发送验证码会 401→自动刷新 access_token→重试，不需要重复登录。"
        [System.Windows.Forms.MessageBox]::Show($msg, '首次登录引导', 'OK', 'Information') | Out-Null
        return
    }

    $resp = Send-LoginCode -Phone $phone
    if ($resp -and $resp.code -eq 200) {
        [System.Windows.Forms.MessageBox]::Show('验证码已发送，请查收短信') | Out-Null
    } else {
        $respJson = if ($resp) { $resp | ConvertTo-Json -Depth 5 -Compress } else { '<null: 网络/SDK 失败>' }
        Write-Log 'ERROR' "发送验证码失败响应：$respJson"
        $msg = "发送失败：$($resp.message)`n`n"
        if (-not $resp) {
            $msg = "发送验证码请求未返回响应。`n`n"
            $msg += "可能原因：`n"
            $msg += "1. 网络不通或被防火墙拦了`n"
            $msg += "2. PowerShell / .NET 配置问题（新机器环境？）`n`n"
            $msg += "【诊断】响应：$respJson"
        } else {
            $msg += "【诊断】完整响应：$respJson"
        }
        [System.Windows.Forms.MessageBox]::Show($msg, '发送验证码失败', 'OK', 'Warning') | Out-Null
    }
}

function Do-Browse {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    if ($txtFolder.Text -and (Test-Path $txtFolder.Text)) {
        $dlg.SelectedPath = $txtFolder.Text
    }
    if ($dlg.ShowDialog() -eq 'OK') {
        $txtFolder.Text = $dlg.SelectedPath
        $Script:PollingFolder = $dlg.SelectedPath
    }
}

function Do-Start {
    $Script:PollingFolder = $txtFolder.Text.Trim()
    if (-not $Script:PollingFolder -or -not (Test-Path $Script:PollingFolder)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择有效目录') | Out-Null
        return
    }
    $Script:PollingTimer = New-Object System.Windows.Forms.Timer
    $Script:PollingTimer.Interval = [int]($numInterval.Value) * 1000
    $Script:PollingTimer.Add_Tick({
        try {
            Invoke-FolderPoll
        } catch {
            Write-Log 'ERROR' "轮询异常：$_"
        }
    })
    $Script:PollingTimer.Start()
    $btnStart.Enabled = $false
    $btnStop.Enabled = $true
    $numInterval.Enabled = $false
    $numNoteDelay.Enabled = $false
    $cmbSort.Enabled = $false
    $chkForceUpload.Enabled = $false
    Write-Log 'INFO' "开始轮询：$Script:PollingFolder (每 $numInterval.Value 秒, 笔记间隔 $($numNoteDelay.Value) 秒)"
    # 立即跑一次
    Invoke-FolderPoll
}

function Do-Stop {
    if ($Script:PollingTimer) {
        $Script:PollingTimer.Stop()
        $Script:PollingTimer.Dispose()
        $Script:PollingTimer = $null
    }
    $btnStart.Enabled = $true
    $btnStop.Enabled = $false
    $numInterval.Enabled = $true
    $numNoteDelay.Enabled = $true
    $cmbSort.Enabled = $true
    $chkForceUpload.Enabled = $true
    Write-Log 'INFO' '轮询已停止'
}

function Do-Manual {
    try { Invoke-FolderPoll } catch { Write-Log 'ERROR' "扫描异常：$_" }
}

$btnLogin.Add_Click({ Do-Login })
$btnImport.Add_Click({ Do-ImportDoxent })
$btnPasteToken.Add_Click({ Do-PasteToken })
$btnTest.Add_Click({ Do-TestSession })
$btnSendCode.Add_Click({ Do-SendCode })
$btnBrowse.Add_Click({ Do-Browse })
$btnStart.Add_Click({ Do-Start })
$btnStop.Add_Click({ Do-Stop })
$btnManual.Add_Click({ Do-Manual })
$btnFilterTest.Add_Click({ Do-TestFilter })
$btnExport.Add_Click({ Do-ExportLogs })
$btnOpenLog.Add_Click({ Do-OpenLogDir })
$btnClear.Add_Click({ $Script:LogBox.Clear() })
$txtFolder.Add_TextChanged({ $Script:PollingFolder = $txtFolder.Text })

# 启动时如果有 session，先验证
function Test-ExistingSession {
    if (-not $Script:Session) { return }
    Write-Log 'INFO' "检测到已保存的 session：userId=$($Script:Session.userId)"
    if (-not $Script:Session.accessToken) {
        $authResp = Refresh-AccessToken -Auth '' -UserToken $Script:Session.userToken
        if ($authResp -and $authResp.code -eq 200) {
            $token = "$($authResp.data.access_token)"
            if ($token.StartsWith('bearer ')) { $token = $token.Substring(7) }
            $Script:Session.accessToken = $token
            Save-Session -Session $Script:Session
        } else {
            Write-Log 'WARN' '已保存的 session 已失效，请重新登录'
            Clear-Session
        }
    }
    Update-LoginStatusUI
}

# 程序关闭时清理
$form.Add_FormClosing({
    if ($Script:PollingTimer) { $Script:PollingTimer.Stop(); $Script:PollingTimer.Dispose() }
    Write-Log 'INFO' '程序退出'
})

# 启动
Ensure-DataDir
Test-ExistingSession
Test-ButtonOverlap   # 自检：按钮位置重叠检测
Write-Log 'INFO' "iFlyNoteSync v0.16 已启动（登录请求已对齐官方客户端 postBeforeLogin）"
[void]$form.ShowDialog()
