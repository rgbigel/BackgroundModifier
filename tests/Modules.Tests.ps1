<#
.NOTES
  Module: Modules.Tests
  Purpose: Pester tests of the modules the current entry points load (CRP-394 item 2).
  Path: tests/Modules.Tests.ps1
  Authors: Rolf, Claude
  Version: 1.0.0
  Date: 2026-12-29 19:20:00
  Caveats: everything is written below the Pester TestDrive; the global roots of Constants.psm1 are redirected there,
      so nothing under C:\BackgroundMotives is touched. Registry, BCD, volumes and wallpaper settings are not tested.
#>
BeforeAll {
  $script:modules = Join-Path (Split-Path $PSScriptRoot -Parent) 'Modules'
  foreach ($name in 'ErrorTools', 'FileTools', 'ImageStateTools', 'ImageTools', 'Logging', 'PathTools', 'SummaryTools',
    'Validation', 'RuntimeContext', 'StateTools', 'RuntimeStateTools', 'SystemInfoTools', 'RenderTools') {
    Import-Module -Name (Join-Path $script:modules "$name.psm1") -Force -DisableNameChecking
  }
  Add-Type -AssemblyName System.Drawing
  function New-TestImage([string]$Path, [int]$Width, [int]$Height) {
    $bitmap = [System.Drawing.Bitmap]::new($Width, $Height)
    $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Jpeg)
    $bitmap.Dispose()
  }
  function New-TestContext([string]$Folder) {
    New-RepoRuntimeContext -RepoName 'BackgroundModifier' -RuntimeRoot (Join-Path $TestDrive $Folder)
  }
}

Describe 'Small helpers' {
  It 'collects error messages' {
    Add-ErrorMessage -Message 'first'
    Add-ErrorMessage -Message 'second'
    @(Get-Errors) | Should -Be @('first', 'second')
  }
  It 'creates a missing directory once' {
    $path = Join-Path $TestDrive 'made'
    Ensure-Directory -Path $path
    Ensure-Directory -Path $path
    Test-Path -LiteralPath $path | Should -BeTrue
  }
  It 'tells whether a file exists' {
    Test-FileExists -Path $PSCommandPath | Should -BeTrue
    Test-FileExists -Path (Join-Path $TestDrive 'none') | Should -BeFalse
  }
}

