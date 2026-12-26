#!/usr/bin/env bash
set -euo pipefail

bail() { echo "ERROR: $*" >&2; exit 1; }
ask() { local prompt="$1"; read -r -p "$prompt" REPLY && echo "$REPLY"; }
confirm() { read -r -p "$1 [y/N]: " ans; [[ "${ans,,}" == "y" ]]; }

MNT="/mnt/chimera"

cleanup_secrets() {
  rm -f "$MNT/root/.install_vars" 2>/dev/null || true
}
trap cleanup_secrets EXIT

# Minimum tools required on the Chimera live ISO
for c in parted mkfs.ext4 mkfs.btrfs mkfs.vfat mkswap swapon lsblk blkid sed awk mount umount chimera-bootstrap chimera-chroot; do
  if ! command -v "$c" >/dev/null 2>&1; then
    echo "Missing tool: $c. Install it in the live environment first (e.g. 'apk add bash parted dosfstools btrfs-progs')."
    bail "Insufficient tools."
  fi
done

[[ $EUID -eq 0 ]] || bail "Run as root from the Chimera live environment"

echo "=== Chimera Linux Installer (x86_64 / dinit + i3) ==="

# --- User inputs ---
BOOT_TYPE=""
while [[ -z "$BOOT_TYPE" ]]; do
  bt=$(ask "Boot type? (uefi/bios): ")
  case "${bt,,}" in
    uefi|bios) BOOT_TYPE="${bt,,}" ;;
    *) echo "Choose 'uefi' or 'bios'" ;;
  esac
done

REMOVABLE_BOOT="n"
if [[ "$BOOT_TYPE" == "uefi" ]]; then
  if confirm "Installing to an external/removable drive? (adds --removable to grub-install)"; then
    REMOVABLE_BOOT="y"
  fi
fi

FS_TYPE=""
while [[ -z "$FS_TYPE" ]]; do
  fs=$(ask "Filesystem for root (ext4/btrfs): ")
  case "${fs,,}" in
    ext4|btrfs) FS_TYPE="${fs,,}" ;;
    *) echo "Choose 'ext4' or 'btrfs'" ;;
  esac
done

LOGIN_MGR=""
while [[ -z "$LOGIN_MGR" ]]; do
  lm=$(ask "Login method? (startx/greetd) [startx]: ")
  lm=${lm:-startx}
  case "${lm,,}" in
    startx|greetd) LOGIN_MGR="${lm,,}" ;;
    *) echo "Choose 'startx' (TTY + ~/.xinitrc) or 'greetd' (tuigreet TUI login)" ;;
  esac
done

# --- Optional i3 starter config generator ---
GEN_I3_CFG="n"
I3_MOD="Mod4"
I3_ACCENT="#89b4fa"

if confirm "Auto-generate a starter ~/.config/i3/config?"; then
  GEN_I3_CFG="y"

  mod_choice=""
  while [[ -z "$mod_choice" ]]; do
    mc=$(ask "i3 Mod key? (super/alt) [super]: ")
    mc=${mc:-super}
    case "${mc,,}" in
      super|win|mod4) mod_choice="Mod4" ;;
      alt|mod1)       mod_choice="Mod1" ;;
      *) echo "Choose 'super' (Mod4) or 'alt' (Mod1)" ;;
    esac
  done
  I3_MOD="$mod_choice"

  echo "Accent color presets: blue, purple, green, red, orange, pink, cyan, yellow"
  accent_choice=""
  while [[ -z "$accent_choice" ]]; do
    ac=$(ask "Accent color (preset name or #RRGGBB hex) [blue]: ")
    ac=${ac:-blue}
    case "${ac,,}" in
      blue)   accent_choice="#89b4fa" ;;
      purple) accent_choice="#cba6f7" ;;
      green)  accent_choice="#a6e3a1" ;;
      red)    accent_choice="#f38ba8" ;;
      orange) accent_choice="#fab387" ;;
      pink)   accent_choice="#f5c2e7" ;;
      cyan)   accent_choice="#94e2d5" ;;
      yellow) accent_choice="#f9e2af" ;;
      *)
        clean_hex="${ac#\#}"
        if [[ "$clean_hex" =~ ^[0-9a-fA-F]{6}$ ]]; then
          accent_choice="#${clean_hex,,}"
        else
          echo "Invalid color. Enter a preset name or a 6-digit hex code (e.g. #cba6f7)."
        fi
        ;;
    esac
  done
  I3_ACCENT="$accent_choice"
