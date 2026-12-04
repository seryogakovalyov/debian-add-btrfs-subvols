#!/usr/bin/env bash
#
# debian-add-btrfs-subvols.sh
#
# Creates separate Btrfs subvolumes @home, @cache, and @log,
# copies data from /home, /var/cache, and /var/log into them,
# and adds their mount entries to /etc/fstab.
#
# Recommended procedure (without a live USB)
#   0. Install rsync and btrfs-progs and make an external backup.
#   1. Reboot, press e in GRUB, and append rw init=/bin/bash to the linux line.
#   2. bash /root/debian-add-btrfs-subvols.sh
#   3. sync; reboot -f
#   4. After rebooting and verifying your data, run sudo bash /root/debian-add-btrfs-subvols.sh --clean-old
#
# To run on a live system:
#   sudo bash /root/debian-add-btrfs-subvols.sh --online
#
set -euo pipefail

SELF=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
PATH=/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}
export PATH

SUBVOLS=(@home @cache @log)
MOUNTS=(/home /var/cache /var/log)
ALREADY=(0 0 0)

ASSUME_YES=0
ALLOW_ONLINE=0
CLEAN_OLD=0
NOFAIL=0
COMPRESS=""
SNAPSHOT=0

TOP=""
WORK=""
CLEANUP_MOUNTS=()
FSTAB_TMP=""
RESUME=0
LOG_STOPPED=0
ACTIVE_LOG_UNITS=()
SYSTEMD_ACTIVE=0
DEV=""
FSROOT=""
ROOTSUB=""
UUID=""

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Subvolumes:   ${SUBVOLS[*]}
Mount points: ${MOUNTS[*]}

Options:
  --online          allow migration on a running system (files may change)
  --resume          allow overwriting existing unmounted subvolumes
                    (only to resume an interrupted migration)
  -y, --yes         skip confirmation prompts
  --clean-old       delete the hidden original copies from the root subvolume
                    (run only after rebooting and verifying the data)
  --nofail          add nofail to fstab so boot can continue if a mount fails
  --compress=OPTS   add compress=OPTS (for example, --compress=zstd:3)
  --snapshot        create a read-only root subvolume snapshot before changes
  -h, --help        show this help
EOF
}

stop_logs() {
  if [ "$SYSTEMD_ACTIVE" != 1 ] || [ "$LOG_STOPPED" = 1 ]; then
    return 0
  fi
  info "Stopping journald and rsyslog while copying /var/log"
  local unit
  for unit in systemd-journald.socket systemd-journald-dev-log.socket systemd-journald-audit.socket systemd-journald.service rsyslog.service; do
    if systemctl is-active --quiet "$unit"; then ACTIVE_LOG_UNITS+=("$unit"); fi
  done
  LOG_STOPPED=1
  if [ "${#ACTIVE_LOG_UNITS[@]}" -gt 0 ]; then
    systemctl stop "${ACTIVE_LOG_UNITS[@]}" || warn "Some logging units could not be stopped"
  fi
}

start_logs() {
  if [ "$LOG_STOPPED" = 1 ] && [ "${#ACTIVE_LOG_UNITS[@]}" -gt 0 ]; then
    systemctl start "${ACTIVE_LOG_UNITS[@]}" || warn "Check that the logging units restarted"
  fi
  LOG_STOPPED=0
}

cleanup() {
  local m
  for m in "${CLEANUP_MOUNTS[@]}"; do
    if mountpoint -q "$m"; then
      umount "$m" || warn "Could not unmount $m"
    fi
    if ! mountpoint -q "$m"; then
      rmdir -- "$m" 2>/dev/null || true
    fi
  done
  if [ -n "$TOP" ] && mountpoint -q "$TOP"; then
    umount "$TOP" || warn "Could not unmount $TOP"
  fi
  # Remove temporary directories only when they are empty.
  if [ -n "$WORK" ]; then rmdir -- "$WORK" 2>/dev/null || true; fi
  if [ -n "$TOP" ] && ! mountpoint -q "$TOP"; then
    rmdir -- "$TOP" 2>/dev/null || true
  fi
  if [ -n "$FSTAB_TMP" ]; then rm -f -- "$FSTAB_TMP"; fi
  start_logs || true
}
trap cleanup EXIT

ensure_proc() {
  if [ ! -r /proc/self/mountinfo ]; then
    mkdir -p /proc
    mount -t proc proc /proc
  fi
}

try_remount_rw() {
  mount -o remount,rw / || die "Could not remount the root filesystem read-write"
}

