#!/usr/bin/env bash
# Installs the tools in tools.conf on the worker-4 desktop (docs/contabo-worker-4-desktop.md, Tools), as root inside
# the pod, with no image build. "Ubuntu Desktop - Management" (action install-tools, desktop-ctl.sh) copies this
# directory to /var/lib/desktop/tools on the desktop's volume and runs it; the chart's start hook
# (templates/statefulset.yaml, tools.reinstallAtStart) runs the copy there again at every pod start, because a new pod
# starts from the image and everything outside the volume is gone.
#
#   install-tools.sh             install or update: refreshes the package lists, resolves "latest", downloads what is
#                                new, and fails if any tool could not be installed
#   install-tools.sh --at-start  the start hook: reinstalls what was installed last time from the cache on the volume
#                                (packages, the Chrome key, the AWS zip, the release files), going to the internet only
#                                for what is not cached; never fails the pod
#   install-tools.sh --status    what is installed and cached, changes nothing
#
# The desktop's tool cache (TOOL_CACHE_URL in tools.conf, KAN-255; the tool-cache Deployment next to the desktop, chart
# deploy/minikube/ubuntu-desktop-tool-cache) is set up first, so the installs below already go through it, each with the
# internet as the fallback when the cache does not answer:
#   pip        /etc/pip.conf: the cache's index first, PyPI's as an extra index (pip skips an index it cannot reach)
#   npm, npx   small launchers: the cache as the registry while its /healthz answers, npm's own registry otherwise
#   apt        Ubuntu's archives through APT's mirror list (mirror+file): the cache first, the archive next
#   Terraform  a launcher: `terraform init` first copies the providers it needs from the cache into a local mirror
#              (~/.cache/tool-cache/terraform), and the registry stays the other source
#   images     containerd (certs.d hosts.toml) and BuildKit (buildkitd.toml) list the cache as each registry's mirror;
#              both go to the registry when the mirror fails (the desktop has no container runtime of its own)
# The settings are outside the volume, so the start hook writes them again at every pod start.
#
# Every download is checked before it is used, and checked again when it is reused from the cache:
#   Ubuntu packages, Chrome  APT's own signature checks (Chrome: Google's key, its fingerprint checked here)
#   AWS CLI                  the zip's PGP signature, with AWS's key (aws-cli.asc) and its fingerprint
#   GitHub releases          the SHA-256 the release publishes (checksums file), recorded when first installed
# Extra Ubuntu packages from the workflow's extra_packages input are in extra-packages.txt next to this script.
# The parts below run through part(), which shellcheck cannot follow.
# shellcheck disable=SC2317
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
umask 022

mode=install
case "${1:-}" in
  '') ;;
  --at-start) mode=at-start ;;
  --status) mode=status ;;
  *) sed -n '2,31p' "$0" >&2; exit 2 ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dir="${TOOLS_DIR:-$here}"
user="${DESKTOP_USER:-desktop}"
home="/home/$user"
cache="$dir/cache"
apt_dir="$dir/apt"
bin=/usr/local/bin
GOOGLE_KEY_FINGERPRINT=EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796
AWS_KEY_FINGERPRINT=FB5DB77FD5C118B80511ADA8A6310ACC4672475C
PACKAGE_NAME='^[a-z0-9][a-z0-9+.-]{0,62}$'

log() { echo "$*"; }
[[ "$(id -u)" == 0 ]] || { echo "Run as root (in the pod)." >&2; exit 1; }
# shellcheck source=tools.conf
source "$here/tools.conf"

extra_packages() {
  [[ -s "$dir/extra-packages.txt" ]] || return 0
  local p
  while read -r p; do
    [[ -z "$p" ]] && continue
    if [[ "$p" =~ $PACKAGE_NAME ]]; then echo "$p"; else echo "Skipped extra package name: $p" >&2; fi
  done < "$dir/extra-packages.txt"
}

