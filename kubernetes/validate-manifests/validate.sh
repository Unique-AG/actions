#!/usr/bin/env bash
# Validates rendered manifests with kubeconform, pluto and the Kyverno CLI (inputs: see action.yml).
# Writes a job summary, sets the errors and warnings outputs and exits 1 on any error.
set -euo pipefail

: "${BIN_DIR:?BIN_DIR must be set}"
: "${WORK_DIR:?WORK_DIR must be set}"
: "${MANIFESTS:?the manifests input is required}"
: "${KUBERNETES_VERSIONS:?the kubernetes_versions input is required}"
SCHEMA_LOCATIONS="${SCHEMA_LOCATIONS:-}"
FAIL_ON_MISSING_SCHEMAS="${FAIL_ON_MISSING_SCHEMAS:-false}"
KYVERNO_POLICIES="${KYVERNO_POLICIES:-}"
CRDS="${CRDS:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
OUTPUT="${GITHUB_OUTPUT:-/dev/null}"

# Built-in Kubernetes schemas (kubeconform's default source) and third-party CRD schemas, each pinned to one commit.
K8S_SCHEMAS_BASE='https://raw.githubusercontent.com/yannh/kubernetes-json-schema/e62c03bd5a52fd34ff6ac28d083e2a300e0ae7c1'
K8S_SCHEMAS="$K8S_SCHEMAS_BASE"'/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json'
# Whether a document is only a Helm test hook: every helm.sh/hook event is test (or test-success/test-failure).
HELM_TEST='((.metadata.annotations."helm.sh/hook" // "") | test("^ *test(-success|-failure)? *(, *test(-success|-failure)? *)*$"))'
CRD_GVK='apiextensions.k8s.io/v1/CustomResourceDefinition'
CRDS_CATALOG='https://raw.githubusercontent.com/datreeio/CRDs-catalog/a156431e79b70bc42c4a280a90abc1d5f1045e69/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

errors=0
warnings=0
# Escapes a message as GitHub requires, so a line break in a file name cannot start a new workflow command.
escape() { local s="$*"; s="${s//'%'/%25}"; s="${s//$'\r'/%0D}"; printf '%s' "${s//$'\n'/%0A}"; }
error() { echo "::error::$(escape "$*")"; errors=$((errors + 1)); }
warning() { echo "::warning::$(escape "$*")"; warnings=$((warnings + 1)); }

finish() {
  echo "files=${n:-0}" >> "$OUTPUT"
  echo "errors=$errors" >> "$OUTPUT"
  echo "warnings=$warnings" >> "$OUTPUT"
  {
    echo
    if [[ $errors -gt 0 ]]; then
      echo "**$errors error(s), $warnings warning(s).**"
    else
      echo "**No errors, $warnings warning(s).**"
    fi
  } >> "$SUMMARY"
  echo "Validation finished: $errors error(s), $warnings warning(s)."
  [[ $errors -eq 0 ]]
}

for tool in jq yq; do
  command -v "$tool" >/dev/null || { echo "::error::$tool is required on the runner."; exit 1; }
done
yq --version 2>&1 | grep -q 'mikefarah' || { echo "::error::yq must be mikefarah/yq v4."; exit 1; }

