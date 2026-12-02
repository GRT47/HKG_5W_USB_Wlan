#!/bin/sh
set -e

UBUNTU_DIR="/mnt/host/wsl/ubuntu"
mkdir -p "$UBUNTU_DIR"

if [ ! -f "$UBUNTU_DIR/bin/bash" ]; then
    echo "[1/6] Downloading ubuntu-base..."
    wget -q -O /mnt/host/wsl/ubuntu-base.tar.gz https://cdimage.ubuntu.com/ubuntu-base/releases/20.04/release/ubuntu-base-20.04.5-base-amd64.tar.gz
    tar -xzf /mnt/host/wsl/ubuntu-base.tar.gz -C "$UBUNTU_DIR"
    rm -f /mnt/host/wsl/ubuntu-base.tar.gz
fi

cp /etc/resolv.conf "$UBUNTU_DIR/etc/resolv.conf"
chmod 1777 "$UBUNTU_DIR/tmp" 2>/dev/null || true
mountpoint -q "$UBUNTU_DIR/proc" || mount -t proc proc "$UBUNTU_DIR/proc"
mountpoint -q "$UBUNTU_DIR/sys" || mount -t sysfs sys "$UBUNTU_DIR/sys"
mountpoint -q "$UBUNTU_DIR/dev" || mount --bind /dev "$UBUNTU_DIR/dev"
mkdir -p "$UBUNTU_DIR/mnt/g" "$UBUNTU_DIR/mnt/c"
mountpoint -q "$UBUNTU_DIR/mnt/g" || mount --bind /mnt/host/g "$UBUNTU_DIR/mnt/g"
mountpoint -q "$UBUNTU_DIR/mnt/c" || mount --bind /mnt/host/c "$UBUNTU_DIR/mnt/c"

cat << 'EOF' > "$UBUNTU_DIR/root/inner_build_wifi_daemons.sh"
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

OUT_DIR="/mnt/g/github/HKG_headunit_usbwifi/package_usbwifi_hotspot/bins"
SRC_CACHE="/opt/wifi_src"
MUSL_PREFIX="/opt/arm-musl"
mkdir -p "$OUT_DIR" "$SRC_CACHE"

if ! command -v arm-linux-gnueabihf-gcc >/dev/null 2>&1 || ! command -v qemu-arm-static >/dev/null 2>&1; then
    echo "[2/6] Installing ARM cross-compiler and qemu-user-static..."
    apt-get update -qq
    apt-get install -y -qq \
        build-essential gcc-arm-linux-gnueabihf libc6-dev-armhf-cross \
        linux-libc-dev-armhf-cross qemu-user-static \
        wget curl ca-certificates pkg-config xz-utils file binutils-arm-linux-gnueabihf
fi

if [ ! -f "$MUSL_PREFIX/lib/libc.a" ] || [ ! -f "$MUSL_PREFIX/lib/musl-gcc.specs" ]; then
    echo "[3/6] Building musl-1.2.5 static ARMv7..."
    cd "$SRC_CACHE"
    if [ ! -f musl-1.2.5.tar.gz ]; then
        wget -q -O musl-1.2.5.tar.gz https://musl.libc.org/releases/musl-1.2.5.tar.gz
    fi
    rm -rf musl-1.2.5
    tar -xzf musl-1.2.5.tar.gz
    cd musl-1.2.5
    CC=arm-linux-gnueabihf-gcc \
    CROSS_COMPILE=arm-linux-gnueabihf- \
    CFLAGS="-Os -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard" \
    ./configure --host=arm-linux-gnueabihf --prefix="$MUSL_PREFIX" --disable-shared
    make -j"$(nproc)"
    make install
    # Copy ONLY Linux kernel UAPI headers (never glibc headers!)
    cp -a /usr/arm-linux-gnueabihf/include/linux "$MUSL_PREFIX/include/"
    cp -a /usr/arm-linux-gnueabihf/include/asm "$MUSL_PREFIX/include/"
    cp -a /usr/arm-linux-gnueabihf/include/asm-generic "$MUSL_PREFIX/include/"
fi

