# Test-Client.ps1 - offline tests for client/Invoke-SetStaging.ps1 and overlay/StagingClear.ps1
# Run in Windows PowerShell 5.1 (the host Intune uses):
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Client.ps1
# Mocked: registry marker (redirected to a temp folder), dsregcmd, Invoke-RestMethod, Start-Sleep.
# No network call is made. Logs go to a temp folder. Exit code = number of failed checks.
# The Ensure-64Bit check starts the 32-bit PowerShell (SysWOW64) on a copy of that function only.

param([string]$RepoRoot = (Join-Path $PSScriptRoot '..'))
$ErrorActionPreference = 'Continue'
$WorkRoot = Join-Path $env:TEMP 'intune-staging-category-tests'
$Results  = New-Object System.Collections.Generic.List[object]
$RealProgramData  = $env:ProgramData
$RealLocalAppData = $env:LOCALAPPDATA

Add-Type -TypeDefinition @'
public class FakeHttpResponse { public int StatusCode; public FakeHttpResponse(int c) { StatusCode = c; } }
public class FakeHttpException : System.Exception {
    public FakeHttpResponse Response;
    public FakeHttpException(string m, int code) : base(m) { Response = new FakeHttpResponse(code); }
}
'@

# ---------------------------------------------------------------- mocks
function Test-Path { param([Parameter(Position = 0)]$Path, $LiteralPath, $PathType)
    $p = if ($LiteralPath) { $LiteralPath } else { $Path }
    if ("$p" -like 'HKLM:*') { $global:TMarkerPaths.Add("$p"); return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $global:TMarkerDir) }
    Microsoft.PowerShell.Management\Test-Path -LiteralPath $p }
function New-Item { param([Parameter(Position = 0)]$Path, $ItemType, [switch]$Force)
    if ("$Path" -like 'HKLM:*') { $global:TMarkerPaths.Add("$Path"); Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $global:TMarkerDir -Force | Out-Null; return }
    Microsoft.PowerShell.Management\New-Item -Path $Path -ItemType $ItemType -Force:$Force }
function New-ItemProperty { param($LiteralPath, $Name, $Value, $PropertyType, [switch]$Force)
    $global:TMarkerPaths.Add("$LiteralPath")
    if ($global:TMarkerFail) { throw 'Access denied (simulated)' }
    Set-Content -Path (Join-Path $global:TMarkerDir "$Name.txt") -Value $Value }
function Get-ItemProperty { param($LiteralPath, $Name, $ErrorAction)
    $f = Join-Path $global:TMarkerDir "$Name.txt"
    if (Microsoft.PowerShell.Management\Test-Path $f) { $o = New-Object psobject; $o | Add-Member NoteProperty $Name ([int](Get-Content $f)); return $o } }
function dsregcmd.exe { param([Parameter(ValueFromRemainingArguments)]$a)
    if ($global:TNoDsreg) { return @('| Device State |', '     AzureAdJoined : NO') }
    return @('| Device Details |', '             DeviceId : 3F2504E0-4F89-11D3-9A0C-0305E82C3301', '           Thumbprint : ABCDEF') }
function dsregcmd { param([Parameter(ValueFromRemainingArguments)]$a) dsregcmd.exe @a }
function Start-Sleep { param($Seconds) $global:TCalls.Add("sleep $Seconds") }
function Invoke-RestMethod { param($Method, $Uri, $ContentType, $Body, $ErrorAction, $TimeoutSec)
    $global:TCalls.Add("IRM timeout=$(if ($PSBoundParameters.ContainsKey('TimeoutSec')) { $TimeoutSec } else { 'none' }) body=$Body")
    switch ($global:TIrmMode) {
        'noresponse' { throw (New-Object System.Net.WebException 'The remote name could not be resolved: example.invalid') }
        'http400'    { throw (New-Object FakeHttpException 'The remote server returned an error: (400) Bad Request.', 400) }
    }
    return [pscustomobject]@{ JobIds = @('job-123') } }

