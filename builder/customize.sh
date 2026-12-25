#!/bin/bash
# Runs inside the base image (chroot) and applies the base system
# configuration. Usage: customize.sh <installer|target>
# PLATFORM=rpi: Raspberry Pi OS (emulated arm64), PLATFORM=pc: Debian cloud image.
set -Eeuo pipefail

role=$1
# shellcheck source=/dev/null
. /tmp/homelab-seed-build.env

log() { printf '  [%s] %s\n' "$role" "$*" >&2; }

# The Debian "nocloud" image is minimal: no SSH server, no locales, no
# firmware for common network cards. The installer needs partition tools.
install_pc_packages() {
    local packages=(openssh-server locales cloud-guest-utils efibootmgr)
    [[ $PLATFORM == pc ]] || return 0
    if [[ $role == target ]]; then packages+=(firmware-realtek firmware-misc-nonfree); fi
    log "Packages: ${packages[*]}"
    if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
        sed -i -E '/^Components:/{/non-free-firmware/! s/$/ non-free-firmware/}' /etc/apt/sources.list.d/debian.sources
    fi
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends "${packages[@]}" >/dev/null
    apt-get clean
    rm -rf /var/lib/apt/lists/*
    # Host keys made now would be the same on every machine built from this
    # image: create them on first boot instead.
    rm -f /etc/ssh/ssh_host_*
    mkdir -p /etc/systemd/system/ssh.service.d
    printf '[Service]\nExecStartPre=\nExecStartPre=/usr/bin/ssh-keygen -A\nExecStartPre=/usr/sbin/sshd -t\n' >/etc/systemd/system/ssh.service.d/10-homelab-seed-hostkeys.conf
}

# PC: boot messages and the installer's questions belong on the screen, not
# only on the serial port the cloud image prefers (the last console= wins).
# Also keep a copy of the boot loader at the removable-media path, so any UEFI
# firmware boots the disk – even without a boot entry for it.
configure_pc_boot() {
    local esp=/boot/efi file
    [[ $PLATFORM == pc ]] || return 0
    log "Boot: console on screen, UEFI fallback loader"
    for file in /boot/grub/grub.cfg /etc/default/grub /etc/default/grub.d/*.cfg; do
        [[ -f $file ]] || continue
        sed -i -E 's/console=tty0 (console=ttyS0[^ "]*)/\1 console=tty0/' "$file"
    done
    if [[ ! -f $esp/EFI/BOOT/BOOTX64.EFI && -f $esp/EFI/debian/shimx64.efi ]]; then
        install -d "$esp/EFI/BOOT"
        cp "$esp/EFI/debian/shimx64.efi" "$esp/EFI/BOOT/BOOTX64.EFI"
        for file in grubx64.efi mmx64.efi; do
            [[ ! -f $esp/EFI/debian/$file ]] || cp "$esp/EFI/debian/$file" "$esp/EFI/BOOT/$file"
        done
    fi
    # Installer: its messages also go to the kernel log, so they show up on
    # every console – the screen and a serial port (VM test, headless boxes).
    if [[ $role == installer ]]; then
        mkdir -p /etc/systemd/journald.conf.d
        printf '[Journal]\nForwardToKMsg=yes\nMaxLevelKMsg=info\n' >/etc/systemd/journald.conf.d/10-homelab-seed.conf
        # Keep the journal on the stick for troubleshooting.
        mkdir -p /var/log/journal
    fi
    # systemd-firstboot would stop the first boot to ask for locale and keymap
    # on the console – homelab-seed sets them itself.
    systemctl mask systemd-firstboot.service >/dev/null 2>&1 || true
    # Keep the fallback copy current on grub updates.
    echo 'grub-efi-amd64 grub2/force_efi_extra_removable boolean true' | debconf-set-selections
    [[ -f $esp/EFI/BOOT/BOOTX64.EFI ]] || { echo "No UEFI boot loader found in the image" >&2; exit 1; }
}

set_hostname() {
    local name=$TARGET_HOSTNAME
    [[ $role == target ]] || name=$TARGET_HOSTNAME-installer
    log "Hostname: $name"
    echo "$name" >/etc/hostname
    if grep -q '^127\.0\.1\.1' /etc/hosts; then
        sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$name/" /etc/hosts
    else
        printf '127.0.1.1\t%s\n' "$name" >>/etc/hosts
    fi
}

set_locale() {
    local pattern=${LOCALE//./\\.}
    log "Locale: $LOCALE, keyboard: $KEYBOARD_LAYOUT, timezone: $TIMEZONE"
    if grep -qE "^# *$pattern " /etc/locale.gen; then
        sed -i -E "s/^# *($pattern )/\1/" /etc/locale.gen
    elif ! grep -qE "^$pattern " /etc/locale.gen; then
        echo "$LOCALE ${LOCALE#*.}" >>/etc/locale.gen
    fi
    locale-gen >/dev/null
    update-locale LANG="$LOCALE"
    # systemd reads these, Debian's tools the files above.
    echo "LANG=$LOCALE" >/etc/locale.conf
    [[ -f /etc/vconsole.conf ]] || echo "KEYMAP=$KEYBOARD_LAYOUT" >/etc/vconsole.conf

    if [[ -f /etc/default/keyboard ]]; then
        sed -i "s/^XKBLAYOUT=.*/XKBLAYOUT=\"$KEYBOARD_LAYOUT\"/" /etc/default/keyboard
    else
        echo "XKBLAYOUT=\"$KEYBOARD_LAYOUT\"" >/etc/default/keyboard
    fi

    [[ -f /usr/share/zoneinfo/$TIMEZONE ]] || { echo "Unknown TIMEZONE '$TIMEZONE'" >&2; exit 1; }
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    echo "$TIMEZONE" >/etc/timezone
}

