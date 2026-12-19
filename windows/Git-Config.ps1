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
  Configure the CURRENT Git repository to sign commits and tags, and to
  authenticate, with an SSH key stored in 1Password.

.DESCRIPTION
  Windows counterpart of bin/git-config.sh (which also runs in Git Bash).
  Only the "1Password desktop app" mode exists here: on Windows the app
  provides the SSH agent itself and ships `op-ssh-sign.exe`, the program Git
  calls to sign through that agent. Headless setups should use bin/*.sh from
  WSL or Git Bash.

  Settings written with `git config --local` (this repository only):
    user.email, gpg.format=ssh, user.signingkey, gpg.ssh.program,
    commit.gpgsign, tag.gpgsign, and core.sshCommand.

  Why core.sshCommand: the agent may hold the keys of several GitHub accounts
  and ssh offers them in turn; GitHub would authenticate the first one it knows,
  possibly an account with no access to this repository. "IdentitiesOnly=yes"
  with "-i <file>.pub" restricts ssh to the matching key (the .pub file is only
  a selector, the agent still does the signing). Use -NoPinAuthKey to skip it.

  No private key is ever read: only the PUBLIC key file is used, as exported by
  Sync-PubKeys.ps1.

.PARAMETER Email
  Verified e-mail of the GitHub account (the ID+login@users.noreply.github.com
  address always qualifies). Asked interactively if missing.
  Pass "auto" to build that no-reply address automatically: the numeric id is
  read from the GitHub API (https://api.github.com/users/<login>) for the
  account given by -GitHubUser, or else named in the key file
  (id_ed25519_<account>_github.pub). No extra tool is needed (unlike the .sh
  scripts, which need jq).

.PARAMETER GitHubUser
  GitHub account; selects "<Dir>\id_ed25519_<account>_github.pub". Asked
  interactively if neither this nor -KeyFile is given.

.PARAMETER KeyFile
  Public key file to use instead of the one derived from -GitHubUser.

.PARAMETER SignerPath
  Full path of op-ssh-sign.exe, when it is not in a standard location.
  The path 1Password shows under key > ... > Configure Commit Signing > Copy
  Snippet is the authoritative one.

.PARAMETER NoPinAuthKey
  Do not set core.sshCommand (leave authentication to ~\.ssh\config).

.EXAMPLE
  cd C:\src\myrepo
  powershell -ExecutionPolicy Bypass -File C:\path\to\windows\Git-Config.ps1 -Email me@example.org -GitHubUser myaccount

.NOTES
  Requires git >= 2.34 and the 1Password desktop app with its SSH agent
  enabled. Exit status: 0 success, 1 usage or missing prerequisite.
  Tested on Windows 11 with Windows OpenSSH and the 1Password agent
  (authentication key pinning). Signing through op-ssh-sign.exe has not been
  exercised end to end yet.
#>
[CmdletBinding()]
param(
  [string] $Email,
  [string] $GitHubUser,
  [string] $KeyFile,
  [string] $SignerPath,
  [string] $Dir = (Join-Path $HOME ".ssh\pub"),
  [switch] $NoPinAuthKey
)

$ErrorActionPreference = 'Stop'

# Run git and throw on a non-zero exit code, so a failed `git config` is never
# silently ignored.
function Invoke-Git {
  param([string[]] $GitArgs)
  $out = & git @GitArgs 2>&1
  if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $($out | Out-String)" }
  return $out
}

# Git (and the ssh it launches) accept forward slashes on Windows and they avoid
# every quoting problem with backslashes inside core.sshCommand.
function ConvertTo-GitPath {
  param([string] $Path)
  return ($Path -replace '\\', '/')
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw "'git' not found in PATH" }
if ((& git rev-parse --is-inside-work-tree 2>$null) -ne 'true') {
  throw "Run this inside a Git repository."
}

# Resolve the key first: "-Email auto" may need the account name from its file name.
if (-not $KeyFile) {
  if (-not $GitHubUser) { $GitHubUser = Read-Host "Enter your GitHub account" }
  $KeyFile = Join-Path $Dir "id_ed25519_${GitHubUser}_github.pub"
}
if (-not (Test-Path -LiteralPath $KeyFile)) {
  throw "Public key not found: $KeyFile (run Sync-PubKeys.ps1, or check the item title)"
}

if (-not $Email) { $Email = Read-Host "Enter your GitHub verified email (or 'auto')" }
if ($Email -eq 'auto') {
  if (-not $GitHubUser) {
    # No -GitHubUser: recover the account from "id_ed25519_<account>_github.pub".
    $km = [regex]::Match((Split-Path -Leaf $KeyFile), '^id_ed25519_(?<account>.+)_github\.pub\z')
    if (-not $km.Success) { throw "-Email auto: cannot guess the GitHub account from '$KeyFile'; pass -GitHubUser." }
    $GitHubUser = $km.Groups['account'].Value
  }
  # GitHub's rule for account names; also keeps the value safe inside the URL.
  if ($GitHubUser -notmatch '^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}\z') { throw "Invalid GitHub account name: '$GitHubUser'" }
  try {
    # Unauthenticated: 60 requests per hour and per IP, plenty for a one-off setup.
    $ghUser = Invoke-RestMethod -Uri "https://api.github.com/users/$GitHubUser" -Headers @{ Accept = 'application/vnd.github+json' }
  } catch {
    throw "Could not query the GitHub API for '$GitHubUser' (unknown account, network down or rate limit): $($_.Exception.Message)"
  }
  $Email = "$($ghUser.id)+$($ghUser.login)@users.noreply.github.com"
  "Using GitHub no-reply address: $Email"
}

# ------------------------------------------------------------- op-ssh-sign --
# Known install locations: the per-user App Installer link first, then the
# machine-wide install. -SignerPath always wins.
if (-not $SignerPath) {
  # Skip a base variable that is unset instead of failing inside Join-Path.
  $candidates = @()
  if ($env:LOCALAPPDATA) { $candidates += Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\op-ssh-sign.exe" }
  if ($env:ProgramFiles) { $candidates += Join-Path $env:ProgramFiles "1Password\app\8\op-ssh-sign.exe" }
  $SignerPath = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
  if (-not $SignerPath) {
    $cmd = Get-Command op-ssh-sign.exe -ErrorAction SilentlyContinue
    if ($cmd) { $SignerPath = $cmd.Source }
  }
}
if (-not $SignerPath -or -not (Test-Path -LiteralPath $SignerPath)) {
  throw "op-ssh-sign.exe not found (is the 1Password desktop app installed?). Pass -SignerPath."
}

# ----------------------------------------------------------- configuration --
# Only the first line of the .pub file is the key; the rest (if any) is ignored.
$pubKey = (Get-Content -LiteralPath $KeyFile -TotalCount 1).Trim()
if ($pubKey -notmatch '^(ssh-|ecdsa-|sk-)') { throw "$KeyFile does not look like an OpenSSH public key." }

[void](Invoke-Git @('config', '--local', 'user.email', $Email))
[void](Invoke-Git @('config', '--local', 'gpg.format', 'ssh'))
[void](Invoke-Git @('config', '--local', 'user.signingkey', $pubKey))
[void](Invoke-Git @('config', '--local', 'gpg.ssh.program', (ConvertTo-GitPath $SignerPath)))
"Signing mode: 1Password desktop app ($SignerPath)"

if (-not $NoPinAuthKey) {
  $keyForSsh = ConvertTo-GitPath (Resolve-Path -LiteralPath $KeyFile).Path
  # Windows OpenSSH client: Git for Windows' bundled MSYS ssh cannot reach the 1Password agent pipe.
  $sshExe = ConvertTo-GitPath "$env:SystemRoot\System32\OpenSSH\ssh.exe"
  [void](Invoke-Git @('config', '--local', 'core.sshCommand', "$sshExe -o IdentitiesOnly=yes -i '$keyForSsh'"))
  "Authentication key pinned: core.sshCommand uses $keyForSsh"
}

[void](Invoke-Git @('config', '--local', 'commit.gpgsign', 'true'))
[void](Invoke-Git @('config', '--local', 'tag.gpgsign', 'true'))
"done."

# SIG # Begin signature block
# MIImkwYJKoZIhvcNAQcCoIImhDCCJoACAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCA4m6SfsHA/KeO4
# yfXCfKkGrNYEmXd2nn8RiVD+4AkqcKCCH9IwggWNMIIEdaADAgECAhAOmxiO+dAt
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
# BgEEAYI3AgELMQ4wDAYKKwYBBAGCNwIBFTAvBgkqhkiG9w0BCQQxIgQg+g+hmCz1
# k88u+Xw/GYirlx5lAH9paCfjvDNCSzTuW5owDQYJKoZIhvcNAQEBBQAEggGAhZwT
# JHNo9v7dmXwswGhAdq9sDi5cX2oeVwb5Ipu2puJbex182MyX47XX77Af2bUigpnC
# EvmmmpYrJLjdh+ZmykiYKy5i5SKh/ZR7A4jvW0loDoACDPaMxYXeBs25klqlWkBj
# VJwcfsjNRt4/YLX85oMj+VNwvHjpyFhDaFzBw8r+qnQvFu/vgSAUT8DFZ7LGM2dx
# r8leRWh00vrzU2SYR/eMorRgxo3YUOFPJxub84O85B3SURCmMzkBixdUnn4ipkVW
# gIrOub9IJf6ss2Pyd8cM+qxUE4CQAhx2pK/zXDPjf4LFigtBhpywBNL22XHEKIbe
# rnJwSJJKh8vArGVQkouitvmyjF072FJX1LazGTilqwAshQeEqn/GgSZNfVmIn4Ae
# DZXaqQ/Dsi9g3YG0Vooul30Iy1t93w2dQaKLzRUmT0r/r+ADueG2IodaNsEDE+ku
# UJlYLE4bvxlQGLr3waSyXPlEgOZmw0eGg1BxYhAT/ZtsC9GfoJT902XA4V2XoYID
# JjCCAyIGCSqGSIb3DQEJBjGCAxMwggMPAgEBMH0waTELMAkGA1UEBhMCVVMxFzAV
# BgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMUEwPwYDVQQDEzhEaWdpQ2VydCBUcnVzdGVk
# IEc0IFRpbWVTdGFtcGluZyBSU0E0MDk2IFNIQTI1NiAyMDI1IENBMQIQCE/cM09+
# RU7bww+P+ZIYNTANBglghkgBZQMEAgEFAKBpMBgGCSqGSIb3DQEJAzELBgkqhkiG
# 9w0BBwEwHAYJKoZIhvcNAQkFMQ8XDTI2MTIxOTA4Mjg0NFowLwYJKoZIhvcNAQkE
# MSIEINzi0YKYBLSQk0bOCDaUsUuztu5uin3EVh9ReAtUtUJqMA0GCSqGSIb3DQEB
# AQUABIICAK2/lSsQMdE4jK6jsh+KnN07qAKsg89vLou0UZ3l7zM1sSzJwBiojfMk
# V1lAvmqzWe9W5HV8xsDgra14wgqZYcRc5ZC25ZfHfgkvx0ekrTRVTBlqEs87LHo1
# nFHSw8RCix42bYXUcGj53BtCWlkRlmU99ztcAjoHmtgtK0WvMfhkSrfGn0Yio0gz
# 8wH3ZHf5JhcEQyQVkF4H3kJn7oNNvdydSO496ciaafklsZtuJvcEHmy2dBvXDzjr
# 3iFfXSUQkZ1kPApSb35H2+w7bZrQw+LJJrACtJ5LpDb8AnNrCAbHWLVlVnzP+zsl
# jeMLKgoE5cTwVL8hayyDlvSkA9S7StRmKPFOUUbCVMIHM4nn+1I1PxdkwLcNmtlj
# GFP+Zdn52aw9V/ba6H1UKkvDfpGm7fuKsQnoUYEXHDi87dCxEsrc9kLVREyWb2FJ
# ZGdxkDOoHuREobc5BVHJcdky7GroWWdO907bn1vpQkp7YcjsaBwfPeArQncUE/BR
# nslKkfLn2jTEJa0z3GANDfpK8/G5Xl7boucfEr7Ak92faW5CUzkEjYSaouHMXTbH
# HrIDdAlfsPqlZ7jGp7zZq2ZtFOAcjW7kgUSxqdfPBQUII/MlUqJROndDbQOl+bWw
# AYmkixHGr5IzNZiVo30YotmqRKEhMRVE7ZTypUTP5QzLpPV1UGny
# SIG # End signature block
