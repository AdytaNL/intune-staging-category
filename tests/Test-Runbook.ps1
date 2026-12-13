# Test-Runbook.ps1 - offline tests for runbook/Set-DeviceStaging.ps1 (PowerShell 7)
# Az cmdlets, Invoke-RestMethod and Start-Sleep are mocked: no sign-in, no network, no Graph.
# Run:  pwsh -NoProfile -File .\tests\Test-Runbook.ps1   (optional: -Runbook <path to another copy>)
# Exit code = number of failed checks.

param([string]$Runbook = (Join-Path $PSScriptRoot '..\runbook\Set-DeviceStaging.ps1'))
$ErrorActionPreference = 'Continue'
$StagingId = '11111111-1111-1111-1111-111111111111'
$EmptyId   = '00000000-0000-0000-0000-000000000000'
$script:Results = [System.Collections.Generic.List[object]]::new()

# ---------------------------------------------------------------- mocks
function Disable-AzContextAutosave { param($Scope) }
function Connect-AzAccount { param([switch]$Identity) 'ok' }
function Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = (ConvertTo-SecureString 'fake-token' -AsPlainText -Force) } }
function Start-Sleep { param($Seconds) $global:TSleeps.Add([int]$Seconds) }
function New-HttpError([int]$Code, [int]$RetryAfter = 0) {
    $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]$Code)
    if ($RetryAfter -gt 0) { $resp.Headers.RetryAfter = [System.Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds($RetryAfter)) }
    throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("Response status code does not indicate success: $Code", $resp)
}
function Invoke-RestMethod {
    param($Uri, $Headers, $Method = 'GET', $Body, $ErrorAction, $ContentType)
    $global:TRawUris.Add([string]$Uri)
    $u = [uri]::UnescapeDataString([string]$Uri)
    $global:TCalls.Add([pscustomobject]@{ Method = $Method; Uri = $u; Body = [string]$Body })
    if ($Headers.Authorization -ne 'Bearer fake-token') { throw "bad token header" }
    if ($u -match 'deviceCategories\?') {
        return @{ value = @(@{ id = $StagingId; displayName = 'Staging' }, @{ id = '22222222-2222-2222-2222-222222222222'; displayName = 'Finance' }) }
    }
    return & $global:THandler $u $Method $Body
}
function New-Device($Id = 'md-1', $Name = 'PC-01', $Category = 'Unknown', $EnrolledHoursAgo = 0.1) {
    $enrolled = if ($null -eq $EnrolledHoursAgo) { $null } else { [datetime]::UtcNow.AddHours(-$EnrolledHoursAgo) }
    [pscustomobject]@{ id = $Id; deviceName = $Name; azureADDeviceId = 'aaaaaaaa-0000-0000-0000-000000000001'; deviceCategoryDisplayName = $Category; enrolledDateTime = $enrolled }
}
# Standard handler: list GET -> $global:TDevices, GET by id -> category after clear, PUT -> ok
$DefaultHandler = {
    param($u, $m, $b)
    if ($m -eq 'PUT') { return $null }
    if ($u -match 'managedDevices/[^?/]+\?') { return @{ deviceCategoryDisplayName = $global:TCategoryAfter } }
    return @{ value = @($global:TDevices) }
}

function Invoke-Scenario {
    param([string]$Name, $WebhookData, [scriptblock]$Handler = $DefaultHandler, $Devices = @(), [string]$CategoryAfter = '')
    $global:TCalls    = [System.Collections.Generic.List[object]]::new()
    $global:TRawUris  = [System.Collections.Generic.List[string]]::new()
    $global:TSleeps   = [System.Collections.Generic.List[int]]::new()
    $global:THandler  = $Handler
    $global:TDevices  = $Devices
    $global:TCategoryAfter = $CategoryAfter
    $global:TState    = @{}
    $global:LASTEXITCODE = 0
    # A terminating error that leaves the runbook makes the job Failed in Azure Automation;
    # otherwise the job is Completed (exit codes do not change the job status).
    $out    = [System.Collections.Generic.List[string]]::new()
    $thrown = $null
    try {
        & $Runbook -WebhookData $WebhookData 2>&1 | ForEach-Object { $out.Add("$_") }
    } catch {
        $thrown = $_.Exception.Message
    }
    $run = [pscustomobject]@{
        Name   = $Name
        Exit   = $LASTEXITCODE
        Status = $(if ($null -ne $thrown) { 'Failed' } else { 'Completed' })
        Thrown = $thrown
        Out    = $out -join "`n"
        Puts  = @($global:TCalls | Where-Object Method -eq 'PUT')
        Calls = $global:TCalls.ToArray()
        Raw   = $global:TRawUris.ToArray()
        Sleeps = $global:TSleeps.ToArray()
    }
    $script:Runs.Add($run)
    $run
}
$script:Runs = [System.Collections.Generic.List[object]]::new()
function Check([string]$Test, [string]$Decision, [bool]$Ok, [string]$Detail = '') {
    $script:Results.Add([pscustomobject]@{ Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Decision = $Decision; Test = $Test; Detail = $Detail })
}
function Body([string]$Json) { @{ WebhookName = 'test'; RequestBody = $Json; RequestHeader = @{} } }