fi

lsblk -d -o NAME,SIZE,MODEL,TRAN
echo
DISK=$(ask "Target disk (e.g. /dev/sda, /dev/nvme0n1): ")
[[ -b "$DISK" ]] || bail "Invalid disk: $DISK"
confirm "ALL data on $DISK will be erased! Continue?" || bail "Cancelled"

if [[ "$BOOT_TYPE" == "uefi" ]]; then
  echo "Note: SWAP will use all remaining disk space after EFI (1GB) and ROOT"
else
  echo "Note: SWAP will use all remaining disk space after ROOT"
fi

ROOT_GB=""
while [[ ! "$ROOT_GB" =~ ^[0-9]+$ ]] || [[ "$ROOT_GB" -lt 8 ]]; do
  ROOT_GB=$(ask "Root size in GB (min 8, remaining space will be SWAP): ")
done

TIMEZONE=$(ask "Timezone (e.g. Australia/Perth, UTC) [Australia/Perth]: ")
TIMEZONE=${TIMEZONE:-Australia/Perth}
HOSTNAME=$(ask "Hostname: ")
USERNAME=$(ask "Username: ")

echo "Enter password for root:"
read -r -s ROOT_PASS
echo
echo "Enter password for user '$USERNAME':"
read -r -s USER_PASS
echo

GPU=$(ask "Primary GPU (amd/intel/nvidia/modesetting) [modesetting]: ")
GPU=${GPU,,}
GPU=${GPU:-modesetting}
if [[ "$GPU" == "nvidia" ]]; then
  echo "NOTE: Chimera uses musl libc, so proprietary NVIDIA drivers are not supported."
  echo "      The script will install open-source Mesa/Nouveau drivers instead."
fi

echo
echo "Summary:"
echo "  Disk:        $DISK"
echo "  Boot:        $BOOT_TYPE (removable: $REMOVABLE_BOOT)"
echo "  FS root:     $FS_TYPE"
echo "  Session:     i3 ($LOGIN_MGR)"
if [[ "$GEN_I3_CFG" == "y" ]]; then
  echo "  i3 Config:   auto-generated (Mod: $I3_MOD, Accent: $I3_ACCENT)"
else
  echo "  i3 Config:   default (i3-config-wizard on first login)"
fi
echo "  Root size:   ${ROOT_GB}GB, Swap: remaining space"
echo "  Timezone:    $TIMEZONE"
echo "  Hostname:    $HOSTNAME, User: $USERNAME"
echo "  GPU:         $GPU"
confirm "Continue with these values?" || bail "Cancelled by user"

# --- Partitioning ---
echo ">> Partitioning $DISK ..."
swapoff -a 2>/dev/null || true
umount -R "$MNT" 2>/dev/null || true

if [[ "$BOOT_TYPE" == "uefi" ]]; then
  parted -s "$DISK" mklabel gpt
  parted -s "$DISK" mkpart EFI fat32 1MiB 1025MiB
  parted -s "$DISK" set 1 esp on
  start_root=1025MiB
  end_root=$((1025 + ROOT_GB * 1024))MiB
  parted -s "$DISK" mkpart ROOT "$FS_TYPE" "$start_root" "$end_root"
  parted -s "$DISK" mkpart SWAP linux-swap "$end_root" 100%
  if [[ "$DISK" == *"nvme"* || "$DISK" == *"mmcblk"* || "$DISK" == *"loop"* ]]; then
    PEFI="${DISK}p1"; PROOT="${DISK}p2"; PSWAP="${DISK}p3"
  else
    PEFI="${DISK}1"; PROOT="${DISK}2"; PSWAP="${DISK}3"
  fi
else
  parted -s "$DISK" mklabel msdos
  start_root=1MiB
  end_root=$((1 + ROOT_GB * 1024))MiB
  parted -s "$DISK" mkpart primary "$FS_TYPE" "$start_root" "$end_root"
  parted -s "$DISK" set 1 boot on
  parted -s "$DISK" mkpart primary linux-swap "$end_root" 100%
  if [[ "$DISK" == *"nvme"* || "$DISK" == *"mmcblk"* || "$DISK" == *"loop"* ]]; then
    PROOT="${DISK}p1"; PSWAP="${DISK}p2"
  else
    PROOT="${DISK}1"; PSWAP="${DISK}2"
  fi
