# Setup

There are two ways to set this up. Both end in the same place.

- **Option A: one script.** Run `deploy/Deploy-StagingCategory.ps1`. It creates and configures the
  Intune and Azure parts, tests the runbook, and can upload the client script to Intune for you.
- **Option B: step by step.** Follow the steps below if you want to see and control every step, or
  if your organization requires changes to go through its own tooling.

## Before you start (both options)

| You need | Why |
|---|---|
| An Azure subscription | For the Automation account |
| Owner or Contributor on the subscription, or on a resource group when `Microsoft.Automation` is already registered | To register the resource provider, and to create the Automation account, runtime environment, runbook, webhook and schedule. The deploy script registers the provider, so it needs the role on the subscription |
| Privileged Role Administrator or Global Administrator in Entra ID | To grant a Graph application permission to the managed identity |
| Intune Administrator | To create the device category and filter, and to upload the platform script |
| PowerShell 7.2 or later with the module `Microsoft.Graph.Authentication` | For the deploy script (Option A) and the permission step (Option B) |
| [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) 2.60 or later | Required for Option A. For Option B only for the `az` commands in steps 1 and 7; the portal works as well |
| The device group of your Autopilot device preparation policy | For the platform script |

```powershell
winget install -e --id Microsoft.AzureCLI
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
```

Downloaded the repository as a zip? Unblock the files first:

```powershell
Get-ChildItem -Recurse | Unblock-File
```

---

# Option A: one script

1. Download or clone this repository.
2. Open PowerShell 7 in the `deploy` folder and run:

```powershell
.\Deploy-StagingCategory.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> `
    -AssignToGroupName '<device group name>'