Describe 'FileTools and ImageStateTools' {
  BeforeAll {
    $script:a = Join-Path $TestDrive 'a.txt'
    $script:b = Join-Path $TestDrive 'b.txt'
    $script:c = Join-Path $TestDrive 'c.txt'
    Set-Content -LiteralPath $script:a -Value 'same'
    Set-Content -LiteralPath $script:b -Value 'same'
    Set-Content -LiteralPath $script:c -Value 'other'
  }
  It 'compares file contents and treats a missing file as different' {
    Test-FileContentEqual -PathA $script:a -PathB $script:b | Should -BeTrue
    Test-FileContentEqual -PathA $script:a -PathB $script:c | Should -BeFalse
    Test-FileContentEqual -PathA $script:a -PathB (Join-Path $TestDrive 'none') | Should -BeFalse
    Get-FileHashOrNull -Path (Join-Path $TestDrive 'none') | Should -BeNullOrEmpty
  }
  It 'reports an image the user changed' {
    $state = Get-ImageState -DesktopImage $script:c -DesktopBase $script:a -DesktopRendered $script:b `
      -LogonImage $script:a -LogonBase $script:a -LogonRendered $script:b
    $state.UserChangedDesktop | Should -BeTrue
    $state.UserChangedLogon | Should -BeFalse
  }
  It 'restores a missing base image and keeps an existing one' {
    $base = Join-Path $TestDrive 'base.jpg'
    Restore-BaseFromCurrentImage -BasePath $base -CurrentImagePath $script:a -Label 'Desktop' | Should -BeTrue
    Restore-BaseFromCurrentImage -BasePath $base -CurrentImagePath $script:c -Label 'Desktop' | Should -BeTrue
    Test-FileContentEqual -PathA $base -PathB $script:a | Should -BeTrue
    Restore-BaseFromCurrentImage -BasePath (Join-Path $TestDrive 'x.jpg') -CurrentImagePath (Join-Path $TestDrive 'none') -Label 'Logon' |
      Should -BeFalse
  }
}

Describe 'Images' {
  BeforeAll {
    $script:base = Join-Path $TestDrive 'base-image.jpg'
    $script:overlay = Join-Path $TestDrive 'overlay.jpg'
    New-TestImage $script:base 64 32
    New-TestImage $script:overlay 16 16
  }
  It 'validates and measures an image' {
    Test-Image -Path $script:base | Should -BeTrue
    $size = Get-ImageSize -Path $script:base
    "$($size.Width)x$($size.Height)" | Should -Be '64x32'
    Test-Image -Path (Join-Path $TestDrive 'none.jpg') | Should -BeFalse
  }
  It 'rejects a file that is no image' {
    $text = Join-Path $TestDrive 'text.jpg'
    Set-Content -LiteralPath $text -Value 'not an image'
    Test-Image -Path $text | Should -BeFalse
  }
  It 'merges an overlay into an image of the base size' {
    $out = Join-Path $TestDrive 'merged.jpg'
    Merge-Image -BaseImage $script:base -OverlayImage $script:overlay -OutputPath $out
    (Get-ImageSize -Path $out).Width | Should -Be 64
  }
}

Describe 'Logging' {
  BeforeAll {
    $script:runtime = Join-Path $TestDrive 'runtime'
    $Global:RuntimeRoot = $script:runtime
    $Global:LogRoot = Join-Path $script:runtime 'logs'
  }
  It 'appends to the named log and ignores a call without one' {
    $log = Join-Path $TestDrive 'plain.log'
    Write-Log -Message 'one' -LogFile $log
    Write-Log -Message 'two' -LogFile $log
    Write-Log -Message 'nowhere'
    @(Get-Content -LiteralPath $log).Count | Should -Be 2
  }
  It 'audits only changes below the runtime root' {
    $audit = Join-Path $Global:LogRoot 'ContentMutation.log'
    Write-ContentMutationLog -Operation 'Copy' -Path (Join-Path $TestDrive 'elsewhere.txt')
    Test-Path -LiteralPath $audit | Should -BeFalse
    Write-ContentMutationLog -Operation 'Copy' -Path (Join-Path $script:runtime 'assets\x.jpg') -ScriptName 'test'
    Get-Content -LiteralPath $audit | Should -Match '\[test\] \[OK\] Op=Copy'
  }
}

Describe 'Runtime context and state' {
  It 'derives its paths from the runtime root' {
    $context = New-TestContext 'ctx'
    $context.StateFilePath | Should -Be (Join-Path $TestDrive 'ctx\assets\state.json')
    Test-RepoRuntimeContext -Context $context | Should -BeTrue
    Test-RepoRuntimeContext -Context ([pscustomobject]@{ RepoName = 'x' }) | Should -BeFalse
  }
  It 'reads an empty state from a missing or damaged file' {
    $context = New-TestContext 'damaged'
    @((Read-RuntimeState -Context $context).PSObject.Properties).Count | Should -Be 0
    $null = New-Item -ItemType Directory -Path $context.AssetsRoot -Force
    Set-Content -LiteralPath $context.StateFilePath -Value '{ broken'
    @((Read-RuntimeState -Context $context -Quiet).PSObject.Properties).Count | Should -Be 0
  }
  It 'records phase readiness' {
    $context = New-TestContext 'phase'
    (Get-PhaseReadiness -Context $context).Known | Should -BeFalse
    Update-PhaseState -Context $context -PhaseKey phase1 -Status 'ready'
    (Get-PhaseReadiness -Context $context).IsReady | Should -BeTrue
    Update-PhaseState -Context $context -PhaseKey phase1 -Status 'blocked' -BlockedReason 'no image'
    (Get-PhaseReadiness -Context $context).IsReady | Should -BeFalse
    (Read-RuntimeState -Context $context).meta.schemaVersion | Should -Be '1.0'
  }
  It 'keeps and clears the pending logon source' {
    $context = New-TestContext 'logon'
    Set-PendingLogonSource -Context $context -SourcePath 'C:\x\logon.jpg' | Should -BeTrue
    Get-PendingLogonSource -Context $context | Should -Be 'C:\x\logon.jpg'
    Clear-PendingLogonSource -Context $context | Should -BeTrue
    Get-PendingLogonSource -Context $context | Should -BeNullOrEmpty
  }
  It 'remembers a relaunch request for the time window only' {
    $context = New-TestContext 'relaunch'
    Test-InteractiveElevationRelaunchRecentlyRequested -Context $context | Should -BeFalse
    Set-InteractiveElevationRelaunchMarker -Context $context -ProcessId 42 | Should -BeTrue
    Test-InteractiveElevationRelaunchRecentlyRequested -Context $context -WindowSeconds 60 | Should -BeTrue
    Test-InteractiveElevationRelaunchRecentlyRequested -Context $context -WindowSeconds 0 | Should -BeFalse
    Clear-InteractiveElevationRelaunch -Context $context | Should -BeTrue
    Test-InteractiveElevationRelaunchRecentlyRequested -Context $context -WindowSeconds 60 | Should -BeFalse
  }
  It 'adds and overwrites a property' {
    $object = [pscustomobject]@{ a = 1 }
    Set-ObjectProperty -Object $object -Name 'a' -Value 2
    Set-ObjectProperty -Object $object -Name 'b' -Value 3
    "$($object.a)$($object.b)" | Should -Be '23'
  }
}

Describe 'System information hash' {
  It 'is stable for equal data and changes with a field' {
    $info = [pscustomobject]@{ hostname = 'h'; username = 'u'; osVersion = '11'; buildNumber = '1'; ipAddresses = '1.2.3.4'
      efiLabel = 'EFI'; bcdDefault = '{default}'; volumeInventory = 'C' }
    $first = Compute-SystemInfoHash -SystemInfo $info
    $first | Should -Match '^[0-9a-f]{64}$'
    Compute-SystemInfoHash -SystemInfo $info | Should -Be $first
    $info.hostname = 'other'
    Compute-SystemInfoHash -SystemInfo $info | Should -Not -Be $first
  }
}
