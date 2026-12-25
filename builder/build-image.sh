#!/bin/bash
# Builds the homelab-seed installer image. Runs as root inside the builder
# container started by build.sh / build.ps1:
#   /src     repository (read-only)
#   /config  directory of the config file (read-only), file name in SEED_CONFIG_NAME
#   /cache   downloaded base images (Docker volume)
#   /work    scratch space (Docker volume)
#   /out     finished image
set -Eeuo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CONFIG_DIR=/config
CACHE=/cache
WORK=/work
OUT=/out
MNT=$WORK/mnt
STAGE=$WORK/stage
FILES=$STAGE/files

# shellcheck source=builder/lib.sh
. "$SRC/builder/lib.sh"
# shellcheck source=builder/config.sh
. "$SRC/builder/config.sh"

on_exit() {
    release_all
    rm -rf "$STAGE"
}

# Marks an unpacked config bundle (see write_bundle): it is already staged.
BUNDLE_MARKER=.homelab-seed-bundle

# Copies config.env and every file it references into $STAGE, stripping
# Windows line endings. Referenced paths are relative to the config directory.
stage_config() {
    local config=$CONFIG_DIR/${SEED_CONFIG_NAME:-config.env} hooks hook target
    [[ -f $config ]] || die "Config file ${SEED_CONFIG_NAME:-config.env} not found"
    rm -rf "$STAGE"
    install -d -m 700 "$STAGE" "$FILES"

    if [[ -f $CONFIG_DIR/$BUNDLE_MARKER ]]; then
        log "Using a config bundle"
        cp -a "$CONFIG_DIR/." "$STAGE/"
        load_config "$STAGE/config.env"
        return
    fi

    tr -d '\r' <"$config" >"$STAGE/config.env"

    load_config "$STAGE/config.env"
    stage_file ADMIN_AUTHORIZED_KEYS_FILE authorized_keys
    stage_file BOOTSTRAP_SSH_PRIVATE_KEY_FILE ssh_key
    stage_file BOOTSTRAP_SECRETS_FILE secrets.env
    stage_file ACME_DNS_CREDENTIALS_FILE dns-credentials

    if [[ -n $HOOKS_DIR ]]; then
        hooks=$(config_path HOOKS_DIR "$HOOKS_DIR") || exit 1
        [[ -d $hooks ]] || die "HOOKS_DIR: directory $HOOKS_DIR not found next to the config"
        install -d -m 700 "$STAGE/hooks"
        for hook in "$hooks"/*.sh; do
            [[ -f $hook ]] || continue
            target=$STAGE/hooks/${hook##*/}
            tr -d '\r' <"$hook" >"$target"
        done
    fi
}

