#!/bin/bash
# End-to-end test of a PLATFORM=pc image in a UEFI virtual machine (QEMU +
# OVMF). Used by CI, also runs on any Linux machine with KVM:
#
#   tests/vm-test.sh out/homelab-seed-<host>-<date>.img
#
# 1. Boots the installer stick (USB) next to an empty 16 GB disk. The installer
#    must pick that disk without asking, install and power off.
# 2. Checks the disk: homelab-seed system with this build, root grown.
# 3. Boots the disk alone. It must reach a login prompt on the serial console.
set -Eeuo pipefail

IMAGE=$(realpath "${1:?usage: vm-test.sh <installer image>}")
WORK=$(mktemp -d)
trap 'sudo umount "$WORK/mnt" 2>/dev/null || true; [[ -z ${LOOP:-} ]] || sudo losetup -d "$LOOP"; rm -rf "$WORK"' EXIT

log() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31mFAILED:\033[0m %s\n' "$*" >&2; exit 1; }

if ! command -v qemu-system-x86_64 >/dev/null || ! compgen -G "/usr/share/OVMF/OVMF_CODE*.fd" >/dev/null; then
    log "Installing QEMU and OVMF"
    sudo apt-get update -qq
    sudo apt-get install -y -qq qemu-system-x86 ovmf >/dev/null
fi
if [[ -e /dev/kvm ]]; then
    sudo chmod 666 /dev/kvm
    ACCEL=(-accel kvm -cpu host)
else
    log "No KVM – the test will be slow"
    ACCEL=(-accel tcg)
fi

first_file() { local f; for f; do [[ -f $f ]] && { echo "$f"; return; }; done; fail "none of $* found"; }
CODE=$(first_file /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd)
VARS_TEMPLATE=$(first_file /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd)
cp "$VARS_TEMPLATE" "$WORK/vars.fd"
cp --sparse=always "$IMAGE" "$WORK/stick.img"
truncate -s 16G "$WORK/disk.img"

qemu() { # <serial log> <timeout> <extra args...>
    local logfile=$1 limit=$2
    shift 2
    timeout "$limit" qemu-system-x86_64 "${ACCEL[@]}" -m 2048 -smp 2 -machine q35 \
        -drive if=pflash,format=raw,readonly=on,file="$CODE" \
        -drive if=pflash,format=raw,file="$WORK/vars.fd" \
        -display none -serial "file:$logfile" -no-reboot \
        -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
        "$@"
}

log "1/3 Installing from the stick onto the empty disk"
rc=0
qemu "$WORK/install.log" 30m \
    -device qemu-xhci -drive if=none,id=stick,format=raw,file="$WORK/stick.img" \
    -device usb-storage,drive=stick,removable=on,bootindex=1 \
    -drive if=none,id=disk,format=raw,file="$WORK/disk.img" -device virtio-blk-pci,drive=disk,bootindex=2 ||
    rc=$?
# show_journal <image> <unit>: the unit's journal from the image's root partition.
show_journal() {
    local loop mnt=$WORK/jmnt
    loop=$(sudo losetup --find --show --partscan "$1") || return 0
    mkdir -p "$mnt"
    if sudo mount -o ro "${loop}p1" "$mnt"; then
        echo "--- journal of $2 ---" >&2
        sudo journalctl -D "$mnt/var/log/journal" -u "$2" --no-pager -o short-monotonic >&2 || true
        echo "--- end of journal ---" >&2
        sudo umount "$mnt"
    fi
    sudo losetup -d "$loop"
}

if ((rc != 0)); then
    grep -E "homelab-seed|installer" "$WORK/install.log" | tail -n 60 >&2 || true
    tail -n 30 "$WORK/install.log" >&2 || true
    show_journal "$WORK/stick.img" homelab-seed-installer.service
    ((rc == 124)) && fail "the installer did not power off within 30 minutes"
    fail "QEMU exited with code $rc"
fi

log "2/3 Checking the installed disk"
sudo sfdisk -l "$WORK/disk.img"
LOOP=$(sudo losetup --find --show --partscan "$WORK/disk.img")
mkdir -p "$WORK/mnt"
sudo mount -o ro "${LOOP}p1" "$WORK/mnt"
sudo test -f "$WORK/mnt/etc/homelab-seed/release" || fail "no homelab-seed system on the disk"
sudo test -f "$WORK/mnt/etc/homelab-seed/config.env" || fail "the setup configuration is missing"
sudo cat "$WORK/mnt/etc/homelab-seed/release"
size=$(df --output=size -B1G "$WORK/mnt" | tail -n1 | tr -d ' ')
((size >= 14)) || fail "the root file system was not grown to the disk (${size} GB)"
sudo systemctl --root="$WORK/mnt" is-enabled homelab-seed-setup.service >/dev/null ||
    fail "homelab-seed-setup.service is not enabled"
sudo umount "$WORK/mnt"
sudo losetup -d "$LOOP"
LOOP=""

log "3/3 Booting the installed disk"
qemu "$WORK/boot.log" 10m \
    -drive if=none,id=disk,format=raw,file="$WORK/disk.img" -device virtio-blk-pci,drive=disk,bootindex=1 &
pid=$!
for ((i = 0; i < 120; i++)); do
    if grep -q "login:" "$WORK/boot.log" 2>/dev/null; then
        log "Login prompt reached"
        grep -E "homelab-seed|Welcome|login:" "$WORK/boot.log" | tail -n 5 || true
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        log "VM test passed"
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 5
done
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
tail -n 80 "$WORK/boot.log" >&2 || true
show_journal "$WORK/disk.img" homelab-seed-setup.service
fail "the installed system did not reach a login prompt"