fi

# Wait for kernel/udev to register new partition nodes
command -v partprobe >/dev/null 2>&1 && partprobe "$DISK" || true
command -v udevadm >/dev/null 2>&1 && udevadm settle || sleep 2

# --- Formatting ---
echo ">> Formatting filesystems ..."
mkdir -p "$MNT"

if [[ "$FS_TYPE" == "ext4" ]]; then
  mkfs.ext4 -F "$PROOT"
else
  mkfs.btrfs -f "$PROOT"
  mount "$PROOT" "$MNT" || bail "Error mounting $PROOT to create subvolumes"
  for sub in @ @home @var @tmp @snapshots; do
    btrfs subvolume create "$MNT/$sub" || bail "Failed creating subvolume $sub"
  done
  umount "$MNT"
fi

mkswap "$PSWAP"
swapon "$PSWAP"

if [[ "$BOOT_TYPE" == "uefi" ]]; then
  mkfs.vfat -F32 "$PEFI"
fi

# --- Mount target ---
echo ">> Mounting target filesystems ..."
if [[ "$FS_TYPE" == "ext4" ]]; then
  mount "$PROOT" "$MNT" || bail "Error mounting $PROOT"
else
  mount -o subvol=@,compress=zstd,noatime "$PROOT" "$MNT" || bail "Error mounting @ subvolume"
  mkdir -p "$MNT"/{home,var,tmp,.snapshots}
  mount -o subvol=@home,compress=zstd,noatime "$PROOT" "$MNT/home"
  mount -o subvol=@var,compress=zstd,noatime "$PROOT" "$MNT/var"
  mount -o subvol=@tmp,compress=zstd,noatime "$PROOT" "$MNT/tmp"
  mount -o subvol=@snapshots,compress=zstd,noatime "$PROOT" "$MNT/.snapshots"
fi

if [[ "$BOOT_TYPE" == "uefi" ]]; then
  mkdir -p "$MNT/boot/efi"
  mount "$PEFI" "$MNT/boot/efi"
fi

# --- Bootstrap Chimera base system ---
echo ">> Bootstrapping Chimera Linux (base-full) into $MNT ..."
if ! chimera-bootstrap "$MNT"; then
  echo "Network bootstrap failed, trying local live ISO repository (-l)..."
  chimera-bootstrap -l "$MNT" || bail "chimera-bootstrap failed"
fi

# --- Gather UUIDs before chroot ---
ROOT_UUID=$(blkid -s UUID -o value "$PROOT" 2>/dev/null || echo "")
SWAP_UUID=$(blkid -s UUID -o value "$PSWAP" 2>/dev/null || echo "")
EFI_UUID=""
[[ "$BOOT_TYPE" == "uefi" ]] && EFI_UUID=$(blkid -s UUID -o value "$PEFI" 2>/dev/null || echo "")

# --- Pass variables securely to chroot ---
mkdir -p "$MNT/root"
VARS_FILE="$MNT/root/.install_vars"
umask 077
cat > "$VARS_FILE" <<EOF
BOOT_TYPE=$(printf '%q' "$BOOT_TYPE")
REMOVABLE_BOOT=$(printf '%q' "$REMOVABLE_BOOT")
FS_TYPE=$(printf '%q' "$FS_TYPE")
LOGIN_MGR=$(printf '%q' "$LOGIN_MGR")
GEN_I3_CFG=$(printf '%q' "$GEN_I3_CFG")
I3_MOD=$(printf '%q' "$I3_MOD")
I3_ACCENT=$(printf '%q' "$I3_ACCENT")
TIMEZONE=$(printf '%q' "$TIMEZONE")
HOSTNAME=$(printf '%q' "$HOSTNAME")
USERNAME=$(printf '%q' "$USERNAME")
ROOT_PASS=$(printf '%q' "$ROOT_PASS")
USER_PASS=$(printf '%q' "$USER_PASS")
GPU=$(printf '%q' "$GPU")
ROOT_DEV=$(printf '%q' "$PROOT")
SWAP_DEV=$(printf '%q' "$PSWAP")
DISK_DEV=$(printf '%q' "$DISK")
ROOT_UUID=$(printf '%q' "$ROOT_UUID")
SWAP_UUID=$(printf '%q' "$SWAP_UUID")
EFI_DEV=$(printf '%q' "${PEFI:-}")
EFI_UUID=$(printf '%q' "$EFI_UUID")
EOF
umask 022

