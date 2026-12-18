#!/usr/bin/env bash
# Runs on one node, as root, from security-audit.sh (ssh ... bash -s): looks for signs of unknown access and changes
# nothing. Written after Contabo's notice of 2026-12-17 that master-1 and workers 1 to 3 may have been reachable by an
# unauthorized party in its November incident.
#
#   bash security-audit-node.sh KNOWN_FINGERPRINT...
#
# KNOWN_FINGERPRINT: SHA256 fingerprints of the SSH keys that are meant to be there (SSH_PRIVATE_KEY's public half).
# kube-tunnel's key is checked by its limits instead (contabo-k3s/ansible/api-tunnel.yml writes them).
#
# Read only: no file is written, no service touched, nothing installed. Output goes to a public workflow log, so it
# holds no address, no file contents, no password hash and no secret, only names, counts, dates, key fingerprints and
# file paths. One line per finding: "<section>\t<OK|LOOK|INFO>\t<text>". LOOK is something for a person to check, not
# proof of a break-in.
set -uo pipefail
export LC_ALL=C

KNOWN=("$@")
out() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
known_fp() { local f; for f in "${KNOWN[@]}"; do [[ $1 == "$f" ]] && return 0; done; return 1; }
fmt_date() { date -u -d "@$1" +%Y-%m-%d 2>/dev/null || echo unknown; }

# --- when the server was installed ------------------------------------------------------------------------------------
installed="$(stat -c %W / 2>/dev/null || echo 0)"
if [[ $installed == 0 || $installed == - ]]; then installed="$(stat -c %Y /etc/machine-id 2>/dev/null || echo 0)"; fi
out system INFO "installed about $(fmt_date "$installed"); kernel $(uname -r); up since $(uptime -s 2>/dev/null || echo unknown)"

# --- accounts ---------------------------------------------------------------------------------------------------------
uid0="$(awk -F: '$3 == 0 && $1 != "root" {print $1}' /etc/passwd | paste -sd, -)"
if [[ -n $uid0 ]]; then out accounts LOOK "accounts with uid 0 besides root: $uid0"; else out accounts OK "only root has uid 0"; fi
shells="$(awk -F: '$7 !~ /(nologin|false|sync|shutdown|halt)$/ {print $1}' /etc/passwd | paste -sd, -)"
out accounts INFO "accounts with a login shell: ${shells:-none}"
humans="$(awk -F: '$3 >= 1000 && $3 < 65534 {print $1}' /etc/passwd | paste -sd, -)"
out accounts INFO "regular accounts (uid 1000+): ${humans:-none}"
pw="$(awk -F: '$2 != "" && $2 !~ /^[!*]/ {print $1}' /etc/shadow | paste -sd, -)"
out accounts INFO "accounts with a usable password: ${pw:-none}"
root_change="$(awk -F: '$1 == "root" {print $3}' /etc/shadow)"
if [[ $root_change =~ ^[0-9]+$ ]]; then
  changed=$((root_change * 86400))
  line="root password last changed $(fmt_date "$changed")"
  if ((installed > 0 && changed > installed + 86400)); then
    out accounts LOOK "$line, after the install: was that you (Contabo panel or passwd)?"
  else
    out accounts OK "$line (at install)"
  fi
fi
for f in /etc/sudoers.d/*; do
  [[ -f $f ]] || continue
  owner="$(dpkg -S "$f" 2>/dev/null | cut -d: -f1)"
  out accounts INFO "sudoers file ${f##*/} (${owner:-not from a package})"
done

# --- SSH --------------------------------------------------------------------------------------------------------------
cfg="$(sshd -T 2>/dev/null)"
setting() { awk -v k="$1" '$1 == k {$1 = ""; sub(/^ /, ""); print; exit}' <<<"$cfg"; }
[[ -n $cfg ]] || out ssh LOOK "sshd -T gave no settings, so the SSH lines below are incomplete"
[[ $(setting passwordauthentication) == no ]] && out ssh OK "password login off" \
  || out ssh LOOK "password login is $(setting passwordauthentication)"
