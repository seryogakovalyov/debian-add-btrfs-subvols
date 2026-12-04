#!/usr/bin/env bash
#
# debian-add-btrfs-subvols.sh
#
# Создаёт на btrfs отдельные сабволумы @home, @cache, @log,
# переносит в них данные из /home, /var/cache, /var/log
# и прописывает их в /etc/fstab.
#
# Рекомендуемый запуск (без live USB):
#   0. Установить rsync и btrfs-progs, сделать внешний бэкап.
#   1. Перезагрузиться, в GRUB нажать e и добавить к строке linux:  rw init=/bin/bash
#   2. bash /root/debian-add-btrfs-subvols.sh
#   3. sync; reboot -f
#   4. после загрузки и проверки данных: sudo bash /root/debian-add-btrfs-subvols.sh --clean-old
#
# На работающей системе:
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

Сабволумы:        ${SUBVOLS[*]}
Точки монтирования: ${MOUNTS[*]}

Options:
  --online          разрешить запуск на работающей системе (риск изменения данных)
  --resume          разрешить перезапись существующих несмонтированных сабволумов
                    (только для продолжения прерванной миграции)
  -y, --yes         не задавать вопросов
  --clean-old       удалить старые скрытые копии из корневого сабволума
                    (запускать ТОЛЬКО после успешной перезагрузки)
  --nofail          добавить nofail в fstab (страховка при удалённом доступе)
  --compress=OPTS   добавить compress=OPTS (например: --compress=zstd:3)
  --snapshot        сделать read-only снимок корневого сабволума перед изменениями
  -h, --help        эта справка
EOF
}

stop_logs() {
  if [ "$SYSTEMD_ACTIVE" != 1 ] || [ "$LOG_STOPPED" = 1 ]; then
    return 0
  fi
  info "останавливаю journald/rsyslog на время копирования /var/log"
  local unit
  for unit in systemd-journald.socket systemd-journald-dev-log.socket systemd-journald-audit.socket systemd-journald.service rsyslog.service; do
    if systemctl is-active --quiet "$unit"; then ACTIVE_LOG_UNITS+=("$unit"); fi
  done
  LOG_STOPPED=1
  if [ "${#ACTIVE_LOG_UNITS[@]}" -gt 0 ]; then
    systemctl stop "${ACTIVE_LOG_UNITS[@]}" || warn "не все службы логирования остановлены"
  fi
}

start_logs() {
  if [ "$LOG_STOPPED" = 1 ] && [ "${#ACTIVE_LOG_UNITS[@]}" -gt 0 ]; then
    systemctl start "${ACTIVE_LOG_UNITS[@]}" || warn "проверь службы логирования"
  fi
  LOG_STOPPED=0
}

