#!/usr/bin/env bash
# Resolve <domain> and every host under it to 127.0.0.1, where kind publishes
# the Istio ingress gateway. Run through make:
#
#   make dns          scripts/dns.sh set    <domain>
#   make dns-unset    scripts/dns.sh unset  <domain>
#   make dns-status   scripts/dns.sh status <domain>
#
# macOS: dnsmasq, running as you on 127.0.0.1:53535, answers for the domain,
#   and /etc/resolver/<domain> sends that domain's lookups -- and nothing
#   else -- to it. Adapted from geobee-io/toolbox (bin/lib/dns.sh).
# Linux: a marked block of the cluster's hostnames in /etc/hosts. That is not
#   a wildcard: a hostname added to routes/ must be added to HOSTS below too.
#
# `localhost` needs nothing on macOS: the system resolver, curl and browsers
# already send *.localhost to loopback. An /etc/resolver/localhost file would
# hand that built-in behaviour to a daemon that can be stopped, so `set` does
# nothing there.
set -euo pipefail

# The cluster's hostnames, for /etc/hosts and the checks. Keep in step with
# routes/templates.
HOSTS=(ping apim am auth gateway argocd mesh)
MARK="gravitee-kind dns"

die() { echo "error: $*" >&2; exit 1; }
begin() { echo "# >>> $MARK $1"; }
end() { echo "# <<< $MARK $1"; }

usage() {
  cat <<'EOF'
scripts/dns.sh <set|unset|status> <domain>

  set     point <domain> and everything under it at 127.0.0.1
  unset   remove it again
  status  what is configured and what resolves

Needs sudo: /etc/resolver and dnsmasq (port 53) on macOS, /etc/hosts on Linux.
EOF
}

valid_domain() {
  local d="$1"
  [[ "$d" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]] \
    || die "'$d' is not a lowercase DNS name"
  # macOS hands .local to multicast DNS (Bonjour) before any resolver file.
  [[ "$d" == local || "$d" == *.local ]] \
    && die "'.local' belongs to multicast DNS and will not resolve reliably -- use a .test domain"
  return 0
}

# Print a file without the block this script wrote for one domain.
strip_block() {
  local file="$1" domain="$2"
  [ -f "$file" ] || return 0
  awk -v b="$(begin "$domain")" -v e="$(end "$domain")" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip   { print }
  ' "$file"
}

# Write a file, with sudo only when it is not already writable. The Homebrew
# prefix is user-owned on most Macs; prompting for a password that is not
# needed is its own kind of wrong.
write() {
  local path="$1" content="$2"
  if [ -w "$path" ] || { [ ! -e "$path" ] && [ -w "$(dirname "$path")" ]; }; then
    printf '%s\n' "$content" >"$path"
  else
    printf '%s\n' "$content" | sudo tee "$path" >/dev/null
  fi
}

# Ask once, up front. Otherwise sudo prompts partway through -- or, where it
# cannot prompt, the first sudo call fails and `set -e` aborts with no output,
# which looks exactly like having done nothing.
need_sudo() {
  sudo -n true 2>/dev/null && return 0
  echo "$1 needs root. You will be asked for your password." >&2
  sudo -v || die "sudo is required"
}

gateway_check() {
  if (exec 3<>/dev/tcp/127.0.0.1/80) 2>/dev/null; then
    echo "gateway    127.0.0.1:80 open"
  else
    echo "gateway    127.0.0.1:80 closed -- is the cluster up? (make cluster)"
  fi
}

# ---------------------------------------------------------------- macOS ----
#
# dnsmasq runs as YOU, from a per-user launchd agent, on 127.0.0.1:53535 with
# a config file of its own. A port above 1024 needs no root, so Homebrew never
# runs under sudo: `sudo brew services`, the usual way to put dnsmasq on :53,
# leaves root-owned files in a Homebrew you own and breaks the next
# `brew install`. The only root write is /etc/resolver/<domain>, which tells
# macOS to send that domain -- and nothing else -- to 127.0.0.1:53535.