[[ $(setting kbdinteractiveauthentication) == no ]] && out ssh OK "keyboard-interactive login off" \
  || out ssh LOOK "keyboard-interactive login is $(setting kbdinteractiveauthentication)"
out ssh INFO "PermitRootLogin $(setting permitrootlogin)"
for k in authorizedkeyscommand trustedusercakeys authorizedprincipalsfile; do
  v="$(setting "$k")"
  if [[ -n $v && $v != none ]]; then out ssh LOOK "$k is set ($v)"; fi
done
keyfiles="$(setting authorizedkeysfile)"
out ssh INFO "AuthorizedKeysFile ${keyfiles:-default}"

# Every account's key files, as sshd would read them (relative paths are under the home directory).
while IFS=: read -r user _ _ _ _ home _; do
  for rel in ${keyfiles:-.ssh/authorized_keys .ssh/authorized_keys2}; do
    rel="${rel//%u/$user}"; rel="${rel//%h/$home}"; rel="${rel//%%/%}"
    if [[ $rel == /* ]]; then file="$rel"; else file="$home/$rel"; fi
    [[ -f $file ]] || continue
    total=0 known=0 unknown=()
    while IFS= read -r keyline; do
      [[ -z ${keyline// } || $keyline == \#* ]] && continue
      total=$((total + 1))
      fp="$(ssh-keygen -lf /dev/stdin <<<"$keyline" 2>/dev/null | awk '{print $2}')"
      if [[ $user == kube-tunnel ]]; then
        if [[ $keyline == 'restrict,port-forwarding,permitopen="127.0.0.1:6443",command="/usr/sbin/nologin" '* ]]; then
          known=$((known + 1))
        else
          unknown+=("${fp:-unreadable} (without kube-tunnel's limits)")
        fi
      elif [[ -n $fp ]] && known_fp "$fp"; then
        known=$((known + 1))
      else
        unknown+=("${fp:-unreadable}")
      fi
    done <"$file"
    modified="$(fmt_date "$(stat -c %Y "$file")")"
    if ((${#unknown[@]})); then
      out ssh LOOK "$user: $total key(s) in $file (changed $modified), ${#unknown[@]} not known: ${unknown[*]}"
    else
      out ssh OK "$user: $total key(s) in $file (changed $modified), all known"
    fi
    if [[ $user == kube-tunnel && $total -ne 1 ]]; then out ssh LOOK "kube-tunnel should have exactly 1 key, has $total"; fi
  done
done </etc/passwd

# Successful logins, from the auth log (rsyslog) or else the journal. Addresses are left out (public log).
logins="$( { zcat -f /var/log/auth.log* 2>/dev/null; journalctl -q -o cat _COMM=sshd-session _COMM=sshd 2>/dev/null; } \
  | grep -E 'Accepted (publickey|password|keyboard-interactive)' | sort -u)"
oldest_log="$(ls -tr /var/log/auth.log* 2>/dev/null | head -1)"
auth_since="$( [[ -n $oldest_log ]] && zcat -f "$oldest_log" 2>/dev/null | head -1 | grep -oE '^[0-9]{4}-[0-9]{2}-[0-9]{2}|^[A-Z][a-z]{2} +[0-9]+' )"
journal_since="$(journalctl -q --no-pager -o short-iso 2>/dev/null | head -1 | cut -c1-10)"
out logins INFO "auth log goes back to ${auth_since:-none}; journal to ${journal_since:-none} (older logins cannot be checked)"
pw_logins="$(grep -cE 'Accepted (password|keyboard-interactive)' <<<"$logins" || true)"
if ((pw_logins > 0)); then out logins LOOK "$pw_logins successful password login(s)"; else out logins OK "no successful password logins"; fi
declare -A by_fp=()
while IFS= read -r line; do
  [[ $line =~ Accepted\ publickey\ for\ ([^ ]+)\ .*(SHA256:[A-Za-z0-9+/=]+) ]] || continue
  key="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
  by_fp[$key]=$(( ${by_fp[$key]:-0} + 1 ))
done <<<"$logins"
for key in "${!by_fp[@]}"; do
  user="${key%% *}" fp="${key#* }"
  if known_fp "$fp" || [[ $user == kube-tunnel ]]; then
    out logins OK "$user with key $fp: ${by_fp[$key]} login(s)"
  else
    out logins LOOK "$user with an unknown key $fp: ${by_fp[$key]} login(s)"
  fi
done

# --- scheduled tasks and services -------------------------------------------------------------------------------------
from_pkg() { dpkg -S "$1" >/dev/null 2>&1; }
for f in /etc/crontab /etc/cron.d/* /etc/cron.hourly/* /etc/cron.daily/* /etc/cron.weekly/* /etc/cron.monthly/*; do
  [[ -f $f ]] || continue
  [[ ${f##*/} == .placeholder ]] && continue
  if from_pkg "$f"; then continue; fi
  out scheduled LOOK "cron file not from a package: $f (changed $(fmt_date "$(stat -c %Y "$f")"))"
