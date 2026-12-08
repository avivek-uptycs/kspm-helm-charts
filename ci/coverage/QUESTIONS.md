# Questions for the chart owners (D5b step 4)

Coverage gaps that are not bugs we can prove and not things a test can check: the chart does something, but we
cannot tell from the code, values.yaml or the PR history what is INTENDED. Each one is listed in
`ci/coverage/exceptions.yaml` with category `intent-question` and its number here. When an owner answers:

- "remove it" -> remove the code/key, then remove the exception (the coverage check reports it STALE otherwise).
- "it should do X" -> fix the chart, write a test for X, remove the exception.
- "keep it as it is" -> change the category to `equivalent`/`unreachable` with the owner's answer as the reason.

| # | Chart | What we found | Repro | Question |
|---|-------|---------------|-------|----------|
| Q1 | both | Helper `<chart>.fullname` (reads `nameOverride`, `fullnameOverride`, `.Release.Name`) is defined but **no template calls it** – every object name is fixed (`uptycs-osquery`, `kubequery-sa`, ...). So `fullnameOverride` has no effect at all. | `helm template x charts/kubequery -n kubequery --set uptycsCloud=a.uptycs.io --set fullnameOverride=acme \| grep -c acme` -> 0 | Remove the helper and the key, or should object names follow `fullnameOverride`? |
| Q2 | both | Helper `<chart>.labels` (standard `helm.sh/chart`, `app.kubernetes.io/*` labels) is defined but no template calls it – objects carry no standard Helm labels. | `helm template ... \| grep -c app.kubernetes.io/managed-by` -> 0 | Remove it, or put the standard labels on every object? |
| Q3 | both | `serviceAccount.create`, `serviceAccount.name`, `serviceAccount.annotations` are read only by helper `<chart>.serviceAccountName`, which no template calls. The ServiceAccount is always `uptycs-osquery` / `kubequery-sa`; setting `serviceAccount.create=false` still creates it. | `--set serviceAccount.create=false --set serviceAccount.name=mine` -> ServiceAccount still `kubequery-sa`, pods still use it (tests: "[serviceaccount] ... no effect") | Support these keys (use an existing SA, annotations), or remove them from values.yaml? |
| Q4 | k8sosquery | Helper `k8sosquery.mountList` treats `mountPath` as optional (`if hasKey $v "mountPath"`). A `volumeMounts` item without it renders a mount with no `mountPath`, which Kubernetes rejects. | `--set 'daemonset.containers.volumeMounts[0].name=x'` -> `- name: x` with no mountPath | Fail the render with a clear message ("mountPath is required") instead? |
| Q5 | k8sosquery | `daemonset.volumes: []` renders a pod whose only volume is the chart's own `config`, while the containers still mount `host`, `osquery`, `secret`, `nginxsecret` -> invalid pod (both the default DaemonSet and the node-group DaemonSets). | `--set-json 'daemonset.volumes=[]'` | Fail the render with a clear message, or keep the chart's own volumes when the list is empty? |
| Q6 | kubequery | `livenessProbe` with `exec.command: []` renders an exec probe with no command (Kubernetes rejects it). k8sosquery falls back to its default command instead. | `--set-json 'deployment.spec.containers.livenessProbe={"exec":{"command":[]}}'` | Fail with a clear message, or fall back to a default like k8sosquery? |
| Q7 | both | Keys a test sets but that change nothing in the output ("covered with no effect" in the keys report): see the list below. Q1 and Q3 explain most of them. | `ci/scripts/check-coverage.sh keys` (lines marked "no effect") | Remove them from values.yaml, or make them work? |

Q7 keys (from `check-coverage.sh keys`, 2026-12-07):
| Chart | Key | Why it changes nothing |
|-------|-----|------------------------|
| k8sosquery | `nameOverride` | read only by helpers `k8sosquery.fullname` / `k8sosquery.name`, which no template calls (Q1) |
| k8sosquery | `fullnameOverride` | read only by `k8sosquery.fullname`, which no template calls (Q1) |
| k8sosquery | `serviceAccount.create`, `serviceAccount.name` | read only by `k8sosquery.serviceAccountName`, which no template calls (Q3) |
| k8sosquery | `serviceAccount.annotations` | no template reads it (Q3) |
| kubequery | `fullnameOverride` | read only by `kubequery.fullname`, which no template calls (Q1) |
| kubequery | `serviceAccount.create`, `serviceAccount.name` | read only by `kubequery.serviceAccountName`, which no template calls (Q3) |
| kubequery | `webhook.caBundle` | no template reads it – the webhook CA is generated on every render (`genCA` in validating-webhooks.yaml) |
| kubequery | `webhookServerTLS.crt`, `webhookServerTLS.key` | no template reads them – the webhook cert is generated on every render; a customer's own cert is ignored |

(kubequery `nameOverride` does have an effect: it is the CN of the generated webhook certificate.)
