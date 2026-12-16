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
# sync-pubkeys.sh
# ===============
#
# PURPOSE
#   Export the PUBLIC part of every SSH key stored in 1Password to plain
#   "<name>.pub" files in a local directory (default: ~/.ssh/pub).
#
#   Why: when the 1Password SSH agent holds your private keys, OpenSSH still
#   needs a *public* key file to know WHICH key to ask the agent to sign with
#   (see "IdentityFile <file>.pub" + "IdentitiesOnly yes" in ~/.ssh/config).
#   Public keys are not secret, so keeping them on disk is fine.
#
# SECURITY
#   Only the "public key" field of each item is requested from 1Password
#   ("op item get <id> --fields 'public key'"). The private key is never read,
#   never written to disk and never passed through this script.
#
# AUTHENTICATION (several vaults)
#   A 1Password service account only sees the vaults it was granted, so a
#   setup with several vaults needs one token per vault. They are declared in
#   ~/.ssh/op-vaults.conf (override with $OP_VAULTS_CONF), one line per vault:
#       <vault uuid>  <NAME_OF_THE_ENV_VARIABLE_HOLDING_THE_TOKEN>  [label]
#   Only the variable NAME is stored there, never the token itself. The script
#   switches token vault by vault. Without that file it uses whatever `op` is
#   already authenticated with (desktop app integration, or a single token in
#   $OP_SERVICE_ACCOUNT_TOKEN). load-keys.sh reads the same file.
#
# WHAT IT DOES
#   1. Optionally clears the environment variables that make `op` ignore your
#      interactive account (service account / Connect server) -- see -u.
#   2. Lists the 1Password items of the chosen category (default "SSH Key"),
#      vault by vault (see AUTHENTICATION), or only the vaults given with -v.
#   3. For each item, reads its public key and writes "<sanitized title>.pub".
#      A file is rewritten only if its content changed (idempotent).
#   4. Records the generated file names in "<dir>/.op-sync-manifest" so that
#      -p can later delete ONLY files this script created and that no longer
#      exist in 1Password.
#
# EXIT STATUS
#   0 all vaults/items were read; 1 usage or prerequisite error; 2 nothing
#   found at all; 3 some vault or item could not be read (the files that
#   could be read were still written, and pruning was skipped).
#
# USAGE
#   ./sync-pubkeys.sh [-d dir] [-v vault]... [-a account] [-c category] [-u] [-p]
#
#     -d dir       Destination directory (default: ~/.ssh/pub).
#     -v vault     Restrict to this vault (ID or label from op-vaults.conf).
#                  Repeatable. Default: every vault of op-vaults.conf, each with
#                  its own service account token (or, without that file, all
#                  vaults visible to `op`).
#     -a account   1Password account (shorthand, sign-in address or ID, as
#                  shown by `op account list`). Default: op's default account.
#     -c category  Item category to list (default: "SSH Key").
#     -u           Ignore OP_SERVICE_ACCOUNT_TOKEN (and OP_CONNECT_HOST /
#                  OP_CONNECT_TOKEN) for this run, so `op` uses the desktop app
#                  integration and sees all of YOUR vaults. Only affects this
#                  script's process (and `op` children); your shell is untouched
#                  as long as you EXECUTE the script instead of `source`-ing it.
#     -p           Prune: delete previously generated .pub files whose item no
#                  longer exists. Skipped automatically if nothing was found or
#                  if any item could not be read (to avoid deleting files
#                  because of a transient authentication problem).
#
# NAMING TIP
#   Name your 1Password items "user@host" (e.g. "root@server1"); the file then
#   becomes "root@server1.pub", matching a ssh_config such as:
#       Host *
#         IdentityFile ~/.ssh/pub/%r@%n.pub
#         IdentitiesOnly yes
#
# REQUIREMENTS
#   - 1Password CLI ("op"), signed in or integrated with the desktop app
#     (1Password > Settings > Developer > "Integrate with 1Password CLI").
#   - jq (to parse op's JSON output).
#   - Compatible with bash 3.2 (macOS default): no associative arrays, no
#     mapfile, no ${var,,}.

# usage: print the USAGE section of this file's header to stderr and exit 1.
# It is extracted from the comments above so the help never drifts from the doc.
usage() {
  sed -n '2,200p' "$0" | sed -n '/^# USAGE/,/^# NAMING TIP/p' | sed '$d' >&2
  exit 1
}

# ---------------------------------------------------------------- defaults ---
dir="$HOME/.ssh/pub"      # where the .pub files are written
vaults=()                 # empty array = all vaults
account=""                # empty = op's default account
category="SSH Key"        # 1Password item category to export
prune=0                   # 1 = delete stale generated files
ignore_sa=0               # 1 = unset service-account / Connect variables