# --- Script that runs inside chimera-chroot ---
cat > "$MNT/root/install_in_chroot.sh" <<'CHROOT_EOF'
#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source /root/.install_vars

# Enable a dinit service offline inside chroot
enable_svc() {
  local svc="$1"
  if [[ -e "/etc/dinit.d/$svc" || -e "/usr/lib/dinit.d/$svc" ]]; then
    dinitctl enable --offline "$svc" 2>/dev/null || ln -sf "../$svc" "/etc/dinit.d/boot.d/$svc"
    echo "✓ Enabled dinit service: $svc"
  else
    echo "Warning: dinit service '$svc' not found, skipping"
  fi
}

# Install optional packages non-interactively without aborting on missing names
apk_try() {
  for pkg in "$@"; do
    echo ">> Installing $pkg ..."
    apk add --no-interactive "$pkg" || echo "Warning: could not install $pkg (skipping)"
  done
}

verify_kernel() {
  if ls /boot/vmlinuz* >/dev/null 2>&1; then
    echo "✓ Kernel found: $(ls /boot/vmlinuz* | head -n1)"
  else
    echo "ERROR: Kernel not found in /boot"
    return 1
  fi

  if ls /boot/initrd.img* >/dev/null 2>&1 || ls /boot/initramfs* >/dev/null 2>&1; then
    local initrd
    initrd=$(ls /boot/initrd.img* /boot/initramfs* 2>/dev/null | head -n1)
    echo "✓ Initramfs found: $initrd"
  else
    echo "ERROR: Initramfs not found in /boot"
    return 1
  fi
  return 0
}

verify_and_fix_grub() {
  local max_attempts=3
  local attempt=1

  while [[ $attempt -le $max_attempts ]]; do
    if [[ "$BOOT_TYPE" == "uefi" ]]; then
      if [[ -n "$EFI_DEV" && -b "$EFI_DEV" ]] && ! mountpoint -q /boot/efi; then
        mount "$EFI_DEV" /boot/efi || return 1
      fi

      local grub_args=(--target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=Chimera --recheck)
      [[ "$REMOVABLE_BOOT" == "y" ]] && grub_args+=(--removable)

      grub-install "${grub_args[@]}" || {
        echo "Attempt $attempt/$max_attempts: grub-install failed, retrying..."
        attempt=$((attempt + 1))
        continue
      }
    else
      grub-install --target=i386-pc "$DISK_DEV" || {
        echo "Attempt $attempt/$max_attempts: grub-install failed, retrying..."
        attempt=$((attempt + 1))
        continue
      }
    fi

    if command -v update-grub >/dev/null 2>&1; then
      update-grub || {
        attempt=$((attempt + 1))
        continue
      }
    else
      grub-mkconfig -o /boot/grub/grub.cfg || {
        attempt=$((attempt + 1))
        continue
      }
    fi

    if [[ -f /boot/grub/grub.cfg ]] && grep -q "menuentry" /boot/grub/grub.cfg 2>/dev/null; then
      echo "✓ GRUB configured correctly"
      return 0
    fi

    attempt=$((attempt + 1))
  done

  echo "ERROR: Could not configure GRUB after $max_attempts attempts"
  return 1
}

