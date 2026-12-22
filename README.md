# Piso WiFi for OpenWrt (with PPPoE Server)

A single-binary **Piso WiFi** captive portal, native admin panel, and optional
**PPPoE server** for OpenWrt routers.

The server is written in C11, embeds its web UI (portal, admin panel, payment
and support widgets) and SQLite into one static executable, and runs on port
80 without uhttpd, PHP, or ucode. It is cross-compiled for MIPS, ARM, AArch64,
x86, x86_64, RISC-V, and PowerPC routers.

The one-command installer detects the router CPU, downloads the matching
binary from the latest GitHub release, installs the `procd` service and
database, and verifies that both the portal and admin page are up.

## Features

- **Coin-operated WiFi** - ESP8266 coin-slot API, peso-to-time rates, session
  pause/resume, idle timeout, per-client download/upload speed limits using
  `nftables` and `tc`.
- **Vouchers and loyalty points** - batch voucher generation, points-to-time
  conversion, and a free-time allowance.
- **GCash / Maya QR payments** - upload personal payment QR codes, clients
  submit their receipt reference, and the admin approves or rejects from the
  admin panel or Telegram. Includes an optional temporary access pass with a
  restricted GCash/Maya allowlist so unpaid clients can open the payment app.
- **Support chat + Telegram bot** - a chat bubble on the portal, with threads
  stored in SQLite and forwarded to a Telegram bot so you can reply from your
  phone.
- **Optional PPPoE server** - per-account username/password, speed limits,
  expiry dates, online session monitoring, payment history, and
  reminder/expired portal pages. PPPoE is off by default.
- **Captive portal firewall** - `nftables` redirect and accounting rules,
  captive-portal DNS redirect, and an optional **Block Connection Sharing**
  (TTL check) toggle to deter hotspot/tethering resale.
- **Native admin panel** - served directly by the same binary on `/admin`,
  including dashboard, clients, sessions, vouchers, rates, payments, support,
  PPPoE, and Portal Design customization.
- **Flash-friendly database** - SQLite WAL working copy on `/tmp` (tmpfs) with
  periodic atomic snapshots to `/etc/pisowifi/pisowifi.db`. Upgrades keep the
  existing database on the router.

## Quick install (on the router)

Run over SSH on the OpenWrt router as `root`, with internet access on the WAN:

```sh
wget -qO- https://raw.githubusercontent.com/akosiramnad/pisowifi/main/install-github.sh | sh
```

or with `curl`:

```sh
curl -fsSL https://raw.githubusercontent.com/akosiramnad/pisowifi/main/install-github.sh | sh
```

The same installer is also available at:

```text
https://raw.githubusercontent.com/akosiramnad/pisowifi/main/deploy/install-github.sh
```

### Requirements

- OpenWrt router with root SSH access (developed on Newifi-D2 / ramips mt7621,
  OpenWrt 24.10; other architectures are supported by release binaries).
- Internet connectivity on the router so `opkg`/`apk` and GitHub are reachable.
- Port 80 must be free. The installer stops an existing `pisowifi` service
  first; if another program still holds port 80, stop it and re-run.
- Roughly 3 MB of free flash for the binary plus space for the database.

### What the installer does

1. Detects `apk` (newer OpenWrt) or `opkg` (older OpenWrt) and installs missing
   dependencies: `curl`/CA certificates, `nftables`,
   `tc`, `rp-pppoe-server`, and traffic-shaping kernel modules
   (`sch_htb`, `sch_fq_codel`, `sch_cake`, `sch_tbf`, `cls_u32`, `act_mirred`,
   `ifb`).
2. Detects the CPU type and downloads the matching static binary from the
   latest GitHub release (`pisowifi-mipsel`, `pisowifi-armhf`,
   `pisowifi-x86_64`, ...). Each candidate is test-run with `--version` before
   it is accepted.
3. Downloads `install.sh`, `pisowifi.init`, `rollback.sh`, `seed.db`, and
   `uci2json.uc` from the release assets (falling back to `deploy/` in the
   repository).