done
for f in /var/spool/cron/crontabs/*; do
  [[ -f $f ]] && out scheduled LOOK "personal crontab of ${f##*/} (changed $(fmt_date "$(stat -c %Y "$f")"))"
done
atjobs="$(find /var/spool/cron/atjobs -type f ! -name '.SEQ' 2>/dev/null | wc -l)"
((atjobs > 0)) && out scheduled LOOK "$atjobs at job(s) waiting"
while IFS= read -r unit; do
  [[ -z $unit ]] && continue
  path="$(systemctl show -P FragmentPath "$unit" 2>/dev/null)"
  if [[ -n $path ]] && ! from_pkg "$path"; then out scheduled INFO "timer not from a package: $unit ($path)"; fi
done < <(systemctl list-timers --all --no-legend --plain 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i ~ /\.timer$/) {print $i; break}}')
for f in /etc/systemd/system/*.service /etc/systemd/system/*.timer /etc/systemd/system/*.path /etc/systemd/system/*.socket; do
  [[ -f $f && ! -L $f ]] || continue
  out services INFO "unit not from a package: ${f##*/} (changed $(fmt_date "$(stat -c %Y "$f")"))"
done
for f in /etc/rc.local /etc/profile.d/* /root/.bashrc /root/.profile; do
  [[ -f $f ]] || continue
  from_pkg "$f" && continue
  [[ $f == /root/.* ]] && { out startup INFO "$f changed $(fmt_date "$(stat -c %Y "$f")")"; continue; }
  out startup LOOK "start-up script not from a package: $f"
done

# --- libraries, binaries --------------------------------------------------------------------------------------------
if [[ -s /etc/ld.so.preload ]]; then
  out binaries LOOK "/etc/ld.so.preload loads: $(grep -v '^#' /etc/ld.so.preload | paste -sd, -)"
else
  out binaries OK "/etc/ld.so.preload empty or absent"
fi
pkgs=(openssh-server openssh-client sudo passwd login util-linux procps coreutils bash libc-bin libpam-modules
  libpam-runtime cron systemd iproute2 net-tools findutils grep sed gawk tar curl wget)
installed_pkgs=()
for p in "${pkgs[@]}"; do
  [[ $(dpkg-query -W -f='${Status}' "$p" 2>/dev/null) == *'ok installed'* ]] && installed_pkgs+=("$p")
done
# Lines with " c " are configuration files, changed on purpose by setup; any other mismatch is a changed binary.
changed="$(dpkg --verify "${installed_pkgs[@]}" 2>/dev/null | awk '$2 != "c" && $1 ~ /5/ {print $NF}')"
if [[ -n $changed ]]; then
  out binaries LOOK "system files that differ from their package: $(paste -sd, - <<<"$changed")"
else
  out binaries OK "${#installed_pkgs[@]} core packages match their checksums"
fi
# Merged /usr: packages list /bin/x and /sbin/x, which live in /usr/bin and /usr/sbin.
owned="$(cat /var/lib/dpkg/info/*.list 2>/dev/null | sed -E 'p; s#^/(bin|sbin|lib|lib64)/#/usr/\1/#' | sort -u)"
for dir in /usr/bin /usr/sbin /bin /sbin /usr/local/bin /usr/local/sbin; do
  [[ -d $dir && ! -L $dir ]] || continue
  # Links into /etc/alternatives are update-alternatives' own, not in any package's file list.
  extra="$(find "$dir" -maxdepth 1 \( -type f -o -type l \) -printf '%p\t%l\n' 2>/dev/null | awk -F'\t' '$2 !~ /^\/etc\/alternatives\//' \
    | cut -f1 | sort | comm -23 - <(printf '%s\n' "$owned") || true)"
  [[ -z $extra ]] || out binaries INFO "$dir has files not from a package: $(sed 's#.*/##' <<<"$extra" | paste -sd, -)"
