# Security OS
#!/usr/bin/env bash
#
# install-arch.sh - automated Arch Linux installer (UEFI, bare metal)
#
# Run from the official Arch live ISO, as root, booted in UEFI mode:
#     bash install-arch.sh
#
# What it builds
#   - GPT: 512M ESP (/efi) + 2G ext4 /boot + LUKS2 -> Btrfs (subvolumes, swapfile)
#   - Minimal core, linux + linux-lts, GRUB that stays HIDDEN unless the last
#     boot never reached userspace (then the menu is shown automatically)
#   - Hardening: sysctl, nftables default-drop, AppArmor, auditd, faillock,
#     MAC randomisation, DNS-over-TLS, no core dumps, rare modules blocked
#   - GNOME (Wayland - GNOME 50 removed X11), NVIDIA open driver, PRIME offload
#   - Flatpak (Flathub) for GUI apps, Podman + toolbox, KVM/QEMU/libvirt
#   - Network "zones" (sys-tor, optional sys-vpn) for per-app routing
#   - Hibernation (Btrfs swapfile + resume), zram, Snapper snapshots
#   - BlackArch is added INSIDE a toolbox container (helper script), not the host
#
# Nothing here is magic: read it before you run it. It ERASES the chosen disk.
# Test it in a UEFI VM (QEMU + OVMF) before using it on real hardware.
#
set -Eeuo pipefail

# ----------------------------------------------------------------- settings --
: "${KEYMAP:=us}"
: "${LOCALE:=en_US.UTF-8}"
: "${EFI_SIZE:=512MiB}"
: "${BOOT_SIZE:=2GiB}"
: "${BTRFS_OPTS:=noatime,compress=zstd:3,space_cache=v2,discard=async}"
: "${ENABLE_HIBERNATE:=yes}"          # yes|no  (swapfile = RAM + 4 GiB)
: "${FLATPAK_APPS:=com.github.tchx84.Flatseal org.mozilla.firefox com.mattjakeman.ExtensionManager org.keepassxc.KeePassXC}"

# ------------------------------------------------------------------ helpers --
C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_RST=$'\e[0m'
info() { printf '%s[*]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; exit 1; }
trap 'printf "\n[x] Failed at line %s. Fix the problem and re-run (the disk may be partly set up).\n" "$LINENO" >&2' ERR

ask_secret() {
    local a b
    while true; do
        read -rsp "$1: " a; echo >&2
        read -rsp "$1 (again): " b; echo >&2
        if [[ -n $a && $a == "$b" ]]; then printf '%s' "$a"; return; fi
        warn "Empty or mismatch - try again."
    done
}

# ---------------------------------------------------------------- preflight --
[[ $EUID -eq 0 ]] || die "Run as root from the Arch live ISO."
[[ -r /sys/firmware/efi/fw_platform_size ]] || die "Not booted in UEFI mode."
command -v pacstrap >/dev/null || die "pacstrap not found - run this from the Arch live ISO."
ping -c1 -W3 archlinux.org >/dev/null 2>&1 || die "No internet. Connect first (iwctl / ethernet)."
timedatectl set-ntp true || true

# ------------------------------------------------------------ disk + inputs --
info "Disks found:"
lsblk -dpno NAME,SIZE,MODEL,TRAN -e 7,11
read -rp "Target disk to ERASE (e.g. /dev/nvme0n1): " DISK
[[ -b $DISK ]] || die "$DISK is not a block device."
[[ $(lsblk -dno TYPE "$DISK") == disk ]] || die "$DISK is not a whole disk."

LIVE_SRC=$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)
if [[ -n $LIVE_SRC ]]; then
    LIVE_DISK=$(lsblk -no PKNAME "$LIVE_SRC" 2>/dev/null | head -n1 || true)
    [[ -n $LIVE_DISK && "/dev/$LIVE_DISK" == "$DISK" ]] && die "$DISK is the live USB you booted from."
fi

lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$DISK"
warn "ALL DATA ON $DISK WILL BE DESTROYED."
read -rp "Type 'ERASE $DISK' to continue: " ANSWER
[[ $ANSWER == "ERASE $DISK" ]] || die "Aborted."

