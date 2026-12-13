#Requires -Version 7.2
<#
.SYNOPSIS
    Sets up the Staging category end to end: the Intune category and filter, the Automation
    account with its managed identity and permission, the runtime environment, the runbook,
    the webhook, the schedule, a smoke test, the filled-in client script and (optionally)
    the Intune platform script with its assignment.

.DESCRIPTION
    Run this once from an admin workstation. It is safe to run again: existing resources
    are reused. An existing webhook is kept; its URL cannot be read back from Azure, so pass
    it with -WebhookUrl, or replace the webhook with -RotateWebhook.

    What it does (the same steps as docs/SETUP.md):
      1. Checks the tools (Azure CLI, Microsoft.Graph.Authentication module).
      2. Signs in to Azure (az login) and Microsoft Graph (Connect-MgGraph).
      3. Registers the resource provider Microsoft.Automation (SETUP step 1).
      4. Creates the device category Staging and the assignment filter (SETUP steps 2 and 3).
         Step 4 of SETUP (the filter on your app assignments) stays yours: only you know
         which apps can wait.
      5. Creates the resource group and the Automation account with a system-assigned managed
         identity (SETUP step 5), and grants the managed identity the Graph application
         permission DeviceManagementManagedDevices.ReadWrite.All (SETUP step 6).
      6. Creates the runtime environment (PowerShell 7.6, Az and Az.Accounts), imports,
         links and publishes the runbook (SETUP step 7).
      7. Creates the webhook (SETUP step 8) and the schedule (SETUP step 9).
      8. Smoke test: starts the runbook once without parameters. That is the sweep the
         schedule runs every few hours: it only clears Staging on devices that enrolled more
         than 8 hours ago. The job must end without an [ERROR] line, which proves the runtime
         environment, the managed identity and the Graph permission. A failed smoke test is
         a warning, not an error: a new Graph permission can take hours to become active.
      9. Writes a filled-in copy of the client script and an overlay.ini snippet with the
         webhook URL to -OutputFolder (SETUP steps 10.1 and 11).
     10. With -AssignToGroupName: uploads the client copy as an Intune platform script
         (SYSTEM, 64-bit) and adds the group to its assignments (SETUP steps 10.2 and 10.3).

    Rights needed by the account that runs it:
      - Azure: Owner or Contributor on the subscription (to register the resource provider).
      - Entra ID: Privileged Role Administrator or Global Administrator (to grant the
        Graph application permission to the managed identity).
      - Intune: Intune Administrator (category, filter and platform script).

    Tools: PowerShell 7.2+, Azure CLI 2.60+, module Microsoft.Graph.Authentication.
    When Graph asks for consent, consent for yourself only; do not tick
    "Consent on behalf of your organization".

.EXAMPLE
    .\Deploy-StagingCategory.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id>