DNS_PORT=53535
AGENT_LABEL="io.github.c5haw.gravitee-kind.dnsmasq"

mac_dir() { echo "${GK_DNS_DIR:-$HOME/.config/gravitee-kind/dns}"; }
mac_conf() { echo "$(mac_dir)/dnsmasq.conf"; }
mac_plist() { echo "${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}/$AGENT_LABEL.plist"; }
mac_resolver() { echo "${RESOLVER_DIR:-/etc/resolver}/$1"; }
mac_dnsmasq() { echo "$(brew --prefix)/opt/dnsmasq/sbin/dnsmasq"; }

# macOS caches aggressively. Without this the change is real but invisible.
mac_flush() {
  sudo dscacheutil -flushcache 2>/dev/null || true
  sudo killall -HUP mDNSResponder 2>/dev/null || true
}

# What an earlier version of this script left behind: blocks in Homebrew's
# shared dnsmasq.conf, a dnsmasq on :53 started with `sudo brew services`, and
# root-owned files in the Homebrew prefix that stop `brew` working for you.
# Undo all three. Needs sudo, which mac_set has already asked for.
mac_repair_legacy() {
  local prefix shared user
  prefix="$(brew --prefix)"
  shared="$prefix/etc/dnsmasq.conf"
  user="$(id -un)"
  if [ -n "$(find "$prefix/opt/dnsmasq" "$prefix/Cellar/dnsmasq" "$prefix/sbin/dnsmasq" \
      ! -user "$user" -print -quit 2>/dev/null)" ]; then
    echo "repairing root-owned dnsmasq files in $prefix (left by sudo brew services)"
    sudo chown -h "$user" "$prefix/opt/dnsmasq" "$prefix/sbin/dnsmasq" 2>/dev/null || true
    sudo chown -R "$user" "$prefix/Cellar/dnsmasq" 2>/dev/null || true
    sudo chmod -R u+rwX,go+rX "$prefix/Cellar/dnsmasq" 2>/dev/null || true
  fi
  if grep -q "^# >>> $MARK " "$shared" 2>/dev/null; then
    echo "removing the old gravitee-kind blocks from $shared"
    local body
    body="$(awk -v m="# >>> $MARK " -v e="# <<< $MARK " '
      index($0, m) == 1 { skip = 1; next }
      index($0, e) == 1 { skip = 0; next }
      !skip { print }' "$shared")"
    write "$shared" "$body"
    # The old daemon ran from Homebrew's system service; stop it without
    # running brew as root again.
    sudo launchctl bootout system/homebrew.mxcl.dnsmasq 2>/dev/null || true
    sudo rm -f /Library/LaunchDaemons/homebrew.mxcl.dnsmasq.plist
    sudo pkill -f -- "-C $shared" 2>/dev/null || true
  fi
}

# Render our dnsmasq.conf from the domains that have a resolver file pointing
# at our port: one config, however many domains are set.
mac_render_conf() {
  local d f domains=""
  for f in "${RESOLVER_DIR:-/etc/resolver}"/*; do
    [ -f "$f" ] && grep -qx "port $DNS_PORT" "$f" 2>/dev/null || continue
    domains="$domains ${f##*/}"
  done
  {
    echo "# Written by gravitee-kind scripts/dns.sh -- edits are overwritten."
    echo "# Answers only for the domains below; forwards nothing anywhere."
    echo "port=$DNS_PORT"
    echo "listen-address=127.0.0.1"
    echo "bind-interfaces"
    echo "no-resolv"
    echo "no-hosts"
    for d in $domains; do
      # local=: never forward, so AAAA gets an empty answer and clients use
      # 127.0.0.1 -- kind publishes the gateway on IPv4 only.
      echo "local=/$d/"
      echo "address=/$d/127.0.0.1"
    done
  } >"$(mac_conf)"
  echo "${domains# }"
}

