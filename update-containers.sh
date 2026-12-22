#!/usr/bin/env bash
# update-containers.sh - check, update and restart the LXC containers on this Proxmox host
#
# USAGE
#   bash update-containers.sh          Run as root in a terminal; it guides you through.
#   bash update-containers.sh --help   Show this page.
#
# WHAT HAPPENS
#   1. Check     Every running container is checked for updates and listed.
#                Nothing is changed in this step.
#   2. Update?   Y  update all that have updates
#                E  exclude some first (you're asked which)
#                N  don't update
#   3. Update    Each container is protected first, then updated:
#                - a snapshot, if its storage supports them (instant, rolls back fast)
#                - otherwise a backup to a backup storage you choose (asked once)
#                - if neither works, you're asked: Y update it anyway, A same for
#                  all the rest, N skip it (default)
#   4. Restart?  I  restart the ones that need it
#                A  restart all
#                C  choose which
#                N  no restarts (default)
#                "Need it": a program still runs an old copy of an updated library
#                or program (glibc, OpenSSL...), or the distro has flagged a reboot.
#   5. Summary   What happened to each container, and how to roll back.
#
# CHOOSING CONTAINERS (for E and C)
#   Comma-separated, no spaces. Each item is an ID (184), a range (100-110) or a
#   container name (jellyfin). Examples:  102,104   100-110   jellyfin,120
#   Typos are explained and you're asked again. Press Enter to go back.
#
# SAFETY
#   - Nothing changes until you answer Y (or E, then Y) in step 2.
#   - Stopped containers are never updated or started.
#   - Snapshots are named preupd_<date>_<time>. Roll back with: pct rollback <ID> <name>
#   - Backups are noted "before package update <date>_<time>" and restore from the web
#     UI (container -> Backup -> Restore). They never trigger pruning of older backups.
#     The first time a backup is needed, you're asked which backup storage to use
#     (e.g. a Proxmox Backup Server); that choice is used for the rest of the run.
#   - Config files you've edited are normally kept, with the new version saved beside
#     them (.dpkg-dist, .apk-new, .rpmnew, .pacnew). Occasionally an RPM package
#     replaces yours instead and saves it as .rpmsave.
#   - Containers in UPDATE_LAST (set near the top of the script, e.g. your DNS server)
#     are handled last.
#   - OS packages only. Apps installed by scripts, pip, docker or a downloaded binary
#     need their own update method.
#   - Containers share the host's kernel, so kernel updates never apply to them.
#
# SUPPORTED DISTROS
#   apt      Debian, Ubuntu, Devuan, TurnKey Linux
#   apk      Alpine
#   dnf      Fedora, Rocky Linux, AlmaLinux, CentOS Stream (yum on older RHEL-family)
#   pacman   Arch Linux
#   zypper   openSUSE Leap and Tumbleweed
#   Others (e.g. Gentoo) are shown as unsupported and skipped.
#
# FILES
#   /var/log/ct-updates/<date>_<time>-<ID>.log   Full output of each container's update.
#
# EXIT STATUS
#   0  Done, nothing failed.     1  An update or restart failed.
#   2  Not root, no terminal, or an unknown option.     130  Stopped with Ctrl-C.

# Error on unset variables. No "set -e": one failed container shouldn't stop the rest.
set -u

# Containers to handle LAST, separated by spaces, e.g. UPDATE_LAST="115". Put your DNS
# server here, so the other containers can still reach the package mirrors while it
# updates and restarts. Empty = plain ID order.
UPDATE_LAST=""

LOGDIR=/var/log/ct-updates

# Print the comment block at the top of this file without the leading "# ".
show_help(){ awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; }

# ---------- Start-up checks ----------
# The only option is --help. Phone keyboards turn "--" into a dash (— or –), so accept those.
if (( $# > 0 )); then
  a=${1/#—/--}; a=${a/#–/--}
  case $a in
    -h|--help) show_help; exit 0 ;;
    *) echo "This script has no options: just run it and answer the questions (--help explains)."
       exit 2 ;;
  esac
fi
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 2; }
[[ -t 0 ]]        || { echo "This script asks questions as it runs, so start it from a terminal."; exit 2; }

# ---------- Commands run INSIDE the containers ----------
# These run with "sh", not bash, because Alpine and minimal images have no bash.
# The single quotes keep them unexpanded here; variables like $ID expand inside the container.