read -rp "Hostname [archbox]: " HOST; HOST=${HOST:-archbox}
[[ $HOST =~ ^[a-zA-Z0-9][a-zA-Z0-9-]{0,62}$ ]] || die "Invalid hostname."
read -rp "Username: " USERNAME
[[ $USERNAME =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid username."
USER_PASS=$(ask_secret "Password for $USERNAME")
LUKS_PASS=$(ask_secret "Disk encryption passphrase")
read -rp "Timezone (e.g. Europe/Berlin) [UTC]: " TIMEZONE; TIMEZONE=${TIMEZONE:-UTC}
[[ -e /usr/share/zoneinfo/$TIMEZONE ]] || die "Unknown timezone: $TIMEZONE"

# --------------------------------------------------------- hardware detection --
CPU_VENDOR=$(awk -F': *' '/vendor_id/ {print $2; exit}' /proc/cpuinfo)
case $CPU_VENDOR in
    GenuineIntel) UCODE=intel-ucode ;;
    AuthenticAMD) UCODE=amd-ucode ;;
    *) UCODE="" ;;
esac
HAS_NVIDIA=no
if grep -qi nvidia <<<"$(lspci -nn)"; then HAS_NVIDIA=yes; fi
MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
RAM_GIB=$(( (MEM_KB + 1048575) / 1048576 ))
: "${SWAP_GIB:=$((RAM_GIB + 4))}"
info "CPU: ${CPU_VENDOR:-unknown} | NVIDIA: $HAS_NVIDIA | RAM: ${RAM_GIB} GiB | swapfile: ${SWAP_GIB} GiB (hibernate=$ENABLE_HIBERNATE)"

# -------------------------------------------------------------- partitioning --
info "Partitioning $DISK ..."
umount -R /mnt 2>/dev/null || true
swapoff -a || true
cryptsetup close cryptroot 2>/dev/null || true
wipefs -af "$DISK"
sgdisk --zap-all "$DISK"
sgdisk -n1:0:+"$EFI_SIZE"  -t1:ef00 -c1:ESP       "$DISK"
sgdisk -n2:0:+"$BOOT_SIZE" -t2:8300 -c2:BOOT      "$DISK"
sgdisk -n3:0:0             -t3:8309 -c3:cryptroot "$DISK"
partprobe "$DISK"; udevadm settle; sleep 1

if [[ $DISK =~ [0-9]$ ]]; then PART="${DISK}p"; else PART="$DISK"; fi
ESP="${PART}1"; BOOTP="${PART}2"; CRYPT="${PART}3"

info "Formatting ..."
mkfs.fat -F32 -n ESP "$ESP"
mkfs.ext4 -qF -L boot "$BOOTP"
printf '%s' "$LUKS_PASS" | cryptsetup luksFormat --type luks2 --batch-mode --key-file=- "$CRYPT"
printf '%s' "$LUKS_PASS" | cryptsetup open --key-file=- "$CRYPT" cryptroot
mkfs.btrfs -f -L arch /dev/mapper/cryptroot

info "Creating Btrfs subvolumes ..."
mount /dev/mapper/cryptroot /mnt
for sv in @ @home @snapshots @var_log @containers @libvirt @flatpak @swap; do
    btrfs subvolume create "/mnt/$sv"
done
umount /mnt

mount -o "$BTRFS_OPTS,subvol=@" /dev/mapper/cryptroot /mnt
mkdir -p /mnt/{boot,efi,home,.snapshots,var/log,var/lib/containers,var/lib/libvirt,var/lib/flatpak,swap}
mount -o "$BTRFS_OPTS,subvol=@home,nodev,nosuid"        /dev/mapper/cryptroot /mnt/home
mount -o "$BTRFS_OPTS,subvol=@snapshots"                /dev/mapper/cryptroot /mnt/.snapshots
mount -o "$BTRFS_OPTS,subvol=@var_log,nodev,nosuid,noexec" /dev/mapper/cryptroot /mnt/var/log
mount -o "$BTRFS_OPTS,subvol=@containers"               /dev/mapper/cryptroot /mnt/var/lib/containers
mount -o "$BTRFS_OPTS,subvol=@libvirt"                  /dev/mapper/cryptroot /mnt/var/lib/libvirt
mount -o "$BTRFS_OPTS,subvol=@flatpak"                  /dev/mapper/cryptroot /mnt/var/lib/flatpak
mount -o "noatime,subvol=@swap"                         /dev/mapper/cryptroot /mnt/swap
mount "$BOOTP" /mnt/boot
mount -o umask=0077 "$ESP" /mnt/efi
chattr +C /mnt/var/lib/libvirt            # no copy-on-write for VM disk images