function Reset-State([string]$Name) {
    $work = Join-Path $WorkRoot $Name
    if (Microsoft.PowerShell.Management\Test-Path $work) { Remove-Item $work -Recurse -Force }
    Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $work | Out-Null
    $env:ProgramData = $work; $env:LOCALAPPDATA = $work
    $global:TMarkerDir   = Join-Path $work 'marker'
    $global:TMarkerPaths = New-Object System.Collections.Generic.List[string]
    $global:TCalls       = New-Object System.Collections.Generic.List[string]
    $global:TIrmMode = 'ok'; $global:TNoDsreg = $false; $global:TMarkerFail = $false
    return $work
}
function Invoke-Client([string]$Name, [scriptblock]$Setup = {}, [switch]$Placeholder) {
    $work = Reset-State $Name
    & $Setup
    $src = Get-Content (Join-Path $RepoRoot 'client\Invoke-SetStaging.ps1') -Raw
    if (-not $Placeholder) { $src = $src.Replace("'<staging-webhook-url>'", "'https://example.invalid/webhooks?token=FAKE'") }
    $client = Join-Path $work 'Invoke-SetStaging.ps1'
    Set-Content -Path $client -Value $src -Encoding UTF8
    $global:LASTEXITCODE = 0
    try {
        & $client *> $null
        $code = $LASTEXITCODE
    } catch {
        $code = "unhandled throw: $($_.Exception.Message)"
    }
    $log = (Get-Content (Join-Path $work 'Microsoft\IntuneManagementExtension\Logs\*.log') -ErrorAction SilentlyContinue) -join "`n"
    New-Object psobject -Property @{
        Exit = $code; Log = $log; Calls = $global:TCalls.ToArray(); MarkerPaths = $global:TMarkerPaths.ToArray()
        Marker = (Microsoft.PowerShell.Management\Test-Path (Join-Path $global:TMarkerDir 'Invoke-SetStaging.txt'))
    }
}
function Check([string]$Test, [string]$Decision, [bool]$Ok, [string]$Detail = '') {
    $Results.Add((New-Object psobject -Property ([ordered]@{ Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Decision = $Decision; Test = $Test; Detail = $Detail })))
}
function Count($a, [string]$like) { @($a | Where-Object { $_ -like $like }).Count }

# ---------------------------------------------------------------- client
$r = Invoke-Client 'Success'
Check 'Webhook OK: exit 0, marker written, one call with -TimeoutSec 20' 'B6' ($r.Exit -eq 0 -and $r.Marker -and (Count $r.Calls 'IRM timeout=20 *') -eq 1) "exit $($r.Exit)"
Check 'Marker path is only HKLM:\Software\IntuneStagingCategory (registry and log)' 'B9' ((@($r.MarkerPaths | Where-Object { $_ -ne 'HKLM:\Software\IntuneStagingCategory' }).Count -eq 0) -and $r.MarkerPaths.Count -gt 0 -and $r.Log -match 'Marker written: HKLM:\\Software\\IntuneStagingCategory value') ($r.MarkerPaths | Select-Object -Unique) -join ','

$r = Invoke-Client 'Placeholder' -Placeholder
Check 'Placeholder URL: exit 1, no call, no marker' 'base' ($r.Exit -eq 1 -and $r.Calls.Count -eq 0 -and -not $r.Marker) "exit $($r.Exit)"

$r = Invoke-Client 'MarkerPresent' { Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $global:TMarkerDir -Force | Out-Null; Set-Content (Join-Path $global:TMarkerDir 'Invoke-SetStaging.txt') 1 }
Check 'Marker present: exit 0, no call' 'base' ($r.Exit -eq 0 -and $r.Calls.Count -eq 0) "exit $($r.Exit)"

