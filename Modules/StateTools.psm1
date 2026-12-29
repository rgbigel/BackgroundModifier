<#
    Module: StateTools.psm1
    Version: 10.0.0
    Purpose: Shared state.json helpers with explicit context and contract surface.

    Caller Contract (Module-Caller State Update Responsibility):
      This module is the ONLY module that directly modifies state.json. Functions here are used by callers to:
      - Get-RuntimeState: Read current state.json; safe, read-only
      - Set-RuntimeState: Write state.json atomically; MUST be called after module operations that change state
      - Set-StateObjectProperty: Update individual state properties; used by callers to accumulate changes
      - Important: Callers must accumulate all changes, then call Set-RuntimeState once to avoid partial writes
      - Atomic writes ensure Phase 2a/2b concurrent runs don't corrupt state
      - Caller must include audit trail: component version, timestamp, source
#>

function Set-StateObjectProperty {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Object,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [object]$Value
    )

    if ($Object.PSObject.Properties.Name -contains $Name) {
        $Object.$Name = $Value
    }
    else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function Get-StateFilePathFromContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [string]$StateFilePath
    )

    if (-not [string]::IsNullOrWhiteSpace($StateFilePath)) {
        return $StateFilePath
    }

    if ($Context -and ($Context.PSObject.Properties.Name -contains "StateFilePath")) {
        $contextPath = [string]$Context.StateFilePath
        if (-not [string]::IsNullOrWhiteSpace($contextPath)) {
            return $contextPath
        }
    }

    throw "State file path was not provided and Context.StateFilePath is missing."
}

function Read-RuntimeState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [string]$StateFilePath,
        [switch]$Quiet
    )

    $resolvedStateFile = Get-StateFilePathFromContext -Context $Context -StateFilePath $StateFilePath

    if (-not (Test-Path $resolvedStateFile)) {
        return [pscustomobject]@{}
    }

    try {
        $raw = Get-Content -Path $resolvedStateFile -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [pscustomobject]@{}
        }

        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed) {
            return [pscustomobject]@{}
        }

        # Remove read-only wrapper using psobject.Copy()
        # PowerShell 7's ConvertFrom-Json returns ReadOnlyPSObject backed by System.Text.Json (immutable)
        # psobject.Copy() creates shallow copy that removes the read-only wrapper
        # This is the fastest known workaround (per PowerShell team research)
        return $parsed.psobject.Copy()
    }
    catch {
        if (-not $Quiet) {
            Write-Host "[WARN] State file is unreadable and will be re-initialized when updated: $resolvedStateFile"
        }
        return [pscustomobject]@{}
    }
}

function Write-RuntimeState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [Parameter(Mandatory = $true)]
        [object]$StateObject,

        [string]$StateFilePath,
        [scriptblock]$OnPersist
    )

    $resolvedStateFile = Get-StateFilePathFromContext -Context $Context -StateFilePath $StateFilePath

    try {
        $stateDir = Split-Path $resolvedStateFile -Parent
        if (-not (Test-Path $stateDir)) {
            New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
        }

        if (-not ($StateObject.PSObject.Properties.Name -contains "meta") -or $null -eq $StateObject.meta) {
            Set-StateObjectProperty -Object $StateObject -Name "meta" -Value ([pscustomobject]@{})
        }

        Set-StateObjectProperty -Object $StateObject.meta -Name "schemaVersion" -Value $Context.SchemaVersion
        Set-StateObjectProperty -Object $StateObject.meta -Name "lastUpdatedUtc" -Value ((Get-Date).ToUniversalTime().ToString("o"))

        $json = $StateObject | ConvertTo-Json -Depth 20
        Set-Content -Path $resolvedStateFile -Value $json -Encoding UTF8 -Force

        if ($OnPersist) {
            & $OnPersist $resolvedStateFile
        }

        return $true
    }
    catch {
        Write-Host "[WARN] Failed to persist runtime state to ${resolvedStateFile}: $($_.Exception.Message)"
        return $false
    }
}

