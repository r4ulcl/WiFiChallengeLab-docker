#!/usr/bin/env bash
#
# Prepare a WiFiChallenge Lab guest for EC2. Run inside a VirtualBox guest
# before exporting it, or use --ec2-image inside a disposable EC2 bake instance.

set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"
DRY_RUN=0
EC2_IMAGE=0
SKIP_VBOX_REMOVAL=0
SKIP_RDP_TUNING=0
KEEP_GDM=0
ORIGINAL_ARGS=("$@")

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options]

Run inside a powered-on VirtualBox guest before exporting it as an OVA, or
inside an EC2 build instance before creating a new AMI.

Options:
  --dry-run             Show the actions without changing the guest.
  --ec2-image           Tune an existing EC2 guest without changing its
                        uplink, bootloader, initramfs, or guest additions.
  --skip-vbox-removal   Retain VirtualBox Guest Additions (not recommended).
  --skip-rdp-tuning     Skip xrdp and desktop performance tuning.
  --keep-gdm            Keep the local gdm3 autologin desktop.
  -h, --help            Show this help.

The script must run as root. When started as a regular user, it re-runs itself
through sudo. It leaves shutdown and image creation to the caller.
EOF
}

log() { printf '%s\n' "$*"; }
die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }

run() {
  if (( DRY_RUN )); then
    printf '+ '
    printf '%q ' "$@"
    printf '\n'
  else
    "$@"
  fi
}

tune_xrdp() {
  local config="$1" updated
  config="$(readlink -e -- "$config")"
  if (( DRY_RUN )); then
    updated=/dev/null
  else
    updated="$(mktemp "${config}.XXXXXX")"
  fi
  if ! awk '
    /^[[:space:]]*\[[^]]+\][[:space:]]*([;#].*)?$/ {
      section = tolower($0)
      sub(/^[[:space:]]*\[/, "", section)
      sub(/\].*$/, "", section)
      print
      if (section == "globals") {
        globals++
        print "autorun=Xorg"
        print "max_bpp=24"
        print "tcp_nodelay=true"
      }
      if (section == "xorg") xorg++
      next
    }
    section == "globals" &&
      tolower($0) ~ /^[[:space:]]*(autorun|max_bpp|tcp_nodelay)[[:space:]]*=/ { next }
    { print }
    END { if (globals != 1 || xorg != 1) exit 1 }
  ' "$config" > "$updated"; then
    if (( ! DRY_RUN )); then rm -- "$updated"; fi
    die "expected exactly one [Globals] and one [Xorg] section in $config"
  fi
  if (( DRY_RUN )); then
    log '+ set autorun=Xorg, max_bpp=24 and tcp_nodelay=true in [Globals]'
  elif cmp -s -- "$config" "$updated"; then
    rm -- "$updated"
  elif ! chown --reference="$config" "$updated" ||
       ! chmod --reference="$config" "$updated" ||
       ! mv -fT -- "$updated" "$config"; then
    rm -- "$updated"
    die "could not update $config"
  fi
}

while (( $# )); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --ec2-image) EC2_IMAGE=1 ;;
    --skip-vbox-removal) SKIP_VBOX_REMOVAL=1 ;;
    --skip-rdp-tuning) SKIP_RDP_TUNING=1 ;;
    --keep-gdm) KEEP_GDM=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

if (( EUID != 0 )); then
  command -v sudo >/dev/null 2>&1 || die "run this script as root"
  exec sudo -- bash "$0" "${ORIGINAL_ARGS[@]}"
fi

[[ -r /etc/os-release ]] || die "this does not appear to be a Linux guest"
. /etc/os-release
log "Preparing ${PRETTY_NAME:-Linux} for AWS EC2 imaging..."

if (( ! SKIP_RDP_TUNING )); then
  [[ -f /etc/xrdp/xrdp.ini ]] || die 'xrdp.ini is missing; install xrdp or pass --skip-rdp-tuning'
  command -v systemctl >/dev/null 2>&1 || die 'xrdp tuning requires systemd'
  tune_xrdp /etc/xrdp/xrdp.ini
  run systemctl enable xrdp.service