# Replaces the image's default first user (and its interactive rename wizard)
# with the configured admin account.
create_admin() {
    local first_user group groups=() home
    first_user=$(getent passwd 1000 | cut -d: -f1 || true)
    if [[ -n $first_user && $first_user != "$ADMIN_USER" ]]; then
        log "Removing default user $first_user"
        userdel -r "$first_user" >/dev/null 2>&1 || true
        if id "$first_user" >/dev/null 2>&1; then
            echo "Could not remove user $first_user" >&2
            exit 1
        fi
    fi
    if ! id "$ADMIN_USER" >/dev/null 2>&1; then
        log "Creating user $ADMIN_USER"
        useradd -m -s /bin/bash "$ADMIN_USER"
    fi
    for group in sudo adm dialout cdrom audio video plugdev users input render netdev gpio i2c spi; do
        if getent group "$group" >/dev/null; then groups+=("$group"); fi
    done
    usermod -aG "$(IFS=,; echo "${groups[*]}")" "$ADMIN_USER"
    printf '%s:%s\n' "$ADMIN_USER" "$ADMIN_PASSWORD" | chpasswd
    # The Debian nocloud image allows root to log in without a password.
    passwd -l root >/dev/null

    home=$(getent passwd "$ADMIN_USER" | cut -d: -f6)
    install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$home/.ssh"
    install -m 600 -o "$ADMIN_USER" -g "$ADMIN_USER" /tmp/homelab-seed-authorized_keys "$home/.ssh/authorized_keys"

    # Raspberry Pi OS first-boot user wizard
    systemctl mask userconfig.service >/dev/null 2>&1 || true
    systemctl enable getty@tty1.service >/dev/null 2>&1 || true
    rm -f /etc/ssh/sshd_config.d/rename_user.conf
    # cloud-init would apply its own user/hostname defaults on first boot.
    [[ ! -d /etc/cloud ]] || touch /etc/cloud/cloud-init.disabled
}

