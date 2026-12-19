# SPDX-License-Identifier: MIT
# Copyright 2026 SCTG Development - Ronan LE MEILLAT
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
# THE SOFTWARE.

<#
.SYNOPSIS
  Export the PUBLIC part of SSH keys stored in 1Password to local .pub files.

.DESCRIPTION
  Why: when the 1Password SSH agent holds your private keys, OpenSSH still
  needs a *public* key file to know WHICH key to ask the agent to sign with
  ("IdentityFile <file>.pub" + "IdentitiesOnly yes" in ~/.ssh/config).
  Public keys are not secret, so keeping them on disk is fine.

  SECURITY: only the "public key" field of each item is requested
  ("op item get <id> --fields 'public key'"). The private key is never read,
  never written to disk and never goes through this script.

  What it does:
    1. Optionally hides the environment variables that make `op` ignore your
       interactive account (service account / Connect server) -- see
       -IgnoreServiceAccount. They are RESTORED when the script ends, because
       in PowerShell $env: changes made by a script persist in the calling
       session unless undone.
    2. Lists items of the chosen category (default "SSH Key"), in all visible
       vaults or only in the vaults given with -Vault.
    3. For each item, writes "<sanitized title>.pub" (UTF-8 without BOM, which
       OpenSSH requires) only when the content changed (idempotent).
    4. Records generated file names in "<Dir>\.op-sync-manifest" so that
       -Prune can later delete ONLY files this script created and that no
       longer exist in 1Password.

.PARAMETER Dir
  Destination directory (default: $HOME\.ssh\pub).

.PARAMETER Vault
  Restrict to these vaults (name or ID); accepts several values:
  -Vault "Private","Infra". Default: all vaults visible to `op`.

.PARAMETER Account
  1Password account (shorthand, sign-in address or ID, as shown by
  `op account list`). Default: op's default account.

.PARAMETER Category
  Item category to list (default: "SSH Key").

.PARAMETER IgnoreServiceAccount
  Ignore OP_SERVICE_ACCOUNT_TOKEN (and OP_CONNECT_HOST / OP_CONNECT_TOKEN) for
  this run, so `op` uses the desktop app integration and sees YOUR vaults.

.PARAMETER Prune
  Delete previously generated .pub files whose item no longer exists. Skipped
  automatically if nothing was found or if any item could not be read, so an
  authentication problem cannot cause deletions.

.EXAMPLE
  Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process
  .\Sync-PubKeys.ps1 -IgnoreServiceAccount -Prune

.EXAMPLE
  Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process
  .\Sync-PubKeys.ps1 -Vault "Infra" -Account "my.1password.com"

.NOTES
  Exit status: 0 every item was read; 2 nothing found at all; 3 some item
  could not be read (the readable ones were still written, pruning skipped).
  This is the Windows counterpart of bin/sync-pubkeys.sh. On Windows the
  1Password desktop app provides the SSH agent itself, so there is no loader
  script: only the PUBLIC key files are needed (see docs/windows.md).

  Naming tip: name your 1Password items "user@host" (e.g. "root@server1"); the
  file becomes "root@server1.pub", matching ssh_config:
      Host *
        IdentityFile ~/.ssh/pub/%r@%n.pub
        IdentitiesOnly yes
  If execution policy blocks the script:
      powershell -ExecutionPolicy Bypass -File .\Sync-PubKeys.ps1
#>
[CmdletBinding()]
param(
  [string]   $Dir      = (Join-Path $HOME ".ssh\pub"),
  [string[]] $Vault,                       # empty = all vaults
  [string]   $Account,                     # empty = default account
  [string]   $Category = "SSH Key",
  [switch]   $IgnoreServiceAccount,
  [switch]   $Prune
)

# Environment variables that override interactive authentication in `op`.
$overrideVars = @('OP_SERVICE_ACCOUNT_TOKEN', 'OP_CONNECT_HOST', 'OP_CONNECT_TOKEN')
$savedEnv = @{}   # values removed from the process, to restore in `finally`

# Run `op` with the given argument array; throw on a non-zero exit code so
# errors are never silently turned into an empty result.
function Invoke-Op {
  param([string[]] $OpArgs)
  $out = & op @OpArgs 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "op $($OpArgs -join ' ') failed: $($out | Out-String)"
  }
  return $out
}

