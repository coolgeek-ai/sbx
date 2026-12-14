#!/usr/bin/env bash
# Stability / emergency-use regression tests (v1.1.0). Offline: only the pinned test cores are needed.
# Each block reproduces a failure mode that matters when sbx is the tool you reach for after other scripts broke.
set -uo pipefail
source "$(dirname "$0")/lib.sh"; require_bins
export ROOT
REAL_SB="$SBX_BIN"

# run SCRIPT_BODY in a fresh bash that has sourced sbx.sh; extra env comes from the caller via `env`
runsh() {  # runsh "body" [VAR=val ...]
  local body=$1; shift
  printf 'source "$ROOT/sbx.sh"\n%s\n' "$body" >"$WORK/_s.sh"
  env "$@" bash "$WORK/_s.sh" 2>&1
}
node() { printf 'node_save %s reality %s uuid=u priv=p pub=k sid=ab sni=x.example' "$1" "$2"; }

echo "== Public IP handling: never emit a link with an empty host =="
T=$WORK/t1; mkdir -p "$T"
body="unset SBX_IP; get_ip4(){ return 1; }; get_ip6(){ return 1; }
$(node n1 28001)
if l=\$(node_link \"\$NODES/n1.json\"); then echo \"LINK=\$l\"; else echo NOLINK; fi"
out=$(runsh "$body" SBX_ETC="$T/etc")
assert_contains     "$out" 'NOLINK'     "node_link fails when the server IP is unknown"
assert_not_contains "$out" 'LINK=vless' "no vless:// link with an empty host is produced"

out=$(runsh "unset SBX_IP; get_ip4(){ return 1; }; get_ip6(){ return 1; }
$(node n1 28001)
if ( show_node \"\$NODES/n1.json\" ); then echo rc=0; else echo rc=1; fi" SBX_ETC="$T/etc2")
assert_not_contains "$out" '@:28001' "show_node never prints '@:PORT' (empty host)"
assert_contains     "$out" 'SBX_IP='  "show_node tells the user how to fix it (SBX_IP=...)"

mkdir -p "$T/etc3"; echo 203.0.113.7 >"$T/etc3/server_ip"
out=$(runsh "unset SBX_IP; get_ip4(){ return 1; }; get_ip6(){ return 1; }
$(node n1 28001)
prime_ip; node_link \"\$NODES/n1.json\"" SBX_ETC="$T/etc3")
assert_contains "$out" '@203.0.113.7:28001' "falls back to the last known IP when detection fails"
assert_contains "$out" 'last known'         "and says so"

out=$(runsh "unset SBX_IP; get_ip4(){ echo 198.51.100.9; }; get_ip6(){ return 1; }
mkdir -p \"\$ETC\"; prime_ip; cat \"\$ETC/server_ip\"" SBX_ETC="$T/etc4")
assert_contains "$out" '198.51.100.9' "a detected IP is cached for later offline use"

echo "== ACME: acme.sh exit code 2 ('skipping, still valid') is not a failure =="
T=$WORK/t4; mkdir -p "$T/home/.acme.sh"
cat >"$T/home/.acme.sh/acme.sh" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *--issue*) echo "Domains not changed. Skipping."; exit 2 ;;
  *--install-cert*) while [ $# -gt 0 ]; do case $1 in --key-file) echo K >"$2";; --fullchain-file) echo C >"$2";; esac; shift; done; exit 0 ;;
esac
exit 0
EOS
chmod +x "$T/home/.acme.sh/acme.sh"
out=$(runsh 'check_dns(){ :; }; pkg_install(){ :; }; port_free(){ return 0; }; open_port(){ :; }
issue_cert example.test && echo ISSUED; test -s "$CERTS/example.test/fullchain.pem" && echo CERT_OK' HOME="$T/home" SBX_ETC="$T/etc")
assert_contains "$out" 'ISSUED'  "issue_cert succeeds when acme.sh skips because the cert is still valid"
assert_contains "$out" 'CERT_OK' "and the certificate is installed"

echo "== Core install: validate before replacing, fall back to the known-good version =="
T=$WORK/t5; mkdir -p "$T/stage" "$T/tgz" "$T/bin"
cp "$REAL_SB" "$T/stage/sing-box"; tar -czf "$T/tgz/good.tgz" -C "$T/stage" sing-box
mkdir -p "$T/bad"; printf '#!/bin/sh\nexit 1\n' >"$T/bad/sing-box"; chmod +x "$T/bad/sing-box"; tar -czf "$T/tgz/broken.tgz" -C "$T/bad" sing-box
cp "$REAL_SB" "$T/bin/sing-box"
out=$(runsh 'if ( install_core 9.9.9 ); then echo rc=0; else echo rc=1; fi' SBX_BIN="$T/bin/sing-box" SBX_ETC="$T/etc" SBX_CORE_URL="file://$T/tgz/broken.tgz")
if "$T/bin/sing-box" version >/dev/null 2>&1; then ok "a downloaded binary that does not run never replaces the working one"; else bad "the working sing-box was replaced by a broken binary"; fi
assert_not_contains "$out" 'rc=0' "installing a broken core reports failure"

out=$(runsh 'latest_version(){ return 1; }; install_core; "$BIN" version | head -n1' SBX_BIN="$T/bin/sing-box" SBX_ETC="$T/etc" SBX_CORE_URL="file://$T/tgz/good.tgz")
assert_contains "$out" 'known-good' "latest version unknown (GitHub unreachable) -> falls back to the known-good core"
assert_contains "$out" 'sing-box version' "and the installed core runs"

KG=$(runsh 'echo $KNOWN_GOOD_CORE' SBX_ETC="$T/etc")
cp "$T/tgz/good.tgz" "$T/tgz/$KG.tgz"; cp "$T/tgz/broken.tgz" "$T/tgz/9.9.9.tgz"
out=$(runsh 'latest_version(){ echo 9.9.9; }; if ( install_core ); then echo rc=0; else echo rc=1; fi' SBX_BIN="$T/bin/sing-box" SBX_ETC="$T/etc" SBX_CORE_URL="file://$T/tgz/@VER@.tgz")
assert_contains "$out" 'rc=0'       "a latest core that does not run -> known-good is installed instead"
assert_contains "$out" 'falling back' "and the fallback is announced"

out=$(runsh 'if ( install_core ); then echo rc=0; else echo rc=1; fi' SBX_BIN="$T/lbin/sing-box" SBX_ETC="$T/etc" SBX_CORE_FILE="$T/tgz/good.tgz")
assert_contains "$out" 'rc=0' "--core-file / SBX_CORE_FILE: install from a local tar.gz (offline)"
assert_contains "$out" 'local sing-box file' "...and it really used the local file, not the network"
cp "$REAL_SB" "$T/raw-sing-box"
out=$(runsh 'if ( install_core ); then echo rc=0; else echo rc=1; fi' SBX_BIN="$T/rbin/sing-box" SBX_ETC="$T/etc" SBX_CORE_FILE="$T/raw-sing-box")
assert_contains "$out" 'rc=0' "--core-file also accepts a bare binary"

echo "== Known-good constant stays in sync with compat/known-good.json =="
want=$(jq -r '.tested["sing-box"]' "$ROOT/compat/known-good.json")
if [[ $KG == "$want" ]]; then ok "KNOWN_GOOD_CORE == compat/known-good.json ($want)"; else bad "KNOWN_GOOD_CORE=$KG but compat/known-good.json says $want"; fi

echo "== install: default-node failure with the latest core -> retry with the known-good core =="
T=$WORK/t17; mkdir -p "$T/tgz" "$T/stage"
cat >"$T/stage/sing-box" <<EOS
#!/bin/sh
case "\$1" in
  version) echo "sing-box version 9.9.9"; exit 0 ;;
  check) if grep -q '"inbounds": *\[\]' "\$3"; then exit 0; else echo "FATAL decode config: unknown field" >&2; exit 1; fi ;;
  *) exec "$REAL_SB" "\$@" ;;