# config_path <key> <value>: resolves a path setting inside the config directory.
config_path() {
    local resolved
    [[ $2 != /* && $2 != [A-Za-z]:* ]] ||
        die "$1 must be a path relative to the config file (got '$2')"
    resolved=$(realpath -m "$CONFIG_DIR/$2")
    [[ $resolved == "$CONFIG_DIR"/* ]] ||
        die "$1 must point inside the directory of the config file (got '$2')"
    echo "$resolved"
}

# stage_file <key> <name>
stage_file() {
    local value=${!1} path
    [[ -n $value ]] || return 0
    path=$(config_path "$1" "$value") || exit 1
    [[ -f $path ]] || die "$1: file $value not found next to the config"
    tr -d '\r' <"$path" >"$FILES/$2"
}

check_sources() {
    local crlf
    crlf=$(grep -rlI $'\r' "$SRC/image" "$SRC/builder" || true)
    [[ -z $crlf ]] || die "Files with Windows line endings found (clone with core.autocrlf=false):"$'\n'"$crlf"
}

# Downloads (cached) and verifies the base image of the platform. Sets BASE_IMAGE.
fetch_base_image() {
    if [[ $PLATFORM == pc ]]; then fetch_debian_image; else fetch_raspios_image; fi
}

# Debian cloud image: a .tar.xz holding disk.raw, checked against SHA512SUMS.
fetch_debian_image() {
    local url=$DEBIAN_IMAGE_URL name archive expected actual
    name=$(basename "$url")
    archive=$CACHE/$name
    log "Base image: $name"

    if [[ ! -f $archive ]]; then
        log "Downloading $url"
        curl -fL --retry 3 --progress-bar -o "$archive.part" "$url"
        mv "$archive.part" "$archive"
    fi

    expected=${DEBIAN_IMAGE_SHA512,,}
    if [[ -z $expected ]]; then
        expected=$(curl -fsSL "$(dirname "$url")/SHA512SUMS" | awk -v n="$name" '$2 == n {print $1}') || true
        [[ -n $expected ]] || warn "No published checksum found, skipping verification"
    fi
    if [[ -n $expected ]]; then
        actual=$(sha512sum "$archive" | awk '{print $1}')
        if [[ $actual != "$expected" ]]; then
            rm -f "$archive"
            die "Checksum mismatch for $name (expected $expected, got $actual). Removed the download – run the build again."
        fi
        log "Checksum verified"
    fi

    # "latest" URLs keep their name across releases: key the unpacked image by checksum.
    BASE_IMAGE=$CACHE/${name%.tar.xz}-$(sha512sum "$archive" | cut -c1-12).raw
    if [[ ! -f $BASE_IMAGE ]]; then
        log "Unpacking"
        tar -xJf "$archive" -C "$CACHE" --to-stdout disk.raw >"$BASE_IMAGE.part" ||
            die "$name does not contain disk.raw – not a Debian cloud image?"
        mv "$BASE_IMAGE.part" "$BASE_IMAGE"
    fi
}

fetch_raspios_image() {
    local url name xz expected actual
    url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$RASPIOS_IMAGE_URL") ||
        die "Cannot reach $RASPIOS_IMAGE_URL"
    name=$(basename "$url")
    [[ $name == *.img.xz ]] || die "Expected an .img.xz download, got $url"
    xz=$CACHE/$name
    log "Base image: $name"

    if [[ ! -f $xz ]]; then
        log "Downloading $url"
        curl -fL --retry 3 --progress-bar -o "$xz.part" "$url"
        mv "$xz.part" "$xz"
    fi

    expected=${RASPIOS_IMAGE_SHA256,,}
    if [[ -z $expected ]]; then
        expected=$(curl -fsSL "$url.sha256" | awk '{print $1}') || true
        [[ -n $expected ]] || warn "No published checksum found, skipping verification"
    fi
    if [[ -n $expected ]]; then
        actual=$(sha256sum "$xz" | awk '{print $1}')
        if [[ $actual != "$expected" ]]; then
            rm -f "$xz"
            die "Checksum mismatch for $name (expected $expected, got $actual). Removed the download – run the build again."
        fi
        log "Checksum verified"
    fi

    BASE_IMAGE=$CACHE/${name%.xz}
    if [[ ! -f $BASE_IMAGE ]]; then
        log "Decompressing"
        xz -dc "$xz" >"$BASE_IMAGE.part"
        mv "$BASE_IMAGE.part" "$BASE_IMAGE"
    fi
}

# Partition layout of the base image: root and boot partition numbers and the
# mount point of the boot partition (Debian cloud images: root 1, EFI 15).
set_layout() {
    if [[ $PLATFORM == pc ]]; then
        ROOT_PART=1 BOOT_PART=15 BOOT_MOUNT=/boot/efi
    else
        ROOT_PART=2 BOOT_PART=1 BOOT_MOUNT=
    fi
}

random_uuid() { cat /proc/sys/kernel/random/uuid; }

# Gives the image new random disk and partition identifiers so the installer
# stick and the installed system never share them – otherwise the bootloader
# could pick the wrong disk while the stick is still plugged in. References
# are rewritten in mount_image. Sets ID_MAP to "old new" lines.
randomize_disk_id() {
    local img=$1 n old new
    ID_MAP=""
    if [[ $PLATFORM == pc ]]; then
        old=$(sfdisk --disk-id "$img") new=$(random_uuid)
        sfdisk --quiet --disk-id "$img" "$new" >/dev/null
        for n in $(sfdisk --json "$img" | jq -r '.partitiontable.partitions[].node' | grep -oE '[0-9]+$'); do
            old=$(sfdisk --part-uuid "$img" "$n") new=$(random_uuid)
            sfdisk --quiet --part-uuid "$img" "$n" "$new" >/dev/null
            ID_MAP+="${old,,} $new"$'\n'
        done
    else
        old=$(printf '%08x' "$(sfdisk --disk-id "$img")")
        new=$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')
        sfdisk --quiet --disk-id "$img" "0x$new" >/dev/null
        ID_MAP+="$old $new"$'\n'
    fi
}

# randomize_fs_ids <root-dev> <boot-dev>: new file system UUIDs (PC only; the
# Raspberry Pi boots by PARTUUID alone). Appends to ID_MAP.
randomize_fs_ids() {
    local old new
    [[ $PLATFORM == pc ]] || return 0
    old=$(blkid -s UUID -o value "$1") new=$(random_uuid)
    fsck_ext4 "$1"
    tune2fs -U "$new" "$1" >/dev/null
    ID_MAP+="$old $new"$'\n'
    # vfat: volume serial, shown as XXXX-XXXX in upper case
    old=$(blkid -s UUID -o value "$2")
    new=$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')
    fatlabel -i "$2" "$new" >/dev/null
    new=${new^^}
    ID_MAP+="${old^^} ${new:0:4}-${new:4:4}"$'\n'
}

# rewrite_ids <file>...: replaces every old identifier from ID_MAP.
rewrite_ids() {
    local old new
    while read -r old new; do
        [[ -n $old ]] || continue
        sed -i "s/$old/$new/g" "$@"
    done <<<"$ID_MAP"
}

# mount_image <image>: mounts the image at $MNT and prepares it for chroot.
mount_image() {
    local boot_loop files
    part_geometry "$1" "$ROOT_PART"
    attach_loop "$1" "$PART_OFFSET" "$PART_SIZE"
    ROOT_LOOP=$LOOP_DEV
    part_geometry "$1" "$BOOT_PART"
    attach_loop "$1" "$PART_OFFSET" "$PART_SIZE"
    boot_loop=$LOOP_DEV
    randomize_fs_ids "$ROOT_LOOP" "$boot_loop"

    mkdir -p "$MNT"
    track_mount "$ROOT_LOOP" "$MNT"
    if [[ -n $BOOT_MOUNT ]]; then BOOT_DIR=$MNT$BOOT_MOUNT
    elif [[ -d $MNT/boot/firmware ]]; then BOOT_DIR=$MNT/boot/firmware
    else BOOT_DIR=$MNT/boot; fi
    mkdir -p "$BOOT_DIR"
    track_mount "$boot_loop" "$BOOT_DIR"
    track_mount -t proc proc "$MNT/proc"
    track_mount -t sysfs sysfs "$MNT/sys"
    track_mount --bind /dev "$MNT/dev"
    track_mount --bind /dev/pts "$MNT/dev/pts"

    if [[ $PLATFORM == pc ]]; then
        mapfile -t files < <(find "$MNT/boot/grub/grub.cfg" "$BOOT_DIR/EFI" -name grub.cfg 2>/dev/null)
        ((${#files[@]})) || die "No grub.cfg found – unsupported Debian image layout"
        rewrite_ids "$MNT/etc/fstab" "${files[@]}"
        # The kernel finds its root by PARTUUID or file system UUID; both are new now.
        grep -qiE "root=(PARTUUID|UUID)=($(awk '{print $2}' <<<"$ID_MAP" | paste -sd '|'))" "$MNT/boot/grub/grub.cfg" ||
            die "grub.cfg does not reference the new root partition – unsupported Debian image layout"
    else
        rewrite_ids "$BOOT_DIR/cmdline.txt" "$MNT/etc/fstab"
        grep -q "PARTUUID=$(awk 'NR==1 {print $2}' <<<"$ID_MAP")-0$ROOT_PART" "$BOOT_DIR/cmdline.txt" ||
            die "cmdline.txt does not reference the root partition by PARTUUID – unsupported image layout"
    fi
}

unmount_image() {
    release_mounts
    fsck_ext4 "$ROOT_LOOP"
    release_loops
}

# Copies an overlay directory into the image. Files starting with a shebang
# become executable, everything else is 0644. All files are owned by root.
apply_overlay() {
    local src=$1 file mode
    while IFS= read -r -d '' file; do
        mode=644
        [[ $(head -c2 "$file") != '#!' ]] || mode=755
        install -D -o root -g root -m "$mode" "$file" "$MNT/${file#"$src"/}"
    done < <(find "$src" -type f -print0)
}

# run_customize <role>: system configuration that has to run inside the image.
run_customize() {
    local env=$MNT/tmp/homelab-seed-build.env
    write_env "$env" PLATFORM TARGET_HOSTNAME TIMEZONE LOCALE KEYBOARD_LAYOUT ADMIN_USER ADMIN_PASSWORD \
        NETWORK_INTERFACE NETWORK_IPV4 NETWORK_ADDRESS NETWORK_GATEWAY NETWORK_DNS \
        WIFI_SSID WIFI_PASSWORD WIFI_COUNTRY NTP_SERVERS
    install -m 600 "$FILES/authorized_keys" "$MNT/tmp/homelab-seed-authorized_keys"
    install -m 755 "$SRC/builder/customize.sh" "$MNT/tmp/homelab-seed-customize.sh"

    if [[ $PLATFORM == pc ]]; then
        chroot_network_on
        chroot "$MNT" /bin/bash /tmp/homelab-seed-customize.sh "$1"
        chroot_network_off
    else
        prepare_chroot_emulation "$MNT"
        chroot "$MNT" /bin/bash /tmp/homelab-seed-customize.sh "$1"
        cleanup_chroot_emulation
    fi

    rm -f "$env" "$MNT/tmp/homelab-seed-authorized_keys" "$MNT/tmp/homelab-seed-customize.sh"
}

# The PC image installs packages (SSH server, firmware, …) during the build:
# give the chroot the builder's DNS and keep services from starting.
chroot_network_on() {
    if [[ -e $MNT/etc/resolv.conf || -L $MNT/etc/resolv.conf ]]; then
        mv "$MNT/etc/resolv.conf" "$MNT/etc/resolv.conf.homelab-seed"
    fi
    cp /etc/resolv.conf "$MNT/etc/resolv.conf"
    printf '#!/bin/sh\nexit 101\n' >"$MNT/usr/sbin/policy-rc.d"
    chmod 755 "$MNT/usr/sbin/policy-rc.d"
}

chroot_network_off() {
    rm -f "$MNT/etc/resolv.conf" "$MNT/usr/sbin/policy-rc.d"
    if [[ -e $MNT/etc/resolv.conf.homelab-seed || -L $MNT/etc/resolv.conf.homelab-seed ]]; then
        mv "$MNT/etc/resolv.conf.homelab-seed" "$MNT/etc/resolv.conf"
    fi
}

# BUILD_ID is shared by the installer and the system it carries: the installer
# recognises a disk that already holds this very system.
write_release() {
    {
        printf 'HOMELAB_SEED_VERSION=%q\n' "${SEED_VERSION:-unknown}"
        printf 'BUILD_DATE=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'BUILD_ID=%q\n' "$BUILD_ID"
        printf 'PLATFORM=%q\n' "$PLATFORM"
        printf 'BASE_IMAGE=%q\n' "$(basename "$BASE_IMAGE")"
    } >"$1"
}

# grow_root_partition <image> <bytes>: appends space to the image and to its
# root partition (the last partition in both layouts).
grow_root_partition() {
    local img=$1
    truncate -s "+$2" "$img"
    # GPT keeps a backup header at the end of the disk: move it there first.
    [[ $PLATFORM != pc ]] || sfdisk --quiet --relocate gpt-bak-std "$img"
    echo ', +' | sfdisk --quiet --no-reread --no-tell-kernel -N "$ROOT_PART" "$img" >/dev/null
    part_geometry "$img" "$ROOT_PART"
    attach_loop "$img" "$PART_OFFSET" "$PART_SIZE"
    fsck_ext4 "$LOOP_DEV"
    resize2fs "$LOOP_DEV" >&2
    release_loops
}

build_target() {
    local etc=$MNT/etc/homelab-seed
    log "Building the system image"
    cp --sparse=always "$BASE_IMAGE" "$WORK/os.img"
    # Room for the packages the PC image installs during the build. The
    # installer grows the root partition to the whole disk afterwards.
    [[ $PLATFORM != pc ]] || grow_root_partition "$WORK/os.img" $((1024 * 1048576))
    randomize_disk_id "$WORK/os.img"
    mount_image "$WORK/os.img"

    apply_overlay "$SRC/image/common"
    apply_overlay "$SRC/image/target"

    install -d -m 700 "$etc" "$etc/files"
    # Token-only DNS providers: generate the certbot credentials file, so the
    # Pi handles every certbot DNS plugin the same way.
    if [[ $TLS_MODE == letsencrypt-dns && $ACME_DNS_PROVIDER != mittwald && -z $ACME_DNS_CREDENTIALS_FILE ]]; then
        (umask 077 && printf '%s = %s\n' "$(acme_token_key "$ACME_DNS_PROVIDER")" "$ACME_DNS_API_TOKEN" >"$FILES/dns-credentials")
        ACME_DNS_CREDENTIALS_FILE=generated
    fi
    # File settings point to their location inside the installed system. The
    # subshell keeps the build-side values for the install commands below.
    (
        # shellcheck disable=SC2030
        [[ -z $BOOTSTRAP_SSH_PRIVATE_KEY_FILE ]] || BOOTSTRAP_SSH_PRIVATE_KEY_FILE=/etc/homelab-seed/files/ssh_key
        # shellcheck disable=SC2030
        [[ -z $BOOTSTRAP_SECRETS_FILE ]] || BOOTSTRAP_SECRETS_FILE=/etc/homelab-seed/files/secrets.env
        # shellcheck disable=SC2030
        [[ -z $ACME_DNS_CREDENTIALS_FILE ]] || ACME_DNS_CREDENTIALS_FILE=/etc/homelab-seed/files/dns-credentials
        mapfile -t keys < <(runtime_keys)
        write_env "$etc/config.env" "${keys[@]}"
    )
    # shellcheck disable=SC2031
    [[ -z $BOOTSTRAP_SSH_PRIVATE_KEY_FILE ]] || install -m 600 "$FILES/ssh_key" "$etc/files/ssh_key"
    # shellcheck disable=SC2031
    [[ -z $ACME_DNS_CREDENTIALS_FILE ]] || install -m 600 "$FILES/dns-credentials" "$etc/files/dns-credentials"
    # ${NAME} references are resolved here; the Pi gets the final values.
    # shellcheck disable=SC2031
    if [[ -n $BOOTSTRAP_SECRETS_FILE ]]; then
        expand_secrets_file "$FILES/secrets.env" "$etc/files/secrets.env" "$FILES/authorized_keys"
        chmod 600 "$etc/files/secrets.env"
    fi
    if [[ -n $HOOKS_DIR ]]; then
        install -d -m 700 "$etc/hooks"
        install -m 700 "$STAGE"/hooks/*.sh "$etc/hooks/"
    fi
    write_release "$etc/release"

    run_customize target
    unmount_image
}

build_installer() {
    local img=$WORK/installer.img os_size grow etc=$MNT/etc/homelab-seed
    log "Building the installer image"
    cp --sparse=always "$BASE_IMAGE" "$img"

    # Make room for the system image plus some headroom.
    os_size=$(stat -c %s "$WORK/os.img")
    grow=$(((os_size / 1048576 + 512) * 1048576))
    grow_root_partition "$img" "$grow"

    randomize_disk_id "$img"
    mount_image "$img"

    apply_overlay "$SRC/image/common"
    apply_overlay "$SRC/image/installer"

    install -d -m 700 "$etc"
    write_env "$etc/installer.env" PLATFORM TARGET_DEVICE INSTALLER_WIPE INSTALLER_AFTER_INSTALL
    write_release "$etc/release"
    install -d -m 700 "$MNT/var/lib/homelab-seed"
    log "Copying the system image into the installer"
    cp --sparse=always "$WORK/os.img" "$MNT/var/lib/homelab-seed/os.img"
    chmod 600 "$MNT/var/lib/homelab-seed/os.img"

    run_customize installer
    unmount_image
}

publish() {
    local name suffix=""
    # The platform is part of the name, so images of both platforms built
    # from one configuration don't overwrite each other.
    [[ $PLATFORM == rpi ]] || suffix="-$PLATFORM"
    name="homelab-seed-$TARGET_HOSTNAME$suffix-$(date -u +%Y%m%d-%H%M).img"
    rm -f "$WORK/os.img"
    mv "$WORK/installer.img" "$WORK/$name"
    if is_true "${SEED_XZ:-false}"; then
        log "Compressing"
        xz -T0 -f "$WORK/$name"
        name=$name.xz
    fi
    (cd "$WORK" && sha256sum "$name" >"$name.sha256")
    # The output directory may be a slow host mount (Windows, macOS): copy once at the end.
    log "Copying the image to the output directory"
    cp "$WORK/$name.sha256" "$OUT/"
    cp --sparse=always "$WORK/$name" "$OUT/"
    rm -f "$WORK/$name" "$WORK/$name.sha256"
    [[ -z ${HOST_UID:-} ]] || chown "$HOST_UID:${HOST_GID:-$HOST_UID}" "$OUT/$name" "$OUT/$name.sha256"
    log "Done: $name"
}

# Packs the staged configuration (config.env + referenced files) into a single
# base64 line that fits into a CI secret.
write_bundle() {
    local bundle=$OUT/config.bundle.b64 size
    touch "$STAGE/$BUNDLE_MARKER"
    tar -C "$STAGE" -czf - . | base64 -w0 >"$bundle"
    chmod 600 "$bundle"
    [[ -z ${HOST_UID:-} ]] || chown "$HOST_UID:${HOST_GID:-$HOST_UID}" "$bundle"
    size=$(stat -c %s "$bundle")
    ((size <= 48000)) || warn "The bundle is $size bytes – GitHub secrets are limited to 48 KB"
    log "Config bundle written: config.bundle.b64 ($size bytes). It contains your secrets in plain text – delete it after storing it as a secret."
}

main() {
    trap on_exit EXIT
    trap 'die "Build failed in line $LINENO"' ERR
    check_sources
    stage_config
    validate_config "$STAGE"
    log "Configuration is valid"
    if [[ ${SEED_MODE:-build} == bundle ]]; then
        write_bundle
        return
    fi

    ensure_loop_nodes
    if [[ $PLATFORM == pc ]]; then
        [[ $(uname -m) == x86_64 ]] || die "PLATFORM=pc must be built on an x86-64 machine"
    else
        ensure_arm64_emulation
    fi
    set_layout
    BUILD_ID=$(random_uuid)
    mkdir -p "$CACHE" "$WORK" "$OUT"
    fetch_base_image
    build_target
    build_installer
    publish
}

# Allow tests to source this file without running the build.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