generate_i3_config() {
  local user_home="$1"
  local user_name="$2"
  local mod_key="$3"
  local accent_hex="$4"

  mkdir -p "$user_home/.config/i3"

  cat > "$user_home/.config/i3/config" <<'I3CFG_EOF'
# Auto-generated starter i3 config
set $mod __I3_MOD__

# Palette (built around your chosen accent color)
set $accent  __I3_ACCENT__
set $bg      #18181b
set $bg_alt  #27272a
set $fg      #f4f4f5
set $muted   #71717a
set $urgent  #ef4444

font pango:DejaVu Sans Mono 10

# Borders & gaps
default_border pixel 2
default_floating_border pixel 2
gaps inner 6
gaps outer 4
smart_borders on

# Window colors:        border   bg       text    indicator child_border
client.focused          $accent  $bg_alt  $fg     $accent   $accent
client.focused_inactive $bg_alt  $bg      $muted  $bg_alt   $bg_alt
client.unfocused        $bg      $bg      $muted  $bg       $bg
client.urgent           $urgent  $urgent  $fg     $urgent   $urgent
client.placeholder      $bg      $bg      $fg     $bg       $bg
client.background       $bg

# Drag floating windows with $mod + left click
floating_modifier $mod

# Core apps
bindsym $mod+Return exec --no-startup-id kitty
bindsym $mod+d exec --no-startup-id sh -c 'rofi -show drun || dmenu_run -nb "#18181b" -nf "#f4f4f5" -sb "__I3_ACCENT__" -sf "#18181b"'
bindsym $mod+Shift+q kill
bindsym $mod+Shift+x exec --no-startup-id i3lock -c 18181b

# Screenshots (region -> clipboard)
bindsym Print exec --no-startup-id sh -c 'maim -s | xclip -selection clipboard -t image/png'

# Audio (PipeWire / WirePlumber) & Brightness
bindsym XF86AudioRaiseVolume exec --no-startup-id wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 5%+
bindsym XF86AudioLowerVolume exec --no-startup-id wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-
bindsym XF86AudioMute        exec --no-startup-id wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle
bindsym XF86MonBrightnessUp   exec --no-startup-id brightnessctl set +5%
bindsym XF86MonBrightnessDown exec --no-startup-id brightnessctl set 5%-

# Focus (vim keys + arrows)
bindsym $mod+h focus left
bindsym $mod+j focus down
bindsym $mod+k focus up
bindsym $mod+l focus right
bindsym $mod+Left  focus left
bindsym $mod+Down  focus down
bindsym $mod+Up    focus up
bindsym $mod+Right focus right

# Move windows
bindsym $mod+Shift+h move left
bindsym $mod+Shift+j move down
bindsym $mod+Shift+k move up
bindsym $mod+Shift+l move right
bindsym $mod+Shift+Left  move left
bindsym $mod+Shift+Down  move down
bindsym $mod+Shift+Up    move up
bindsym $mod+Shift+Right move right

# Splits & layouts
bindsym $mod+b split h
bindsym $mod+v split v
bindsym $mod+f fullscreen toggle
bindsym $mod+s layout stacking
bindsym $mod+w layout tabbed
bindsym $mod+e layout toggle split
bindsym $mod+Shift+space floating toggle
bindsym $mod+space focus mode_toggle

# Workspaces
set $ws1 "1"
set $ws2 "2"
set $ws3 "3"
set $ws4 "4"
set $ws5 "5"
set $ws6 "6"
set $ws7 "7"
set $ws8 "8"
set $ws9 "9"
set $ws10 "10"

bindsym $mod+1 workspace number $ws1
bindsym $mod+2 workspace number $ws2
bindsym $mod+3 workspace number $ws3
bindsym $mod+4 workspace number $ws4
bindsym $mod+5 workspace number $ws5
bindsym $mod+6 workspace number $ws6
bindsym $mod+7 workspace number $ws7
bindsym $mod+8 workspace number $ws8
bindsym $mod+9 workspace number $ws9
bindsym $mod+0 workspace number $ws10

bindsym $mod+Shift+1 move container to workspace number $ws1
bindsym $mod+Shift+2 move container to workspace number $ws2
bindsym $mod+Shift+3 move container to workspace number $ws3
bindsym $mod+Shift+4 move container to workspace number $ws4
bindsym $mod+Shift+5 move container to workspace number $ws5
bindsym $mod+Shift+6 move container to workspace number $ws6
bindsym $mod+Shift+7 move container to workspace number $ws7
bindsym $mod+Shift+8 move container to workspace number $ws8
bindsym $mod+Shift+9 move container to workspace number $ws9
bindsym $mod+Shift+0 move container to workspace number $ws10

# Resize mode
mode "resize" {
  bindsym h resize shrink width 10 px or 5 ppt
  bindsym j resize grow height 10 px or 5 ppt
  bindsym k resize shrink height 10 px or 5 ppt
  bindsym l resize grow width 10 px or 5 ppt
  bindsym Left  resize shrink width 10 px or 5 ppt
  bindsym Down  resize grow height 10 px or 5 ppt
  bindsym Up    resize shrink height 10 px or 5 ppt
  bindsym Right resize grow width 10 px or 5 ppt
  bindsym Return mode "default"
  bindsym Escape mode "default"
  bindsym $mod+r mode "default"
}
bindsym $mod+r mode "resize"

# Reload, restart, exit
bindsym $mod+Shift+c reload
bindsym $mod+Shift+r restart
bindsym $mod+Shift+e exec "i3-nagbar -t warning -m 'Exit i3?' -B 'Yes, exit' 'i3-msg exit'"

# Status bar themed around $accent
bar {
  status_command i3status
  position top
  colors {
    background $bg
    statusline $fg
    separator  $muted

    # class            border   bg       text
    focused_workspace  $accent  $bg_alt  $accent
    active_workspace   $bg_alt  $bg_alt  $fg
    inactive_workspace $bg      $bg      $muted
    urgent_workspace   $urgent  $urgent  $fg
  }
}
I3CFG_EOF

  sed -i \
    -e "s|__I3_MOD__|${mod_key}|g" \
    -e "s|__I3_ACCENT__|${accent_hex}|g" \
    "$user_home/.config/i3/config"

  chown -R "$user_name:$user_name" "$user_home/.config"
  echo "✓ Generated $user_home/.config/i3/config (Mod=$mod_key, Accent=$accent_hex)"
}