esac
EOS
chmod +x "$T/stage/sing-box"; tar -czf "$T/tgz/9.9.9.tgz" -C "$T/stage" sing-box
mkdir -p "$T/real"; cp "$REAL_SB" "$T/real/sing-box"; tar -czf "$T/tgz/$KG.tgz" -C "$T/real" sing-box
out=$(runsh 'latest_version(){ echo 9.9.9; }; if ( cmd_install ); then echo rc=0; else echo rc=1; fi' \
  SBX_ETC="$T/etc" SBX_BIN="$T/bin/sing-box" SBX_SELF="$T/bin/sbx" SBX_UNIT="$T/sing-box.service" \
  SBX_CORE_URL="file://$T/tgz/@VER@.tgz" SBX_REALITY_SNI=localhost)
assert_contains "$out" 'rc=0'        "install completes"
assert_contains "$out" 'known-good'  "the retry with the known-good core is announced"
if ls "$T"/etc/nodes/reality-*.json >/dev/null 2>&1; then ok "the default REALITY node exists after the fallback"; else bad "no default node was created"; echo "$out" | tail -n 15; fi
assert_contains "$("$T/bin/sing-box" version 2>&1)" '1\.' "the final core is the real one"

echo "== install over an unmanaged sing-box setup: back up first, never silently overwrite =="
T=$WORK/t8; mkdir -p "$T/etc" "$T/tgz"
echo '{"foreign":"config"}' >"$T/etc/config.json"
cp "$WORK/t5/tgz/good.tgz" "$T/tgz/good.tgz"
out=$(runsh 'if ( cmd_install --no-node --core-file "$SBX_CORE_FILE" ); then echo rc=0; else echo rc=1; fi' \
  SBX_ETC="$T/etc" SBX_BIN="$T/bin/sing-box" SBX_SELF="$T/bin/sbx" SBX_UNIT="$T/sing-box.service" SBX_CORE_FILE="$T/tgz/good.tgz")