# ---- status ---------------------------------------------------------------------------------------------------------
version_of() { # name, command...
  local name="$1" v; shift
  if command -v "$1" >/dev/null 2>&1; then
    v="$("$@" 2>&1 | awk '!f && match($0, /v?[0-9]+\.[0-9]+(\.[0-9]+)?/) {print substr($0, RSTART, RLENGTH); f = 1}' || true)"
    printf '%-12s %s\n' "$name" "${v:-installed}"
  else
    printf '%-12s %s\n' "$name" "not installed"
  fi
}
tc_status() {
  if [[ -z "${TOOL_CACHE_URL:-}" ]]; then echo "Tool cache: off"; return 0; fi
  local state=answers on=()
  curl -fsS -m 3 -o /dev/null "$TOOL_CACHE_URL/healthz" 2>/dev/null || state="does not answer (installs use the internet)"
  grep -qF "$TOOL_CACHE_URL" /etc/pip.conf 2>/dev/null && on+=(pip)
  grep -qF "$TOOL_CACHE_URL" /usr/local/bin/npm 2>/dev/null && on+=(npm)
  grep -qsF "$TOOL_CACHE_URL" /etc/apt/mirrors/tool-cache-archive.ubuntu.com.list && on+=(apt)
  grep -qF "$TOOL_CACHE_URL" /usr/local/bin/terraform 2>/dev/null && on+=(terraform)
  grep -qsF "$TOOL_CACHE_URL" /etc/buildkit/buildkitd.toml && on+=(images)
  echo "Tool cache: $TOOL_CACHE_URL $state; set for: ${on[*]:-nothing yet (run install-tools)}"
}
status() {
  version_of chrome google-chrome-stable --version
  version_of aws aws --version
  version_of k9s k9s version --short
  version_of stern stern --version
  version_of eksctl eksctl version
  version_of argocd argocd version --client --short
  version_of istioctl istioctl version --remote=false
  version_of psql psql --version
  version_of rg rg --version
  local missing=() extra p
  mapfile -t extra < <(extra_packages)
  for p in "${UBUNTU_PACKAGES[@]}" "${extra[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  echo "Ubuntu packages: $(( ${#UBUNTU_PACKAGES[@]} + ${#extra[@]} - ${#missing[@]} )) installed${missing[*]:+, missing: ${missing[*]}}"
  [[ ${#extra[@]} == 0 ]] || echo "Extra packages (workflow input): ${extra[*]}"
  [[ ! -d "$cache" ]] || echo "Cache on the volume: $(du -sh "$dir" 2>/dev/null | cut -f1)"
  [[ ! -s "$dir/last-run" ]] || echo "Last run: $(cat "$dir/last-run")"
  tc_status
  return 0
}
if [[ "$mode" == status ]]; then status; exit 0; fi

# One run at a time (the workflow and a pod start can meet).
install -d -m 0700 "$cache"
exec 9>"$dir/.lock"
flock 9

# ---- APT: package lists and downloaded packages live on the volume ---------------------------------------------------
apt_setup() {
  # APT downloads as the _apt user, which has to get through this directory to apt/ (it cannot list it).
  chmod 0711 "$dir"
  install -d -m 0755 "$apt_dir" "$apt_dir/lists" "$apt_dir/archives"
  install -d -m 0700 -o _apt -g root "$apt_dir/lists/partial" "$apt_dir/archives/partial"
  cat > /etc/apt/apt.conf.d/90desktop-tools <<CONF
// install-tools.sh: lists and packages on the desktop's volume, so a pod start reinstalls without downloading.
Dir::State::Lists "$apt_dir/lists/";
Dir::Cache::Archives "$apt_dir/archives/";
APT::Keep-Downloaded-Packages "true";
Binary::apt-get::APT::Keep-Downloaded-Packages "true";
CONF
}
apt_update() {
  local out=0
  apt-get update -q > "$dir/apt-update.log" 2>&1 || out=$?
  grep -E '^(E|W):' "$dir/apt-update.log" || true
  return "$out"
}
apt_install() {
  local out=0
  apt-get install -y -q --no-install-recommends "$@" > "$dir/apt.log" 2>&1 || out=$?
  grep -E '^(E|W):' "$dir/apt.log" || true
  echo "  $(grep -c '^Setting up' "$dir/apt.log" || true) packages set up"
  return "$out"
}
have_lists() { compgen -G "$apt_dir/lists/*_Packages*" >/dev/null; }
# At a start the cached lists are used as they are (the same versions as last time); only when that fails, or for the
# workflow, are they refreshed.
packages() {
  local list=("${UBUNTU_PACKAGES[@]}")
  mapfile -t -O "${#list[@]}" list < <(extra_packages)
  if [[ "$mode" == install ]] || ! have_lists; then apt_update; fi
  if ! apt_install "${list[@]}"; then
    [[ "$mode" == at-start ]] || { tail -n 20 "$dir/apt.log" >&2; return 1; }
    log "Cached package lists are out of date; refreshing them."
    apt_update
    apt_install "${list[@]}" || { tail -n 20 "$dir/apt.log" >&2; return 1; }
  fi
  # Ubuntu names these batcat and fdfind; the usual names too.
  [[ ! -x /usr/bin/batcat ]] || ln -sf /usr/bin/batcat "$bin/bat"
  [[ ! -x /usr/bin/fdfind ]] || ln -sf /usr/bin/fdfind "$bin/fd"
  [[ "$mode" != install ]] || apt-get autoclean -q >/dev/null
  log "Ubuntu packages: ${#list[@]} installed."
}

# ---- Google Chrome ----------------------------------------------------------------------------------------------------
fingerprints() { gpg --batch --show-keys --with-colons "$1" 2>/dev/null | awk -F: '$1 == "pub" {p = 1; next} $1 == "fpr" && p {print $10; p = 0}'; }
# Google's key file may hold more than one key: only the one with the published fingerprint is kept and trusted, and
# only for Google's repository (signed-by).
chrome_key() {
  local keyring="$cache/google-chrome.gpg" tmp
  if [[ "$mode" == at-start && -s "$keyring" ]] && [[ "$(fingerprints "$keyring")" == "$GOOGLE_KEY_FINGERPRINT" ]]; then
    return 0
  fi
  tmp="$(mktemp -d)"
  curl -fsSL --retry 3 https://dl.google.com/linux/linux_signing_key.pub -o "$tmp/key.asc"
  GNUPGHOME="$tmp" gpg -q --batch --import "$tmp/key.asc" 2>/dev/null
  GNUPGHOME="$tmp" gpg -q --batch --export "$GOOGLE_KEY_FINGERPRINT" > "$tmp/key.gpg"
  if [[ "$(fingerprints "$tmp/key.gpg")" != "$GOOGLE_KEY_FINGERPRINT" ]]; then
    echo "Google's key does not have fingerprint $GOOGLE_KEY_FINGERPRINT." >&2
    rm -rf "${tmp:?}"
    return 1
  fi
  install -m 0644 "$tmp/key.gpg" "$keyring"
  rm -rf "${tmp:?}"
}
chrome() {
  [[ "$CHROME" == true ]] || return 0
  chrome_key
  install -d -m 0755 /etc/apt/keyrings
  install -m 0644 "$cache/google-chrome.gpg" /etc/apt/keyrings/google-chrome.gpg
  # Chrome's package adds a repository and a key of its own unless told not to; this one stays the only entry.
  printf 'repo_add_once="false"\nrepo_reenable_on_distupgrade="false"\n' > /etc/default/google-chrome
  rm -f /etc/apt/sources.list.d/google-chrome.list /etc/apt/sources.list.d/google-chrome.sources
  echo 'deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main' \
    > /etc/apt/sources.list.d/desktop-tools-google-chrome.list
  if [[ "$mode" == install ]] || ! compgen -G "$apt_dir/lists/dl.google.com_*_Packages*" >/dev/null; then apt_update; fi
  if ! apt_install google-chrome-stable; then
    apt_update
    apt_install google-chrome-stable || { tail -n 20 "$dir/apt.log" >&2; return 1; }
  fi
  rm -f /etc/apt/sources.list.d/google-chrome.list /etc/apt/sources.list.d/google-chrome.sources
  find /etc/apt/trusted.gpg.d -maxdepth 1 -name 'google-chrome*' -delete 2>/dev/null || true
  # Chrome's sandbox needs user namespaces, which the pod's RuntimeDefault seccomp profile refuses to an unprivileged
  # pod: then Chrome only starts with --no-sandbox (it shows a warning bar). The launcher checks each time, so a pod
  # that allows them gets the sandbox back by itself.
  cat > "$bin/google-chrome" <<'LAUNCHER'
#!/bin/sh
# Google Chrome on the worker-4 desktop (install-tools.sh): its own sandbox when the pod allows user namespaces.
if unshare --user true 2>/dev/null; then
  exec /usr/bin/google-chrome-stable "$@"
fi
exec /usr/bin/google-chrome-stable --no-sandbox "$@"
LAUNCHER
  chmod 0755 "$bin/google-chrome"
  install -d -m 0755 /usr/local/share/applications
  sed -E 's#/usr/bin/google-chrome-stable#/usr/local/bin/google-chrome#g' /usr/share/applications/google-chrome.desktop \
    > /usr/local/share/applications/google-chrome.desktop
  # The desktop shortcut once per home, like the image's own (a shortcut the user deletes stays deleted).
  local marker="$home/.config/ubuntu-desktop/tools-chrome-shortcut"
  if [[ -d "$home/Desktop" && ! -e "$marker" ]]; then
    [[ -e "$home/Desktop/google-chrome.desktop" ]] \
      || install -m 0750 -o "$user" -g "$user" /usr/local/share/applications/google-chrome.desktop "$home/Desktop/"
    install -d -m 0750 -o "$user" -g "$user" "$home/.config/ubuntu-desktop"
    install -m 0640 -o "$user" -g "$user" /dev/null "$marker"
  fi
  log "Chrome: $(google-chrome-stable --version 2>/dev/null)"
}

# ---- AWS CLI v2 -------------------------------------------------------------------------------------------------------
aws_verify() { # zip sig
  local g out
  [[ -s "$1" && -s "$2" ]] || return 1
  g="$(mktemp -d)"
  GNUPGHOME="$g" gpg -q --batch --import "$here/aws-cli.asc" 2>/dev/null
  out="$(GNUPGHOME="$g" gpg --batch --status-fd 1 --verify "$2" "$1" 2>/dev/null || true)"
  rm -rf "${g:?}"
  grep -qE "^\[GNUPG:\] VALIDSIG .* $AWS_KEY_FINGERPRINT\$" <<<"$out"
}
aws_cli() {
  [[ "$AWS_CLI" == true ]] || return 0
  [[ "$(fingerprints "$here/aws-cli.asc")" == "$AWS_KEY_FINGERPRINT" ]] || { echo "aws-cli.asc is not AWS's key." >&2; return 1; }
  local zip="$cache/awscliv2.zip" tmp
  if [[ "$mode" == install ]] || ! aws_verify "$zip" "$zip.sig"; then
    curl -fsSL --retry 3 https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o "$zip.new"
    curl -fsSL --retry 3 https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip.sig -o "$zip.sig.new"
    if ! aws_verify "$zip.new" "$zip.sig.new"; then
      rm -f "$cache/awscliv2.zip.new" "$cache/awscliv2.zip.sig.new"
      echo "AWS CLI: the download does not carry AWS's signature." >&2
      return 1
    fi
    mv "$zip.new" "$zip"; mv "$zip.sig.new" "$zip.sig"
  else
    log "AWS CLI: from the cache"
  fi
  tmp="$(mktemp -d)"
  unzip -q "$zip" -d "$tmp"
  "$tmp/aws/install" --bin-dir "$bin" --install-dir /usr/local/aws-cli --update >/dev/null
  rm -rf "${tmp:?}"
  log "AWS CLI: $(aws --version 2>&1)"
}

# ---- GitHub releases --------------------------------------------------------------------------------------------------
# cache/<tool>/installed holds "tag file sha256" of what was last installed: a start reinstalls exactly that file,
# checked against that SHA-256. The workflow resolves the version again and downloads only when it changed.
latest_tag() { curl -fsSLo /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest" | sed -E 's#.*/tag/##'; }
release_tool() { # tool repo version file-template checksums-template binary
  local tool="$1" repo="$2" version="$3" file_tpl="$4" sums_tpl="$5" binary="$6"
  [[ "$version" != none ]] || return 0
  local d="$cache/$tool" record tag file sum got url sums tmp found
  install -d -m 0700 "$d"
  record="$(cat "$d/installed" 2>/dev/null || true)"
  if [[ "$mode" == at-start && -n "$record" ]]; then
    read -r tag file sum <<<"$record"
  else
    tag="$version"
    [[ "$version" != latest ]] || tag="$(latest_tag "$repo")"
    [[ "$tag" =~ ^v?[0-9]+(\.[0-9]+)+$ ]] || { echo "$tool: no release tag ($tag)." >&2; return 1; }
    file="${file_tpl//@VERSION@/${tag#v}}"
    if [[ "$record" == "$tag $file "* && -s "$d/$file" ]]; then
      sum="${record##* }"
    else
      url="https://github.com/$repo/releases/download/$tag"
      sums="${sums_tpl//@VERSION@/${tag#v}}"
      sum="$(curl -fsSL --retry 3 "$url/$sums" | awk -v f="$file" '$2 == f || $2 == "*" f || $2 == "./" f {print $1; exit}')"
      [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || { echo "$tool: $file is not listed in $sums." >&2; return 1; }
      curl -fsSL --retry 3 "$url/$file" -o "$d/$file.new"
      mv "$d/$file.new" "$d/$file"
    fi
  fi
  got="$(sha256sum "$d/$file" 2>/dev/null | cut -d' ' -f1 || true)"
  if [[ "$got" != "$sum" ]]; then
    rm -f "${d:?}/${file:?}" "${d:?}/installed"
    echo "$tool: $file does not match its SHA-256; removed (the next install-tools downloads it again)." >&2
    return 1
  fi
  tmp="$(mktemp -d)"
  case "$file" in
    *.tar.gz) tar -xzf "$d/$file" -C "$tmp" --no-same-owner ;;
    *) cp "$d/$file" "$tmp/$binary" ;;
  esac
  found="$(find "$tmp" -type f -name "$binary" | head -n 1)"
  if [[ -z "$found" ]]; then rm -rf "${tmp:?}"; echo "$tool: no $binary in $file." >&2; return 1; fi
  install -m 0755 "$found" "$bin/$binary"
  rm -rf "${tmp:?}"
  echo "$tag $file $sum" > "$d/installed"
  # Only the installed file stays in the cache.
  find "$d" -maxdepth 1 -type f ! -name installed ! -name "$file" -delete
  log "$tool: $tag"
}
releases() {
  local failed=0
  release_tool k9s derailed/k9s "$K9S_VERSION" k9s_Linux_amd64.tar.gz checksums.sha256 k9s || failed=1
  release_tool stern stern/stern "$STERN_VERSION" 'stern_@VERSION@_linux_amd64.tar.gz' checksums.txt stern || failed=1
  release_tool eksctl eksctl-io/eksctl "$EKSCTL_VERSION" eksctl_Linux_amd64.tar.gz eksctl_checksums.txt eksctl || failed=1
  release_tool argocd argoproj/argo-cd "$ARGOCD_VERSION" argocd-linux-amd64 cli_checksums.txt argocd || failed=1
  release_tool istioctl istio/istio "$ISTIOCTL_VERSION" 'istioctl-@VERSION@-linux-amd64.tar.gz' \
    'istioctl-@VERSION@-linux-amd64.tar.gz.sha256' istioctl || failed=1
  return "$failed"
}

# ---- the desktop's tool cache (KAN-255) ------------------------------------------------------------------------------
tc_dir=/usr/local/libexec/tool-cache
tc_mark='# install-tools.sh: the desktop tool cache'
tc_registries=(docker.io ghcr.io quay.io gcr.io registry.k8s.io)
tc_healthy() { [[ -n "${TOOL_CACHE_URL:-}" ]] && curl -fsS -m 3 -o /dev/null "$TOOL_CACHE_URL/healthz" 2>/dev/null; }
tc_ours() { [[ ! -e "$1" ]] || grep -qF "$tc_mark" "$1"; }
# Ubuntu's own sources, as the image has them, kept once per pod start before the first change.
tc_sources() { ls /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list 2>/dev/null || true; }
tc_apt() {
  local f m host root
  install -d -m 0755 /etc/apt/mirrors "$tc_dir/pristine"
  for f in $(tc_sources); do
    [[ -e "$tc_dir/pristine/${f//\//_}" ]] || cp -p "$f" "$tc_dir/pristine/${f//\//_}"
    cp -p "$tc_dir/pristine/${f//\//_}" "$f"
  done
  rm -f /etc/apt/mirrors/tool-cache-*.list
  [[ -n "${TOOL_CACHE_URL:-}" ]] || return 0
  # APT tries a mirror that fails three more times, seconds apart, before the next one, for every file: with the cache
  # down at this point that would add minutes to each install, so APT then goes to Ubuntu's mirrors directly until the
  # next install-tools or desktop start finds the cache answering.
  tc_healthy || { log "Tool cache: no answer, APT uses Ubuntu's mirrors directly."; return 0; }
  for m in archive.ubuntu.com/ubuntu security.ubuntu.com/ubuntu; do
    host="${m%%/*}"; root="${m#*/}"
    # APT tries the mirrors in this order and goes to the next one when a download fails.
    printf '%s\n%s\n' "$TOOL_CACHE_URL/apt/$m" "http://$m" > "/etc/apt/mirrors/tool-cache-$host.list"
    for f in $(tc_sources); do
      sed -i -E "s#https?://$host/$root/?([[:space:]]|\$)#mirror+file:/etc/apt/mirrors/tool-cache-$host.list\\1#g" "$f"
    done
  done
}
tc_pip() {
  tc_ours /etc/pip.conf || { log "Tool cache: /etc/pip.conf is not install-tools.sh's; pip left as it is."; return 0; }
  if [[ -z "${TOOL_CACHE_URL:-}" ]]; then rm -f /etc/pip.conf; return 0; fi
  local host="${TOOL_CACHE_URL#*://}"; host="${host%%[:/]*}"
  cat > /etc/pip.conf <<CONF
$tc_mark (pip skips an index it cannot reach, so PyPI answers when the cache does not).
[global]
index-url = $TOOL_CACHE_URL/pypi/simple/
extra-index-url = https://pypi.org/simple/
trusted-host = $host
timeout = 10
retries = 1
CONF
}
# A launcher in place of the command in /usr/local/bin; the real one is kept in $tc_dir (or is npm's own script).
tc_launcher() { # name real
  local name="$1" real="$2"
  cat > "$bin/$name.tool-cache" <<LAUNCHER
#!/bin/sh
$tc_mark: $name with the cache as its registry while the cache answers, the internet otherwise.
# A registry set in the environment (npm_config_registry) is left alone.
if [ -z "\${npm_config_registry:-}\${NPM_CONFIG_REGISTRY:-}" ] && curl -fsS -m 2 -o /dev/null "$TOOL_CACHE_URL/healthz" 2>/dev/null; then
  npm_config_registry="$TOOL_CACHE_URL/npm/"; export npm_config_registry
fi
exec "$real" "\$@"
LAUNCHER
  chmod 0755 "$bin/$name.tool-cache"
  mv -f "$bin/$name.tool-cache" "$bin/$name"
}
tc_npm() {
  local node_modules=/usr/local/lib/node_modules/npm/bin name
  for name in npm npx; do
    [[ -x "$node_modules/$name-cli.js" ]] || continue
    if [[ -z "${TOOL_CACHE_URL:-}" ]]; then
      tc_ours "$bin/$name" && ln -sfn "../lib/node_modules/npm/bin/$name-cli.js" "$bin/$name"
    else
      tc_launcher "$name" "$node_modules/$name-cli.js"
    fi
  done
}
tc_terraform() {
  local real="$tc_dir/terraform"
  if [[ -x "$bin/terraform" ]] && ! tc_ours "$bin/terraform"; then
    install -d -m 0755 "$tc_dir"
    mv -f "$bin/terraform" "$real"
  fi
  [[ -x "$real" ]] || return 0
  if [[ -z "${TOOL_CACHE_URL:-}" ]]; then mv -f "$real" "$bin/terraform"; return 0; fi
  # The launcher: `terraform init` (and `terraform -chdir=DIR init`) first copies each registry provider it needs, at
  # the version the lock file pins or the newest the constraints allow, from the cache into a local filesystem mirror,
  # and that run's CLI config takes those providers from the mirror (Terraform checks them against the lock file as
  # usual) and every other one from its registry. So whatever the cache cannot give (cache down, another registry, no
  # such version) comes from the internet. A CLI config of the user's own (TF_CLI_CONFIG_FILE, ~/.terraformrc) is left
  # alone, with no copying.
  cat > "$bin/terraform.tool-cache" <<'LAUNCHER'
#!/usr/bin/python3 -I
# install-tools.sh: the desktop tool cache: terraform init copies providers from the cache first (KAN-255).
import json, os, re, subprocess, sys, urllib.request
URL, REAL = "@URL@", "@REAL@"
HOSTS = ("registry.terraform.io", "registry.opentofu.org")
args = sys.argv[1:]
glob = [a for a in args[: next((i for i, a in enumerate(args) if not a.startswith("-")), len(args))]]
cmd = args[len(glob)] if len(glob) < len(args) else ""
home = os.path.expanduser("~")


def ver(v):
    return tuple(int(x) for x in re.findall(r"\d+", v.split("-")[0])[:3]) + (0,) * 3


def ok(v, constraints):
    for c in constraints:
        m = re.match(r"\s*(!=|>=|<=|~>|=|>|<)?\s*v?([0-9][^\s]*)\s*$", c)
        if not m:
            return False
        op, want = m.group(1) or "=", m.group(2)
        a, b = ver(v)[:3], ver(want)[:3]
        if op == "~>":
            n = len(re.findall(r"\d+", want.split("-")[0]))
            top = list(b[: max(n - 1, 1)])
            top[-1] += 1
            if not (a >= b and a[: len(top)] < tuple(top)):
                return False
        elif not {"=": a == b, "!=": a != b, ">": a > b, ">=": a >= b, "<": a < b, "<=": a <= b}[op]:
            return False
    return True


def get(path, timeout=30):
    with urllib.request.urlopen(URL + path, timeout=timeout) as r:
        return r.read()


def config(path, mirror, addrs):
    """The run's CLI config: the providers copied this run from the mirror, every other one from its registry."""
    inc = json.dumps(addrs)
    body = "provider_installation {\n"
    if addrs:
        body += "  filesystem_mirror {\n    path    = %s\n    include = %s\n  }\n" % (json.dumps(mirror), inc)
        body += "  direct {\n    exclude = %s\n  }\n" % inc
    else:
        body += "  direct {}\n"
    with open(path, "w") as f:
        f.write(body + "}\n")


def prefetch(env, mirror):
    chdir = next((a.split("=", 1)[1] for a in glob if a.startswith("-chdir=")), ".")
    out = subprocess.run([REAL, *glob, "providers", "-no-color"], env=env, capture_output=True, text=True, timeout=120).stdout
    need = {}
    for addr, cons in re.findall(r"provider\[([^\]]+)\]\s*(.*)", out):
        need.setdefault(addr, []).extend(c for c in cons.split(",") if c.strip())
    locked = {}
    if "-upgrade" not in args:
        try:
            lock = open(os.path.join(chdir, ".terraform.lock.hcl")).read()
            locked = dict(re.findall(r'provider\s+"([^"]+)"\s*\{\s*version\s*=\s*"([^"]+)"', lock))
        except OSError:
            pass
    got = []
    for addr, cons in need.items():
        parts = addr.split("/")
        if len(parts) != 3 or parts[0] not in HOSTS:
            continue
        host, ns, typ = parts
        try:
            v = locked.get(addr)
            if not v:
                vs = [x["version"] for x in json.loads(get(f"/terraform/{host}/{ns}/{typ}/versions", 10))["versions"]
                      if "-" not in x["version"] and any(p.get("os") == "linux" and p.get("arch") == "amd64" for p in x.get("platforms", []))
                      and ok(x["version"], cons)]
                if not vs:
                    continue
                v = max(vs, key=ver)
            dest = os.path.join(mirror, host, ns, typ)
            zf = os.path.join(dest, f"terraform-provider-{typ}_{v}_linux_amd64.zip")
            if not os.path.exists(zf):
                os.makedirs(dest, exist_ok=True)
                with open(zf + ".part", "wb") as f:
                    f.write(get(f"/terraform/{host}/{ns}/{typ}/{v}/linux_amd64.zip", 300))
                os.replace(zf + ".part", zf)
            got.append((addr, f"{ns}/{typ} {v}"))
        except Exception:
            continue
    if got:
        print("Tool cache: providers from the desktop's tool cache: " + ", ".join(v for _, v in got), file=sys.stderr)
    return [a for a, _ in got]


if cmd == "init" and not os.environ.get("TF_CLI_CONFIG_FILE") and not any(
        os.path.exists(os.path.join(home, f)) for f in (".terraformrc", "terraform.rc")):
    base = os.path.join(home, ".cache", "tool-cache", "terraform")
    mirror = os.path.join(base, "providers")
    cfg = os.path.join(base, "cli.tfrc")
    try:
        os.makedirs(mirror, exist_ok=True)
        config(cfg, mirror, [])
        env = dict(os.environ, TF_CLI_CONFIG_FILE=cfg)
        addrs = []
        try:
            urllib.request.urlopen(URL + "/healthz", timeout=3).close()
            addrs = prefetch(env, mirror)
        except Exception:
            pass
        config(cfg, mirror, addrs)
        os.environ["TF_CLI_CONFIG_FILE"] = cfg
    except OSError:
        pass
os.execv(REAL, [REAL, *args])
LAUNCHER
  sed -i -e "s#@URL@#$TOOL_CACHE_URL#" -e "s#@REAL@#$real#" "$bin/terraform.tool-cache"
  chmod 0755 "$bin/terraform.tool-cache"
  mv -f "$bin/terraform.tool-cache" "$bin/terraform"
}
tc_images() {
  local r server f
  for r in "${tc_registries[@]}"; do
    f="/etc/containerd/certs.d/$r/hosts.toml"
    tc_ours "$f" || continue
    if [[ -z "${TOOL_CACHE_URL:-}" ]]; then rm -f "$f"; continue; fi
    server="https://$r"; [[ "$r" != docker.io ]] || server=https://registry-1.docker.io
    install -d -m 0755 "${f%/*}"
    printf '%s (containerd adds ?ns=%s; the registry itself when the cache fails)\nserver = "%s"\n\n[host."%s"]\n  capabilities = ["pull", "resolve"]\n' \
      "$tc_mark" "$r" "$server" "$TOOL_CACHE_URL" > "$f"
  done
  f=/etc/buildkit/buildkitd.toml
  tc_ours "$f" || return 0
  if [[ -z "${TOOL_CACHE_URL:-}" ]]; then rm -f "$f"; return 0; fi
  local hostport="${TOOL_CACHE_URL#*://}"
  install -d -m 0755 /etc/buildkit
  {
    echo "$tc_mark (BuildKit asks the registry itself when the mirror fails)"
    for r in "${tc_registries[@]}"; do printf '[registry."%s"]\n  mirrors = ["%s"]\n' "$r" "$hostport"; done
    printf '[registry."%s"]\n  http = true\n' "$hostport"
  } > "$f"
}
tool_cache() {
  tc_apt
  tc_pip
  tc_npm
  tc_terraform
  tc_images
  if [[ -z "${TOOL_CACHE_URL:-}" ]]; then log "Tool cache: off (TOOL_CACHE_URL is empty)"; return 0; fi
  if tc_healthy; then
    log "Tool cache: $TOOL_CACHE_URL answers; pip, npm, apt, Terraform and image pulls go through it first"
  else
    log "Tool cache: $TOOL_CACHE_URL does not answer; pip, npm, apt, Terraform and image pulls use the internet until it does"
  fi
}

# ---- run every part; one failing part does not stop the others --------------------------------------------------------
failed=()
part() {
  local name="$1" out
  shift
  set +e
  ( set -e; "$@" )
  out=$?
  set -e
  [[ "$out" == 0 ]] || { failed+=("$name"); echo "WARNING: $name: not installed (see above)." >&2; }
}
started=$(date +%s)
log "Installing the desktop's tools ($mode)."
apt_setup
part "Tool cache settings" tool_cache
part "Ubuntu packages" packages
part "Google Chrome" chrome
part "AWS CLI" aws_cli
part "GitHub release tools" releases
summary="$mode $(date -u +%FT%TZ), $(( $(date +%s) - started ))s, ${#failed[@]} failed${failed[*]:+: ${failed[*]}}"
echo "$summary" > "$dir/last-run"
log "Done: $summary"
if [[ "$mode" == install && ${#failed[@]} -gt 0 ]]; then exit 1; fi
exit 0
