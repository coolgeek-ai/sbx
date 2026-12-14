#!/usr/bin/env bash
# =============================================================================
#  sbx — sing-box server deployment / management script
#
#  Goal: generate share links that the latest v2rayN / v2rayNG (Xray-core)
#        can import and use directly.
#
#  Upstream changes handled (as of 2026-10):
#   1. Xray-core rejects VLESS/Trojan on public addresses without TLS/REALITY/VLESS-Encryption
#        -> only VLESS+REALITY / VLESS+WS+TLS / Trojan+TLS are generated, never plaintext VLESS
#   2. Xray-core removed allowInsecure (fully disabled from 2026-08-01)
#        -> self-signed certificates are always pinned (pinSHA256), never insecure=1;
#           with a domain, a real Let's Encrypt certificate is used
#   3. Complete share-link parameters (encryption/flow/security/sni/fp/pbk/sid/type are all explicit),
#      so clients never parse a REALITY node as "no security layer"
#   4. No GitHub API dependency (60 requests/hour when unauthenticated);
#      versions are read from the releases/latest redirect
#   5. Only config fields still supported by sing-box 1.14 (no legacy DNS / special outbounds / inline ACME)
#   6. `sing-box check` runs before a config is applied; failures roll back automatically
#
#  Protocols (all usable in both v2rayN and v2rayNG):
#     reality    VLESS + REALITY + Vision (tcp)       no domain needed, recommended
#     hysteria2  Hysteria2 (UDP/QUIC)                 no domain = self-signed + pinned fingerprint; domain = real certificate
#     ss2022     Shadowsocks 2022 (blake3-aes-128)    no domain needed (deprecated in Xray, fallback only)
#     trojan     Trojan + TLS                          domain required
#     vless-ws   VLESS + WebSocket + TLS               domain required (CDN-compatible)
#
#  Deliberately not included: TUIC / AnyTLS (unsupported by the Xray core in v2rayNG),
#                             XHTTP (no server-side support in sing-box)
#
#  Usage: bash sbx.sh install [-v CORE_VERSION] [--core-file FILE] [--no-node]
#                                     # install sing-box and create a REALITY node automatically
#                                     # --core-file: offline install from a sing-box tar.gz / binary you uploaded yourself
#         sbx                         # interactive menu
#         sbx add reality|hy2|ss|trojan|ws [-n NAME] [-p PORT] [--sni HOST] [-d DOMAIN]
#         sbx list | info [NAME] | del <NAME> | change <NAME> port|sni <VALUE>
#         sbx restart | status | log [-f] | doctor | update [CORE_VERSION] | self-update | bbr | uninstall
#
#  Environment (all optional):
#         SBX_IP=<public ip>            use this address in links instead of detecting it
#         SBX_YES=1                     answer yes to every confirmation (unattended use)
#         SBX_FORCE=1                   skip the guard against another script's sing-box installation
#         SBX_CORE_URL=<url>            sing-box download location; may contain @VER@ and @ARCH@
#         SBX_CORE_FILE=<file>          install sing-box from a local tar.gz / binary (same as --core-file)
#         SBX_RELEASE_BASE=<url>        where self-update looks for sbx.sh + SHA256SUMS (mirror of .../releases/latest/download)
#         SBX_SCRIPT_URL=<url>          where a piped install fetches the `sbx` command from
#         SBX_REALITY_SNI=<host>        fixed REALITY camouflage target (disables the automatic choice)
# =============================================================================
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:$PATH"

SBX_VER="1.1.0"
KNOWN_GOOD_CORE="1.14.4"                    # last sing-box version verified end-to-end by CI; used when the latest cannot be determined or does not work (CI keeps it equal to compat/known-good.json)
SBX_REPO="${SBX_REPO:-coolgeek-ai/sbx}"     # repository used by install / self-update (owner/repo)
SBX_SCRIPT_URL="${SBX_SCRIPT_URL:-}"         # optional override; by default a piped install fetches the sbx command from the release matching this version
SBX_RELEASE_BASE="${SBX_RELEASE_BASE:-https://github.com/${SBX_REPO}/releases/latest/download}"   # self-update source
ETC="${SBX_ETC:-/etc/sing-box}"
BIN="${SBX_BIN:-/usr/local/bin/sing-box}"
SELF="${SBX_SELF:-/usr/local/bin/sbx}"
UNIT="${SBX_UNIT:-/etc/systemd/system/sing-box.service}"
NODES="$ETC/nodes"
CERTS="$ETC/certs"
CONF="$ETC/config.json"
TEST="${SBX_TEST:-0}"                       # 1 = test mode: skip systemd / firewall / root checks
REALITY_SNI_DEFAULT="${SBX_REALITY_SNI:-www.microsoft.com}"
SELF_SNI_DEFAULT="${SBX_SELF_SNI:-www.bing.com}"

if [[ -t 1 ]]; then R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'; else R=; G=; Y=; C=; N=; fi
info() { echo -e "${G}[+]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*" >&2; }
die()  { echo -e "${R}[x]${N} $*" >&2; exit 1; }
trap 'echo -e "${R}[x]${N} script failed at line $LINENO: $BASH_COMMAND" >&2' ERR

usage() {
  if [[ -f $0 ]]; then sed -n '2,/^set -E/p' "$0" | sed '$d'
  else echo "sbx $SBX_VER — sing-box server manager. After installation run: sbx help"; fi
}
is_tty()    { [[ -t 0 && -z ${SBX_YES:-} ]]; }
need_root() { if [[ $TEST != 1 && $EUID -ne 0 ]]; then die "please run as root (sudo -i)"; fi; }
need_core() { [[ -x $BIN ]] || die "sing-box is not installed; run the install command from the README first"; }
svc()       { if [[ $TEST == 1 ]]; then return 0; fi; systemctl "$@"; }

# `set -e` is silently switched off for everything that runs inside `cmd || x`, `if cmd` or `! cmd`, so an action started
# that way keeps going after a failing command. isolated runs "$@" in a subshell where errexit really is active and stores
# the exit status in ISO_RC. It always returns 0: call it as a plain statement, then read $ISO_RC.
ISO_RC=0
isolated() {
  local was_e=0
  if [[ $- == *e* ]]; then was_e=1; fi
  set +e
  ( set -e; trap - ERR; "$@" )
  ISO_RC=$?
  if ((was_e)); then set -e; fi
  return 0
}

etc_is_safe() {                           # refuse to `rm -rf` anything that is not a dedicated sbx directory
  local p=${ETC%/}
  case $p in
    ""|/|/etc|/usr|/usr/local|/var|/root|/home|/tmp|/opt|/srv|/mnt|/bin|/sbin|/lib|/boot|"${HOME:-/nonexistent}") return 1 ;;
  esac
  [[ $p == /* && ${p#/} == */* ]]
}

ask() {                                   # ask "prompt" "default"
  local p=$1 d=${2:-} a=""
  if is_tty; then read -r -p "$p${d:+ [$d]}: " a </dev/tty || true; fi
  echo "${a:-$d}"
}
confirm() {                               # confirm "prompt" -> default N; SBX_YES=1 answers yes, no tty without SBX_YES answers no
  local a=""
  if [[ -n ${SBX_YES:-} ]]; then return 0; fi
  if is_tty; then read -r -p "$1 [y/N]: " a </dev/tty || true; fi
  [[ $a =~ ^[Yy]$ ]]
}

