# StagingClear.ps1 - the Clear call to the runbook Set-DeviceStaging (Action = Clear), the same
# functions as in the Autopilot overlay. Needs Log-Info and Log-Warning.
# - Invoke-StagingClearWebhook: at the end of the deployment; reads $StagingWebhookUrl (empty = skip).
# - Invoke-StagingRecoveryWebhook -Url: the same call for a watchdog after the restart; $true/$false.
# See docs/SETUP.md, step 11.

function Get-EntraDeviceId {
    # DeviceId from dsregcmd /status; more attempts when the join may still be in progress
    param([int]$Attempts = 1)
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            foreach ($line in (& dsregcmd.exe /status 2>$null)) {
                if ($line -match '^\s*DeviceId\s*:\s*([0-9a-fA-F-]{36})\s*$') { return $Matches[1].ToLowerInvariant() }
            }
        } catch {
            Log-Warning "Getting EntraDeviceId via dsregcmd failed (attempt $i of $Attempts): $($_.Exception.Message)"
        }
        if ($i -lt $Attempts) { Start-Sleep -Seconds 5 }
    }
    Log-Warning "EntraDeviceId not found - webhook sent without DeviceId"
    return $null
}

function Invoke-StagingClearWebhook {
    # Clears the Intune device category Staging (runbook Set-DeviceStaging, Action = Clear).
    # Same moment as the [Webhook]. If this fails, stagingClearedUtc stays empty and the
    # watchdog sends Clear after the restart.
    if (-not $StagingWebhookUrl) {
        Log-Info "No StagingWebhook URL configured - Staging step skipped"
        return
    }
    $Body = @{
        Action        = 'Clear'
        DeviceName    = $env:COMPUTERNAME
        EntraDeviceId = Get-EntraDeviceId
    } | ConvertTo-Json -Compress
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $null = Invoke-RestMethod -Uri $StagingWebhookUrl -Method Post -Body $Body -ContentType 'application/json' -TimeoutSec 15 -ErrorAction Stop
        } catch {
            Log-Warning "Staging webhook failed (attempt $attempt of 3): $($_.Exception.Message)"
            if ($attempt -lt 3) { Start-Sleep -Seconds 3 }
            continue
        }
        Log-Info "Staging webhook called (Clear) - $Body"
        if (Get-Command -Name 'Update-OverlayState' -ErrorAction SilentlyContinue) {
            try {
                $null = Update-OverlayState -Updates @{ stagingClearedUtc = Format-UtcNow }
            } catch {
                Log-Warning "Writing stagingClearedUtc to state.json failed: $($_.Exception.Message)"
            }
        }
        return
    }
    Log-Warning "Staging webhook did not succeed - the watchdog sends Clear after the restart"
}

function Invoke-StagingRecoveryWebhook {
    # Clears the Intune device category Staging (runbook Set-DeviceStaging, Action = Clear)
    param([string]$Url)
    $body = @{
        Action        = 'Clear'
        DeviceName    = $env:COMPUTERNAME
        EntraDeviceId = Get-EntraDeviceId
    } | ConvertTo-Json -Compress
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $null = Invoke-RestMethod -Uri $Url -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 15 -ErrorAction Stop
            Log-Info "Staging webhook sent by the watchdog (Clear) - $body"
            return $true
        } catch {
            Log-Warning "Staging webhook failed (attempt $attempt of 3): $($_.Exception.Message)"
            if ($attempt -lt 3) { Start-Sleep -Seconds 20 }
        }
    }
    return $false
}
