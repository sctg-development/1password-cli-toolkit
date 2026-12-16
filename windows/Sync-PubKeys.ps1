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