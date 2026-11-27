# schemas/

Schemas for resources that are **not** part of standard Kubernetes, used by `ci/scripts/validate-schemas.sh`.
Standard Kubernetes schemas (DaemonSet, ConfigMap, ...) are downloaded once per Kubernetes version and cached;
they are not stored here.

Kept in the repo on purpose: the CI never depends on a third-party site for them, and kubeconform hangs when it
combines its download cache with a remote CRD schema (seen 2026-11-27).

| File | Resource | Source |
|---|---|---|
| `securitycontextconstraints_security.openshift.io_v1.json` | OpenShift `SecurityContextConstraints` (both charts, OpenShift only) | [datreeio/CRDs-catalog](https://github.com/datreeio/CRDs-catalog) `openshift/v4.15-strict/`, commit `b8a01b5` (2024-07-06), sha256 `052d3eee…6012c07`. Its `required` list matches OpenShift's own CRD in [openshift/api](https://github.com/openshift/api/blob/master/security/v1/zz_generated.crd-manifests/0000_03_config-operator_01_securitycontextconstraints.crd.yaml). |

File name pattern (kubeconform): `{{.ResourceKind}}_{{.Group}}_{{.ResourceAPIVersion}}.json`, all lower case.
When a chart adds a new non-standard kind, the check fails with "could not find schema" – add its schema here.
