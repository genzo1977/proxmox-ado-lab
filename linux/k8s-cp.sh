#!/bin/bash
# Runs as root on the control plane. Args: CP_IP POD_CIDR
# kubeadm init (once), flannel, deployer ServiceAccount + kubeconfig for Azure DevOps.
set -euo pipefail
CP_IP=$1; POD_CIDR=$2
export KUBECONFIG=/etc/kubernetes/admin.conf

if [ ! -f /etc/kubernetes/admin.conf ]; then
  kubeadm init --apiserver-advertise-address "$CP_IP" --pod-network-cidr "$POD_CIDR" \
    --apiserver-cert-extra-sans "$CP_IP" >/root/kubeadm-init.log
fi
mkdir -p /root/.kube && cp -f /etc/kubernetes/admin.conf /root/.kube/config
mkdir -p /home/labadmin/.kube && cp -f /etc/kubernetes/admin.conf /home/labadmin/.kube/config && chown -R labadmin: /home/labadmin/.kube

if ! kubectl -n kube-flannel get ds kube-flannel-ds >/dev/null 2>&1; then
  curl -fsSL https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml \
    | sed "s#10.244.0.0/16#$POD_CIDR#" | kubectl apply -f - >/dev/null
fi
kubeadm token create --print-join-command > /root/join.sh
echo "control plane initialised"