$r = Invoke-Client 'Unreachable' { $global:TIrmMode = 'noresponse' }
Check 'Webhook unreachable: 3 attempts, 15 s pause twice, -TimeoutSec 20' 'B6' ((Count $r.Calls 'IRM timeout=20 *') -eq 3 -and (Count $r.Calls 'sleep 15') -eq 2 -and $r.Calls.Count -eq 5) ($r.Calls | ForEach-Object { $_.Split(' ')[0..1] -join ' ' }) -join ' | '
Check 'Fail-open: warning, marker written, exit 0' 'B6' ($r.Exit -eq 0 -and $r.Marker -and $r.Log -match '\[WARNING\].*continuing without Staging') "exit $($r.Exit)"
Check 'No HTTP response is logged as "no HTTP response", never "HTTP 0"' 'B16' ($r.Log -match 'no HTTP response' -and $r.Log -notmatch 'HTTP 0') ''

$r = Invoke-Client 'Http400' { $global:TIrmMode = 'http400' }
Check 'HTTP 400 from the webhook: logged as HTTP 400, fail-open exit 0' 'B6/B16' ($r.Exit -eq 0 -and $r.Log -match 'failed \(HTTP 400\)' -and (Count $r.Calls 'IRM *') -eq 3) "exit $($r.Exit)"

$r = Invoke-Client 'NoEntraId' { $global:TNoDsreg = $true }
Check 'No Entra device ID: call with the computer name, exit 0' 'base' ($r.Exit -eq 0 -and (Count $r.Calls '*"DeviceName":*') -eq 1) "exit $($r.Exit)"

$r = Invoke-Client 'MarkerFail' { $global:TMarkerFail = $true }
Check 'Marker fails after a successful webhook: warning, no throw, exit 0' 'B17' ($r.Exit -eq 0 -and $r.Log -match '\[WARNING\].*Failed writing marker' -and $r.Log -notmatch '\[ERROR\]') "exit $($r.Exit)"

$r = Invoke-Client 'UnreachableAndMarkerFail' { $global:TIrmMode = 'noresponse'; $global:TMarkerFail = $true }
Check 'Webhook unreachable and marker fails: exit 0' 'B6/B17' ($r.Exit -eq 0) "exit $($r.Exit)"

# ---------------------------------------------------------------- overlay Clear functions
$null = Reset-State 'Overlay'
function Log-Info { param($m) $global:TCalls.Add("LOG INFO $m") }
function Log-Warning { param($m) $global:TCalls.Add("LOG WARN $m") }
. (Join-Path $RepoRoot 'overlay\StagingClear.ps1')
$StagingWebhookUrl = 'https://example.invalid/webhooks?token=FAKE'

$out = @(Invoke-StagingClearWebhook)
Check 'Invoke-StagingClearWebhook OK: no output (the webhook response does not leak)' 'B12' ($out.Count -eq 0 -and (Count $global:TCalls 'IRM *') -eq 1) "output count $($out.Count)"
$out = @(Invoke-StagingRecoveryWebhook -Url $StagingWebhookUrl)
Check 'Invoke-StagingRecoveryWebhook OK: returns only $true' 'B12' ($out.Count -eq 1 -and $out[0] -eq $true) "output count $($out.Count)"
Check 'Clear body: Action Clear, DeviceName and EntraDeviceId (lower case), timeout 15' 'base' ((Count $global:TCalls 'IRM timeout=15 body=*"Action":"Clear"*') -eq 2 -and (Count $global:TCalls 'IRM *"EntraDeviceId":"3f2504e0-4f89-11d3-9a0c-0305e82c3301"*') -eq 2 -and (Count $global:TCalls 'IRM *"DeviceName":*') -eq 2) ($global:TCalls -join ' | ')

$null = Reset-State 'OverlayFail'; $global:TIrmMode = 'noresponse'
$out = @(Invoke-StagingClearWebhook)
Check 'Invoke-StagingClearWebhook unreachable: 3 attempts, no output, warning' 'base' ($out.Count -eq 0 -and (Count $global:TCalls 'IRM *') -eq 3 -and (Count $global:TCalls 'LOG WARN Staging webhook did not succeed*') -eq 1) ''
$global:TCalls.Clear()
$out = @(Invoke-StagingRecoveryWebhook -Url $StagingWebhookUrl)
Check 'Invoke-StagingRecoveryWebhook unreachable: 3 attempts 20 s apart, returns only $false' 'base' ($out.Count -eq 1 -and $out[0] -eq $false -and (Count $global:TCalls 'IRM *') -eq 3 -and (Count $global:TCalls 'sleep 20') -eq 2) "output count $($out.Count)"

