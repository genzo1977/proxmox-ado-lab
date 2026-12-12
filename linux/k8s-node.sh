#!/bin/bash
# Runs as root on each Kubernetes node. Args: K8S_MINOR REGISTRY_HOSTPORT
# Idempotent: containerd, kubeadm/kubelet/kubectl, trusts the lab's plain-http registry.
set -euo pipefail
K8S_MINOR=$1; REG=$2
export DEBIAN_FRONTEND=noninteractive

cat >/etc/modules-load.d/k8s.conf <<M
overlay
br_netfilter
M
modprobe overlay; modprobe br_netfilter
cat >/etc/sysctl.d/99-k8s.conf <<S
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
S
sysctl --system >/dev/null
swapoff -a; sed -i '/\sswap\s/d' /etc/fstab

apt-get update -qq
apt-get install -y -qq containerd apt-transport-https ca-certificates curl gpg qemu-guest-agent chrony >/dev/null
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

mkdir -p /etc/containerd
if ! grep -q 'ado-lab' /etc/containerd/config.toml 2>/dev/null; then
  { echo "# ado-lab"; containerd config default; } > /etc/containerd/config.toml
  sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
  sed -i "s#config_path = ['\"]['\"]#config_path = '/etc/containerd/certs.d'#" /etc/containerd/config.toml
fi
# containerd >= 2.1 pulls through the transfer service, which ignored our plain-http
# hosts.toml ("server gave HTTP response to HTTPS client"). Use the classic CRI pull path.
C=/etc/containerd/config.toml
if grep -q "^[[:space:]]*\[plugins.'io.containerd.cri.v1.images'\]" "$C"; then
  if grep -q 'use_local_image_pull' "$C"; then
    sed -i 's/use_local_image_pull = .*/use_local_image_pull = true/' "$C"
  else
    sed -i "/^[[:space:]]*\[plugins.'io.containerd.cri.v1.images'\]/a\    use_local_image_pull = true" "$C"
  fi
fi
mkdir -p "/etc/containerd/certs.d/$REG"
cat >"/etc/containerd/certs.d/$REG/hosts.toml" <<H
server = "http://$REG"
[host."http://$REG"]
  capabilities = ["pull", "resolve"]
  skip_verify = true
H
systemctl restart containerd

if [ ! -f /etc/apt/keyrings/kubernetes-apt-keyring.gpg ]; then
  mkdir -p /etc/apt/keyrings
  curl -fsSL "https://pkgs.k8s.io/core:/stable:/v$K8S_MINOR/deb/Release.key" | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v$K8S_MINOR/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
  apt-get update -qq
fi
apt-get install -y -qq kubelet kubeadm kubectl >/dev/null
apt-mark hold kubelet kubeadm kubectl >/dev/null
systemctl enable kubelet >/dev/null
echo "node ready for kubeadm"