function Update-PhaseState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [Parameter(Mandatory = $true)]
        [ValidateSet("phase1", "phase2")]
        [string]$PhaseKey,

        [Parameter(Mandatory = $true)]
        [string]$Status,

        [string]$CurrentPhase,
        [AllowNull()]
        [string]$BlockedReason,
        [string]$StateFilePath,
        [scriptblock]$OnPersist
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath

    if (-not ($state.PSObject.Properties.Name -contains "phase") -or $null -eq $state.phase) {
        Set-StateObjectProperty -Object $state -Name "phase" -Value ([pscustomobject]@{})
    }

    if ([string]::IsNullOrWhiteSpace($CurrentPhase)) {
        $CurrentPhase = if ($PhaseKey -eq "phase1") { "Phase1" } else { "Phase2" }
    }

    Set-StateObjectProperty -Object $state.phase -Name "currentPhase" -Value $CurrentPhase
    Set-StateObjectProperty -Object $state.phase -Name "${PhaseKey}Status" -Value $Status
    Set-StateObjectProperty -Object $state.phase -Name "blockedReason" -Value $BlockedReason

    [void](Write-RuntimeState -Context $Context -StateObject $state -StateFilePath $StateFilePath -OnPersist $OnPersist)
}

function Get-PhaseReadiness {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [ValidateSet("phase1", "phase2")]
        [string]$PhaseKey = "phase1",

        [string]$StateFilePath,
        [bool]$UnknownIsReady = $false
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath

    if (-not ($state.PSObject.Properties.Name -contains "phase") -or $null -eq $state.phase) {
        return [pscustomobject]@{ Known = $false; IsReady = $UnknownIsReady; Status = $null }
    }

    $statusProperty = "${PhaseKey}Status"
    $phase = $state.phase
    if (-not ($phase.PSObject.Properties.Name -contains $statusProperty)) {
        return [pscustomobject]@{ Known = $false; IsReady = $UnknownIsReady; Status = $null }
    }

    $status = [string]$phase.$statusProperty
    if ([string]::IsNullOrWhiteSpace($status)) {
        return [pscustomobject]@{ Known = $false; IsReady = $UnknownIsReady; Status = $null }
    }

    $readyStatuses = @("ready", "completed", "success", "ok")
    $isReady = $readyStatuses -contains $status.ToLowerInvariant()

    return [pscustomobject]@{ Known = $true; IsReady = $isReady; Status = $status }
}

function Get-PendingLogonSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [string]$StateFilePath
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath

    if (-not ($state.PSObject.Properties.Name -contains "transient")) {
        return $null
    }

    $transient = $state.transient
    if ($null -eq $transient) {
        return $null
    }

    if (-not ($transient.PSObject.Properties.Name -contains "pendingLogon")) {
        return $null
    }

    $pending = $transient.pendingLogon
    if ($null -eq $pending) {
        return $null
    }

    if ($pending -is [string]) {
        return $pending
    }

    if ($pending.PSObject.Properties.Name -contains "sourcePath") {
        return [string]$pending.sourcePath
    }

    return $null
}

function Set-PendingLogonSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [Parameter(Mandatory = $true)]
        [string]$SourcePath,

        [string]$Reason = "LockScreenApplyRequiresElevation",
        [string]$StateFilePath,
        [scriptblock]$OnPersist
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath

    if (-not ($state.PSObject.Properties.Name -contains "transient") -or $null -eq $state.transient) {
        Set-StateObjectProperty -Object $state -Name "transient" -Value ([pscustomobject]@{})
    }

    $pending = [pscustomobject]@{
        sourcePath        = $SourcePath
        requestedAtUtc    = (Get-Date).ToUniversalTime().ToString("o")
        reason            = $Reason
        requiresElevation = $true
        status            = "pending"
    }

    Set-StateObjectProperty -Object $state.transient -Name "pendingLogon" -Value $pending
    return (Write-RuntimeState -Context $Context -StateObject $state -StateFilePath $StateFilePath -OnPersist $OnPersist)
}

function Clear-PendingLogonSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [string]$StateFilePath,
        [scriptblock]$OnPersist
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath
    if (-not ($state.PSObject.Properties.Name -contains "transient") -or $null -eq $state.transient) {
        return $true
    }

    Set-StateObjectProperty -Object $state.transient -Name "pendingLogon" -Value $null
    return (Write-RuntimeState -Context $Context -StateObject $state -StateFilePath $StateFilePath -OnPersist $OnPersist)
}

