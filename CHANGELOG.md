# Changelog

Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow SemVer.
`SBX_VER` in `sbx.sh` must match the latest entry; CI checks this.

## [1.1.0] - 2026-12-13
Stability release: the script is meant to be the tool that still works when other sing-box scripts do not.

### Added
- `install --core-file FILE` / `SBX_CORE_FILE`: offline install from a sing-box tar.gz or bare binary; `SBX_CORE_URL` now accepts `@VER@` / `@ARCH@` placeholders; `SBX_RELEASE_BASE` (mirror for `self-update`)
- Known-good fallback: `KNOWN_GOOD_CORE` is used when the latest sing-box version cannot be determined, cannot be installed, or when the default node cannot be created with it (a test keeps it equal to `compat/known-good.json`)
- Core validation before replacement (`core_smoke`: the binary must run here and accept a minimal config); the previous config is kept as `config.json.prev`
- Backup of `/etc/sing-box`, the unit file and the binary to `*.bak-<timestamp>` when taking over a setup sbx does not manage
- A restart only counts as successful once every node port is really listening (`port_listening`); `doctor` uses the same check, probes the REALITY target from the server, and needs root
- iptables / ip6tables ACCEPT rule when INPUT rules would REJECT/DROP the new port (ufw / firewalld handling unchanged)
- REALITY target auto-selection: first candidate that speaks TLS 1.3 + h2 from this server (`SBX_REALITY_SNI` still fixes it)
- `tests/test_stability.sh` (58 offline checks)

### Changed
- The piped install (`bash <(curl ...)`) fetches the `sbx` command from the release matching the running version (SHA256SUMS checked), then the latest release, and only then `main`; the README install command points at the latest release instead of `main`
- `self-update` also requires that the downloaded script identifies itself as sbx (`version`) before it replaces the installed one
- `SBX_YES=1` now answers yes to every confirmation (`uninstall`, DNS mismatch prompts), not only to `del`
- Node names must start with a letter or digit; `change <n> sni` validates the host name
- Self-signed certificates are generated through a config file, so OpenSSL older than 1.1.1 (no `-addext`) works
- `apt-get update` failure only warns, waits for the dpkg lock, and package-manager errors are shown instead of hidden; `gzip` is installed when missing; systemd must actually be running

### Fixed
- A failed public-IP detection produced a link with an empty host (`vless://uuid@:443`); it now fails with a clear message, and the last known address (`/etc/sing-box/server_ip`) is used when available. The IP is resolved once per run instead of once per node
- Re-adding a domain node after uninstall/reinstall failed because `acme.sh --issue` exits with 2 when the certificate is still valid
- Menu actions ran with `set -e` silently disabled (`cmd || true`); they now run through `isolated`, where errexit is active
- `port_free` / `doctor` ran `ss | awk | grep -q` under `pipefail`, which can misreport through SIGPIPE; output is captured first
- A downloaded sing-box that does not run on the host used to replace the working binary
- Node files and `change` are written atomically; `uninstall` refuses to `rm -rf` anything that is not a dedicated sbx directory
- `restart` reported failure only through the generic error trap; it now explains and points at `config.json.prev`

## [1.0.1] - 2026-10-28
### Added
- One-line install: `bash <(wget -qO- -o- https://github.com/coolgeek-ai/sbx/raw/main/sbx.sh) install`; the `sbx` command is installed even when the script is read from a pipe

### Fixed
- Leaving the node name empty (= all nodes) in the menu's "show link" action reported "node not found"; `sbx info ""` now lists every node
- Any failing menu action (`die`) used to exit the whole menu; each action now runs in a subshell
- `sbx change <name> port` did not open the local firewall (ufw / firewalld); it now opens the port and reminds you about the cloud security group
- Deleting a node or rolling back a failed creation could remove a domain certificate directory with the same name as the node; self-signed certificates now live in `certs/_self/<node-name>`
- Trojan / VLESS-WS defaulted to a random port, which contradicted "CDN-compatible"; port 443 is now preferred, and VLESS-WS warns when the port is not one Cloudflare can proxy
- The ACME log no longer uses the fixed path `/tmp/sbx-acme.log` (uses `mktemp` instead)

### Tests
- Added `tests/link2xray.py`: parses the real share links produced by the script following the v2rayNG 2.3.14 source, converts them to Xray outbounds, and connects to a real sing-box server; covers REALITY / Hy2 / SS-2022 / Trojan / VLESS-WS (previously Trojan and VLESS-WS were only checked with `sing-box check`)
- Added 4 regression tests (empty info name, port change firewall opening, certificate directory isolation, menu error tolerance), confirmed to fail on 1.0.0

## [1.0.0] - 2026-10-28
### Added
- Protocols: VLESS+REALITY+Vision, Hysteria2, Shadowsocks-2022, Trojan+TLS, VLESS+WS+TLS
- Nodes are stored as JSON and `config.json` is generated from them; `sing-box check` runs before applying and failures roll back automatically
- Self-signed certificates with `pinSHA256` fingerprint pinning (replacing `allowInsecure`, which Xray removed); acme.sh + Let's Encrypt when a domain is used
- `doctor` self-check, `change`, `update` (core, with rollback on failure), `self-update` (SHA256 verified), BBR
- Tests: config / link / policy checks; end-to-end real Xray-core client ↔ sing-box server (REALITY, Hy2-pin, SS-2022) plus regression sentinels (Xray rejects plaintext VLESS on public addresses / rejects allowInsecure)
- CI, daily compat-watch (latest-core tests + upstream release notices), tag-based release workflow

### Compatibility basis
See docs/COMPATIBILITY.md. Tested cores: sing-box 1.14.4, Xray-core 26.10.21.