detect_systemd() {
  SYSTEMD_ACTIVE=0
  if [ -d /run/systemd/system ] && [ "$(cat /proc/1/comm 2>/dev/null || true)" = "systemd" ]; then
    SYSTEMD_ACTIVE=1
  fi
}

get_root_info() {
  local fstype
  fstype=$(findmnt -no FSTYPE / || true)
  if [ "$fstype" != "btrfs" ]; then
    die "The root filesystem is not Btrfs (${fstype:-unknown})"
  fi

  DEV=$(findmnt -no SOURCE / || true)
  DEV=${DEV%%\[*}
  FSROOT=$(findmnt -no FSROOT / || true)
  [ -n "$DEV" ]    || die "Could not identify the root device"
  [ -n "$FSROOT" ] || die "Could not identify the root subvolume"

  if [ "$FSROOT" = "/" ]; then
    die "Root is mounted from the Btrfs top level (FSROOT=/). A separate root subvolume is required."
  fi

  ROOTSUB=${FSROOT#/}
  UUID=$(findmnt -no UUID / || true)
  if [ -z "$UUID" ]; then
    UUID=$(blkid -s UUID -o value "$DEV" || true)
  fi
  [ -n "$UUID" ] || die "Could not identify the filesystem UUID"
}

mount_top() {
  TOP=$(mktemp -d /mnt/btrfs-top.XXXXXX) || die "Could not create a temporary directory"
  mount -o subvolid=5 "$DEV" "$TOP" || die "Could not mount the Btrfs top level (subvolid=5)"
  if [ ! -d "$TOP/$ROOTSUB" ]; then
    die "Directory $ROOTSUB is missing from the Btrfs top level"
  fi
  if ! btrfs subvolume show "$TOP/$ROOTSUB" >/dev/null 2>&1; then
    die "$ROOTSUB is not a Btrfs subvolume"
  fi
}

# Nested mounts and subvolumes require a separate migration procedure.
# Reject paths that contain symlinks as well.
check_tree() {
  local src=$1 nested mounts
  [ -d "$src" ] && [ "$(realpath -e -- "$src")" = "$src" ] || die "Unexpected directory path: $src"
  mounts=$(findmnt -rn -o TARGET)
  if printf '%s\n' "$mounts" | awk -v p="$src/" 'index($0,p)==1 {found=1} END {exit !found}'; then
    die "Nested mount point in $src"
  fi
  nested=$(find "$src" -xdev -mindepth 1 -type d -inum 256 -print -quit) || die "Could not check $src"
  [ -z "$nested" ] || die "Nested subvolume: $nested"
}

copy_tree() {
  local src=$1 dst=$2 rc=0
  rsync -aHAXx --numeric-ids --info=progress2 --delete-delay "$src/" "$dst/" || rc=$?
  if [ "$rc" -eq 24 ] && [ "$ALLOW_ONLINE" = 1 ]; then
    warn "Files vanished during rsync. The copy may be incomplete."
  elif [ "$rc" -ne 0 ]; then
    die "rsync exited with status $rc"
  fi
}

space_check() {
  local need=0 avail size
  local i
  for i in "${!MOUNTS[@]}"; do
    if [ "${ALREADY[$i]}" = 1 ]; then
      continue
    fi
    size=$(du -sb "${MOUNTS[$i]}" 2>/dev/null | cut -f1 || true)
    need=$((need + ${size:-0}))
  done
  avail=$(df -B1 --output=avail / | tail -n1 | tr -d ' ')
  info "Required space: $need bytes, available space: $avail bytes"
  if [ "$need" -gt "$avail" ]; then
    die "Insufficient free space"
  fi
}

update_fstab() {
  local fstab=/etc/fstab
  local ts backup tmp opts line i
  ts=$(date +%Y%m%d-%H%M%S)
  backup="/etc/fstab.bak.$ts"
  cp -a "$fstab" "$backup"
  info "fstab backup: $backup"

  tmp=$(mktemp /etc/.fstab.subvols.XXXXXX)
  FSTAB_TMP=$tmp

  awk -v mounts="$(IFS=,; echo "${MOUNTS[*]}")" \
      -v subs="$(IFS=,; echo "${SUBVOLS[*]}")" '
    BEGIN { n=split(mounts,a,","); m=split(subs,b,",") }
    /^[[:space:]]*#/ { print; next }
    {
      drop=0
      if (NF>=2) {
        for (i=1;i<=n;i++) if ($2==a[i]) drop=1

      }
      if (!drop) print
    }
  ' "$fstab" > "$tmp"

  {
    echo ""
    echo "# btrfs subvolumes, added $(date -Is)"
    for i in "${!MOUNTS[@]}"; do
      opts="subvol=${SUBVOLS[$i]},noatime"
      if [ -n "$COMPRESS" ]; then
        opts="$opts,compress=$COMPRESS"
      fi
      if [ "$NOFAIL" = 1 ]; then
        opts="$opts,nofail"
      fi
      printf 'UUID=%s %s btrfs %s 0 0\n' "$UUID" "${MOUNTS[$i]}" "$opts"
    done
  } >> "$tmp"

  chown --reference="$fstab" "$tmp"
  chmod --reference="$fstab" "$tmp"
  findmnt --verify --tab-file "$tmp" || die "The new fstab failed verification. The original file is still in place."
  sync -f "$tmp"
  mv -T -- "$tmp" "$fstab"
  FSTAB_TMP=""
  sync -f /etc

}

main_setup() {
  if [ "$SYSTEMD_ACTIVE" = 1 ] && [ "$ALLOW_ONLINE" = 0 ]; then
    cat >&2 <<EOF
ERROR: The system is running under systemd.

Files in /var/log and /home can change while the script copies them.
For a consistent copy, boot into a minimal shell.
  In GRUB, press e, append rw init=/bin/bash to the linux line, and press Ctrl+X.
Run the script from that shell.

To proceed on a running system, pass --online.
EOF
    exit 1
  fi

  if [ "$SYSTEMD_ACTIVE" = 1 ]; then
    if pgrep -x apt >/dev/null 2>&1 || pgrep -x apt-get >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1; then
      die "Wait for apt or dpkg to finish"
    fi
  fi

  get_root_info
  mount_top

  info "Device: $DEV"
  info "Root subvolume: $ROOTSUB (UUID $UUID)"
  info "Destination subvolumes: ${SUBVOLS[*]}"

  command -v rsync >/dev/null || die "Install rsync before migrating with apt install rsync"
  local i mp name fsroot
  for i in "${!MOUNTS[@]}"; do
    mp=${MOUNTS[$i]}
    name=${SUBVOLS[$i]}
    if mountpoint -q "$mp"; then
      fsroot=$(findmnt -no FSROOT -M "$mp" 2>/dev/null || true)
      if [ "$fsroot" = "/$name" ] && [ "$(findmnt -no UUID -M "$mp")" = "$UUID" ]; then
        info "$mp is already mounted as $name. Skipping the copy."
        ALREADY[$i]=1
      else
        die "$mp is already a mount point ($fsroot). Expected /$name."
      fi
    else
      if findmnt --fstab -rn -M "$mp" >/dev/null 2>&1 && [ "$RESUME" != 1 ]; then
        die "$mp already has an fstab entry. Check the configuration."
      fi
      check_tree "$mp"
      [ "$(stat -c %i "$mp")" != 256 ] || die "$mp is already a subvolume"
      if [ -e "$TOP/$name" ] && [ "$RESUME" != 1 ]; then
        die "$name already exists. Check its data before using --resume for an interrupted migration."
      fi
    fi
  done

  space_check

  echo
  info "Migration plan:"
  for i in "${!MOUNTS[@]}"; do
    if [ "${ALREADY[$i]}" = 1 ]; then
      printf '    %-12s already mounted\n' "${MOUNTS[$i]}"
    else
      printf '    %-12s -> %-7s (copy + fstab)\n' "${MOUNTS[$i]}" "${SUBVOLS[$i]}"
    fi
  done
  echo

  if [ "$ASSUME_YES" = 0 ]; then
    local answer
    read -r -p "Continue? Type yes: " answer
    if [ "$answer" != "yes" ]; then
      info "Migration cancelled"
      exit 1
    fi
  fi

  if [ "$SNAPSHOT" = 1 ]; then
    local snap
    snap="$TOP/$ROOTSUB-before-subvols-$(date +%Y%m%d-%H%M%S)"
    btrfs subvolume snapshot -r "$TOP/$ROOTSUB" "$snap"
    info "Snapshot: $snap"
  fi

  if [ "${ALREADY[2]}" = 0 ]; then
    stop_logs
  fi

  WORK=$(mktemp -d /mnt/btrfs-work.XXXXXX) || die "Could not create a temporary directory"

  for i in "${!MOUNTS[@]}"; do
    name=${SUBVOLS[$i]}
    mp=${MOUNTS[$i]}

    if [ "${ALREADY[$i]}" = 1 ]; then
      continue
    fi

    if btrfs subvolume show "$TOP/$name" >/dev/null 2>&1; then
      info "Subvolume $name already exists"
    else
      if [ -e "$TOP/$name" ]; then
        die "$TOP/$name already exists and is not a Btrfs subvolume"
      fi
      btrfs subvolume create "$TOP/$name"
      info "Created $name"
    fi

    local dst
    dst="$WORK/${name#@}"
    mkdir -p "$dst"
    mount -o "subvol=$name" "$DEV" "$dst"
    CLEANUP_MOUNTS+=("$dst")
    check_tree "$dst"

    if [ -n "$(ls -A "$dst")" ]; then
      info "$name contains data. Synchronizing it with the source."
    fi
    info "Copying $mp to $name"
    if [ "$mp" = "/home" ] && [ "$SYSTEMD_ACTIVE" = 1 ]; then
      warn "Close active sessions and databases that may be writing to /home"
    fi
    copy_tree "$mp" "$dst"
  done

  # Run a final synchronization immediately before updating fstab.
  for i in "${!MOUNTS[@]}"; do
    [ "${ALREADY[$i]}" = 0 ] || continue
    name=${SUBVOLS[$i]}
    copy_tree "${MOUNTS[$i]}" "$WORK/${name#@}"
  done
  sync -f "$TOP"
  update_fstab

  echo
  info "Migration copy complete. fstab updated."
  cat <<EOF

Next steps
  1) Reboot with reboot (from init=/bin/bash, run sync followed by reboot -f).
  2) Check the mounts with findmnt -t btrfs and verify your data.
  3) After verification, remove the hidden original copies:
       sudo bash "$SELF" --clean-old
  4) Wait until after rebooting to run apt or dpkg.