```

3. Sign in twice when asked: once for Azure, once for Microsoft Graph. Consent to the listed
   permissions for yourself only; leave "Consent on behalf of your organization" unticked.
4. Wait for `=== Done ===`. The script has then:
   - registered the resource provider `Microsoft.Automation` (step 1);
   - created the device category `Staging` and the assignment filter `Staging devices` with the
     rule of step 3 (steps 2 and 3);
   - created the resource group and the Automation account with a system-assigned managed
     identity, and granted that identity `DeviceManagementManagedDevices.ReadWrite.All` (steps 5
     and 6);
   - created the runtime environment `PowerShell-7-Az` (PowerShell 7.6, Az 15.4.0 as the default
     package, Az.Accounts 5.5.5 as a separate package), imported the runbook, linked it to that
     environment and published it (step 7);
   - created the webhook `Set-DeviceStaging`, valid for 365 days, and the schedule
     `Set-DeviceStaging-sweep`, every 4 hours without parameters (steps 8 and 9);
   - run a smoke test (see below);
   - written a filled-in copy of the client script and the file `overlay-StagingWebhook.ini` with
     the `[StagingWebhook]` section to `%USERPROFILE%\StagingCategory` (steps 10.1 and 11);
   - uploaded the client copy as a platform script (SYSTEM, 64-bit, no signature check), added
     your group to its assignments (existing assignments stay), and deleted the local client copy
     (steps 10.2 and 10.3).

Leave out `-AssignToGroupName` if you prefer to upload the client script yourself (step 10).

**Smoke test.** The script starts the runbook once without parameters. That is the sweep the
schedule runs, so one job proves the runtime environment, the managed identity and the Graph
permission without a device. The sweep clears `Staging` on devices that enrolled more than 8 hours
ago; if the category already holds such devices, the script skips the test and logs a warning.
A failed test is also a warning, not an error, because a new Graph permission can take hours to
become active (step 6). Start the runbook again later from the portal (**Start**, no parameters)
and check that the job ends **Completed** without an `[ERROR]` line.

**The webhook URL.** Azure shows the URL of a webhook only when it is created; it cannot be read
back later ([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)).
That is why the script writes it to the client copy and to `overlay-StagingWebhook.ini`. Both files
contain the URL, which works like a password: keep them out of source control. On a later run the
webhook already exists, so the script has no URL: it skips the client copy, the `overlay.ini`
section and the platform script upload, and logs a warning. Then either:

- pass the URL you kept, as a SecureString so it stays out of the command history:
  `-WebhookUrl (Read-Host -AsSecureString 'Webhook URL')`;
- or pass `-RotateWebhook`: the script deletes the webhook and creates a new one. Devices and
  overlays with the old URL get HTTP 404 until they have the new one, so update the platform script
  (with `-AssignToGroupName` the script does that) and `overlay.ini`.

**What stays yours:**

- Step 4: the filter on the Required assignments of the apps that can wait. Only you know which
  apps can wait.
- Step 10.4: select the platform script in your device preparation policy. The script does not
  change the policy.
- Step 11: paste the section from `overlay-StagingWebhook.ini` into `overlay.ini` of the Autopilot
  overlay, or call Clear from your own script.
- Step 2: hide the category prompt in the Company Portal, if you want that.
- The check with a device ([Check that it works](#check-that-it-works)).

| Optional parameter | Default |
|---|---|
| `-Location` | `westeurope` (any public region except Brazil Southeast; see step 5) |
| `-ResourceGroupName` | `rg-staging-category` |
| `-NamePrefix` | `staging` (the account becomes `aa-staging-<hash>`) |
| `-AutomationAccountName` | derived from the prefix; name an existing account to reuse it |
| `-RuntimeEnvironmentName` | `PowerShell-7-Az` |
| `-AzVersion`, `-AzAccountsVersion` | `15.4.0`, `5.5.5` |
| `-FilterName` | `Staging devices` |
| `-WebhookExpiryDays` | `365` (30 to 1825) |
| `-ScheduleIntervalHours` | `4` (1 to 24) |
| `-WebhookUrl` | none; the URL of the existing webhook, as a SecureString |
| `-RotateWebhook` | keep the current webhook; with this switch it is replaced |
| `-PlatformScriptName` | `Staging category - Set Staging` |
| `-OutputFolder` | `%USERPROFILE%\StagingCategory` |

Running the script again is safe: it reuses what exists, and it publishes the runbook again only
when the published code differs from `runbook/Set-DeviceStaging.ps1`. The log is written to
`%LOCALAPPDATA%\Microsoft\IntuneManagementExtension\Logs\Deploy-StagingCategory.log`.

Then go to [Check that it works](#check-that-it-works).

---

# Option B: step by step

## 1. Resource provider Microsoft.Automation

The subscription must have the resource provider `Microsoft.Automation` registered before you can
create the Automation account; otherwise that fails with `MissingSubscriptionRegistration`.
Registering needs the Contributor or Owner role on the subscription
([Microsoft Learn](https://learn.microsoft.com/azure/azure-resource-manager/management/resource-providers-and-types)).

- Portal: **Subscriptions** > your subscription > **Settings** > **Resource providers** >
  `Microsoft.Automation` > **Register**, if its status is not **Registered**.
- Or with the Azure CLI:

```powershell
az provider show --namespace Microsoft.Automation --query registrationState --output tsv
az provider register --namespace Microsoft.Automation   # when the line above does not say Registered
```

The status shows `Registering` first and then `Registered`.

## 2. Device category in Intune

1. [Intune admin center](https://intune.microsoft.com) > **Devices** > **Manage devices** >
   **Device categories** > **Create**
   ([Microsoft Learn](https://learn.microsoft.com/intune/device-management/create-device-categories)).
2. Name: `Staging` (the runbook looks for this exact name; see `$StagingCategoryName` at the top of
   the runbook).

Users of Windows devices can pick a category on the Company Portal website. If you do not want
that, block the category prompt in a Company Portal customization profile before you create the
category (same Microsoft Learn page, "Before you begin").

## 3. Assignment filter

1. **Tenant administration** > **Assignment filters** > **Create** > **Managed devices**. The same
   list is also under **Devices** > **Organize devices** > **Assignment filters**
   ([Microsoft Learn](https://learn.microsoft.com/intune/fundamentals/filters/overview)).
2. Platform: **Windows 10 and later**.
3. Rule syntax:

```
(device.deviceCategory -eq "Staging")
```

![Intune, Tenant admin > Assignment filters, with the filter Staging devices for Windows 10 and later, Managed devices](images/staging-filter-create.png)

*This is where the filter lives: one rule on the device category, for Windows 10 and later.*

## 4. Use the filter on the apps that can wait

For each app that may install after the deployment: open the app > **Properties** >
**Assignments** > **Edit**. On each Required assignment, select **Edit filter** >
**Exclude filtered devices in assignment** and select the filter
([Microsoft Learn](https://learn.microsoft.com/intune/fundamentals/filters/overview)).
This works on assignments to user groups and to device groups.

![The Assignment filters panel of an app assignment: Exclude filtered devices in assignment selected, with the filter Staging devices and the rule (device.deviceCategory -eq "Staging")](images/staging-filter-exclude-app.png)

*Example: the filter on the assignment of an app the overlay does not wait for.*

The result: as long as a device is in `Staging`, it falls outside that assignment. The app only
arrives once `Staging` is cleared, so after the overlay phase (or your own end of the deployment),
at a subsequent check-in.

Do not add the filter to apps the deployment needs, such as the apps selected in the device
preparation policy: while a device is in `Staging`, the filter excludes it.

## 5. Automation account with a managed identity

1. In the Azure portal, create an Automation account. Any name; any public region except Brazil
   Southeast, because runtime environments (step 7) are available "in all public regions except
   Brazil Southeast and Gov clouds"
   ([Microsoft Learn](https://learn.microsoft.com/azure/automation/manage-runtime-environment)).
2. Automation account > **Account Settings** > **Identity** > **System assigned**: **On** >
   **Save** ([Microsoft Learn](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation)).
3. Copy the **Object (principal) ID** shown there.

## 6. Graph permission for the managed identity

The portal cannot grant application permissions to a managed identity, so use Graph PowerShell
(as Global Administrator or Privileged Role Administrator):

```powershell
$principalId = '<managed-identity-object-id>'

