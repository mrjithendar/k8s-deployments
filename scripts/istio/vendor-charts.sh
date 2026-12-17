#!/usr/bin/env bash
# Copies Istio's Helm charts (base, cni, istiod, gateway) unchanged from an Istio release tarball on GitHub into
# deploy/minikube/istio/charts/. Istio's own chart repositories refuse anonymous downloads (GCS since 2026-12-13,
# oci://gcr.io/istio-release/charts since 2026-12-17), so minikube-infrastructure/istio.tf installs these copies.
#
#   scripts/istio/vendor-charts.sh <version> <sha256 of istio-<version>-linux-amd64.tar.gz>
#
# The sha256 is the one in the release's .sha256 file; the script stops if the download does not match it.
set -euo pipefail

version="${1:?usage: vendor-charts.sh <version> <sha256>}"
sha="${2:?usage: vendor-charts.sh <version> <sha256>}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not a release version: $version" >&2; exit 2; }
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || { echo "not a sha256: $sha" >&2; exit 2; }

root="$(cd "$(dirname "$0")/../.." && pwd)"
dest="$root/deploy/minikube/istio/charts"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

tarball="istio-$version-linux-amd64.tar.gz"
curl -fsSL --retry 3 -o "$work/$tarball" "https://github.com/istio/istio/releases/download/$version/$tarball"
echo "$sha  $work/$tarball" | shasum -a 256 -c --quiet - || { echo "$tarball does not match its sha256" >&2; exit 1; }
tar -xzf "$work/$tarball" -C "$work" "istio-$version/manifests/charts"

src="$work/istio-$version/manifests/charts"
declare -A charts=([base]=base [cni]=istio-cni [istiod]=istio-control/istio-discovery [gateway]=gateway)
for name in "${!charts[@]}"; do
  got="$(awk '$1 == "version:" { print $2 }' "$src/${charts[$name]}/Chart.yaml")"
  [[ "$got" == "$version" ]] || { echo "${charts[$name]} is chart version $got, not $version" >&2; exit 1; }
  rm -rf "${dest:?}/$name"
  mkdir -p "$dest/$name"
  cp -R "$src/${charts[$name]}/." "$dest/$name/"
done
printf '%s\n' "$version $sha" > "$dest/RELEASE"
echo "Istio $version charts in $dest: base cni istiod gateway"