# ------------------------------------------------------- option parsing -----
while getopts "d:v:a:c:uph" opt; do
  case "$opt" in
    d) dir="$OPTARG" ;;
    v) vaults+=("$OPTARG") ;;   # may be given several times
    a) account="$OPTARG" ;;
    c) category="$OPTARG" ;;
    u) ignore_sa=1 ;;
    p) prune=1 ;;
    *) usage ;;
  esac
done

# --------------------------------------------- authentication environment ---
# When OP_SERVICE_ACCOUNT_TOKEN is set, `op` authenticates as that service
# account and ONLY sees the vaults granted to it -- your personal/team vaults
# then look empty (e.g. `op item list` returns []). The same holds for the
# Connect variables. Unsetting them here affects only this process and the
# `op` processes it spawns.
if [ "$ignore_sa" = 1 ]; then
  unset OP_SERVICE_ACCOUNT_TOKEN OP_CONNECT_HOST OP_CONNECT_TOKEN
fi

# ------------------------------------------------------------- vaults -------
# Build the list of "targets" (vault + name of the variable holding its token)
# to process, from op-vaults.conf (format: see AUTHENTICATION in the header).
#   - no -v : every vault of the file (or, without a file, whatever `op` sees);
#   - -v X  : X is a vault uuid or a label of the file; an X that is not in the
#             file is used as-is with the ambient authentication.
# NOTE: this block and use_token() are duplicated in load-keys.sh on purpose,
# so that each script can be published and used on its own.
conf="${OP_VAULTS_CONF:-$HOME/.ssh/op-vaults.conf}"
cf_vault=(); cf_token=(); cf_label=()
if [ -f "$conf" ]; then
  while read -r cv ct cl; do
    case "$cv" in ''|\#*) continue ;; esac
    cf_vault+=("$cv"); cf_token+=("$ct"); cf_label+=("$cl")
  done < "$conf"
fi