Connect-MgGraph -Scopes 'AppRoleAssignment.ReadWrite.All','Application.Read.All'

$graphSp = (Invoke-MgGraphRequest GET "/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'").value[0]
$role    = $graphSp.appRoles | Where-Object { $_.value -eq 'DeviceManagementManagedDevices.ReadWrite.All' -and $_.allowedMemberTypes -contains 'Application' }

Invoke-MgGraphRequest POST "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -Body @{
    principalId = $principalId
    resourceId  = $graphSp.id
    appRoleId   = $role.id
}
```

`00000003-0000-0000-c000-000000000000` is the app ID of Microsoft Graph.

The permission may not work right away. Azure caches managed identity tokens for around 24 hours,
so a role change can take several hours to take effect, and Microsoft offers no way to force a
refresh
([Microsoft Learn](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations)).
Until then the job output shows `Authentication failed` or HTTP 403.

## 7. Runtime environment and runbook

For PowerShell 7.4 and later, Azure Automation has no system-generated runtime environment:
"System-generated Runtime environment is not available for PowerShell 7.4+"
([Microsoft Learn](https://learn.microsoft.com/azure/automation/runtime-environment-overview)).
You create the runtime environment yourself. In the portal, the Az package is added to a
PowerShell runtime environment by default (same Learn page as below); check that it is there.
Through the REST API, set `defaultPackages` yourself: a runtime environment created without it has
no Az. The runbook needs `Az.Accounts` (`Disable-AzContextAutosave`, `Connect-AzAccount`,
`Get-AzAccessToken`); without it the job fails with
`Authentication failed: The term 'Disable-AzContextAutosave' is not recognized ...`.
Use Az 15.4.0 with PowerShell 7.6, the versions the deploy script uses. Only the Az versions
that the runtime environment supports are accepted: the portal shows them when you add the package,
and the REST API refuses any other version with HTTP 400 and lists the supported versions in the
error.

**In the Azure portal**
([Microsoft Learn](https://learn.microsoft.com/azure/automation/manage-runtime-environment)):

1. Automation account > **Overview**: if it is shown, select **Try Runtime environment
   experience**.
2. **Process Automation** > **Runtime Environments** > **Create**.
3. **Basics**: a name, for example `PowerShell-7-Az`; **Language**: PowerShell; **Runtime
   version**: 7.4, or 7.6 when it is offered. Learn lists 7.4; the REST API accepts 7.6, which
   the deploy script uses.
4. **Packages**: add the Az package, version 15.4.0 (or another version the portal offers).
   Then add the package **Az.Accounts** as well (**Add from gallery**). In a test
   with PowerShell 7.6 and Az 15.4.0 as the default package, the job still failed with
   `Disable-AzContextAutosave ... is not recognized` until Az.Accounts was added as a separate package.
   Wait until the package shows **Succeeded** before you start the runbook.
5. **Review + Create** > **Create**.
6. **Process Automation** > **Runbooks** > **Import a runbook** > select
   `runbook/Set-DeviceStaging.ps1`. **Runbook type**: PowerShell. **Runtime environment**: the
   environment from step 3.
7. **Publish** the runbook. A webhook requires a published runbook.

**Or with the Azure CLI** (`az rest` calls the REST API of the same Learn page; the portal and the
REST API are the ways Microsoft documents for runtime environments). Save this as
`runtime.json`:

```json
{
  "location": "<region of the Automation account>",
  "properties": {
    "runtime": { "language": "PowerShell", "version": "7.6" },
    "defaultPackages": { "Az": "15.4.0" }
  }
}
```

`location` is required by the REST API
([Runtime Environments - Create](https://learn.microsoft.com/rest/api/automation/runtime-environments/create?view=rest-automation-2024-10-23)).

```powershell
$account = '/subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.Automation/automationAccounts/<automation-account>'
$api     = 'api-version=2024-10-23'