# ---------------------------------------------------------------- Set
$r = Invoke-Scenario 'Set-Found' (Body '{"Action":"Set","EntraDeviceId":"aaaaaaaa-0000-0000-0000-000000000001","DeviceName":"PC-01"}') -Devices @(New-Device)
Check 'Set on a new device without category: job Completed, one PUT with Staging on md-1' 'base' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1 -and $r.Puts[0].Uri -like '*managedDevices/md-1/deviceCategory/$ref' -and $r.Puts[0].Body -like "*$StagingId*") "status $($r.Status), PUTs $($r.Puts.Count)"
Check 'Log line from inside Find-ManagedDevice/Set reaches the job output' 'B1' ($r.Out -match 'Managed device found: PC-01 \(id md-1\)' -and $r.Out -match 'Category Staging set on') ''

$r = Invoke-Scenario 'Set-NotFound' (Body '{"Action":"Set","EntraDeviceId":"aaaaaaaa-0000-0000-0000-000000000009","DeviceName":"PC-09"}') -Devices @()
Check 'NotFound: job Failed, clear message, no PUT' 'B1' ($r.Status -eq 'Failed' -and $r.Puts.Count -eq 0 -and $r.Out -match 'Managed device not found in Intune after 20 attempts .* category not changed') "status $($r.Status), PUTs $($r.Puts.Count)"
Check 'NotFound: "not found yet" log lines are visible (20 lookups x 2 filters)' 'B1' (([regex]::Matches($r.Out, 'not found yet')).Count -eq 19 -and @($r.Calls | Where-Object Uri -match 'managedDevices\?').Count -eq 40) ''

$h = { param($u, $m, $b) if ($m -eq 'PUT') { return $null }; $global:TState.n++; if ($global:TState.n -le 4) { @{ value = @() } } else { @{ value = @($global:TDevices) } } }
$r = Invoke-Scenario 'Set-FoundOnAttempt3' (Body '{"Action":"Set","EntraDeviceId":"aaaaaaaa-0000-0000-0000-000000000001","DeviceName":"PC-01"}') -Handler $h -Devices @(New-Device)
Check 'Device appears on lookup attempt 3: job Completed, one PUT on md-1' 'base' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1 -and $r.Puts[0].Uri -like '*md-1/*') "status $($r.Status)"

$r = Invoke-Scenario 'Set-AlreadyStaging' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Devices @(New-Device -Category 'Staging' -EnrolledHoursAgo 30)
Check 'Device already in Staging: job Completed, no PUT' 'B2' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 0) "status $($r.Status)"

$r = Invoke-Scenario 'Set-OldDevice' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Devices @(New-Device -EnrolledHoursAgo 3)
Check 'Device enrolled 3 h ago: Set refused (job Failed, no PUT)' 'B2' ($r.Status -eq 'Failed' -and $r.Puts.Count -eq 0 -and $r.Out -match 'Set refused: .* more than 2 hours ago') "status $($r.Status)"

$r = Invoke-Scenario 'Set-JustInside' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Devices @(New-Device -EnrolledHoursAgo 1.9)
Check 'Device enrolled 1.9 h ago: Set allowed' 'B2' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1) "status $($r.Status)"

