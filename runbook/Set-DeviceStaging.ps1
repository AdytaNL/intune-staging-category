# =============================================================================
# Set-DeviceStaging.ps1  (Azure Automation runbook, PowerShell 7)
# Sets or clears the Intune device category "Staging" on a managed device.
# Apps that must not install yet get an assignment filter in Exclude mode:
#   (device.deviceCategory -eq "Staging")
#
# Invocation:
#   - Webhook, Action=Set    : from the platform script Invoke-SetStaging during
#                              Autopilot device preparation (SYSTEM)
#   - Webhook, Action=Clear  : at the end of the deployment (overlay, its watchdog or your own
#                              script); clears the category (no replacement category is set)
#   - Schedule (no WebhookData): safety net, removes Staging from devices that enrolled
#                              more than $SweepMaxAgeHours ago
#
# Runs under the system-assigned managed identity of the Automation account.
# Graph permission: DeviceManagementManagedDevices.ReadWrite.All
# Authentication via an Az.Accounts token for Graph (no Connect-MgGraph); the runtime environment
# of the runbook needs the Az package (docs/SETUP.md, step 7)
# =============================================================================

param(
    [object]$WebhookData
)

# -----------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------
$StagingCategoryName      = 'Staging'   # category while the device is still being deployed
$GraphBase                = 'https://graph.microsoft.com/beta'
$LookupRetries            = 20          # the managed device may not exist yet during Autopilot
$LookupDelaySeconds       = 30
$SetMaxAgeHours           = 2           # Set is refused for a device that enrolled longer ago than this
$SweepMaxAgeHours         = 8           # safety net: Staging older than this is removed
$GraphMaxAttempts         = 3           # attempts per Graph call on HTTP 429 or 5xx
$GraphRetryDefaultSeconds = 10          # wait between attempts when Graph sends no Retry-After
$EmptyCategoryId          = '00000000-0000-0000-0000-000000000000'

# -----------------------------------------------------------------------
# Logging (runbook: the output stream is the job output)
# -----------------------------------------------------------------------
# Write-Log writes to the output stream. Output of a function that is assigned to a variable
# becomes part of that value and does not reach the job output (Microsoft Learn: "Configure
# runbook output and message streams", "Handle output from a function"). Therefore no function
# in this runbook returns a value: a function that produces data puts it in a $script: variable,
# and every function is called as a statement, never assigned. Each log line then reaches the
# job output, and no log line ends up in a result.
function Write-Log {
    param(
        [ValidateSet('INFO','WARNING','ERROR')]
        [string]$Level = 'INFO',
        [string]$Message
    )
    $Timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Write-Output "$Timestamp [$Level] $Message"
}
function Log-Info    { param([string]$m) Write-Log -Level 'INFO'    -Message $m }
function Log-Warning { param([string]$m) Write-Log -Level 'WARNING' -Message $m }
function Log-Error   { param([string]$m) Write-Log -Level 'ERROR'   -Message $m }
# A failure logs the ERROR line and then throws it: a terminating error sets the job status to
# Failed (Microsoft Learn: "Runbook execution in Azure Automation", Errors). An exit code does not:
# a job that ends with exit 1 gets the status Completed.
function Stop-Runbook { param([string]$m) Log-Error $m; throw $m }

# -----------------------------------------------------------------------
# Helper functions (results in $script: variables, see Logging)
# -----------------------------------------------------------------------
function Invoke-Graph {
    # One Graph call. Retries on HTTP 429 and 5xx, waiting Retry-After when Graph sends it.
    # Result: $script:GraphResult. Other errors, and the last failed attempt, are thrown.
    param([string]$Uri, [string]$Method = 'GET', [string]$Body)
    $script:GraphResult = $null
    $request = @{ Uri = $Uri; Headers = $script:Headers; Method = $Method; ErrorAction = 'Stop' }
    if ($Body) { $request.Body = $Body }
    for ($attempt = 1; ; $attempt++) {
        try {
            $script:GraphResult = Invoke-RestMethod @request
            return
        } catch {
            $status = $null
            try { $status = [int]$_.Exception.Response.StatusCode } catch { }
            if ($attempt -ge $GraphMaxAttempts -or -not ($status -eq 429 -or $status -ge 500)) { throw }
            $wait = $GraphRetryDefaultSeconds
            try {
                $retryAfter = $_.Exception.Response.Headers.RetryAfter
                if ($retryAfter.Delta) { $wait = [int][math]::Ceiling($retryAfter.Delta.TotalSeconds) }
                elseif ($retryAfter.Date) { $wait = [int][math]::Max(1, [math]::Ceiling(($retryAfter.Date - [datetimeoffset]::UtcNow).TotalSeconds)) }
            } catch { }
            Log-Warning "Graph returned HTTP $status on $Method (attempt $attempt of $GraphMaxAttempts) - waiting $wait sec"
            Start-Sleep -Seconds $wait
        }
    }
}