bak=$(ls -d "$T"/etc.bak-* 2>/dev/null | head -n1)
if [[ -n $bak && -f $bak/config.json ]] && grep -q foreign "$bak/config.json"; then ok "the previous /etc/sing-box content was backed up before install"; else bad "no backup of the existing configuration"; echo "$out" | tail -n 8; fi

echo "== Piped install (bash <(curl ...)) installs the sbx command from the same release =="
T=$WORK/t9; mkdir -p "$T"
out=$(SBX_ETC="$T/etc" SBX_BIN="$T/bin/sing-box" SBX_SELF="$T/bin/sbx" SBX_UNIT="$T/u.service" SBX_CORE_FILE="$WORK/t5/tgz/good.tgz" \
      SBX_SCRIPT_URL="file://$ROOT/sbx.sh" bash <(cat "$ROOT/sbx.sh") install --no-node 2>&1)
if [[ -x $T/bin/sbx ]] && bash "$T/bin/sbx" version | grep -q '^sbx '; then ok "sbx command installed from a pipe-started script"; else bad "sbx command missing after piped install"; echo "$out" | tail -n 8; fi

echo "== self-update: verify checksum, syntax AND that the new script actually runs =="
T=$WORK/t18; mkdir -p "$T/rel" "$T/bin"
cp "$ROOT/sbx.sh" "$T/bin/sbx"
sed 's/^SBX_VER="[^"]*"/SBX_VER="9.9.9"/' "$ROOT/sbx.sh" >"$T/rel/sbx.sh"
( cd "$T/rel" && sha256sum sbx.sh >SHA256SUMS )
out=$(runsh 'if ( cmd_self_update ); then echo rc=0; else echo rc=1; fi' SBX_ETC="$T/etc" SBX_SELF="$T/bin/sbx" SBX_RELEASE_BASE="file://$T/rel")
assert_contains "$(bash "$T/bin/sbx" version 2>&1)" '9.9.9' "self-update installs a verified newer script"
cp "$ROOT/sbx.sh" "$T/bin/sbx"
echo "0000000000000000000000000000000000000000000000000000000000000000  sbx.sh" >"$T/rel/SHA256SUMS"
out=$(runsh 'if ( cmd_self_update ); then echo rc=0; else echo rc=1; fi' SBX_ETC="$T/etc" SBX_SELF="$T/bin/sbx" SBX_RELEASE_BASE="file://$T/rel")
if cmp -s "$ROOT/sbx.sh" "$T/bin/sbx"; then ok "a wrong checksum is refused and the installed script is untouched"; else bad "installed script was replaced despite a bad checksum"; fi
printf '#!/usr/bin/env bash\necho hello\n' >"$T/rel/sbx.sh"; ( cd "$T/rel" && sha256sum sbx.sh >SHA256SUMS )
out=$(runsh 'if ( cmd_self_update ); then echo rc=0; else echo rc=1; fi' SBX_ETC="$T/etc" SBX_SELF="$T/bin/sbx" SBX_RELEASE_BASE="file://$T/rel")
if cmp -s "$ROOT/sbx.sh" "$T/bin/sbx"; then ok "a script that passes 'bash -n' but is not sbx is refused"; else bad "a non-sbx script replaced the installed one"; fi