$r = Invoke-Scenario 'Set-OtherCategory' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Devices @(New-Device -Category 'Finance')
Check 'Device with another category (Finance): Set refused (job Failed, no PUT)' 'B2' ($r.Status -eq 'Failed' -and $r.Puts.Count -eq 0 -and $r.Out -match "already has category 'Finance'") "status $($r.Status)"

$r = Invoke-Scenario 'Set-EmptyCategory' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Devices @(New-Device -Category '')
Check 'Device with empty category: Set allowed' 'B2' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1) "status $($r.Status)"

$r = Invoke-Scenario 'Set-NoEnrollDate' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Devices @(New-Device -EnrolledHoursAgo $null)
Check 'Device without enrolledDateTime: Set refused' 'B2' ($r.Status -eq 'Failed' -and $r.Puts.Count -eq 0 -and $r.Out -match 'enrollment time .* is unknown') "status $($r.Status)"

$r = Invoke-Scenario 'Set-TwoMatches' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Devices @((New-Device -Id 'md-old' -EnrolledHoursAgo 400), (New-Device -Id 'md-new' -EnrolledHoursAgo 0.2))
Check 'Two matches: most recent enrollment (md-new) gets the PUT; warning visible' 'base' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1 -and $r.Puts[0].Uri -like '*md-new/*' -and $r.Out -match 'Multiple managed devices found \(2\)') "status $($r.Status)"

# ---------------------------------------------------------------- retry (B11)
$h = {
    param($u, $m, $b)
    if ($m -eq 'GET' -and $u -match 'managedDevices\?') { $global:TState.g++; if ($global:TState.g -eq 1) { New-HttpError 429 7 }; return @{ value = @($global:TDevices) } }
    if ($m -eq 'PUT') { $global:TState.p++; if ($global:TState.p -eq 1) { New-HttpError 503 3 }; return $null }
}
$r = Invoke-Scenario 'Set-429-RetryAfter' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Handler $h -Devices @(New-Device)
Check 'GET 429 (Retry-After 7) and PUT 503 (Retry-After 3): waits 7 and 3 s, then succeeds' 'B11' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 2 -and ($r.Sleeps -contains 7) -and ($r.Sleeps -contains 3) -and $r.Out -match 'HTTP 429 on GET' -and $r.Out -match 'HTTP 503 on PUT') "sleeps: $($r.Sleeps -join ',')"

$h = { param($u, $m, $b) if ($m -eq 'GET') { New-HttpError 429 } }
$r = Invoke-Scenario 'Set-Lookup429Always' (Body '{"Action":"Set","EntraDeviceId":"aaaaaaaa-0000-0000-0000-000000000001"}') -Handler $h
Check '429 without Retry-After on every lookup: 3 attempts per lookup, 10 s default wait, job Failed, no PUT' 'B11' ($r.Status -eq 'Failed' -and $r.Puts.Count -eq 0 -and @($r.Calls | Where-Object Uri -match 'managedDevices\?').Count -eq 60 -and ($r.Sleeps -contains 10)) "lookups $(@($r.Calls | Where-Object Uri -match 'managedDevices\?').Count)"

$h = { param($u, $m, $b) if ($m -eq 'PUT') { New-HttpError 400 }; @{ value = @($global:TDevices) } }
$r = Invoke-Scenario 'Set-Put400' (Body '{"Action":"Set","DeviceName":"PC-01"}') -Handler $h -Devices @(New-Device)
Check 'PUT 400: no retry (1 PUT), job Failed, log shows HTTP 400' 'B11' ($r.Status -eq 'Failed' -and $r.Puts.Count -eq 1 -and $r.Out -match 'Changing the category failed \(HTTP 400\)') "PUTs $($r.Puts.Count)"

# ---------------------------------------------------------------- Clear
$r = Invoke-Scenario 'Clear-Staging' (Body '{"Action":"Clear","EntraDeviceId":"aaaaaaaa-0000-0000-0000-000000000001","DeviceName":"PC-01"}') -Devices @(New-Device -Category 'Staging' -EnrolledHoursAgo 30)
Check 'Clear on Staging (also when older than 2 h): PUT with the empty ID, read back, job Completed' 'base/B14' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1 -and $r.Puts[0].Body -like "*$EmptyId*" -and @($r.Calls | Where-Object { $_.Method -eq 'GET' -and $_.Uri -match 'managedDevices/md-1\?' }).Count -eq 1) "status $($r.Status)"