RESUME_OFFSET=""
if [[ $ENABLE_HIBERNATE == yes ]]; then
    info "Creating ${SWAP_GIB} GiB swapfile ..."
    btrfs filesystem mkswapfile --size "${SWAP_GIB}g" --uuid clear /mnt/swap/swapfile
    RESUME_OFFSET=$(btrfs inspect-internal map-swapfile -r /mnt/swap/swapfile)
fi

# ----------------------------------------------------------------- pacstrap --
info "Ranking mirrors (max 2 min) ..."
timeout 120 reflector --latest 20 --protocol https --sort rate --save /etc/pacman.d/mirrorlist \
    || warn "reflector failed - using the existing mirrorlist"
sed -i 's/^#ParallelDownloads.*/ParallelDownloads = 8/' /etc/pacman.conf

PKGS=(
    # core
    base linux linux-lts linux-firmware btrfs-progs dosfstools e2fsprogs grub efibootmgr
    networkmanager sudo neovim man-db man-pages bash-completion git rsync curl wget htop
    pciutils usbutils lsof reflector zram-generator fwupd
    # security
    nftables iptables-nft apparmor audit arch-audit lynis snapper snap-pac
    # desktop (GNOME, Wayland)
    gnome-shell gnome-session gdm nautilus gnome-console gnome-control-center gnome-tweaks
    gnome-software gnome-keyring gnome-text-editor gnome-system-monitor gnome-disk-utility
    gnome-backgrounds xdg-desktop-portal xdg-desktop-portal-gnome xdg-user-dirs-gtk gvfs
    pipewire pipewire-pulse pipewire-alsa wireplumber noto-fonts noto-fonts-emoji
    power-profiles-daemon upower switcheroo-control
    # flatpak / containers / virtualisation
    flatpak podman buildah skopeo netavark aardvark-dns crun passt toolbox
    qemu-desktop libvirt virt-manager virt-viewer edk2-ovmf swtpm dnsmasq dmidecode
    # network zones
    tor wireguard-tools
)
[[ -n $UCODE ]] && PKGS+=("$UCODE")
[[ $HAS_NVIDIA == yes ]] && PKGS+=(nvidia-open nvidia-utils nvidia-settings)

info "Installing packages (this takes a while) ..."
pacstrap -K /mnt "${PKGS[@]}"

genfstab -U /mnt >> /mnt/etc/fstab
sed -i -E 's/subvolid=[0-9]+,//' /mnt/etc/fstab
if [[ $ENABLE_HIBERNATE == yes ]]; then
    echo '/swap/swapfile none swap defaults 0 0' >> /mnt/etc/fstab
fi
echo 'tmpfs /tmp tmpfs defaults,nosuid,nodev,noexec,mode=1777 0 0' >> /mnt/etc/fstab

CRYPT_UUID=$(cryptsetup luksUUID "$CRYPT")
FS_UUID=$(blkid -s UUID -o value /dev/mapper/cryptroot)

install -d -m700 /mnt/root
{
    printf 'HOST=%q\n'              "$HOST"
    printf 'USERNAME=%q\n'          "$USERNAME"
    printf 'USER_PASS=%q\n'         "$USER_PASS"
    printf 'TIMEZONE=%q\n'          "$TIMEZONE"
    printf 'KEYMAP=%q\n'            "$KEYMAP"
    printf 'LOCALE=%q\n'            "$LOCALE"
    printf 'CRYPT_UUID=%q\n'        "$CRYPT_UUID"
    printf 'FS_UUID=%q\n'           "$FS_UUID"
    printf 'RESUME_OFFSET=%q\n'     "$RESUME_OFFSET"
    printf 'ENABLE_HIBERNATE=%q\n'  "$ENABLE_HIBERNATE"
    printf 'HAS_NVIDIA=%q\n'        "$HAS_NVIDIA"
    printf 'FLATPAK_APPS=%q\n'      "$FLATPAK_APPS"
} > /mnt/root/install.env
chmod 600 /mnt/root/install.env

# ------------------------------------------------------ chroot configuration --
cat > /mnt/root/chroot-setup.sh <<'CHROOT_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
# shellcheck disable=SC1091
source /root/install.env

echo "[chroot] base system"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc
sed -i "s/^#\(${LOCALE} UTF-8\)/\1/" /etc/locale.gen
locale-gen
echo "LANG=$LOCALE"     > /etc/locale.conf
echo "KEYMAP=$KEYMAP"   > /etc/vconsole.conf
echo "$HOST"            > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1 localhost
::1       localhost
127.0.1.1 $HOST
EOF
sed -i 's/^#Color/Color/; s/^#ParallelDownloads.*/ParallelDownloads = 5/' /etc/pacman.conf

