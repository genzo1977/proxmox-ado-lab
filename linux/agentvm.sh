#!/bin/bash
# Runs as root on the build agent VM. Args: REGISTRY_HOSTPORT ADO_IP WIN_HOSTNAME K8S_MINOR
# Docker + local registry, kubectl, git, jq; the agent user 'azdo'.
set -euo pipefail
REG=$1; ADO_IP=$2; WIN_HOST=$3; K8S_MINOR=$4
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq docker.io git jq curl ca-certificates gpg qemu-guest-agent chrony >/dev/null
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

# Azure DevOps hands out URLs with its own host name; make it resolvable here.
lc=$(echo "$WIN_HOST" | tr 'A-Z' 'a-z')
grep -q "ado-lab-server" /etc/hosts || echo "$ADO_IP $lc $WIN_HOST # ado-lab-server" >> /etc/hosts

mkdir -p /etc/docker
cat >/etc/docker/daemon.json <<J
{ "insecure-registries": ["$REG"], "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }
J
systemctl restart docker
docker inspect registry >/dev/null 2>&1 || \
  docker run -d --name registry --restart always -p "${REG##*:}:5000" -v /srv/registry:/var/lib/registry registry:2 >/dev/null

if [ ! -f /etc/apt/keyrings/kubernetes-apt-keyring.gpg ]; then
  mkdir -p /etc/apt/keyrings
  curl -fsSL "https://pkgs.k8s.io/core:/stable:/v$K8S_MINOR/deb/Release.key" | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v$K8S_MINOR/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
  apt-get update -qq
fi
apt-get install -y -qq kubectl >/dev/null

id azdo >/dev/null 2>&1 || useradd -m -s /bin/bash azdo
usermod -aG docker azdo
echo "agent VM ready"