$r = Invoke-Scenario 'Clear-StillStaging' (Body '{"Action":"Clear","EntraDeviceId":"aaaaaaaa-0000-0000-0000-000000000001"}') -Devices @(New-Device -Category 'Staging') -CategoryAfter 'Staging'
Check 'Clear but category still Staging after read-back: job Failed' 'B14' ($r.Status -eq 'Failed' -and $r.Out -match 'still Staging after clearing') "status $($r.Status)"

$r = Invoke-Scenario 'Clear-OtherCategory' (Body '{"Action":"Clear","EntraDeviceId":"aaaaaaaa-0000-0000-0000-000000000001"}') -Devices @(New-Device -Category 'Finance')
Check 'Clear on a device with Finance: untouched, job Completed' 'base' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 0) "status $($r.Status)"

$r = Invoke-Scenario 'Clear-NotFound' (Body '{"Action":"Clear","DeviceName":"PC-09"}') -Devices @()
Check 'Clear NotFound: job Failed, no PUT, no "success"' 'B1' ($r.Status -eq 'Failed' -and $r.Puts.Count -eq 0 -and $r.Out -notmatch 'Empty category ID linked') "status $($r.Status)"

# ---------------------------------------------------------------- Sweep
$h = {
    param($u, $m, $b)
    if ($m -eq 'PUT') { if ($u -like '*md-p2b*') { New-HttpError 429 }; return $null }
    if ($u -match 'managedDevices/[^?/]+\?') { return @{ deviceCategoryDisplayName = '' } }
    if ($u -like '*page=2*') { return @{ value = @(
        [pscustomobject]@{ id = 'md-p2a'; deviceName = 'OLD-2'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = [datetime]::UtcNow.AddHours(-30) },
        [pscustomobject]@{ id = 'md-p2b'; deviceName = 'OLD-3'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = [datetime]::UtcNow.AddHours(-9) },
        [pscustomobject]@{ id = 'md-p2c'; deviceName = 'NODATE'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = $null; lastSyncDateTime = $null },
        [pscustomobject]@{ id = 'md-p2d'; deviceName = 'SYNC-OLD'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = $null; lastSyncDateTime = [datetime]::UtcNow.AddHours(-20) },
        [pscustomobject]@{ id = 'md-p2e'; deviceName = 'SYNC-NEW'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = '0001-01-01T00:00:00Z'; lastSyncDateTime = [datetime]::UtcNow.AddHours(-1) }) } }
    return @{ value = @(
        [pscustomobject]@{ id = 'md-p1a'; deviceName = 'OLD-1'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = [datetime]::UtcNow.AddHours(-10) },
        [pscustomobject]@{ id = 'md-p1b'; deviceName = 'NEW-1'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = [datetime]::UtcNow.AddHours(-1) });
        '@odata.nextLink' = 'https://graph.microsoft.com/beta/deviceManagement/managedDevices?page=2' }
}
$r = Invoke-Scenario 'Sweep-Paged' $null -Handler $h
$putIds = @($r.Puts | ForEach-Object { ($_.Uri -split '/')[-3] })
Check 'Sweep over 2 pages: clears OLD-1, OLD-2, SYNC-OLD; keeps NEW-1, SYNC-NEW, NODATE' 'base/B13' ((($putIds | Sort-Object -Unique) -join ',') -eq 'md-p1a,md-p2a,md-p2b,md-p2d' -and $r.Out -match "SYNC-OLD' has no enrolledDateTime - using lastSyncDateTime" -and $r.Out -match "NODATE' has no enrolledDateTime and no lastSyncDateTime") "PUT ids: $(($putIds | Sort-Object -Unique) -join ',')"
Check 'Sweep: PUT 429 on OLD-3 retried 3 times, counted as error, job Failed' 'B11' ($r.Status -eq 'Failed' -and @($putIds | Where-Object { $_ -eq 'md-p2b' }).Count -eq 3 -and $r.Out -match 'Errors: 1') "status $($r.Status)"
Check 'Sweep asks for lastSyncDateTime' 'B13' (@($r.Calls | Where-Object { $_.Uri -like '*$select=*lastSyncDateTime*' }).Count -ge 1) ''

