#!/usr/bin/env bash
# Reinstalls everything on a fresh cluster. Safe to run again.
set -euo pipefail
cd "$(dirname "$0")"
REGION=ap-south-1

aws eks update-kubeconfig --region "$REGION" --name shipguard
VPC_ID=$(terraform -chdir=terraform/platform output -raw vpc_id)

helm repo add eks https://aws.github.io/eks-charts
helm repo add kyverno https://kyverno.github.io/kyverno/
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update

helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system --wait \
  --set clusterName=shipguard --set region="$REGION" --set vpcId="$VPC_ID" \
  --set serviceAccount.name=aws-load-balancer-controller

kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.7/manifests/install.yaml
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

helm upgrade --install kyverno kyverno/kyverno -n kyverno --create-namespace --wait
if [ -f monitoring/prometheus-rules.yaml ]; then
  helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
    -n monitoring --create-namespace --wait
  kubectl apply -f monitoring/
fi

for ns in staging prod; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
done
if ls policies/*.yaml >/dev/null 2>&1; then kubectl apply -f policies/; fi
kubectl apply -f gitops/apps/