# Targets are two parallel arrays (bash 3.2 has no associative arrays):
# tv[i] = vault ("" means "every vault visible"), tt[i] = token variable name.
tv=(); tt=()
if [ ${#vaults[@]} -gt 0 ]; then
  for want in "${vaults[@]}"; do
    found=0; i=0
    while [ $i -lt ${#cf_vault[@]} ]; do
      if [ "$want" = "${cf_vault[$i]}" ] || [ "$want" = "${cf_label[$i]}" ]; then
        tv+=("${cf_vault[$i]}"); tt+=("${cf_token[$i]}"); found=1
      fi
      i=$((i + 1))
    done
    [ "$found" = 1 ] || { tv+=("$want"); tt+=(""); }
  done
elif [ ${#cf_vault[@]} -gt 0 ]; then
  tv=("${cf_vault[@]}"); tt=("${cf_token[@]}")
else
  tv=(""); tt=("")
fi

# use_token VARNAME
#   Make every following `op` call authenticate with the service account token
#   stored in the environment variable named VARNAME. The export only affects
#   this process and its children, never the caller's shell.
#   Arguments: VARNAME, or "" / "-" to keep the current (ambient) authentication.
#   Returns:   0 on success (or nothing to do), 1 if the variable is empty/unset
#              (an error is printed; the caller counts it and skips the vault).
#   Edge case: does nothing with -u, so the desktop app integration is used.
use_token() {
  [ "$ignore_sa" = 1 ] && return 0
  case "$1" in ''|-) return 0 ;; esac
  local val="${!1:-}"
  [ -n "$val" ] || { echo "error: \$$1 is empty or unset (token of a vault in $conf)" >&2; return 1; }
  export OP_SERVICE_ACCOUNT_TOKEN="$val"
}

# ------------------------------------------------------ prerequisites -------
for cmd in op jq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "error: '$cmd' not found in PATH" >&2; exit 1; }
done

# Private temp dir for intermediate files; removed on exit (even on Ctrl-C).
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT

# Destination directory. A directory WE create gets mode 700 because it lives
# next to your private SSH files. An existing one is left alone: with
# "-d /tmp" a blind chmod would change the permissions of /tmp itself.
if [ ! -d "$dir" ]; then
  mkdir -p "$dir" && chmod 700 "$dir" || exit 1
fi
manifest="$dir/.op-sync-manifest"   # names of the files generated by this tool

# Extra arguments passed to every `op` call (only --account when requested).
# An empty array expands to nothing, which is what we want.
op_global=()
[ -n "$account" ] && op_global+=(--account "$account")

# ---------------------------------------------------------- list items ------
# One line per item: "<id>\t<title>\t<vault id>\t<token var or ->". The token
# variable name travels with the item because `op item get` must later be run
# with the SAME token that listed it (each token only sees its own vaults).
# A vault that cannot be listed is reported and disables pruning.
: > "$tmp/items"
list_failed=0
n=0
while [ $n -lt ${#tv[@]} ]; do
  v="${tv[$n]}"; tok="${tt[$n]}"; n=$((n + 1))
  vopt=(); [ -n "$v" ] && vopt=(--vault "$v")
  use_token "$tok" || { list_failed=$((list_failed + 1)); continue; }
  if out=$(op item list "${op_global[@]}" --categories "$category" "${vopt[@]}" --format json 2>"$tmp/err"); then
    printf '%s\n' "$out" | jq -r --arg t "${tok:--}" '.[]? | [.id, .title, .vault.id, $t] | @tsv' >> "$tmp/items"
  else
    echo "error: 'op item list' failed for vault '${v:-all}': $(cat "$tmp/err")" >&2
    list_failed=$((list_failed + 1))
  fi
done

if [ ! -s "$tmp/items" ]; then
  echo "No '$category' items found. Check with: op account list ; op vault list" >&2
  echo "(if OP_SERVICE_ACCOUNT_TOKEN is set, try -u; to see categories in use:" >&2
  echo " op item list --format json | jq -r '.[].category' | sort | uniq -c)" >&2
  exit 2
fi

# ------------------------------------------------- export public keys -------
: > "$tmp/names"   # file names written (or confirmed up to date) in this run
written=0          # files created or updated
skipped=$list_failed   # vaults/items that could not be read

while IFS=$'\t' read -r id title vault_id tokvar; do
  [ -n "$id" ] || continue
  use_token "$tokvar" || { skipped=$((skipped + 1)); continue; }

  # Read ONLY the public key field. </dev/null stops `op` from consuming the
  # loop's stdin. op may wrap the value in double quotes: strip them.
  # --vault is mandatory for service accounts (harmless otherwise); the vault
  # ID comes from the item list. op's stderr is kept to report real errors.
  raw=$(op item get "$id" "${op_global[@]}" --vault "$vault_id" --fields "public key" </dev/null 2>"$tmp/err")
  [ -n "$raw" ] || { [ -s "$tmp/err" ] && echo "error    : '$title': $(cat "$tmp/err")" >&2; }
  pub=$(printf '%s' "$raw" | sed -e 's/^"//' -e 's/"$//')

  # Sanity check: an OpenSSH public key starts with its type
  # (ssh-ed25519, ssh-rsa, ecdsa-sha2-*, sk-ssh-ed25519@openssh.com, ...).
  case "$pub" in
    ssh-*|ecdsa-*|sk-*) ;;
    *)
      echo "skipped  : '$title' (no readable 'public key' field)" >&2
      skipped=$((skipped + 1))
      continue
      ;;
  esac

  # File name: item title with every character outside [A-Za-z0-9._@-]
  # replaced by "_" (keeps "user@host" intact, avoids path problems).
  name=$(printf '%s' "$title" | tr -c 'A-Za-z0-9._@-' '_')
  # Two items with the same sanitized title: disambiguate with the item ID.
  # Which one keeps the plain name depends on the listing order, so give
  # items unique titles if you rely on stable file names.
  if grep -qxF "$name.pub" "$tmp/names"; then
    name="${name}_$(printf '%s' "$id" | cut -c1-6)"
  fi
  file="$dir/$name.pub"

  # Write only when missing or different, so timestamps stay meaningful.
  if [ ! -f "$file" ] || [ "$(cat "$file")" != "$pub" ]; then
    printf '%s\n' "$pub" > "$file"
    chmod 644 "$file"          # public keys may be world-readable
    echo "written  : $file"
    written=$((written + 1))
  fi
  echo "$name.pub" >> "$tmp/names"
done < "$tmp/items"

# ------------------------------------------------------------ pruning -------
# Safety: prune only if every item was read successfully; otherwise an
# authentication hiccup could delete keys that still exist in 1Password.
do_prune=0
if [ "$prune" = 1 ]; then
  if [ "$skipped" -gt 0 ]; then
    echo "warning: $skipped item(s) skipped, pruning disabled for this run" >&2
  else
    do_prune=1
  fi
fi

if [ "$do_prune" = 1 ]; then
  # Delete files listed in the manifest (i.e. generated by us earlier) that
  # are not in this run's list. Files you created by hand are never touched.
  if [ -f "$manifest" ]; then
    while read -r old; do
      [ -n "$old" ] || continue
      grep -qxF "$old" "$tmp/names" || { rm -f "$dir/$old"; echo "removed  : $dir/$old"; }
    done < "$manifest"
  fi
  sort -u "$tmp/names" > "$manifest"
else
  # No pruning: keep previously generated names in the manifest (union), so a
  # later successful -p run can still clean them up.
  { [ -f "$manifest" ] && cat "$manifest"; cat "$tmp/names"; } | sort -u > "$tmp/manifest.new"
  cat "$tmp/manifest.new" > "$manifest"
fi

echo "done: $written written, $skipped skipped, $(wc -l < "$tmp/names" | tr -d ' ') key(s) in $dir"
# Non-zero when something could not be read, so callers (cron, CI) can notice.
[ "$skipped" -eq 0 ] || exit 3
