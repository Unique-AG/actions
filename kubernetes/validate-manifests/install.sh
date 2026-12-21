#!/usr/bin/env bash
# Installs pinned kubeconform, pluto and Kyverno CLI releases into $BIN_DIR, or with "envtest <minor>" that
# minor's envtest API server into $BIN_DIR/envtest-<minor>; each archive is checked against the hash here.
set -euo pipefail

: "${BIN_DIR:?BIN_DIR must be set}"
NEEDS_KYVERNO="${NEEDS_KYVERNO:-true}"

KUBECONFORM_VERSION=v0.8.0
PLUTO_VERSION=5.24.6
# Match the Kyverno version the clusters run: older CLIs apply no rules to policies.kyverno.io/v1 policies.
KYVERNO_VERSION=v1.20.0
# kube-apiserver, etcd and kubectl that validate rendered CRDs: envtest's latest release of each minor.
declare -A ENVTEST_RELEASE=(
  [1.32]=v1.32.0 [1.33]=v1.33.0 [1.34]=v1.34.1 [1.35]=v1.35.0 [1.36]=v1.36.2 [1.37]=v1.37.0
)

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
  [envtest-v1.32.0-linux-amd64.tar.gz]=3a9584af30d041c42893d8f7a860aa434976d4aee479cf2e9a50a9e5677dcc83d3012a2146a6feb5b2e95a7b3c6f657ae9c591745981262da8b06e4b61dcdf17
  [envtest-v1.32.0-linux-arm64.tar.gz]=ce6e44c5a3e99b595138cde396c1b179095db477be8ccd9f05cbd135bc15c391000d6e146907922872f0199b9c13a7e8ab6b5402f8cae3522514f0ef65914000
  [envtest-v1.33.0-linux-amd64.tar.gz]=2cb7f5468ed7cea1492f971b715bcc27069e824cf7d5927b7f127f1e8c75cf086eea050543cdb5f79faee0a2bf775f160adf27443aa7ee845d962d04e9d43ac9
  [envtest-v1.33.0-linux-arm64.tar.gz]=366ba32b2154c16e0ce952ed69731feefed187c88030f76a14bda5921a498d0aa25528629fc41c225cf78c91fd4a424a472e38efec91e8fcbd254fac0e150a54
  [envtest-v1.34.1-linux-amd64.tar.gz]=c5e7c237ae18a8c65d0df1214b864ecd19aa9ff4f1383dbd477c202546d778c0f74efe15750ec38f57d8de26ba17cd62f404446cdd3c975399a5d4589de35cdd
  [envtest-v1.34.1-linux-arm64.tar.gz]=bf13d2456183e66d084e28e1c9eed6a408fb77a06d8d1fd0461a7d9bc0c90b63d29ea67870b28f80d1f992acb026007d6f43987753c859c81d6a78bc1ca2c903
  [envtest-v1.35.0-linux-amd64.tar.gz]=130369c16f076e724d089189afaede960316f5f5dea6cf57be7a4fc6f09c77342893192509790e4056e116e232dff832ed863f5bd55dcb55d38f3ab834828a11
  [envtest-v1.35.0-linux-arm64.tar.gz]=e53e2b88398f5b9503e3f074d82a2dcb090c708b34940848607ce658138a5d4a25962e042ab683ccc026a8a6c90c0be7f658e42dde0887369d73c3b68e2fc86c
  [envtest-v1.36.2-linux-amd64.tar.gz]=ea743186c8a799f5cf8faf16969f86189d003cb7d130e0ac4b58789f1e5748dcf30ebe91c837a10d5ac415383da3e10b9e64d65785c938c23e739781cfb76f08
  [envtest-v1.36.2-linux-arm64.tar.gz]=2d72ee985a8e262a3c57dc9f7f0fd891f6a8c7bf7ebaa2db6dc6d8eac8ae28181afe51c1f368b67756cdb40b10de9b205609e1726e5f27f7c6d824dd9c6649ac
  [envtest-v1.37.0-linux-amd64.tar.gz]=1d1c453633b72c161a5d5a886cde7ac850be1a2ac796a9e1d4ffacacc64868295bdd2d57aa66cd0c158f5ce510f5dfe3fbc61ac21bd3dcfb875bd70658aa663a
  [envtest-v1.37.0-linux-arm64.tar.gz]=ae6a670502988200b0131c943758cfd3d3a58cf4e6247ef7f0e6a6467f1cd9a333c802e86101f0446b1b92a0e327387224e1e44fe1a4693da0929c6e529cfe9a
)

mkdir -p "$BIN_DIR"
download=$(mktemp -d)
trap 'rm -rf "$download"' EXIT

if [[ "${1:-}" == envtest ]]; then
  minor="${2:?usage: install.sh envtest <minor>}"
  release="${ENVTEST_RELEASE[$minor]:-}"
  if [[ -z "$release" ]]; then
    echo "::error::No envtest API server pinned for Kubernetes $minor (pinned: $(printf '%s\n' "${!ENVTEST_RELEASE[@]}" | sort -V | paste -sd ' ' -))."
    exit 1
  fi
  # Steps of one job share BIN_DIR, so a minor installed by an earlier step is reused.
  if [[ -f "$BIN_DIR/envtest-$minor/.complete" ]]; then
    echo "envtest $release already installed"
    exit 0
  fi
  asset="envtest-${release}-linux-${arch}.tar.gz"
  curl -fsSL --retry 3 -o "$download/$asset" \
    "https://github.com/kubernetes-sigs/controller-tools/releases/download/envtest-${release}/$asset"
  echo "${SHA512[$asset]}  $download/$asset" | sha512sum -c --quiet - || {
    echo "::error::SHA-512 mismatch for $asset, refusing to install it."
    exit 1
  }
  tar -xzf "$download/$asset" -C "$download"
  mkdir -p "$BIN_DIR/envtest-$minor"
  for binary in etcd kube-apiserver kubectl; do
    command install -m 0755 "$download/controller-tools/envtest/$binary" "$BIN_DIR/envtest-$minor/$binary"
  done
  # Written last, so a partial install is never reused.
  echo "$release" > "$BIN_DIR/envtest-$minor/.complete"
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