# ----------------------------------------------------------------------------
# System / dependencies
# ----------------------------------------------------------------------------
pkg_install() {
  local log rc=0
  log=$(mktemp /tmp/sbx-pkg.XXXXXX.log)
  if command -v apt-get >/dev/null; then
    # a broken third-party repo makes `apt-get update` fail while installing from the working ones still succeeds, so only warn;
    # wait for the dpkg lock (fresh VPS images often run unattended-upgrades at first boot)
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=3 update -y -qq >"$log" 2>&1 \
      || warn "apt-get update failed (continuing; check your apt sources)"
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=3 install -y -qq "$@" >>"$log" 2>&1 || rc=$?
  elif command -v dnf >/dev/null; then dnf install -y -q "$@" >"$log" 2>&1 || rc=$?
  elif command -v yum >/dev/null; then yum install -y -q "$@" >"$log" 2>&1 || rc=$?
  elif command -v apk >/dev/null; then apk add --no-cache "$@" >"$log" 2>&1 || rc=$?
  else rm -f "$log"; die "unsupported distribution, please install manually: $*"; fi
  if ((rc != 0)); then tail -n 15 "$log" >&2; rm -f "$log"; die "failed to install: $* (see the messages above)"; fi
  rm -f "$log"
}

ensure_deps() {
  local miss=() c pkg
  for c in curl jq openssl tar gzip ss; do command -v "$c" >/dev/null 2>&1 || miss+=("$c"); done
  if ((${#miss[@]} == 0)); then return 0; fi
  need_root
  info "Installing dependencies: ${miss[*]}"
  local pk=()
  for c in "${miss[@]}"; do
    case $c in
      ss) if command -v apt-get >/dev/null; then pkg=iproute2; else pkg=iproute; fi ;;
      *)  pkg=$c ;;
    esac
    pk+=("$pkg")
  done
  pkg_install "${pk[@]}"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   echo amd64 ;;
    aarch64|arm64)  echo arm64 ;;
    armv7l|armv7)   echo armv7 ;;
    i386|i686)      echo 386 ;;
    s390x)          echo s390x ;;
    *) die "unsupported CPU architecture: $(uname -m)" ;;
  esac
}

