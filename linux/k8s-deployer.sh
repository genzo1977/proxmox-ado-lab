#!/bin/bash
# Runs as root on the control plane after the worker joined. Args: CP_IP NAMESPACE
# Prints a kubeconfig for ServiceAccount azdo-deployer (admin of NAMESPACE only).
set -euo pipefail
CP_IP=$1; NS=$2
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl apply -f - >/dev/null <<Y
apiVersion: v1
kind: Namespace
metadata: { name: $NS }
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: azdo-deployer, namespace: $NS }
---
apiVersion: v1
kind: Secret
metadata:
  name: azdo-deployer-token
  namespace: $NS
  annotations: { kubernetes.io/service-account.name: azdo-deployer }
type: kubernetes.io/service-account-token
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: azdo-deployer-admin, namespace: $NS }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: admin }
subjects: [ { kind: ServiceAccount, name: azdo-deployer, namespace: $NS } ]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: azdo-deployer-read }
rules:
- apiGroups: [""]
  resources: [namespaces, nodes]
  verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: azdo-deployer-read }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: azdo-deployer-read }
subjects: [ { kind: ServiceAccount, name: azdo-deployer, namespace: $NS } ]
Y
for i in $(seq 30); do
  TOKEN=$(kubectl -n "$NS" get secret azdo-deployer-token -o jsonpath='{.data.token}' 2>/dev/null | base64 -d) || true
  [ -n "${TOKEN:-}" ] && break; sleep 2
done
[ -n "${TOKEN:-}" ] || { echo "no token" >&2; exit 1; }
CA=$(base64 -w0 /etc/kubernetes/pki/ca.crt)
cat <<K
apiVersion: v1
kind: Config
clusters:
- name: ado-lab
  cluster:
    server: https://$CP_IP:6443
    certificate-authority-data: $CA
users:
- name: azdo-deployer
  user:
    token: $TOKEN
contexts:
- name: azdo-deployer@ado-lab
  context: { cluster: ado-lab, user: azdo-deployer, namespace: $NS }
current-context: azdo-deployer@ado-lab
K
