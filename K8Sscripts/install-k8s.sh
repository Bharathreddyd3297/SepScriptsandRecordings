#!/usr/bin/env bash
# ====================================================================
#  Single-node Kubernetes lab installer
#  kubeadm + containerd 2.x + Calico CNI (Tigera operator)
#
#  Auto-detects (no prompts):
#    - latest stable Kubernetes release and its apt repo
#    - latest containerd, runc and Calico releases
#    - CPU architecture (amd64 / arm64)
#    - the VM's IP address (interface holding the default route)
#    - a pod network CIDR that does not clash with the VM's networks
#
#  Every value can be overridden, e.g.:
#    VM_IP=192.168.56.10 ./install-k8s.sh
#    K8S_VERSION=v1.35 POD_CIDR=10.244.0.0/16 ./install-k8s.sh
#    SINGLE_NODE=false ./install-k8s.sh     # keep control-plane taint (multi-node)
#
#  Run as a NORMAL user that has sudo rights (not as root).
#  Tested target: fresh Ubuntu 22.04 / 24.04 (Debian should also work).
# ====================================================================
set -euo pipefail

# ---------- helpers -------------------------------------------------
log()  { echo -e "\n\033[1;34m>> $*\033[0m"; }
ok()   { echo -e "   \033[1;32m✔\033[0m $*"; }
die()  { echo -e "\n\033[1;31m✖ $*\033[0m" >&2; exit 1; }

# Latest release tag of a GitHub repo, without the GitHub API (no rate limits)
latest_tag() {
  curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest" \
    | sed 's#.*/tag/##'
}

# Retry a command until it succeeds or the timeout (seconds) runs out
wait_until() {
  local timeout=$1 msg=$2; shift 2
  local waited=0
  until "$@" >/dev/null 2>&1; do
    (( waited >= timeout )) && die "Timed out after ${timeout}s waiting for: $msg"
    echo "   ...waiting for $msg"
    sleep 10; waited=$((waited + 10))
  done
  ok "$msg"
}

# Pick a pod CIDR that does not overlap any address/route on this VM or the Service CIDR
pick_pod_cidr() {
  python3 - <<'PY'
import ipaddress, subprocess
used = [ipaddress.ip_network("10.96.0.0/12")]          # kubeadm default Service CIDR
run = lambda *a: subprocess.run(list(a), capture_output=True, text=True).stdout.splitlines()
for line in run("ip", "-o", "-4", "addr", "show"):
    used.append(ipaddress.ip_interface(line.split()[3]).network)
for line in run("ip", "-4", "route", "show"):
    dst = line.split()[0]
    if "/" in dst:
        used.append(ipaddress.ip_network(dst, strict=False))
for cand in ["10.244.0.0/16", "192.168.0.0/16", "172.16.0.0/16", "10.200.0.0/16"]:
    net = ipaddress.ip_network(cand)
    if not any(net.overlaps(u) for u in used):
        print(cand)
        break
PY
}

# ====================================================================
#  Pre-flight checks
# ====================================================================
log "Running pre-flight checks..."

[[ $EUID -eq 0 ]] && die "Run this as a normal user with sudo rights, not as root (kubeconfig goes to \$HOME)."
sudo -v || die "This user needs sudo rights."

. /etc/os-release
[[ "$ID" == "ubuntu" || "$ID" == "debian" ]] || die "Only Ubuntu/Debian are supported (found: $ID)."
ok "OS: $PRETTY_NAME"

[[ -f /etc/kubernetes/admin.conf ]] && die "Kubernetes is already initialised on this VM. Reset first: sudo kubeadm reset -f"

CPUS=$(nproc)
MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
(( CPUS >= 2 ))     || die "kubeadm needs at least 2 CPUs (found $CPUS)."
(( MEM_MB >= 1700 )) || die "kubeadm needs at least ~2 GB RAM (found ${MEM_MB} MB)."
ok "Resources: ${CPUS} CPUs, ${MEM_MB} MB RAM"

case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) die "Unsupported CPU architecture: $(uname -m)" ;;
esac
ok "Architecture: $ARCH"

log "Installing base tools..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl gpg ca-certificates apt-transport-https python3 iproute2 >/dev/null
ok "curl, gpg, python3, iproute2"

# ====================================================================
#  Fetch versions & machine details
# ====================================================================
log "Detecting latest versions and VM details..."