$h = {
    param($u, $m, $b)
    if ($u -like '*deviceCategoryDisplayName eq*') { New-HttpError 400 }
    if ($m -eq 'PUT') { return $null }
    if ($u -match 'managedDevices/[^?/]+\?') { return @{ deviceCategoryDisplayName = '' } }
    return @{ value = @(
        [pscustomobject]@{ id = 'md-x'; deviceName = 'OLD-X'; deviceCategoryDisplayName = 'Staging'; enrolledDateTime = [datetime]::UtcNow.AddHours(-20) },
        [pscustomobject]@{ id = 'md-y'; deviceName = 'OTHER'; deviceCategoryDisplayName = 'Finance'; enrolledDateTime = [datetime]::UtcNow.AddHours(-20) }) }
}
$r = Invoke-Scenario 'Sweep-FilterRejected' $null -Handler $h
Check 'Sweep with rejected category filter: falls back, clears only the Staging device' 'base' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1 -and $r.Puts[0].Uri -like '*md-x/*') "PUTs $($r.Puts.Count)"

# ---------------------------------------------------------------- WebhookData forms (B10)
$wh = '{"WebhookName":"x","RequestBody":"{\"Action\":\"Set\",\"DeviceName\":\"PC-01\"}","RequestHeader":{}}'
$r = Invoke-Scenario 'WebhookData-AsString' $wh -Devices @(New-Device)
Check 'WebhookData as JSON string: parsed, Set runs (1 PUT), no sweep' 'B10' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Puts.Count -eq 1 -and $r.Out -match 'Runbook started \(webhook\)\. Action: Set' -and $r.Out -notmatch 'sweep mode') "status $($r.Status)"

$r = Invoke-Scenario 'WebhookData-InvalidString' '{WebhookName:x, RequestBody:{Action:Set}' -Devices @(New-Device)
Check 'WebhookData as invalid JSON string: job Failed, no Graph call, no sweep' 'B10' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0 -and $r.Out -notmatch 'sweep mode') "calls $($r.Calls.Count)"

$r = Invoke-Scenario 'Empty-Body-Webhook' (Body '') -Devices @(New-Device -Category 'Staging' -EnrolledHoursAgo 30)
Check 'Webhook with empty body: job Failed, no Graph call, no sweep' 'B10' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0) "calls $($r.Calls.Count)"

$r = Invoke-Scenario 'No-WebhookData' $null -Devices @()
Check 'No WebhookData (schedule): sweep mode' 'B10' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $r.Out -match 'sweep mode') "status $($r.Status)"

# ---------------------------------------------------------------- input validation (B4)
$r = Invoke-Scenario 'Inject-Name' (Body '{"Action":"Set","DeviceName":"x'' or deviceName ne ''y"}') -Devices @(New-Device)
Check "DeviceName with a quote (x' or deviceName ne 'y): refused, job Failed, no Graph call" 'B4' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0 -and $r.Out -match 'DeviceName is not a valid computer name') "calls $($r.Calls.Count)"

$r = Invoke-Scenario 'Inject-Id' (Body '{"Action":"Set","EntraDeviceId":"zz&$top=1","DeviceName":"PC-01"}') -Devices @(New-Device)
Check 'EntraDeviceId "zz&$top=1": refused, job Failed, no Graph call' 'B4' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0 -and $r.Out -match 'EntraDeviceId is not a GUID') "calls $($r.Calls.Count)"

$r = Invoke-Scenario 'Name-TooLong' (Body '{"Action":"Set","DeviceName":"ABCDEFGHIJKLMNOP"}') -Devices @(New-Device)
Check 'DeviceName of 16 characters: refused' 'B4' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0) ''

$r = Invoke-Scenario 'Name-Hash' (Body '{"Action":"Set","DeviceName":"PC#01"}') -Devices @(New-Device)
Check 'DeviceName "PC#01": refused' 'B4' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0) ''