# ----------------------------------------------------------------------------
# Core install / update   (no GitHub API: avoids the 60 requests/hour limit)
# ----------------------------------------------------------------------------
latest_version() {
  local loc
  loc=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --retry 3 --max-time 20 \
        https://github.com/SagerNet/sing-box/releases/latest) || return 1
  loc=${loc##*/v}
  [[ $loc =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1     # stable releases only
  echo "$loc"
}

core_version() { "$BIN" version 2>/dev/null | awk 'NR==1{print $3}' || true; }

core_smoke() {                            # core_smoke BINARY: it must run on this host and accept a minimal config
  local b=$1 t rc=0
  t=$(mktemp)
  printf '%s' '{"log":{"level":"warn"},"inbounds":[],"outbounds":[{"type":"direct","tag":"direct"}]}' >"$t"
  "$b" version >/dev/null 2>&1 || rc=1
  if ((rc == 0)); then "$b" check -c "$t" >/dev/null 2>&1 || rc=1; fi
  rm -f "$t"
  return "$rc"
}

core_url() {                              # core_url VERSION ARCH   (SBX_CORE_URL may contain @VER@ / @ARCH@)
  local u=${SBX_CORE_URL:-https://github.com/SagerNet/sing-box/releases/download/v@VER@/sing-box-@VER@-linux-@ARCH@.tar.gz}
  u=${u//@VER@/$1}
  echo "${u//@ARCH@/$2}"
}

# fetch_core VERSION: download (or take SBX_CORE_FILE), check that the binary really runs here, then replace $BIN.
# Any failure warns, returns 1 and leaves the current binary untouched. (It is called from `if`, where errexit is off, so every step is checked explicitly.)
fetch_core() {
  local ver=$1 arch url tmp d
  tmp=$(mktemp -d)
  if [[ -n ${SBX_CORE_FILE:-} ]]; then
    if [[ ! -f $SBX_CORE_FILE ]]; then warn "core file not found: $SBX_CORE_FILE"; rm -rf "$tmp"; return 1; fi
    cp "$SBX_CORE_FILE" "$tmp/sb.tgz" || { rm -rf "$tmp"; return 1; }
    info "Using the local sing-box file: $SBX_CORE_FILE"
  else
    arch=$(detect_arch); url=$(core_url "$ver" "$arch")
    info "Downloading sing-box ${ver} (${arch})"
    if ! curl -fSL --retry 3 --max-time 300 -o "$tmp/sb.tgz" "$url"; then
      warn "download failed: $url"
      warn "if this server cannot reach GitHub: download the sing-box tar.gz elsewhere, upload it, then run: bash sbx.sh install --core-file /path/to/sing-box-VERSION-linux-ARCH.tar.gz"
      rm -rf "$tmp"; return 1
    fi
  fi
  if tar -tzf "$tmp/sb.tgz" >/dev/null 2>&1; then
    if ! tar -xzf "$tmp/sb.tgz" -C "$tmp"; then warn "cannot extract the sing-box archive"; rm -rf "$tmp"; return 1; fi
    d=$(find "$tmp" -maxdepth 2 -type f -name sing-box | head -n1)
  else
    cp "$tmp/sb.tgz" "$tmp/sing-box"; d="$tmp/sing-box"          # a bare binary
  fi
  if [[ -z $d ]]; then warn "sing-box binary not found in the archive"; rm -rf "$tmp"; return 1; fi
  chmod +x "$d"
  if ! LD_LIBRARY_PATH="$(dirname "$d")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" core_smoke "$d"; then
    warn "the sing-box binary (${ver}) does not run on this host (wrong CPU architecture or missing libraries?); the current binary was left untouched"
    rm -rf "$tmp"; return 1
  fi
  install -d "$(dirname "$BIN")" || { warn "cannot create $(dirname "$BIN")"; rm -rf "$tmp"; return 1; }
  if [[ -f $(dirname "$d")/libcronet.so ]]; then
    install -m 644 "$(dirname "$d")/libcronet.so" "$(dirname "$BIN")/libcronet.so" || { warn "cannot install libcronet.so"; rm -rf "$tmp"; return 1; }
  fi
  install -m 755 "$d" "$BIN.new" && mv -f "$BIN.new" "$BIN" || { warn "cannot install $BIN"; rm -f "$BIN.new"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  info "Installed: $("$BIN" version | head -n1)"
}

# install_core [VERSION]: an explicit VERSION is installed as asked. Without one the latest stable core is used, and the
# known-good version takes over when the latest cannot be determined (GitHub unreachable) or does not run on this host.
install_core() {
  need_root; ensure_deps
  local req=${1:-} ver
  req=${req#v}
  if [[ -n ${SBX_CORE_FILE:-} ]]; then fetch_core "${req:-local}" || die "failed to install sing-box from $SBX_CORE_FILE"; return 0; fi
  if [[ -n $req ]]; then fetch_core "$req" || die "failed to install sing-box $req"; return 0; fi
  if ! ver=$(latest_version); then
    warn "cannot determine the latest sing-box version (GitHub unreachable?); using the known-good version $KNOWN_GOOD_CORE"
    ver=$KNOWN_GOOD_CORE
  fi
  if fetch_core "$ver"; then return 0; fi
  if [[ $ver == "$KNOWN_GOOD_CORE" ]]; then die "failed to install sing-box"; fi
  warn "sing-box $ver could not be installed; falling back to the known-good version $KNOWN_GOOD_CORE"
  fetch_core "$KNOWN_GOOD_CORE" || die "failed to install sing-box"
}

write_unit() {
  [[ $TEST == 1 ]] && return 0
  cat >"$UNIT" <<EOF
# managed by sbx
[Unit]
Description=sing-box service
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BIN run -c $CONF
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable sing-box >/dev/null 2>&1
}

# ----------------------------------------------------------------------------
# Network helpers
# ----------------------------------------------------------------------------
get_ip4() {
  local u ip
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip=$(curl -4fsS --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]') || ip=""
    if [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then echo "$ip"; return 0; fi
  done
  return 1
}
get_ip6() {
  local u ip
  for u in https://api64.ipify.org https://ipv6.icanhazip.com; do
    ip=$(curl -6fsS --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]') || ip=""
    if [[ $ip == *:* ]]; then echo "$ip"; return 0; fi
  done
  return 1
}
detect_ip() { get_ip4 || get_ip6; }

# Resolve the public IP once per process. Call it from the main shell, not from inside $(...): variables set in a command
# substitution are lost, which would repeat the (slow) network probes for every node. Detection failures fall back to the
# last known address instead of producing a link with an empty host.
SBX_IP_RESOLVED=""
prime_ip() {
  local ip=""
  if [[ -n ${SBX_IP:-} || -n $SBX_IP_RESOLVED ]]; then return 0; fi
  if ip=$(detect_ip); then
    SBX_IP_RESOLVED=$ip
    if [[ -d $ETC ]]; then printf '%s\n' "$ip" >"$ETC/server_ip" 2>/dev/null || true; fi
  elif [[ -s $ETC/server_ip ]]; then
    SBX_IP_RESOLVED=$(head -n1 "$ETC/server_ip")
    warn "could not detect the public IP right now; using the last known one: $SBX_IP_RESOLVED (set SBX_IP=... to override)"
  else
    return 1
  fi
}
server_ip() {                              # prints the address, or fails; the caller decides how to report it
  local ip
  if [[ -n ${SBX_IP:-} ]]; then echo "$SBX_IP"; return 0; fi
  if [[ -n $SBX_IP_RESOLVED ]]; then echo "$SBX_IP_RESOLVED"; return 0; fi
  ip=$(detect_ip) || return 1
  echo "$ip"
}
fmt_host() { if [[ $1 == *:* && $1 != \[* ]]; then echo "[$1]"; else echo "$1"; fi; }
listen_addr() {
  if [[ -f /proc/net/if_inet6 && $(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1) == 0 ]]; then echo "::"; else echo "0.0.0.0"; fi
}
# The ss output is captured first: `ss | grep -q` under `set -o pipefail` can die of SIGPIPE and then misreport the result.
port_free() {                              # no TCP/UDP socket is bound to this port
  local out; out=$(ss -lntuH 2>/dev/null || true)
  awk -v port="$1" '{ n = split($5, a, ":"); if (a[n] == port) found = 1 } END { exit (found ? 1 : 0) }' <<<"$out"
}
port_listening() {                         # port_listening PORT tcp|udp
  local out; out=$(ss -lntuH 2>/dev/null || true)
  awk -v port="$1" -v proto="$2" '$1 == proto { n = split($5, a, ":"); if (a[n] == port) found = 1 } END { exit (found ? 0 : 1) }' <<<"$out"
}
rand_port() { local p; while :; do p=$(shuf -i 20000-60000 -n 1); if port_free "$p"; then echo "$p"; return; fi; done; }
valid_host() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && ${#1} -le 253 ]]; }
urlenc() { jq -rn --arg s "$1" '$s|@uri'; }
rand_str() { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c "${1:-20}"; }

open_port() {                              # open_port PORT tcp|udp|both
  [[ $TEST == 1 ]] && return 0
  local p=$1 proto=$2 pr cmd rules handled=0
  local list=(); if [[ $proto == both ]]; then list=(tcp udp); else list=("$proto"); fi
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    for pr in "${list[@]}"; do ufw allow "$p/$pr" >/dev/null; done; info "ufw: allowed $p/${list[*]}"; handled=1
  fi
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    for pr in "${list[@]}"; do firewall-cmd --permanent --add-port="$p/$pr" >/dev/null; done
    firewall-cmd --reload >/dev/null; info "firewalld: allowed $p/${list[*]}"; handled=1
  fi
  if ((handled == 0)); then
    # plain iptables: several cloud images (e.g. Oracle Cloud Ubuntu) ship INPUT rules that REJECT everything not explicitly allowed
    for cmd in iptables ip6tables; do
      command -v "$cmd" >/dev/null 2>&1 || continue
      rules=$("$cmd" -S INPUT 2>/dev/null || true)
      if grep -Eq -- '^-P INPUT (DROP|REJECT)|-j (REJECT|DROP)' <<<"$rules"; then
        for pr in "${list[@]}"; do
          "$cmd" -C INPUT -p "$pr" --dport "$p" -j ACCEPT 2>/dev/null \
            || "$cmd" -I INPUT 1 -p "$pr" --dport "$p" -j ACCEPT \
            || warn "$cmd: could not add an ACCEPT rule for $p/$pr"
        done
        info "$cmd: allowed $p/${list[*]} (a runtime rule; make it permanent with netfilter-persistent / iptables-save as your distro does)"
      fi
    done
  fi
}

# ----------------------------------------------------------------------------
# Certificates
# ----------------------------------------------------------------------------
self_dir() { echo "$CERTS/_self/$1"; }          # self-signed cert dir: kept apart from domain cert dirs ($CERTS/<domain>) so deleting a node never removes a domain certificate
proto_of() { case $1 in hysteria2) echo udp ;; ss2022) echo both ;; *) echo tcp ;; esac; }
cert_pin() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2; }   # AA:BB:...

make_selfsigned() {                        # make_selfsigned NODE_NAME CN   (a config file instead of `-addext`, which needs OpenSSL >= 1.1.1)
  local name=$1 cn=$2 d san cnf elog
  d=$(self_dir "$name"); mkdir -p "$d"
  if [[ $cn =~ ^[0-9.]+$ || $cn == *:* ]]; then san="IP:$cn"; else san="DNS:$cn"; fi
  cnf=$(mktemp); elog=$(mktemp)
  cat >"$cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $cn
[ext]
subjectAltName = $san
EOF
  if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -sha256 -days 3650 \
       -config "$cnf" -keyout "$d/key.pem" -out "$d/cert.pem" >"$elog" 2>&1; then
    tail -n 5 "$elog" >&2; rm -f "$cnf" "$elog"; return 1
  fi
  rm -f "$cnf" "$elog"
  chmod 600 "$d/key.pem"
}

check_dns() {
  local d=$1 resolved ip4 ip6 ok=0 r
  resolved=$(getent ahosts "$d" 2>/dev/null | awk '{print $1}' | sort -u || true)
  [[ -n $resolved ]] || { warn "domain $d does not resolve yet; point its A/AAAA record to this server first (with Cloudflare, turn the orange-cloud proxy off)"; confirm "Continue anyway?" || die "cancelled"; return 0; }
  ip4=$(get_ip4 || true); ip6=$(get_ip6 || true)
  for r in $resolved; do [[ $r == "$ip4" || $r == "$ip6" ]] && ok=1; done
  if ((ok == 0)); then
    warn "domain $d resolves to [$(echo $resolved | tr '\n' ' ')], which does not match this server IP (${ip4:-none}/${ip6:-none})"
    confirm "Request the certificate anyway?" || die "cancelled"
  fi
}

issue_cert() {                             # issue_cert DOMAIN -> the certificate is stored in $CERTS/DOMAIN/
  local d=$1 dir="$CERTS/$1" acme="$HOME/.acme.sh/acme.sh"
  if [[ -s $dir/fullchain.pem && -s $dir/key.pem ]]; then info "Reusing existing certificate: $d"; return 0; fi
  need_root; check_dns "$d"
  command -v socat >/dev/null || pkg_install socat
  command -v crontab >/dev/null || { if command -v apt-get >/dev/null; then pkg_install cron; else pkg_install cronie; fi; }
  port_free 80 || die "port 80 is in use; the standalone ACME challenge needs it (free port 80 first)"
  open_port 80 tcp
  if [[ ! -x $acme ]]; then info "Installing acme.sh"; curl -fsSL https://get.acme.sh | sh >/dev/null 2>&1 || die "acme.sh installation failed"; fi
  "$acme" --set-default-ca --server letsencrypt >/dev/null 2>&1
  mkdir -p "$dir"
  info "Requesting a Let's Encrypt certificate for $d ..."
  local alog rc=0; alog=$(mktemp /tmp/sbx-acme.XXXXXX.log)
  "$acme" --issue -d "$d" --standalone --keylength ec-256 >"$alog" 2>&1 || rc=$?
  # acme.sh exits with 2 when the certificate is still valid and issuing was skipped (e.g. after uninstall + reinstall): not an error, it only has to be installed again
  if ((rc != 0 && rc != 2)); then tail -n 15 "$alog" >&2; die "certificate request failed (log: $alog)"; fi
  rm -f "$alog"
  "$acme" --install-cert -d "$d" --ecc --key-file "$dir/key.pem" --fullchain-file "$dir/fullchain.pem" \
          --reloadcmd "systemctl restart sing-box" >/dev/null 2>&1 || die "certificate installation failed"
  chmod 600 "$dir/key.pem"
  info "Certificate issued; automatic renewal configured"
}

# ----------------------------------------------------------------------------
# Node storage (one JSON file per node; config.json is generated from them)
# ----------------------------------------------------------------------------
j() { jq -r --arg k "$2" '.[$k] // empty' "$1"; }          # j FILE KEY

node_save() {                              # node_save NAME TYPE PORT k=v ...
  local name=$1 type=$2 port=$3; shift 3
  local args=(--arg name "$name" --arg type "$type" --arg port "$port") filter='{name:$name,type:$type,port:($port|tonumber)}' kv k v
  for kv in "$@"; do
    k=${kv%%=*}; v=${kv#*=}
    args+=(--arg "k_$k" "$v"); filter+=" + {\"$k\": \$k_$k}"
  done
  mkdir -p "$NODES"; chmod 700 "$ETC" "$NODES" 2>/dev/null || true
  jq -n "${args[@]}" "$filter" >"$NODES/$name.json.tmp" || { rm -f "$NODES/$name.json.tmp"; die "cannot write node $name"; }
  chmod 600 "$NODES/$name.json.tmp"; mv -f "$NODES/$name.json.tmp" "$NODES/$name.json"
}

jq_inplace() {                             # jq_inplace FILE jq-args...   (atomic: a failing filter never truncates the file)
  local f=$1 t; shift; t="$f.tmp"
  if jq "$@" "$f" >"$t"; then mv -f "$t" "$f"; else rm -f "$t"; return 1; fi
}

node_files() { compgen -G "$NODES/*.json" >/dev/null && ls -1 "$NODES"/*.json || true; }

inbound_json() {                           # build a sing-box inbound from a node JSON
  jq -c --arg l "$(listen_addr)" '
    def base: {tag:("in-"+.name), listen:$l, listen_port:.port};
    if .type=="reality" then
      base + {type:"vless", users:[{name:.name, uuid:.uuid, flow:"xtls-rprx-vision"}],
              tls:{enabled:true, server_name:.sni,
                   reality:{enabled:true, handshake:{server:.sni, server_port:443},
                            private_key:.priv, short_id:[.sid]}}}
    elif .type=="hysteria2" then
      base + {type:"hysteria2", users:[{name:.name, password:.pass}],
              ignore_client_bandwidth:true,
              tls:{enabled:true, alpn:["h3"], certificate_path:.cert, key_path:.key},
              masquerade:"https://www.bing.com"}
    elif .type=="ss2022" then
      base + {type:"shadowsocks", method:.method, password:.pass}
    elif .type=="trojan" then
      base + {type:"trojan", users:[{name:.name, password:.pass}],
              tls:{enabled:true, server_name:.domain, alpn:["h2","http/1.1"],
                   certificate_path:.cert, key_path:.key}}
    elif .type=="vless-ws" then
      base + {type:"vless", users:[{name:.name, uuid:.uuid}],
              tls:{enabled:true, server_name:.domain, alpn:["http/1.1"],
                   certificate_path:.cert, key_path:.key},
              transport:{type:"ws", path:.path}}
    else error("unknown type " + .type) end' "$1"
}

build_config() {
  local f inb=()
  while IFS= read -r f; do [[ -n $f ]] && inb+=("$(inbound_json "$f")"); done < <(node_files)
  local arr="[]"
  if ((${#inb[@]} > 0)); then arr=$(printf '%s\n' "${inb[@]}" | jq -s '.'); fi
  jq -n --argjson inb "$arr" '{
    log:{level:"warn", timestamp:true},
    inbounds:$inb,
    outbounds:[{type:"direct", tag:"direct"}]
  }'
}

# Restart and only report success once the service is active AND every node port is really listening (a crash-looping
# service can look "active" for a moment; a port that failed to bind never listens).
svc_restart() {
  [[ $TEST == 1 ]] && return 0
  local i f p t pending="" maxwait=${SBX_LISTEN_WAIT:-10}
  if ! systemctl restart sing-box; then journalctl -u sing-box -n 20 --no-pager >&2 || true; return 1; fi
  for ((i = 0; i < maxwait; i++)); do
    sleep 1
    pending=""
    if ! systemctl is-active --quiet sing-box; then pending=" (service not active)"; continue; fi
    while IFS= read -r f; do
      [[ -n $f ]] || continue
      p=$(j "$f" port); t=$(proto_of "$(j "$f" type)")
      if [[ $t != udp ]]; then t=tcp; fi
      port_listening "$p" "$t" || pending="$pending $p/$t"
    done < <(node_files)
    if [[ -z $pending ]]; then return 0; fi
  done
  journalctl -u sing-box -n 20 --no-pager >&2 || true
  warn "sing-box is not serving all nodes:$pending"
  return 1
}

apply_config() {
  mkdir -p "$ETC"
  local tmp="$CONF.new"
  if ! build_config >"$tmp"; then rm -f "$tmp"; return 1; fi
  if ! "$BIN" check -c "$tmp"; then rm -f "$tmp"; return 1; fi
  if [[ -f $CONF ]]; then cp -p "$CONF" "$CONF.prev" 2>/dev/null || true; fi      # the previous config stays available
  mv -f "$tmp" "$CONF"; chmod 600 "$CONF"
  if [[ -z $(node_files) ]]; then svc stop || true; return 0; fi
  svc_restart
}

# ----------------------------------------------------------------------------
# Share links
# ----------------------------------------------------------------------------
node_host() {                              # prefer the domain, otherwise the server IP; fails (instead of printing an empty host) when the IP is unknown
  local f=$1 h ip
  h=$(j "$f" domain)
  if [[ -z $h ]]; then ip=$(server_ip) || return 1; h=$(fmt_host "$ip"); fi
  echo "$h"
}

node_link() {
  local f=$1 type name port host tag
  type=$(j "$f" type); name=$(j "$f" name); port=$(j "$f" port); host=$(node_host "$f") || return 1; tag=$(urlenc "$name")
  case $type in
    reality)
      echo "vless://$(j "$f" uuid)@${host}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(j "$f" sni)&fp=chrome&pbk=$(j "$f" pub)&sid=$(j "$f" sid)&type=tcp&headerType=none#${tag}" ;;
    hysteria2)
      local pin; pin=$(j "$f" pin)
      echo "hysteria2://$(j "$f" pass)@${host}:${port}?sni=$(j "$f" sni)&alpn=h3${pin:+&pinSHA256=$pin}#${tag}" ;;
    ss2022)
      local ui; ui=$(printf '%s' "$(j "$f" method):$(j "$f" pass)" | base64 -w0 | tr -d '=')
      echo "ss://${ui}@${host}:${port}#${tag}" ;;
    trojan)
      echo "trojan://$(j "$f" pass)@${host}:${port}?security=tls&sni=$(j "$f" domain)&fp=chrome&type=tcp#${tag}" ;;
    vless-ws)
      local d p; d=$(j "$f" domain); p=$(urlenc "$(j "$f" path)")
      echo "vless://$(j "$f" uuid)@${host}:${port}?encryption=none&security=tls&sni=${d}&fp=chrome&type=ws&host=${d}&path=${p}#${tag}" ;;
    *) die "unknown type: $type" ;;
  esac
}

show_node() {
  local f=$1 link
  if [[ -z $(j "$f" domain) ]]; then prime_ip || true; fi
  link=$(node_link "$f") || die "cannot build the share link: the server's public IP is unknown. Set SBX_IP=<ip> and run: sbx info $(j "$f" name)"
  echo
  echo -e "${C}━━ $(j "$f" name)  [$(j "$f" type)]  port $(j "$f" port) ━━${N}"
  echo -e "${G}${link}${N}"
  if command -v qrencode >/dev/null 2>&1; then qrencode -t ANSIUTF8 "$link" || true; fi
  case $(j "$f" type) in
    hysteria2) if [[ -n $(j "$f" pin) ]]; then echo "  (self-signed certificate; the link carries its pinSHA256 fingerprint. After importing, do not enable the skip-certificate-verification option)"; fi ;;
    vless-ws)  case $(j "$f" port) in 443|8443|2053|2083|2087|2096) ;; *) echo "  (note: port $(j "$f" port) is not one of the HTTPS ports Cloudflare can proxy, so it cannot sit behind the CDN; for CDN use 443/8443/2053/2083/2087/2096)" ;; esac ;;
    ss2022)    echo "  (SS-2022 needs client and server clocks within 30 seconds of each other; Xray-core marks Shadowsocks as deprecated and may remove it, so prefer reality / hysteria2)" ;;
  esac
}

# ----------------------------------------------------------------------------
# Add a node
# ----------------------------------------------------------------------------
norm_type() {
  case ${1,,} in
    reality|vless-reality|vless) echo reality ;;
    hy2|hysteria2|hysteria)      echo hysteria2 ;;
    ss|ss2022|shadowsocks)       echo ss2022 ;;
    trojan)                      echo trojan ;;
    ws|vless-ws|vless-ws-tls)    echo vless-ws ;;
    *) echo "" ;;
  esac
}

pick_type() {
  cat >&2 <<EOF
  1) VLESS + REALITY + Vision   (no domain needed, recommended)
  2) Hysteria2                  (UDP, loss-tolerant; works without a domain)
  3) Shadowsocks 2022           (no domain needed; deprecated in Xray, not recommended)
  4) Trojan + TLS               (domain required)
  5) VLESS + WS + TLS           (domain required; behind a CDN use port 443/8443/2053/2083/2087/2096)
EOF
  case $(ask "Choose a protocol" 1) in 1) echo reality;; 2) echo hysteria2;; 3) echo ss2022;; 4) echo trojan;; 5) echo vless-ws;; *) die "invalid choice";; esac
}

probe_tls13_h2() {                         # probe_tls13_h2 HOST -> HOST:443 speaks TLS 1.3 + h2 (as seen from this server)
  local out
  out=$(echo | timeout 8 openssl s_client -connect "$1:443" -servername "$1" -tls1_3 -alpn h2 2>/dev/null || true)
  grep -q "TLSv1.3" <<<"$out" && grep -q "ALPN protocol: h2" <<<"$out"
}

check_reality_sni() {
  local s=$1
  if probe_tls13_h2 "$s"; then
    info "REALITY target $s supports TLS1.3 + h2 ✔"
  else
    warn "cannot confirm that $s supports TLS1.3 + h2 (it may be a local network problem). REALITY requires the target site to support TLS1.3 and h2."
    if is_tty && ! confirm "Use $s anyway?"; then die "cancelled"; fi
  fi
}

# The default target may be unreachable from some data centers (the node would then silently fail), so pick the first
# candidate that works from THIS server. A target fixed with SBX_REALITY_SNI is never replaced.
auto_reality_sni() {
  local s cands=()
  if [[ -n ${SBX_REALITY_SNI:-} ]]; then cands=("$SBX_REALITY_SNI"); else cands=(www.microsoft.com www.apple.com addons.mozilla.org www.cloudflare.com); fi
  for s in "${cands[@]}"; do
    if probe_tls13_h2 "$s"; then echo "$s"; return 0; fi
  done
  echo "$REALITY_SNI_DEFAULT"
}

cmd_add() {
  need_root; need_core; ensure_deps
  local type="" name="" port="" sni="" domain=""
  if (($# > 0)) && [[ $1 != -* ]]; then type=$(norm_type "$1"); [[ -n $type ]] || die "unknown protocol: $1"; shift; fi
  while (($#)); do
    case $1 in
      -n|--name)   name=${2:?missing value}; shift 2 ;;
      -p|--port)   port=${2:?missing value}; shift 2 ;;
      --sni)       sni=${2:?missing value}; shift 2 ;;
      -d|--domain) domain=${2:?missing value}; shift 2 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  [[ -n $type ]] || type=$(pick_type)

  if [[ -n $sni ]]; then valid_host "$sni" || die "invalid SNI: $sni"; fi
  if [[ -n $domain ]]; then valid_host "$domain" || die "invalid domain: $domain"; fi

  # Port
  local def_port
  case $type in reality|trojan|vless-ws) if port_free 443; then def_port=443; else def_port=$(rand_port); fi ;; *) def_port=$(rand_port) ;; esac
  [[ -n $port ]] || port=$(ask "Listen port" "$def_port")
  [[ $port =~ ^[0-9]+$ ]] && ((port >= 1 && port <= 65535)) || die "invalid port: $port"
  port_free "$port" || die "port $port is already in use"
  local existing=(); mapfile -t existing < <(node_files)
  if ((${#existing[@]} > 0)) && jq -e --argjson p "$port" 'select(.port==$p)' "${existing[@]}" >/dev/null 2>&1; then die "port $port is already used by another node"; fi

  # Name
  [[ -n $name ]] || name="${type}-${port}"
  [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "name must start with a letter or digit and may only contain letters, digits, . _ -"
  [[ ! -e $NODES/$name.json ]] || die "node $name already exists"

  local proto=tcp
  case $type in
    reality)
      [[ -n $sni ]] || sni=$(ask "REALITY target domain (must support TLS1.3+h2)" "$(auto_reality_sni)")
      valid_host "$sni" || die "invalid SNI: $sni"
      check_reality_sni "$sni"
      local kp priv pub uuid sid
      kp=$("$BIN" generate reality-keypair) || die "failed to generate REALITY keys (does this sing-box run correctly? try: $BIN version)"
      priv=$(awk '/PrivateKey/{print $2}' <<<"$kp"); pub=$(awk '/PublicKey/{print $2}' <<<"$kp")
      [[ -n $priv && -n $pub ]] || die "failed to generate REALITY keys"
      uuid=$("$BIN" generate uuid) || die "failed to generate a UUID"; sid=$(openssl rand -hex 8) || die "failed to generate a short id"
      node_save "$name" reality "$port" uuid="$uuid" priv="$priv" pub="$pub" sid="$sid" sni="$sni"
      ;;
    hysteria2)
      proto=udp
      local cert key pin="" cn
      if [[ -z $domain ]] && is_tty; then domain=$(ask "Domain (empty = self-signed certificate with pinned fingerprint)" ""); fi
      if [[ -n $domain ]]; then
        valid_host "$domain" || die "invalid domain: $domain"
        issue_cert "$domain"; cert="$CERTS/$domain/fullchain.pem"; key="$CERTS/$domain/key.pem"; cn=$domain
      else
        cn=${sni:-$SELF_SNI_DEFAULT}; make_selfsigned "$name" "$cn" || die "failed to generate the self-signed certificate"
        cert="$(self_dir "$name")/cert.pem"; key="$(self_dir "$name")/key.pem"; pin=$(cert_pin "$cert") || die "failed to compute the certificate fingerprint"
      fi
      node_save "$name" hysteria2 "$port" pass="$(rand_str 24)" cert="$cert" key="$key" sni="$cn" domain="$domain" pin="$pin"
      ;;
    ss2022)
      proto=both
      local sspw; sspw=$(openssl rand -base64 16) || die "failed to generate a password"
      node_save "$name" ss2022 "$port" method="2022-blake3-aes-128-gcm" pass="$sspw"
      ;;
    trojan|vless-ws)
      [[ -n $domain ]] || domain=$(ask "Domain (required; must already resolve to this server)" "")
      [[ -n $domain ]] || die "$type requires a domain"
      valid_host "$domain" || die "invalid domain: $domain"
      issue_cert "$domain"
      if [[ $type == trojan ]]; then
        node_save "$name" trojan "$port" pass="$(rand_str 24)" domain="$domain" cert="$CERTS/$domain/fullchain.pem" key="$CERTS/$domain/key.pem"
      else
        node_save "$name" vless-ws "$port" uuid="$("$BIN" generate uuid)" domain="$domain" path="/$(rand_str 10)" cert="$CERTS/$domain/fullchain.pem" key="$CERTS/$domain/key.pem"
      fi
      ;;
  esac

  if ! apply_config; then
    warn "config validation / startup failed; rolled back"
    rm -f "$NODES/$name.json"; rm -rf "$(self_dir "$name")"
    apply_config >/dev/null 2>&1 || true
    die "failed to create node $name"
  fi
  open_port "$port" "$proto"
  info "Node $name created"
  show_node "$NODES/$name.json"
  echo
  warn "On a cloud provider, also allow $port/${proto/both/tcp+udp} in the security group / cloud firewall"
}

# ----------------------------------------------------------------------------
# Other commands
# ----------------------------------------------------------------------------
cmd_list() {
  local f any=0
  printf "%-28s %-11s %s\n" NAME PROTO PORT
  while IFS= read -r f; do
    [[ -n $f ]] || continue; any=1
    printf "%-28s %-11s %s\n" "$(j "$f" name)" "$(j "$f" type)" "$(j "$f" port)"
  done < <(node_files)
  if ((any == 0)); then echo "(no nodes yet; create one with: sbx add)"; fi
}

cmd_info() {
  local f
  if (($# > 0)) && [[ -n $1 ]]; then
    f="$NODES/$1.json"; [[ -f $f ]] || die "node not found: $1"; show_node "$f"
  else
    while IFS= read -r f; do [[ -n $f ]] && show_node "$f"; done < <(node_files)
  fi
}

cmd_del() {
  need_root; need_core
  local name=${1:-}; [[ -n $name ]] || die "usage: sbx del <name>"
  [[ -f $NODES/$name.json ]] || die "node not found: $name"
  confirm "Delete node $name?" || die "cancelled"
  rm -f "$NODES/$name.json"; rm -rf "$(self_dir "$name")"
  apply_config || die "failed to regenerate the config"
  info "Deleted $name"
}

cmd_change() {
  need_root; need_core
  local name=${1:-} what=${2:-} val=${3:-} f
  [[ -n $name && -n $what && -n $val ]] || die "usage: sbx change <name> port|sni <value>"
  f="$NODES/$name.json"; [[ -f $f ]] || die "node not found: $name"
  local bak; bak=$(cat "$f")
  case $what in
    port)
      [[ $val =~ ^[0-9]+$ ]] && ((val >= 1 && val <= 65535)) || die "invalid port"
      port_free "$val" || die "port $val is already in use"
      jq_inplace "$f" --argjson v "$val" '.port=$v' || die "cannot update the node file" ;;
    sni)
      [[ $(j "$f" type) == reality ]] || die "only reality nodes support changing the SNI"
      valid_host "$val" || die "invalid SNI: $val"
      check_reality_sni "$val"
      jq_inplace "$f" --arg v "$val" '.sni=$v' || die "cannot update the node file" ;;
    *) die "unsupported setting: $what" ;;
  esac
  if ! apply_config; then printf '%s' "$bak" >"$f.tmp" && mv -f "$f.tmp" "$f"; apply_config >/dev/null 2>&1 || true; die "change failed; rolled back"; fi
  if [[ $what == port ]]; then
    open_port "$val" "$(proto_of "$(j "$f" type)")"
    warn "Also allow the new port $val/$(proto_of "$(j "$f" type)" | sed 's/both/tcp+udp/') in your cloud provider's security group / firewall (the old port rule can be removed)"
  fi
  info "Updated"; show_node "$f"
}

cmd_status() { svc status sing-box --no-pager -l | head -n 20 || true; }
cmd_log()    { if [[ ${1:-} == -f ]]; then journalctl -u sing-box -f; else journalctl -u sing-box -n 100 --no-pager; fi; }
cmd_restart(){ need_root; apply_config || die "restart failed (see the messages above; the previous configuration is in $CONF.prev)"; info "Restarted"; }

cmd_bbr() {
  need_root
  modprobe tcp_bbr 2>/dev/null || true
  if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then die "this kernel does not support BBR"; fi
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' >/etc/sysctl.d/99-sbx-bbr.conf
  sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-sbx-bbr.conf >/dev/null
  info "BBR enabled: $(sysctl -n net.ipv4.tcp_congestion_control)"
}

cmd_doctor() {
  need_core; need_root
  local f ok=1 t p
  echo "sbx $SBX_VER | $("$BIN" version | head -n1)"
  if [[ $(core_version) != "$KNOWN_GOOD_CORE" ]]; then info "core differs from the version verified by CI ($KNOWN_GOOD_CORE); if something breaks, try: sbx update $KNOWN_GOOD_CORE"; fi
  if "$BIN" check -c "$CONF" >/dev/null 2>&1; then info "config syntax: OK"; else warn "config syntax: FAILED"; ok=0; fi
  if [[ $TEST != 1 ]]; then
    if systemctl is-active --quiet sing-box; then info "service: running"; else warn "service: not running (journalctl -u sing-box -n 50)"; ok=0; fi
    if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo yes) != yes ]]; then warn "system clock is not synchronized (SS-2022 / QUIC are time-sensitive); run: timedatectl set-ntp true"; fi
  fi
  while IFS= read -r f; do
    [[ -n $f ]] || continue
    p=$(j "$f" port); t=$(proto_of "$(j "$f" type)")
    if [[ $t != udp ]]; then t=tcp; fi
    if port_listening "$p" "$t"; then info "$(j "$f" name): port $p/$t is listening"; else warn "$(j "$f" name): port $p/$t is not listening"; ok=0; fi
    case $(j "$f" type) in
      hysteria2|trojan|vless-ws)
        local c; c=$(j "$f" cert)
        if [[ -f $c ]] && ! openssl x509 -in "$c" -noout -checkend 604800 >/dev/null 2>&1; then warn "$(j "$f" name): certificate expires within 7 days or has already expired"; ok=0; fi ;;
      reality)
        if ! probe_tls13_h2 "$(j "$f" sni)"; then warn "$(j "$f" name): REALITY target $(j "$f" sni) is not reachable with TLS1.3 + h2 from this server; try: sbx change $(j "$f" name) sni <another-domain>"; ok=0; fi ;;
    esac
  done < <(node_files)
  echo "Client note: use the latest v2rayN / v2rayNG; if a node still cannot connect, try switching that node's core type to sing-box in v2rayN."
  if ((ok == 1)); then info "All checks passed"; fi
}

cmd_update() {
  need_root; ensure_deps
  local cur new; cur=$(core_version); cur=${cur:-none}
  new=${1:-$(latest_version || true)}; new=${new#v}
  [[ -n $new ]] || die "cannot determine the latest version"
  if [[ $cur == "$new" ]]; then info "Already up to date ($cur)"; return 0; fi
  cp -f "$BIN" "$BIN.bak" 2>/dev/null || true
  install_core "$new"
  if ! apply_config; then warn "new version failed to start; rolling back to $cur"; mv -f "$BIN.bak" "$BIN"; apply_config || true; die "update failed"; fi
  rm -f "$BIN.bak"; info "Updated: $cur -> $new"
}

sha_check() {                             # sha_check FILE SUMS_URL -> 0 match, 1 mismatch, 2 checksum file unavailable
  local f=$1 url=$2 s want got
  s=$(mktemp)
  if ! curl -fsSL --retry 2 --max-time 30 -o "$s" "$url"; then rm -f "$s"; return 2; fi
  want=$(awk '$2=="sbx.sh"||$2=="*sbx.sh"{print $1}' "$s"); got=$(sha256sum "$f" | awk '{print $1}')
  rm -f "$s"
  [[ -n $want && $want == "$got" ]]
}

cmd_self_update() {
  need_root; ensure_deps
  local base="$SBX_RELEASE_BASE" tmp rc=0 newver
  tmp=$(mktemp -d)
  curl -fsSL --retry 3 -o "$tmp/sbx.sh" "$base/sbx.sh" || { rm -rf "$tmp"; die "failed to download $base/sbx.sh (has a release been published yet?)"; }
  sha_check "$tmp/sbx.sh" "$base/SHA256SUMS" || rc=$?
  if ((rc == 2)); then rm -rf "$tmp"; die "failed to download SHA256SUMS"; fi
  if ((rc != 0)); then rm -rf "$tmp"; die "SHA256 verification failed; aborting"; fi
  bash -n "$tmp/sbx.sh" || { rm -rf "$tmp"; die "syntax check of the new script failed; aborting"; }
  newver=$(bash "$tmp/sbx.sh" version 2>/dev/null) || newver=""
  [[ $newver == "sbx "* ]] || { rm -rf "$tmp"; die "the downloaded script does not behave like sbx (version check failed); aborting"; }
  install -m 755 "$tmp/sbx.sh" "$SELF"; rm -rf "$tmp"
  info "Script updated: $newver"
}

# First run over a sing-box setup that sbx does not manage: keep a copy of what is about to be replaced.
backup_foreign() {
  local ts; ts=$(date +%Y%m%d-%H%M%S)
  if [[ -d $NODES ]]; then return 0; fi
  if [[ -d $ETC ]] && [[ -n $(ls -A "$ETC" 2>/dev/null) ]]; then
    cp -a "$ETC" "$ETC.bak-$ts" && info "Existing $ETC backed up to $ETC.bak-$ts"
  fi
  if [[ -f $UNIT ]] && ! grep -q 'managed by sbx' "$UNIT"; then
    cp -a "$UNIT" "$UNIT.bak-$ts" && info "Existing service file backed up to $UNIT.bak-$ts"
  fi
  if [[ -f $BIN ]]; then
    cp -a "$BIN" "$BIN.bak-$ts" && info "Existing $BIN backed up to $BIN.bak-$ts"
  fi
}

# Make this script available as the `sbx` command. A piped install (bash <(curl ...)) has no file to copy, so a copy is
# fetched: from the release that matches the running version first (never blindly from `main`), checked against SHA256SUMS.
install_self() {
  local stmp u="" ok=0 rc got base="https://github.com/${SBX_REPO}" urls=()
  if [[ -f $0 ]]; then
    if [[ $(readlink -f "$0") != "$(readlink -f "$SELF" 2>/dev/null || echo x)" ]]; then
      install -m 755 "$0" "$SELF"; info "Management command installed: sbx"
    fi
    return 0
  fi
  if [[ -n $SBX_SCRIPT_URL ]]; then urls=("$SBX_SCRIPT_URL")
  else urls=("$base/releases/download/v${SBX_VER}/sbx.sh" "$base/releases/latest/download/sbx.sh" "$base/raw/main/sbx.sh"); fi
  stmp=$(mktemp)
  for u in "${urls[@]}"; do
    curl -fsSL --retry 2 --max-time 60 -o "$stmp" "$u" || continue
    bash -n "$stmp" || continue
    got=$(bash "$stmp" version 2>/dev/null) || got=""
    [[ $got == "sbx "* ]] || continue
    if [[ $u == */releases/* ]]; then
      rc=0; sha_check "$stmp" "${u%/*}/SHA256SUMS" || rc=$?
      if ((rc == 1)); then warn "checksum mismatch for $u; skipping it"; continue; fi
      if ((rc == 2)); then warn "no SHA256SUMS next to $u; installing it unverified"; fi
    fi
    ok=1; break
  done
  if ((ok)); then
    install -m 755 "$stmp" "$SELF"; info "Management command installed: $got"
    if [[ $got != "sbx $SBX_VER" ]]; then warn "the installed sbx ($got) differs from the script that ran this installation (sbx $SBX_VER); run 'sbx self-update' later if this is not what you want"; fi
    if [[ $u == */raw/main/* ]]; then warn "installed from the main branch because no release was found"; fi
  else
    warn "could not install the sbx command (tried: ${urls[*]})"
  fi
  rm -f "$stmp"
}

cmd_install() {
  need_root; ensure_deps
  local ver="" auto=1
  while (($#)); do
    case $1 in
      -v|--version) ver=${2:?missing version}; shift 2 ;;
      --core-file)  SBX_CORE_FILE=${2:?missing file}; shift 2 ;;
      --no-node)    auto=0; shift ;;
      *) die "unknown option: $1" ;;
    esac
  done
  if [[ $TEST != 1 && ( ! -d /run/systemd/system ) ]]; then die "systemd is required and must be running (OpenRC / Alpine / most containers are not supported)"; fi
  if [[ ! -d $NODES && ( -d $ETC/sh || -x $ETC/bin/sing-box || -d $ETC/conf ) && -z ${SBX_FORCE:-} ]]; then
    die "an existing sing-box installation from another script was found under $ETC and would conflict with sbx. Uninstall it first, or set SBX_FORCE=1 if you are sure it is safe"
  fi
  backup_foreign
  install_core "$ver"
  mkdir -p "$ETC" "$NODES" "$CERTS"; chmod 700 "$ETC"
  install_self
  write_unit
  if [[ -z $(node_files) && $auto == 1 ]]; then
    info "Creating a default node: VLESS+REALITY"
    isolated cmd_add reality
    if ((ISO_RC != 0)); then
      # the freshly installed latest core may not accept our configuration: retry once with the version CI verified
      if [[ -z $ver && -z ${SBX_CORE_FILE:-} && $(core_version) != "$KNOWN_GOOD_CORE" ]]; then
        warn "creating the default node failed with sing-box $(core_version); retrying with the known-good core $KNOWN_GOOD_CORE"
        install_core "$KNOWN_GOOD_CORE"
        cmd_add reality
      else
        exit "$ISO_RC"
      fi
    fi
  else
    apply_config || true
  fi
  echo; info "Done. Run sbx to open the management menu."
}

cmd_uninstall() {
  need_root
  etc_is_safe || die "refusing to remove '$ETC' (not a dedicated sbx directory); check SBX_ETC"
  confirm "This stops and removes sing-box and all node configurations. Continue?" || die "cancelled"
  svc stop || true; svc disable || true
  rm -f "$UNIT" "$BIN" "$(dirname "$BIN")/libcronet.so" /etc/sysctl.d/99-sbx-bbr.conf
  rm -rf "$ETC"
  svc daemon-reload || true
  rm -f "$SELF"
  info "Uninstalled (acme.sh and the certificates it issued were kept in ~/.acme.sh)"
}

menu() {
  while :; do
    cat <<EOF

${C}sbx $SBX_VER — sing-box manager${N}
  1) Add node         2) List nodes       3) Show link / QR
  4) Delete node      5) Change port/SNI  6) Restart service
  7) Status           8) View log         9) Self-check (doctor)
 10) Update core     11) Enable BBR      12) Uninstall
  0) Exit
EOF
    local c; c=$(ask "Select" 0)
    case $c in
      1) isolated cmd_add ;;
      2) cmd_list ;;
      3) isolated cmd_info "$(ask "Node name (empty = all)" "")" ;;
      4) isolated cmd_del "$(ask "Name of the node to delete" "")" ;;
      5) isolated cmd_change "$(ask "Node name" "")" "$(ask "Setting to change (port/sni)" port)" "$(ask "New value" "")" ;;
      6) isolated cmd_restart ;;
      7) cmd_status ;;
      8) cmd_log ;;
      9) isolated cmd_doctor ;;
      10) isolated cmd_update ;;
      11) isolated cmd_bbr ;;
      12) isolated cmd_uninstall ;;
      0|q) exit 0 ;;
      *) warn "invalid choice" ;;
    esac
  done
}

main() {
  local cmd=${1:-}; shift || true
  case $cmd in
    install)        cmd_install "$@" ;;
    add|a)          cmd_add "$@" ;;
    list|ls|l)      cmd_list ;;
    info|i|url)     cmd_info "$@" ;;
    del|rm)         cmd_del "$@" ;;
    change|c)       cmd_change "$@" ;;
    restart)        cmd_restart ;;
    status|s)       cmd_status ;;
    log)            cmd_log "$@" ;;
    doctor|check)   cmd_doctor ;;
    update|u)       cmd_update "$@" ;;
    self-update)    cmd_self_update ;;
    bbr)            cmd_bbr ;;
    uninstall)      cmd_uninstall ;;
    version|v)      echo "sbx $SBX_VER" ;;
    ""|menu)        if is_tty; then menu; else usage; fi ;;
    help|-h|--help) usage ;;
    *) die "unknown command: $cmd (try: sbx help)" ;;
  esac
}
# allow sourcing (used by the tests); main runs only when executed directly
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
