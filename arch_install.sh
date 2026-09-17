#!/bin/bash
# Arch Linux Automated Install Script
# IMPORTANT: Review and customize variables before running!

set -e

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <disk_device>"
    echo "Example: $0 /dev/sda OR $0 /dev/nvme0n1"
    exit 1
fi

DISK=$1

echo "========================================================================"
echo "WARNING: This script will WIPE AND REPARTITION $DISK!"
echo "All data on this drive will be LOST PERMANENTLY."
echo "========================================================================"
read -p "Are you absolutely sure you want to continue? (type 'yes' to confirm): " confirm
if [ "$confirm" != "yes" ]; then
    echo "Installation aborted."
    exit 1
fi

if [ -n "$USER_NAME" ]; then
    NEW_USER="$USER_NAME"
    echo "Using username from environment variable USER_NAME: $NEW_USER"
else
    read -p "Enter the username for the new regular user: " NEW_USER
    if [ -z "$NEW_USER" ]; then
        echo "Username cannot be empty. Aborting."
        exit 1
    fi
fi

# --- CONFIGURATION ---
HOSTNAME="archlinux"
ROOT_PASSWORD="password" # CHANGE THIS IMMEDIATELY AFTER INSTALL
USER_PASSWORD="password" # CHANGE THIS IMMEDIATELY AFTER INSTALL
TIMEZONE="UTC" # E.g., "America/New_York"
# ---------------------

echo "--> Updating system clock..."
timedatectl set-ntp true

echo "--> Partitioning disk ($DISK)..."
# Wipe the disk
sgdisk -Z $DISK
# Create new GPT partition table
sgdisk -a 2048 -o $DISK

# Partitions:
# 1. 512MB EFI System Partition
# 2. 4GB Swap
# 3. Remaining space for Root (ext4)
sgdisk -n 1:0:+512M -t 1:ef00 $DISK
sgdisk -n 2:0:+4G -t 2:8200 $DISK
sgdisk -n 3:0:0 -t 3:8300 $DISK

partprobe $DISK
sleep 2

# Determine partition names
if [[ $DISK == *"nvme"* ]] || [[ $DISK == *"mmcblk"* ]]; then
    PART_EFI="${DISK}p1"
    PART_SWAP="${DISK}p2"
    PART_ROOT="${DISK}p3"
else
    PART_EFI="${DISK}1"
    PART_SWAP="${DISK}2"
    PART_ROOT="${DISK}3"
fi

echo "--> Formatting partitions..."
mkfs.fat -F32 $PART_EFI
mkswap $PART_SWAP
swapon $PART_SWAP
mkfs.ext4 -F $PART_ROOT

echo "--> Mounting file systems..."
mount $PART_ROOT /mnt
mkdir -p /mnt/boot
mount $PART_EFI /mnt/boot

echo "--> Installing base system and requested packages (this may take a while)..."
pacstrap /mnt base linux linux-headers linux-firmware nano sudo grub efibootmgr macchanger netctl wpa_supplicant dialog \
    podman incus qemu-full libvirt virt-manager edk2-ovmf dnsmasq iptables-nft \
    amd-ucode nvidia nvidia-utils sway swaybg swaylock swayidle waybar wl-clipboard foot wofi ttf-dejavu xorg-xwayland qt5-wayland qt6-wayland \
    yazi btop ncdu neovim tmux fzf ripgrep fd bat eza greetd greetd-tuigreet

echo "--> Generating fstab..."
genfstab -U /mnt >> /mnt/etc/fstab

echo "--> Configuring system in chroot..."
arch-chroot /mnt /bin/bash <<EOF
set -e

# Timezone
ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
hwclock --systohc

# Localization
echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

# Network
echo "$HOSTNAME" > /etc/hostname
cat <<HOSTS > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOSTNAME.localdomain $HOSTNAME
HOSTS

# Macchanger Systemd Service for boot-time MAC randomization
cat <<'MACCHANGER_SVC' > /etc/systemd/system/macchanger@.service
[Unit]
Description=macchanger on %I
Wants=network-pre.target
Before=network-pre.target
BindsTo=sys-subsystem-net-devices-%i.device
After=sys-subsystem-net-devices-%i.device

[Service]
ExecStart=/usr/bin/macchanger -A %I
Type=oneshot

[Install]
WantedBy=multi-user.target
MACCHANGER_SVC

# Enable macchanger to trigger automatically when network interfaces are added
cat <<'UDEV_RULES' > /etc/udev/rules.d/99-macchanger.rules
ACTION=="add", SUBSYSTEM=="net", KERNEL=="en*|wl*", RUN+="/usr/bin/systemctl start macchanger@%k.service"
UDEV_RULES

# Enable networking services
# netctl handles profiles instead of daemons, so no network daemon is enabled at boot here

# Root password
echo "root:$ROOT_PASSWORD" | chpasswd

# Setup regular user
# Add to wheel for sudo, kvm & libvirt for VM management, incus-admin for Incus containers
useradd -m -G wheel,kvm,libvirt,incus-admin -s /bin/bash "$NEW_USER"
echo "$NEW_USER:$USER_PASSWORD" | chpasswd

# Configure greetd and tuigreet
cat <<'SWAY_WRAPPER' > /usr/local/bin/sway-run
#!/bin/bash
export WLR_NO_HARDWARE_CURSORS=1
export MOZ_ENABLE_WAYLAND=1
export QT_QPA_PLATFORM="wayland;xcb"
export XDG_CURRENT_DESKTOP=sway
export XDG_SESSION_DESKTOP=sway
exec sway --unsupported-gpu
SWAY_WRAPPER
chmod +x /usr/local/bin/sway-run

cat <<EOF > /etc/greetd/config.toml
[terminal]
vt = 1

[default_session]
command = "tuigreet --time --remember --remember-session --user-menu --cmd /usr/local/bin/sway-run"
user = "greeter"
EOF

# Pre-select the new user in tuigreet
mkdir -p /var/cache/tuigreet
echo "$NEW_USER" > /var/cache/tuigreet/lastuser
chown -R greeter:greeter /var/cache/tuigreet
chmod -R 755 /var/cache/tuigreet

# Enable greetd service
systemctl enable greetd

# Enable sudo for wheel group
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# Enable virtualization services
systemctl enable libvirtd
systemctl enable incus

# NVIDIA early modesetting and DRM
sed -i 's/^MODULES=()/MODULES=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)/' /etc/mkinitcpio.conf
mkinitcpio -P
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="/GRUB_CMDLINE_LINUX_DEFAULT="nvidia_drm.modeset=1 /' /etc/default/grub

# Bootloader (GRUB)
grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB
grub-mkconfig -o /boot/grub/grub.cfg
EOF

echo "========================================================================"
echo "Installation complete!"
echo "User '$NEW_USER' has been created and granted access to Podman, Incus, and KVM/Libvirt."
echo "Default passwords for root and $NEW_USER are set to 'password'."
echo "Please run the following commands to finish:"
echo "1. umount -R /mnt"
echo "2. reboot"
echo "Don't forget to remove the installation media."
echo "========================================================================"
