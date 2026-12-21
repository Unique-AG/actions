#!/usr/bin/env bash
# Installs pinned kubeconform, pluto and Kyverno CLI releases into $BIN_DIR, or with "envtest" only the
# envtest API server; each archive is checked against the hash recorded here, so a changed asset fails.
set -euo pipefail

: "${BIN_DIR:?BIN_DIR must be set}"
NEEDS_KYVERNO="${NEEDS_KYVERNO:-true}"

KUBECONFORM_VERSION=v0.8.0
PLUTO_VERSION=5.24.6
# Match the Kyverno version the clusters run: older CLIs apply no rules to policies.kyverno.io/v1 policies.
KYVERNO_VERSION=v1.20.0
# kube-apiserver, etcd and kubectl that validate rendered CRDs; envtest's newest release.
ENVTEST_VERSION=v1.37.0

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) arch=amd64 ;;
  Linux/aarch64 | Linux/arm64) arch=arm64 ;;
  *) echo "::error::Unsupported runner platform $(uname -s)/$(uname -m); this action supports Linux amd64 and arm64."; exit 1 ;;
esac

declare -A SHA256=(
  ["kubeconform-linux-amd64.tar.gz"]=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
  ["kubeconform-linux-arm64.tar.gz"]=1f53fc8e81258197a35e8603054162a5af1de8c5af13746c71ab680d9534ed87
  ["pluto_${PLUTO_VERSION}_linux_amd64.tar.gz"]=e0c9517bb6fd3c7d5062432e538593195c7f73a477736a5f48760f171cc4b78e
  ["pluto_${PLUTO_VERSION}_linux_arm64.tar.gz"]=6e6bc150cf89ca4b10003c24fe01bb3f3dcc9babe9fe370da14003444c194898
  ["kyverno-cli_${KYVERNO_VERSION}_linux_x86_64.tar.gz"]=06b8f3ca7b5626473be8fb4d343ad54ab84e317142766f72420e7d44b80942e2
  ["kyverno-cli_${KYVERNO_VERSION}_linux_arm64.tar.gz"]=7d002205369f8ebb8a5570efb6a1bfc4fa02e67ca74d6d8cf2f27783e0e54759
)

declare -A SHA512=(
  ["envtest-${ENVTEST_VERSION}-linux-amd64.tar.gz"]=1d1c453633b72c161a5d5a886cde7ac850be1a2ac796a9e1d4ffacacc64868295bdd2d57aa66cd0c158f5ce510f5dfe3fbc61ac21bd3dcfb875bd70658aa663a
  ["envtest-${ENVTEST_VERSION}-linux-arm64.tar.gz"]=ae6a670502988200b0131c943758cfd3d3a58cf4e6247ef7f0e6a6467f1cd9a333c802e86101f0446b1b92a0e327387224e1e44fe1a4693da0929c6e529cfe9a
)

mkdir -p "$BIN_DIR"
download=$(mktemp -d)
trap 'rm -rf "$download"' EXIT

if [[ "${1:-}" == envtest ]]; then
  asset="envtest-${ENVTEST_VERSION}-linux-${arch}.tar.gz"
  curl -fsSL --retry 3 -o "$download/$asset" \
    "https://github.com/kubernetes-sigs/controller-tools/releases/download/envtest-${ENVTEST_VERSION}/$asset"
  echo "${SHA512[$asset]}  $download/$asset" | sha512sum -c --quiet - || {
    echo "::error::SHA-512 mismatch for $asset, refusing to install it."
    exit 1
  }
  tar -xzf "$download/$asset" -C "$download"
  for binary in etcd kube-apiserver kubectl; do
    command install -m 0755 "$download/controller-tools/envtest/$binary" "$BIN_DIR/$binary"
  done
  echo "Installed etcd, kube-apiserver and kubectl from $asset"
  exit 0
fi

# install_tool <url> <asset> <binary>: downloads, verifies and extracts <binary> from the archive.
install_tool() {
  local url="$1" asset="$2" binary="$3"
  local want="${SHA256[$asset]:-}"
  if [[ -z "$want" ]]; then
    echo "::error::No pinned SHA-256 for $asset."
    exit 1
  fi
  curl -fsSL --retry 3 -o "$download/$asset" "$url"
  echo "$want  $download/$asset" | sha256sum -c --quiet - || {
    echo "::error::SHA-256 mismatch for $asset, refusing to install it."
    exit 1
  }
  tar -xzf "$download/$asset" -C "$download" "$binary"
  command install -m 0755 "$download/$binary" "$BIN_DIR/$binary"
  echo "Installed $binary from $asset"
}

install_tool "https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}/kubeconform-linux-${arch}.tar.gz" \
  "kubeconform-linux-${arch}.tar.gz" kubeconform
install_tool "https://github.com/FairwindsOps/pluto/releases/download/v${PLUTO_VERSION}/pluto_${PLUTO_VERSION}_linux_${arch}.tar.gz" \
  "pluto_${PLUTO_VERSION}_linux_${arch}.tar.gz" pluto
if [[ "$NEEDS_KYVERNO" == "true" ]]; then
  kyverno_arch=$arch
  [[ "$arch" == amd64 ]] && kyverno_arch=x86_64
  install_tool "https://github.com/kyverno/kyverno/releases/download/${KYVERNO_VERSION}/kyverno-cli_${KYVERNO_VERSION}_linux_${kyverno_arch}.tar.gz" \
    "kyverno-cli_${KYVERNO_VERSION}_linux_${kyverno_arch}.tar.gz" kyverno
fi