# PC: netplan (systemd-networkd) for every Ethernet port – interface names
# differ from PC to PC (enp3s0, eno1, …).
configure_network_pc() {
    local file=/etc/netplan/90-homelab-seed.yaml server dns=""
    log "Network: ethernet, IPv4 $NETWORK_IPV4${NETWORK_ADDRESS:+ ($NETWORK_ADDRESS)}"
    rm -f /etc/netplan/*.yaml
    for server in $NETWORK_DNS; do dns+="${dns:+, }$server"; done
    {
        printf 'network:\n  version: 2\n  renderer: networkd\n  ethernets:\n    lan:\n'
        printf '      match:\n        name: "e*"\n'
        if [[ $NETWORK_IPV4 == static ]]; then
            printf '      dhcp4: false\n      addresses: [%s]\n' "$NETWORK_ADDRESS"
            printf '      routes:\n        - to: default\n          via: %s\n' "$NETWORK_GATEWAY"
        else
            printf '      dhcp4: true\n'
            [[ -z $dns ]] || printf '      dhcp4-overrides:\n        use-dns: false\n'
        fi
        [[ -z $dns ]] || printf '      nameservers:\n        addresses: [%s]\n' "$dns"
        printf '      dhcp6: true\n'
    } >"$file"
    chmod 600 "$file"
}

# NetworkManager connection profile for the configured interface.
configure_network() {
    local dir=/etc/NetworkManager/system-connections file ipv4 dns="" server
    [[ $PLATFORM != pc ]] || { configure_network_pc; return; }
    [[ -d /etc/NetworkManager ]] || { echo "NetworkManager not found – unsupported Raspberry Pi OS release" >&2; exit 1; }
    mkdir -p "$dir"
    log "Network: $NETWORK_INTERFACE, IPv4 $NETWORK_IPV4${NETWORK_ADDRESS:+ ($NETWORK_ADDRESS)}"

    for server in $NETWORK_DNS; do dns+="$server;"; done
    if [[ $NETWORK_IPV4 == static ]]; then
        ipv4="method=manual"$'\n'"address1=$NETWORK_ADDRESS,$NETWORK_GATEWAY"
    else
        ipv4="method=auto"
        [[ -z $dns ]] || ipv4+=$'\n'"ignore-auto-dns=true"
    fi
    [[ -z $dns ]] || ipv4+=$'\n'"dns=$dns"

    if [[ $NETWORK_INTERFACE == wifi ]]; then
        file=$dir/homelab-seed-wifi.nmconnection
        {
            printf '[connection]\nid=homelab-seed-wifi\ntype=wifi\ninterface-name=wlan0\nautoconnect=true\nautoconnect-priority=100\n\n'
            printf '[wifi]\nmode=infrastructure\nssid=%s\n\n' "$WIFI_SSID"
            [[ -z $WIFI_PASSWORD ]] || printf '[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n\n' "$WIFI_PASSWORD"
            printf '[ipv4]\n%s\n\n[ipv6]\nmethod=auto\n' "$ipv4"
        } >"$file"
        set_wifi_country
    else
        file=$dir/homelab-seed-ethernet.nmconnection
        {
            printf '[connection]\nid=homelab-seed-ethernet\ntype=ethernet\ninterface-name=eth0\nautoconnect=true\nautoconnect-priority=100\n\n'
            printf '[ethernet]\n\n[ipv4]\n%s\n\n[ipv6]\nmethod=auto\n' "$ipv4"
        } >"$file"
    fi
    chmod 600 "$file"
}

# Raspberry Pi OS keeps Wi-Fi blocked until a regulatory country is set.
set_wifi_country() {
    local cmdline=/boot/firmware/cmdline.txt state
    [[ -f $cmdline ]] || cmdline=/boot/cmdline.txt
    sed -i -E 's/ ?cfg80211\.ieee80211_regdom=[A-Z]{2}//; s/$/ cfg80211.ieee80211_regdom='"$WIFI_COUNTRY"'/' "$cmdline"
    for state in /var/lib/systemd/rfkill/*:wlan; do
        [[ -e $state ]] && echo 0 >"$state"
    done
    return 0
}

configure_ntp() {
    [[ -n $NTP_SERVERS ]] || return 0
    log "NTP: $NTP_SERVERS"
    mkdir -p /etc/systemd/timesyncd.conf.d
    printf '[Time]\nNTP=%s\n' "$NTP_SERVERS" >/etc/systemd/timesyncd.conf.d/10-homelab-seed.conf
}

configure_ssh() {
    log "SSH: key authentication only"
    mkdir -p /etc/ssh/sshd_config.d
    cat >/etc/ssh/sshd_config.d/10-homelab-seed.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
    systemctl enable ssh.service >/dev/null
}

enable_role_service() {
    case $role in
        installer) systemctl enable homelab-seed-installer.service ;;
        target) systemctl enable homelab-seed-setup.service ;;
        *) echo "Unknown role '$role'" >&2; exit 1 ;;
    esac
}

install_pc_packages
configure_pc_boot
set_hostname
set_locale
create_admin
configure_network
configure_ntp
configure_ssh
enable_role_service
