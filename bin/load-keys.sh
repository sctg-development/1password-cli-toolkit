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
# load-keys.sh
# ============
# Headless alternative to the 1Password SSH agent: load the SSH keys stored
# in 1Password into a local ssh-agent, using a service account.
#
# Why: the 1Password SSH agent needs the desktop app, which a server without a
# screen does not have. A service account can read the vaults it was granted
# through the `op` CLI, so we feed a plain ssh-agent with those keys instead.
# On a machine with the desktop app, prefer its built-in agent.
#
# SECURITY
#   - Private keys go 1Password -> `op` -> pipe -> `ssh-add -`. Never on disk,
#     never in a variable, never printed.
#   - Keys are loaded with a lifetime (-t, default 8h); the agent forgets them.
#   - The agent socket is private (umask 077; a directory created for it is 700).
#   - Tokens: a service account only sees its own vaults, so there is one token
#     per vault. They are declared in ~/.ssh/op-vaults.conf (override with
#     $OP_VAULTS_CONF), one line per vault:
#         <vault uuid>  <NAME_OF_THE_ENV_VARIABLE_HOLDING_THE_TOKEN>  [label]
#     Only the variable NAME is stored there, never the token itself.
#     sync-pubkeys.sh reads the same file.
#
# EXIT STATUS
#   0 all keys are in the agent; 1 usage or prerequisite error; 2 no item
#   found; 3 at least one vault or key could not be read or loaded.
#
# USAGE
#   ./load-keys.sh [-t lifetime] [-v vault]... [-c category] [-s socket] [-r]
#     -t lifetime  ssh-add -t value (default 8h; "0" = no limit).
#     -v vault     Restrict to this vault (ID or label from op-vaults.conf).
#                  Repeatable. Default: every vault of op-vaults.conf, each
#                  with its own service account token.
#     -c category  1Password category (default "SSH Key").
#     -s socket    Agent socket (default $XDG_RUNTIME_DIR/openssh_agent,
#                  the socket of the systemd user unit ssh-agent.socket, started on demand).
#     -r           Remove all keys from the agent before loading.
#
#   Point ssh to the agent in ~/.ssh/config:
#     Host *
#       IdentityAgent /run/user/1000/openssh_agent     (replace 1000 by your uid)
#   Use a LITERAL path: OpenSSH expands ${XDG_RUNTIME_DIR} but libssh (used by
#   Ansible's network_cli with ansible-pylibssh) does not, and then fails with
#   "Error from connect(${XDG_RUNTIME_DIR}/openssh_agent)".
#
#   To select one key of a loaded agent without a private key file, give ssh
#   its PUBLIC file (see sync-pubkeys.sh):  ssh -o IdentitiesOnly=yes -i key.pub host

# ---------------------------------------------------------------- defaults ---
lifetime="8h"             # how long the agent keeps each key (ssh-add -t)
vaults=()                 # empty = every vault of the config file
category="SSH Key"        # 1Password item category to load
reset=0                   # 1 = empty the agent before loading
# Default socket = the one of the systemd user unit ssh-agent.socket, which
# starts the agent on first use (no extra daemon to manage).
sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/openssh_agent"

# ------------------------------------------------------- option parsing -----
while getopts "t:v:c:s:rh" opt; do
  case "$opt" in
    t) lifetime="$OPTARG" ;;
    v) vaults+=("$OPTARG") ;;
    c) category="$OPTARG" ;;
    s) sock="$OPTARG" ;;
    r) reset=1 ;;
    *) sed -n '/^# USAGE/,/^$/p' "$0" >&2; exit 1 ;;   # print the USAGE block above
  esac
done

# ------------------------------------------------------------- vaults -------
# Build the list of "targets" (vault + name of the variable holding its token)
# to process, from op-vaults.conf (format: see SECURITY in the header).
#   - no -v : every vault of the file (or, without a file, whatever `op` sees);
#   - -v X  : X is a vault uuid or a label of the file; an X that is not in the
#             file is used as-is with the ambient authentication.
# NOTE: this block and use_token() are duplicated in sync-pubkeys.sh on
# purpose, so that each script can be published and used on its own.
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
use_token() {
  case "$1" in ''|-) return 0 ;; esac
  local val="${!1:-}"
  [ -n "$val" ] || { echo "error: \$$1 is empty or unset (token of a vault in $conf)" >&2; return 1; }
  export OP_SERVICE_ACCOUNT_TOKEN="$val"
}

