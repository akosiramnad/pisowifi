#!/bin/sh
#
# Online installer for Piso WiFi on OpenWrt.
#
# Run on the router (as root, with internet on the WAN):
#   wget -qO- https://raw.githubusercontent.com/akosiramnad/pisowifi/main/install-github.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/akosiramnad/pisowifi/main/install-github.sh | sh
#   (same script: https://raw.githubusercontent.com/akosiramnad/pisowifi/main/deploy/install-github.sh)
#
# Set GH_REPO and GH_TAG to change the GitHub repo or release:
#   GH_REPO=owner/repo GH_TAG=v1.0.0 sh install-github.sh
#
# Steps:
#   1. install packages the portal needs (curl, nftables, tc, kernel modules,
#      rp-pppoe-server for the optional PPPoE server) with opkg or apk
#   2. detect the CPU type and download the matching static binary from the
#      GitHub release (pisowifi-mipsel, pisowifi-armhf, pisowifi-x86_64, ...)
#   3. download pisowifi.init, seed.db, install.sh and rollback.sh
#   4. run install.sh: it installs /usr/sbin/pisowifi, the procd service and
#      the database, then verifies the portal and the admin page
#
# The router keeps its existing database on an upgrade.  seed.db is used only
# on a fresh device that has no /etc/pisowifi/pisowifi.db yet.
#
set -eu

# ---------------------------------------------------------------- config ---
# GitHub repo (owner/repo) that hosts the releases.  Override with GH_REPO.
GH_REPO="${GH_REPO:-akosiramnad/pisowifi}"
# "latest" = newest release, or a tag such as v1.0.0.
GH_TAG="${GH_TAG:-latest}"
# Branch used for the raw fallback of the helper files.
GH_BRANCH="${GH_BRANCH:-main}"
# GitHub hosts.  Change these only to test with a local web server.
GH_BASE="${GH_BASE:-https://github.com}"
GH_RAW_BASE="${GH_RAW_BASE:-https://raw.githubusercontent.com}"
WORK="${WORK:-/tmp/pisowifi-install}"

if [ "$GH_TAG" = "latest" ]; then
    DL_BASE="$GH_BASE/$GH_REPO/releases/latest/download"
    RAW_REF="$GH_BRANCH"
else
    DL_BASE="$GH_BASE/$GH_REPO/releases/download/$GH_TAG"
    RAW_REF="$GH_TAG"
fi
RAW_BASE="$GH_RAW_BASE/$GH_REPO/$RAW_REF"

say() { echo "[pisowifi-setup] $*"; }
die() { echo "[pisowifi-setup] ERROR: $*" >&2; exit 1; }

# ------------------------------------------------------------ cpu detect ---
# Print binary names to try, best match first.  $1 = opkg arch, $2 = uname -m
detect_arch() {
    oa=$1
    m=$2
    case "$oa" in
        mipsel*)
            case "$oa" in *kf*|*hf*) echo "mipsel-hf mipsel" ;;
                          *)      echo "mipsel mipsel-hf" ;; esac
            return 0 ;;
        mips*)
            case "$oa" in *kf*|*hf*) echo "mips-hf mips" ;;
                          *)      echo "mips mips-hf" ;; esac
            return 0 ;;
        aarch64*|arm64*) echo "aarch64"; return 0 ;;
        arm*)
            case "$oa" in *vfp*|*neon*|*hf*) echo "armhf arm" ;;
                          *)               echo "arm armhf" ;; esac
            return 0 ;;
        x86_64*) echo "x86_64"; return 0 ;;
        i[3456]86*) echo "x86"; return 0 ;;
        riscv64*) echo "riscv64"; return 0 ;;
        powerpc*|ppc*) echo "powerpc"; return 0 ;;
    esac
    case "$m" in
        x86_64|amd64) echo "x86_64" ;;
        i[3456]86) echo "x86" ;;
        aarch64|arm64) echo "aarch64" ;;
        armv*)
            if grep -qiE 'vfp|neon' /proc/cpuinfo 2>/dev/null; then
                echo "armhf arm"
            else
                echo "arm armhf"
            fi ;;
        # uname does not show the MIPS endianness; try all four.
        mips*) echo "mipsel mipsel-hf mips mips-hf" ;;
        riscv64) echo "riscv64" ;;
        ppc|powerpc*) echo "powerpc" ;;
        *) return 1 ;;
    esac
}

get_arch_text() {
    if command -v opkg >/dev/null 2>&1; then
        out=$(opkg print-architecture 2>/dev/null \
            | awk '$1 == "arch" && $2 != "all" && $2 != "noarch" { print $2; exit }')
        [ -n "$out" ] && { echo "$out"; return 0; }
    fi
    if command -v apk >/dev/null 2>&1; then
        apk --print-arch 2>/dev/null && return 0
    fi
    if [ -f /etc/apk/arch ]; then
        head -n 1 /etc/apk/arch 2>/dev/null && return 0
    fi
    return 0
}

if [ "${1:-}" = "--print-arch" ]; then
    oa=$(get_arch_text || true)
    echo "package arch: ${oa:-unknown}"
    echo "uname -m:  $(uname -m)"
    plan=$(detect_arch "$oa" "$(uname -m)") || plan=""
    echo "candidates: ${plan:-unknown}"
    exit 0
fi