# --- Base system configuration ---
echo ">> Enabling user repo (required for i3) and updating packages..."
apk update
apk add --no-interactive chimera-repo-user
apk update
apk upgrade --no-interactive --available

echo "$HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
127.0.1.1   $HOSTNAME
::1         localhost
EOF

if [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then
  ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
else
  echo "Warning: Timezone $TIMEZONE not found, falling back to UTC"
  ln -sf /usr/share/zoneinfo/UTC /etc/localtime
fi

echo 'LANG=C.UTF-8' > /etc/locale.conf

# --- Generate /etc/fstab BEFORE initramfs & GRUB ---
echo ">> Generating /etc/fstab..."
cat > /etc/fstab <<EOF
# <fs>      <mountpoint>  <type>  <opts>                          <dump/pass>
EOF

ROOT_SPEC="${ROOT_UUID:+UUID=$ROOT_UUID}"
ROOT_SPEC="${ROOT_SPEC:-$ROOT_DEV}"

if [[ "$FS_TYPE" == "btrfs" ]]; then
  cat >> /etc/fstab <<EOF
$ROOT_SPEC  /              btrfs  subvol=@,compress=zstd,noatime           0 1
$ROOT_SPEC  /home          btrfs  subvol=@home,compress=zstd,noatime       0 2
$ROOT_SPEC  /var           btrfs  subvol=@var,compress=zstd,noatime        0 2
$ROOT_SPEC  /tmp           btrfs  subvol=@tmp,compress=zstd,noatime        0 2
$ROOT_SPEC  /.snapshots    btrfs  subvol=@snapshots,compress=zstd,noatime  0 2
EOF
else
  echo "$ROOT_SPEC  /              ext4   noatime                         0 1" >> /etc/fstab
fi

if [[ "$BOOT_TYPE" == "uefi" ]]; then
  EFI_SPEC="${EFI_UUID:+UUID=$EFI_UUID}"
  EFI_SPEC="${EFI_SPEC:-$EFI_DEV}"
  echo "$EFI_SPEC  /boot/efi      vfat   defaults,noatime                0 2" >> /etc/fstab
fi

SWAP_SPEC="${SWAP_UUID:+UUID=$SWAP_UUID}"
SWAP_SPEC="${SWAP_SPEC:-$SWAP_DEV}"
echo "$SWAP_SPEC  none           swap   sw                              0 0" >> /etc/fstab

echo "✓ /etc/fstab generated:"
cat /etc/fstab

# ============================================================
# PHASE 1: INSTALL AND VERIFY KERNEL + INITRAMFS + GRUB
# ============================================================
echo ""
echo "=========================================="
echo "PHASE 1: Installing Kernel, Firmware & GRUB"
echo "=========================================="

if [[ "$BOOT_TYPE" == "uefi" ]]; then
  mkdir -p /boot/efi /sys/firmware/efi/efivars
  mountpoint -q /boot/efi || mount "$EFI_DEV" /boot/efi || true
  mountpoint -q /sys/firmware/efi/efivars || mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
fi

[[ "$FS_TYPE" == "btrfs" ]] && apk add --no-interactive btrfs-progs

apk add --no-interactive linux-lts
apk_try firmware-linux ucode-amd ucode-intel

echo ">> Generating initramfs..."
update-initramfs -c -k all

if ! verify_kernel; then
  echo "CRITICAL ERROR: Kernel/initramfs verification failed. Aborting."
  exit 1
fi

if [[ "$BOOT_TYPE" == "uefi" ]]; then
  apk add --no-interactive grub-x86_64-efi efibootmgr
else
  apk add --no-interactive grub-i386-pc
fi

if ! verify_and_fix_grub; then
  echo "CRITICAL ERROR: GRUB setup failed. Aborting."
  exit 1
fi

echo "✓ PHASE 1 COMPLETED: Kernel, initramfs, and GRUB verified"

# ============================================================
# PHASE 2: SERVICES, DRIVERS, i3 STACK & USER
# ============================================================
echo ""
echo "=========================================="
echo "PHASE 2: Installing Services, i3 & User"
echo "=========================================="

# Networking, time, logging, and core CLI tools
apk add --no-interactive networkmanager chrony syslog-ng bash
apk_try fastfetch btop htop git curl

enable_svc syslog-ng
enable_svc chrony
enable_svc networkmanager
enable_svc dbus

# GPU drivers
echo ">> Installing graphics drivers for: $GPU ..."
apk_try mesa-dri
case "$GPU" in
  amd)
    apk_try mesa-vulkan-radeon mesa-vaapi
    ;;
  intel)
    apk_try mesa-vulkan-intel intel-media-driver mesa-vaapi
    ;;
  nvidia)
    apk_try mesa-nouveau-dri
    ;;
  *)
    ;;