# Ensure kernel UAPI dirs exist even if musl was partially cached
for d in linux asm asm-generic; do
    if [ ! -d "$MUSL_PREFIX/include/$d" ]; then
        cp -a "/usr/arm-linux-gnueabihf/include/$d" "$MUSL_PREFIX/include/"
    fi
done

MUSL_CC="arm-linux-gnueabihf-gcc -specs $MUSL_PREFIX/lib/musl-gcc.specs"
COMMON_CFLAGS="-Os -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard -ffunction-sections -fdata-sections -D_GNU_SOURCE"

if [ ! -f "$MUSL_PREFIX/lib/libnl-tiny.a" ]; then
    echo "[4/6] Building libnl-tiny static..."
    cd "$SRC_CACHE"
    if [ ! -f libnl-tiny.tar.gz ]; then
        curl -fsSL -o libnl-tiny.tar.gz https://github.com/openwrt/libnl-tiny/archive/refs/heads/master.tar.gz
    fi
    rm -rf libnl-tiny-master libnl_build
    tar -xzf libnl-tiny.tar.gz
    mkdir -p libnl_build
    cd libnl_build
    OBJS=""
    for cfile in ../libnl-tiny-master/*.c; do
        obj="$(basename "${cfile%.c}.o")"
        $MUSL_CC $COMMON_CFLAGS -I../libnl-tiny-master/include -I"$MUSL_PREFIX/include" -c "$cfile" -o "$obj"
        OBJS="$OBJS $obj"
    done
    arm-linux-gnueabihf-ar rcs "$MUSL_PREFIX/lib/libnl-tiny.a" $OBJS
    rm -rf "$MUSL_PREFIX/include/libnl-tiny"
    cp -a ../libnl-tiny-master/include "$MUSL_PREFIX/include/libnl-tiny"
fi

echo "[5/6] Building wpa_supplicant-2.10 & hostapd-2.10 (static ARMv7 musl)..."
cd "$SRC_CACHE"
if [ ! -f wpa_supplicant-2.10.tar.gz ]; then
    wget -q -O wpa_supplicant-2.10.tar.gz https://w1.fi/releases/wpa_supplicant-2.10.tar.gz
fi
if [ ! -f hostapd-2.10.tar.gz ]; then
    wget -q -O hostapd-2.10.tar.gz https://w1.fi/releases/hostapd-2.10.tar.gz
fi

# Build wpa_supplicant 2.10
rm -rf wpa_supplicant-2.10
tar -xzf wpa_supplicant-2.10.tar.gz
cd "$SRC_CACHE/wpa_supplicant-2.10/wpa_supplicant"
cat << 'WPACFG' > .config
CONFIG_DRIVER_NL80211=y
CONFIG_DRIVER_WEXT=y
CONFIG_LIBNL_TINY=y
CONFIG_CTRL_IFACE=y
CONFIG_CTRL_IFACE_UNIX=y
CONFIG_BACKEND=file
CONFIG_TLS=internal
CONFIG_INTERNAL_LIBTOMMATH=y
CONFIG_INTERNAL_LIBTOMMATH_FAST=y
CONFIG_CRYPTO=internal
CONFIG_IEEE80211N=y
CONFIG_IEEE80211AC=y
CONFIG_IEEE80211W=y
CONFIG_BGSCAN_SIMPLE=y
CONFIG_NO_VLAN=y
CONFIG_DEBUG_FILE=y
CFLAGS += -Os -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard -ffunction-sections -fdata-sections -I/opt/arm-musl/include/libnl-tiny -I/opt/arm-musl/include -D_GNU_SOURCE
LDFLAGS += -static -Wl,--gc-sections -L/opt/arm-musl/lib
LIBS += -lnl-tiny
WPACFG
make -j"$(nproc)" CC="$MUSL_CC" wpa_supplicant
arm-linux-gnueabihf-strip -s wpa_supplicant
cp wpa_supplicant "$OUT_DIR/wpa_supplicant"

# Build hostapd 2.10
cd "$SRC_CACHE"
rm -rf hostapd-2.10
tar -xzf hostapd-2.10.tar.gz
cd "$SRC_CACHE/hostapd-2.10/hostapd"
cat << 'HAPCFG' > .config
CONFIG_DRIVER_NL80211=y
CONFIG_LIBNL_TINY=y
CONFIG_CTRL_IFACE=y
CONFIG_CTRL_IFACE_UNIX=y
CONFIG_RSN_PREAUTH=y
CONFIG_IEEE80211N=y
CONFIG_IEEE80211AC=y
CONFIG_IEEE80211W=y
CONFIG_TLS=internal
CONFIG_INTERNAL_LIBTOMMATH=y
CONFIG_INTERNAL_LIBTOMMATH_FAST=y
CONFIG_CRYPTO=internal
CONFIG_NO_VLAN=y
CONFIG_NO_RADIUS=y
CONFIG_NO_ACCOUNTING=y
CFLAGS += -Os -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard -ffunction-sections -fdata-sections -I/opt/arm-musl/include/libnl-tiny -I/opt/arm-musl/include -D_GNU_SOURCE
LDFLAGS += -static -Wl,--gc-sections -L/opt/arm-musl/lib
LIBS += -lnl-tiny
HAPCFG
make -j"$(nproc)" CC="$MUSL_CC" hostapd
arm-linux-gnueabihf-strip -s hostapd
cp hostapd "$OUT_DIR/hostapd"
chmod 755 "$OUT_DIR/wpa_supplicant" "$OUT_DIR/hostapd"

echo "[6/6] Verifying binaries with file, readelf, and qemu-arm-static..."
for bin in "$OUT_DIR/wpa_supplicant" "$OUT_DIR/hostapd"; do
    file "$bin"
    if arm-linux-gnueabihf-readelf -l "$bin" | grep -q "INTERP"; then
        echo "ERROR: $bin is NOT statically linked!" >&2
        exit 1
    fi
done

qemu-arm-static "$OUT_DIR/wpa_supplicant" -v || true
qemu-arm-static "$OUT_DIR/hostapd" -v || true

TMP_TEST="$(mktemp -d)"
trap 'rm -rf "$TMP_TEST"' EXIT
mkdir -p "$TMP_TEST/wpa_ctrl" "$TMP_TEST/ctrl"

cat << WCONF > "$TMP_TEST/wpa.conf"
ctrl_interface=$TMP_TEST/wpa_ctrl
ap_scan=1
country=KR
network={
    ssid="Bokeum"
    scan_ssid=1
    key_mgmt=WPA-PSK
    psk="12345678"
    priority=100
}
network={
    ssid="Kuge1 Park Free wi-fi 5G"
    scan_ssid=1
    key_mgmt=NONE
    priority=80
}
WCONF

cat << HCONF > "$TMP_TEST/hap.conf"
interface=rtwlan1
driver=nl80211
ctrl_interface=$TMP_TEST/ctrl
ssid=HKG_USB_Hotspot
channel=6
ieee80211n=1
hw_mode=g
ignore_broadcast_ssid=0
wpa=2
rsn_pairwise=CCMP
wpa_passphrase=12345678
HCONF

set +e
WPA_OUT="$(qemu-arm-static "$OUT_DIR/wpa_supplicant" -d -Dnl80211 -irtwlan1 -c"$TMP_TEST/wpa.conf" 2>&1)"
HAP_OUT="$(qemu-arm-static "$OUT_DIR/hostapd" "$TMP_TEST/hap.conf" 2>&1)"
set -e
echo "--- wpa_supplicant config-parse check ---"
echo "$WPA_OUT" | head -n 15
echo "--- hostapd config-parse check ---"
echo "$HAP_OUT" | head -n 15

if echo "$WPA_OUT" | grep -qiE "invalid|unknown configuration|failed to parse"; then
    echo "ERROR: wpa_supplicant config parse error detected!" >&2
    exit 1
fi
if echo "$HAP_OUT" | grep -qiE "unknown configuration|line [0-9]+: invalid"; then
    echo "ERROR: hostapd config parse error detected!" >&2
    exit 1
fi

ls -lh "$OUT_DIR/wpa_supplicant" "$OUT_DIR/hostapd"
echo "=== STATIC_WIFI_DAEMONS_BUILT_OK ==="
EOF

chmod +x "$UBUNTU_DIR/root/inner_build_wifi_daemons.sh"
chroot "$UBUNTU_DIR" /root/inner_build_wifi_daemons.sh