fi

lab_account="$(getent passwd user || awk -F: '$3>=1000 && $3<65534 && $1!="nobody" {print; exit}' /etc/passwd)"
IFS=: read -r lab_user _ _ _ _ lab_home _ <<< "$lab_account"
if [[ "$lab_home" != /* || "$lab_home" == / || ! -d "$lab_home" ]]; then
  lab_user=
  lab_home=
fi

if (( ! EC2_IMAGE && ! SKIP_VBOX_REMOVAL )); then
  log 'Removing VirtualBox Guest Additions and VirtualBox-only configuration...'
  if command -v systemctl >/dev/null 2>&1; then
    run systemctl disable vboxadd.service vboxadd-service.service vboxservice.service 2>/dev/null || true
  fi

  # Covers both Debian packages and Guest Additions installed from the Oracle
  # ISO by the Vagrant build.
  if command -v dpkg-query >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    packages=()
    for package in virtualbox-guest-utils virtualbox-guest-x11 virtualbox-guest-dkms virtualbox-guest-source; do
      if dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null | grep -qx installed; then
        packages+=("$package")
      fi
    done
    if (( ${#packages[@]} )); then
      run apt-get purge -y "${packages[@]}"
    fi
  fi

  shopt -s nullglob
  uninstallers=(/opt/VBoxGuestAdditions-*/uninstall.sh)
  shopt -u nullglob
  for uninstaller in "${uninstallers[@]}"; do
    [[ -x "$uninstaller" ]] || continue
    run "$uninstaller" || true
  done

  run rm -rf -- /opt/VBoxGuestAdditions-* /var/log/vboxadd-* /var/lib/VBoxGuestAdditions
  run rm -f -- /etc/init.d/vboxadd /etc/init.d/vboxadd-service /etc/init.d/vboxadd-x11
  run rm -f -- /etc/modules-load.d/*vbox*.conf /etc/modprobe.d/*vbox*.conf
  run rm -f -- /etc/X11/xorg.conf.d/*vbox*.conf
  if [[ -f /etc/X11/xorg.conf ]] && grep -Eiq 'VirtualBox|vbox(video|mouse)' /etc/X11/xorg.conf; then
    run rm -- /etc/X11/xorg.conf
  fi

  # A vboxsf mount or this lab's static host-only network cannot work in EC2.
  if [[ -f /etc/fstab ]]; then
    run sed -i '\|[[:space:]]vboxsf[[:space:]]|d; \|/media/WiFiWorkshop[[:space:]]|d; \|/media/WiFiChallengeLab[[:space:]]|d' /etc/fstab
  fi
  run rm -f -- /etc/NetworkManager/system-connections/eth1-hostonly.nmconnection
fi

if (( ! EC2_IMAGE )); then
  log 'Configuring an EC2-compatible DHCP uplink...'
  run install -d -m 700 /etc/NetworkManager/system-connections
  if (( DRY_RUN )); then
    log '+ write /etc/NetworkManager/system-connections/eth0-nat.nmconnection (DHCP on eth0)'
  else
    (umask 077; cat > /etc/NetworkManager/system-connections/eth0-nat.nmconnection) <<'EOF'
[connection]
id=eth0-nat
type=ethernet
interface-name=eth0
autoconnect=true
autoconnect-priority=100

[ipv4]
method=auto

[ipv6]
method=auto
EOF
    chmod 600 /etc/NetworkManager/system-connections/eth0-nat.nmconnection
  fi
fi

# ibus-ui-gtk3, from the "ibus" package, pops "Keymap changes do not work in
# Plasma Wayland at present" on sessions that are neither Plasma nor Wayland.
# Debian #1063661 reports it against bookworm's 1.5.27-5, the version this image
# ships. It fires on every RDP login because xrdp's startwm.sh runs
# /etc/X11/Xsession, whose 70im-config_launch starts the input method with its
# own panel before gnome-session takes over. Nothing in the lab needs an input
# method: the us/es layouts configureUser.sh sets are plain xkb sources that
# GNOME switches natively. install.sh does the same at build time; this repeats
# it so images built before that change are also fixed on export.
log 'Removing the IBus input method (spurious Plasma Wayland keymap notification)...'
ibus_packages=()
if command -v dpkg-query >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
  for package in ibus ibus-gtk3 ibus-gtk4 ibus-data; do
    if dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null | grep -qx installed; then
      ibus_packages+=("$package")
    fi
  done
fi
if (( ${#ibus_packages[@]} )); then
  if ! purge_plan="$(LC_ALL=C apt-get -s purge "${ibus_packages[@]}")"; then
    log 'WARNING: APT could not simulate the IBus purge; leaving the packages installed.'
  elif awk '
    $1 == "Remv" || $1 == "Purg" {
      sub(/:.*/, "", $2)
      if ($2 !~ /^(ibus|ibus-gtk3|ibus-gtk4|ibus-data)$/) other_removals = 1
    }
    END { exit !other_removals }
  ' <<< "$purge_plan"; then
    log 'WARNING: purging IBus would remove other packages; leaving IBus installed.'
  else
    run apt-get purge -y "${ibus_packages[@]}"
  fi
