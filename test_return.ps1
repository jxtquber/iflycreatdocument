function TestNull { return $null }
function TestEmpty { return "" }
function TestNo { return }

$x1 = TestNull
$x2 = TestEmpty
$x3 = TestNo
Write-Host "TestNull (return null): isNull=$($null -eq $x1) isEmpty=$([string]::IsNullOrEmpty($x1)) not=$(-not $x1)"
Write-Host "TestEmpty (return empty): isNull=$($null -eq $x2) isEmpty=$([string]::IsNullOrEmpty($x2)) not=$(-not $x2)"
Write-Host "TestNo (return): isNull=$($null -eq $x3) isEmpty=$([string]::IsNullOrEmpty($x3)) not=$(-not $x3)"

# if 行为
$x = $null
if (-not $x) { Write-Host 'not null is True' } else { Write-Host 'not null is False' }
$x = ''
if (-not $x) { Write-Host 'not empty is True' } else { Write-Host 'not empty is False' }