echo "== Port helpers: exact, proto-aware, no pipefail/SIGPIPE hazard =="
python3 -c "
import socket,time
t=socket.socket(); t.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); t.bind(('0.0.0.0',38901)); t.listen()
u=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); u.bind(('0.0.0.0',38902))
time.sleep(120)" & PIDS+=($!)
sleep 1
out=$(runsh 'port_free 38901 && echo "free38901" || echo "busy38901"
port_free 38902 && echo "free38902" || echo "busy38902"
port_free 38903 && echo "free38903" || echo "busy38903"
port_free 3890  && echo "free3890"  || echo "busy3890"
port_listening 38901 tcp && echo "L-tcp-38901"
port_listening 38901 udp && echo "L-udp-38901"
port_listening 38902 udp && echo "L-udp-38902"' SBX_ETC="$WORK/p")
assert_contains     "$out" 'busy38901'   "port_free: a listening TCP port is busy"
assert_contains     "$out" 'busy38902'   "port_free: a listening UDP port is busy"
assert_contains     "$out" 'free38903'   "port_free: an unused port is free"
assert_contains     "$out" 'free3890$'   "port_free: matches the whole port number (3890 is not 38901)"
assert_contains     "$out" 'L-tcp-38901' "port_listening tcp"
assert_not_contains "$out" 'L-udp-38901' "port_listening distinguishes tcp from udp"
assert_contains     "$out" 'L-udp-38902' "port_listening udp"

echo "== Restart is only 'ok' when the node ports are really listening =="
T=$WORK/t20; mkdir -p "$T/stub" "$T/etc"
printf '#!/bin/sh\nexit 0\n' >"$T/stub/systemctl"; chmod +x "$T/stub/systemctl"
body="$(node n1 38911)
if svc_restart; then echo rc=0; else echo rc=1; fi"
out=$(runsh "$body" PATH="$T/stub:$PATH" SBX_TEST=0 SBX_ETC="$T/etc" SBX_LISTEN_WAIT=2)
assert_contains "$out" 'rc=1' "service 'active' but the node port not listening -> restart reports failure"
python3 -c "
import socket,time
t=socket.socket(); t.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); t.bind(('0.0.0.0',38911)); t.listen(); time.sleep(60)" & PIDS+=($!)
sleep 1
out=$(runsh "if svc_restart; then echo rc=0; else echo rc=1; fi" PATH="$T/stub:$PATH" SBX_TEST=0 SBX_ETC="$T/etc" SBX_LISTEN_WAIT=5)
assert_contains "$out" 'rc=0' "port listening -> restart reports success"

echo "== Firewall: plain iptables REJECT rules (e.g. Oracle Cloud images) get an ACCEPT rule =="
T=$WORK/t11; mkdir -p "$T/stub"
cat >"$T/stub/iptables" <<EOS
#!/bin/sh
echo "iptables \$*" >>"$T/ipt.log"
case "\$*" in
  "-S INPUT") echo "-P INPUT ACCEPT"; echo "-A INPUT -j REJECT --reject-with icmp-host-prohibited" ;;
  -C*) exit 1 ;;
esac
exit 0
EOS
chmod +x "$T/stub/iptables"; : >"$T/ipt.log"
runsh 'open_port 4443 tcp' PATH="$T/stub:$PATH" SBX_TEST=0 SBX_ETC="$T/etc" >/dev/null
assert_contains "$(cat "$T/ipt.log")" '-I INPUT 1 -p tcp --dport 4443 -j ACCEPT' "ACCEPT rule inserted ahead of the REJECT"
cat >"$T/stub/iptables" <<EOS
#!/bin/sh
echo "iptables \$*" >>"$T/ipt2.log"
case "\$*" in "-S INPUT") echo "-P INPUT ACCEPT" ;; esac
exit 0
EOS
: >"$T/ipt2.log"
runsh 'open_port 4443 tcp' PATH="$T/stub:$PATH" SBX_TEST=0 SBX_ETC="$T/etc" >/dev/null
assert_not_contains "$(cat "$T/ipt2.log")" '-I INPUT' "an open INPUT chain is left alone"

echo "== Package installation survives a broken 'apt-get update' =="
T=$WORK/t9b; mkdir -p "$T/stub"
cat >"$T/stub/apt-get" <<EOS
#!/bin/sh
case "\$*" in *update*) echo "E: repo broken" >&2; exit 100 ;; *install*) echo "\$*" >>"$T/apt.log"; exit 0 ;; esac
EOS
chmod +x "$T/stub/apt-get"; : >"$T/apt.log"
out=$(runsh 'pkg_install jq && echo PKG_OK' PATH="$T/stub:$PATH" SBX_ETC="$T/etc")
assert_contains "$out" 'PKG_OK' "a failing 'apt-get update' only warns; the install still runs"

