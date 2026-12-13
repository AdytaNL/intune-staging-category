# Invoke-SetStaging - platform script in the Autopilot device preparation policy (SYSTEM, during OOBE)
# Sets the Intune device category Staging through the webhook of the runbook Set-DeviceStaging
# (Action = Set). Apps with the Staging assignment filter in Exclude mode install only after
# the category has been cleared again (Action = Clear) at the end of the deployment.
# Fail-open: when the webhook cannot be reached, the script logs a warning and exits 0. The
# deployment never fails on this; without Staging the filtered apps only install earlier.

# -----------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------
$WebhookUrlStaging    = '<staging-webhook-url>'           # webhook of the runbook Set-DeviceStaging
$WebhookAttempts      = 3                                 # attempts to call the webhook
$WebhookTimeoutSec    = 20                                # timeout per attempt
$WebhookRetryDelaySec = 15                                # pause between attempts
$MarkerRoot           = 'HKLM:\Software\IntuneStagingCategory' # marker: the script runs once per device
$MarkerValueName      = 'Invoke-SetStaging'
# -----------------------------------------------------------------------
# Logging (Intune-aware: fixed log name when Intune runs the script under a GUID name)
# -----------------------------------------------------------------------
$FixedLogName = 'Invoke-SetStaging'

function Test-IsSystemContext {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        return $identity.IsSystem
    } catch {
        return $false
    }
}

$IsSystem = Test-IsSystemContext

function Test-IsInteractiveSession {
    try {
        return (
            -not $IsSystem -and
            [Environment]::UserInteractive -and
            -not [Console]::IsOutputRedirected
        )
    } catch {
        return $false
    }
}

$IsInteractiveSession = Test-IsInteractiveSession