.EXAMPLE
    .\Deploy-StagingCategory.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> `
        -AssignToGroupName 'Autopilot device preparation devices'
#>
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$SubscriptionId,

    [string]$Location               = 'westeurope',
    [string]$ResourceGroupName      = 'rg-staging-category',
    [ValidatePattern('^[a-z0-9]{3,10}$')][string]$NamePrefix = 'staging',
    [string]$AutomationAccountName  = '',
    [string]$RuntimeEnvironmentName = 'PowerShell-7-Az',
    [string]$AzVersion              = '15.4.0',
    [string]$AzAccountsVersion      = '5.5.5',
    [string]$FilterName             = 'Staging devices',
    [ValidateRange(30, 1825)][int]$WebhookExpiryDays = 365,
    [ValidateRange(1, 24)][int]$ScheduleIntervalHours = 4,

    [securestring]$WebhookUrl,
    [switch]$RotateWebhook,

    [string]$AssignToGroupName      = '',
    [string]$PlatformScriptName     = 'Staging category - Set Staging',
    [string]$OutputFolder           = (Join-Path $HOME 'StagingCategory')
)

# -----------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------
$RepoRoot            = Split-Path -Parent $PSScriptRoot
$RunbookFile         = Join-Path $RepoRoot 'runbook\Set-DeviceStaging.ps1'
$ClientTemplate      = Join-Path $RepoRoot 'client\Invoke-SetStaging.ps1'
$RunbookName         = 'Set-DeviceStaging'
$WebhookName         = 'Set-DeviceStaging'
$ScheduleName        = 'Set-DeviceStaging-sweep'
$CategoryName        = 'Staging'      # must match $StagingCategoryName in the runbook
$FilterRule          = '(device.deviceCategory -eq "Staging")'
$GraphAppId          = '00000003-0000-0000-c000-000000000000'
$GraphAppRoleValue   = 'DeviceManagementManagedDevices.ReadWrite.All'
$RuntimeLanguage     = 'PowerShell'
$RuntimeVersion      = '7.6'
$ApiAutomation       = '2023-11-01'
$ApiRuntime          = '2024-10-23'   # runtime environments and runbooks linked to them
$ApiWebhook          = '2015-10-31'
$GalleryPackageUrl   = 'https://www.powershellgallery.com/api/v2/package'
$PropagationWaitSec  = 180
$PackageWaitSec      = 900
$PublishWaitSec      = 300
$JobWaitSec          = 900
$ConnectedGraph      = $false
$ResourceProvider    = 'Microsoft.Automation'
$ProviderWaitSec     = 600

# Stable default name: prefix + short hash of the subscription and resource group, so a re-run finds it again.
$Suffix = ([System.BitConverter]::ToString(
    [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$SubscriptionId|$ResourceGroupName"))
) -replace '-', '').Substring(0, 6).ToLowerInvariant()
if (-not $AutomationAccountName) { $AutomationAccountName = "aa-$NamePrefix-$Suffix" }
$AccountPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName"
$ArmBase     = "https://management.azure.com$AccountPath"

# -----------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------
$FixedLogName = 'Deploy-StagingCategory'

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
# Helper functions
# -----------------------------------------------------------------------
function Invoke-Az {
    # Runs an Azure CLI command, stops on a non-zero exit code, returns parsed JSON (or $null).
    param([Parameter(Mandatory)][string[]]$Arguments, [switch]$AllowFailure)
    $output = & az @Arguments --only-show-errors 2>&1
    $exit   = $LASTEXITCODE
    $text   = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $err    = ($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) -join "`n"
    if ($exit -ne 0) {
        if ($AllowFailure) { return $null }
        throw "az $($Arguments[0..1] -join ' ') failed (exit $exit): $err"
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return $text | ConvertFrom-Json -Depth 20 } catch { return $text.Trim() }
}

function Invoke-Arm {
    # Calls the Azure Resource Manager REST API through 'az rest'. The body goes through a
    # temporary file, so quotes and secrets never pass the command line.
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'PUT', 'PATCH', 'POST', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Url,
        [object]$Body = $null,
        [string]$ContentType = 'application/json',
        [switch]$AllowFailure
    )
    $arguments = @('rest', '--method', $Method.ToLowerInvariant(), '--url', $Url)
    $bodyFile = $null
    try {
        if ($null -ne $Body) {
            $bodyFile = Join-Path ([System.IO.Path]::GetTempPath()) "staging-arm-$([guid]::NewGuid().Guid).txt"
            $text = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 20 }
            [System.IO.File]::WriteAllText($bodyFile, $text, [System.Text.UTF8Encoding]::new($false))
            $arguments += @('--body', "@$bodyFile", '--headers', "Content-Type=$ContentType")
        }
        return Invoke-Az -Arguments $arguments -AllowFailure:$AllowFailure
    } finally {
        if ($bodyFile) { Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-GraphGetAll {
    # GET with paging; returns all items of a collection.
    param([Parameter(Mandatory)][string]$Uri)
    $items = @()
    $next  = $Uri
    while ($next) {
        $page   = Invoke-MgGraphRequest -Method GET -Uri $next -ErrorAction Stop
        $items += @($page.value)
        $next   = $page.'@odata.nextLink'
    }
    return $items
}

function Stop-Deployment {
    param([string]$Message)
    Log-Error $Message
    Log-Error "Log file: $LogFile"
    exit 1
}

function Wait-Package {
    # Waits until a package of the runtime environment is imported.
    param([string]$Name)
    $deadline = (Get-Date).AddSeconds($PackageWaitSec)
    while ($true) {
        $pkg   = Invoke-Arm -Method GET -Url "$ArmBase/runtimeEnvironments/$RuntimeEnvironmentName/packages/$Name`?api-version=$ApiRuntime" -AllowFailure
        $state = [string]$pkg.properties.provisioningState
        if ($state -eq 'Succeeded') { Log-Info "Package $Name ready."; return }
        if ($state -eq 'Failed') { Stop-Deployment "Package $Name failed to import: $($pkg.properties.error.message)" }
        if ((Get-Date) -gt $deadline) { Stop-Deployment "Package $Name not ready after $PackageWaitSec seconds (state: $state). Run the script again later." }
        Log-Info "Waiting for package $Name (state: $state)..."
        Start-Sleep -Seconds 20
    }
}

# -----------------------------------------------------------------------
# 1. Tools
# -----------------------------------------------------------------------
Log-Info "=== Deploy-StagingCategory started ==="
Log-Info "Resource group    : $ResourceGroupName ($Location)"
Log-Info "Automation account: $AutomationAccountName (runtime environment $RuntimeEnvironmentName)"

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Stop-Deployment "Azure CLI not found. Install it first: winget install -e --id Microsoft.AzureCLI"
}
if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    Stop-Deployment "Module Microsoft.Graph.Authentication not found. Install it first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
}
foreach ($path in @($RunbookFile, $ClientTemplate)) {
    if (-not (Test-Path -LiteralPath $path)) { Stop-Deployment "Not found: $path. Run the script from the deploy folder of the repository." }
}
if ($WebhookUrl -and $RotateWebhook) { Stop-Deployment "Use -WebhookUrl or -RotateWebhook, not both." }
# The webhook URL works like a password: it is passed as a SecureString, so it stays out of the command history.
$WebhookUrlText = if ($WebhookUrl) { [System.Net.NetworkCredential]::new('', $WebhookUrl).Password } else { '' }