try {
  # ------------------------------------------------ authentication environment
  # With OP_SERVICE_ACCOUNT_TOKEN set, `op` authenticates as the service account
  # and only sees ITS vaults, so your own vaults look empty (`[]`).
  if ($IgnoreServiceAccount) {
    foreach ($n in $overrideVars) {
      $v = [Environment]::GetEnvironmentVariable($n, 'Process')
      if ($null -ne $v) {
        $savedEnv[$n] = $v
        [Environment]::SetEnvironmentVariable($n, $null, 'Process')
      }
    }
  } elseif ($env:OP_SERVICE_ACCOUNT_TOKEN) {
    Write-Warning "OP_SERVICE_ACCOUNT_TOKEN is set; only that service account's vaults are visible. Use -IgnoreServiceAccount to ignore it for this run."
  }

  # ------------------------------------------------------------ prerequisites
  if (-not (Get-Command op -ErrorAction SilentlyContinue)) { throw "'op' not found in PATH" }

  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  $manifest = Join-Path $Dir ".op-sync-manifest"   # names generated by this tool

  # Arguments appended to every `op` call (only --account when requested).
  $acct = @()
  if ($Account) { $acct = @('--account', $Account) }

  # ------------------------------------------------------------- list items
  # Returns the items (objects with id, title, vault.id ...) of the chosen category.
  function Get-Items {
    param([string[]] $Extra)
    $json = (Invoke-Op (@('item', 'list') + $acct + @('--categories', $Category) + $Extra + @('--format', 'json'))) | Out-String
    # @() guarantees an array even for 0 or 1 results (PowerShell unrolls them).
    return @($json | ConvertFrom-Json)
  }

  $items = @()
  if ($Vault) {
    foreach ($v in $Vault) { $items += Get-Items @('--vault', $v) }   # restricted mode
  } else {
    $items += Get-Items @()                                           # all visible vaults
  }

  if ($items.Count -eq 0) {
    Write-Warning "No '$Category' items found. Check: op account list ; op vault list"
    Write-Warning "If OP_SERVICE_ACCOUNT_TOKEN is set, try -IgnoreServiceAccount. To see categories in use:"
    Write-Warning "  op item list --format json | ConvertFrom-Json | Group-Object category | Select-Object Count, Name"
    exit 2
  }

  # ------------------------------------------------------ export public keys
  $names    = New-Object System.Collections.Generic.List[string]  # written / up-to-date
  $written  = 0
  $skipped  = 0
  $utf8NoBom = New-Object System.Text.UTF8Encoding $false         # OpenSSH rejects a BOM

  foreach ($it in $items) {
    # Read ONLY the public key field. op may wrap the value in double quotes.
    # --vault is mandatory when authenticating as a service account (harmless
    # otherwise); the vault id comes from the item list.
    $pub = $null
    $readError = $null
    try {
      $pub = (Invoke-Op (@('item', 'get', $it.id, '--vault', $it.vault.id) + $acct + @('--fields', 'public key')) | Out-String).Trim().Trim('"')
    } catch { $readError = $_.Exception.Message }

    # Sanity check: an OpenSSH public key starts with its type
    # (ssh-ed25519, ssh-rsa, ecdsa-sha2-*, sk-ssh-ed25519@openssh.com, ...).
    if (-not $pub -or $pub -notmatch '^(ssh-|ecdsa-|sk-)') {
      Write-Warning "skipped: '$($it.title)' (no readable 'public key' field) $readError"
      $skipped++
      continue
    }

    # File name: every character outside [A-Za-z0-9._@-] becomes "_"
    # (keeps "user@host" intact and avoids invalid Windows file names).
    $base = $it.title -replace '[^A-Za-z0-9._@-]', '_'
    $name = "$base.pub"
    # Same sanitized title twice: disambiguate with the first chars of the ID.
    if ($names -contains $name) { $name = "${base}_$($it.id.Substring(0, 6)).pub" }
    $file = Join-Path $Dir $name

    # Write only when missing or different, so timestamps stay meaningful.
    if (-not (Test-Path -LiteralPath $file) -or ((Get-Content -LiteralPath $file -Raw).Trim() -ne $pub)) {
      [System.IO.File]::WriteAllText($file, "$pub`n", $utf8NoBom)
      "written  : $file"
      $written++
    }
    $names.Add($name)
  }

  # ----------------------------------------------------------------- pruning
  # Safety: prune only if every item was read; otherwise an authentication
  # hiccup could delete keys that still exist in 1Password.
  $doPrune = $false
  if ($Prune) {
    if ($skipped -gt 0) {
      Write-Warning "$skipped item(s) skipped, pruning disabled for this run"
    } else {
      $doPrune = $true
    }
  }

  $old = @()
  if (Test-Path -LiteralPath $manifest) { $old = @(Get-Content -LiteralPath $manifest) }

  if ($doPrune) {
    # Delete files listed in the manifest (generated by us earlier) that are
    # not in this run's list. Files you created by hand are never touched.
    foreach ($o in $old) {
      # The manifest is a plain file: never follow a name that is not a bare
      # file name (e.g. "..\x"), or a tampered manifest could delete files
      # outside $Dir.
      if ($o -and ($o -ne [System.IO.Path]::GetFileName($o))) { continue }
      if ($o -and ($names -notcontains $o)) {
        Remove-Item -LiteralPath (Join-Path $Dir $o) -ErrorAction SilentlyContinue
        "removed  : $(Join-Path $Dir $o)"
      }
    }
    $newManifest = $names | Sort-Object -Unique
  } else {
    # No pruning: keep previously generated names (union) so that a later
    # successful -Prune run can still clean them up.
    $newManifest = (@($old) + @($names)) | Where-Object { $_ } | Sort-Object -Unique
  }
  Set-Content -LiteralPath $manifest -Value $newManifest -Encoding ASCII

  "done: $written written, $skipped skipped, $($names.Count) key(s) in $Dir"
  # Non-zero when something could not be read, so callers can notice.
  if ($skipped -gt 0) { exit 3 }
}
finally {
  # Restore the variables hidden by -IgnoreServiceAccount, so the calling
  # PowerShell session is left exactly as it was.
  foreach ($k in $savedEnv.Keys) {
    [Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
  }
}

# SIG # Begin signature block
# MIImkwYJKoZIhvcNAQcCoIImhDCCJoACAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBUwehtQCJxwWv1
# oOpRpuvKAYks2XcaSjZ2idxwKw0+e6CCH9IwggWNMIIEdaADAgECAhAOmxiO+dAt
# 5+/bUOIIQBhaMA0GCSqGSIb3DQEBDAUAMGUxCzAJBgNVBAYTAlVTMRUwEwYDVQQK
# EwxEaWdpQ2VydCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xJDAiBgNV
# BAMTG0RpZ2lDZXJ0IEFzc3VyZWQgSUQgUm9vdCBDQTAeFw0yMjA4MDEwMDAwMDBa
# Fw0zMTExMDkyMzU5NTlaMGIxCzAJBgNVBAYTAlVTMRUwEwYDVQQKEwxEaWdpQ2Vy
# dCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xITAfBgNVBAMTGERpZ2lD
# ZXJ0IFRydXN0ZWQgUm9vdCBHNDCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoC
# ggIBAL/mkHNo3rvkXUo8MCIwaTPswqclLskhPfKK2FnC4SmnPVirdprNrnsbhA3E
# MB/zG6Q4FutWxpdtHauyefLKEdLkX9YFPFIPUh/GnhWlfr6fqVcWWVVyr2iTcMKy
# unWZanMylNEQRBAu34LzB4TmdDttceItDBvuINXJIB1jKS3O7F5OyJP4IWGbNOsF
# xl7sWxq868nPzaw0QF+xembud8hIqGZXV59UWI4MK7dPpzDZVu7Ke13jrclPXuU1
# 5zHL2pNe3I6PgNq2kZhAkHnDeMe2scS1ahg4AxCN2NQ3pC4FfYj1gj4QkXCrVYJB
# MtfbBHMqbpEBfCFM1LyuGwN1XXhm2ToxRJozQL8I11pJpMLmqaBn3aQnvKFPObUR
# WBf3JFxGj2T3wWmIdph2PVldQnaHiZdpekjw4KISG2aadMreSx7nDmOu5tTvkpI6
# nj3cAORFJYm2mkQZK37AlLTSYW3rM9nF30sEAMx9HJXDj/chsrIRt7t/8tWMcCxB
# YKqxYxhElRp2Yn72gLD76GSmM9GJB+G9t+ZDpBi4pncB4Q+UDCEdslQpJYls5Q5S
# UUd0viastkF13nqsX40/ybzTQRESW+UQUOsxxcpyFiIJ33xMdT9j7CFfxCBRa2+x
# q4aLT8LWRV+dIPyhHsXAj6KxfgommfXkaS+YHS312amyHeUbAgMBAAGjggE6MIIB
# NjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBTs1+OC0nFdZEzfLmc/57qYrhwP
# TzAfBgNVHSMEGDAWgBRF66Kv9JLLgjEtUYunpyGd823IDzAOBgNVHQ8BAf8EBAMC
# AYYweQYIKwYBBQUHAQEEbTBrMCQGCCsGAQUFBzABhhhodHRwOi8vb2NzcC5kaWdp
# Y2VydC5jb20wQwYIKwYBBQUHMAKGN2h0dHA6Ly9jYWNlcnRzLmRpZ2ljZXJ0LmNv
# bS9EaWdpQ2VydEFzc3VyZWRJRFJvb3RDQS5jcnQwRQYDVR0fBD4wPDA6oDigNoY0
# aHR0cDovL2NybDMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0QXNzdXJlZElEUm9vdENB
# LmNybDARBgNVHSAECjAIMAYGBFUdIAAwDQYJKoZIhvcNAQEMBQADggEBAHCgv0Nc
# Vec4X6CjdBs9thbX979XB72arKGHLOyFXqkauyL4hxppVCLtpIh3bb0aFPQTSnov
# Lbc47/T/gLn4offyct4kvFIDyE7QKt76LVbP+fT3rDB6mouyXtTP0UNEm0Mh65Zy
# oUi0mcudT6cGAxN3J0TU53/oWajwvy8LpunyNDzs9wPHh6jSTEAZNUZqaVSwuKFW
# juyk1T3osdz9HNj0d1pcVIxv76FQPfx2CWiEn2/K2yCNNWAcAgPLILCsWKAOQGPF
# mCLBsln1VWvPJ6tsds5vIy30fnFqI2si/xK4VC0nftg62fC2h5b9W9FcrBjDTZ9z
# twGpn1eqXijiuZQwggYJMIID8aADAgECAhEAhJZgjeF7MqzNrC+Bpde4GzANBgkq
# hkiG9w0BAQsFADCBpDELMAkGA1UEBhMCRlIxGDAWBgNVBAgMD0hhdXRzLWRlLUZy
# YW5jZTEPMA0GA1UEBwwGSGFybmVzMRkwFwYDVQQKDBBTQ1RHIERldmVsb3BtZW50
# MRAwDgYDVQQLDAdTZWN1cml5MRcwFQYDVQQDDA5sZXNtdWlkcy1BRC1DQTEkMCIG
# CSqGSIb3DQEJARYVYWRtaW4tY2FAbGVzbXVpZHMuY29tMB4XDTI2MTIxOTA4MTQy
# MVoXDTI3MTIxOTA4MTUyMVowMzExMC8GA1UEAxMoU0NURy1EZXZlbG9wbWVudCAt
# IDFwYXNzd29yZC1jbGktdG9vbGtpdDCCAaIwDQYJKoZIhvcNAQEBBQADggGPADCC
# AYoCggGBAK45jyz9sGctQS0hJ+QIguYCmbNJexGslaJ6bwei63YpzX9h4DLPTSAj
# S4DkWS40141b3cdWCRgXNcrIcglWL9FJEuZ2WRXIWhF9wlA5UcvG/V8CSL8SamOk
# J3bY9H4TSMt2fbjyIeM/xmIjo+14g94K8uT2Flw9ixjqqPCXkLaillKR8HswsqiX
# 2Ro+jGZw0uik/S+KY/ib9WhAwKoXdLQG0KPWcqyMSZ8KbVBB0mFaQPeGtRrtlVJM
# zoQ9M+54Jd0N/VGwTkZ/MBG09wHrXr1qT+k9fDfpPHO2L5wiH8/rc91vYwshP33m
# 6gEiCGYxSjI7eAJWqylslbzvRBt4oXuhIs1qUPVLMiGXRUiZh83SdHOFGsKE+9o1
# aJfKPSjbPvXu/AZyJ+ataYsWrrzKCYbbqDaUyxnSfxK180HFJJSiZ0ba+DPcZsgB
# 4H7mf5Xs+REpN7GaZwkVRUI+HIdpkzIaU+7e0+bX2uyHGVXxhpNOV0iuSOrPjCBS
# U1M17G1GhwIDAQABo4IBJDCCASAwDgYDVR0PAQH/BAQDAgeAMBMGA1UdJQQMMAoG
# CCsGAQUFBwMDMB0GA1UdDgQWBBRu/hKPVcfis1Am/7VISOLU5BZl1zAfBgNVHSME
# GDAWgBTLKnB2foN1P1rIR6d3ZxoQ0K0MjjAzBgNVHREELDAqgihTQ1RHLURldmVs
# b3BtZW50IC0gMXBhc3N3b3JkLWNsaS10b29sa2l0MCsGA1UdHwQkMCIwIKAeoByG
# Gmh0dHA6Ly9jYS5sZXNtdWlkcy5jb20vY3JsMFcGDCsGAQQBgqRkxihAAQRHMEUC
# AQEEE2p3ay11aS1jb2Rlc2lnbi13aW4EK2ctNnpYSWxBSU5qV29DanJ3d2xXQWp4
# Tm5SYkFrdFBkbDFLRjh6RERpSGMwDQYJKoZIhvcNAQELBQADggIBAAIjsSniiAM8
# CU1P2BtcmBAH9ykZUN1Vdl6TFpJvD2yfAraPaZQGKuwYhV/gbiLILNgq5RLyDs5V
# gLkQFKUzb1dO/dwfTLgHPLyvuXoSxwoGQol1rXQk4RJp97vwozAGj/nSa3cpDa9H
# g4ZA85XeB59vpy2KVsFMm3Q2JOk4srJ7GKbmJbyFH2mun7W6kZK6G70kZN/3MSyd
# QTZaLdBZa7NPGueDm6R+zFHpikCL9MIRJ+ibmjDCz2QE2CYRwX8qcJ7QIWUbAi+x
# B1XmqOxx1N+PRxKBcThS2pni17PIOqEwBmjDNst3Xr6+dyJjtl/S89b72UrAZo1S
# +M7+o/vLXChQXNfQFchakAfbtf1lEUiJEdZf7tGWIRMiSDj569hNuKyurvTH8A+e
# ox2sjBHVxnR8mC09PcM3kVCJlS7KQVJEA+zwD7BnDEXrQUbcwgIWV7SExPJ1LZan
# fA9BWLY4KSrADv5FcSyLels7XZLqRZ8adyNXOcjpqnscw+VZFV/mlqBDU9WUrSbw
# gVNSXoeKtBb8IKTC5OAPvzrPxA+aYXRaU4Ggf4K0irrMKQFfOREAcll07VYidYjH
# Wu/sjo9dG/J8LK9DXR2E1GGZVv9Uz0J2K0LOEMTzJxiwO+JHVxXXCgcfBiIeOFix
# LmNgUE+2tnrwcIctgvkdKARgcPx7RPp0MIIGhzCCBG+gAwIBAgIJAL2Xx7vPa8y7
# MA0GCSqGSIb3DQEBCwUAMIG9MQswCQYDVQQGEwJGUjEYMBYGA1UECAwPSGF1dHMt
# ZGUtRnJhbmNlMQ8wDQYDVQQHDAZIYXJuZXMxGTAXBgNVBAoMEFNDVEctS0VSQlJB
# IE9yZy4xCzAJBgNVBAsMAkhRMTMwMQYDVQQDDCpsZXNtdWlkcy5jb20gUm9vdCBh
# dXRob3JpdHkgY2VydGlmaWNhdGUgVjQxJjAkBgkqhkiG9w0BCQEWF2NlcnQtYWRt
# aW5AbGVzbXVpZHMuY29tMB4XDTI2MTAzMDE4MTU1OVoXDTQ3MTIxOTE4MTU1OVow
# gaQxCzAJBgNVBAYTAkZSMRgwFgYDVQQIDA9IYXV0cy1kZS1GcmFuY2UxDzANBgNV
# BAcMBkhhcm5lczEZMBcGA1UECgwQU0NURyBEZXZlbG9wbWVudDEQMA4GA1UECwwH
# U2VjdXJpeTEXMBUGA1UEAwwObGVzbXVpZHMtQUQtQ0ExJDAiBgkqhkiG9w0BCQEW
# FWFkbWluLWNhQGxlc211aWRzLmNvbTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCC
# AgoCggIBANoiqHHRb+P0Gf9YrJrCbKKgib95h5x71wmXq7lqNjZSE2dVbEFbTz40
# 2eXOEzhdmbhIJH92vSnc4c7QBDrwWIiovDB21nY6N45/Fw6GFxBPCM79hCQb4xY3
# +uCaQtIvSg+Tti9J5Cr/0Fe+ydmehI8uATVN38Te5uHp4DtjpS8G5SWXGQwy5ULW
# 80IYUtPfRH+kIAePIrYkLL7iVlavhZGgELia7gTWxyLKQIwoYGDiUxwmR+kPFxhI
# b9+Z1DJy0LXka3KOo4SmZfHtZEDummszdGGTV3yJfMIN2ppuvN/gCJv1IJ3W2moG
# V8feegBz/JvUkfT3m0+D9GxDLLfvmL3joF0gajO5NB9+fGqyTd4xzajbOWYeYUn/
# /5qPrC7oi5JsPOJtUrvTK7yDI4OxEZG9IZzCoHEv/jSN+DvzVdgUiafP9hlNHMua
# CySoos7ScmxQ7Yp1OlHXNdEd7oMSGiWecgvd2QU3AuVUl3VasgRNl+ohpYkkvzVk
# LaUsg5kMLRoUirEUvc6Ea7VHYIsZf5Sl+aI8X69jQC8FF5kBEDYJyHK436zvi912
# nkiFoIBnsInVMJ0uBsBFcW/VqNuxzRV2B+x8ETk29aepRRUkAfdjhrZEuVMxTHHq
# Yp1BpSwsHmhvEiJC6Jy67XPAiyszaCrW59wyC7U7+C3B1IbR+v15AgMBAAGjgaAw
# gZ0wHQYDVR0OBBYEFMsqcHZ+g3U/WshHp3dnGhDQrQyOMB8GA1UdIwQYMBaAFKne
# ytoxG9d1oy0jkiMzCKM2MadxMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQD
# AgEGMDoGA1UdHwQzMDEwL6AtoCuGKWh0dHA6Ly9jYS5sZXNtdWlkcy5jb20vbGVz
# bXVpZHMtQUQtQ0EuY3JsMA0GCSqGSIb3DQEBCwUAA4ICAQC8g403lW7+uHwShhgn
# 5BDjMd9Dic1U0TDWaSe7DGlMnisVVNPslXlODw+V/fsYiuOzjlu7LOpqrA3ie312
# DbzSU+DDsnWF4Tm2Km3+EN/L0W+0aAxxSf6Recs0PJDwMj9Oz2SjgtFPZJRC19Oo
# xFtb5TzkeQiBiSrP6vSarcZfcrtaTL4s0MJqUVzBiKJkj94PnQgJS+oqsP4epUUr
# CrsQibNfLXbMaYD2h9FvHOMmqQBDBc4QV2WBQSVmW87c1qZW0hw7fRfeAs0ESm4R
# hpTqm2br/F3ghsrjTNo6rRnG3rcgSjgQCY1X/PYwiHuIpgL2iMh6WDPaoehXZ0Kr
# mSy2r2oufO6pFhbxVbjnHzdM/ZldH8sfvJ9IukY1HzVd5+paeFmN1MpOCDLJUxPm
# XVECt+zZns0/Vnb3mr6eH7jPEWoXq57HD3ZdDeCppSHP4r4djZ5qOYknEwj269GD
# 9rivrPeraPR9H7U0iJk+gk/8npyao8RmO1U8PMHEUtjHxWWMD5ngif4Rbcrcpvdk
# sco1BdivLU56R4BT3I4ChjD2mPMv6VF0+u1lvgOYl6c7OyI6NytEcbThrB0Tt1z4
# VGsGlZAXDNhTD5Q6E40x0xTVybotF17RxQGCeJ87+EJTP7vwAZy2gTXpyF2Q5z43
# LRkKB+93bKYx9pTu9HTkj6axqzCCBrQwggScoAMCAQICEA3HrFcF/yGZLkBDIgw6
# SYYwDQYJKoZIhvcNAQELBQAwYjELMAkGA1UEBhMCVVMxFTATBgNVBAoTDERpZ2lD
# ZXJ0IEluYzEZMBcGA1UECxMQd3d3LmRpZ2ljZXJ0LmNvbTEhMB8GA1UEAxMYRGln
# aUNlcnQgVHJ1c3RlZCBSb290IEc0MB4XDTI1MDUwNzAwMDAwMFoXDTM4MDExNDIz
# NTk1OVowaTELMAkGA1UEBhMCVVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMUEw
# PwYDVQQDEzhEaWdpQ2VydCBUcnVzdGVkIEc0IFRpbWVTdGFtcGluZyBSU0E0MDk2
# IFNIQTI1NiAyMDI1IENBMTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIB
# ALR4MdMKmEFyvjxGwBysddujRmh0tFEXnU2tjQ2UtZmWgyxU7UNqEY81FzJsQqr5
# G7A6c+Gh/qm8Xi4aPCOo2N8S9SLrC6Kbltqn7SWCWgzbNfiR+2fkHUiljNOqnIVD
# /gG3SYDEAd4dg2dDGpeZGKe+42DFUF0mR/vtLa4+gKPsYfwEu7EEbkC9+0F2w4QJ
# LVSTEG8yAR2CQWIM1iI5PHg62IVwxKSpO0XaF9DPfNBKS7Zazch8NF5vp7eaZ2CV
# NxpqumzTCNSOxm+SAWSuIr21Qomb+zzQWKhxKTVVgtmUPAW35xUUFREmDrMxSNlr
# /NsJyUXzdtFUUt4aS4CEeIY8y9IaaGBpPNXKFifinT7zL2gdFpBP9qh8SdLnEut/
# GcalNeJQ55IuwnKCgs+nrpuQNfVmUB5KlCX3ZA4x5HHKS+rqBvKWxdCyQEEGcbLe
# 1b8Aw4wJkhU1JrPsFfxW1gaou30yZ46t4Y9F20HHfIY4/6vHespYMQmUiote8lad
# jS/nJ0+k6MvqzfpzPDOy5y6gqztiT96Fv/9bH7mQyogxG9QEPHrPV6/7umw052Ak
# yiLA6tQbZl1KhBtTasySkuJDpsZGKdlsjg4u70EwgWbVRSX1Wd4+zoFpp4Ra+MlK
# M2baoD6x0VR4RjSpWM8o5a6D8bpfm4CLKczsG7ZrIGNTAgMBAAGjggFdMIIBWTAS
# BgNVHRMBAf8ECDAGAQH/AgEAMB0GA1UdDgQWBBTvb1NK6eQGfHrK4pBW9i/USezL
# TjAfBgNVHSMEGDAWgBTs1+OC0nFdZEzfLmc/57qYrhwPTzAOBgNVHQ8BAf8EBAMC
# AYYwEwYDVR0lBAwwCgYIKwYBBQUHAwgwdwYIKwYBBQUHAQEEazBpMCQGCCsGAQUF
# BzABhhhodHRwOi8vb2NzcC5kaWdpY2VydC5jb20wQQYIKwYBBQUHMAKGNWh0dHA6
# Ly9jYWNlcnRzLmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydFRydXN0ZWRSb290RzQuY3J0
# MEMGA1UdHwQ8MDowOKA2oDSGMmh0dHA6Ly9jcmwzLmRpZ2ljZXJ0LmNvbS9EaWdp
# Q2VydFRydXN0ZWRSb290RzQuY3JsMCAGA1UdIAQZMBcwCAYGZ4EMAQQCMAsGCWCG
# SAGG/WwHATANBgkqhkiG9w0BAQsFAAOCAgEAF877FoAc/gc9EXZxML2+C8i1NKZ/
# zdCHxYgaMH9Pw5tcBnPw6O6FTGNpoV2V4wzSUGvI9NAzaoQk97frPBtIj+ZLzdp+
# yXdhOP4hCFATuNT+ReOPK0mCefSG+tXqGpYZ3essBS3q8nL2UwM+NMvEuBd/2vmd
# YxDCvwzJv2sRUoKEfJ+nN57mQfQXwcAEGCvRR2qKtntujB71WPYAgwPyWLKu6Rna
# ID/B0ba2H3LUiwDRAXx1Neq9ydOal95CHfmTnM4I+ZI2rVQfjXQA1WSjjf4J2a7j
# LzWGNqNX+DF0SQzHU0pTi4dBwp9nEC8EAqoxW6q17r0z0noDjs6+BFo+z7bKSBwZ
# XTRNivYuve3L2oiKNqetRHdqfMTCW/NmKLJ9M+MtucVGyOxiDf06VXxyKkOirv6o
# 02OoXN4bFzK0vlNMsvhlqgF2puE6FndlENSmE+9JGYxOGLS/D284NHNboDGcmWXf
# wXRy4kbu4QFhOm0xJuF2EZAOk5eCkhSxZON3rGlHqhpB/8MluDezooIs8CVnrpHM
# iD2wL40mm53+/j7tFaxYKIqL0Q4ssd8xHZnIn/7GELH3IdvG2XlM9q7WP/UwgOkw
# /HQtyRN62JK4S1C8uw3PdBunvAZapsiI5YKdvlarEvf8EA+8hcpSM9LHJmyrxaFt
# oza2zNaQ9k+5t1wwggbtMIIE1aADAgECAhAIT9wzT35FTtvDD4/5khg1MA0GCSqG
# SIb3DQEBCwUAMGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5j
# LjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1lU3RhbXBpbmcgUlNB
# NDA5NiBTSEEyNTYgMjAyNSBDQTEwHhcNMjYwODA1MDAwMDAwWhcNMzcxMTA0MjM1
# OTU5WjBjMQswCQYDVQQGEwJVUzEXMBUGA1UEChMORGlnaUNlcnQsIEluYy4xOzA5
# BgNVBAMTMkRpZ2lDZXJ0IFNIQTI1NiBSU0E0MDk2IFRpbWVzdGFtcCBSZXNwb25k
# ZXIgMjAyNiAxMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAtnum8sn+
# zUr41JtMZbP9OMYw+HwJDpG5xkIu/lqcfNYmMX81YmsUiHLbh9ykpeWBGKTLhYBr
# AN9Tdg/QEzG32XcObmgIblnr0CoQ3WSAeDZ6nH6X6VkFyYkJw3QBJREwvm4UhLzS
# xmwPA7cFKRTEOMsmEEj6qJk/dqLEAL+oQYuOwE2UuiX1Vnul8YReIyWd4kgLn9gq
# 6LNXM0UplkR6jL/QHxmb6fMoGBJYbnaUI7XD6cKDpekK2SVMld4iDbzeHDtOaaxl
# dH5IxuNusQ69nd8/ZXEiB5Hbxj3RlK13cX1W4DlFXKdv/CEhM8Cj1vvlmvhNroyP
# dRGbbpBlgyf8Wdu5N6ByhFwURn0U6ozlPoxN22v+fviUhP+6DR547OZnpBMWDfei
# 1f5sVGwiiW/KQTWOK97g+4RJpPzPNV4VYMAwO2jM2Aty2QYPVmOQTJm0msuXnJrS
# bl2gf9JylpkJlWXqk1Q4LJsxz+TELoQCZIljbgvTJgoPU2R12ydv8i1UqL/adelA
# 0y7U9Pmmtbze9Xx3rtajC5SzQd1jgfwAwsa90v9YcSPdmeoyoBBA/27cCL237l5D
# TYYPDLQ4ON3OLTGWnvRb6jDrf/T75gMRfUzSLCBQfBusm9+mSWRlC/Df6S/e9Q8i
# 13CuhzOT2Jx+V/nlbXM4QoBwlUAhelwwJT0CAwEAAaOCAZUwggGRMAwGA1UdEwEB
# /wQCMAAwHQYDVR0OBBYEFBTJY4owLtRK+26U8+bjQH717M3iMB8GA1UdIwQYMBaA
# FO9vU0rp5AZ8esrikFb2L9RJ7MtOMA4GA1UdDwEB/wQEAwIHgDAWBgNVHSUBAf8E
# DDAKBggrBgEFBQcDCDCBlQYIKwYBBQUHAQEEgYgwgYUwJAYIKwYBBQUHMAGGGGh0
# dHA6Ly9vY3NwLmRpZ2ljZXJ0LmNvbTBdBggrBgEFBQcwAoZRaHR0cDovL2NhY2Vy
# dHMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0VHJ1c3RlZEc0VGltZVN0YW1waW5nUlNB
# NDA5NlNIQTI1NjIwMjVDQTEuY3J0MF8GA1UdHwRYMFYwVKBSoFCGTmh0dHA6Ly9j
# cmwzLmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydFRydXN0ZWRHNFRpbWVTdGFtcGluZ1JT
# QTQwOTZTSEEyNTYyMDI1Q0ExLmNybDAgBgNVHSAEGTAXMAgGBmeBDAEEAjALBglg
# hkgBhv1sBwEwDQYJKoZIhvcNAQELBQADggIBAI3FOmEenVIK35msCYB+fShAsWvS
# YvLBItoNdAgQ2jIqrGsVsluXMJU/+mRebBc52s6lbKAvOVPXaizmKkMLLflEEKDZ
# Qx4CkS2t8aHPjkXha3hYZ010htFa3dhNgmalH5vuWvh3tTCf4frTS7gPtGc4Z/xa
# PhQ2AB1mR8eEe/WbH0RWHvVIl6VwQ3+g5FKNfN2N/DWJkf13w2H+2GfqEfbd35Ww
# 8CvoYBjLNIDTadcPWdgsjsiOaK/7EsKJgLjUNIVgvcaFOLLQ/GlrA+0ZHJoFUbOr
# 5SJN8zykPspXIXlpDJY/gqFUZRROeab9GVgmhbdOJcD/63RhxPahFUGbckRONqMe
# 6DYAv6/mOG0pWd3cPStsdcS7buj5DyniwRY8yooMH6ptx5vpP/pZzBPBeZD2U4Is
# thyxB5Jaa8qrOkB5z160TXiM5ADMspZ0TfD9MJoq0tFpFPssKRFhWeEDYPvcUuN7
# U7lvcdHl4ezQ3NT/7Ffs1sR1yh/LRbdZ3B3Vc6q2WmD8mDC0p9kzl2o73iVtS946
# IkEj7FkRsZGww1teYxERROC745xrtjvcw9ZyyUjHZWGRIpJeMNsPquCDf0fkyHtB
# +J4AiNZqCQk23rxh+KbpyMTNVKItJ5l92Svl20U9NbqMBOVYl1h54NEYLJq1/xHW
# FKPNK903zJZA9P2DMYIGFzCCBhMCAQEwgbowgaQxCzAJBgNVBAYTAkZSMRgwFgYD
# VQQIDA9IYXV0cy1kZS1GcmFuY2UxDzANBgNVBAcMBkhhcm5lczEZMBcGA1UECgwQ
# U0NURyBEZXZlbG9wbWVudDEQMA4GA1UECwwHU2VjdXJpeTEXMBUGA1UEAwwObGVz
# bXVpZHMtQUQtQ0ExJDAiBgkqhkiG9w0BCQEWFWFkbWluLWNhQGxlc211aWRzLmNv
# bQIRAISWYI3hezKszawvgaXXuBswDQYJYIZIAWUDBAIBBQCggYQwGAYKKwYBBAGC
# NwIBDDEKMAigAoAAoQKAADAZBgkqhkiG9w0BCQMxDAYKKwYBBAGCNwIBBDAcBgor
# BgEEAYI3AgELMQ4wDAYKKwYBBAGCNwIBFTAvBgkqhkiG9w0BCQQxIgQgsP0BQysF
# z2crii0zrzGP5koM9bPJtmMmhkqCmW+RBl4wDQYJKoZIhvcNAQEBBQAEggGADSCY
# tOL874/QZOmmIW4u7E/Zv8hT401NgyJR+nczy2TmH+P0OsNJiBIg0CQN0/fOznXs
# CwhbMFEEb6hS3ApkuxZNws5xvnEEBLwhLUm0UbOY2Y3IvqToP7yfcfKD4wPkKtWu
# 1iJaosJM9cigN06TfKFL+64sNySSjlyqARImyq5myh47zl+zq68CP6ovdyMjX9Ha
# E2K5VkdgUTbLQXXcb4rwJg1WVexoyqUGnmcQBAIl7eUEZhv15TO0qF10Mk4Nf5rl
# wMyib38hsXlJK4l2Fa2Ck6qjOmy9Vk7MXZZGWDQENL82Wk8ghFCoTJVCgky8zJ9F
# GaXaD1pxYMWTO1NBhxLnVndH6QM0ocUTSz858dOC/bT8brhl9HOHVyJHwxGnRQYL
# PF71GaXUWhkTrP7Zm2amomgs+mQb3rHguYYkAQcDxSYamHXsuzFOsHAz4jJbGDrp
# a/cPsz758h7ZOqe6QqheFE+Hfh426dmSJiSZFKuCCM7kblWKI+IYeo/ynEEboYID
# JjCCAyIGCSqGSIb3DQEJBjGCAxMwggMPAgEBMH0waTELMAkGA1UEBhMCVVMxFzAV
# BgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMUEwPwYDVQQDEzhEaWdpQ2VydCBUcnVzdGVk
# IEc0IFRpbWVTdGFtcGluZyBSU0E0MDk2IFNIQTI1NiAyMDI1IENBMQIQCE/cM09+
# RU7bww+P+ZIYNTANBglghkgBZQMEAgEFAKBpMBgGCSqGSIb3DQEJAzELBgkqhkiG
# 9w0BBwEwHAYJKoZIhvcNAQkFMQ8XDTI2MTIxOTA4Mjg0NFowLwYJKoZIhvcNAQkE
# MSIEIC/rWMf5COPsGs0I6F31FVuoBIk/rkdO5ir2PKaOBxGWMA0GCSqGSIb3DQEB
# AQUABIICAGrAO2uYC5cGo0SgZThxtrsx6lO0SaNWWaUz8UMLKX86tvZE1FOy12p7
# N31AXoPJ8dT9/nfvmbz+tUyM5yUGmmzz9rddsiQyyCQstieeAZVqyNS0BefjO9T1
# zwv6bMQICEHjj2Ft46fO3PJb28zRCY8YLykboKlfa826HxF3yp8IHHT3+W7k9eZF
# KSJKnJlGU/Bysx28HpNPmu8GVarfzXygDbs1QE/ywieCx8bVba1ZwQUoYsFTo7Mf
# eHDycta5uMFP95r+5Gz3XK5JayDqg0cPJA1xWziwPMY/QEwo/Gs4N4bVbE0slAjI
# 4i+HCmW9Js2jw+mN3IPAK2cbzBP+JNIgDB/dvmE1SSic9woRYOkVe6JzASQnlzbj
# /meu1ENbtWJUY5XkVZjjEj2S2GFDJ+kx++PcoKIAap+bW3vk4/6YcfZche1rOiq9
# nCvtYlajhMhJHHf5lHmjNp/MsrMHL1I/VmMoKpbDCLdquR8aFHtlX3urL54PcI9W
# f8nA9JF8LjgcjYGBxyc0YqRhGkcHKOS3+27cwcGqG8NnEyqFVFPfR4d8SAiOb+/m
# ehuKrfYJd7Lbh+nPw2cVJd9/IPSddByssVsQ9Cn0UIa0ptl/i/uovhb1WRf1ekHk
# yAAknLJOrmWw6vFHfzK6x4IXdUkGLmK07DdMXqOySdlX14xz3ArJ
# SIG # End signature block