echo "[chroot] users"
useradd -m -G wheel -s /bin/bash "$USERNAME"
echo "$USERNAME:$USER_PASS" | chpasswd
passwd -l root
install -m440 /dev/stdin /etc/sudoers.d/10-wheel <<'EOF'
%wheel ALL=(ALL:ALL) ALL
Defaults use_pty
Defaults timestamp_timeout=5
EOF
usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$USERNAME"

echo "[chroot] initramfs"
sed -i 's/^HOOKS=.*/HOOKS=(base systemd autodetect modconf kms keyboard sd-vconsole block sd-encrypt filesystems)/' /etc/mkinitcpio.conf
mkinitcpio -P

cat > /etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
swap-priority = 100
EOF

echo "[chroot] GRUB (hidden unless last boot failed)"
CMDLINE_HARDEN="slab_nomerge init_on_alloc=1 init_on_free=1 page_alloc.shuffle=1 randomize_kstack_offset=on vsyscall=none debugfs=off lsm=landlock,yama,integrity,apparmor,bpf"
CMDLINE_NV=""
if [[ $HAS_NVIDIA == yes ]]; then
    CMDLINE_NV="nvidia_drm.modeset=1 nvidia_drm.fbdev=1 nvidia.NVreg_PreserveVideoMemoryAllocations=1 nvidia.NVreg_TemporaryFilePath=/var/tmp"
fi
CMDLINE_RESUME=""
if [[ $ENABLE_HIBERNATE == yes ]]; then
    CMDLINE_RESUME="resume=UUID=$FS_UUID resume_offset=$RESUME_OFFSET"
fi

cat > /etc/default/grub <<EOF
GRUB_DEFAULT=0
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
GRUB_DISTRIBUTOR="Arch"
GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=3 $CMDLINE_HARDEN $CMDLINE_NV"
GRUB_CMDLINE_LINUX="rd.luks.name=$CRYPT_UUID=cryptroot root=/dev/mapper/cryptroot rootflags=subvol=@ $CMDLINE_RESUME"
GRUB_PRELOAD_MODULES="part_gpt part_msdos"
GRUB_DISABLE_OS_PROBER=true
EOF

# Menu logic: boot_ok=1 (set by the OS after a good boot) -> hidden, else show menu.
cat > /etc/grub.d/01_autohide <<'AUTOHIDE'
#!/bin/sh
cat <<'EOF'
# --- show the menu only if the previous boot never reached userspace ---
load_env boot_ok
if [ "${boot_ok}" = "1" ]; then
  set timeout_style=hidden
  set timeout=0
else
  set timeout_style=menu
  set timeout=15
fi
set boot_ok=0
save_env boot_ok
EOF
AUTOHIDE
chmod +x /etc/grub.d/01_autohide

cat > /etc/systemd/system/grub-boot-ok.service <<'EOF'
[Unit]
Description=Mark this boot as successful (keeps the GRUB menu hidden)
RequiresMountsFor=/boot

[Service]
Type=oneshot
ExecStart=/usr/bin/grub-editenv /boot/grub/grubenv set boot_ok=1
EOF
cat > /etc/systemd/system/grub-boot-ok.timer <<'EOF'
[Unit]
Description=Mark boot successful 60s after startup

[Timer]
OnBootSec=60

[Install]
WantedBy=timers.target
EOF
# after resume-from-hibernate GRUB ran again (boot_ok=0) but the old session is alive
install -m755 /dev/stdin /usr/lib/systemd/system-sleep/grub-boot-ok <<'EOF'
#!/bin/sh
[ "$1" = "post" ] && /usr/bin/grub-editenv /boot/grub/grubenv set boot_ok=1
exit 0
EOF

mkdir -p /etc/pacman.d/hooks
cat > /etc/pacman.d/hooks/95-grub-reinstall.hook <<'EOF'
[Trigger]
Operation = Upgrade
Type = Package
Target = grub

[Action]
Description = Reinstalling GRUB and regenerating grub.cfg
When = PostTransaction
Exec = /bin/sh -c 'grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/boot --bootloader-id=ARCH --recheck && grub-mkconfig -o /boot/grub/grub.cfg'
EOF

grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/boot --bootloader-id=ARCH --recheck
grub-editenv /boot/grub/grubenv create
grub-mkconfig -o /boot/grub/grub.cfg

echo "[chroot] hardening"
cat > /etc/sysctl.d/99-hardening.conf <<'EOF'
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
kernel.yama.ptrace_scope = 1
kernel.kexec_load_disabled = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.ip_forward = 1
EOF

cat > /etc/modprobe.d/blacklist-rare.conf <<'EOF'
install dccp /bin/false
install sctp /bin/false
install rds /bin/false
install tipc /bin/false
install cramfs /bin/false
install freevxfs /bin/false
install jffs2 /bin/false
EOF

mkdir -p /etc/systemd/coredump.conf.d
printf '[Coredump]\nStorage=none\nProcessSizeMax=0\n' > /etc/systemd/coredump.conf.d/disable.conf
printf 'deny = 5\nunlock_time = 600\nfail_interval = 900\n' >> /etc/security/faillock.conf

# Host firewall: default-drop inbound; forwarding only for zones / libvirt / podman
cat > /etc/nftables.conf <<'EOF'
#!/usr/bin/nft -f
table inet filter
delete table inet filter
table inet filter {
  chain input {
    type filter hook input priority filter; policy drop;
    ct state invalid drop
    ct state established,related accept
    iifname "lo" accept
    meta l4proto ipv6-icmp accept
    ip protocol icmp icmp type { destination-unreachable, time-exceeded, parameter-problem } accept
    udp sport 67 udp dport 68 accept
    udp sport 547 udp dport 546 accept
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
    iifname { "up-*", "virbr*", "podman*" } accept
    oifname { "up-*", "virbr*", "podman*" } ct state established,related accept
  }
}
table ip zones_nat
delete table ip zones_nat
table ip zones_nat {
  chain post {
    type nat hook postrouting priority srcnat; policy accept;
    iifname "up-*" masquerade
  }
}
EOF

mkdir -p /etc/NetworkManager/conf.d /etc/systemd/resolved.conf.d
cat > /etc/NetworkManager/conf.d/20-privacy.conf <<'EOF'
[main]
dns=systemd-resolved

[device-mac-randomization]
wifi.scan-rand-mac-address=yes

[connection-privacy]
wifi.cloned-mac-address=stable
ethernet.cloned-mac-address=stable
ipv6.ip6-privacy=2

[keyfile]
unmanaged-devices=interface-name:br-*;interface-name:up-*;interface-name:cl-*;interface-name:v-*;interface-name:veth*;interface-name:podman*;interface-name:virbr*;interface-name:vnet*
EOF
printf '[Resolve]\nDNSOverTLS=opportunistic\n' > /etc/systemd/resolved.conf.d/10-dot.conf

echo "[chroot] network zones (sys-tor, optional sys-vpn)"
mkdir -p /etc/zones /etc/tor

cat > /etc/zones/sys-tor.nft <<'EOF'
table ip tor {
  chain pre {
    type nat hook prerouting priority dstnat;
    iifname "eth-cl" udp dport 53 redirect to :5353
    iifname "eth-cl" ip daddr 10.200.1.1 return
    iifname "eth-cl" tcp redirect to :9040
  }
  chain in {
    type filter hook input priority filter; policy drop;
    ct state established,related accept
    iifname "lo" accept
    iifname "eth-cl" udp dport 5353 accept
    iifname "eth-cl" tcp dport { 9040, 9050 } accept
  }
  chain fwd { type filter hook forward priority filter; policy drop; }
  chain out {
    type filter hook output priority filter; policy drop;
    ct state established,related accept
    oifname "lo" accept
    meta skuid "tor" accept
  }
}
EOF

cat > /etc/tor/sys-tor.conf <<'EOF'
DataDirectory /var/lib/tor-sys
ClientOnly 1
SocksPort 10.200.1.1:9050
TransPort 10.200.1.1:9040
DNSPort 10.200.1.1:5353
AutomapHostsOnResolve 1
VirtualAddrNetworkIPv4 10.192.0.0/10
EOF

