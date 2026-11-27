# values-profiles/

Sample customer setups used to render and test the charts. One small values file per setup;
each file only contains what differs from the chart's own values file (the "base").

- `profiles.yaml` – list of all profiles: base file, namespace, extra Helm flags.
- `k8sosquery/*.yaml`, `kubequery/*.yaml` – the profiles (each file says at the top which setup it represents).

Every profile has checks in `charts/<chart>/tests/profiles_test.yaml` that prove its feature
really appears in the rendered YAML. Run them:

    docker run --rm -v "$PWD":/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 helm unittest charts/k8sosquery charts/kubequery

Rules:
- Image tags use a fake newest version (`9.9.9.9`, `9.9.9.9-Uptycs-Protect`, `9.9.9`) – never `ci-test` or real tags.
- Set every placeholder switch (e.g. `uptycsProtectDisabled`, `isAgentless`) to a real value.
  Exception: `chart-defaults.yaml` keeps the chart's own defaults on purpose, so a change to a default in
  `values.yaml` (e.g. the default image tag) is caught by the snapshots.
- Adding a profile = add the file + an entry in `profiles.yaml` + at least one check in `profiles_test.yaml`.
