# validate-manifests

Checks rendered Kubernetes manifests in CI, so a broken manifest fails the pull request instead of the Argo CD sync:

| Check | Tool | Fails on | Warns on |
|---|---|---|---|
| Schemas | [kubeconform](https://github.com/yannh/kubeconform), strict | Invalid or unknown fields; a built-in API that a listed Kubernetes version does not serve | — |
| Removed and deprecated APIs | [pluto](https://github.com/FairwindsOps/pluto) | APIs removed in the newest listed version | APIs deprecated in it |
| Kyverno policies (optional) | [Kyverno CLI](https://kyverno.io/docs/kyverno-cli/) | Violations of `Deny` policies; evaluation errors; a policy set the CLI loads no rules from; legacy `kyverno.io` ClusterPolicy / Policy | Violations of `Audit` / `Warn` policies |

Built-in schemas come from a pinned commit of [yannh/kubernetes-json-schema](https://github.com/yannh/kubernetes-json-schema) (kubeconform's default source), and third-party CRD schemas from a pinned commit of the [datreeio CRDs catalog](https://github.com/datreeio/CRDs-catalog). Custom resources are also checked against schemas built from CustomResourceDefinitions: those in the manifests (they take precedence, since they match what is deployed) and those passed in `crds`. Like the catalog's, a built schema rejects unknown fields in nested objects that declare their properties, unless they set `x-kubernetes-preserve-unknown-fields`. Only `apiextensions.k8s.io/v1` CRDs count; a resource of a version its CRD declares but does not serve fails, and a CRD schema with `$ref` (which Kubernetes rejects) fails. Non-built-in kinds without a schema are listed in the job summary as not checked; set `fail_on_missing_schemas: true` to fail on them instead, or add your own schemas with `schema_locations`. A built-in API that a listed Kubernetes version does not serve always fails. `apiextensions.k8s.io/v1` CustomResourceDefinitions in the manifests are checked by the API server itself instead: they are created with `--dry-run=server` on a throwaway kube-apiserver of each requested minor version (envtest 1.32 to 1.37, pinned and checksummed, downloaded only when the manifests hold CRDs), which applies the rules no schema expresses, such as allowed `scope` values, structural schemas and the CEL functions that version offers. A requested minor without a pinned envtest release fails the check. CRDs passed in `crds` are schema sources only. pluto still reports removed CRD API versions.

Helm test hooks (every `helm.sh/hook` event is `test`), which only `helm test` creates, are left out and listed in the job summary; a hook that also runs at install or upgrade is checked. Kyverno sees objects as the API server stores them, with null fields dropped; kubeconform checks them as rendered, so an unknown field fails even when its value is null.

## Usage

Render the manifests first, then point the action at them:

```yaml
- name: Render
  run: |
    mkdir -p rendered policies
    helm template my-app ./charts/my-app -f values/prod.yaml > rendered/my-app.yaml
    # the policy set as the target cluster runs it, including its PolicyExceptions
    helm template policies ./charts/my-policies -f values/prod-policies.yaml > policies/prod.yaml

- uses: unique-ag/actions/kubernetes/validate-manifests@<sha> # validate-manifests@1.0.0
  with:
    manifests: rendered
    kubernetes_versions: "1.32.0 1.34.0" # oldest and newest version you run
    kyverno_policies: policies/prod.yaml
```

Validate each cluster against its own policy set: exceptions and modes differ per cluster, and only the cluster's `Deny` policies fail the check.

## Inputs

| Input | Required | Description |
|---|---|---|
| `manifests` | yes | Space-separated files or directories of rendered manifests; directories are searched for `*.yaml` / `*.yml`, following symlinks (a broken one fails). A path that does not exist fails the action. If no listed path holds a YAML file, the action passes with a notice, since a change may render nothing. A symlink inside a directory must resolve within that directory or the workspace. |
| `kubernetes_versions` | yes | Space-separated `X.Y.Z` versions the manifests must work on, e.g. the oldest and newest cluster version. |
| `crds` | no | Space-separated files or directories of CustomResourceDefinitions to build schemas from, for CRDs the manifests use but do not contain (e.g. installed by an operator at runtime). |
| `schema_locations` | no | Extra kubeconform schema locations, one per line. |
| `fail_on_missing_schemas` | no | `true` also fails on non-built-in kinds without a schema. Default `false`. Built-in APIs a listed Kubernetes version does not serve always fail. |
| `kyverno_policies` | no | Space-separated files or directories of rendered Kyverno policies. `ValidatingPolicy` and `NamespacedValidatingPolicy` documents (`policies.kyverno.io`) are applied with the `PolicyException`s found next to them; other kinds are ignored, except legacy `kyverno.io` ClusterPolicy / Policy, which Kyverno v1.20 no longer executes and which fail the check. Every supplied policy must be loaded by the CLI, and a namespaced policy without a namespace must not share its name with a cluster policy. Empty skips the policy check. |

## Outputs

| Output | Description |
|---|---|
| `files` | Number of manifest files checked. `0` passes; assert it is above `0` if your render must produce output. |
| `errors` | Number of errors. Any error fails the action. |
| `warnings` | Number of warnings. |

## Requirements

A Linux runner (amd64 or arm64) with bash 4.4+, `curl`, `jq`, `openssl` (for the CRD check) and [mikefarah/yq](https://github.com/mikefarah/yq) v4, and access to `github.com` and `raw.githubusercontent.com`. GitHub-hosted Ubuntu runners have all of these.

## Tool versions

`install.sh` pins kubeconform, pluto and the Kyverno CLI with their SHA-256 and refuses an archive that does not match. Keep the Kyverno CLI on the version your clusters run: an older CLI loads no rules from newer policy APIs (the action fails when that happens). To bump a tool, change its version and both checksums in `install.sh`, taken from the release's checksums file. The two schema pins (`K8S_SCHEMAS_BASE`, `CRDS_CATALOG`) live in `validate.sh`; move `K8S_SCHEMAS_BASE` forward when you list a Kubernetes version it does not have yet.
