# 测试去重逻辑（Get-FolderNoteMap 目录内去重）
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 加载主脚本（跳过 GUI 和 STA）
$content = Get-Content 'iFlyNoteSync.ps1' -Raw -Encoding UTF8
$marker = '# ============== 7. WinForms GUI =============='
$idx = $content.IndexOf($marker)
$content = $content.Substring(0, $idx) -replace '(?s)# 强制 STA 模式.*?exit 1\s*\}', ''

$tempFile = Join-Path $env:TEMP "iFlyDedup_$([Guid]::NewGuid().ToString('N')).ps1"
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)

. $tempFile

# 准备：模拟已登录
$Script:Session = @{
    userId       = '211013000249619782'
    userToken    = 'fake'
    refreshToken = 'fake'
    sn           = 'nsn6c732d1bfd5140d78cfd00ad1f5187cc'
    accessToken  = 'fake'
}

$targetDir = '1dfa1cd38711472d938b91835b5707d7'   # AI每日工作

# 模拟 Get-AllNotes 返回值（注意：getAllNoteByPage 不返回 noteName，是空的）
function Get-AllNotes {
    param($UserId, $Syntime = '0')
    return @(
        [PSCustomObject]@{ noteId='r-1'; dir=$targetDir;          appDel=0 },
        [PSCustomObject]@{ noteId='r-2'; dir=$targetDir;          appDel=1 },
        [PSCustomObject]@{ noteId='r-3'; dir='other-folder-id';  appDel=0 },
        [PSCustomObject]@{ noteId='r-4'; dir=$targetDir;          appDel=0 }
    )
}

# 模拟 Get-NoteDetail（拿 noteName）
function Get-NoteDetail {
    param($UserId, $NoteId)
    switch ($NoteId) {
        'r-1' { return [pscustomobject]@{ noteName = '已存在' } }
        'r-2' { return [pscustomobject]@{ noteName = '已删除的' } }   # 不会走到这里（appDel=1 已过滤）
        'r-3' { return [pscustomobject]@{ noteName = '其他目录同名' } }   # 不会走到这里（dir 不同已过滤）
        'r-4' { return [pscustomobject]@{ noteName = '本目录未删' } }
        default { return $null }
    }
}

# === 测试 1: Get-FolderNoteMap 目录内过滤 ===
Write-Host '=== 测试 1: Get-FolderNoteMap 目录内去重 ===' -ForegroundColor Cyan
$map = Get-FolderNoteMap -UserId $Script:Session.userId -DirId $targetDir
Write-Host "  map 大小: $($map.Count)"
$map.Keys | ForEach-Object { Write-Host "    - $_ → $($map[$_])" }

# 期望只包含 r-1「已存在」和 r-4「本目录未删」：
#   - r-2 appDel=1 → 过滤
#   - r-3 dir 不同 → 过滤（**关键**：跨目录同名不算重复）
$expected = @('已存在', '本目录未删')
$missing = @($expected | Where-Object { -not $map.ContainsKey($_) })
$extra   = @($map.Keys | Where-Object { $expected -notcontains $_ })
if ($missing.Count -eq 0 -and $extra.Count -eq 0) {
    Write-Host '✅ 正确：仅过滤本目录 + 排除已删除，跨目录同名不被误判' -ForegroundColor Green
} else {
    Write-Host '❌ 错误' -ForegroundColor Red
    if ($missing.Count -gt 0) { Write-Host "  缺少: $($missing -join ', ')" }
    if ($extra.Count   -gt 0) { Write-Host "  多余: $($extra -join ', ')" }
    exit 1
}

# === 测试 2: dedup 决策表 ===
Write-Host ''
Write-Host '=== 测试 2: dedup 决策表 ===' -ForegroundColor Cyan
$cases = @(
    @{ name='已存在.md';         shouldSkip=$true  },  # 云端本目录有
    @{ name='本目录未删.md';     shouldSkip=$true  },  # 云端本目录有
    @{ name='其他目录同名.md';   shouldSkip=$false },  # 跨目录同名 → 允许上传
    @{ name='已删除的.md';       shouldSkip=$false },  # appDel=1 → 允许上传
    @{ name='新笔记.md';         shouldSkip=$false }   # 云端没有
)
$pass = 0
foreach ($c in $cases) {
    $key = $c.name.Replace('.md', '')
    $skip = $map.ContainsKey($key)
    $ok = ($skip -eq $c.shouldSkip)
    if ($ok) { $pass++ }
    $icon = if ($ok) { '✅' } else { '❌' }
    Write-Host ("  {0} {1,-25} 期望跳过={2} 实际={3}" -f $icon, $c.name, $c.shouldSkip, $skip)
}
if ($pass -eq $cases.Count) {
    Write-Host '✅ 全部通过' -ForegroundColor Green
} else {
    Write-Host '❌ 部分失败' -ForegroundColor Red
    exit 1
}

# === 测试 3: 拉取失败返回 null（不是空 hash）===
Write-Host ''
Write-Host '=== 测试 3: 拉取失败 vs 空账号 ===' -ForegroundColor Cyan
function Get-AllNotes { return $null }   # 模拟 API 失败
$mapFail = Get-FolderNoteMap -UserId $Script:Session.userId -DirId $targetDir
if ($null -eq $mapFail) {
    Write-Host '✅ 正确：API 失败时返回 null（调用方应中断轮询）' -ForegroundColor Green
} else {
    Write-Host "❌ 错误：应该返回 null，实际返回: $mapFail" -ForegroundColor Red
    exit 1
}

# 空账号（无笔记）应返回空 hashtable，不为 null
# mock 时用 Write-Output -NoEnumerate 防止 pipeline 把空 array 吞成 null
function Get-AllNotes { Write-Output @() -NoEnumerate }
$mapEmpty = Get-FolderNoteMap -UserId $Script:Session.userId -DirId $targetDir
if ($null -ne $mapEmpty -and $mapEmpty -is [hashtable] -and $mapEmpty.Count -eq 0) {
    Write-Host '✅ 正确：空账号返回空 hashtable（不阻塞，正常上传）' -ForegroundColor Green
} else {
    Write-Host "❌ 错误：空账号应返回空 hashtable，实际 type=$($mapEmpty.GetType().FullName) count=$(@($mapEmpty).Count)" -ForegroundColor Red
    exit 1
}

# 清理
Remove-Item $tempFile -ErrorAction SilentlyContinue
Write-Host ''
Write-Host '🎉 dedup 测试全部通过' -ForegroundColor Green