[ "$(id -u)" = "0" ] || die "must run as root"
if [ -z "$GH_REPO" ] || [ "$GH_REPO" = "YOUR_GITHUB_USER/pisowifi" ]; then
    die "set GH_REPO to your GitHub repo, for example GH_REPO=akosiramnad/pisowifi"
fi

# --------------------------------------------------------------- download ---
fetch() { # <url> <dest>
    url=$1
    dest=$2
    rm -f "$dest"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 15 --max-time 300 -o "$dest" "$url" && return 0
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 20 -O "$dest" "$url" && return 0
    fi
    if command -v uclient-fetch >/dev/null 2>&1; then
        uclient-fetch -q -O "$dest" "$url" && return 0
    fi
    return 1
}

# Helper files come from the release assets; fall back to the repo files.
fetch_deploy_file() { # <name> <dest>
    fetch "$DL_BASE/$1" "$2" && return 0
    fetch "$RAW_BASE/deploy/$1" "$2"
}

# --------------------------------------------------------------- packages ---
# Find the package manager: apk (new OpenWrt) or opkg (old OpenWrt).
PKG=""
pkg_detect() {
    if command -v apk >/dev/null 2>&1; then
        PKG=apk
    elif command -v opkg >/dev/null 2>&1; then
        PKG=opkg
    fi
}

pkg_update() {
    case "$PKG" in
        apk) apk update >/dev/null 2>&1 ;;
        opkg) opkg update >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

pkg_add() {
    case "$PKG" in
        apk) apk add --quiet "$@" >/dev/null 2>&1 ;;
        opkg) opkg install "$@" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

pkg_install() {
    for p in "$@"; do
        if pkg_add "$p"; then
            say "installed package: $p"
        else
            say "package skipped (not found or already present): $p"
        fi
    done
}

install_packages() {
    pkg_detect
    if [ -z "$PKG" ]; then
        say "opkg and apk not found: skip package install"
        return 0
    fi
    say "package manager: $PKG"
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1 \
       && ! command -v uclient-fetch >/dev/null 2>&1; then
        say "no download tool found: installing curl"
        pkg_update || true
        pkg_add curl ca-bundle || die "cannot install curl"
    fi

    say "updating package list"
    pkg_update || say "WARNING: $PKG update failed"

    want=""
    command -v curl >/dev/null 2>&1 || want="$want curl"
    [ -f /etc/ssl/certs/ca-certificates.crt ] || want="$want ca-bundle"
    command -v nft >/dev/null 2>&1 || want="$want nftables-json nftables"
    command -v tc >/dev/null 2>&1 || want="$want tc-full tc tc-tiny"
    command -v pppoe-server >/dev/null 2>&1 || want="$want rp-pppoe-server"
    if [ -n "$want" ]; then
        pkg_install $want
    fi

    # Traffic shaping (HTB/CAKE/IFB) needs these kernel modules.
    need_mods=""
    for m in sch_htb sch_fq_codel sch_cake sch_tbf cls_u32 act_mirred ifb; do
        if command -v modprobe >/dev/null 2>&1 \
           && ! modprobe "$m" 2>/dev/null; then
            need_mods="$need_mods $m"
        fi
    done
    if [ -n "$need_mods" ]; then
        say "installing kernel modules for traffic shaping"
        pkg_install kmod-sched-core kmod-sched kmod-sched-cake kmod-ifb
        for m in $need_mods; do
            modprobe "$m" 2>/dev/null \
                || say "WARNING: kernel module still missing: $m"
        done
    fi
}

# ------------------------------------------------------------------ main ---
install_packages

oa=$(get_arch_text || true)
plan=$(detect_arch "$oa" "$(uname -m)") \
    || die "cannot detect CPU type (uname -m: $(uname -m))"
say "CPU: $(uname -m), package arch: ${oa:-unknown}"

mkdir -p "$WORK"
rm -f "$WORK"/pisowifi-*

BIN=/tmp/pisowifi
ARCH_NAME=""
for a in $plan; do
    say "trying pisowifi-$a"
    if ! fetch "$DL_BASE/pisowifi-$a" "$WORK/pisowifi-$a"; then
        say "download failed: pisowifi-$a"
        continue
    fi
    chmod 755 "$WORK/pisowifi-$a"
    if "$WORK/pisowifi-$a" --version 2>/dev/null; then
        cp "$WORK/pisowifi-$a" "$BIN"
        chmod 755 "$BIN"
        ARCH_NAME="$a"
        break
    fi
    say "pisowifi-$a does not run on this CPU, trying next"
done
[ -n "$ARCH_NAME" ] || die "no working binary found for this CPU (tried: $plan). Check the release assets at $DL_BASE"
say "using binary: pisowifi-$ARCH_NAME"

for f in install.sh pisowifi.init rollback.sh seed.db uci2json.uc; do
    say "downloading $f"
    fetch_deploy_file "$f" "$WORK/$f" || die "cannot download $f from $DL_BASE or $RAW_BASE"
done
cp "$WORK/pisowifi.init" /tmp/pisowifi.init
cp "$WORK/rollback.sh" /tmp/rollback.sh
cp "$WORK/seed.db" /tmp/seed.db
cp "$WORK/uci2json.uc" /tmp/uci2json.uc
cp "$WORK/install.sh" /tmp/install.sh

say "running installer"
sh /tmp/install.sh "$BIN"
