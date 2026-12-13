#!/bin/bash
# Build an EC2-ready raw disk image from a VyOS arm64 ISO.
#
# Usage: sudo build-raw-image.sh <vyos.iso> <output.raw> [size_gb]
#
# The layout matches what `install image` produces (GPT: BIOS boot, EFI,
# persistence). All disk and GRUB tooling runs inside a chroot of the ISO's
# own squashfs, so the result uses the same vyos-1x helpers and GRUB build
# as the image itself.
set -euo pipefail

if [ $# -lt 2 ]; then
    echo "Usage: $0 <vyos.iso> <output.raw> [size_gb]" >&2
    exit 1
fi
if [ "$(id -u)" -ne 0 ]; then
    echo "E: must run as root" >&2
    exit 1
fi

ISO=$(realpath "$1")
OUT=$(realpath -m "$2")
SIZE_GB=${3:-4}

WORK=$(mktemp -d /tmp/vyos-ami.XXXXXX)
ROOT="$WORK/root"
# Target disk, as seen from inside the chroot and from the host
TGT=/mnt/target
HTGT="$ROOT$TGT"
LOOP=""

cleanup() {
    set +e
    sync
    for m in "$HTGT/boot/efi" "$HTGT" "$ROOT/sys" "$ROOT/proc" "$ROOT/dev" \
             "$ROOT" "$WORK/squash" "$WORK/iso"; do
        mountpoint -q "$m" && umount "$m"
    done
    [ -n "$LOOP" ] && losetup -d "$LOOP"
    rm -rf "$WORK"
}
trap cleanup EXIT

in_chroot() { chroot "$ROOT" "$@"; }

mkdir -p "$WORK"/{iso,squash,upper,work} "$ROOT"
mount -o ro,loop "$ISO" "$WORK/iso"
mount -t squashfs -o ro,loop "$WORK/iso/live/filesystem.squashfs" "$WORK/squash"
VERSION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' \
    "$WORK/iso/version.json")
ARCH=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["architecture"])' \
    "$WORK/iso/version.json")
if [ "$ARCH" != "arm64" ]; then
    echo "E: ISO architecture is $ARCH, expected arm64" >&2
    exit 1
fi
echo "I: Building raw image for VyOS $VERSION (${SIZE_GB} GiB)"

# Writable overlay so tools in the image can create temp files.
mount -t overlay overlay \
    -o "lowerdir=$WORK/squash,upperdir=$WORK/upper,workdir=$WORK/work" "$ROOT"
# Non-recursive binds: efivarfs is not visible, so the host NVRAM is never touched.
for d in dev proc sys; do mount --bind "/$d" "$ROOT/$d"; done

mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
truncate -s "${SIZE_GB}G" "$OUT"
LOOP=$(losetup --show -f -P "$OUT")

# Same partition table as vyos.system.disk.parttable_create
in_chroot sgdisk -a1 -n1:2048:4095 -t1:EF02 -n2:4096:+256M -t2:EF00 \
    -n3:0:0 -t3:8300 "$LOOP"
partx -u "$LOOP" 2>/dev/null || true
for _ in $(seq 1 20); do [ -b "${LOOP}p3" ] && break; sleep 0.5; done
[ -b "${LOOP}p3" ] || { echo "E: partitions did not appear on $LOOP" >&2; exit 1; }

in_chroot mkfs -t fat -n EFI "${LOOP}p2"
in_chroot mkfs -t ext4 -q -L persistence "${LOOP}p3"
mkdir -p "$HTGT"
mount "${LOOP}p3" "$HTGT"
mkdir -p "$HTGT/boot/efi"
mount "${LOOP}p2" "$HTGT/boot/efi"

# System image files
IMG="$HTGT/boot/$VERSION"
mkdir -p "$IMG/rw"
echo "/ union" > "$HTGT/persistence.conf"
cp "$WORK/iso/live/filesystem.squashfs" "$IMG/$VERSION.squashfs"
find "$WORK/squash/boot" -maxdepth 1 \( -type f -o -type l \) -exec cp -L {} "$IMG/" \;

# Initial config: stock vyos-1x default, adjusted for EC2. cloud-init (cc_vyos)
# adds the instance key pair to user vyos, configures eth0 and the hostname on
# first boot, and keeps the settings below.
CFG_DIR="$IMG/rw/opt/vyatta/etc/config"
mkdir -p "$CFG_DIR"
cat > "$ROOT/tmp/ec2-config.py" << 'PY'
import sys
from vyos.configtree import ConfigTree