4. Runs `install.sh`:
   - installs `/usr/sbin/pisowifi` and the `procd` service
     `/etc/init.d/pisowifi`,
   - keeps the persistent database at `/etc/pisowifi/pisowifi.db` and the live
     WAL database at `/tmp/pisowifi.db`,
   - seeds a fresh router from `seed.db` (an upgrade never overwrites an
     existing database),
   - starts the service, waits for port 80, and verifies the portal page and
     the admin login page.

You can preview the detected CPU without installing:

```sh
wget -qO- https://raw.githubusercontent.com/akosiramnad/pisowifi/main/install-github.sh | sh -s -- --print-arch
```

### Choosing a release or repository

The script defaults to `akosiramnad/pisowifi` and the newest release. Override
with environment variables if needed:

```sh
GH_TAG=v1.0.0 wget -qO- https://raw.githubusercontent.com/akosiramnad/pisowifi/main/install-github.sh | sh
```

```sh
GH_REPO=owner/pisowifi GH_TAG=latest sh install-github.sh
```

## Release assets

Each release (currently `v1.0.0`) publishes static binaries for the supported
CPU types:

| Asset | Target |
| ----- | ------ |
| `pisowifi-mipsel` / `pisowifi-mipsel-hf` | MIPS little-endian (soft-float / hard-float) |
| `pisowifi-mips` / `pisowifi-mips-hf` | MIPS big-endian (soft-float / hard-float) |
| `pisowifi-arm` / `pisowifi-armhf` | 32-bit ARM (soft-float / hard-float) |
| `pisowifi-aarch64` | 64-bit ARM |
| `pisowifi-x86` / `pisowifi-x86_64` | 32-bit / 64-bit x86 |
| `pisowifi-riscv64` | 64-bit RISC-V |
| `pisowifi-powerpc` | 32-bit PowerPC |

Helper files attached to the release (and mirrored in [`deploy/`](deploy)):

- `install.sh` - on-router install/upgrade logic
- `pisowifi.init` - `procd` init script
- `rollback.sh` - stop and disable the service
- `seed.db` - initial database for fresh installs
- `uci2json.uc` - UCI-to-JSON helper used by the admin/engine
- `install-github.sh` - the online installer itself

## After installation

- Portal: `http://<router-ip>/`
- Admin panel: `http://<router-ip>/admin`

Change the default admin credentials immediately after the first login.

Useful commands on the router:

```sh
/etc/init.d/pisowifi status
/etc/init.d/pisowifi restart
logread -e pisowifi
cat /www/heartbeat.json
```

## Upgrade and rollback

- **Upgrade:** run the installer again. The existing
  `/etc/pisowifi/pisowifi.db` is preserved; only a fresh router with no
  database is seeded from `seed.db`.
- **Rollback:** the installer copies `rollback.sh` to `/tmp/rollback.sh`. Run
  `sh /tmp/rollback.sh` on the router to stop and disable the `pisowifi`
  service. The database snapshot in `/etc/pisowifi/pisowifi.db` is left in
  place.

## Troubleshooting

| Problem | What to check |
| ------- | ------------- |
| `port 80 is in use by ...` | Stop the program holding port 80 (for example uhttpd) and re-run the installer. |
| `no working binary found for this CPU` | Run the installer with `--print-arch` and check that the matching release asset exists. |
| `cannot detect CPU type` | Make sure `opkg` or `apk` is available and `/proc/cpuinfo` is readable. |
| `pisowifi did not come up on :80` | Check `logread -e pisowifi`; confirm the database path is writable and port 80 is free. |
| Package warnings during install | Missing optional packages (such as `rp-pppoe-server` or shaping modules) do not block the portal; install them later for PPPoE/shaping. |

## Repository layout

```text
README.md              project overview and install instructions
LICENSE                MIT license
install-github.sh      online installer (root copy)
deploy/
  install-github.sh    online installer (served from deploy/)
  install.sh           on-router install/upgrade script
  pisowifi.init        procd service for /usr/sbin/pisowifi
  rollback.sh          stop and disable the service
  seed.db              seed database for fresh installs
  uci2json.uc          UCI -> JSON helper
  deploy.ps1           developer helper: build and copy to a test router over SSH
```

Binaries and release helper files are attached to GitHub Releases rather than
committed to the `main` branch.

## License

MIT - see [LICENSE](LICENSE).