# Create the runtime environment with Az
az rest --method put --url "https://management.azure.com$account/runtimeEnvironments/PowerShell-7-Az?$api" --body '@runtime.json'

# After importing the runbook (step 6 above): link it to the runtime environment
'{"properties":{"runbookType":"PowerShell","runtimeEnvironment":"PowerShell-7-Az"}}' | Set-Content -Path link.json
az rest --method patch --url "https://management.azure.com$account/runbooks/Set-DeviceStaging?$api" --body '@link.json'
```

`runbookType` is the property name of a runbook in the REST reference
([Runbook - Create Or Update](https://learn.microsoft.com/rest/api/automation/runbook/create-or-update?view=rest-automation-2024-10-23));
the PATCH example on the Learn page above writes it as `type`.

Add Az.Accounts as a separate package too (see step 4 of the portal route); with the REST API: PUT
`$account/runtimeEnvironments/PowerShell-7-Az/packages/Az.Accounts?$api` with a body
`{"properties":{"contentLink":{"uri":"https://www.powershellgallery.com/api/v2/package/Az.Accounts/5.5.5"}}}`
(tested with Az.Accounts 5.5.5). Wait until the package shows `Succeeded`.

The runbook type stays `PowerShell`; the PowerShell version comes from the runtime environment.
A runbook type such as `PowerShell74` is refused. Publish the runbook after linking it.

## 8. Webhook

1. Runbook > **Add webhook** > **Create new webhook**.
2. Enter a name and an expiry date. The portal proposes one year from today.
3. **Copy the URL now.** You cannot retrieve it again after the webhook is created
   ([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)).
4. **Create**.

Treat the URL like a password. You can extend the expiry date as long as the webhook has not
expired; an expired webhook cannot be reactivated (same Learn page, "Update a webhook"). Then
create a new webhook and update the platform script and the overlay configuration.

## 9. Schedule (safety net)

Link the runbook to a recurring schedule, for example every 4 hours. Leave the parameters empty:
without WebhookData the runbook runs the sweep and clears `Staging` on devices that enrolled
more than 8 hours ago (`$SweepMaxAgeHours`). A device without `enrolledDateTime` is judged by
`lastSyncDateTime`.

## 10. Platform script in Intune

1. Copy `client/Invoke-SetStaging.ps1` to a folder of your own, outside the clone of this
   repository, and paste the webhook URL into `$WebhookUrlStaging` there. The webhook URL is a
   secret; this way it never ends up in a commit. When the webhook cannot be reached, the script
   logs a warning and exits with 0 after at most 90 seconds, so the deployment continues; the
   filtered apps then install without waiting.
   While the placeholder is left, the script stops with an error and exits with 1. During the
   deployment that fails the whole deployment: "If a PowerShell script fails, then the deployment
   fails at this point"
   ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
   The apps selected in the policy that come after the scripts (Win32, Microsoft Store, Enterprise
   App Catalog) are then not installed, and the user sees the failure page with **Retry** (and
   **Continue anyway** when **Allow users to skip setup after multiple attempts** is **Yes**).
2. Intune admin center > **Devices** > **Windows** > **Scripts and remediations** > **Platform scripts** >
   **Add** > **Windows 10 and later**
   ([Microsoft Learn](https://learn.microsoft.com/intune/device-management/tools/run-powershell-scripts-windows)):
   - **Basics:** Name, for example `Invoke-SetStaging`; Description optional.
   - **Script settings:**
     - Script location: your copy of `Invoke-SetStaging.ps1`
     - Run this script using the logged on credentials: **No** (runs as SYSTEM)
     - Enforce script signature check: **No** (the script is not signed; with **Yes** it must be
       signed by a trusted publisher)
     - Run script in 64-bit PowerShell host: **Yes**
   - **Scope tags:** optional.
   - **Assignments:** see step 3.
3. Assign it to the device group of your Autopilot device preparation policy.
4. In the device preparation policy, select the script under the scripts allowed during
   deployment. Only selected scripts run during the deployment; other scripts assigned to the
   device group run after it
   ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)).

No device group or device preparation policy yet? Create the device group as described in
[FULL-CHAIN-SETUP.md](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md#1-groups)
step 1 and the policy as in [step 12](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md#12-device-preparation-policy)
there, then do items 3 and 4 above.

The script takes at most 90 seconds. In the [full chain](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md),
the three platform scripts together can take up to about 46 minutes in the worst case: naming about
22 minutes, registration about 22 minutes and staging 1.5 minutes. Set **Minutes allowed before
showing installation error** to that plus the time of the apps selected in the policy.

## 11. Clear at the end of the deployment

- **With the [Autopilot overlay](https://github.com/AdytaNL/autopilot-overlay):** put the same
  webhook URL in `overlay.ini`. Every signed-in user can read that file until the overlay's
  cleanup removes it (see Security in the README). When the overlay's Clear call fails, its
  watchdog sends it again after the restart; the scheduled sweep is the safety net.

```ini
[StagingWebhook]
Url=<staging-webhook-url>
```

- **Without the overlay:** call `Invoke-StagingClearWebhook` from `overlay/StagingClear.ps1` (or
  post the body below yourself) at the moment your deployment is finished.

```json
{"Action":"Clear","EntraDeviceId":"<entra-device-id>","DeviceName":"<computer-name>"}
```

`EntraDeviceId` or `DeviceName` must be filled in; the runbook uses the ID first.

The webhook answers HTTP 202 when the job is queued; that is not yet the result. The apps with
the filter arrive at the next Intune evaluation or check-in of the device after the category is
cleared.

---

# Check that it works

**Without a new device.** `Set` only works on a device that enrolled less than 2 hours ago and
has no category. Intune reports `Unknown` as the category of a new device
(`deviceCategoryDisplayName` in Graph); the runbook treats `Unknown` as no category. To test with an existing test device, set its category to `Staging` by hand
(**Devices** > **All devices** > the device > **Properties** > **Device category**) and send Clear:

```powershell
$url = '<staging-webhook-url>'
Invoke-RestMethod -Method Post -Uri $url -ContentType 'application/json' `
    -Body '{"Action":"Clear","DeviceName":"<test-device-name>"}'
```