cleanup() {
  local m
  for m in "${CLEANUP_MOUNTS[@]}"; do
    if mountpoint -q "$m"; then
      umount "$m" || warn "не удалось размонтировать $m; оставляю как есть"
    fi
    if ! mountpoint -q "$m"; then
      rmdir -- "$m" 2>/dev/null || true
    fi
  done
  if [ -n "$TOP" ] && mountpoint -q "$TOP"; then
    umount "$TOP" || warn "не удалось размонтировать $TOP"
  fi
  # Никогда не удаляем временные каталоги рекурсивно.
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
  mount -o remount,rw / || die "не удалось перемонтировать корень в rw"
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
    die "корень не на btrfs (${fstype:-unknown})"
  fi

  DEV=$(findmnt -no SOURCE / || true)
  DEV=${DEV%%\[*}
  FSROOT=$(findmnt -no FSROOT / || true)
  [ -n "$DEV" ]    || die "не удалось определить устройство корня"
  [ -n "$FSROOT" ] || die "не удалось определить subvol корня"

  if [ "$FSROOT" = "/" ]; then
    die "корень смонтирован с top-level subvol (FSROOT=/), скрипт не подходит"
  fi

  ROOTSUB=${FSROOT#/}
  UUID=$(findmnt -no UUID / || true)
  if [ -z "$UUID" ]; then
    UUID=$(blkid -s UUID -o value "$DEV" || true)
  fi
  [ -n "$UUID" ] || die "не удалось определить UUID файловой системы"
}

mount_top() {
  TOP=$(mktemp -d /mnt/btrfs-top.XXXXXX) || die "mktemp не сработал"
  mount -o subvolid=5 "$DEV" "$TOP" || die "не удалось смонтировать top-level (subvolid=5)"
  if [ ! -d "$TOP/$ROOTSUB" ]; then
    die "на top-level нет каталога $ROOTSUB"
  fi
  if ! btrfs subvolume show "$TOP/$ROOTSUB" >/dev/null 2>&1; then
    die "$ROOTSUB не является btrfs-сабволумом"
  fi
}

# Отказываемся от вложенных mountpoints и сабволумов: их перенос
# требует отдельного решения. Проверяем также симлинки в пути.
check_tree() {
  local src=$1 nested mounts
  [ -d "$src" ] && [ "$(realpath -e -- "$src")" = "$src" ] || die "необычный путь: $src"
  mounts=$(findmnt -rn -o TARGET)
  if printf '%s\n' "$mounts" | awk -v p="$src/" 'index($0,p)==1 {found=1} END {exit !found}'; then
    die "вложенная точка монтирования в $src"
  fi
  nested=$(find "$src" -xdev -mindepth 1 -type d -inum 256 -print -quit) || die "ошибка проверки $src"
  [ -z "$nested" ] || die "вложенный сабволум: $nested"
}

copy_tree() {
  local src=$1 dst=$2 rc=0
  rsync -aHAXx --numeric-ids --info=progress2 --delete-delay "$src/" "$dst/" || rc=$?
  if [ "$rc" -eq 24 ] && [ "$ALLOW_ONLINE" = 1 ]; then
    warn "rsync: файлы исчезли во время копирования; возможна неполная копия"
  elif [ "$rc" -ne 0 ]; then
    die "rsync завершился с кодом $rc"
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
  info "нужно места: $need байт, свободно: $avail байт"
  if [ "$need" -gt "$avail" ]; then
    die "недостаточно свободного места"
  fi
}

update_fstab() {
  local fstab=/etc/fstab
  local ts backup tmp opts line i
  ts=$(date +%Y%m%d-%H%M%S)
  backup="/etc/fstab.bak.$ts"
  cp -a "$fstab" "$backup"
  info "бэкап fstab: $backup"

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
  findmnt --verify --tab-file "$tmp" || die "проверка нового fstab не прошла; исходный файл сохранён"
  sync -f "$tmp"
  mv -T -- "$tmp" "$fstab"
  FSTAB_TMP=""
  sync -f /etc

}

main_setup() {
  if [ "$SYSTEMD_ACTIVE" = 1 ] && [ "$ALLOW_ONLINE" = 0 ]; then
    cat >&2 <<EOF
ERROR: systemd активен, система работает.

Скрипт копирует /var/log и /home "на ходу". Для свежей системы это обычно
не страшно, но правильнее загрузиться в минимальный шелл:
  GRUB -> e -> в конец строки linux добавить: rw init=/bin/bash -> Ctrl+X
и запустить скрипт там.

Если всё же нужно на живой системе, добавь --online
EOF
    exit 1
  fi

  if [ "$SYSTEMD_ACTIVE" = 1 ]; then
    if pgrep -x apt >/dev/null 2>&1 || pgrep -x apt-get >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1; then
      die "apt/dpkg сейчас работает, дождись завершения"
    fi
  fi

  get_root_info
  mount_top

  info "устройство: $DEV"
  info "корневой сабволум: $ROOTSUB (UUID $UUID)"
  info "создаём/используем: ${SUBVOLS[*]}"

  command -v rsync >/dev/null || die "установи rsync до миграции: apt install rsync"
  local i mp name fsroot
  for i in "${!MOUNTS[@]}"; do
    mp=${MOUNTS[$i]}
    name=${SUBVOLS[$i]}
    if mountpoint -q "$mp"; then
      fsroot=$(findmnt -no FSROOT -M "$mp" 2>/dev/null || true)
      if [ "$fsroot" = "/$name" ] && [ "$(findmnt -no UUID -M "$mp")" = "$UUID" ]; then
        info "$mp уже смонтирован как $name — перенос пропускаю"
        ALREADY[$i]=1
      else
        die "$mp уже является точкой монтирования ($fsroot), это не $name"
      fi
    else
      if findmnt --fstab -rn -M "$mp" >/dev/null 2>&1 && [ "$RESUME" != 1 ]; then
        die "$mp уже указан в fstab; проверь конфигурацию"
      fi
      check_tree "$mp"
      [ "$(stat -c %i "$mp")" != 256 ] || die "$mp уже является сабволумом"
      if [ -e "$TOP/$name" ] && [ "$RESUME" != 1 ]; then
        die "$name уже существует; проверь данные, для прерванной миграции используй --resume"
      fi
    fi
  done

  space_check

  echo
  info "план:"
  for i in "${!MOUNTS[@]}"; do
    if [ "${ALREADY[$i]}" = 1 ]; then
      printf '    %-12s уже смонтирован\n' "${MOUNTS[$i]}"
    else
      printf '    %-12s -> %-7s (копия + fstab)\n' "${MOUNTS[$i]}" "${SUBVOLS[$i]}"
    fi
  done
  echo

  if [ "$ASSUME_YES" = 0 ]; then
    local answer
    read -r -p "Продолжить? напиши yes: " answer
    if [ "$answer" != "yes" ]; then
      info "отменено"
      exit 1
    fi
  fi

  if [ "$SNAPSHOT" = 1 ]; then
    local snap
    snap="$TOP/$ROOTSUB-before-subvols-$(date +%Y%m%d-%H%M%S)"
    btrfs subvolume snapshot -r "$TOP/$ROOTSUB" "$snap"
    info "снимок: $snap"
  fi

  if [ "${ALREADY[2]}" = 0 ]; then
    stop_logs
  fi

  WORK=$(mktemp -d /mnt/btrfs-work.XXXXXX) || die "mktemp не сработал"

  for i in "${!MOUNTS[@]}"; do
    name=${SUBVOLS[$i]}
    mp=${MOUNTS[$i]}

    if [ "${ALREADY[$i]}" = 1 ]; then
      continue
    fi

    if btrfs subvolume show "$TOP/$name" >/dev/null 2>&1; then
      info "сабволум $name уже существует"
    else
      if [ -e "$TOP/$name" ]; then
        die "$TOP/$name уже существует, но это не btrfs-сабволум"
      fi
      btrfs subvolume create "$TOP/$name"
      info "создан $name"
    fi

    local dst
    dst="$WORK/${name#@}"
    mkdir -p "$dst"
    mount -o "subvol=$name" "$DEV" "$dst"
    CLEANUP_MOUNTS+=("$dst")
    check_tree "$dst"

    if [ -n "$(ls -A "$dst")" ]; then
      info "$name уже содержит данные — досинхронизирую"
    fi
    info "копирую $mp -> $name"
    if [ "$mp" = "/home" ] && [ "$SYSTEMD_ACTIVE" = 1 ]; then
      warn "в /home могут быть активные сессии/открытые БД — лучше закрыть их"
    fi
    copy_tree "$mp" "$dst"
  done

  # Финальный проход непосредственно перед фиксацией fstab.
  for i in "${!MOUNTS[@]}"; do
    [ "${ALREADY[$i]}" = 0 ] || continue
    name=${SUBVOLS[$i]}
    copy_tree "${MOUNTS[$i]}" "$WORK/${name#@}"
  done
  sync -f "$TOP"
  update_fstab

  echo
  info "готово. fstab обновлён."
  cat <<EOF

Дальше:
  1) перезагрузиться:  reboot          (из init=/bin/bash: sync; reboot -f)
  2) проверить:        findmnt -t btrfs
  3) после успешной загрузки удалить старые скрытые копии:
       sudo bash "$SELF" --clean-old
  4) до перезагрузки не запускай apt/dpkg.
