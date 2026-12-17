#!/usr/bin/env bash
# xrdp and xorgxrdp from their signed upstream releases, built with H.264 (x264) for the RDP graphics pipeline (GFX):
# Ubuntu 24.04 ships xrdp 0.9.24, which has no H.264 and none of 2026's security fixes. Run by the linux_desktop role
# (tasks/xrdp-source.yml) on the node, and by .github/workflows/xrdp-build-check.yml on a fresh Ubuntu 24.04 runner.
#
#   xrdp-build.sh build <workdir> <stage>     download (sha256 checked), configure, make, `make install` into <stage>
#   xrdp-build.sh install <stage> <manifest>  copy <stage> onto / and write the list of files copied to <manifest>
#   xrdp-build.sh remove <manifest>           delete the files listed in <manifest> (never a directory)
#
# build needs XRDP_VERSION, XRDP_SHA256, XORGXRDP_VERSION and XORGXRDP_SHA256 in the environment, and the build
# packages (linux_desktop_xrdp_build_packages). Nothing outside <workdir> and <stage> changes during build.
# install leaves alone the files the role writes itself: xrdp.ini, sesman.ini and startwm.sh in /etc/xrdp, and the
# systemd units (the role's own units are in /etc/systemd/system).
set -euo pipefail

PREFIX=/usr/local
# Written by the role (templates), so a release's copy never replaces them.
KEEP=(etc/xrdp/xrdp.ini etc/xrdp/sesman.ini etc/xrdp/startwm.sh)

die() { echo "xrdp-build: $*" >&2; exit 1; }

fetch() {  # <project> <version> <sha256> <workdir>: the release tarball, checked, unpacked in <workdir>
  local project="$1" version="$2" sha="$3" work="$4" tarball
  [[ "$version" =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] || die "$project version '$version' is not a release number"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "$project sha256 is not 64 hex digits"
  tarball="$work/$project-$version.tar.gz"
  curl -fsSL --retry 3 -o "$tarball" \
    "https://github.com/neutrinolabs/$project/releases/download/v$version/$project-$version.tar.gz"
  echo "$sha  $tarball" | sha256sum -c --quiet - || die "$project-$version.tar.gz does not match its sha256"
  tar -xzf "$tarball" -C "$work"
}

step() {  # <log> <command...>: run quietly; on failure show the end of the log
  local log="$1"; shift
  if ! "$@" > "$log" 2>&1; then
    tail -n 60 "$log" >&2
    die "failed: $* (log $log)"
  fi
}

build() {
  local work="$1" stage="$2" jobs
  : "${XRDP_VERSION:?}" "${XRDP_SHA256:?}" "${XORGXRDP_VERSION:?}" "${XORGXRDP_SHA256:?}"
  rm -rf "$work" "$stage"
  mkdir -p "$work" "$stage"
  fetch xrdp "$XRDP_VERSION" "$XRDP_SHA256" "$work"
  fetch xorgxrdp "$XORGXRDP_VERSION" "$XORGXRDP_SHA256" "$work"
  jobs="$(nproc)"

  cd "$work/xrdp-$XRDP_VERSION"
  # x264: H.264 for GFX. pixman: faster screen updates. No FUSE (drive redirection is off), no smartcard.
  step "$work/xrdp-configure.log" ./configure --prefix="$PREFIX" --sysconfdir=/etc --localstatedir=/var \
    --enable-x264 --enable-pixman --enable-ipv6 --with-systemdsystemunitdir=no
  step "$work/xrdp-make.log" make -j"$jobs"
  step "$work/xrdp-install.log" make install DESTDIR="$stage"

  cd "$work/xorgxrdp-$XORGXRDP_VERSION"
  # xorgxrdp builds against the xrdp just staged, not against an installed one. Its Xorg modules go where Xorg
  # looks for them (xorg-server's moduledir), its xorg.conf to /etc/X11/xrdp.
  step "$work/xorgxrdp-configure.log" env XRDP_CFLAGS="-I$stage$PREFIX/include" \
    ./configure --prefix="$PREFIX" --sysconfdir=/etc --localstatedir=/var
  step "$work/xorgxrdp-make.log" make -j"$jobs"
  step "$work/xorgxrdp-install.log" make install DESTDIR="$stage"

  # What the role relies on, checked before anything is installed.
  # Whole outputs into variables, then matched: no pipe for grep -q to close early under pipefail.
  local libpath version libs drivers linked
  libpath="$stage$PREFIX/lib:$stage$PREFIX/lib/xrdp"
  version="$(LD_LIBRARY_PATH="$libpath" "$stage$PREFIX/sbin/xrdp" --version 2>&1 || true)"
  [[ "$version" == *"xrdp $XRDP_VERSION"* ]] || die "the staged xrdp is not $XRDP_VERSION: ${version:0:200}"
  libs="$(find "$stage$PREFIX/lib" -name 'libxrdp.so*' -type f)"
  [[ -n "$libs" ]] || die "no libxrdp in the stage"
  drivers="$(find "$stage" -name 'xrdpdev_drv.so' -type f)"
  [[ -n "$drivers" ]] || die "no xorgxrdp driver in the stage"
  # shellcheck disable=SC2086 # one path per line, none with spaces
  linked="$(LD_LIBRARY_PATH="$libpath" ldd "$stage$PREFIX/sbin/xrdp" $libs)"
  [[ "$linked" == *libx264* ]] || die "xrdp is not linked with x264"
  [[ -f "$stage/etc/xrdp/gfx.toml" ]] || die "no gfx.toml in the stage"
  echo "built xrdp $XRDP_VERSION and xorgxrdp $XORGXRDP_VERSION with x264"
}

install_stage() {
  local stage="$1" manifest="$2" rel keep tmp
  [[ -d "$stage$PREFIX/sbin" ]] || die "nothing staged in $stage"
  tmp="$(mktemp)"
  (cd "$stage" && find . -type f -o -type l) | sed 's|^\./||' | sort > "$tmp"
  for keep in "${KEEP[@]}"; do
    if [[ -e "/$keep" ]]; then sed -i "\\|^${keep}\$|d" "$tmp"; fi
  done
  # The staged systemd units (if any) are never installed: the role writes its own.
  sed -i '\|/systemd/system/|d' "$tmp"
  while IFS= read -r rel; do
    install -d -m 0755 "/$(dirname "$rel")"
    cp -a --no-preserve=ownership "$stage/$rel" "/$rel"
  done < "$tmp"
  install -m 0600 "$tmp" "$manifest"
  rm -f "$tmp"
  ldconfig
  echo "installed $(wc -l < "$manifest") files"
}

remove_manifest() {
  local manifest="$1" rel
  [[ -f "$manifest" ]] || { echo "nothing to remove"; return 0; }
  while IFS= read -r rel; do
    [[ -n "$rel" && "$rel" != *..* ]] || continue
    if [[ -f "/$rel" || -L "/$rel" ]]; then rm -f "/$rel"; fi
  done < "$manifest"
  ldconfig
  echo "removed the files in $manifest"
}

case "${1:-}" in
  build) [[ $# -eq 3 ]] || die "usage: xrdp-build.sh build <workdir> <stage>"; build "$2" "$3" ;;
  install) [[ $# -eq 3 ]] || die "usage: xrdp-build.sh install <stage> <manifest>"; install_stage "$2" "$3" ;;
  remove) [[ $# -eq 2 ]] || die "usage: xrdp-build.sh remove <manifest>"; remove_manifest "$2" ;;
  *) die "usage: xrdp-build.sh build <workdir> <stage> | install <stage> <manifest> | remove <manifest>" ;;
esac