cat > /usr/local/sbin/zones-up <<'EOF'
#!/bin/bash
set -euo pipefail
ip netns add sys-tor
ip -n sys-tor link set lo up
ip link add br-tor type bridge
ip link set br-tor up                       # the host gets NO IP on the bridge
ip link add up-tor type veth peer name eth-up netns sys-tor
ip addr add 10.201.1.1/30 dev up-tor
ip link set up-tor up
ip -n sys-tor addr add 10.201.1.2/30 dev eth-up
ip -n sys-tor link set eth-up up
ip -n sys-tor route add default via 10.201.1.1
ip link add cl-tor type veth peer name eth-cl netns sys-tor
ip link set cl-tor master br-tor up
ip -n sys-tor addr add 10.200.1.1/24 dev eth-cl
ip -n sys-tor link set eth-cl up
ip netns exec sys-tor sysctl -qw net.ipv6.conf.all.disable_ipv6=1
/usr/local/sbin/zone-app tor browse 11
EOF

cat > /usr/local/sbin/zones-down <<'EOF'
#!/bin/bash
for ns in $(ip netns list | awk '{print $1}' | grep -E '^(app-|sys-)' || true); do
    ip netns del "$ns" 2>/dev/null || true
done
for l in br-tor br-vpn up-tor cl-tor cl-vpn; do ip link del "$l" 2>/dev/null || true; done
rm -rf /etc/netns/app-* 2>/dev/null || true
exit 0
EOF

cat > /usr/local/sbin/zone-app <<'EOF'
#!/bin/bash
# usage: zone-app <tor|vpn> <name> <host-octet 2-250>
set -euo pipefail
Z=${1:?zone}; N=${2:?name}; O=${3:?octet}
[[ $N =~ ^[a-z0-9]{1,8}$ ]] || { echo "name: 1-8 chars a-z0-9" >&2; exit 1; }
case $Z in tor) P=10.200.1 ;; vpn) P=10.200.2 ;; *) echo "zone must be tor|vpn" >&2; exit 1 ;; esac
NS=app-$Z-$N
ip netns add "$NS"
ip link add "v-$Z$N" type veth peer name eth0 netns "$NS"
ip link set "v-$Z$N" master "br-$Z" up
bridge link set dev "v-$Z$N" isolated on    # apps in a zone cannot talk to each other
ip -n "$NS" link set lo up
ip -n "$NS" addr add "$P.$O/24" dev eth0
ip -n "$NS" link set eth0 up
ip -n "$NS" route add default via "$P.1"
ip netns exec "$NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
mkdir -p "/etc/netns/$NS"
echo "nameserver $P.1" > "/etc/netns/$NS/resolv.conf"
EOF

cat > /usr/local/sbin/zone-vpn-up <<'EOF'
#!/bin/bash
# Needs /etc/wireguard/sys-vpn.conf (a normal wg-quick config from your provider).
# The WireGuard UDP socket stays in the host netns, so sys-vpn has no uplink and cannot leak.
set -euo pipefail
CONF=/etc/wireguard/sys-vpn.conf
ADDR=$(awk -F' *= *' '/^Address/ {print $2; exit}' "$CONF" | cut -d, -f1 | cut -d/ -f1)
DNS=$(awk -F' *= *' '/^DNS/ {print $2; exit}' "$CONF" | cut -d, -f1)
DNS=${DNS:-9.9.9.9}
[[ -n $ADDR ]] || { echo "No Address= in $CONF" >&2; exit 1; }
ip netns add sys-vpn
ip link add br-vpn type bridge
ip link set br-vpn up
ip link add cl-vpn type veth peer name eth-cl netns sys-vpn
ip link set cl-vpn master br-vpn up
ip -n sys-vpn link set lo up
ip -n sys-vpn addr add 10.200.2.1/24 dev eth-cl
ip -n sys-vpn link set eth-cl up
ip link add wg-vpn type wireguard
ip link set wg-vpn netns sys-vpn
wg-quick strip sys-vpn | ip netns exec sys-vpn wg setconf wg-vpn /dev/stdin
ip -n sys-vpn addr add "$ADDR/32" dev wg-vpn
ip -n sys-vpn link set wg-vpn up
ip -n sys-vpn route add default dev wg-vpn
ip netns exec sys-vpn sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.disable_ipv6=1
ip netns exec sys-vpn nft -f - <<NFT
table ip vpn {
  chain pre {
    type nat hook prerouting priority dstnat;
    iifname "eth-cl" udp dport 53 dnat to $DNS
    iifname "eth-cl" tcp dport 53 dnat to $DNS
  }
  chain fwd {
    type filter hook forward priority filter; policy drop;
    iifname "eth-cl" oifname "wg-vpn" accept
    ct state established,related accept
  }
  chain post {
    type nat hook postrouting priority srcnat;
    oifname "wg-vpn" masquerade
  }
}
NFT
/usr/local/sbin/zone-app vpn main 11
EOF