function Get-GraphAll {
    # All pages of a Graph list. Result: $script:GraphItems (array).
    param([string]$Uri)
    $items = [System.Collections.Generic.List[object]]::new()
    $next  = $Uri
    while ($next) {
        Invoke-Graph -Uri $next
        foreach ($item in @($script:GraphResult.value)) { if ($null -ne $item) { $items.Add($item) } }
        $next = $script:GraphResult.'@odata.nextLink'
    }
    $script:GraphItems = $items.ToArray()
}

function Find-ManagedDevice {
    # Result: $script:Device (the managed device, or $null when not found).
    param([string]$EntraDeviceId, [string]$DeviceName)
    $script:Device = $null
    $select  = 'id,deviceName,azureADDeviceId,deviceCategoryDisplayName,enrolledDateTime'
    # Input is validated before this point; quotes are doubled and the filter is URL-encoded as well.
    $filters = @()
    if ($EntraDeviceId) { $filters += "azureADDeviceId eq '$($EntraDeviceId.Replace("'", "''"))'" }
    if ($DeviceName)    { $filters += "deviceName eq '$($DeviceName.Replace("'", "''"))'" }

    for ($i = 1; $i -le $LookupRetries; $i++) {
        $found = @()
        try {
            foreach ($filter in $filters) {
                Get-GraphAll -Uri "$GraphBase/deviceManagement/managedDevices?`$filter=$([uri]::EscapeDataString($filter))&`$select=$select"
                $found = @($script:GraphItems)
                if ($found.Count -gt 0) { break }
            }
        } catch {
            Log-Warning "Looking up managed device failed (attempt $i): $($_.Exception.Message)"
        }

        if ($found.Count -gt 0) {
            if ($found.Count -gt 1) {
                Log-Warning "Multiple managed devices found ($($found.Count)) - using the most recent enrollment"
            }
            $script:Device = $found | Sort-Object { [datetime]$_.enrolledDateTime } -Descending | Select-Object -First 1
            return
        }

        if ($i -lt $LookupRetries) {
            Log-Info "Managed device not found yet (attempt $i of $LookupRetries) - waiting $LookupDelaySeconds sec"
            Start-Sleep -Seconds $LookupDelaySeconds
        }
    }
}

function Set-DeviceCategoryRef {
    param([string]$ManagedDeviceId, [string]$CategoryId)
    if ([string]::IsNullOrWhiteSpace($ManagedDeviceId)) {
        throw 'No managed device ID - the category was not changed'
    }
    $uri  = "$GraphBase/deviceManagement/managedDevices/$ManagedDeviceId/deviceCategory/`$ref"
    $body = @{ '@odata.id' = "$GraphBase/deviceManagement/deviceCategories/$CategoryId" } | ConvertTo-Json
    Invoke-Graph -Uri $uri -Method PUT -Body $body
}

function Release-Device {
    # Clears the category (no replacement category is set).
    # Leaves a device with another (manually set) category untouched.
    # Clearing = linking the empty category ID (a DELETE on the reference returns 400).
    param($Device)
    if ($Device.deviceCategoryDisplayName -ne $StagingCategoryName) {
        Log-Info "Device '$($Device.deviceName)' has category '$($Device.deviceCategoryDisplayName)' - not Staging, nothing to do"
        return
    }
    Set-DeviceCategoryRef -ManagedDeviceId $Device.id -CategoryId $EmptyCategoryId
    Log-Info "Empty category ID linked to '$($Device.deviceName)'"
    Invoke-Graph -Uri "$GraphBase/deviceManagement/managedDevices/$($Device.id)?`$select=deviceCategoryDisplayName"
    if ($script:GraphResult.deviceCategoryDisplayName -eq $StagingCategoryName) {
        throw "Category of '$($Device.deviceName)' is still Staging after clearing"
    }
    Log-Info "Category of '$($Device.deviceName)' is now '$($script:GraphResult.deviceCategoryDisplayName)'"
}

# -----------------------------------------------------------------------
# Determine mode
# -----------------------------------------------------------------------
# Sweep only without WebhookData (schedule). Anything that arrives through the webhook is a
# Set or Clear request, or the job fails: a webhook call never starts a sweep.
$Mode          = 'Sweep'
$Action        = $null
$EntraDeviceId = $null
$DeviceName    = $null

if ($WebhookData -is [string]) {
    # Some PowerShell 7 runtimes pass WebhookData as a JSON string instead of an object.
    if ([string]::IsNullOrWhiteSpace($WebhookData)) {
        $WebhookData = $null
    } else {
        try {
            $WebhookData = $WebhookData | ConvertFrom-Json -ErrorAction Stop
        } catch {
            Stop-Runbook "WebhookData is a string that is not valid JSON: $($_.Exception.Message)"
        }
    }
}

if ($null -ne $WebhookData) {
    $Mode = 'Webhook'
    if ([string]::IsNullOrWhiteSpace([string]$WebhookData.RequestBody)) {
        Stop-Runbook "WebhookData has no request body - expected Action, EntraDeviceId and DeviceName"
    }
    try {
        $Body          = [string]$WebhookData.RequestBody | ConvertFrom-Json -ErrorAction Stop
        $Action        = [string]$Body.Action
        $EntraDeviceId = [string]$Body.EntraDeviceId
        $DeviceName    = [string]$Body.DeviceName
    } catch {
        Stop-Runbook "Parsing the webhook body failed: $($_.Exception.Message)"
    }

    if ($Action -notin @('Set','Clear')) {
        Stop-Runbook "Invalid Action '$Action' - expected Set or Clear"
    }
    if ([string]::IsNullOrWhiteSpace($EntraDeviceId) -and [string]::IsNullOrWhiteSpace($DeviceName)) {
        Stop-Runbook "Both EntraDeviceId and DeviceName are empty in the webhook body"
    }
    if (-not [string]::IsNullOrWhiteSpace($EntraDeviceId)) {
        $parsedId = [guid]::Empty
        if (-not [guid]::TryParse($EntraDeviceId, [ref]$parsedId)) {
            Stop-Runbook "EntraDeviceId is not a GUID - request refused"
        }
        $EntraDeviceId = $parsedId.ToString()
    }
    if (-not [string]::IsNullOrWhiteSpace($DeviceName) -and $DeviceName -notmatch '^[A-Za-z0-9-]{1,15}$') {
        Stop-Runbook "DeviceName is not a valid computer name (letters, digits and hyphens, at most 15) - request refused"
    }
    Log-Info "Runbook started (webhook). Action: $Action | Device: $DeviceName | EntraDeviceId: $EntraDeviceId"
} else {
    Log-Info "Runbook started without WebhookData - sweep mode (Staging older than $SweepMaxAgeHours hours)"
}

# -----------------------------------------------------------------------
# Authenticate with the managed identity
# -----------------------------------------------------------------------
try {
    Disable-AzContextAutosave -Scope Process | Out-Null
    $null = Connect-AzAccount -Identity
    $Token = (Get-AzAccessToken -ResourceUrl 'https://graph.microsoft.com/').Token
    if ($Token -is [securestring]) {
        $Token = [System.Net.NetworkCredential]::new('', $Token).Password
    }
    $script:Headers = @{
        Authorization  = "Bearer $Token"
        'Content-Type' = 'application/json'
    }
    Log-Info "Graph token acquired via managed identity."
} catch {
    Stop-Runbook "Authentication failed: $($_.Exception.Message)"
}

# -----------------------------------------------------------------------
# Get device categories
# -----------------------------------------------------------------------
try {
    Get-GraphAll -Uri "$GraphBase/deviceManagement/deviceCategories?`$select=id,displayName"
} catch {
    Stop-Runbook "Getting device categories failed: $($_.Exception.Message)"
}

$StagingCategoryId = ($script:GraphItems | Where-Object { $_.displayName -eq $StagingCategoryName } | Select-Object -First 1).id
if (-not $StagingCategoryId) {
    Stop-Runbook "Category '$StagingCategoryName' does not exist in Intune - create it first (Devices > Manage devices > Device categories)"
}

# -----------------------------------------------------------------------
# Sweep mode (schedule)
# -----------------------------------------------------------------------
if ($Mode -eq 'Sweep') {
    $select = 'id,deviceName,deviceCategoryDisplayName,enrolledDateTime,lastSyncDateTime'
    try {
        $filter = [uri]::EscapeDataString("deviceCategoryDisplayName eq '$($StagingCategoryName.Replace("'", "''"))'")
        Get-GraphAll -Uri "$GraphBase/deviceManagement/managedDevices?`$filter=$filter&`$select=$select"
        $devices = @($script:GraphItems)
    } catch {
        Log-Warning "Filter on category not accepted ($($_.Exception.Message)) - getting all Windows devices and filtering locally"
        try {
            $filter = [uri]::EscapeDataString("operatingSystem eq 'Windows'")
            Get-GraphAll -Uri "$GraphBase/deviceManagement/managedDevices?`$filter=$filter&`$select=$select"
            $devices = @($script:GraphItems | Where-Object { $_.deviceCategoryDisplayName -eq $StagingCategoryName })
        } catch {
            Stop-Runbook "Getting managed devices failed: $($_.Exception.Message)"
        }
    }

    # Age = time since enrollment; without enrolledDateTime the last sync time is used.
    $cutoff = [datetime]::UtcNow.AddHours(-$SweepMaxAgeHours)
    $stale  = @()
    foreach ($d in $devices) {
        $since = $null
        foreach ($field in @('enrolledDateTime', 'lastSyncDateTime')) {
            $value = $d.$field
            if (-not $value) { continue }
            try { $since = ([datetime]$value).ToUniversalTime() } catch { $since = $null }
            if ($since -and $since.Year -gt 1) {
                if ($field -eq 'lastSyncDateTime') { Log-Info "Device '$($d.deviceName)' has no enrolledDateTime - using lastSyncDateTime $value" }
                break
            }
            $since = $null
        }
        if (-not $since) {
            Log-Warning "Device '$($d.deviceName)' has no enrolledDateTime and no lastSyncDateTime - left in Staging"
            continue
        }
        if ($since -lt $cutoff) { $stale += $d }
    }
    Log-Info "Devices in Staging: $($devices.Count) | older than $SweepMaxAgeHours hours: $($stale.Count)"

    $errors = 0
    foreach ($d in $stale) {
        try {
            Log-Warning "Staging still set on '$($d.deviceName)' (enrolled $($d.enrolledDateTime)) - removing it"
            Release-Device -Device $d
        } catch {
            $errors++
            Log-Error "Removing Staging failed for '$($d.deviceName)': $($_.Exception.Message)"
        }
    }
    Log-Info "Sweep finished. Errors: $errors"
    if ($errors -gt 0) { Stop-Runbook "Sweep finished with $errors error(s) - see the lines above" }
    exit 0
}

# -----------------------------------------------------------------------
# Webhook mode
# -----------------------------------------------------------------------
Find-ManagedDevice -EntraDeviceId $EntraDeviceId -DeviceName $DeviceName
$Device = $script:Device
if (-not $Device -or [string]::IsNullOrWhiteSpace([string]$Device.id)) {
    Stop-Runbook "Managed device not found in Intune after $LookupRetries attempts (EntraDeviceId '$EntraDeviceId', name '$DeviceName') - category not changed"
}
Log-Info "Managed device found: $($Device.deviceName) (id $($Device.id)) | current category: '$($Device.deviceCategoryDisplayName)' | enrolled: $($Device.enrolledDateTime)"

if ($Action -eq 'Set') {
    if ($Device.deviceCategoryDisplayName -eq $StagingCategoryName) {
        Log-Info "Device is already in Staging - nothing to do"
        Log-Info "Runbook finished."
        exit 0
    }
    # Intune reports 'Unknown' for a device without a category (seen on a fresh device, 13-12-2026).
    if (-not [string]::IsNullOrWhiteSpace($Device.deviceCategoryDisplayName) -and $Device.deviceCategoryDisplayName -ne 'Unknown') {
        Stop-Runbook "Set refused: '$($Device.deviceName)' already has category '$($Device.deviceCategoryDisplayName)'"
    }
    $enrolled = $null
    try { $enrolled = ([datetime]$Device.enrolledDateTime).ToUniversalTime() } catch { }
    if (-not $enrolled -or $enrolled.Year -le 1) {
        Stop-Runbook "Set refused: enrollment time of '$($Device.deviceName)' is unknown"
    }
    if ($enrolled -lt [datetime]::UtcNow.AddHours(-$SetMaxAgeHours)) {
        Stop-Runbook "Set refused: '$($Device.deviceName)' enrolled at $($enrolled.ToString('yyyy-MM-dd HH:mm:ss')) UTC, more than $SetMaxAgeHours hours ago"
    }
}

try {
    if ($Action -eq 'Set') {
        Set-DeviceCategoryRef -ManagedDeviceId $Device.id -CategoryId $StagingCategoryId
        Log-Info "Category Staging set on '$($Device.deviceName)'"
    } else {
        Release-Device -Device $Device
    }
} catch {
    $StatusCode = $null
    try { $StatusCode = [int]$_.Exception.Response.StatusCode } catch { }
    $what = if ($StatusCode) { "HTTP $StatusCode" } else { 'no HTTP response' }
    Stop-Runbook "Changing the category failed ($what): $($_.ErrorDetails.Message) $($_.Exception.Message)"
}

Log-Info "Runbook finished."