mac_agent_reload() {
  local plist uid
  plist="$(mac_plist)"
  uid="$(id -u)"
  mkdir -p "$(dirname "$plist")"
  cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AGENT_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(mac_dnsmasq)</string>
    <string>--keep-in-foreground</string>
    <string>--conf-file=$(mac_conf)</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$(mac_dir)/dnsmasq.log</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$uid/$AGENT_LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$uid" "$plist"
}

mac_agent_remove() {
  launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
  rm -f "$(mac_plist)"
}

# `dig` is deliberately NOT used: it queries a nameserver directly and ignores
# /etc/resolver, so it fails while every application resolves fine.
mac_check() {
  local domain="$1" probe out v4 v6
  probe="probe.$domain"
  out="$(dscacheutil -q host -a name "$probe" 2>/dev/null || true)"
  v4="$(awk '/^ip_address:/ { print $2; exit }' <<<"$out")"
  v6="$(awk '/^ipv6_address:/ { print $2; exit }' <<<"$out")"
  if [ "$v4" = 127.0.0.1 ] && [ -z "$v6" ]; then
    echo "ok         $probe -> 127.0.0.1 (wildcard is live, IPv4 only)"
  elif [ "$v4" = 127.0.0.1 ]; then
    echo "ok         $probe -> 127.0.0.1, but also $v6 -- clients that prefer IPv6 may miss the gateway"
  else
    echo "FAIL       $probe -> ${v4:-nothing}"
    echo "           see $(mac_dir)/dnsmasq.log, then: make dns"
    return 1
  fi
}

mac_set() {
  local domain="$1" domains i
  if [ "$domain" = localhost ]; then
    echo "*.localhost already resolves to loopback on macOS -- no DNS set-up needed."
    return 0
  fi
  command -v brew >/dev/null || die "Homebrew is required (https://brew.sh)"
  need_sudo "/etc/resolver/$domain"
  mac_repair_legacy

  [ -x "$(mac_dnsmasq)" ] || { echo "installing dnsmasq"; brew install dnsmasq; }
  [ -x "$(mac_dnsmasq)" ] || die "dnsmasq is not executable at $(mac_dnsmasq)"

  # 644 explicitly: a restrictive umask under sudo makes these root-only.
  sudo mkdir -p "${RESOLVER_DIR:-/etc/resolver}"
  sudo chmod 755 "${RESOLVER_DIR:-/etc/resolver}"
  printf 'nameserver 127.0.0.1\nport %s\n' "$DNS_PORT" \
    | sudo tee "$(mac_resolver "$domain")" >/dev/null
  sudo chmod 644 "$(mac_resolver "$domain")"

  mkdir -p "$(mac_dir)"
  domains="$(mac_render_conf)"
  mac_agent_reload
  mac_flush

  echo "$domain and everything under it -> 127.0.0.1"
  echo "  dnsmasq   127.0.0.1:$DNS_PORT, as $(id -un), serving: $domains"
  echo "  conf      $(mac_conf)"
  echo "  resolver  $(mac_resolver "$domain")"
  # dnsmasq needs a moment after a (re)start.
  for i in 1 2 3 4 5; do mac_check "$domain" >/dev/null 2>&1 && break; sleep 1; done
  mac_check "$domain"
}

mac_unset() {
  local domain="$1" domains
  [ "$domain" = localhost ] && { echo "nothing configured for localhost on macOS."; return 0; }
  need_sudo "/etc/resolver/$domain"
  sudo rm -f "$(mac_resolver "$domain")"
  if [ -f "$(mac_conf)" ]; then
    domains="$(mac_render_conf)"
    if [ -n "$domains" ]; then mac_agent_reload; else mac_agent_remove; fi
  fi
  mac_flush
  echo "$domain no longer resolves to 127.0.0.1."
}