for cmd in op jq ssh-agent ssh-add; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "error: '$cmd' not found" >&2; exit 1; }
done

umask 077
# Create the socket's directory only if missing (mode 700). Never chmod an
# existing one: with "-s /tmp/x.sock" that would change the permissions of /tmp.
sockdir="$(dirname "$sock")"
if [ ! -d "$sockdir" ]; then
  mkdir -p "$sockdir" && chmod 700 "$sockdir" || exit 1
fi
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT

# --- agent: reuse the one on $sock, or start it ------------------------------
# `ssh-add -l` exits 0 (keys listed), 1 (agent running, no key) or 2 (no agent
# reachable). With the systemd socket unit, merely connecting starts the agent,
# so exit 2 only happens when no such unit exists: then we run our own agent on
# that path (a stale socket file left by a dead agent is removed first).
SSH_AUTH_SOCK="$sock" ssh-add -l >/dev/null 2>&1
if [ $? -eq 2 ]; then
  rm -f "$sock"
  ssh-agent -a "$sock" >/dev/null || { echo "error: cannot start ssh-agent" >&2; exit 1; }
  echo "agent    : started on $sock"
fi
export SSH_AUTH_SOCK="$sock"
[ "$reset" = 1 ] && ssh-add -D >/dev/null 2>&1 && echo "agent    : keys cleared"

# --- list items --------------------------------------------------------------
# One line per item: "<id>\t<title>\t<vault id>\t<token var or ->".
: > "$tmp/items"
list_failed=0
n=0
while [ $n -lt ${#tv[@]} ]; do
  v="${tv[$n]}"; tok="${tt[$n]}"; n=$((n + 1))
  vopt=(); [ -n "$v" ] && vopt=(--vault "$v")
  use_token "$tok" || { list_failed=$((list_failed + 1)); continue; }
  if out=$(op item list --categories "$category" "${vopt[@]}" --format json 2>"$tmp/err"); then
    printf '%s\n' "$out" | jq -r --arg t "${tok:--}" '.[]? | [.id, .title, .vault.id, $t] | @tsv' >> "$tmp/items"
  else
    echo "error: 'op item list' failed for vault '${v:-all}': $(cat "$tmp/err")" >&2
    list_failed=$((list_failed + 1))
  fi
done
[ -s "$tmp/items" ] || { echo "No '$category' items found." >&2; exit 2; }

# --- load keys ---------------------------------------------------------------
# Skip keys the agent already holds so a re-run is cheap and idempotent. The
# comparison uses the PUBLIC key ("<type> <base64>"), read without touching the
# private key. The agent content is read once; two items sharing one key are
# harmless (the agent ignores a duplicate).
loaded=0; already=0; failed=$list_failed
ssh-add -L > "$tmp/current" 2>/dev/null
while IFS=$'\t' read -r id title vault_id tokvar; do
  [ -n "$id" ] || continue
  use_token "$tokvar" || { failed=$((failed + 1)); continue; }
  pub=$(op item get "$id" --vault "$vault_id" --fields "public key" </dev/null 2>/dev/null | sed -e 's/^"//' -e 's/"$//')
  # Already in the agent? (compare "<type> <base64>")
  key=$(printf '%s' "$pub" | awk '{print $1" "$2}')
  if [ -n "$key" ] && grep -qF "$key" "$tmp/current"; then
    echo "present  : $title"; already=$((already + 1)); continue
  fi
  # Private key: straight from `op` into ssh-add through the pipe. The field is
  # addressed by its ID (private_key), because its LABEL is localized
  # ("private key", "clé privée", ...). ssh-format=openssh gives ssh-add the
  # OpenSSH format it needs. Both tools' errors end up in $tmp/err.
  if op read "op://$vault_id/$id/private_key?ssh-format=openssh" </dev/null 2>"$tmp/err" \
       | ssh-add -t "$lifetime" - >/dev/null 2>>"$tmp/err"; then
    echo "loaded   : $title"; loaded=$((loaded + 1))
  else
    echo "failed   : $title: $(tr '\n' ' ' < "$tmp/err")" >&2; failed=$((failed + 1))
  fi
done < "$tmp/items"

echo "done: $loaded loaded, $already already present, $failed failed (lifetime: $lifetime, agent: $sock)"
[ "$failed" -eq 0 ] || exit 3