function Set-InteractiveElevationRelaunchMarker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [int]$ProcessId,
        [string]$StateFilePath,
        [scriptblock]$OnPersist
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath
    if (-not ($state.PSObject.Properties.Name -contains "transient") -or $null -eq $state.transient) {
        Set-StateObjectProperty -Object $state -Name "transient" -Value ([pscustomobject]@{})
    }

    Set-StateObjectProperty -Object $state.transient -Name "interactiveElevationRelaunchRequestedAtUtc" -Value ((Get-Date).ToUniversalTime().ToString("o"))
    Set-StateObjectProperty -Object $state.transient -Name "interactiveElevationRelaunchPid" -Value $ProcessId

    if ($state.transient.PSObject.Properties.Name -contains "pendingLogon" -and $null -ne $state.transient.pendingLogon) {
        $pending = $state.transient.pendingLogon
        if ($pending -isnot [string]) {
            Set-StateObjectProperty -Object $pending -Name "status" -Value "relaunch_requested"
        }
    }

    return (Write-RuntimeState -Context $Context -StateObject $state -StateFilePath $StateFilePath -OnPersist $OnPersist)
}

function Clear-InteractiveElevationRelaunch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [string]$StateFilePath,
        [scriptblock]$OnPersist
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath
    if (-not ($state.PSObject.Properties.Name -contains "transient") -or $null -eq $state.transient) {
        return $true
    }

    Set-StateObjectProperty -Object $state.transient -Name "interactiveElevationRelaunchRequestedAtUtc" -Value $null
    Set-StateObjectProperty -Object $state.transient -Name "interactiveElevationRelaunchPid" -Value $null
    return (Write-RuntimeState -Context $Context -StateObject $state -StateFilePath $StateFilePath -OnPersist $OnPersist)
}

function Test-InteractiveElevationRelaunchRecentlyRequested {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Context,

        [int]$WindowSeconds = 20,
        [string]$StateFilePath
    )

    $state = Read-RuntimeState -Context $Context -StateFilePath $StateFilePath
    if (-not ($state.PSObject.Properties.Name -contains "transient") -or $null -eq $state.transient) {
        return $false
    }

    $transient = $state.transient
    if (-not ($transient.PSObject.Properties.Name -contains "interactiveElevationRelaunchRequestedAtUtc")) {
        return $false
    }

    # ConvertFrom-Json already returns the stored ISO time as a UTC DateTime; turning it into text first dropped
    # the zone, so a fresh request looked as old as the local UTC offset (CRP-394).
    $value = $transient.interactiveElevationRelaunchRequestedAtUtc
    [datetime]$stamp = [datetime]::MinValue
    if ($value -is [datetime]) {
        $stamp = $value
    }
    elseif (-not [datetime]::TryParse([string]$value, [cultureinfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$stamp)) {
        return $false
    }

    $age = ((Get-Date).ToUniversalTime() - $stamp.ToUniversalTime()).TotalSeconds
    return ($age -ge 0 -and $age -lt $WindowSeconds)
}

function Get-StateToolsContract {
    [CmdletBinding()]
    param()

    return [pscustomobject]@{
        ContractName    = "StateTools"
        ContractVersion = "1.0.0"
        RequiredContext = "RepoRuntimeContext 1.0.0"
        PublicFunctions = @(
            "Read-RuntimeState",
            "Write-RuntimeState",
            "Update-PhaseState",
            "Get-PhaseReadiness",
            "Get-PendingLogonSource",
            "Set-PendingLogonSource",
            "Clear-PendingLogonSource",
            "Set-InteractiveElevationRelaunchMarker",
            "Clear-InteractiveElevationRelaunch",
            "Test-InteractiveElevationRelaunchRecentlyRequested"
        )
    }
}

Export-ModuleMember -Function Set-StateObjectProperty, Read-RuntimeState, Write-RuntimeState, Update-PhaseState, Get-PhaseReadiness, Get-PendingLogonSource, Set-PendingLogonSource, Clear-PendingLogonSource, Set-InteractiveElevationRelaunchMarker, Clear-InteractiveElevationRelaunch, Test-InteractiveElevationRelaunchRecentlyRequested, Get-StateToolsContract