fi

# Clear the lab account's overrides as that user, since it controls its home.
if [[ -n "$lab_user" ]]; then
  run runuser -u "$lab_user" -- rm -f -- "$lab_home/.xinputrc" "$lab_home/.config/autostart/ibus.desktop"
fi
run rm -f -- /etc/xdg/autostart/ibus.desktop
if command -v im-config >/dev/null 2>&1; then
  run im-config -n none || log 'WARNING: im-config could not set the system input-method default.'
fi

# xrdp starts an Xorg/GNOME session after authentication. Bake persistent
# settings now, then prefetch only the desktop files needed on a cold boot.
if (( ! SKIP_RDP_TUNING )); then
  log 'Tuning the RDP server for a fast first connection...'

  # The console autologin uses the same user bus as the RDP desktop and
  # competes with it for CPU and RAM.
  if (( ! KEEP_GDM )) && command -v systemctl >/dev/null 2>&1; then
    log 'Disabling the console autologin session (EC2 has no local console)...'
    run systemctl set-default multi-user.target
    run systemctl disable gdm3.service 2>/dev/null || true

    # Virtual Xorg outputs do not need a color profile. Stop colord from
    # prompting for administrator authentication on the first GNOME login.
    if systemctl cat colord.service >/dev/null 2>&1; then
      run systemctl mask colord.service
    fi
  fi

  # Unrelated to the console session, so not gated by --keep-gdm:
  # gnome-remote-desktop is a second, redundant RDP stack pulled in by the
  # desktop install. xrdp owns 3389 here.
  if command -v systemctl >/dev/null 2>&1; then
    run systemctl --global disable gnome-remote-desktop.service 2>/dev/null || true
  fi

  # Only bake pending desktop setup and only clear the trigger for that user.
  if [[ -n "$lab_home" ]]; then
    desktop_env=(runuser -u "$lab_user" -- env -u XDG_RUNTIME_DIR -u XDG_CONFIG_HOME
                 HOME="$lab_home" dbus-run-session --)
    profile="$lab_home/.bashrc"
    setup_trigger='^[[:space:]]*bash[[:space:]]+/etc/configureUser\.sh[[:space:]]*$'
    if [[ -r /etc/configureUser.sh && -f "$profile" ]] &&
       grep -qE "$setup_trigger" "$profile"; then
      log "Baking first-login desktop settings for ${lab_user}..."
      if run "${desktop_env[@]}" bash /etc/configureUser.sh; then
        run runuser -u "$lab_user" -- sed -i -E "\|$setup_trigger|d" "$profile"
      else
        log 'WARNING: desktop setup failed; check /etc/configureUser.sh before imaging.'
      fi
    fi
    # GNOME uses software rendering on the usual EC2 instance types.
    if command -v gsettings >/dev/null 2>&1; then
      run "${desktop_env[@]}" env -u GSETTINGS_BACKEND GIO_USE_VFS=local \
        gsettings set org.gnome.desktop.interface enable-animations false ||
        log "WARNING: could not disable GNOME animations for $lab_user."
    fi
  fi

  log 'Rebuilding font, icon, MIME, and GSettings caches...'
  if command -v fc-cache >/dev/null 2>&1; then
    run fc-cache -f || true
    if [[ -n "$lab_user" ]]; then
      run runuser -u "$lab_user" -- env HOME="$lab_home" fc-cache -f || true
    fi
  fi
  if command -v glib-compile-schemas >/dev/null 2>&1; then
    run glib-compile-schemas /usr/share/glib-2.0/schemas || true
  fi
  if command -v update-desktop-database >/dev/null 2>&1; then
    run update-desktop-database /usr/share/applications || true
  fi
  if command -v update-mime-database >/dev/null 2>&1; then
    run update-mime-database /usr/share/mime || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    for theme in /usr/share/icons/Adwaita /usr/share/icons/hicolor; do
      if [[ -d "$theme" ]]; then
        run gtk-update-icon-cache -f -q "$theme" || true
      fi
    done
  fi

  if (( DRY_RUN )); then
    log '+ install and enable bounded warm-desktop-cache.service after xrdp'
  else
    cat > /usr/local/sbin/warm-desktop-cache.sh <<'WARM_EOF'