echo "== Self-signed certificate generation works without 'openssl -addext' (OpenSSL < 1.1.1) =="
T=$WORK/t19; mkdir -p "$T/stub"
cat >"$T/stub/openssl" <<EOS
#!/bin/sh
for a in "\$@"; do [ "\$a" = "-addext" ] && { echo "req: unknown option -addext" >&2; exit 1; }; done
exec $(command -v openssl) "\$@"
EOS
chmod +x "$T/stub/openssl"
out=$(runsh 'make_selfsigned n1 www.bing.com && echo CERT_MADE; test -s "$(self_dir n1)/cert.pem" && echo FILE_OK; openssl x509 -in "$(self_dir n1)/cert.pem" -noout -ext subjectAltName 2>/dev/null | grep -q www.bing.com && echo SAN_OK' PATH="$T/stub:$PATH" SBX_ETC="$T/etc")
assert_contains "$out" 'CERT_MADE' "certificate generated without -addext"
assert_contains "$out" 'SAN_OK'    "and it carries the SAN"

echo "== Menu actions run with errexit really enabled (and failures do not abort the menu) =="
out=$(runsh 'f(){ false; echo REACHED_AFTER_FAILURE; }; isolated f; echo "rc=$ISO_RC"; echo STILL_RUNNING' SBX_ETC="$WORK/m")
assert_not_contains "$out" 'REACHED_AFTER_FAILURE' "a failing command stops the action (set -e is not silently off)"
assert_contains     "$out" 'rc=1'                  "the action's exit status is reported"
assert_contains     "$out" 'STILL_RUNNING'         "the caller keeps running"

echo "== SBX_YES answers yes to every confirmation (unattended use) =="
out=$(runsh 'confirm "x?" && echo YES' SBX_YES=1 SBX_ETC="$WORK/y");           assert_contains "$out" 'YES' "SBX_YES=1 -> confirm succeeds"
out=$(runsh 'confirm "x?" && echo YES || echo NO' SBX_YES= SBX_ETC="$WORK/y" </dev/null); assert_contains "$out" 'NO' "no tty and no SBX_YES -> confirm refuses"

echo "== Uninstall refuses dangerous SBX_ETC values =="
out=$(runsh 'for p in / /etc /usr /usr/local /root "$HOME" /tmp /opt /srv; do ETC=$p; etc_is_safe && echo "UNSAFE-ACCEPTED:$p"; done
for p in /etc/sing-box /opt/sbx/etc /tmp/a/b; do ETC=$p; etc_is_safe && echo "OK:$p" || echo "REJECTED:$p"; done' SBX_ETC="$WORK/e")
assert_not_contains "$out" 'UNSAFE-ACCEPTED' "/, /etc, /usr, /root, \$HOME, ... are refused"
assert_contains     "$out" 'OK:/etc/sing-box' "the default path is accepted"
assert_contains     "$out" 'OK:/opt/sbx/etc'  "a dedicated directory is accepted"

echo "== Node names and atomic writes =="
for n in .hidden .. -x; do
  if bash "$ROOT/sbx.sh" add ss -p 38921 -n "$n" >/dev/null 2>&1; then bad "node name '$n' was accepted"; bash "$ROOT/sbx.sh" del "$n" >/dev/null 2>&1; else ok "node name '$n' rejected"; fi
done
T=$WORK/t16; mkdir -p "$T"; echo '{"a":1}' >"$T/f.json"
out=$(bash -c "source \"$ROOT/sbx.sh\"; jq_inplace \"$T/f.json\" '.a=' 2>/dev/null || echo \"rc=\$?\"; cat \"$T/f.json\"; ls \"$T\"" 2>&1)
assert_contains     "$out" 'rc=[1-9]'  "jq_inplace reports a failing filter"
assert_contains     "$out" '"a":1'     "and leaves the original file untouched"
assert_not_contains "$out" 'f.json.tmp' "and leaves no temp file behind"

echo "== REALITY target selection: first candidate that works from THIS server =="
out=$(runsh 'probe_tls13_h2(){ [[ $1 == www.apple.com ]]; }; auto_reality_sni' SBX_ETC="$WORK/s")
assert_contains "$out" 'www.apple.com' "unreachable default is skipped; a reachable candidate is chosen"
out=$(runsh 'probe_tls13_h2(){ return 1; }; auto_reality_sni' SBX_ETC="$WORK/s" SBX_REALITY_SNI=my.example.com)
assert_contains "$out" 'my.example.com' "an explicit SBX_REALITY_SNI is never replaced"
finish
