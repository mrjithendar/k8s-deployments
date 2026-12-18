#!/usr/bin/env bash
# Tests install-tools on the published desktop image, run the way the chart runs it, on a GitHub runner:
# .github/workflows/test-ubuntu-desktop-tools.yml runs it on every pull request that changes the tools.
#   usage: tools-test.sh <image>      needs docker, helm, python3 with PyYAML
#
#   restrictions  every capability dropped but the chart's, no privilege escalation, 2 CPUs and 4Gi like the limits
#   install       desktop-ctl.sh install-tools (the workflow's own command) installs every tool, with an extra package
#   Chrome        opens a page headless as the desktop user, from its own repository and key only
#   persistence   a new container on the same volume starts without the tools, and the chart's own start hook (taken
#                 from helm template) reinstalls them from the volume's cache
#   refusal       the hook runs nothing when the tools folder is the desktop user's
# The checks are single-quoted on purpose: they run inside the container, not here.
# shellcheck disable=SC2016
set -euo pipefail
image="$1"
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../../.." && pwd)"
ctl="$repo/deploy/minikube/ubuntu-desktop/desktop-ctl.sh"
work="$(mktemp -d)"
failures=0
cleanup() {
  docker rm -f desktop >/dev/null 2>&1 || true
  # The container writes the volume as root.
  rm -rf "$work" 2>/dev/null || sudo rm -rf "$work"
}
trap cleanup EXIT

pass() { echo "ok: $*"; echo "- ok: $*" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
fail() { echo "::error::$*"; echo "- **failed:** $*" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; failures=$((failures + 1)); }
check() { local what="$1"; shift; if "$@"; then pass "$what"; else fail "$what"; fi; }
in_desktop() { docker exec desktop bash -c "$1"; }
as_user() { docker exec -u desktop -e HOME=/home/desktop -w /home/desktop desktop bash -lc "$1"; }

install -d -m 0700 "$work/secret" "$work/home" "$work/system"
(umask 077; openssl rand -hex 16 > "$work/secret/password")

start() {
  docker run -d --name desktop --platform linux/amd64 \
    --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETUID --cap-add SETGID \
    --cap-add KILL --cap-add AUDIT_WRITE --security-opt no-new-privileges \
    --cpus 2 --memory 4g --shm-size 512m -e DESKTOP_CLAUDE_CODE=false -e DESKTOP_REMOTE_CONTROL=false \
    -v "$work/secret:/run/secrets/desktop:ro" -v "$work/home:/home" -v "$work/system:/var/lib/desktop" \
    "$image" >/dev/null
  local _
  for _ in $(seq 60); do in_desktop 'test -d /home/desktop/Desktop' 2>/dev/null && return 0; sleep 2; done
  docker logs desktop | tail -n 30
  echo "::error::the desktop did not start"
  exit 1
}

# The chart's start hook, exactly as Kubernetes runs it.
hook="$(helm template ubuntu-desktop "$repo/deploy/minikube/ubuntu-desktop" -n ubuntu-desktop \
  -f "$repo/tests/fixtures/ubuntu-desktop-values.yaml" | python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "StatefulSet":
        print(d["spec"]["template"]["spec"]["containers"][0]["lifecycle"]["postStart"]["exec"]["command"][2])')"

tools_answer() {
  local out=0 line
  for line in 'google-chrome-stable --version' 'aws --version' 'k9s version --short' 'stern --version' \
    'eksctl version' 'argocd version --client --short' 'istioctl version --remote=false' 'psql --version' \
    'rg --version' 'bat --version' 'fd --version' 'fzf --version' 'shellcheck --version' 'kubectx --help' \
    'figlet ok'; do
    if as_user "$line" >/dev/null 2>&1; then echo "  answers: $line"; else echo "  NO ANSWER: $line"; out=1; fi
  done
  return "$out"
}
chrome_page() {
  as_user 'timeout 90 google-chrome --headless=new --disable-gpu --no-first-run --dump-dom "data:text/html,<p>tools-ok</p>" 2>/dev/null' \
    | grep -q '<p>tools-ok</p>'
}

echo "== install (desktop-ctl.sh install-tools, as the workflow runs it)"
start
rm -f "$work/summary.md"
check "install-tools installs every tool" \
  env DESKTOP_EXEC="docker exec -i desktop" EXTRA_PACKAGES="figlet" GITHUB_STEP_SUMMARY="$work/summary.md" bash "$ctl" install-tools
check "the tools answer as the desktop user" tools_answer
check "Chrome opens a page as the desktop user" chrome_page
if in_desktop 'unshare --user true' 2>/dev/null; then
  echo "Chrome runs with its own sandbox here (user namespaces allowed)"
else
  echo "Chrome runs with --no-sandbox here (user namespaces refused, as in the pod)"
fi
check "Chrome's repository is the one entry, with Google's key only" in_desktop '
  [ "$(grep -rl dl.google.com /etc/apt/sources.list /etc/apt/sources.list.d | wc -l)" = 1 ] &&
  grep -q "signed-by=/etc/apt/keyrings/google-chrome.gpg" /etc/apt/sources.list.d/desktop-tools-google-chrome.list &&
  ! ls /etc/apt/trusted.gpg.d/ 2>/dev/null | grep -qi google'
check "a Chrome shortcut is on the desktop" in_desktop 'test -f /home/desktop/Desktop/google-chrome.desktop'
check "the tools folder is root's alone" in_desktop '
  [ "$(stat -c %u:%a /var/lib/desktop)" = 0:755 ] && [ "$(stat -c %u:%a /var/lib/desktop/tools)" = 0:711 ] &&
  [ -z "$(find /var/lib/desktop/tools -perm /022 ! -type l)" ]'
check "tools-status reports" env DESKTOP_EXEC="docker exec -i desktop" bash "$ctl" tools-status

echo "== a new container on the same volume (a pod start)"
docker rm -f desktop >/dev/null
start
check "a new container starts without the tools" in_desktop '! command -v google-chrome-stable && ! command -v aws'
docker exec desktop sh -c "$hook"
reinstalled() {
  local _
  for _ in $(seq 90); do
    docker logs desktop 2>&1 | grep -q '^Tools: Done: at-start' && break
    sleep 5
  done
  docker logs desktop 2>&1 | grep '^Tools:'
  docker logs desktop 2>&1 | grep -q '^Tools: Done: at-start .*, 0 failed$'
}
check "the start hook reinstalls every tool" reinstalled
check "it reused the cache" sh -c 'docker logs desktop 2>&1 | grep -q "^Tools: AWS CLI: from the cache"'
check "the tools answer after the start" tools_answer
check "Chrome opens a page after the start" chrome_page

echo "== the hook refuses a folder that is not root's alone"
in_desktop 'chown desktop /var/lib/desktop/tools/tools.conf'
docker exec desktop sh -c "$hook"
sleep 2
check "the hook runs nothing" sh -c 'docker logs desktop 2>&1 | tail -n 3 | grep -q "^Tools: not run"'

if (( failures > 0 )); then
  echo "::error::$failures check(s) failed"
  exit 1
fi
echo "All checks passed."
