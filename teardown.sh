#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
kubectl delete applications -n argocd --all
kubectl delete ingress -A --all
sleep 90
export TF_VAR_my_ip="$(curl -s https://checkip.amazonaws.com)/32"
terraform -chdir=terraform/platform destroy