$ScriptName = if ($PSCommandPath) {
    [System.IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
} elseif ($MyInvocation.ScriptName) {
    [System.IO.Path]::GetFileNameWithoutExtension($MyInvocation.ScriptName)
} else {
    'UnknownScript'
}

$GuidLikePattern          = '^(?:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[0-9a-fA-F]{32})(?:_.+)?$'
$AllZeroGuidPrefixPattern = '^00000000-0000-0000-0000-000000000000_.+$'
$NumericIdPattern         = '^\d+$'

$IsGeneratedName = ($ScriptName -match $GuidLikePattern) -or
                   ($ScriptName -match $AllZeroGuidPrefixPattern) -or
                   ($ScriptName -match $NumericIdPattern)

$BadNames = @('detect','remediate','detection','remediation','install','uninstall','script')
if ($IsGeneratedName -or $ScriptName -eq 'UnknownScript' -or $ScriptName.ToLowerInvariant() -in $BadNames) {
    $ScriptName = $FixedLogName
}

if ($IsSystem -or [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $LogDir = Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs'
} else {
    $LogDir = Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs'
}

if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}

$LogFile = Join-Path $LogDir "$ScriptName.log"

function Write-Log {
    param(
        [Parameter(Mandatory)][ValidateSet('INFO','WARNING','ERROR')][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )
    $Timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $Context = if ($IsSystem) { 'SYSTEM' } else { $env:USERNAME }
    $Line = "$Timestamp [$Level] [$Context] $Message"
    $Line | Out-File -FilePath $LogFile -Append -Encoding utf8
    if ($IsInteractiveSession) {
        switch ($Level) {
            'INFO'    { Write-Host $Line }
            'WARNING' { Write-Host $Line -ForegroundColor Yellow }
            'ERROR'   { Write-Host $Line -ForegroundColor Red }
        }
    }
}
function Log-Info    { param([string]$Message) Write-Log -Level 'INFO'    -Message $Message }
function Log-Warning { param([string]$Message) Write-Log -Level 'WARNING' -Message $Message }
function Log-Error   { param([string]$Message) Write-Log -Level 'ERROR'   -Message $Message }

# -----------------------------------------------------------------------
# 64-bit enforcement
# -----------------------------------------------------------------------
function Ensure-64Bit {
    if ($env:PROCESSOR_ARCHITEW6432) {
        Log-Info 'Detected 32-bit PowerShell on 64-bit OS - restarting in 64-bit host.'
        $argList = @('-NoProfile', '-NonInteractive', '-NoLogo', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
        try {
            # Direct call: waits for this process only, not for anything it starts.
            & "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\PowerShell.exe" @argList
            exit $LASTEXITCODE
        } catch {
            Log-Error "Failed to restart in 64-bit PowerShell: $($_.Exception.Message)"
            exit 1
        }
    }
    Log-Info 'Running in 64-bit PowerShell process'
}

Ensure-64Bit

# -----------------------------------------------------------------------
# Marker check (the script runs once per device)
# -----------------------------------------------------------------------
function Test-ScriptMarkerPresent {
    try {
        if (-not (Test-Path -LiteralPath $MarkerRoot)) { return $false }
        $value = (Get-ItemProperty -LiteralPath $MarkerRoot -Name $MarkerValueName -ErrorAction SilentlyContinue).$MarkerValueName
        return ($value -eq 1)
    } catch {
        return $false
    }
}

function Set-ScriptMarker {
    try {
        if (-not (Test-Path -LiteralPath $MarkerRoot)) {
            New-Item -Path $MarkerRoot -Force | Out-Null
        }
        New-ItemProperty -LiteralPath $MarkerRoot -Name $MarkerValueName -Value 1 -PropertyType DWord -Force | Out-Null
        Log-Info "Marker written: $MarkerRoot value $MarkerValueName set to 1"
    } catch {
        # Not fatal: without the marker the script may run again, and the runbook leaves a
        # device that is already in Staging as it is.
        Log-Warning "Failed writing marker: $($_.Exception.Message)"
    }
}

if (Test-ScriptMarkerPresent) {
    Log-Info 'Marker already present - script will not run again'
    exit 0
}

# -----------------------------------------------------------------------
# Settings check
# -----------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($WebhookUrlStaging) -or $WebhookUrlStaging -match '<[^>]+>') {
    Log-Error 'WebhookUrlStaging is not configured. Edit the Settings block at the top of this script.'
    exit 1
}

# -----------------------------------------------------------------------
# Get the Entra device ID from dsregcmd
# -----------------------------------------------------------------------
Log-Info 'Script started'

$EntraDeviceId = $null

try {
    $dsregOutput = & dsregcmd.exe /status 2>$null
    foreach ($line in $dsregOutput) {
        if ($line -match '^\s*DeviceId\s*:\s*([0-9a-fA-F-]{36})\s*$') {
            $EntraDeviceId = $Matches[1].ToLowerInvariant()
            Log-Info "EntraDeviceId found: $EntraDeviceId"
            break
        }
    }
} catch {
    Log-Warning "Running dsregcmd failed: $($_.Exception.Message)"
}

if ([string]::IsNullOrWhiteSpace($EntraDeviceId)) {
    # The runbook then looks the device up by computer name.
    Log-Warning "No EntraDeviceId found via dsregcmd - Staging via computer name $env:COMPUTERNAME"
}

# -----------------------------------------------------------------------
# Call the webhook
# -----------------------------------------------------------------------
function Invoke-Webhook {
    param([string]$Name, [string]$Uri, [hashtable]$Body)
    for ($attempt = 1; $attempt -le $WebhookAttempts; $attempt++) {
        Log-Info "Calling webhook $Name for EntraDeviceId $EntraDeviceId (attempt $attempt of $WebhookAttempts)"
        try {
            $Response = Invoke-RestMethod -Method Post -Uri $Uri -ContentType 'application/json' `
                -Body ($Body | ConvertTo-Json -Compress) -TimeoutSec $WebhookTimeoutSec -ErrorAction Stop
            Log-Info "Webhook $Name accepted (job queued). JobId: $($Response.JobIds -join ', ')"
            return $true
        } catch {
            $StatusCode = $null
            try { if ($_.Exception.Response) { $StatusCode = [int]$_.Exception.Response.StatusCode } } catch { }
            $What = if ($StatusCode) { "HTTP $StatusCode" } else { 'no HTTP response' }
            Log-Warning "Webhook $Name call failed ($What): $($_.Exception.Message)"
            if ($attempt -lt $WebhookAttempts) { Start-Sleep -Seconds $WebhookRetryDelaySec }
        }
    }
    return $false
}

$ok = Invoke-Webhook -Name 'Staging (Set)' -Uri $WebhookUrlStaging -Body @{
    Action        = 'Set'
    EntraDeviceId = $EntraDeviceId
    DeviceName    = $env:COMPUTERNAME
}

if (-not $ok) {
    # Fail-open: the deployment continues. Without Staging the filtered apps install earlier.
    Log-Warning "Webhook not reached after $WebhookAttempts attempts - continuing without Staging; apps with the Staging filter may install during the deployment"
}

Set-ScriptMarker
exit 0
