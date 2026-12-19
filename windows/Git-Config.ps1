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
