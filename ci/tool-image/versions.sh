#!/usr/bin/env bash
# Prints every tool's version. Fails if any tool is missing.
set -euo pipefail
echo "helm          : $(helm version --short)"
echo "helm4         : $(helm4 version --short)"
echo "kubectl       : $(kubectl version --client -o json | jq -r .clientVersion.gitVersion)"
echo "helm-unittest : $(helm plugin list | awk '$1=="unittest"{print $2}')"
echo "kubeconform   : $(kubeconform -v)"
echo "dyff          : $(dyff version | awk '{print $NF}')"
echo "yq            : $(yq --version | awk '{print $NF}')"
echo "jq            : $(jq --version)"
echo "git           : $(git --version | awk '{print $3}')"
helm plugin list | grep -q '^unittest' || { echo "helm-unittest missing"; exit 1; }
helm4 version --short | grep -q '^v4\.' || { echo "helm4 is not helm 4"; exit 1; }
helm version --short | grep -q '^v3\.' || { echo "helm is not helm 3"; exit 1; }