The response contains `JobIds`. In the Automation account, open **Jobs** > the job > **Output**.
In Intune, **Devices** > **All devices** shows the category in the **Device category** column (add
it with **Columns** > **Category**); it is empty again after the job. The same call with
`"Action":"Set"` on that device must fail with `Set refused` in the job output.

**With a device.**

1. Deploy a test device through your device preparation policy.
2. On the device, open
   `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Invoke-SetStaging.log`. It shows the
   Entra device ID and the job ID.
3. The runbook job output shows `Category Staging set on '<device>'`.
4. While the category is `Staging`, the apps with the filter are not installed. After the Clear
   call, the job output shows the category was cleared, and the apps install.

# Troubleshooting

When the runbook fails, the job status is **Failed**. The reason is in the job output (the
`[ERROR]` line) or in the exception of the job. The table lists those messages.

| What you see | Likely cause |
|---|---|
| `WebhookUrlStaging is not configured` in the device log | The placeholder is still in the platform script |
| `continuing without Staging` in the device log | The webhook was not reached after 3 attempts; see the line before it |
| `HTTP 400` in the device log | The webhook expired, is disabled, or the token in the URL is wrong |
| `HTTP 404` in the device log | The webhook, runbook or Automation account was not found |
| `no HTTP response` in the device log | No network, a DNS or proxy problem, or the 20-second timeout passed |
| `Set refused: ... more than 2 hours ago` in the job output | Set arrived for a device that enrolled earlier, such as a test with an old device |
| `Set refused: ... already has category` in the job output | The device has another category; the runbook does not replace it. `Unknown` does not count as a category |
| `EntraDeviceId is not a GUID` or `DeviceName is not a valid computer name` | The body was not sent by the platform script or the Clear functions |
| `WebhookData has no request body` | The webhook was called without a body |
| `Category 'Staging' does not exist in Intune` in the job output | Step 2 is missing, or the name differs from `$StagingCategoryName` |
| `Authentication failed: The term 'Disable-AzContextAutosave' is not recognized` in the job output | The runtime environment of the runbook has no Az, or no separate Az.Accounts package, or the runbook is not linked to it (step 7) |
| `Authentication failed` or HTTP 403 in the job output | The managed identity is off, or the Graph permission is missing or not active yet |
| `Managed device not found in Intune after 20 attempts` | The device did not reach Intune within 10 minutes, or the name and ID did not match |
| Apps install while the device is in Staging | The filter is not on that assignment, or it is in Include mode |
| Apps do not install after deployment | They arrive at the next check-in after Clear. Otherwise the Clear call did not arrive or its job failed: with the overlay, see "Still open" or "Giving up" in its watchdog log. The sweep retries the same clear step once the device enrolled more than 8 hours ago; that only helps after a temporary error, so read the error in the job output |

The HTTP codes are the webhook return codes documented by Microsoft
([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)).

# Remove everything

Delete the Automation account (runbook, webhook, schedule and managed identity go with it), the
platform script, the filter from the app assignments, the filter itself and the category. When you
delete a category, devices assigned to it appear as **Unassigned**
([Microsoft Learn](https://learn.microsoft.com/intune/device-management/create-device-categories)).
The marker `HKLM:\Software\IntuneStagingCategory` on the devices does nothing on its own.