# A built-in API group is the core group (apiVersion without a slash), a group without a dot, or *.k8s.io.
# A missing schema for one of these means the API is not served by that Kubernetes version.
builtin_api() {
  local api="$1" group
  [[ "$api" != */* ]] && return 0
  group="${api%/*}"
  [[ "$group" != *.* || "$group" == *.k8s.io ]]
}

# inside <path> <dir>: whether path lies under dir (everything lies under /).
inside() { [[ "$2" == / || "$1" == "$2"/* ]]; }

# expand <space-separated paths> <out file>: lists every YAML file NUL-delimited, failing on a missing path.
# Links inside a directory are followed but must resolve within that directory or the workspace.
expand() {
  local p f dir real root walk
  local -a paths
  root=$(realpath "${GITHUB_WORKSPACE:-$PWD}")
  walk="$WORK_DIR/walk"
  : > "$2"
  # Split on spaces without glob expansion: a listed path is taken literally.
  read -r -a paths <<< "$1"
  for p in "${paths[@]}"; do
    if [[ -d "$p" ]]; then
      dir=$(realpath "$p")
      # Walk into files first so a find that fails partway fails the check instead of returning a partial list.
      if ! find -L "$p" -type l \( -name '*.yaml' -o -name '*.yml' \) -print0 > "$walk.links" 2> "$walk.log" \
        || ! find -L "$p" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 > "$walk.files" 2>> "$walk.log"; then
        show_log "find errors in $p" "$walk.log"
        error "Could not list every file under $p: $(head -c 500 "$walk.log")"
        continue
      fi
      while IFS= read -r -d '' f; do error "Broken symlink $f."; done < "$walk.links"
      while IFS= read -r -d '' f; do
        real=$(realpath "$f")
        if ! inside "$real" "$dir" && ! inside "$real" "$root"; then
          error "$f links outside $p and the workspace."
          continue
        fi
        printf '%s\0' "$f" >> "$2"
      done < <(sort -z "$walk.files")
    elif [[ -f "$p" ]]; then
      printf '%s\0' "$p" >> "$2"
    else
      error "Path $p does not exist."
    fi
  done
}

# show_log <title> <file>: prints a tool's full output in a collapsed group of the job log.
show_log() {
  [[ -s "$2" ]] || return 0
  echo "::group::$1"
  cat "$2"
  echo
  echo "::endgroup::"
}

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/manifests"
echo "## Kubernetes manifest validation" >> "$SUMMARY"

expand "$MANIFESTS" "$WORK_DIR/files.txt"
[[ $errors -eq 0 ]] || { finish; exit 1; }
if [[ ! -s "$WORK_DIR/files.txt" ]]; then
  echo "::notice::No manifests to check."
  echo "No manifests to check." >> "$SUMMARY"
  finish
  exit 0
fi
# One flat copy for kubeconform and pluto, and one with null fields dropped for Kyverno.
mkdir -p "$WORK_DIR/kyverno-manifests"
n=0
while IFS= read -r -d '' f; do
  n=$((n + 1))
  # A sanitized name keeps separators and line breaks out of the tools' report records.
  safe="${f##*/}"
  safe="${safe//[^A-Za-z0-9._-]/_}"
  name="$(printf '%05d' "$n")-${safe}"
  staged="$WORK_DIR/manifests/$name"
  # Leave out Helm test hooks, which only `helm test` creates. A file yq cannot parse is staged
  # as is, so kubeconform reports it.
  if ! tests=$(yq -N "select($HELM_TEST) | .kind + \"/\" + (.metadata.name // \"\")" "$f" 2>/dev/null); then
    cp "$f" "$staged"
    cp "$f" "$WORK_DIR/kyverno-manifests/$name"
    continue
  fi
  if [[ -n "$tests" ]]; then
    echo "$tests" >> "$WORK_DIR/helm-tests.txt"
    yq "select($HELM_TEST | not)" "$f" > "$staged"
  else
    cp "$f" "$staged"
  fi
  # Kyverno sees objects as the API server stores them: null fields (charts often render empty
  # keys) are dropped on admission. kubeconform keeps them, so an unknown field still fails.
  yq 'del(.. | select(tag == "!!null" and parent | tag == "!!map"))' "$staged" > "$WORK_DIR/kyverno-manifests/$name"
done < "$WORK_DIR/files.txt"
echo "Checking $n file(s)."
if [[ -s "$WORK_DIR/helm-tests.txt" ]]; then
  {
    echo
    echo "Not checked, Helm test hooks (only \`helm test\` creates them): $(sort -u "$WORK_DIR/helm-tests.txt" | sed 's/^/`/; s/$/`/' | paste -sd ',' - | sed 's/,/, /g')"
  } >> "$SUMMARY"
fi

versions=()
for v in $KUBERNETES_VERSIONS; do
  v="${v#v}"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { error "Kubernetes version '$v' is not X.Y.Z."; continue; }
  versions+=("$v")
done
[[ ${#versions[@]} -gt 0 ]] || error "kubernetes_versions lists no valid version."
[[ $errors -eq 0 ]] || { finish; exit 1; }
mapfile -t versions < <(printf '%s\n' "${versions[@]}" | sort -uV)
newest="${versions[-1]}"

# --- Schemas -------------------------------------------------------------------------------------
{
  echo
  echo "### Schemas (kubeconform)"
} >> "$SUMMARY"
# Schemas built from CRD definitions: the crds input first, then CRDs in the manifests, which win.
crd_schemas="$WORK_DIR/crd-schemas"
mkdir -p "$crd_schemas"
crd_files=()
declare -A unserved=()
if [[ -n "$CRDS" ]]; then
  expand "$CRDS" "$WORK_DIR/crd-files.txt"
  [[ $errors -eq 0 ]] || { finish; exit 1; }
  mapfile -d '' -t crd_files < "$WORK_DIR/crd-files.txt"
fi
for f in "${crd_files[@]+"${crd_files[@]}"}" "$WORK_DIR"/manifests/*; do
  [[ -f "$f" ]] || continue
  if ! yq -o json -I0 'select(.kind == "CustomResourceDefinition")' "$f" > "$WORK_DIR/crd.jsonl" 2>/dev/null; then
    # A manifest yq cannot parse is reported by kubeconform; an unreadable crds input is an error.
    [[ "$f" == "$WORK_DIR"/manifests/* ]] || error "Could not read CRDs from $f."
    continue
  fi
  # One jq pass per file; each entry arrives as three lines: its type, its path or message, its schema.
  jq -c -f "$SCRIPT_DIR/crd-to-schema.jq" "$WORK_DIR/crd.jsonl" \
    | jq -r '.type, (.path // .message), ((.schema // null) | tojson)' > "$WORK_DIR/crd-schemas.txt"
  while IFS= read -r type && IFS= read -r rel && IFS= read -r schema; do
    if [[ "$type" == error ]]; then
      error "$rel (in $f)."
      continue
    fi
    # The path comes from the CRD's group, kind and version; anything else could escape the directory.
    if [[ ! "$rel" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?/[a-z0-9]+_[a-z0-9]+\.json$ ]]; then
      error "CRD in $f has an invalid group, kind or version for a schema path: $rel"
      continue
    fi
    if [[ "$type" == unserved ]]; then
      # A version the CRD does not serve must fail even where the catalog has a schema for it.
      rm -f "$crd_schemas/$rel"
      unserved[$rel]=1
      continue
    fi
    unset 'unserved[$rel]'
    mkdir -p "$crd_schemas/${rel%/*}"
    printf '%s\n' "$schema" > "$crd_schemas/$rel"
  done < "$WORK_DIR/crd-schemas.txt"
done
built=$(find "$crd_schemas" -name '*.json' | wc -l | tr -d ' ')
[[ "$built" -gt 0 ]] && echo "- Built $built schema(s) from CRD definitions" >> "$SUMMARY"
not_checked="$WORK_DIR/not-checked.txt"
: > "$not_checked"
for v in "${versions[@]}"; do
  # Without built-in schemas for this version, every built-in kind would look unserved; report that once instead.
  probe="$K8S_SCHEMAS_BASE/v${v}-standalone-strict/configmap-v1.json"
  if ! curl -fsS --retry 3 -o /dev/null "$probe" 2>"$WORK_DIR/probe.log"; then
    show_log "Schema probe for Kubernetes $v" "$WORK_DIR/probe.log"
    error "No Kubernetes $v schemas in the pinned schema set ($(head -c 200 "$WORK_DIR/probe.log")); pick a released patch version or bump the pin."
    continue
  fi
  # The schema set has no standalone CRD schema in any version (JSONSchemaProps is recursive), so v1 CRDs are skipped.
  args=(-strict -summary -verbose -output json -kubernetes-version "$v" -skip "$CRD_GVK" -schema-location "$K8S_SCHEMAS" \
    -schema-location "$crd_schemas"'/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' -schema-location "$CRDS_CATALOG")
  while IFS= read -r loc; do
    [[ -n "$loc" ]] && args+=(-schema-location "$loc")
  done <<< "$SCHEMA_LOCATIONS"
  [[ "$FAIL_ON_MISSING_SCHEMAS" == "true" ]] || args+=(-ignore-missing-schemas)

  report="$WORK_DIR/kubeconform-$v.json"
  "$BIN_DIR/kubeconform" "${args[@]}" "$WORK_DIR/manifests" > "$report" || true
  if ! jq -e '.resources' "$report" >/dev/null 2>&1; then
    error "kubeconform produced no report for Kubernetes $v: $(head -c 500 "$report")"
    continue
  fi

  while IFS=$'\x1f' read -r status file kind name api msg; do
    if [[ "$api" == */* && -n "${unserved["${api%/*}/${kind,,}_${api##*/}.json"]:-}" ]]; then
      error "Kubernetes $v: $kind $name ($api) in $(basename "$file"): its CRD does not serve $api."
      continue
    fi
    case "$status" in
      statusInvalid | statusError)
        error "Kubernetes $v: $kind $name ($api) in $(basename "$file"): $msg" ;;
      statusSkipped)
        if [[ "$api/$kind" != "$CRD_GVK" ]] && builtin_api "$api"; then
          error "Kubernetes $v does not serve $api $kind ($name in $(basename "$file"))."
        else
          echo "$api $kind" >> "$not_checked"
        fi ;;
    esac
  done < <(jq -r '.resources[] | [.status, .filename, .kind, .name, .version, (.msg // "" | gsub("[\t\n\u001f]"; " "))] | map(tostring) | join("\u001f")' "$report")

  jq -r --arg v "$v" '"- Kubernetes \($v): \(.summary.valid) valid, \(.summary.invalid) invalid, \(.summary.errors) errors, \(.summary.skipped) without a schema"' "$report" >> "$SUMMARY"
done
if [[ -s "$not_checked" ]]; then
  {
    echo
    echo "Not checked, no schema found: $(sort -u "$not_checked" | sed 's/^/`/; s/$/`/' | paste -sd ',' - | sed 's/,/, /g')"
  } >> "$SUMMARY"
fi

# --- CRD definitions -----------------------------------------------------------------------------
# No schema expresses the API server's CRD rules (scope values, structural schemas, CEL by version), so
# rendered CRDs are created with --dry-run=server on a throwaway kube-apiserver of each requested minor.
crd_dir="$WORK_DIR/crds-to-check"
mkdir -p "$crd_dir"
: > "$WORK_DIR/crd-sources.txt"
crds=0
for f in "$WORK_DIR"/manifests/*; do
  [[ -f "$f" ]] || continue
  # A file yq cannot parse is already reported by kubeconform.
  yq -o json -I0 'select(.apiVersion == "apiextensions.k8s.io/v1" and .kind == "CustomResourceDefinition")' "$f" \
    > "$WORK_DIR/crd-docs.jsonl" 2>/dev/null || continue
  while IFS= read -r doc; do
    [[ -n "$doc" ]] || continue
    crds=$((crds + 1))
    printf '%s\n' "$doc" > "$crd_dir/$(printf '%05d' "$crds").json"
    basename "$f" >> "$WORK_DIR/crd-sources.txt"
  done < "$WORK_DIR/crd-docs.jsonl"
done

apiserver_pids=()
stop_apiserver() {
  [[ ${#apiserver_pids[@]} -eq 0 ]] && return 0
  # Throwaway processes: SIGKILL, since kube-apiserver can wait on its graceful shutdown for minutes.
  kill -9 "${apiserver_pids[@]}" 2>/dev/null || true
  wait "${apiserver_pids[@]}" 2>/dev/null || true
  apiserver_pids=()
}
trap stop_apiserver EXIT

# start_apiserver <bin dir>: runs etcd and kube-apiserver on loopback ports; sets kube=(kubectl with flags).
# Like envtest, etcd skips fsync: the data is thrown away, and fsync on slow runner disks stalls it.
start_apiserver() {
  local bin="$1" dir="$WORK_DIR/envtest-${1##*-}" base etcd_port peer_port api_port i pid
  rm -rf "$dir"
  mkdir -p "$dir/certs"
  base=$((20000 + RANDOM % 20000))
  etcd_port=$base peer_port=$((base + 1)) api_port=$((base + 2))
  openssl genrsa -out "$dir/sa.key" 2048 2>/dev/null && openssl rsa -in "$dir/sa.key" -pubout -out "$dir/sa.pub" 2>/dev/null \
    || { error "Could not create a service account key for the CRD check."; return 1; }
  token=$(openssl rand -hex 16)
  echo "$token,validate-manifests,validate-manifests,system:masters" > "$dir/tokens.csv"
  "$bin/etcd" --data-dir "$dir/etcd" --listen-client-urls "http://127.0.0.1:$etcd_port" \
    --advertise-client-urls "http://127.0.0.1:$etcd_port" --listen-peer-urls "http://127.0.0.1:$peer_port" \
    --initial-advertise-peer-urls "http://127.0.0.1:$peer_port" --initial-cluster "default=http://127.0.0.1:$peer_port" \
    --unsafe-no-fsync > "$dir/etcd.log" 2>&1 &
  apiserver_pids+=($!)
  "$bin/kube-apiserver" --etcd-servers "http://127.0.0.1:$etcd_port" --bind-address 127.0.0.1 \
    --secure-port "$api_port" --cert-dir "$dir/certs" --token-auth-file "$dir/tokens.csv" --authorization-mode RBAC \
    --service-account-issuer https://validate-manifests.invalid --service-account-key-file "$dir/sa.pub" \
    --service-account-signing-key-file "$dir/sa.key" --service-cluster-ip-range 10.0.0.0/24 \
    > "$dir/apiserver.log" 2>&1 &
  apiserver_pids+=($!)
  # A request timeout keeps a stalled server from hanging the job.
  kube=("$bin/kubectl" --server "https://127.0.0.1:$api_port" --insecure-skip-tls-verify --token "$token" --request-timeout 60s)
  for ((i = 0; i < 180; i++)); do
    "${kube[@]}" get --raw /readyz >/dev/null 2>&1 && return 0
    # Stop waiting as soon as either process has exited; kill -0 on several PIDs succeeds if any is alive.
    for pid in "${apiserver_pids[@]}"; do kill -0 "$pid" 2>/dev/null || break 2; done
    sleep 1
  done
  show_log "etcd" "$dir/etcd.log"
  show_log "kube-apiserver" "$dir/apiserver.log"
  error "The kube-apiserver for the CRD check did not become ready."
  return 1
}

if [[ $crds -gt 0 ]]; then
  mapfile -t sources < "$WORK_DIR/crd-sources.txt"
  mapfile -t minors < <(printf '%s\n' "${versions[@]}" | cut -d. -f1,2 | sort -uV)
  for minor in "${minors[@]}"; do
    if ! BIN_DIR="$BIN_DIR" "$SCRIPT_DIR/install.sh" envtest "$minor" > "$WORK_DIR/envtest-install-$minor.log" 2>&1; then
      show_log "envtest install for Kubernetes $minor" "$WORK_DIR/envtest-install-$minor.log"
      error "Could not install a kube-apiserver for Kubernetes $minor: $(grep -m1 '::error::' "$WORK_DIR/envtest-install-$minor.log" | sed 's/^::error:://')"
      continue
    fi
    echo "Checking $crds CRD(s) on a Kubernetes $minor API server."
    started=$SECONDS
    if ! start_apiserver "$BIN_DIR/envtest-$minor"; then
      stop_apiserver
      continue
    fi
    server=$("$BIN_DIR/envtest-$minor/kube-apiserver" --version | awk '{print $2}')
    invalid=0
    for ((i = 1; i <= crds; i++)); do
      doc="$crd_dir/$(printf '%05d' "$i").json"
      if ! out=$("${kube[@]}" create --dry-run=server -o name -f "$doc" 2>&1); then
        invalid=$((invalid + 1))
        error "CRD $(jq -r '.metadata.name // "?"' "$doc") in ${sources[$((i - 1))]} is invalid for Kubernetes $server: $(head -c 500 <<< "$out")"
        # A timeout says nothing about the CRD; show the server's side of it.
        [[ "$out" == *"Timeout"* || "$out" == *"timeout"* ]] && show_log "kube-apiserver" "$WORK_DIR/envtest-$minor/apiserver.log"
      fi
    done
    echo "Checked $crds CRD(s) on Kubernetes $server in $((SECONDS - started))s."
    {
      echo
      echo "### CRD definitions (kube-apiserver $server)"
      echo "- $crds CRD(s) checked, $invalid invalid"
    } >> "$SUMMARY"
    stop_apiserver
  done
fi

# --- Removed and deprecated APIs -----------------------------------------------------------------
{
  echo
  echo "### Removed and deprecated APIs (pluto, Kubernetes $newest)"
} >> "$SUMMARY"
pluto_out="$WORK_DIR/pluto.json"
"$BIN_DIR/pluto" detect-files -d "$WORK_DIR/manifests" --target-versions "k8s=v$newest" -o json > "$pluto_out" 2> "$WORK_DIR/pluto.log" || true
show_log "pluto stderr" "$WORK_DIR/pluto.log"
if jq -e '.items' "$pluto_out" >/dev/null 2>&1; then
  removed=0 deprecated=0
  while IFS=$'\x1f' read -r state name file api kind replacement; do
    if [[ "$state" == removed ]]; then
      error "$api $kind ($name in $(basename "$file")) is removed in Kubernetes $newest; use $replacement."
      removed=$((removed + 1))
    else
      warning "$api $kind ($name in $(basename "$file")) is deprecated in Kubernetes $newest; use $replacement."
      deprecated=$((deprecated + 1))
    fi
  done < <(jq -r '.items[] | [(if .removed then "removed" else "deprecated" end), .name, .filePath, .api.version, .api.kind, (.api["replacement-api"] // "its replacement")] | map(tostring) | join("\u001f")' "$pluto_out")
  echo "- $removed removed, $deprecated deprecated" >> "$SUMMARY"
elif jq -e 'has("target-versions")' "$pluto_out" >/dev/null 2>&1; then
  echo "- None" >> "$SUMMARY"
else
  error "pluto produced no report: $(head -c 500 "$pluto_out" "$WORK_DIR/pluto.log")"
fi

# --- Kyverno policies ----------------------------------------------------------------------------
if [[ -n "$KYVERNO_POLICIES" ]]; then
  {
    echo
    echo "### Kyverno policies"
  } >> "$SUMMARY"
  expand "$KYVERNO_POLICIES" "$WORK_DIR/policy-files.txt"
  policies="$WORK_DIR/policies.yaml"
  exceptions="$WORK_DIR/exceptions.yaml"
  : > "$policies"
  : > "$exceptions"
  if [[ -s "$WORK_DIR/policy-files.txt" ]]; then
    mapfile -d '' -t policy_files < "$WORK_DIR/policy-files.txt"
    # The CLI loads no rules from a file that also holds other kinds, so policies and exceptions go to files of their own.
    yq eval-all 'select(.kind == "ValidatingPolicy" or .kind == "NamespacedValidatingPolicy")' "${policy_files[@]}" > "$policies"
    # Kyverno v1.20 no longer executes the legacy kyverno.io types; checking without them would pass them silently.
    legacy=$(yq eval-all 'select((.apiVersion // "" | test("^kyverno\\.io/")) and (.kind == "ClusterPolicy" or .kind == "Policy")) | .kind + "/" + .metadata.name' "${policy_files[@]}" | grep -v '^---$' || true)
    if [[ -n "$legacy" ]]; then
      error "Legacy kyverno.io policies are not supported (Kyverno v1.20 does not execute them), migrate them to ValidatingPolicy: $(echo "$legacy" | paste -sd ',' - | sed 's/,/, /g')"
    fi
    yq eval-all 'select(.kind == "PolicyException")' "${policy_files[@]}" > "$exceptions"
  fi

  if [[ ! -s "$policies" ]]; then
    error "kyverno_policies holds no ValidatingPolicy or NamespacedValidatingPolicy."
  else
    # Deny fails the check, Audit or Warn warns. Keys match the report: <namespace>/<name> for a namespaced
    # policy with a namespace, else <name>; when two policies share a key, Deny wins.
    yq eval-all -o json -I0 '.' "$policies" | jq -s '
      map(select(type == "object" and (.kind == "ValidatingPolicy" or .kind == "NamespacedValidatingPolicy"))
        | {key: (if .kind == "NamespacedValidatingPolicy" and .metadata.namespace then "\(.metadata.namespace)/\(.metadata.name)" else .metadata.name end),
           deny: ((.spec.validationActions // ["Deny"]) | index("Deny") != null)})
      | group_by(.key) | map({(.[0].key): (map(.deny) | any)}) | add // {}' > "$WORK_DIR/modes.json"
    # A namespaced policy without a namespace is reported by bare name, so it cannot share one with a cluster policy.
    ambiguous=$(yq eval-all -o json -I0 '.' "$policies" | jq -r -s '
      map(select(type == "object" and (.kind == "ValidatingPolicy" or (.kind == "NamespacedValidatingPolicy" and (.metadata.namespace // "") == ""))))
      | group_by(.metadata.name) | map(select(map(.kind) | unique | length > 1) | .[0].metadata.name) | join(", ")')
    [[ -z "$ambiguous" ]] || error "ValidatingPolicy and namespace-less NamespacedValidatingPolicy share a name, so their results cannot be told apart: $ambiguous. Set metadata.namespace on the namespaced one."
    expected=$(yq eval-all -o json -I0 '.' "$policies" | jq -s 'map(select(type == "object" and (.kind == "ValidatingPolicy" or .kind == "NamespacedValidatingPolicy"))) | length')

    exception_args=()
    [[ -s "$exceptions" ]] && exception_args=(--exception "$exceptions")
    report="$WORK_DIR/kyverno.json"
    "$BIN_DIR/kyverno" apply "$policies" --resource "$WORK_DIR/kyverno-manifests" ${exception_args[@]+"${exception_args[@]}"} \
      --policy-report --output-format json > "$WORK_DIR/kyverno-raw.txt" 2> "$WORK_DIR/kyverno.log" || true
    # Namespaced policies add their own report after a --- separator; merge every document into one.
    yq eval-all -o json -I0 '.' "$WORK_DIR/kyverno-raw.txt" 2>> "$WORK_DIR/kyverno.log" \
      | jq -s 'map(select(type == "object" and has("summary"))) | if length == 0 then empty else
          {summary: (map(.summary) | reduce .[] as $s ({}; reduce ($s | keys[]) as $k (.; .[$k] += $s[$k]))),
           results: (map(.results // []) | add)} end' > "$report" 2>> "$WORK_DIR/kyverno.log" || true
    show_log "Kyverno CLI stderr" "$WORK_DIR/kyverno.log"

    # The JSON report does not say how many rules the CLI loaded, so count them in a text-mode run on one Pod.
    printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: rule-count-probe\n  namespace: default\nspec:\n  containers:\n    - name: probe\n      image: probe\n' > "$WORK_DIR/probe-pod.yaml"
    "$BIN_DIR/kyverno" apply "$policies" --resource "$WORK_DIR/probe-pod.yaml" > "$WORK_DIR/probe.log" 2>&1 || true
    rules=$(grep -oE 'Applying [0-9]+ policy rule' "$WORK_DIR/probe.log" | grep -oE '[0-9]+' | head -1 || true)
    if ! jq -e '.summary' "$report" >/dev/null 2>&1; then
      error "The Kyverno CLI produced no report: $(head -c 500 "$WORK_DIR/kyverno.log")"
    elif [[ "${rules:-0}" -ne "$expected" ]]; then
      # The CLI skips a policy it does not support silently, and counts one rule per policy; a shortfall fails.
      show_log "Kyverno CLI rule-count probe" "$WORK_DIR/probe.log"
      error "The Kyverno CLI applied ${rules:-0} of $expected policies; check that its version supports every policy's apiVersion: $(head -c 500 "$WORK_DIR/probe.log")"
    else
      enforced=0 audited=0 failed=0
      while IFS=$'\x1f' read -r result policy rule resources msg; do
        case "$result" in
          fail | warn)
            if jq -e --arg p "$policy" 'if has($p) then .[$p] else true end' "$WORK_DIR/modes.json" >/dev/null; then
              error "Kyverno policy $policy denies $resources: $msg"
              enforced=$((enforced + 1))
            else
              warning "Kyverno policy $policy (audit) flags $resources: $msg"
              audited=$((audited + 1))
            fi ;;
          error)
            error "Kyverno policy $policy could not evaluate $resources: $msg"
            failed=$((failed + 1)) ;;
        esac
      done < <(jq -r '.results[]? | select(.result == "fail" or .result == "warn" or .result == "error") |
        [.result, .policy, (.rule // ""), ([.resources[]? | "\(.kind)/\(if .namespace then .namespace + "/" else "" end)\(.name)"] | join(", ")), (.message // "" | gsub("[\t\n\u001f]"; " "))] | map(tostring) | join("\u001f")' "$report")
      jq -r --arg r "$rules" --argjson e "${#exception_args[@]}" '"- \($r) rules, \(if $e > 0 then "exceptions applied" else "no exceptions" end): \(.summary.pass // 0) pass, \(.summary.skip // 0) skip, \(.summary.fail // 0) fail, \(.summary.warn // 0) warn, \(.summary.error // 0) error"' "$report" >> "$SUMMARY"
      echo "- $enforced violation(s) of enforced policies, $audited of audit-only policies, $failed evaluation error(s)" >> "$SUMMARY"
    fi
  fi
fi

finish