# Launch a command inside an app zone as YOUR user (safe wrapper; no raw "ip netns exec" via sudo)
cat > /usr/local/sbin/in-zone <<'EOF'
#!/bin/bash
# usage: sudo in-zone app-tor-browse flatpak run org.mozilla.firefox
set -euo pipefail
NS=${1:?netns}; shift
[[ $NS =~ ^app-[a-z]+-[a-z0-9]+$ && -e /run/netns/$NS ]] || { echo "bad or missing zone: $NS" >&2; exit 1; }
U=${SUDO_UID:?run via sudo}; G=${SUDO_GID:?run via sudo}
H=$(getent passwd "$U" | cut -d: -f6)
exec /usr/bin/ip netns exec "$NS" /usr/bin/setpriv --reuid="$U" --regid="$G" --init-groups \
  /usr/bin/env -i HOME="$H" PATH=/usr/local/bin:/usr/bin XDG_RUNTIME_DIR="/run/user/$U" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$U/bus" WAYLAND_DISPLAY=wayland-0 \
  XDG_DATA_DIRS="/usr/local/share:/usr/share:/var/lib/flatpak/exports/share:$H/.local/share/flatpak/exports/share" "$@"
EOF
chmod 755 /usr/local/sbin/zones-up /usr/local/sbin/zones-down /usr/local/sbin/zone-app \
          /usr/local/sbin/zone-vpn-up /usr/local/sbin/in-zone
echo '%wheel ALL=(root) NOPASSWD: /usr/local/sbin/in-zone *' > /etc/sudoers.d/20-in-zone
chmod 440 /etc/sudoers.d/20-in-zone