try {
    # -------------------------------------------------------------------
    # 2. Sign in
    # -------------------------------------------------------------------
    $account = Invoke-Az -Arguments @('account', 'show', '-o', 'json') -AllowFailure
    if (-not $account -or $account.tenantId -ne $TenantId) {
        Log-Info "Signing in to Azure (tenant $TenantId)..."
        $env:AZURE_CORE_LOGIN_EXPERIENCE_V2 = 'off'
        & az login --tenant $TenantId --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) { Stop-Deployment "Azure sign-in failed." }
    }
    Invoke-Az -Arguments @('account', 'set', '--subscription', $SubscriptionId) | Out-Null
    Log-Info "Azure subscription set: $SubscriptionId"

    $graphScopes = @('AppRoleAssignment.ReadWrite.All', 'Application.Read.All',
                     'DeviceManagementManagedDevices.ReadWrite.All', 'DeviceManagementConfiguration.ReadWrite.All')
    if ($AssignToGroupName) { $graphScopes += @('Group.Read.All', 'DeviceManagementScripts.ReadWrite.All') }
    $mgContext = Get-MgContext
    # A ReadWrite permission includes its Read counterpart; app-only sessions list their application permissions here too.
    $missingScopes = @($graphScopes | Where-Object { $mgContext -and $mgContext.Scopes -notcontains $_ -and $mgContext.Scopes -notcontains ($_ -replace '\.Read\.', '.ReadWrite.') })
    if (-not $mgContext -or $mgContext.TenantId -ne $TenantId -or $missingScopes) {
        Log-Info "Signing in to Microsoft Graph (scopes: $($graphScopes -join ', '))..."
        Connect-MgGraph -TenantId $TenantId -Scopes $graphScopes -NoWelcome -ErrorAction Stop
        $script:ConnectedGraph = $true
    } else {
        Log-Info "Using the existing Microsoft Graph session ($(if ($mgContext.Account) { $mgContext.Account } else { "app $($mgContext.AppName)" }))."
    }

    # -------------------------------------------------------------------
    # 3. Resource provider (SETUP step 1)
    # -------------------------------------------------------------------
    $state = Invoke-Az -Arguments @('provider', 'show', '--namespace', $ResourceProvider, '--query', 'registrationState', '-o', 'tsv')
    if ($state -ne 'Registered') {
        Log-Info "Registering resource provider $ResourceProvider (state: $state)..."
        Invoke-Az -Arguments @('provider', 'register', '--namespace', $ResourceProvider, '-o', 'none') | Out-Null
        $deadline = (Get-Date).AddSeconds($ProviderWaitSec)
        while ((Invoke-Az -Arguments @('provider', 'show', '--namespace', $ResourceProvider, '--query', 'registrationState', '-o', 'tsv')) -ne 'Registered') {
            if ((Get-Date) -gt $deadline) { Stop-Deployment "Resource provider $ResourceProvider still not registered after $ProviderWaitSec seconds. Run the script again later." }
            Log-Info "Waiting for resource provider $ResourceProvider..."
            Start-Sleep -Seconds 15
        }
    }
    Log-Info "Resource provider $ResourceProvider registered."

    # -------------------------------------------------------------------
    # 4. Device category and assignment filter (SETUP steps 2 and 3)
    # -------------------------------------------------------------------
    $category = @(Invoke-GraphGetAll -Uri '/v1.0/deviceManagement/deviceCategories' | Where-Object { $_.displayName -eq $CategoryName })
    if ($category.Count -gt 1) { Stop-Deployment "More than one device category is named '$CategoryName'. Remove the duplicates first." }
    if ($category.Count -eq 1) {
        Log-Info "Device category '$CategoryName' already exists."
    } else {
        Invoke-MgGraphRequest -Method POST -Uri '/v1.0/deviceManagement/deviceCategories' -Body @{
            displayName = $CategoryName
            description = 'Device is still being deployed; apps with the Staging filter wait.'
        } -ErrorAction Stop | Out-Null
        Log-Info "Device category '$CategoryName' created."
    }

    $filters = @(Invoke-GraphGetAll -Uri '/beta/deviceManagement/assignmentFilters' | Where-Object { $_.displayName -ceq $FilterName })
    if ($filters.Count -gt 1) { Stop-Deployment "More than one assignment filter is named '$FilterName'. Pass -FilterName with a unique name." }
    if ($filters.Count -eq 1) {
        if ($filters[0].rule -ne $FilterRule -or $filters[0].platform -ne 'windows10AndLater') {
            Log-Warning "Assignment filter '$FilterName' exists with another rule or platform ($($filters[0].platform): $($filters[0].rule)). It is left as it is; check it (docs/SETUP.md, step 3)."
        } else {
            Log-Info "Assignment filter '$FilterName' already exists."
        }
    } else {
        Invoke-MgGraphRequest -Method POST -Uri '/beta/deviceManagement/assignmentFilters' -Body @{
            displayName                    = $FilterName
            description                    = 'Devices in the Staging category. Use with Exclude on apps that can wait.'
            platform                       = 'windows10AndLater'
            rule                           = $FilterRule
            assignmentFilterManagementType = 'devices'
        } -ErrorAction Stop | Out-Null
        Log-Info "Assignment filter '$FilterName' created."
    }
    Log-Info "Add the filter (Exclude) to the Required assignments of the apps that can wait yourself (docs/SETUP.md, step 4)."

    # -------------------------------------------------------------------
    # 5. Resource group, Automation account, managed identity, Graph permission (SETUP steps 5 and 6)
    # -------------------------------------------------------------------
    if ((Invoke-Az -Arguments @('group', 'exists', '--name', $ResourceGroupName)) -ne $true) {
        Invoke-Az -Arguments @('group', 'create', '--name', $ResourceGroupName, '--location', $Location, '-o', 'none') | Out-Null
    }
    Log-Info "Resource group ready."

    $aa = Invoke-Arm -Method GET -Url "$ArmBase`?api-version=$ApiAutomation" -AllowFailure
    if (-not $aa) {
        Log-Info "Creating Automation account..."
        $aa = Invoke-Arm -Method PUT -Url "$ArmBase`?api-version=$ApiAutomation" -Body @{
            location   = $Location
            identity   = @{ type = 'SystemAssigned' }
            properties = @{ sku = @{ name = 'Basic' } }
        }
    } elseif ($aa.identity.type -notmatch 'SystemAssigned') {
        if ($aa.identity.type -match 'UserAssigned') {
            Stop-Deployment "Automation account '$AutomationAccountName' has a user-assigned identity only. Turn on the system-assigned identity yourself (docs/SETUP.md, step 5), then run the script again."
        }
        Log-Info "Turning on the system-assigned managed identity..."
        $aa = Invoke-Arm -Method PATCH -Url "$ArmBase`?api-version=$ApiAutomation" -Body @{ identity = @{ type = 'SystemAssigned' } }
    }
    # Child resources (runtime environment, runbook) go in the region of the account, which may differ from -Location.
    $AccountLocation = if ($aa.location) { [string]$aa.location } else { $Location }
    $principalId = $aa.identity.principalId
    if (-not $principalId) { Stop-Deployment "No managed identity principal ID returned for '$AutomationAccountName'." }
    Log-Info "Automation account ready; managed identity: $principalId"

    Log-Info "Waiting until the managed identity is visible in Entra ID..."
    $deadline = (Get-Date).AddSeconds($PropagationWaitSec)
    $miSp = $null
    while (-not $miSp -and (Get-Date) -lt $deadline) {
        try { $miSp = Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals/$principalId" -ErrorAction Stop } catch { Start-Sleep -Seconds 10 }
    }
    if (-not $miSp) { Stop-Deployment "Managed identity not visible in Entra ID after $PropagationWaitSec seconds. Run the script again in a few minutes." }

    $graphSp = (Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals?`$filter=appId eq '$GraphAppId'" -ErrorAction Stop).value | Select-Object -First 1
    $role    = $graphSp.appRoles | Where-Object { $_.value -eq $GraphAppRoleValue -and $_.allowedMemberTypes -contains 'Application' }
    if (-not $role) { Stop-Deployment "Graph app role $GraphAppRoleValue not found." }
    $existing = (Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -ErrorAction Stop).value |
        Where-Object { $_.appRoleId -eq $role.id -and $_.resourceId -eq $graphSp.id }
    if ($existing) {
        Log-Info "Graph permission $GraphAppRoleValue already granted."
    } else {
        Invoke-MgGraphRequest -Method POST -Uri "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -Body @{
            principalId = $principalId
            resourceId  = $graphSp.id
            appRoleId   = $role.id
        } -ErrorAction Stop | Out-Null
        Log-Info "Graph permission $GraphAppRoleValue granted."
    }

    # -------------------------------------------------------------------
    # 6. Runtime environment and runbook (SETUP step 7)
    # -------------------------------------------------------------------
    $envUrl = "$ArmBase/runtimeEnvironments/$RuntimeEnvironmentName`?api-version=$ApiRuntime"
    $runtimeEnv = Invoke-Arm -Method GET -Url $envUrl -AllowFailure
    if (-not $runtimeEnv) {
        Log-Info "Creating runtime environment $RuntimeEnvironmentName ($RuntimeLanguage $RuntimeVersion, Az $AzVersion)..."
        Invoke-Arm -Method PUT -Url $envUrl -Body @{
            location   = $AccountLocation
            properties = @{
                runtime         = @{ language = $RuntimeLanguage; version = $RuntimeVersion }
                defaultPackages = @{ Az = $AzVersion }
            }
        } | Out-Null
    } else {
        Log-Info "Runtime environment $RuntimeEnvironmentName already exists ($($runtimeEnv.properties.runtime.language) $($runtimeEnv.properties.runtime.version))."
    }

    # Az.Accounts as a separate package: with PowerShell 7.6 and Az 15.4.0 as the default package only,
    # the job failed with "Disable-AzContextAutosave ... is not recognized" (docs/SETUP.md, step 7).
    $pkgUrl = "$ArmBase/runtimeEnvironments/$RuntimeEnvironmentName/packages/Az.Accounts?api-version=$ApiRuntime"
    $pkg = Invoke-Arm -Method GET -Url $pkgUrl -AllowFailure
    if (-not $pkg -or [string]$pkg.properties.provisioningState -eq 'Failed') {
        Log-Info "Adding package Az.Accounts $AzAccountsVersion..."
        Invoke-Arm -Method PUT -Url $pkgUrl -Body @{
            properties = @{ contentLink = @{ uri = "$GalleryPackageUrl/Az.Accounts/$AzAccountsVersion" } }
        } | Out-Null
    }
    Wait-Package -Name 'Az.Accounts'

    $rbUrl = "$ArmBase/runbooks/$RunbookName`?api-version=$ApiRuntime"
    $rb = Invoke-Arm -Method GET -Url $rbUrl -AllowFailure
    if (-not $rb) {
        Invoke-Arm -Method PUT -Url $rbUrl -Body @{
            location   = $AccountLocation
            properties = @{ runbookType = 'PowerShell'; runtimeEnvironment = $RuntimeEnvironmentName; logProgress = $false; logVerbose = $false; draft = @{} }
        } | Out-Null
        Log-Info "Runbook $RunbookName created."
    } elseif ($rb.properties.runtimeEnvironment -ne $RuntimeEnvironmentName) {
        Invoke-Arm -Method PATCH -Url $rbUrl -Body @{ properties = @{ runtimeEnvironment = $RuntimeEnvironmentName } } | Out-Null
        Log-Info "Runbook $RunbookName linked to $RuntimeEnvironmentName."
    }
    # Compare without line-ending differences; the service may store the text with other line endings.
    $runbookText = [System.IO.File]::ReadAllText($RunbookFile)
    $wanted = ($runbookText -replace "`r`n", "`n").Trim()
    $published = Invoke-Arm -Method GET -Url "$ArmBase/runbooks/$RunbookName/content?api-version=$ApiRuntime" -AllowFailure
    if ($published -is [string] -and (($published -replace "`r`n", "`n").Trim() -eq $wanted)) {
        Log-Info "Runbook $RunbookName is already published with this code."
    } else {
        Invoke-Arm -Method PUT -Url "$ArmBase/runbooks/$RunbookName/draft/content?api-version=$ApiRuntime" -Body $runbookText -ContentType 'text/powershell' | Out-Null
        # The draft upload can finish after the call returns: publish only once the draft holds this code.
        $deadline = (Get-Date).AddSeconds($PublishWaitSec)
        do {
            Start-Sleep -Seconds 5
            $draft = Invoke-Arm -Method GET -Url "$ArmBase/runbooks/$RunbookName/draft/content?api-version=$ApiRuntime" -AllowFailure
            $draftOk = $draft -is [string] -and (($draft -replace "`r`n", "`n").Trim() -eq $wanted)
        } while (-not $draftOk -and (Get-Date) -lt $deadline)
        if (-not $draftOk) { Stop-Deployment "The draft of runbook $RunbookName does not hold the new code after $PublishWaitSec seconds." }
        Invoke-Arm -Method POST -Url "$ArmBase/runbooks/$RunbookName/publish?api-version=$ApiRuntime" | Out-Null
        $deadline = (Get-Date).AddSeconds($PublishWaitSec)
        do {
            Start-Sleep -Seconds 10
            $published = Invoke-Arm -Method GET -Url "$ArmBase/runbooks/$RunbookName/content?api-version=$ApiRuntime" -AllowFailure
            $publishedOk = $published -is [string] -and (($published -replace "`r`n", "`n").Trim() -eq $wanted)
        } while (-not $publishedOk -and (Get-Date) -lt $deadline)
        if (-not $publishedOk) { Stop-Deployment "Runbook $RunbookName not published with the new code after $PublishWaitSec seconds." }
        Log-Info "Runbook $RunbookName imported, linked to $RuntimeEnvironmentName and published."
    }

    # -------------------------------------------------------------------
    # 7. Webhook and schedule (SETUP steps 8 and 9)
    # -------------------------------------------------------------------
    $whUrl = "$ArmBase/webhooks/$WebhookName`?api-version=$ApiWebhook"
    $webhook = Invoke-Arm -Method GET -Url $whUrl -AllowFailure
    if ($webhook -and $RotateWebhook) {
        Invoke-Arm -Method DELETE -Url $whUrl | Out-Null
        Log-Info "Existing webhook $WebhookName deleted (-RotateWebhook). Devices and overlays with the old URL get HTTP 404 until they have the new one."
        $webhook = $null
    }
    if (-not $webhook) {
        $newUrl = Invoke-Arm -Method POST -Url "$ArmBase/webhooks/generateUri?api-version=$ApiWebhook"
        if (-not ($newUrl -is [string]) -or $newUrl -notmatch '^https://') { Stop-Deployment "Could not generate a webhook URL." }
        $expiry = [datetime]::UtcNow.AddDays($WebhookExpiryDays).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
        Invoke-Arm -Method PUT -Url $whUrl -Body @{
            name       = $WebhookName
            properties = @{ isEnabled = $true; uri = $newUrl; expiryTime = $expiry; runbook = @{ name = $RunbookName } }
        } | Out-Null
        $WebhookUrlText = $newUrl
        Log-Info "Webhook $WebhookName created, valid until $expiry (UTC). Its URL cannot be read back later; the copies below keep it."
    } else {
        Log-Info "Webhook $WebhookName already exists (expires $($webhook.properties.expiryTime))."
        if (-not $WebhookUrlText) {
            Log-Warning "The URL of an existing webhook cannot be read back. Pass it with -WebhookUrl, or use -RotateWebhook for a new one. The client copy and the overlay.ini snippet are not written."
        }
    }

    $schedUrl = "$ArmBase/schedules/$ScheduleName`?api-version=$ApiAutomation"
    if (-not (Invoke-Arm -Method GET -Url $schedUrl -AllowFailure)) {
        Invoke-Arm -Method PUT -Url $schedUrl -Body @{
            name       = $ScheduleName
            properties = @{
                description = 'Safety net: clears Staging on devices that enrolled more than 8 hours ago.'
                startTime   = [datetime]::UtcNow.AddMinutes(15).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
                frequency   = 'Hour'
                interval    = $ScheduleIntervalHours
                timeZone    = 'UTC'
            }
        } | Out-Null
        Log-Info "Schedule $ScheduleName created (every $ScheduleIntervalHours hours)."
    } else {
        Log-Info "Schedule $ScheduleName already exists."
    }
    $links = @((Invoke-Arm -Method GET -Url "$ArmBase/jobSchedules?api-version=$ApiAutomation").value |
        Where-Object { $_.properties.runbook.name -eq $RunbookName -and $_.properties.schedule.name -eq $ScheduleName })
    if ($links.Count -eq 0) {
        Invoke-Arm -Method PUT -Url "$ArmBase/jobSchedules/$([guid]::NewGuid().Guid)?api-version=$ApiAutomation" -Body @{
            properties = @{ schedule = @{ name = $ScheduleName }; runbook = @{ name = $RunbookName }; parameters = @{} }
        } | Out-Null
        Log-Info "Runbook linked to schedule $ScheduleName (no parameters: the sweep)."
    } else {
        Log-Info "Runbook already linked to schedule $ScheduleName."
    }

    # -------------------------------------------------------------------
    # 8. Smoke test: one sweep, like the schedule runs it
    # -------------------------------------------------------------------
    # The sweep clears Staging on devices that enrolled more than 8 hours ago. When the category already
    # holds such devices, the test would change them, so it is skipped; the schedule does that job later.
    $filter = [uri]::EscapeDataString("deviceCategoryDisplayName eq '$CategoryName'")
    $inStaging = @(Invoke-GraphGetAll -Uri "/beta/deviceManagement/managedDevices?`$filter=$filter&`$select=id,enrolledDateTime")
    $old = @($inStaging | Where-Object { $_.enrolledDateTime -and ([datetime]$_.enrolledDateTime).ToUniversalTime() -lt [datetime]::UtcNow.AddHours(-8) })
    if ($old.Count -gt 0) {
        Log-Warning "Smoke test skipped: $($old.Count) device(s) are in '$CategoryName' and enrolled more than 8 hours ago; the sweep would clear them. Check them in Intune; the schedule clears them at its next run."
    } else {
    $jobId  = [guid]::NewGuid().Guid
    $jobUrl = "$ArmBase/jobs/$jobId`?api-version=$ApiAutomation"
    Invoke-Arm -Method PUT -Url $jobUrl -Body @{ properties = @{ runbook = @{ name = $RunbookName }; parameters = @{} } } | Out-Null
    Log-Info "Smoke test: sweep job $jobId started; waiting for it to finish (a few minutes)..."
    $deadline = (Get-Date).AddSeconds($JobWaitSec)
    do {
        Start-Sleep -Seconds 15
        $job = Invoke-Arm -Method GET -Url $jobUrl -AllowFailure
    } while ($job.properties.status -notin @('Completed', 'Failed', 'Stopped', 'Suspended') -and (Get-Date) -lt $deadline)
    $streamText = @()
    foreach ($s in @((Invoke-Arm -Method GET -Url "$ArmBase/jobs/$jobId/streams?api-version=$ApiAutomation" -AllowFailure).value)) {
        $full = Invoke-Arm -Method GET -Url "$ArmBase/jobs/$jobId/streams/$($s.properties.jobStreamId)?api-version=$ApiAutomation" -AllowFailure
        if ($full.properties.streamText) { $streamText += [string]$full.properties.streamText }
    }
    $errorLines = @($streamText | Where-Object { $_ -match '\[ERROR\]' })
    if ($job.properties.status -eq 'Completed' -and $errorLines.Count -eq 0) {
        Log-Info "Smoke test passed: job Completed without errors. $(@($streamText | Where-Object { $_ -match 'Devices in Staging' }) -join ' ')"
    } else {
        # A runbook job can end Completed with an [ERROR] line, so check both.
        $detail = if ($errorLines) { $errorLines[0] } elseif ($job.properties.exception) { $job.properties.exception } else { "status $($job.properties.status)" }
        Log-Warning "Smoke test did not pass: $detail"
        Log-Warning "A new Graph permission can take several hours to become active (docs/SETUP.md, step 6). Run the runbook again later from the portal (Start, no parameters) and check the job output."
    }
    }

    # -------------------------------------------------------------------
    # 9. Client script and overlay.ini snippet with the webhook URL (SETUP steps 10.1 and 11)
    # -------------------------------------------------------------------
    $clientPath = ''
    if ($WebhookUrlText) {
        if (-not (Test-Path -LiteralPath $OutputFolder)) { New-Item -Path $OutputFolder -ItemType Directory -Force | Out-Null }
        $client  = Get-Content -LiteralPath $ClientTemplate -Raw
        $pattern = "(?m)^(\`$WebhookUrlStaging\s*=\s*)'[^']*'"
        if ($client -notmatch $pattern) { Stop-Deployment "Setting `$WebhookUrlStaging not found in the client template." }
        $escaped = $WebhookUrlText.Replace("'", "''")
        $client  = [regex]::Replace($client, $pattern, { param($m) $m.Groups[1].Value + "'" + $escaped + "'" })
        $clientPath = Join-Path $OutputFolder 'Invoke-SetStaging.ps1'
        [System.IO.File]::WriteAllText($clientPath, $client, [System.Text.UTF8Encoding]::new($false))
        Log-Info "Client script written: $clientPath"

        $snippetPath = Join-Path $OutputFolder 'overlay-StagingWebhook.ini'
        [System.IO.File]::WriteAllText($snippetPath, "[StagingWebhook]`r`nUrl=$WebhookUrlText`r`n", [System.Text.UTF8Encoding]::new($false))
        Log-Info "overlay.ini section written: $snippetPath (paste it into the overlay.ini of the Autopilot overlay)."
        Log-Warning "Both files contain the webhook URL, which works like a password. Keep them out of source control."

        # ---------------------------------------------------------------
        # 10. Intune platform script (optional, SETUP steps 10.2 and 10.3)
        # ---------------------------------------------------------------
        if ($AssignToGroupName) {
            $groupFilter = [uri]::EscapeDataString("displayName eq '$($AssignToGroupName.Replace("'", "''"))'")
            $groups = @((Invoke-MgGraphRequest -Method GET -Uri "/v1.0/groups?`$filter=$groupFilter&`$select=id,displayName").value)
            if ($groups.Count -ne 1) { Stop-Deployment "Expected exactly one group named '$AssignToGroupName', found $($groups.Count)." }
            $groupId = $groups[0].id

            $scriptBody = @{
                '@odata.type'         = '#microsoft.graph.deviceManagementScript'
                displayName           = $PlatformScriptName
                description           = 'Puts the device in the Staging category during the deployment.'
                scriptContent         = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($clientPath))
                runAsAccount          = 'system'
                enforceSignatureCheck = $false
                fileName              = 'Invoke-SetStaging.ps1'
                runAs32Bit            = $false
            }
            # Match on the exact display name; a PATCH on the wrong script would overwrite someone else's script.
            $sameName = @(Invoke-GraphGetAll -Uri '/beta/deviceManagement/deviceManagementScripts?$select=id,displayName' |
                Where-Object { $_.displayName -ceq $PlatformScriptName })
            if ($sameName.Count -gt 1) { Stop-Deployment "More than one platform script is named '$PlatformScriptName'. Pass -PlatformScriptName with a unique name." }
            $existingScript = $sameName | Select-Object -First 1
            if ($existingScript) {
                Invoke-MgGraphRequest -Method PATCH -Uri "/beta/deviceManagement/deviceManagementScripts/$($existingScript.id)" -Body $scriptBody -ErrorAction Stop | Out-Null
                $scriptId = $existingScript.id
                Log-Info "Platform script updated: $PlatformScriptName"
            } else {
                $created  = Invoke-MgGraphRequest -Method POST -Uri '/beta/deviceManagement/deviceManagementScripts' -Body $scriptBody -ErrorAction Stop
                $scriptId = $created.id
                Log-Info "Platform script created: $PlatformScriptName"
            }

            # /assign replaces all assignments: keep the existing ones and add the group if missing.
            $assignments = @(Invoke-GraphGetAll -Uri "/beta/deviceManagement/deviceManagementScripts/$scriptId/assignments")
            if ($assignments | Where-Object { $_.target.groupId -eq $groupId -and $_.target.'@odata.type' -eq '#microsoft.graph.groupAssignmentTarget' }) {
                Log-Info "Platform script already assigned to group '$AssignToGroupName'."
            } else {
                $targets = @($assignments | ForEach-Object {
                    @{ '@odata.type' = '#microsoft.graph.deviceManagementScriptAssignment'; target = $_.target }
                })
                $targets += @{
                    '@odata.type' = '#microsoft.graph.deviceManagementScriptAssignment'
                    target        = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $groupId }
                }
                Invoke-MgGraphRequest -Method POST -Uri "/beta/deviceManagement/deviceManagementScripts/$scriptId/assign" -Body @{
                    deviceManagementScriptAssignments = $targets
                } -ErrorAction Stop | Out-Null
                Log-Info "Platform script assigned to group '$AssignToGroupName'."
            }

            # The client copy is deleted; the overlay.ini snippet stays, because the overlay needs the URL too.
            Remove-Item -LiteralPath $clientPath -Force
            Log-Info "Local copy of the client script deleted; it now lives only in Intune."
            Log-Info "Next: select '$PlatformScriptName' in your device preparation policy (docs/SETUP.md, step 10.4)."
            $clientPath = "(in Intune: $PlatformScriptName)"
        } else {
            Log-Info "No -AssignToGroupName given: upload $clientPath yourself as a platform script (docs/SETUP.md, step 10)."
        }
    }
}
catch {
    Stop-Deployment "Deployment stopped: $($_.Exception.Message)"
}
finally {
    if ($script:ConnectedGraph) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}

Log-Info "=== Done ==="
Log-Info "Automation account: $AutomationAccountName"
if ($clientPath) { Log-Info "Client script     : $clientPath" }
Log-Info "Log file          : $LogFile"
exit 0