$r = Invoke-Scenario 'Guid-Braces' (Body '{"Action":"Set","EntraDeviceId":"{AAAAAAAA-0000-0000-0000-000000000001}","DeviceName":"pc-01"}') -Devices @(New-Device)
$lookup = @($r.Raw | Where-Object { $_ -match 'managedDevices\?' })[0]
Check 'GUID with braces is accepted and normalised; filter is URL-encoded (%20, %27)' 'B4' (($r.Status -eq 'Completed' -and $r.Exit -eq 0) -and $lookup -like '*azureADDeviceId%20eq%20%27aaaaaaaa-0000-0000-0000-000000000001%27*') $lookup

$r = Invoke-Scenario 'Bad-Action' (Body '{"Action":"Delete","DeviceName":"PC-01"}')
Check 'Action Delete: job Failed, no Graph call' 'base' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0) ''
$r = Invoke-Scenario 'Bad-Json' (Body 'not json')
Check 'Body is not JSON: job Failed, no Graph call' 'base' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0) ''
$r = Invoke-Scenario 'No-Id-No-Name' (Body '{"Action":"Set"}')
Check 'No EntraDeviceId and no DeviceName: job Failed' 'base' ($r.Status -eq 'Failed' -and $r.Calls.Count -eq 0) ''

# ---------------------------------------------------------------- job status
# Every failure throws: the ERROR line is in the output and the same text is the exception message.
$failedRuns = @($script:Runs | Where-Object Status -eq 'Failed')
$mismatch   = @($failedRuns | Where-Object { $_.Out -notmatch ('\[ERROR\] ' + [regex]::Escape($_.Thrown)) })
Check 'Every failed scenario: the exception message is the logged ERROR line' 'status' ($failedRuns.Count -ge 15 -and $mismatch.Count -eq 0) "failed runs $($failedRuns.Count), mismatches: $(($mismatch | ForEach-Object Name) -join ', ')"
$runbookText = Get-Content -LiteralPath $Runbook -Raw
Check 'Runbook has no exit 1 (an exit code leaves the job Completed)' 'status' ($runbookText -notmatch '(?m)^[^#\r\n]*\bexit\s+1\b') ''

# ---------------------------------------------------------------- structure (B1) and guard
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Runbook), [ref]$tokens, [ref]$errs)
$funcs = @($ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
$names = $funcs.Name
$assigned = @($ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
    @($n.Right.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $names -contains $args[0].GetCommandName() }, $true)).Count -gt 0
}, $true))
$returns = @($ast.FindAll({ $args[0] -is [System.Management.Automation.Language.ReturnStatementAst] -and $null -ne $args[0].Pipeline }, $true))
$piped = @($ast.FindAll({ $args[0] -is [System.Management.Automation.Language.PipelineAst] -and $args[0].PipelineElements.Count -gt 1 -and
    @($args[0].PipelineElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandAst] -and $names -contains $_.GetCommandName() }).Count -gt 0 }, $true))
Check 'No runbook function output is assigned, piped or returned (log lines cannot leak into results)' 'B1' ($assigned.Count -eq 0 -and $returns.Count -eq 0 -and $piped.Count -eq 0 -and $errs.Count -eq 0) "assigned $($assigned.Count), return-with-value $($returns.Count), piped $($piped.Count)"

$global:TCalls = [System.Collections.Generic.List[object]]::new(); $global:TRawUris = [System.Collections.Generic.List[string]]::new(); $global:TSleeps = [System.Collections.Generic.List[int]]::new()
$GraphBase = 'https://graph.microsoft.com/beta'; $GraphMaxAttempts = 3; $GraphRetryDefaultSeconds = 10; $script:Headers = @{ Authorization = 'Bearer fake-token' }
foreach ($f in $funcs | Where-Object { $_.Name -in 'Invoke-Graph', 'Set-DeviceCategoryRef' }) { . ([scriptblock]::Create($f.Extent.Text)) }
$threw = $false
try { Set-DeviceCategoryRef -ManagedDeviceId '' -CategoryId $StagingId } catch { $threw = $_.Exception.Message -like 'No managed device ID*' }
Check 'Set-DeviceCategoryRef with an empty ManagedDeviceId throws and sends nothing' 'B1' ($threw -and $global:TCalls.Count -eq 0) ''

# ---------------------------------------------------------------- report
$script:Results | Format-Table -AutoSize -Wrap | Out-String -Width 220
$failed = @($script:Results | Where-Object Result -eq 'FAIL').Count
"Runbook tests: $($script:Results.Count) checks, $failed failed"
exit $failed