done
k3s_bin=/usr/local/bin/k3s
if [[ -x $k3s_bin ]]; then
  out k3s INFO "version $($k3s_bin --version 2>/dev/null | awk 'NR == 1 {print $3}') sha256 $(sha256sum "$k3s_bin" | cut -d' ' -f1)"
fi
for dir in /var/lib/rancher/k3s/server/manifests /var/lib/rancher/k3s/agent/pod-manifests; do
  [[ -d $dir ]] || continue
  names="$(find "$dir" -type f -printf '%P (%TY-%Tm-%Td)\n' 2>/dev/null | sort | paste -sd, -)"
  out k3s INFO "$dir: ${names:-empty}"
done

# --- what is running --------------------------------------------------------------------------------------------------
miners='xmrig|kinsing|kdevtmpfsi|minerd|cpuminer|xmr-stak|kthreaddk|ddgs|sysupdate|networkservice|watchbog'
flagged=0
for proc in /proc/[0-9]*; do
  pid="${proc#/proc/}"
  exe="$(readlink "$proc/exe" 2>/dev/null)" || continue
  name="$(cat "$proc/comm" 2>/dev/null)"
  in_pod=false
  grep -qE 'kubepods|containerd' "$proc/cgroup" 2>/dev/null && in_pod=true
  reason=''
  if [[ $name =~ ^($miners)$ || ${exe##*/} =~ ^($miners)$ ]]; then reason='known miner name'
  elif [[ $exe == /tmp/* || $exe == /var/tmp/* || $exe == /dev/shm/* ]]; then reason='runs from a temporary folder'
  elif ! $in_pod && [[ $exe == *' (deleted)' ]]; then reason='program file deleted'
  fi
  if [[ -n $reason ]]; then
    flagged=$((flagged + 1))
    out processes LOOK "pid $pid $name ($exe): $reason$($in_pod && echo ', in a container')"
  fi
done
((flagged == 0)) && out processes OK "no process from a temporary folder, deleted file or known miner name"
load="$(cut -d' ' -f1-3 /proc/loadavg)"
top="$(ps -eo comm,%cpu --sort=-%cpu --no-headers | head -5 | awk '{printf "%s %s%%, ", $1, $2}')"
out processes INFO "load $load; top CPU: ${top%, }"
tmpexec="$(find /tmp /var/tmp /dev/shm -xdev -type f \( -perm -u+x -o -perm -g+x -o -perm -o+x \) 2>/dev/null | head -20)"
if [[ -n $tmpexec ]]; then
  out files LOOK "programs in temporary folders: $(paste -sd, - <<<"$tmpexec")"
else
  out files OK "no programs in /tmp, /var/tmp or /dev/shm"
fi

# --- listening ports (addresses replaced by their kind) ---------------------------------------------------------------
scope() {
  case "$1" in
    0.0.0.0|'*'|'[::]'|::) echo all ;;
    127.*|'[::1]'|::1) echo loopback ;;
    10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|'[fe80'*|fe80*) echo private ;;
    *) echo public ;;
  esac
}
while read -r _ _ _ local _ users; do
  addr="${local%:*}" port="${local##*:}"
  prog="$(sed -nE 's/.*\(\("([^"]+)".*/\1/p' <<<"$users")"
  printf '%s\t%s\t%s\n' "$port" "$(scope "${addr%%%*}")" "${prog:-?}"
done < <(ss -Hltnp 2>/dev/null) | sort -n -u | awk -F'\t' '{printf "%s/%s %s, ", $1, $2, $3}' \
  | sed 's/, $//' | while IFS= read -r ports; do out ports INFO "TCP listening (port/bound to, program): $ports"; done
exit 0