# Print the first package manager found. dnf is checked before yum because Fedora has both.
DETECT='for p in apt-get apk dnf yum pacman zypper; do
  command -v "$p" >/dev/null 2>&1 && { echo "$p"; exit 0; }
done; echo none'

# Print "yes" if the container should be restarted, else "no". Two signs:
#  1. /var/run/reboot-required exists. Ubuntu creates it when an update asks for a reboot.
#  2. A running program still uses a DELETED file from a system folder. When a package
#     replaces a library or program, the old file is deleted but stays in use until the
#     program restarts; /proc/<pid>/maps then lists it with "(deleted)" at the end.
#     needrestart and "zypper ps" use the same idea. It works on every distro.
NEEDS_RESTART='[ -f /var/run/reboot-required ] && { echo yes; exit 0; }
for m in /proc/[0-9]*/maps; do
  grep -qE " /(usr/)?(lib|lib64|libexec|bin|sbin)/.* \(deleted\)$" "$m" 2>/dev/null && { echo yes; exit 0; }
done
echo no'

# CHECK_CMD: refresh the package lists and print how many updates are waiting.
# Prints ERR if the lists can't be refreshed (no network, broken mirror),
# or ? if the number can't be known in advance.
declare -A CHECK_CMD UPGRADE_CMD

# apt: simulate (-s) the upgrade and count the "Inst" lines (one per package to install/upgrade).
CHECK_CMD[apt-get]='apt-get update -qq >/dev/null 2>&1 || { echo ERR; exit 1; }
apt-get -s dist-upgrade 2>/dev/null | grep -c "^Inst"'

# apk: simulate the upgrade and count the "Upgrading" lines.
CHECK_CMD[apk]='apk update -q >/dev/null 2>&1 || { echo ERR; exit 1; }
apk upgrade --simulate 2>/dev/null | grep -c "Upgrading"'

# dnf/yum: check-update lists one "name.arch  version  repo" line per pending update.
CHECK_CMD[dnf]='dnf -q makecache >/dev/null 2>&1 || { echo ERR; exit 1; }
dnf -q check-update 2>/dev/null | grep -cE "^[^ ]+\.(x86_64|aarch64|noarch|i686|armv7hl|ppc64le|s390x) "'
CHECK_CMD[yum]='yum -q makecache >/dev/null 2>&1 || { echo ERR; exit 1; }
yum -q check-update 2>/dev/null | grep -cE "^[^ ]+\.(x86_64|aarch64|noarch|i686|armv7hl|ppc64le|s390x) "'

# pacman: sync a TEMPORARY copy of the package database and list updates from that.
# Running a plain "pacman -Sy" without upgrading is a "partial upgrade" on Arch, which can
# break the system the next time a package is installed, so the real database is left alone.
CHECK_CMD[pacman]='T=$(mktemp -d) && ln -s /var/lib/pacman/local "$T/local" || { echo ERR; exit 1; }
if pacman -Sy --dbpath "$T" --logfile /dev/null >/dev/null 2>&1; then
  pacman -Qu --dbpath "$T" 2>/dev/null | wc -l
else echo ERR; fi
rm -rf "$T"'

# zypper: on Leap, list-updates shows one "v | ..." row per update. Tumbleweed (and Slowroll)
# upgrade with "dup", which list-updates doesn't count reliably, so report "?".
CHECK_CMD[zypper]='zypper -nq refresh >/dev/null 2>&1 || { echo ERR; exit 1; }
. /etc/os-release
case "$ID" in
  *tumbleweed*|*slowroll*) echo "?" ;;
  *) zypper -nq list-updates 2>/dev/null | grep -c "^v " ;;
esac'

# UPGRADE_CMD: install all updates without any prompts.

# apt:
#   DEBIAN_FRONTEND=noninteractive  -> package setup questions take their default answer
#   NEEDRESTART_MODE=a              -> needrestart (if installed) restarts services without asking
#   APT_LISTCHANGES_FRONTEND=none   -> apt-listchanges (if installed) doesn't show news in a pager
#   UCF_FORCE_CONFFOLD=1            -> config files handled by ucf also keep your version
#   --force-confdef/--force-confold -> config files you edited are kept (new one saved as .dpkg-dist);
#                                      ones you didn't edit get the new version
#   dist-upgrade                    -> all updates, including ones that add or remove packages
#   autoremove / clean              -> remove unneeded packages and the downloaded .deb cache
UPGRADE_CMD[apt-get]='export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a APT_LISTCHANGES_FRONTEND=none UCF_FORCE_CONFFOLD=1
apt-get update -q &&
apt-get -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade &&
apt-get -y -q autoremove &&
apt-get clean'