src, dst = sys.argv[1], sys.argv[2]
config = ConfigTree(open(src).read())
# Graviton exposes the EC2 serial console as ttyS0. `kernel` makes VyOS keep
# GRUB and the kernel console on it; without it, the first commit resets them
# to tty0.
if config.exists(['system', 'console']):
    config.delete(['system', 'console'])
config.set(['system', 'console', 'device', 'ttyS0', 'speed'], value='115200')
config.set(['system', 'console', 'device', 'ttyS0', 'kernel'])
config.set_tag(['system', 'console', 'device'])
# Use the DNS server from the eth0 DHCP lease (the VPC resolver)
config.set(['system', 'name-server'], value='eth0', replace=False)
# Key-only SSH; the default password stays usable on the serial console
config.set(['service', 'ssh', 'port'], value='22')
config.set(['service', 'ssh', 'disable-password-authentication'])
with open(dst, 'w') as f:
    f.write(config.to_string())
PY
in_chroot python3 /tmp/ec2-config.py /usr/share/vyos/config.boot.default \
    "$TGT/boot/$VERSION/rw/opt/vyatta/etc/config/config.boot"
in_chroot chown -R root:vyattacfg "$TGT/boot/$VERSION/rw/opt/vyatta/etc/config"
chmod 2775 "$CFG_DIR"
touch "$CFG_DIR/.vyatta_config"

# Same first-boot activation hint as `install image`
mkdir -p "$IMG/rw/usr/share/vyos"
chmod 755 "$IMG/rw/usr/share/vyos"
touch "$IMG/rw/usr/share/vyos/.activation_hint"

# Start the SSM agent on boot (it is installed but not enabled in the ISO)
if [ -f "$WORK/squash/lib/systemd/system/amazon-ssm-agent.service" ]; then
    mkdir -p "$IMG/rw/etc/systemd/system/multi-user.target.wants"
    ln -sf /lib/systemd/system/amazon-ssm-agent.service \
        "$IMG/rw/etc/systemd/system/multi-user.target.wants/amazon-ssm-agent.service"
fi

# GRUB configuration, written by the vyos-1x helpers inside the image
cat > "$ROOT/tmp/setup-grub.py" << 'PY'
import sys
from vyos.system import grub
from vyos.template import render

root, version = sys.argv[1], sys.argv[2]
render(f'{root}/{grub.GRUB_CFG_MAIN}', grub.TMPL_GRUB_MAIN, {})
grub.common_write(root)
grub.vars_write(f'{root}/{grub.CFG_VYOS_VARS}', {
    'timeout': '5',
    'console_type': 'ttyS',
    'console_num': '0',
    'console_speed': '115200',
    'bootmode': 'normal',
})
grub.modules_write(f'{root}/{grub.CFG_VYOS_MODULES}', [])
grub.write_cfg_ver(1, root)
render(f'{root}/{grub.CFG_VYOS_MENU}', grub.TMPL_GRUB_MENU, {})
render(f'{root}/{grub.CFG_VYOS_OPTIONS}', grub.TMPL_GRUB_OPTS, {})
grub.create_structure(root)
grub.version_add(version, root)
grub.set_default(version, root)
grub.set_console_type('ttyS', root)
PY
in_chroot python3 /tmp/setup-grub.py "$TGT" "$VERSION"

# Same arguments as vyos.system.grub.install, plus --no-nvram: the build host's
# EFI variables must not be modified. The removable path (EFI/BOOT/BOOTAA64.EFI)
# is what EC2 boots.
in_chroot grub-install --no-floppy --recheck --target=arm64-efi \
    --force-extra-removable --no-nvram --uefi-secure-boot \
    --boot-directory="$TGT/boot/" --efi-directory="$TGT/boot/efi" \
    --bootloader-id=VyOS
[ -f "$HTGT/boot/efi/EFI/BOOT/BOOTAA64.EFI" ] || {
    echo "E: EFI/BOOT/BOOTAA64.EFI was not installed" >&2; exit 1; }
# grub-install only writes the stub grub.cfg next to the vendor entry
# (EFI/VyOS). Signed GRUB reads grub.cfg from its own directory, and EC2 has
# no NVRAM entry, so the removable path needs a copy too.
cp "$HTGT/boot/efi/EFI/VyOS/grub.cfg" "$HTGT/boot/efi/EFI/BOOT/grub.cfg"

cat > "$ROOT/tmp/sort-inodes.py" << 'PY'
import sys
from vyos.system import grub
root = sys.argv[1]
grub.sort_inodes(f'{root}/{grub.GRUB_DIR_VYOS}')
grub.sort_inodes(f'{root}/{grub.GRUB_DIR_VYOS_VERS}')
PY
in_chroot python3 /tmp/sort-inodes.py "$TGT"

echo "I: Raw image written to $OUT"
echo "version=$VERSION"