esac

# Xorg + i3 window manager + lightweight desktop stack
echo ">> Installing Xorg and i3 stack..."
apk add --no-interactive xserver-xorg-minimal xinit i3 || apk add --no-interactive xserver-xorg xinit i3

# Bar, launcher, terminal, notifications, compositor, audio & utilities
apk_try i3status i3lock dmenu rofi kitty xterm dunst picom feh maim xclip brightnessctl
apk_try xrandr setxkbmap fonts-dejavu-ttf
apk_try pipewire wireplumber pavucontrol network-manager-applet thunar firefox

# Create user & configure doas
echo ">> Creating user '$USERNAME' and configuring doas..."
EXTRA_GROUPS="wheel"
for g in kvm plugdev video audio; do
  getent group "$g" >/dev/null 2>&1 && EXTRA_GROUPS="${EXTRA_GROUPS},$g"
done

if ! id -u "$USERNAME" >/dev/null 2>&1; then
  useradd -m -G "$EXTRA_GROUPS" -s /bin/bash "$USERNAME"
fi

echo "${USERNAME}:${USER_PASS}" | chpasswd || passwd "$USERNAME"
echo "root:${ROOT_PASS}" | chpasswd || passwd root

if [[ ! -f /etc/doas.conf ]] || ! grep -q "permit.*:wheel" /etc/doas.conf; then
  echo "permit persist :wheel" > /etc/doas.conf
  chown root:root /etc/doas.conf
  chmod 0400 /etc/doas.conf
  doas -C /etc/doas.conf && echo "✓ /etc/doas.conf verified"
fi

# Set up ~/.xinitrc for the user so 'startx' (and greetd) launches i3 cleanly
USER_HOME=$(getent passwd "$USERNAME" | cut -d: -f6)
cat > "$USER_HOME/.xinitrc" <<'XINIT_EOF'
#!/bin/sh
[ -f "$HOME/.Xresources" ] && xrdb -merge "$HOME/.Xresources"
command -v dunst >/dev/null 2>&1 && dunst &
command -v picom >/dev/null 2>&1 && picom -b
command -v nm-applet >/dev/null 2>&1 && nm-applet &
exec i3
XINIT_EOF
chown "$USERNAME:$USERNAME" "$USER_HOME/.xinitrc"
chmod +x "$USER_HOME/.xinitrc"
echo "✓ Created $USER_HOME/.xinitrc"

# Generate starter i3 config if requested
if [[ "$GEN_I3_CFG" == "y" ]]; then
  generate_i3_config "$USER_HOME" "$USERNAME" "$I3_MOD" "$I3_ACCENT"
fi

