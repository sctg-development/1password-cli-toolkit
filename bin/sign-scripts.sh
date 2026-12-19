#!/usr/bin/env bash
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
#
# sign-scripts.sh - Authenticode-sign PowerShell scripts from macOS / Linux.
#
# WHY: Windows execution policies (RemoteSigned / AllSigned) only trust signed
# .ps1 files. This script is the *nix twin of windows/Sign-Scripts.ps1 and is
# called by .githooks/pre-commit; it can also be run by hand.
#
# SECURITY: the PFX and its password are read from 1Password
# ("op read") into a private temporary directory (mode 700) that is deleted on
# exit, whatever happens. They are never written anywhere else.
#
# USAGE
#   ./sign-scripts.sh [-i op://vault/item] [-t tsa_url|none] file.ps1 [file2.ps1 ...]
#     -i  1Password item holding signing.pfx and the field 'password'
#         (default: the toolkit's signing item)
#     -t  RFC 3161 time-stamp authority (default http://timestamp.digicert.com).
#         Without a timestamp the signature dies with the certificate (1 year);
#         'none' disables it for offline work.
#
# REQUIREMENTS: 1Password CLI (op) and osslsigncode >= 2.0
#   macOS: brew install osslsigncode      Debian/Ubuntu: sudo apt install osslsigncode
#   Fedora: sudo dnf install osslsigncode
set -euo pipefail

item='op://GitHub SCTG-Development/1password-cli-toolkit code signing'
tsa='http://timestamp.digicert.com'
while getopts "i:t:h" o; do
  case "$o" in
    i) item="$OPTARG" ;;
    t) tsa="$OPTARG" ;;
    h|*) sed -n '/^# USAGE/,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  esac
done
shift $((OPTIND - 1))
[ "$#" -gt 0 ] || { echo "No file given (see -h)." >&2; exit 1; }

command -v op >/dev/null 2>&1 || { echo "The 1Password CLI ('op') is required." >&2; exit 1; }
command -v osslsigncode >/dev/null 2>&1 || {
  echo "'osslsigncode' is required: brew install osslsigncode | sudo apt install osslsigncode | sudo dnf install osslsigncode" >&2
  exit 1
}

# 700 on the directory is enough to protect the files inside it from other users.
tmp="$(mktemp -d)"
chmod 700 "$tmp"
trap 'rm -rf "$tmp"' EXIT

# The PFX already embeds the leaf certificate and the whole CA chain, and is
# the same file the Windows signer uses. The password goes through a file
# (-readpass) rather than the command line, where other users could see it.
op read --out-file "$tmp/signing.pfx" "$item/signing.pfx" >/dev/null
( umask 077; op read "$item/password" > "$tmp/pass" )

ts_args=()
[ "$tsa" = none ] || ts_args=(-ts "$tsa")

for f in "$@"; do
  [ -f "$f" ] || { echo "Not a file: $f" >&2; exit 1; }
  # Drop any previous signature block first (it runs to the end of the file):
  # osslsigncode would otherwise refuse to sign, or stack a second block.
  # Also force CRLF endings: Windows PowerShell computes the script hash over
  # CRLF text, so an LF-only file would show up as tampered on Windows.
  awk '/^# SIG # Begin signature block/ { exit } { sub(/\r$/, ""); print $0 "\r" }' "$f" > "$tmp/unsigned.ps1"
  osslsigncode sign -pkcs12 "$tmp/signing.pfx" -readpass "$tmp/pass" -h sha256 \
    ${ts_args[@]+"${ts_args[@]}"} -in "$tmp/unsigned.ps1" -out "$tmp/signed.ps1" >/dev/null
  # Overwrite in place only after a successful signature (set -e aborts before).
  cat "$tmp/signed.ps1" > "$f"
  echo "Signed $f"
done
