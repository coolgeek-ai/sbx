# Architecture

```
sbx.sh
 ├─ node storage   /etc/sing-box/nodes/<name>.json      (single source of truth, mode 600)
 ├─ certificates   /etc/sing-box/certs/<name|domain>/
 ├─ generate       inbound_json(node) ─► build_config() ─► config.json.new
 ├─ validate       sing-box check -c config.json.new    (failure → discard, keep the old config)
 ├─ apply          mv → systemctl restart → wait until every node port is listening   (failure → caller rolls the node back and rebuilds)
 └─ link           node_link(node)  (every parameter explicit)
```

## Why "node JSON → generated config" instead of editing config.json directly

- The information a link needs (public key, short id, fingerprint, path) is not the same data as the sing-box configuration (for example the private key lives in the server config while the public key only appears in the link). Storing nodes separately lets links be regenerated at any time.
- When a sing-box upgrade changes a field, only `inbound_json` needs to change and every existing node migrates automatically.

## Node fields

| type | fields |
|---|---|
| reality | uuid, priv, pub, sid, sni |
| hysteria2 | pass, cert, key, sni, domain (may be empty), pin (self-signed only) |
| ss2022 | method, pass |
| trojan | pass, domain, cert, key |
| vless-ws | uuid, domain, path, cert, key |

## Core installation (`install_core` / `fetch_core`)

```
install_core            explicit version ─► fetch_core VERSION            (as asked; failure = error)
                        SBX_CORE_FILE    ─► fetch_core local              (offline: tar.gz or bare binary)
                        otherwise        ─► latest_version (redirect, no API)
                                              ├─ unknown (GitHub unreachable) ─► KNOWN_GOOD_CORE
                                              └─ fetch_core latest ── fails ──► fetch_core KNOWN_GOOD_CORE
fetch_core              download ─► extract ─► core_smoke (runs here? accepts a minimal config?) ─► install ─► mv
                        any failure returns 1 and leaves the current binary untouched
cmd_install             default node fails with a freshly installed latest core ─► reinstall KNOWN_GOOD_CORE and retry once
```

`KNOWN_GOOD_CORE` in `sbx.sh` is the sing-box version CI has verified end to end; `tests/test_stability.sh` fails if it differs from `compat/known-good.json`, so the two are always bumped together.

## Safety rules the code follows

- **Nothing is replaced before it is validated:** binary (`core_smoke`), config (`sing-box check`), script (`SHA256SUMS` + `bash -n` + `version` output). The previous config is kept as `config.json.prev`.
- **First install over an unmanaged setup** copies `/etc/sing-box`, the old unit file and the old binary to `*.bak-<timestamp>` before touching them.
- **`set -e` is not relied on inside `||`, `if` or `!`** (bash switches it off there). Menu actions run through `isolated`, which uses a subshell where errexit really is active; critical steps also carry an explicit `|| die`.
- **No pipeline under `pipefail` ends in `grep -q`** (SIGPIPE can flip the result); command output is captured into a variable first (`port_free`, `port_listening`, `open_port`).
- **Node files are written atomically** (`*.json.tmp` then `mv`), `rm -rf` of the config directory is guarded by `etc_is_safe`.
- **The public IP is resolved once per process** (`prime_ip`), cached in `/etc/sing-box/server_ip`, and a link is never produced with an empty host.

## Test mode

`SBX_TEST=1` skips the root check, systemd, and the firewall; `SBX_ETC`, `SBX_BIN`, `SBX_SELF`, `SBX_UNIT`, and `SBX_IP` override paths and the IP.
`SBX_CORE_URL` (may contain `@VER@` / `@ARCH@`), `SBX_RELEASE_BASE` and `SBX_SCRIPT_URL` accept `file://` URLs, which is how `tests/test_stability.sh` exercises download, fallback and self-update offline.
The script can be `source`d (`main` only runs when it is executed directly), which lets the tests call internal functions.

## Adding a protocol

1. Add an alias in `norm_type` and a menu entry in `pick_type`
2. Add a `case` branch in `cmd_add` and store the fields with `node_save`
3. Add a branch in `inbound_json` (only fields the current sing-box still supports)
4. Add a branch in `node_link` (**explicit parameters**)
5. Set the protocol type (tcp/udp/both) used by `open_port`
6. Tests + docs + CHANGELOG (see CONTRIBUTING)