# Optional greetd + tuigreet login manager
if [[ "$LOGIN_MGR" == "greetd" ]]; then
  echo ">> Installing and configuring greetd + tuigreet..."
  apk_try greetd tuigreet
  if command -v greetd >/dev/null 2>&1; then
    mkdir -p /etc/greetd
    if command -v tuigreet >/dev/null 2>&1; then
      GREET_CMD='tuigreet --time --remember --cmd "startx"'
    else
      GREET_CMD='agreety --cmd "startx"'
    fi
    cat > /etc/greetd/config.toml <<EOF
[terminal]
vt = 1

[default_session]
command = "$GREET_CMD"
user = "_greetd"
EOF
    enable_svc greetd
  else
    echo "Warning: greetd not installed; use 'startx' from TTY after login."
  fi
fi

# Clean up secrets inside chroot
rm -f /root/.install_vars

# ============================================================
# FINAL VERIFICATION
# ============================================================
echo ""
echo ">> Final boot verification..."
CRITICAL_ERRORS=0

KERNEL_FILE=$(ls /boot/vmlinuz* 2>/dev/null | head -n1 || echo "")
INITRD_FILE=$(ls /boot/initrd.img* /boot/initramfs* 2>/dev/null | head -n1 || echo "")
GRUB_FILE=$(ls /boot/grub/grub.cfg 2>/dev/null || echo "")

echo "  Kernel:    ${KERNEL_FILE:-NOT FOUND}"
echo "  Initramfs: ${INITRD_FILE:-NOT FOUND}"
echo "  GRUB cfg:  ${GRUB_FILE:-NOT FOUND}"
echo "  fstab:     $( [[ -s /etc/fstab ]] && echo '/etc/fstab' || echo 'MISSING' )"
echo "  Init:      $( command -v dinit || ls -la /sbin/init 2>/dev/null || echo 'NOT FOUND' )"
echo "  WM:        $( command -v i3 || echo 'NOT FOUND' )"
if [[ "$GEN_I3_CFG" == "y" ]]; then
  echo "  i3 config: $( [[ -f "$USER_HOME/.config/i3/config" ]] && echo "$USER_HOME/.config/i3/config" || echo 'MISSING' )"
fi

[[ -n "$KERNEL_FILE" ]] || CRITICAL_ERRORS=$((CRITICAL_ERRORS + 1))
[[ -n "$INITRD_FILE" ]] || CRITICAL_ERRORS=$((CRITICAL_ERRORS + 1))
[[ -n "$GRUB_FILE" ]]   || CRITICAL_ERRORS=$((CRITICAL_ERRORS + 1))
[[ -s /etc/fstab ]]     || CRITICAL_ERRORS=$((CRITICAL_ERRORS + 1))
[[ -e /usr/bin/dinit || -e /sbin/init ]] || CRITICAL_ERRORS=$((CRITICAL_ERRORS + 1))

if [[ $CRITICAL_ERRORS -gt 0 ]]; then
  echo "CRITICAL ERRORS FOUND: $CRITICAL_ERRORS — DO NOT REBOOT until fixed!"
  exit 1
fi

echo ""
echo "Enabled dinit services in /etc/dinit.d/boot.d:"
ls -1 /etc/dinit.d/boot.d 2>/dev/null || true
echo ""
echo ">>> Chroot installation complete!"
CHROOT_EOF

chmod +x "$MNT/root/install_in_chroot.sh"

# --- Run chroot script ---
echo ">> Entering chimera-chroot to finish installation..."
chimera-chroot "$MNT" /bin/sh -c 'apk update && apk add --no-interactive bash && exec /bin/bash /root/install_in_chroot.sh'

# Clean up chroot helper script
rm -f "$MNT/root/install_in_chroot.sh" "$MNT/root/.install_vars"

echo
echo "=== Chimera Linux (i3) installation complete! ==="
echo "Before rebooting, double-check:"
echo "  - $MNT/etc/fstab"
echo "  - $MNT/boot/grub/grub.cfg"
echo "  - $MNT/etc/doas.conf"
if [[ "$GEN_I3_CFG" == "y" ]]; then
  echo "  - $MNT/home/$USERNAME/.config/i3/config"
fi
if [[ "$LOGIN_MGR" == "startx" ]]; then
  echo "After rebooting, log in as '$USERNAME' and run: startx"
fi
echo
echo "To unmount and reboot:"
echo "  umount -R $MNT"
echo "  swapoff -a"
echo "  reboot"