$null = Reset-State 'OverlayNoUrl'
$StagingWebhookUrl = $null
$out = @(Invoke-StagingClearWebhook)
Check 'No URL: no call, skip logged, no output' 'base' ($global:TCalls.Count -eq 1 -and (Count $global:TCalls 'LOG INFO No StagingWebhook URL configured*') -eq 1 -and $out.Count -eq 0) ''

$null = Reset-State 'OverlayNoEntraId'; $global:TNoDsreg = $true
$StagingWebhookUrl = 'https://example.invalid/webhooks?token=FAKE'
$null = Invoke-StagingClearWebhook
Check 'No Entra device ID: Clear sent with DeviceName only, warning logged' 'base' ((Count $global:TCalls 'IRM *"DeviceName":*') -eq 1 -and (Count $global:TCalls 'LOG WARN EntraDeviceId not found*') -eq 1) ($global:TCalls -join ' | ')

# ---------------------------------------------------------------- Ensure-64Bit from a 32-bit host
$env:ProgramData = $RealProgramData; $env:LOCALAPPDATA = $RealLocalAppData
$wow = Join-Path $env:WINDIR 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'
if (-not [Environment]::Is64BitOperatingSystem -or -not (Microsoft.PowerShell.Management\Test-Path $wow)) {
    Check 'Ensure-64Bit from a 32-bit host (path with a space)' 'B5' $false 'SKIPPED: no 32-bit PowerShell on this machine'
} else {
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path (Join-Path $RepoRoot 'client\Invoke-SetStaging.ps1')), [ref]$tokens, [ref]$errs)
    $fn  = $ast.Find({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Ensure-64Bit' }, $true).Extent.Text
    $dir = Join-Path $WorkRoot 'path with space'
    Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $probe  = Join-Path $dir 'probe result.txt'
    $script = Join-Path $dir 'Ensure 64 test.ps1'
    if (Microsoft.PowerShell.Management\Test-Path $probe) { Remove-Item $probe -Force }
    $body = @"
function Log-Info { param([string]`$Message) Add-Content -LiteralPath '$probe' -Value "INFO `$Message" }
function Log-Error { param([string]`$Message) Add-Content -LiteralPath '$probe' -Value "ERROR `$Message" }
$fn
Ensure-64Bit
Add-Content -LiteralPath '$probe' -Value ("Is64BitProcess=" + [Environment]::Is64BitProcess)
exit 7
"@
    Set-Content -LiteralPath $script -Value $body -Encoding ASCII
    $p = Start-Process -FilePath $wow -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"") -PassThru -WindowStyle Hidden
    $done = $p.WaitForExit(60000)
    $text = if (Microsoft.PowerShell.Management\Test-Path $probe) { (Get-Content -LiteralPath $probe) -join ' | ' } else { '' }
    Check 'Ensure-64Bit from a 32-bit host, script path with spaces: restarts 64-bit, exit code 7 passed through' 'B5' ($done -and $p.ExitCode -eq 7 -and $text -match 'restarting in 64-bit host' -and $text -match 'Is64BitProcess=True' -and $text -notmatch 'Is64BitProcess=False') "exit $($p.ExitCode); $text"
    $code = Get-Content (Join-Path $RepoRoot 'client\Invoke-SetStaging.ps1') -Raw
    Check 'Client uses the direct call, no Start-Process -Wait' 'B5' ($code -notmatch 'Start-Process' -and $code -match '& "\$env:WINDIR\\SysNative\\WindowsPowerShell\\v1\.0\\PowerShell\.exe" @argList') ''
}

# ---------------------------------------------------------------- report
$Results | Format-Table Result, Decision, Test, Detail -AutoSize -Wrap | Out-String -Width 220
$failed = @($Results | Where-Object { $_.Result -eq 'FAIL' }).Count
"Client tests: $($Results.Count) checks, $failed failed"
exit $failed