cat > /etc/systemd/system/zones-net.service <<'EOF'
[Unit]
Description=Network zones (bridges, namespaces)
After=nftables.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/usr/local/sbin/zones-down
ExecStart=/usr/local/sbin/zones-up
ExecStop=/usr/local/sbin/zones-down
[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/sys-tor.service <<'EOF'
[Unit]
Description=sys-tor gateway (Tor inside its own network namespace)
Requires=zones-net.service
After=zones-net.service
[Service]
NetworkNamespacePath=/run/netns/sys-tor
ExecStartPre=+/usr/bin/nft -f /etc/zones/sys-tor.nft
ExecStart=/usr/bin/tor -f /etc/tor/sys-tor.conf
User=tor
StateDirectory=tor-sys
StateDirectoryMode=0700
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/zones-vpn.service <<'EOF'
[Unit]
Description=sys-vpn gateway (WireGuard inside its own namespace)
ConditionPathExists=/etc/wireguard/sys-vpn.conf
Requires=zones-net.service
After=zones-net.service network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/zone-vpn-up
[Install]
WantedBy=multi-user.target
EOF

echo "[chroot] first-boot job + helpers"
printf 'FLATPAK_APPS=%q\n' "$FLATPAK_APPS" > /etc/first-boot.conf
touch /var/lib/first-boot-pending

cat > /usr/local/sbin/first-boot.sh <<'FIRSTBOOT'
#!/usr/bin/env bash
set -uo pipefail
exec > >(tee -a /var/log/first-boot.log) 2>&1
# shellcheck disable=SC1091
source /etc/first-boot.conf
echo "== first boot: $(date) =="

# Snapper on the pre-created @snapshots subvolume
if [[ ! -e /etc/snapper/configs/root ]]; then
    umount /.snapshots 2>/dev/null || true
    rmdir /.snapshots 2>/dev/null || true
    if snapper -c root create-config /; then
        btrfs subvolume delete /.snapshots
        mkdir -p /.snapshots
        mount -a
        chmod 750 /.snapshots
        snapper -c root set-config TIMELINE_CREATE=yes TIMELINE_LIMIT_HOURLY=5 \
            TIMELINE_LIMIT_DAILY=7 TIMELINE_LIMIT_WEEKLY=2 TIMELINE_LIMIT_MONTHLY=0 TIMELINE_LIMIT_YEARLY=0
        systemctl enable --now snapper-timeline.timer snapper-cleanup.timer
    fi
fi

# libvirt default NAT network
if [[ -f /usr/share/libvirt/networks/default.xml ]] && ! virsh -c qemu:///system net-info default >/dev/null 2>&1; then
    virsh -c qemu:///system net-define /usr/share/libvirt/networks/default.xml \
        && virsh -c qemu:///system net-autostart default || true
fi

# Flatpak needs the network
ok=0
for _ in $(seq 1 24); do
    if curl -fsI https://dl.flathub.org >/dev/null 2>&1; then ok=1; break; fi
    sleep 5
done
if [[ $ok -ne 1 ]]; then
    echo "No network - Flatpak setup will retry on next boot."
    exit 0
fi
flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
for app in $FLATPAK_APPS; do
    flatpak install --system -y --noninteractive flathub "$app" || echo "FAILED: $app"
done
flatpak override --system --nofilesystem=host
flatpak override --system --env=ELECTRON_OZONE_PLATFORM_HINT=auto

rm -f /var/lib/first-boot-pending
systemctl disable first-boot.service
echo "== first boot done =="
FIRSTBOOT
chmod 755 /usr/local/sbin/first-boot.sh

cat > /etc/systemd/system/first-boot.service <<'EOF'
[Unit]
Description=One-time post-install setup (snapper, flatpak, libvirt)
ConditionPathExists=/var/lib/first-boot-pending
After=network-online.target libvirtd.socket
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/first-boot.sh
TimeoutStartSec=3600
[Install]
WantedBy=multi-user.target
EOF

cat > /usr/local/bin/setup-blackarch-toolbox <<'BAEOF'
#!/usr/bin/env bash
# Adds the BlackArch repo INSIDE a rootless Arch toolbox container (the host stays clean).
set -euo pipefail
[[ $EUID -ne 0 ]] || { echo "Run as your normal user, not root." >&2; exit 1; }
NAME=${1:-blackarch}
if ! toolbox list -c 2>/dev/null | grep -w "$NAME" >/dev/null; then
    toolbox create --image quay.io/toolbx/arch-toolbox:latest "$NAME"
fi
curl -fsSL https://blackarch.org/strap.sh -o "$HOME/strap.sh"
echo "SHA1 of the downloaded strap.sh:"; sha1sum "$HOME/strap.sh"
echo "Compare it with the value published on https://blackarch.org/downloads.html"
read -rp "Hash matches - install the BlackArch repo inside '$NAME'? [y/N] " a
[[ $a == [yY] ]] || exit 1
toolbox run -c "$NAME" sudo bash "$HOME/strap.sh"
echo "Done. Use it with:  toolbox enter $NAME   then   sudo pacman -S blackarch-<category>"
BAEOF
chmod 755 /usr/local/bin/setup-blackarch-toolbox

echo "[chroot] services"
UNITS=(NetworkManager systemd-resolved systemd-timesyncd nftables apparmor auditd gdm
       libvirtd.socket virtlogd.socket virtlockd.socket switcheroo-control
       power-profiles-daemon fstrim.timer grub-boot-ok.timer
       zones-net.service sys-tor.service zones-vpn.service first-boot.service)
if [[ $HAS_NVIDIA == yes ]]; then
    UNITS+=(nvidia-suspend.service nvidia-resume.service nvidia-hibernate.service)
fi
for u in "${UNITS[@]}"; do
    systemctl enable "$u" || echo "[warn] could not enable $u"
done

echo "[chroot] done"
CHROOT_EOF
chmod 700 /mnt/root/chroot-setup.sh

info "Configuring the new system (chroot) ..."
arch-chroot /mnt /root/chroot-setup.sh

# ----------------------------------------------------------------- finishing --
shred -u /mnt/root/install.env /mnt/root/chroot-setup.sh
ln -sf ../run/systemd/resolve/stub-resolv.conf /mnt/etc/resolv.conf
sync
umount -R /mnt
cryptsetup close cryptroot

cat <<EOF

${C_GRN}Installation finished.${C_RST}
  1. Remove the USB stick and reboot.
  2. First boot shows the GRUB menu once (no successful boot recorded yet) - pick the default.
     After a good boot (60 s) the menu stays hidden. A failed boot brings it back automatically.
  3. Log in as '$USERNAME'; first-boot setup (snapper, Flatpak apps) runs in the background:
       journalctl -u first-boot -f      (log: /var/log/first-boot.log)
  4. BlackArch (inside a container):  setup-blackarch-toolbox
  5. Tor zone check:  sudo in-zone app-tor-browse curl -s https://check.torproject.org/api/ip
  6. Force the GRUB menu next boot:  sudo grub-editenv /boot/grub/grubenv set boot_ok=0
EOF
