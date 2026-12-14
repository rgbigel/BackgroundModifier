<# ============================================================================================
    Path:       BackgroundModifier\Modules
  Module:     PathTools.psm1
    Version:    10.0.1
  Author:     Rolf Bercht

  Purpose:
      Provides helper functions for working with paths and directories.

  Caller Contract: Read-only utility module. No state implications.
============================================================================================ #>

function Ensure-Directory {
    [CmdletBinding()]
    param(
        [string]$Path
    )

    if (-not (Test-Path $Path)) {
        New-Item -ItemType Directory -Path $Path | Out-Null
    }
}