# apk: -U refreshes the package index, then upgrade installs everything newer.
UPGRADE_CMD[apk]='apk -U upgrade'

# dnf: --refresh fetches fresh metadata first; autoremove drops unneeded packages;
# "clean packages" deletes downloaded packages but keeps the metadata cache.
UPGRADE_CMD[dnf]='dnf -y upgrade --refresh && dnf -y autoremove && dnf clean packages'
UPGRADE_CMD[yum]='yum -y update && yum clean packages'

# pacman: update the Arch signing keys first (outdated keys are a common cause of failed
# Arch updates), then upgrade everything. --needed skips the keyring if it's already current.
UPGRADE_CMD[pacman]='pacman -Sy --noconfirm --needed archlinux-keyring && pacman -Su --noconfirm'

# zypper: Leap uses "update", Tumbleweed/Slowroll use "dup" (distribution upgrade).
#   -n                           -> non-interactive
#   --auto-agree-with-licenses   -> accept package licences (some packages ask)
# Exit code 103 means zypper updated itself and must run again, so run once more.
# Exit codes 100/101/102/106 are informational (updates available, security updates
# available, reboot suggested, a repo was skipped), not failures.
UPGRADE_CMD[zypper]='. /etc/os-release
case "$ID" in *tumbleweed*|*slowroll*) a=dup ;; *) a=update ;; esac
zypper -n refresh || exit 1
zypper -n --no-refresh "$a" --auto-agree-with-licenses; rc=$?
if [ "$rc" -eq 103 ]; then zypper -n --no-refresh "$a" --auto-agree-with-licenses; rc=$?; fi
case "$rc" in 0|100|101|102|106) exit 0 ;; *) exit "$rc" ;; esac'

# ---------- Helpers ----------