EOF
}

main_clean() {
  get_root_info
  mount_top

  info "чищу старые скрытые копии внутри $ROOTSUB"
  local i mp name fsroot old answer
  for i in "${!MOUNTS[@]}"; do
    mp=${MOUNTS[$i]}
    name=${SUBVOLS[$i]}

    if ! mountpoint -q "$mp"; then
      warn "$mp не смонтирован — пропускаю"
      continue
    fi

    fsroot=$(findmnt -no FSROOT -M "$mp" 2>/dev/null || true)
    if [ "$fsroot" != "/$name" ] || [ "$(findmnt -no UUID -M "$mp")" != "$UUID" ]; then
      warn "$mp -> $fsroot, ожидался /$name — пропускаю"
      continue
    fi

    old="$TOP/$ROOTSUB$mp"
    if [ ! -d "$old" ]; then
      info "нет каталога $old — пропускаю"
      continue
    fi
    check_tree "$old"
    [ "$(stat -c %i "$old")" != 256 ] || die "$old является сабволумом"
    if [ -z "$(ls -A "$old")" ]; then
      info "$old уже пуст"
      continue
    fi

    info "старое: $old ($(du -sh "$old" | cut -f1)), новое: $mp ($(du -sh "$mp" | cut -f1))"
    if [ "$ASSUME_YES" = 0 ]; then
      read -r -p "Удалить содержимое? [y/N] " answer || true
      case "${answer:-}" in
        y|Y|yes|YES) ;;
        *) info "пропускаю"; continue ;;
      esac
    fi

    if find "$old" -xdev -mindepth 1 -delete; then
      info "очищено: $old"
    else
      warn "не удалось полностью очистить $old (вложенные сабволумы?)"
    fi
  done

  info "готово"
}

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "запускать нужно от root (sudo bash $0 ...)"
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
    *)              die "неизвестный аргумент: $1 (см. --help)" ;;
  esac
  shift
done

need_root
[ -z "$COMPRESS" ] || [[ "$COMPRESS" =~ ^(zstd|zlib|lzo)(:[0-9]+)?$ ]] || die "недопустимый параметр compress"
ensure_proc
try_remount_rw
exec 9>/etc/.add-btrfs-subvols.lock
flock -n 9 || die "другой экземпляр скрипта уже работает"
detect_systemd

if [ "$CLEAN_OLD" = 1 ]; then
  main_clean
else
  main_setup
fi