if [[ -z "${K8S_VERSION:-}" ]]; then
  K8S_FULL=$(curl -fsSL https://dl.k8s.io/release/stable.txt)      # e.g. v1.36.2
  K8S_VERSION=$(echo "$K8S_FULL" | cut -d. -f1,2)                  # e.g. v1.36
fi
# If the apt repo for a brand-new minor isn't published yet, step back one minor
if ! curl -fsSI "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" >/dev/null 2>&1; then
  MINOR=${K8S_VERSION#v1.}
  K8S_VERSION="v1.$((MINOR - 1))"
  curl -fsSI "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" >/dev/null 2>&1 \
    || die "Could not find a Kubernetes apt repo for ${K8S_VERSION}."
fi

CONTAINERD_VERSION=${CONTAINERD_VERSION:-$(latest_tag containerd/containerd)}
RUNC_VERSION=${RUNC_VERSION:-$(latest_tag opencontainers/runc)}
CALICO_VERSION=${CALICO_VERSION:-$(latest_tag projectcalico/calico)}

for v in CONTAINERD_VERSION RUNC_VERSION CALICO_VERSION; do
  [[ "${!v}" == v* ]] || die "Could not detect $v (got '${!v}'). Check internet/GitHub access."
done

VM_IP=${VM_IP:-$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')}
[[ -n "$VM_IP" ]] || die "Could not detect the VM IP. Re-run with VM_IP=<ip> ./install-k8s.sh"

POD_CIDR=${POD_CIDR:-$(pick_pod_cidr)}
[[ -n "$POD_CIDR" ]] || die "No free pod CIDR found. Re-run with POD_CIDR=<cidr> ./install-k8s.sh"

NODE_NAME=$(hostname -s | tr '[:upper:]' '[:lower:]')
SINGLE_NODE=${SINGLE_NODE:-true}

cat <<EOF

   ┌──────────────────────────────────────────────────────┐
     Kubernetes repo : ${K8S_VERSION}
     containerd      : ${CONTAINERD_VERSION}
     runc            : ${RUNC_VERSION}
     Calico CNI      : ${CALICO_VERSION}
     Node name       : ${NODE_NAME}
     VM IP           : ${VM_IP}
     Pod CIDR        : ${POD_CIDR}
     Service CIDR    : 10.96.0.0/12
     Single node     : ${SINGLE_NODE}
   └──────────────────────────────────────────────────────┘
   All IPv4 addresses on this VM: $(hostname -I)
   (Wrong VM IP? Press Ctrl+C and re-run with VM_IP=<ip>)

EOF
sleep 8

# ====================================================================
#  OS preparation (swap, firewall, kernel modules, sysctl)
# ====================================================================
log "Disabling swap, firewall, and configuring kernel modules..."
sudo swapoff -a
sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab
if command -v ufw >/dev/null 2>&1; then sudo ufw disable || true; fi

cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf >/dev/null
overlay
br_netfilter
EOF
sudo modprobe overlay
sudo modprobe br_netfilter

cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf >/dev/null
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sudo sysctl --system >/dev/null
ok "swap off, modules loaded, sysctl applied"

# ====================================================================
#  containerd 2.x + runc (official release binaries)
#  Recent Kubernetes releases require containerd 2.x; the Ubuntu apt
#  package is still 1.7.x, so we install the upstream release instead.
# ====================================================================
log "Installing containerd ${CONTAINERD_VERSION} and runc ${RUNC_VERSION}..."

if dpkg -s containerd >/dev/null 2>&1; then
  echo "   Removing distro containerd package (1.x)..."
  sudo systemctl stop containerd 2>/dev/null || true
  sudo apt-get remove -y -qq containerd >/dev/null
fi

TMP=$(mktemp -d)
curl -fsSLo "$TMP/containerd.tgz" \
  "https://github.com/containerd/containerd/releases/download/${CONTAINERD_VERSION}/containerd-${CONTAINERD_VERSION#v}-linux-${ARCH}.tar.gz"
sudo tar Cxzf /usr/local "$TMP/containerd.tgz"

sudo mkdir -p /usr/local/lib/systemd/system
sudo curl -fsSLo /usr/local/lib/systemd/system/containerd.service \
  "https://raw.githubusercontent.com/containerd/containerd/${CONTAINERD_VERSION}/containerd.service"

sudo curl -fsSLo /usr/local/sbin/runc \
  "https://github.com/opencontainers/runc/releases/download/${RUNC_VERSION}/runc.${ARCH}"
sudo chmod 755 /usr/local/sbin/runc
rm -rf "$TMP"

# Default config + systemd cgroup driver
sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
if grep -q 'SystemdCgroup' /etc/containerd/config.toml; then
  sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
else
  sudo sed -i "/runtimes.runc.options\]/a\            SystemdCgroup = true" /etc/containerd/config.toml
fi
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml || die "Failed to set SystemdCgroup = true in containerd config."

sudo systemctl daemon-reload
sudo systemctl enable --now containerd
sudo systemctl restart containerd

# crictl (installed with kubeadm) should talk to containerd
cat <<EOF | sudo tee /etc/crictl.yaml >/dev/null
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
EOF
ok "containerd $(containerd --version | awk '{print $3}') running with SystemdCgroup"

# ====================================================================
#  kubeadm, kubelet, kubectl
# ====================================================================
log "Installing kubeadm, kubelet and kubectl (${K8S_VERSION})..."

sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
  | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list >/dev/null

sudo apt-get update -qq
sudo apt-get install -y -qq kubelet kubeadm kubectl >/dev/null
sudo apt-mark hold kubelet kubeadm kubectl >/dev/null

# Pin kubelet to the chosen IP (important on VMs with more than one NIC)
echo "KUBELET_EXTRA_ARGS=--node-ip=${VM_IP}" | sudo tee /etc/default/kubelet >/dev/null
sudo systemctl enable --now kubelet
ok "$(kubeadm version -o short) installed"

# ====================================================================
#  Initialise the control plane
# ====================================================================
log "Pulling control-plane images (this can take a few minutes)..."
sudo kubeadm config images pull

log "Initialising the Kubernetes control plane..."
sudo kubeadm init \
  --pod-network-cidr="${POD_CIDR}" \
  --apiserver-advertise-address="${VM_IP}" \
  --node-name="${NODE_NAME}" | tee "$HOME/kubeadm-init.log"

log "Configuring kubectl for $(whoami)..."
mkdir -p "$HOME/.kube"
sudo cp -f /etc/kubernetes/admin.conf "$HOME/.kube/config"
sudo chown "$(id -u):$(id -g)" "$HOME/.kube/config"

wait_until 300 "API server to be ready" kubectl get --raw=/readyz

# ====================================================================
#  Calico CNI (via Tigera operator)
# ====================================================================
log "Installing Calico ${CALICO_VERSION}..."
CALICO_BASE="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests"

# Newer Calico releases ship the operator CRDs as a separate manifest
if curl -fsSI "${CALICO_BASE}/operator-crds.yaml" >/dev/null 2>&1; then
  kubectl apply --server-side -f "${CALICO_BASE}/operator-crds.yaml" >/dev/null
fi
kubectl apply --server-side -f "${CALICO_BASE}/tigera-operator.yaml" >/dev/null

wait_until 180 "Calico Installation CRD" kubectl get crd installations.operator.tigera.io
kubectl wait --for=condition=Established crd/installations.operator.tigera.io --timeout=120s >/dev/null
kubectl rollout status deployment/tigera-operator -n tigera-operator --timeout=300s

cat <<EOF | kubectl apply -f -
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    ipPools:
      - name: default-ipv4-ippool
        cidr: ${POD_CIDR}
        blockSize: 26
        encapsulation: VXLANCrossSubnet
        natOutgoing: Enabled
        nodeSelector: all()
    nodeAddressAutodetectionV4:
      kubernetes: NodeInternalIP
---
apiVersion: operator.tigera.io/v1
kind: APIServer
metadata:
  name: default
spec: {}
EOF

# ====================================================================
#  Single-node: allow workloads on the control plane
# ====================================================================
if [[ "$SINGLE_NODE" == "true" ]]; then
  log "Untainting the control-plane node so it can run workloads..."
  kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true
fi

log "Waiting for the node and Calico to become ready..."
wait_until 600 "node ${NODE_NAME} Ready" kubectl wait --for=condition=Ready "node/${NODE_NAME}" --timeout=5s
wait_until 600 "Calico status object"    kubectl get tigerastatus calico
wait_until 600 "Calico Available"        kubectl wait --for=condition=Available tigerastatus/calico --timeout=5s
wait_until 300 "CoreDNS running"         kubectl rollout status deployment/coredns -n kube-system --timeout=5s

# ====================================================================
#  Quality-of-life for students
# ====================================================================
kubectl completion bash | sudo tee /etc/bash_completion.d/kubectl >/dev/null
grep -q "alias k=kubectl" "$HOME/.bashrc" 2>/dev/null || cat >> "$HOME/.bashrc" <<'EOF'
alias k=kubectl
complete -o default -F __start_kubectl k
EOF

# ====================================================================
#  Summary
# ====================================================================
log "Kubernetes installation complete!"
kubectl get nodes -o wide
echo
kubectl get pods -A
echo
echo "Versions  : Kubernetes $(kubectl version -o json | python3 -c 'import sys,json;print(json.load(sys.stdin)["serverVersion"]["gitVersion"])'), containerd ${CONTAINERD_VERSION}, Calico ${CALICO_VERSION}"
echo "Pod CIDR  : ${POD_CIDR}"
echo "Init log  : $HOME/kubeadm-init.log"
echo
echo "To add a worker node later, run this on the worker (after the same OS/containerd/kubeadm steps):"
echo "  sudo $(sudo kubeadm token create --print-join-command)"
echo
echo "Next step for the ShopKart lab:  ./00-install-addons.sh   (then open a new shell to use the 'k' alias)"