# ask "<prompt>" <letters> [default]: read a one-letter answer into ANSWER (lower case).
# Asks again until the answer is one of the letters. Enter gives the default, if there is one.
ask(){
  local prompt=$1 valid=$2 def=${3:-} a
  while true; do
    if ! read -r -p "$prompt" a; then echo; echo "No input — stopping."; exit 130; fi
    a=${a,,}; a=${a// /}
    [[ -z $a ]] && a=$def
    if [[ ${#a} -eq 1 && $valid == *"$a"* ]]; then ANSWER=$a; return; fi
    echo "Please type $(sed 's/./&, /g; s/, $//; s/, \([^,]*\)$/ or \1/' <<<"${valid^^}")."
  done
}

# has <word> <list...>: true if word is one of the list items.
has(){ local x=$1; shift; [[ " $* " == *" $x "* ]]; }

# label <id>: "107 jellyfin"
label(){ echo "$1 ${NAME[$1]:-?}"; }

# resolve_list "102,104-110,jellyfin": turn a typed list into container IDs (in RESOLVED).
# Each item must be an ID, a range or a name of an existing container. On a problem it
# prints why and returns 1, so the caller can ask again.
resolve_list(){
  local list=$1 item id a b found items
  RESOLVED=()
  [[ $list == *' '* ]] && { echo "No spaces please: separate with commas only."; return 1; }
  [[ $list == ,* || $list == *, || $list == *,,* ]] && {
    echo "'$list' has an empty item (check the commas)."; return 1; }
  IFS=',' read -ra items <<<"$list"
  for item in "${items[@]}"; do
    found=0
    if [[ $item =~ ^([0-9]+)-([0-9]+)$ ]]; then                  # a range like 100-110
      a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
      (( a <= b )) || { echo "Range $item goes backwards (use $b-$a)."; return 1; }
      for id in "${ALL[@]}"; do
        (( id >= a && id <= b )) && { has "$id" "${RESOLVED[@]}" || RESOLVED+=("$id"); found=1; }
      done
      (( found )) || { echo "No containers in range $item."; return 1; }
    elif [[ $item =~ ^[0-9]+$ ]]; then                            # an ID like 184
      for id in "${ALL[@]}"; do
        (( id == 10#$item )) && { has "$id" "${RESOLVED[@]}" || RESOLVED+=("$id"); found=1; }
      done
      (( found )) || { echo "There's no container $item."; return 1; }
    elif [[ $item =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then          # a name like jellyfin
      for id in "${ALL[@]}"; do                                   # names ignore upper/lower case
        [[ ${NAME[$id],,} == "${item,,}" ]] && { has "$id" "${RESOLVED[@]}" || RESOLVED+=("$id"); found=1; }
      done
      (( found )) || { echo "No container is named '$item'."; return 1; }
    else
      echo "'$item' isn't a container ID, range (100-110) or name."; return 1
    fi
  done
}

# in_ct <id> "<command>": run a command inside a container with sh.
# </dev/null means nothing in there can read your keyboard: if a package asks a question,
# it gets "no input" and carries on (or fails) instead of waiting for an answer you can't see.
in_ct(){ pct exec "$1" -- sh -c "$2" </dev/null; }

# needs_restart <id>: true if NEEDS_RESTART says "yes" inside that container.
needs_restart(){ [[ $(in_ct "$1" "$NEEDS_RESTART" 2>/dev/null) == yes ]]; }

# restart_ct <id>: restart one container and confirm it comes back. Sets RRES.
restart_ct(){
  local ct=$1 _
  echo "  restarting $(label "$ct")"
  # pct reboot shuts the container down cleanly and starts it again.
  if pct reboot "$ct" >/dev/null 2>&1; then
    for _ in $(seq 1 60); do                       # confirm it's running again (up to 60 s)
      [[ $(pct status "$ct" 2>/dev/null | awk '{print $2}') == running ]] && { RRES[$ct]="restarted"; return; }
      sleep 1
    done
  fi
  RRES[$ct]="RESTART FAILED — check: pct status $ct"
  FAILED=$((FAILED+1))
}

# pick_backup_store: choose where backups go, once per run. Sets BACKUP_STORE (or leaves it
# empty). "pvesm status --content backup" lists storages that can hold backups.
pick_backup_store(){
  local names=() types=() name type st i choice
  (( BACKUP_ASKED )) && return
  BACKUP_ASKED=1
  while read -r name type st _; do
    [[ $st == active ]] && { names+=("$name"); types+=("$type"); }
  done < <(pvesm status --content backup 2>/dev/null | awk 'NR>1')

  if (( ${#names[@]} == 0 )); then
    echo "  No backup storage found, so no backup can be taken."; return
  fi
  # Always ask (once per run): the right choice depends on the setup, and a local storage
  # could fill the host's disk.
  echo "  Containers that can't be snapshotted can be backed up instead. Back up to:"
  for i in "${!names[@]}"; do echo "    $((i+1)) = ${names[$i]} (${types[$i]})"; done
  echo "    N = don't back up"
  while true; do
    read -r -p "  Choice [1-${#names[@]}/N]: " choice || choice=n
    choice=${choice,,}
    [[ $choice == n ]] && { echo "  -> No backups."; return; }
    if [[ $choice =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#names[@]} )); then
      BACKUP_STORE=${names[$((choice-1))]}; echo "  -> Backing up to '$BACKUP_STORE'."; return
    fi
    echo "  Please type a number from 1 to ${#names[@]}, or N."
  done
}

# protect_ct <id>: make a way back before updating. Returns 0 to go ahead, 1 to skip.
# Snapshot first; if the storage can't do that, a backup; if that's not possible either,
# ask whether to update without one.
protect_ct(){
  local ct=$1 rc
  if pct snapshot "$ct" "$SNAP" --description "Before package update $STAMP" >/dev/null 2>&1; then
    echo "  snapshot $SNAP created"
    SNAPPED+=("$ct"); PROT[$ct]=snapshot; return 0
  fi
  echo "  A snapshot isn't possible (this container's storage doesn't support them)."

  if (( UNPROTECTED_OK )); then
    echo "  -> Updating without a backup (you chose A)."; PROT[$ct]=none; return 0
  fi

  pick_backup_store
  if [[ -n $BACKUP_STORE ]]; then
    # vzdump makes the backup. In "snapshot" mode it pauses the container briefly when its
    # storage can't snapshot. --remove 0: don't prune older backups to make room.
    echo "  Backing up to '$BACKUP_STORE' instead (the container may pause briefly):"
    vzdump "$ct" --storage "$BACKUP_STORE" --mode snapshot --remove 0 \
      --notes-template "{{guestname}}: before package update $STAMP" </dev/null 2>&1 | sed -u 's/^/    | /'
    rc=${PIPESTATUS[0]}
    if (( rc == 0 )); then
      BACKED_UP+=("$ct"); PROT[$ct]=backup; return 0
    fi
    echo "  The backup failed (exit code $rc)."
  fi

  echo "  Update it anyway, without a snapshot or backup?"
  echo "    Y = yes   A = yes, and for all the rest   N = no, skip it (default)"
  ask "  Choice [Y/A/N]: " yan n
  case $ANSWER in
    y) PROT[$ct]=none; return 0 ;;
    a) PROT[$ct]=none; UNPROTECTED_OK=1; return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- Read the container list ----------
# pct list columns: VMID Status [Lock] Name. The name is always the last column.
declare -A NAME STATUS PM COUNT PEND STATE RES RRES
ALL=()
while read -r id st nm; do
  ALL+=("$id"); STATUS[$id]=$st; NAME[$id]=$nm
done < <(pct list 2>/dev/null | awk 'NR>1{print $1, $2, $NF}')
(( ${#ALL[@]} > 0 )) || { echo "No containers found."; exit 0; }

# Order: everything not in UPDATE_LAST first, then the UPDATE_LAST ones.
ORDER=()
for id in "${ALL[@]}"; do has "$id" $UPDATE_LAST || ORDER+=("$id"); done
for id in "${ALL[@]}"; do has "$id" $UPDATE_LAST && ORDER+=("$id"); done

FAILED=0
STAMP=$(date +%Y%m%d_%H%M)          # used in snapshot and log names
SNAP="preupd_$STAMP"                # snapshot names: a letter first, then letters/digits/-/_
SNAPPED=()          # containers that got a snapshot
BACKED_UP=()        # containers that got a backup instead
declare -A PROT     # how each updated container was protected: snapshot, backup or none
BACKUP_STORE=""     # backup storage to use when a snapshot isn't possible
BACKUP_ASKED=0      # 1 once the backup storage has been chosen (or found missing)
UNPROTECTED_OK=0    # 1 after answering A: update the rest without asking
IN_UPDATE=0

# Ctrl-C: say where things stand, since a container might be mid-update.
on_ctrl_c(){
  echo; echo "Stopped (Ctrl-C)."
  (( IN_UPDATE )) && echo "A container may have been mid-update. Check it, or roll back (snapshot) / restore (backup)."
  exit 130
}
trap on_ctrl_c INT

# ---------- Step 1: check ----------
# STATE per container: stopped, unsupported, checkfail, uptodate, pending (has updates),
# then later declined, excluded, nosnap, updated or failed.
echo "Checking ${#ORDER[@]} containers for updates (this changes nothing)..."
echo
printf '%-5s %-16s %-7s %s\n' ID NAME PKG STATUS
for ct in "${ORDER[@]}"; do
  pmshow="-"
  if [[ ${STATUS[$ct]} != running ]]; then
    STATE[$ct]=stopped; line="stopped — skipped"
  else
    pm=$(in_ct "$ct" "$DETECT" 2>/dev/null)
    if [[ -z $pm || -z ${UPGRADE_CMD[$pm]+set} ]]; then
      STATE[$ct]=unsupported; line="no supported package manager — skipped"
    else
      PM[$ct]=$pm; pmshow=${pm%-get}               # show "apt" rather than "apt-get"
      # tail/tr keep just the last line, without padding (wc adds spaces on some systems).
      n=$(in_ct "$ct" "${CHECK_CMD[$pm]}" 2>/dev/null | tail -1 | tr -d ' \r')
      COUNT[$ct]=$n
      case $n in
        ''|ERR)   STATE[$ct]=checkfail; line="check failed (couldn't refresh package lists) — skipped" ;;
        0)        STATE[$ct]=uptodate;  line="up to date" ;;
        '?')      STATE[$ct]=pending;   line="updates available (count unknown on Tumbleweed)" ;;
        *[!0-9]*) STATE[$ct]=checkfail; line="check gave unexpected output — skipped" ;;
        *)        STATE[$ct]=pending;   line="$n update(s)" ;;
      esac
      if [[ ${STATE[$ct]} != checkfail ]] && needs_restart "$ct"; then
        PEND[$ct]=yes; line="$line; restart pending"
      fi
    fi
  fi
  printf '%-5s %-16.16s %-7s %s\n' "$ct" "${NAME[$ct]}" "$pmshow" "$line"
done

# ---------- Step 2: update? ----------
TO_UPDATE=()
for ct in "${ORDER[@]}"; do [[ ${STATE[$ct]} == pending ]] && TO_UPDATE+=("$ct"); done

if (( ${#TO_UPDATE[@]} == 0 )); then
  echo; echo "Nothing to update."
fi
while (( ${#TO_UPDATE[@]} > 0 )); do
  echo
  echo "Ready to update ${#TO_UPDATE[@]} container(s), each with a snapshot first:"
  for ct in "${TO_UPDATE[@]}"; do echo "  $(label "$ct")"; done
  echo "  Y = update them"
  echo "  E = exclude some first"
  echo "  N = don't update"
  ask "Choice [Y/E/N]: " yen
  case $ANSWER in
    y) break ;;
    n) for ct in "${TO_UPDATE[@]}"; do STATE[$ct]=declined; done
       TO_UPDATE=(); echo "-> Not updating." ;;
    e)
      while true; do
        echo "Which containers to exclude? IDs, ranges or names, comma-separated (Enter = back)."
        read -r -p "Exclude: " list || list=""
        [[ -z $list ]] && break                       # back to the Y/E/N question
        resolve_list "$list" || { echo; continue; }   # the problem was printed; ask again
        dropped=(); others=()
        for ct in "${RESOLVED[@]}"; do
          if has "$ct" "${TO_UPDATE[@]}"; then dropped+=("$ct"); else others+=("$ct"); fi
        done
        if (( ${#dropped[@]} == 0 )); then
          echo "None of those are in the update list."; echo; continue
        fi
        keep=()
        for ct in "${TO_UPDATE[@]}"; do
          if has "$ct" "${dropped[@]}"; then STATE[$ct]=excluded; else keep+=("$ct"); fi
        done
        TO_UPDATE=("${keep[@]}")
        echo "-> Excluded: ${dropped[*]}"
        (( ${#others[@]} )) && echo "   (${others[*]} weren't in the update list anyway)"
        (( ${#TO_UPDATE[@]} )) || echo "Nothing left to update."
        break
      done ;;
  esac
done

# ---------- Step 3: update ----------
(( ${#TO_UPDATE[@]} )) && mkdir -p "$LOGDIR"
for ct in "${TO_UPDATE[@]}"; do
  echo
  echo "=== $(label "$ct") (${PM[$ct]%-get}) ==="

  # Make a way back first (snapshot, or backup), or skip if you said so.
  if ! protect_ct "$ct"; then
    STATE[$ct]=nosnap; echo "  -> Skipped."; continue
  fi

  # Run the update inside the container. Its output is shown as it happens (indented with |)
  # and saved to the log. PIPESTATUS[0] is the update's own exit code, not tee's or sed's.
  log="$LOGDIR/${STAMP}-${ct}.log"
  echo "  updating (also saved to $log):"
  IN_UPDATE=1
  in_ct "$ct" "${UPGRADE_CMD[${PM[$ct]}]}" 2>&1 | tee "$log" | sed -u 's/^/    | /'
  rc=${PIPESTATUS[0]}
  IN_UPDATE=0
  if (( rc == 0 )); then
    STATE[$ct]=updated
    if [[ ${COUNT[$ct]} =~ ^[0-9]+$ ]]; then RES[$ct]="updated (${COUNT[$ct]})"; else RES[$ct]="updated"; fi
    echo "  done"
    # Updates can leave programs running old code: check again.
    if needs_restart "$ct"; then PEND[$ct]=yes; else PEND[$ct]=""; fi
  else
    STATE[$ct]=failed; FAILED=$((FAILED+1))
    echo "  FAILED (exit code $rc) — see the output above, or $log"
  fi
done

# ---------- Step 4: restart? ----------
# Candidates: running containers that were checked and not excluded or failed.
CANDIDATES=(); NEED=()
for ct in "${ORDER[@]}"; do
  case ${STATE[$ct]} in
    uptodate|updated|declined|nosnap)
      CANDIDATES+=("$ct")
      [[ ${PEND[$ct]:-} == yes ]] && NEED+=("$ct") ;;
  esac
done
UPDATED=0
for ct in "${ORDER[@]}"; do [[ ${STATE[$ct]} == updated ]] && UPDATED=1; done

RLIST=()
# Ask if something was updated, or if anything already needs a restart.
if (( ${#CANDIDATES[@]} > 0 )) && (( UPDATED || ${#NEED[@]} > 0 )); then
  while true; do
    echo
    echo "Restart containers?"
    if (( ${#NEED[@]} )); then
      echo "Need a restart:"; for ct in "${NEED[@]}"; do echo "  $(label "$ct")"; done
    else
      echo "None need a restart."
    fi
    echo "  I = restart the ones that need it"
    echo "  A = restart all ${#CANDIDATES[@]}"
    echo "  C = choose which"
    echo "  N = no restarts (default)"
    ask "Choice [I/A/C/N]: " iacn n
    case $ANSWER in
      i) RLIST=("${NEED[@]}"); break ;;
      a) RLIST=("${CANDIDATES[@]}"); break ;;
      n) break ;;
      c)
        echo "Which containers? IDs, ranges or names, comma-separated (Enter = back)."
        read -r -p "Restart: " list || list=""
        [[ -z $list ]] && continue
        resolve_list "$list" || continue
        # Keep only candidates, in run order (DNS last).
        RLIST=(); others=()
        for ct in "${ORDER[@]}"; do
          has "$ct" "${RESOLVED[@]}" || continue
          if has "$ct" "${CANDIDATES[@]}"; then RLIST+=("$ct"); else others+=("$ct"); fi
        done
        (( ${#others[@]} )) && echo "Can't restart ${others[*]}: stopped, excluded, failed or unsupported."
        (( ${#RLIST[@]} )) && break
        ;;
    esac
  done
  if (( ${#RLIST[@]} )); then
    echo "-> Restarting: ${RLIST[*]}"
    for ct in "${RLIST[@]}"; do restart_ct "$ct"; done
  else
    echo "-> No restarts."
  fi
fi

# Containers that still need a restart but didn't get one.
RECOMMEND=()
for ct in "${NEED[@]}"; do has "$ct" "${RLIST[@]}" || { RECOMMEND+=("$ct"); RRES[$ct]="restart recommended"; }; done

# ---------- Step 5: summary ----------
echo
echo "========================================"
printf '%-5s %-16s %s\n' ID NAME RESULT
for ct in "${ORDER[@]}"; do
  case ${STATE[$ct]} in
    stopped)     r="stopped — skipped" ;;
    unsupported) r="no supported package manager — skipped" ;;
    checkfail)   r="check failed — skipped" ;;
    uptodate)    r="up to date" ;;
    declined)    r="not updated (you chose N)" ;;
    excluded)    r="excluded" ;;
    nosnap)      r="skipped (no snapshot or backup)" ;;
    updated)     r="${RES[$ct]}" ;;
    failed)      r="UPDATE FAILED — see $LOGDIR/${STAMP}-${ct}.log" ;;
    *)           r="?" ;;
  esac
  case ${PROT[$ct]:-} in                      # how it was protected, for updated/failed ones
    snapshot) r="$r [snapshot]" ;;
    backup)   r="$r [backup]" ;;
    none)     r="$r [no backup]" ;;
  esac
  [[ -n ${RRES[$ct]:-} ]] && r="$r; ${RRES[$ct]}"
  printf '%-5s %-16.16s %s\n' "$ct" "${NAME[$ct]}" "$r"
done
echo "========================================"

if (( ${#RECOMMEND[@]} )); then
  echo "Restart later with: pct reboot <ID>   (still needed: ${RECOMMEND[*]})"
fi
if (( ${#BACKED_UP[@]} )); then
  echo "Backed up to '$BACKUP_STORE': ${BACKED_UP[*]}"
  echo "  To restore one: web UI -> the container -> Backup -> \"before package update $STAMP\" -> Restore"
fi
if (( ${#SNAPPED[@]} )); then
  echo "Roll back a container:  pct rollback <ID> $SNAP"
  echo "Once everything works, remove the snapshots (they use disk space over time):"
  echo "  for ct in ${SNAPPED[*]}; do pct delsnapshot \$ct $SNAP; done"
fi

# Exit 1 if an update or restart failed, so the result is visible to other tools.
(( FAILED == 0 )) || exit 1