EOF
}

main_clean() {
  get_root_info
  mount_top

  info "Cleaning up hidden original copies in $ROOTSUB"
  local i mp name fsroot old answer
  for i in "${!MOUNTS[@]}"; do
    mp=${MOUNTS[$i]}
    name=${SUBVOLS[$i]}

    if ! mountpoint -q "$mp"; then
      warn "Skipping $mp because it is not mounted"
      continue
    fi

    fsroot=$(findmnt -no FSROOT -M "$mp" 2>/dev/null || true)
    if [ "$fsroot" != "/$name" ] || [ "$(findmnt -no UUID -M "$mp")" != "$UUID" ]; then
      warn "Skipping $mp because it is mounted from $fsroot. Expected /$name on the root filesystem."
      continue
    fi

    old="$TOP/$ROOTSUB$mp"
    if [ ! -d "$old" ]; then
      info "Skipping $old because the directory does not exist"
      continue
    fi
    check_tree "$old"
    [ "$(stat -c %i "$old")" != 256 ] || die "$old is a subvolume"
    if [ -z "$(ls -A "$old")" ]; then
      info "$old is already empty"
      continue
    fi

    info "Original: $old ($(du -sh "$old" | cut -f1)), current: $mp ($(du -sh "$mp" | cut -f1))"
    if [ "$ASSUME_YES" = 0 ]; then
      read -r -p "Delete the contents? [y/N] " answer || true
      case "${answer:-}" in
        y|Y|yes|YES) ;;
        *) info "Skipping"; continue ;;
      esac
    fi

    if find "$old" -xdev -mindepth 1 -delete; then
      info "Emptied $old"
    else
      warn "Could not completely empty $old. Check for nested subvolumes."
    fi
  done

  info "Cleanup complete"
}

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "Run as root (sudo bash $0 ...)"
  fi
}

# ---- args ----
while [ $# -gt 0 ]; do
  case "$1" in
    --online)       ALLOW_ONLINE=1 ;;
    --resume)       RESUME=1 ;;
    -y|--yes)       ASSUME_YES=1 ;;
    --clean-old)    CLEAN_OLD=1 ;;
    --nofail)       NOFAIL=1 ;;
    --compress=*)   COMPRESS=${1#*=} ;;
    --snapshot)     SNAPSHOT=1 ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "Unknown argument: $1 (see --help)" ;;
  esac
  shift
done

need_root
[ -z "$COMPRESS" ] || [[ "$COMPRESS" =~ ^(zstd|zlib|lzo)(:[0-9]+)?$ ]] || die "Invalid compression option"
ensure_proc
try_remount_rw
exec 9>/etc/.add-btrfs-subvols.lock
flock -n 9 || die "Another instance is already running"
detect_systemd

if [ "$CLEAN_OLD" = 1 ]; then
  main_clean
else
  main_setup
fi
