# Intune staging category

> Part of **[Autopilot V2: from box to desk](https://github.com/AdytaNL/autopilot-v2)**, a chain of five small parts that takes a new Windows laptop from the box to the desk.

**During Windows Autopilot device preparation, the device gets the Intune device category
`Staging`. Apps that can wait have an assignment filter in Exclude mode on that category. At the
end of the deployment the category is cleared, and Intune delivers the apps that were waiting.**

An Azure Automation runbook does the Graph work with its own managed identity. The device gets no
bunch of keys, just a note with one address on it: the webhook. It never holds a Graph token, an
app secret or a certificate.

**The end of the deployment is a moment you choose.** It is the moment something calls `Clear`.
The [Autopilot overlay](https://github.com/AdytaNL/autopilot-overlay) gives you such a moment: at
the first sign-in it shows a "your device is being set up" screen, waits until the essential apps
and policies are on the device or a maximum time has passed, calls `Clear` and restarts the
device once. Without the overlay, call `Clear` from your own script at the point where you consider
the device ready.

## Why

Device preparation installs the apps and scripts you select in the device preparation policy
during OOBE. Other
apps assigned to the device group install after the deployment finishes
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). That is
exactly the wrong moment: the user has just reached the desktop and wants to start working, while
the device is still busy installing.

This repository moves that moment: **it holds apps back until an end moment you choose after
OOBE**, such as the restart of the overlay. Think of the category as a "not just yet" sign on the
device. While `Staging` hangs there, Intune passes the device by with every app that carries the
filter. Take the sign down, and those apps arrive at the next check-in.

Holding them back with a separate device group does not work for apps assigned to user groups:
device group membership does not affect a user assignment.

An assignment filter does. A filter is evaluated when the device enrolls, checks in with Intune,
or whenever a policy is evaluated, and can be added in Include or Exclude mode to an assignment to
a user group or a device group
([Microsoft Learn](https://learn.microsoft.com/intune/fundamentals/filters/overview)). The
property `deviceCategory` is available for Windows
([Microsoft Learn](https://learn.microsoft.com/intune/fundamentals/filters/ref-device-properties)).

So:

- while the device is being deployed, its category is `Staging`;
- apps that can wait are assigned with the filter `(device.deviceCategory -eq "Staging")` in
  **Exclude** mode;
- when the deployment is finished, the category is cleared and those apps install at the next
  Intune evaluation or check-in of the device, not at the same second.

You create the filter once, under **Tenant admin** > **Assignment filters** > **Create**: platform
**Windows 10 and later**, rule `device.deviceCategory -eq "Staging"`. One rule, and Intune
recognises every device wearing the `Staging` sign.

![Intune, Tenant admin > Assignment filters, with the filter Staging devices for Windows 10 and later, Managed devices](docs/images/staging-filter-create.png)

*This is where the filter lives: one rule on the device category, for Windows 10 and later.*

Then you attach it to an app that can wait, meaning an app the overlay does not wait for: open
that app's assignment and, under **Filter**, choose **Exclude filtered devices in assignment** with
**Staging devices**. In the steps for the full chain, no app gets the filter yet; you add it later
to apps that can wait.

![The Assignment filters panel of an app assignment: Exclude filtered devices in assignment selected, with the filter Staging devices and the rule (device.deviceCategory -eq "Staging")](docs/images/staging-filter-exclude-app.png)

*Example: the filter on the assignment of an app the overlay does not wait for.*

The result: as long as the device is in `Staging`, it falls outside that assignment. The app only
arrives once the overlay has cleared `Staging`, so after the overlay phase, at a subsequent
check-in.

```
Device, OOBE (platform script Invoke-SetStaging, SYSTEM)
        |  HTTPS POST webhook  {"Action":"Set","EntraDeviceId":"...","DeviceName":"..."}
        v
Azure Automation runbook Set-DeviceStaging (system-assigned managed identity)
        |  validates the input, finds the managed device (Entra device ID, then device name;
        |  retries up to 10 minutes), refuses if it enrolled more than 2 hours ago or already
        |  has another category, then links it to the category Staging (Graph beta)
        v
Intune: apps with the Staging filter (Exclude) are held back

Device, end of deployment (overlay or your own script)
        |  HTTPS POST webhook  {"Action":"Clear","EntraDeviceId":"...","DeviceName":"..."}
        v
Runbook: clears the category if it is Staging  ->  apps arrive at the next check-in

Schedule (no WebhookData): the runbook clears Staging on devices that enrolled more than 8 hours ago
```

## What it looks like in the logs

This is one device from my test setup, seen from both sides. Times are in UTC. Only the key lines are shown; the
device name has been replaced and the IDs and the enrollment time have been left out.

The Azure side, the job streams of the runbook. During OOBE the platform script sends `Set`: the
runbook finds the freshly enrolled device with the category `Unknown` and puts it in `Staging`.
Just over twenty minutes later, at the first sign-in, `Clear` arrives and the category is empty
again:

```
2026-12-13 16:02:27 [INFO] Runbook started (webhook). Action: Set | Device: DESKTOP-EXAMPLE
2026-12-13 16:02:32 [INFO] Managed device found: DESKTOP-EXAMPLE | current category: 'Unknown'
2026-12-13 16:02:32 [INFO] Category Staging set on 'DESKTOP-EXAMPLE'
2026-12-13 16:23:35 [INFO] Runbook started (webhook). Action: Clear | Device: DESKTOP-EXAMPLE
2026-12-13 16:23:40 [INFO] Managed device found: DESKTOP-EXAMPLE | current category: 'Staging'
2026-12-13 16:23:41 [INFO] Category of 'DESKTOP-EXAMPLE' is now ''
```

The device side, around that same moment, in the log of the
[Autopilot overlay](https://github.com/AdytaNL/autopilot-overlay):

```
2026-12-13 16:23:01 [INFO] [PersonaFiction] Staging webhook called (Clear)
```

Side by side: the device calls at 16:23:01, the job starts in Azure at 16:23:35 and the category
is empty at 16:23:41. Forty seconds from call to result, and the device never held a Graph token.

These lines show the category being set and cleared. That apps with the filter wait in between
follows from how Intune evaluates assignment filters (see above); this test did not check that
part separately.

## The full chain

This repository is one part of a zero-touch setup for Windows Autopilot device preparation. Each part
works on its own. Used together, this is what runs in each phase:

| Phase | What runs | How it reaches the device | What it calls |
|---|---|---|---|
| **1. OOBE** (device preparation, before the desktop) | `Register-CorporateIdentifier.ps1` ([autopilot-corporate-identifier-registration](https://github.com/AdytaNL/autopilot-corporate-identifier-registration)) | Platform script, **selected** in the device preparation policy | Azure Function: adds the device as a corporate identifier |
| | `Set-ComputerName.ps1` ([intune-naming-authority](https://github.com/AdytaNL/intune-naming-authority)) | Platform script, **selected** | Azure Function: claims a unique computer name. The new name takes effect at the restart in phase 3 |
| | `Invoke-SetStaging.ps1` ([intune-staging-category](https://github.com/AdytaNL/intune-staging-category)) | Platform script, **selected** | Automation runbook webhook, `Set`: the device gets the category `Staging` |
| | AutopilotOverlay ([autopilot-overlay](https://github.com/AdytaNL/autopilot-overlay)) and the apps that must be there before the first sign-in, for example Microsoft 365 Apps | Win32 apps, **selected** | |
| **2. First sign-in** | AutopilotOverlay: a full-screen status screen that waits until every check in `overlay.ini` is green | Already installed in phase 1 | |
| | The apps the overlay waits for, for example a browser and TriggerWHfB ([trigger-whfb](https://github.com/AdytaNL/trigger-whfb)) | Assigned to the device group, **not selected**, and **without** the `Staging` filter | |
| **3. Overlay done** (checks green or time limit reached) | AutopilotOverlay | | Runbook webhook `Clear` (`[StagingWebhook]`): the category `Staging` is removed. Then one restart |
| | Apps that can wait | Assigned with the `Staging` filter in Exclude mode | Arrive at the next check-in after `Clear` |
| **4. After the restart** | TriggerWHfB starts the Windows Hello for Business setup as soon as the user has a PRT. The overlay has removed itself | | |

Only the apps and scripts that are selected in the device preparation policy run during OOBE. Other
apps and scripts assigned to the device group install after the deployment
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview#enrollment-time-grouping)).
An app the overlay waits for must not get the `Staging` filter: it would only arrive after `Clear`,
so its check never turns green. The overlay then sends `Clear` only as its fallback, when the
countdown reaches `MinimumSeconds`, and the user waits the full time for nothing.

Set the parts up in this order: registration, naming authority, staging category, TriggerWHfB, and
the overlay last, because its `overlay.ini` needs the `Staging` webhook URL and the marker of
TriggerWHfB.

Step by step for the whole chain, including the groups, the assignments and the device preparation
policy: [FULL-CHAIN-SETUP.md](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md).

## What the parts do

**Runbook `runbook/Set-DeviceStaging.ps1`** (PowerShell 7, Azure Automation)

- Validates the input first: `EntraDeviceId` must be a GUID, `DeviceName` a computer name
  (letters, digits and hyphens, at most 15). Anything else ends the job as Failed before Graph is
  called.
- `Action=Set`: looks up the managed device by `azureADDeviceId` and, if that finds nothing or no
  ID was sent, by `deviceName`. It tries 20 times, 30 seconds apart, because the device may not be
  in Intune yet. With more than one match it uses the most recent enrollment. It refuses (job
  Failed, nothing changed) when the device enrolled more than 2 hours ago (`$SetMaxAgeHours`), when
  the enrollment time is unknown, or when the device already has another category. Intune reports
  `Unknown` as the category of a new device; the runbook treats `Unknown` and an empty category as
  no category. A device that is already in `Staging` is left as it is. When the device is not
  found, the job is Failed and nothing is changed.
- `Action=Clear`: clears the category, but only when it is `Staging`. A device with any other
  category is not touched. The runbook reads the device back; the job is Failed if it is still
  `Staging`.
- No WebhookData (schedule): finds all devices in `Staging` that enrolled more than 8 hours ago
  and clears their category. A device without `enrolledDateTime` is judged by `lastSyncDateTime`.
  This is the safety net for devices whose Clear call never arrived. A webhook call never starts
  the sweep: a webhook without a body, or with a body that is not valid JSON, ends the job as
  Failed.
- On every failure the runbook writes an `[ERROR]` line to the job output and then throws the
  same text. The job status is then **Failed**, and the reason is in the output or in the
  exception of the job. Azure Automation sets Failed on a terminating error
  ([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-runbook-execution#errors));
  `exit 1` would leave the job Completed. A run without errors ends as **Completed**.
- Accepts `WebhookData` as an object or as a JSON string.
- Retries a Graph call on HTTP 429 and 5xx (3 attempts), waiting as long as `Retry-After` says.
- Authenticates with `Connect-AzAccount -Identity` and a Graph token from `Get-AzAccessToken`.
- Stops with an error if the category `Staging` does not exist.

Intune keeps one category per device (`deviceCategory` is a single relationship of a managed
device in Graph). The runbook therefore clears the category at the end instead of setting another
one, so the category is free for other use after deployment. `Set` never replaces a category that
is already there.

**Platform script `client/Invoke-SetStaging.ps1`** (Intune, SYSTEM, 64-bit)

- Reads the Entra device ID from `dsregcmd /status` and posts `Action=Set` with that ID and the
  computer name. Without an ID, the runbook looks the device up by name.
- Tries the webhook 3 times (20 seconds timeout, 15 seconds apart): at most 3 x 20 s + 2 x 15 s =
  90 seconds. With the other two platform scripts of the full chain, the scripts can take up to
  about 46 minutes together; see [docs/SETUP.md](docs/SETUP.md#10-platform-script-in-intune).
- **Fail-open:** if the webhook cannot be reached, the script logs a warning and exits with 0.
  An unreachable webhook never fails the deployment; without `Staging` the filtered apps simply
  install earlier, as they would without this repository.
- Stops with an error and exits with 1 while the webhook URL is still the placeholder. For a script
  selected in the device preparation policy, that fails the whole deployment. Microsoft Learn: "If a
  PowerShell script fails, then the deployment fails at this point." Win32, Microsoft Store and
  Enterprise App Catalog apps selected in the policy come after the scripts, so they are not
  installed either
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
  The user sees the failure page with **Retry**, and with **Allow users to skip setup after
  multiple attempts** on **Yes** also **Continue anyway**, which lets the deployment fail, signs the
  user in and goes to the desktop
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-autopilot-policy)).
  Test the script on one device before you select it in a policy that others use.
- Writes a marker (`HKLM:\Software\IntuneStagingCategory`, value `Invoke-SetStaging`) so it runs
  once per device. A marker that cannot be written is a warning, not an error.
- Logs to `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Invoke-SetStaging.log`.

**Clear call `overlay/StagingClear.ps1`**

The functions the Autopilot overlay uses to post `Action=Clear`, with `Get-EntraDeviceId`:
`Invoke-StagingClearWebhook` when the overlay finishes, `Invoke-StagingRecoveryWebhook -Url` for
its watchdog. Each tries three times. Use them in your own end-of-deployment script if you do not
use the overlay.

Who tries again when Clear does not arrive: with the overlay, its watchdog after the restart
(at every startup, until the call succeeds or the watchdog gives up after a number of days); the
scheduled sweep of the runbook is the safety net. A successful call (HTTP 202) only means that
Azure Automation has queued the job
([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)); whether the
category was cleared is in the job output. If the job fails, the sweep runs the same clear step
again once the device enrolled more than 8 hours ago. That fixes a temporary error; an error that
persists (for example a missing permission) makes the sweep fail as well, so check the job output.

## Repository layout

```
runbook/
  Set-DeviceStaging.ps1      Azure Automation runbook (Set, Clear, sweep)
client/
  Invoke-SetStaging.ps1      platform script for the device preparation policy
overlay/
  StagingClear.ps1           the Clear call (overlay and watchdog functions)
deploy/
  Deploy-StagingCategory.ps1 one-script setup (Intune, Azure, permission, test, platform script)
tests/
  Test-Runbook.ps1           offline tests for the runbook (PowerShell 7)
  Test-Client.ps1            offline tests for the platform script and the Clear call (PowerShell 5.1)
docs/
  SETUP.md                   setup step by step
```

## Requirements

- Intune and an Azure subscription for one Automation account.
- Windows Autopilot device preparation (Autopilot V2).
- Rights to create the device category and assignment filter in Intune, to create an Automation
  account, and to grant a Graph application permission to its managed identity.

## Permissions

The managed identity needs one Microsoft Graph application permission:
`DeviceManagementManagedDevices.ReadWrite.All`. Microsoft lists it for reading device categories,
listing managed devices and updating a managed device
([List deviceCategories](https://learn.microsoft.com/graph/api/intune-shared-devicecategory-list?view=graph-rest-beta),
[List managedDevices](https://learn.microsoft.com/graph/api/intune-devices-manageddevice-list),
[Update managedDevice](https://learn.microsoft.com/graph/api/intune-devices-manageddevice-update?view=graph-rest-beta)).

## Security

- **The webhook URL is the credential.** It contains a token that starts the runbook without any
  further authentication; Microsoft says to treat it like a password
  ([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)).
- **Where the URL is:** in the platform script, so anyone who can read platform scripts in Intune,
  or a local administrator on a device, can read it. With the overlay it is also in `overlay.ini`
  on the device, which every signed-in user can read until the overlay's cleanup removes the file.
- **What someone with the URL can do:**
  - *Set:* only on a device that enrolled less than 2 hours ago and has no category (or
    `Unknown`), and only if
    they know its name or Entra device ID. That holds back the filtered apps on that device until
    a Clear call arrives or the sweep clears the category (after 8 hours, at the next scheduled
    run).
  - *Clear:* on any device that is in `Staging`, if they know its name or ID. Its filtered apps
    then install before the end of the deployment.
  - *Start jobs:* every call starts a job in the Automation account. A call for a device that does
    not exist keeps looking for about 10 minutes before it fails, which uses job run time.
  - Nothing else: the webhook returns only a job ID, the input is validated before it reaches a
    Graph filter, and the runbook changes no category other than `Staging`.
- **The managed identity** holds `DeviceManagementManagedDevices.ReadWrite.All`, which covers more
  than categories. Anyone who can edit runbooks in the Automation account can use it, so keep
  Contributor and Owner rights there to the people who already manage Intune.
- Azure Automation logs the webhook input with each job
  ([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)): device
  name and Entra device ID.

## Limitations

- Uses the Graph beta endpoint. Microsoft notes that beta APIs change more often than v1.0.
- Clearing links the device to the empty category ID (`00000000-0000-0000-0000-000000000000`)
  through `PUT .../deviceCategory/$ref`. Microsoft Learn does not document this way of clearing a
  category; it has been tested in practice. Because it is undocumented, the runbook reads the
  device back after every Clear and fails the job if the category is still `Staging`.
- After Clear, the apps arrive at the next Intune evaluation or check-in of the device, not
  immediately.
- The sweep uses `lastSyncDateTime` only when `enrolledDateTime` is missing. A device that keeps
  syncing then never looks old; check the job output for those devices.
- The category name `Staging`, the Set limit (2 hours) and the sweep age (8 hours) are settings at
  the top of the runbook. If you rename the category, change the filter rule too.
- Apps that the deployment needs before the end must not have the filter: while the category is
  `Staging`, Intune excludes them.
- A Set job looks for the device for up to 10 minutes. If the Clear call arrives in that time, Clear
  finds no `Staging` and changes nothing, and the Set job sets `Staging` afterwards: the device then
  stays in `Staging` until the sweep clears it.

## Tests

The `tests` folder contains offline tests. Graph, Az, the webhook, the registry and `dsregcmd` are
replaced by mocks, so nothing is called and nothing on the machine changes (logs and the test
marker go to `%TEMP%\intune-staging-category-tests`).

```powershell
pwsh -NoProfile -File .\tests\Test-Runbook.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Client.ps1
```

Each script prints a table and exits with the number of failed checks.

## Setup

**Option A: one script.** From PowerShell 7 in the `deploy` folder:

```powershell
.\Deploy-StagingCategory.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> `
    -AssignToGroupName '<device group name>'
```

It creates the category, the filter and the Azure resources, grants the permission, runs one sweep
job as a test, writes the client script and an `overlay.ini` section with the webhook URL, and
uploads the client script to Intune. Adding the filter to your app assignments and selecting the
script in your device preparation policy stay yours. Details:
[docs/SETUP.md](docs/SETUP.md#option-a-one-script).

**Option B: step by step.** Every step in the portal or with commands:
[docs/SETUP.md](docs/SETUP.md#option-b-step-by-step).

## License

MIT. See [LICENSE](LICENSE).