mac_status() {
  local domain="$1"
  echo "domain     $domain"
  if [ "$domain" = localhost ]; then
    echo "dnsmasq    not needed: macOS resolves *.localhost itself"
  else
    if launchctl print "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null | grep -q 'state = running'; then
      echo "dnsmasq    running as $(id -un) on 127.0.0.1:$DNS_PORT"
    else
      echo "dnsmasq    NOT running -- make dns"
    fi
    if grep -qx "address=/$domain/127.0.0.1" "$(mac_conf)" 2>/dev/null; then
      echo "conf       $(mac_conf)"
    else
      echo "conf       no entry for $domain -- make dns"
    fi
    if grep -qx "port $DNS_PORT" "$(mac_resolver "$domain")" 2>/dev/null; then
      echo "resolver   $(mac_resolver "$domain")"
    else
      echo "resolver   missing or from an older version -- make dns"
    fi
  fi
  gateway_check
  mac_check "$domain"
}

# ---------------------------------------------------------------- Linux ----

hosts_file() { echo "${HOSTS_FILE:-/etc/hosts}"; }

linux_names() {
  local domain="$1" h names=""
  # The bare `localhost` is already in every /etc/hosts.
  [ "$domain" = localhost ] || names="$domain"
  for h in "${HOSTS[@]}"; do names="$names $h.$domain"; done
  echo "${names# }"
}

linux_check() {
  local domain="$1" h ip rc=0
  for h in "${HOSTS[@]}"; do
    ip="$(getent ahostsv4 "$h.$domain" 2>/dev/null | awk 'NR == 1 { print $1 }')"
    if [ "$ip" = 127.0.0.1 ]; then
      echo "ok         $h.$domain -> 127.0.0.1"
    else
      echo "FAIL       $h.$domain -> ${ip:-nothing}"
      rc=1
    fi
  done
  return "$rc"
}

linux_set() {
  local domain="$1" file body
  file="$(hosts_file)"
  # systemd-resolved, for one, already answers *.localhost.
  if linux_check "$domain" >/dev/null 2>&1; then
    echo "every $domain hostname already resolves to 127.0.0.1 -- nothing to do."
    return 0
  fi
  [ -w "$file" ] || need_sudo "$file"
  body="$(strip_block "$file" "$domain")"
  write "$file" "$body
$(begin "$domain")
127.0.0.1 $(linux_names "$domain")
$(end "$domain")"
  echo "$(linux_names "$domain") -> 127.0.0.1 in $file"
  linux_check "$domain"
}

linux_unset() {
  local domain="$1" file
  file="$(hosts_file)"
  [ -w "$file" ] || need_sudo "$file"
  write "$file" "$(strip_block "$file" "$domain")"
  echo "removed the $domain block from $file"
}

linux_status() {
  local domain="$1" file
  file="$(hosts_file)"
  echo "domain     $domain"
  if grep -qxF "$(begin "$domain")" "$file" 2>/dev/null; then
    echo "hosts      block present in $file"
  else
    echo "hosts      no block in $file -- make dns"
  fi
  gateway_check
  linux_check "$domain"
}

# ----------------------------------------------------------------- main ----

main() {
  local cmd="${1:-}" domain="${2:-}" os
  case "$cmd" in
    set | unset | status | valid) ;;
    '' | help | -h | --help) usage; return 0 ;;
    *) usage >&2; die "unknown command '$cmd'" ;;
  esac
  [ -n "$domain" ] || { usage >&2; die "no domain given"; }
  valid_domain "$domain"
  [ "$cmd" = valid ] && return 0
  os="$(uname -s)"
  case "$os" in
    Darwin) "mac_$cmd" "$domain" ;;
    Linux) "linux_$cmd" "$domain" ;;
    *) die "unsupported OS '$os': point $domain and *.$domain at 127.0.0.1 by hand" ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