#!/bin/bash
# Prefetch up to 192 MiB of shared desktop files from a cold EBS volume.
shopt -s nullglob
paths=(
  /usr/lib/xorg/Xorg /usr/lib/xorg/modules
  /usr/lib/xrdp
  /usr/bin/gnome-shell /usr/libexec/gnome-session-binary
  /usr/share/gnome-shell
  /usr/share/glib-2.0/schemas/gschemas.compiled
  /var/cache/fontconfig
  /usr/share/icons/Adwaita/icon-theme.cache
  /usr/share/fonts/truetype/dejavu
  /usr/lib/*-linux-gnu/libgtk-3.so.0
  /usr/lib/*-linux-gnu/libglib-2.0.so.0
  /usr/lib/*-linux-gnu/libgio-2.0.so.0
  /usr/lib/*-linux-gnu/libmutter-*.so.0
  /usr/lib/*-linux-gnu/libgjs.so.0
  /usr/lib/*-linux-gnu/dri/swrast_dri.so
  /usr/lib/*-linux-gnu/libLLVM-*.so.1
)
remaining=$((192 * 1024 * 1024))
while IFS= read -r -d '' entry; do
  size=${entry%% *}
  file=${entry#* }
  (( size > 0 )) || continue
  if (( size > remaining )); then
    size=$remaining
  fi
  remaining=$((remaining - size))
  head -c "$size" -- "$file" >/dev/null
  if (( remaining == 0 )); then
    break
  fi
done < <(find -H "${paths[@]}" -type f -printf '%s %p\0' 2>/dev/null)
exit 0
WARM_EOF
    chmod 0755 /usr/local/sbin/warm-desktop-cache.sh
    cat > /etc/systemd/system/warm-desktop-cache.service <<'UNIT_EOF'
[Unit]
Description=Prefetch shared xrdp and GNOME files
After=xrdp.service

[Service]
Type=exec
DynamicUser=yes
NoNewPrivileges=yes
ProtectHome=yes
Nice=19
CPUSchedulingPolicy=batch
CPUWeight=10
IOSchedulingClass=idle
IOWeight=10
ExecStart=/usr/bin/timeout --kill-after=2s 30s /usr/local/sbin/warm-desktop-cache.sh
SuccessExitStatus=124

[Install]
WantedBy=multi-user.target
UNIT_EOF
  fi
  run systemctl enable warm-desktop-cache.service
fi

# The image's network recovery polls for DHCP, potentially for over a minute.
# Keep the fallback active while allowing the boot target to complete.
if [[ -f /etc/systemd/system/ensure-net.service ]] && awk '
  /^Type=oneshot$/ { oneshot = 1 }
  /^ExecStart=/ { starts++ }
  /^ExecStart=\/usr\/local\/sbin\/ensure-net\.sh$/ { recovery = 1 }
  END { exit !(oneshot && starts == 1 && recovery) }
' /etc/systemd/system/ensure-net.service; then
  recovery_dir=/etc/systemd/system/ensure-net.service.d
  if (( DRY_RUN )); then
    log "+ configure $recovery_dir/aws-boot.conf to run recovery asynchronously"
  else
    install -d -m 0755 "$recovery_dir"
    printf '[Service]\nType=exec\n' > "$recovery_dir/aws-boot.conf"
  fi
fi
if command -v systemctl >/dev/null 2>&1; then
  # Older images start a host DHCP server that fails on EC2. The lab's DHCP
  # server runs in the AP container, and the EC2 uplink uses a DHCP client.
  if (( EC2_IMAGE )) && systemctl is-failed --quiet isc-dhcp-server.service; then
    run systemctl disable isc-dhcp-server.service
  fi
  run systemctl daemon-reload
fi

if (( EC2_IMAGE )); then
  log 'EC2 guest preparation complete. Shut down the build instance before creating the AMI.'
  exit 0
fi

# The DHCP profile expects a stable eth0. GRUB sources the drop-in after its
# main config, including when the main assignment is single-quoted or expanded.
if command -v update-grub >/dev/null 2>&1; then
  grub_dropin=/etc/default/grub.d/99-wifichallenge-aws.cfg
  if (( DRY_RUN )); then
    log "+ write $grub_dropin (net.ifnames=0 biosdevname=0)"
  else
    install -d -m 0755 /etc/default/grub.d
    cat > "$grub_dropin" <<'GRUB_EOF'
case " ${GRUB_CMDLINE_LINUX_DEFAULT:-} " in
  *" net.ifnames=0 "*) ;;
  *) GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:+$GRUB_CMDLINE_LINUX_DEFAULT }net.ifnames=0" ;;
esac
case " $GRUB_CMDLINE_LINUX_DEFAULT " in
  *" biosdevname=0 "*) ;;
  *) GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT biosdevname=0" ;;
esac
GRUB_EOF
  fi
fi

# Nitro EC2 exposes EBS as NVMe and uses ENA networking. The Debian 12 kernel
# already provides these modules; listing them makes them available early in the
# initramfs without replacing the lab's patched kernel.
if [[ -d /etc/initramfs-tools ]]; then
  if (( DRY_RUN )); then
    log '+ ensure nvme, ena, virtio_pci, and virtio_blk are included in initramfs'
  else
    modules_file=/etc/initramfs-tools/modules
    touch "$modules_file"
    for module in nvme ena virtio_pci virtio_blk; do
      grep -qxF "$module" "$modules_file" || printf '%s\n' "$module" >> "$modules_file"
    done
    update-initramfs -u -k all
  fi
fi

if command -v update-grub >/dev/null 2>&1; then
  run update-grub
fi
if command -v systemctl >/dev/null 2>&1; then
  run systemctl enable NetworkManager.service 2>/dev/null || true
  run systemctl enable ssh.service 2>/dev/null || true
fi

if command -v modinfo >/dev/null 2>&1; then
  shopt -s nullglob
  kernel_images=(/boot/vmlinuz-*)
  shopt -u nullglob
  for kernel_image in "${kernel_images[@]}"; do
    kernel="${kernel_image#/boot/vmlinuz-}"
    for driver in nvme ena; do
      if ! modinfo -k "$kernel" "$driver" >/dev/null 2>&1; then
        log "WARNING: $kernel has no $driver driver; check this kernel before booting on Nitro."
      fi
    done
  done
  if (( ${#kernel_images[@]} == 0 )); then
    log 'WARNING: no kernel images found in /boot for Nitro driver verification.'
  fi
else
  log 'WARNING: modinfo is unavailable; verify ENA and NVMe before booting on Nitro.'
fi

cat <<'EOF'

Preparation complete.

Next steps:
  1. Shut down cleanly: sudo poweroff
  2. In VirtualBox, export the powered-off VM as an OVA.
  3. Upload that OVA to S3 and import it with: aws ec2 import-image ...

Do not export a saved-state VM. Test the imported AMI in an isolated VPC and
limit its security group to the ports you intentionally need.
EOF
