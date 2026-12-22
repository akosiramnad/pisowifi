#!/bin/sh
#
# Install / upgrade the embedded Piso WiFi portal on the router.
#
# Run ON THE ROUTER as root.  The new binary must already be at /tmp/pisowifi
# (deploy/deploy.ps1 does that for you).
#
# What it changes:
#   * /usr/sbin/pisowifi                     new binary
#   * /etc/init.d/pisowifi                   procd service (enabled)
#
# The first run keeps a copy of everything it touches in /root/pisowifi-backup
# so deploy/rollback.sh can undo the change.  The captive-portal nftables tables
# and the tc shaping rules are created and maintained by pisowifi itself, so
# /www/scripts/dfp.sh and /www/scripts/shaping.sh are no longer needed.
#
set -e

BIN_SRC="${1:-/tmp/pisowifi}"
BIN_DST=/usr/sbin/pisowifi
BK=/root/pisowifi-backup
SERVICE=/etc/init.d/pisowifi

say() { echo "[pisowifi] $*"; }
die() { echo "[pisowifi] ERROR: $*" >&2; exit 1; }

# Print the name (and pid) of the program that listens on port 80.
# Return 1 when no program listens on port 80.
port80_user() {
	if command -v netstat >/dev/null 2>&1; then
		line=$(netstat -ltnp 2>/dev/null | awk '$4 ~ /:80$/ {print; exit}')
		if [ -n "$line" ]; then
			prog=$(printf '%s\n' "$line" | sed -n 's/.* [0-9][0-9]*\/\(.*\)/\1/p')
			pid=$(printf '%s\n' "$line" | sed -n 's/.* \([0-9][0-9]*\)\/.*/\1/p')
			if [ -n "$prog" ]; then
				echo "$prog (pid ${pid:-?})"
				return 0
			fi
		fi
	fi
	# Fallback: find the socket in /proc/net/tcp* and match it to a pid.
	inodes=""
	for f in /proc/net/tcp /proc/net/tcp6; do
		[ -f "$f" ] || continue
		inodes="$inodes $(awk '$4 == "0A" && $2 ~ /:0050$/ {print $10}' "$f")"
	done
	[ -n "$(echo $inodes)" ] || return 1
	for p in /proc/[0-9]*; do
		[ -d "$p/fd" ] || continue
		for fd in "$p"/fd/*; do
			t=$(readlink "$fd" 2>/dev/null) || continue
			case "$t" in
				socket:\[*\])
					n=${t#socket:[}
					n=${n%]}
					for i in $inodes; do
						if [ "$n" = "$i" ]; then
							name=$(cat "$p/comm" 2>/dev/null)
							echo "${name:-unknown} (pid ${p#/proc/})"
							return 0
						fi
					done ;;
			esac
		done
	done
	echo "unknown program"
	return 0
}

port80_listening() {
	# Busybox nc on OpenWrt does not support -z/-w, so check the kernel's
	# socket table instead.  Port 80 = 0x0050; state 0A = LISTEN.
	for f in /proc/net/tcp /proc/net/tcp6; do
		[ -f "$f" ] || continue
		if awk '$4 == "0A" && $2 ~ /:0050$/ { found=1 } END { exit (found ? 0 : 1) }' "$f" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

check_port80() {
	# Give the old pisowifi a moment to release port 80.
	i=0
	while [ $i -lt 5 ]; do
		user=$(port80_user) && break
		user=""
		i=$((i + 1))
		sleep 1
	done
	if [ -n "$user" ]; then
		say "ERROR: port 80 is in use by $user"
		say "pisowifi needs port 80. Stop that program, or change the port"
		say "for pisowifi to another port, then run the installer again."
		exit 1
	fi
	say "port 80 is free"
}

[ "$(id -u)" = "0" ] || die "must run as root"
[ -f "$BIN_SRC" ] || die "binary not found: $BIN_SRC"

mkdir -p "$BK"

# ---------------------------------------------------------------- binary ---
say "installing $BIN_DST"
if [ -x /etc/init.d/pisowifi ]; then
	"$SERVICE" stop 2>/dev/null || true
fi
# An old test instance may still hold the binary open.
start-stop-daemon -K -x /tmp/pisowifi-test -s TERM 2>/dev/null || true

# Port 80 must be free before we install and start pisowifi.
check_port80

cp "$BIN_SRC" "$BIN_DST"
chmod 755 "$BIN_DST"
"$BIN_DST" --version || die "new binary does not run on this CPU"
say "installed: $("$BIN_DST" --version)"

# ------------------------------------------------------------ pppoe deps ---
# The PPPoE server is optional; the binary only starts it when the operator
# enables it, but the userspace tools must be present.
if ! command -v pppoe-server >/dev/null 2>&1; then
	say "installing rp-pppoe-server"
	if command -v apk >/dev/null 2>&1; then
		apk update >/dev/null 2>&1 || true
		apk add --quiet rp-pppoe-server >/dev/null 2>&1 \
			|| say "WARNING: rp-pppoe-server unavailable (enable PPPoE after installing it)"
	elif command -v opkg >/dev/null 2>&1; then
		opkg update >/dev/null 2>&1 || true
		opkg install rp-pppoe-server >/dev/null 2>&1 \
			|| say "WARNING: rp-pppoe-server unavailable (enable PPPoE after installing it)"
	else
		say "WARNING: opkg and apk not found (enable PPPoE after installing rp-pppoe-server)"
	fi
fi
mkdir -p /usr/lib/pisowifi /tmp/pppoe
chmod 755 /usr/lib/pisowifi
mkdir -p /usr/libexec/pisowifi
if [ -f /tmp/uci2json.uc ]; then
	cp /tmp/uci2json.uc /usr/libexec/pisowifi/uci2json.uc
else
	cat > /usr/libexec/pisowifi/uci2json.uc <<'UCIEOF'
const fs = require('fs');
const uci = require('uci');

let config = ARGV[0];
if (!config) { print("{\"values\":{}}\n"); exit(0); }

const c = uci.cursor();
try { c.load(config); } catch (e) {}

// Collect section types from the config file
let types = {};
let content = fs.readfile('/etc/config/' + config);
if (content) {
    let lines = split(content, "\n");
    for (let i = 0; i < length(lines); i++) {
        let m = match(trim(lines[i]), /^config\s+(\S+)/);
        if (m) types[m[1]] = true;
    }
}

let values = {};
let typeNames = keys(types);
for (let t = 0; t < length(typeNames); t++) {
    let type = typeNames[t];
    c.foreach(config, type, function (s) {
        let name = s[".name"];
        let o = {};
        // copy all keys
        let ks = keys(s);
        for (let i = 0; i < length(ks); i++) {
            let k = ks[i];
            o[k] = s[k];
        }
        values[name] = o;
    });
}

let out = { values: values };
print(sprintf("%J\n", out));
UCIEOF
fi
chmod 644 /usr/libexec/pisowifi/uci2json.uc
# The packaged init script would start its own daemon with stock secrets;
# pisowifi generates its own options/secrets and supervises the daemons.
if [ -x /etc/init.d/pppoe-server ]; then
	/etc/init.d/pppoe-server stop >/dev/null 2>&1 || true
	/etc/init.d/pppoe-server disable >/dev/null 2>&1 || true
fi
pkill -f 'pppoe-server -v' 2>/dev/null || true

# ------------------------------------------------------------ init script ---
if [ -f /tmp/pisowifi.init ]; then
	cp /tmp/pisowifi.init "$SERVICE"
	# --portal-host auto follows the board's LAN address (10.0.0.1 when the
	# bridge carries it, else the LAN's first IPv4), so no per-board edit is
	# needed here any more.
	chmod 755 "$SERVICE"
	say "installed $SERVICE (portal-host auto)"
else
	die "/tmp/pisowifi.init missing (upload deploy/pisowifi.init)"
fi

# --------------------------------------------------------------- database ---
# /etc/pisowifi/pisowifi.db is the persistent rollback-journal snapshot.
# The live WAL database is /tmp/pisowifi.db and is restored from the snapshot
# by the binary at boot.  /tmp is tmpfs, so an upgrade must not touch it.
DB_DIR=/etc/pisowifi
DB_NEW="$DB_DIR/pisowifi.db"
DB_WORK=/tmp/pisowifi.db
OLD_DB=/etc/pisowifi.db
mkdir -p "$DB_DIR"
chmod 700 "$DB_DIR"
if [ -f "$OLD_DB" ] && [ ! -f "$DB_NEW" ]; then
	cp "$OLD_DB" "$DB_NEW"
	chmod 600 "$DB_NEW"
	say "migrated database $OLD_DB -> $DB_NEW"
elif [ ! -f "$DB_NEW" ] && [ -f /tmp/seed.db ]; then
	# Fresh install on a router that never had pisowifi: the binary has no
	# schema bootstrap, so start from the seed snapshot.  Also drop any
	# half-initialised tmpfs working copy so it gets restored from the seed.
	rm -f "$DB_WORK" "$DB_WORK-wal" "$DB_WORK-shm"
	cp /tmp/seed.db "$DB_NEW"
	chmod 600 "$DB_NEW"
	say "seeded database from /tmp/seed.db -> $DB_NEW"
else
	say "persistent database snapshot: $DB_NEW"
fi
say "working WAL database: $DB_WORK (tmpfs, restored from snapshot on boot)"

# ---------------------------------------------------------------- service ---
"$SERVICE" enable
"$SERVICE" start
i=0
while [ $i -lt 30 ]; do
	if port80_listening; then break; fi
	i=$((i + 1))
	sleep 1
done
port80_listening || die "pisowifi did not come up on :80"

say "verifying portal"
wget -qO- http://127.0.0.1/ 2>/dev/null | grep -q 'PISO_BOOT' \
	|| die "portal did not serve the boot payload"
say "verifying admin panel"
wget -qO- http://127.0.0.1/admin 2>/dev/null | grep -qi 'Admin Login' \
	|| die "admin panel did not return the login page"

say "done: portal and admin both served natively on :80"
say "rollback with: sh /tmp/rollback.sh"