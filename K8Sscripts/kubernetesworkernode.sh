#!/bin/bash
# ============================================================================
#  kubernetesworkernode.sh  —  Kubernetes WORKER node setup + join
# ============================================================================
#
#  What this script does (on Ubuntu 22.04 / 24.04):
#    1. Disables swap and the UFW firewall
#    2. Loads kernel modules + sysctl settings needed by Kubernetes
#    3. Installs and configures containerd (systemd cgroup driver)
#    4. Installs kubeadm, kubelet, kubectl  (Kubernetes v1.37 — same as master)
#    5. Joins this VM to the master using the "kubeadm join" command
#
#  Before running:
#    - The master must already be set up with kubernetsinstallscript.sh
#    - Get the join command from the master:
#          cat ~/k8s-join-command.txt
#      or  kubeadm token create --print-join-command
#    - The worker must be able to reach <master-ip>:6443 (check Azure NSG)
#
#  Usage (run as a normal user that has sudo rights):
#      chmod +x kubernetesworkernode.sh
#      ./kubernetesworkernode.sh                       # prompts for join command
#      ./kubernetesworkernode.sh "kubeadm join 10.1.0.4:6443 --token ... --discovery-token-ca-cert-hash sha256:..."
#
#  Command reference is at the END of this file.
# ============================================================================

# Re-run under bash if started with "sh script.sh" (dash has no pipefail)
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi

set -euo pipefail

# ----------------------------------------------------------------------------
#  Settings — K8S_VERSION must match the master
# ----------------------------------------------------------------------------
K8S_VERSION="v1.37"

export DEBIAN_FRONTEND=noninteractive

log() { echo -e "\n\033[1;32m==> $*\033[0m"; }
warn() { echo -e "\033[1;33mWARNING: $*\033[0m"; }

# ----------------------------------------------------------------------------
#  Get the join command first, so the rest can run unattended
# ----------------------------------------------------------------------------
JOIN_CMD="${*:-}"
if [[ -z "${JOIN_CMD}" ]]; then
  echo "Paste the join command from the master"
  echo "(run 'kubeadm token create --print-join-command' on the master to get it):"
  read -r -p "kubeadm join command: " JOIN_CMD
fi

JOIN_CMD="$(echo "${JOIN_CMD}" | sed -e 's/^[[:space:]]*sudo[[:space:]]\+//' -e 's/\\//g' | tr -s ' ')"
if [[ "${JOIN_CMD}" != kubeadm\ join* ]]; then
  echo "ERROR: The command must start with 'kubeadm join'. Got: ${JOIN_CMD}"
  exit 1
fi

MASTER_ENDPOINT="$(echo "${JOIN_CMD}" | awk '{print $3}')"   # e.g. 10.1.0.4:6443

log "Worker node setup  |  Kubernetes ${K8S_VERSION}"
echo "    Hostname    : $(hostname)"
echo "    Private IP  : $(hostname -I | awk '{print $1}')"
echo "    Master      : ${MASTER_ENDPOINT}"

# ============================================================================
#  STEP 1: Disable swap and firewall
# ============================================================================
log "STEP 1: Disabling swap and UFW firewall"
sudo swapoff -a
sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab
sudo ufw disable || true

# ============================================================================
#  STEP 2: Kernel modules and sysctl networking settings
# ============================================================================
log "STEP 2: Loading kernel modules and sysctl settings"
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF

sudo modprobe overlay
sudo modprobe br_netfilter

cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF

sudo sysctl --system > /dev/null

# ============================================================================
#  STEP 3: Install and configure containerd
# ============================================================================
log "STEP 3: Installing containerd"
sudo apt-get update -y
sudo apt-get install -y containerd

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml > /dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml

if ! grep -q 'SystemdCgroup = true' /etc/containerd/config.toml; then
  warn "Could not set SystemdCgroup = true in /etc/containerd/config.toml — please check it manually."
fi

sudo systemctl restart containerd
sudo systemctl enable containerd

# ============================================================================
#  STEP 4: Install kubeadm, kubelet, kubectl
# ============================================================================
log "STEP 4: Installing kubeadm, kubelet, kubectl (${K8S_VERSION})"
sudo apt-get install -y apt-transport-https ca-certificates curl gpg

sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
  | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list

sudo apt-get update -y
sudo apt-mark unhold kubelet kubeadm kubectl 2>/dev/null || true
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl
sudo systemctl enable --now kubelet

kubeadm version -o short

# ============================================================================
#  STEP 5: Join the cluster
# ============================================================================
if [[ -f /etc/kubernetes/kubelet.conf ]]; then
  warn "This node has already joined a cluster (/etc/kubernetes/kubelet.conf exists) — skipping join."
  warn "To re-join: sudo kubeadm reset -f && sudo rm -rf /etc/cni/net.d, then run this script again."
  exit 0
fi

log "STEP 5: Checking that the master API server (${MASTER_ENDPOINT}) is reachable"
if ! curl -sk --max-time 10 "https://${MASTER_ENDPOINT}/readyz" > /dev/null; then
  echo "ERROR: Cannot reach https://${MASTER_ENDPOINT}"
  echo "       Check the master is running and the Azure NSG allows TCP 6443 from this VM."
  exit 1
fi

log "Joining the cluster"
# shellcheck disable=SC2086
sudo ${JOIN_CMD}

echo
echo "======================================================================"
echo " Worker '$(hostname)' has joined the cluster."
echo
echo " On the MASTER, verify with:"
echo "   kubectl get nodes -o wide"
echo " (The node turns Ready after Calico starts on it — about 1-2 minutes.)"
echo
echo " Optional — show 'worker' in the ROLES column:"
echo "   kubectl label node $(hostname) node-role.kubernetes.io/worker=worker"
echo "======================================================================"

# ############################################################################
#
#                       COMMAND REFERENCE (WORKER NODE)
#
# ############################################################################
#
# ---------------------------------------------------------------------------
#  Order of work
# ---------------------------------------------------------------------------
#  1. MASTER:  ./kubernetsinstallscript.sh
#  2. MASTER:  cat ~/k8s-join-command.txt          (copy the join command)
#  3. WORKER:  ./kubernetesworkernode.sh           (paste the join command)
#  4. MASTER:  kubectl get nodes -o wide           (worker shows Ready)
#
# ---------------------------------------------------------------------------
#  Join command (run on the MASTER)
# ---------------------------------------------------------------------------
#  kubeadm token create --print-join-command       # new join command (24h token)
#  kubeadm token list                              # existing tokens
#
#  The join command looks like:
#  sudo kubeadm join <master-ip>:6443 --token <token> \
#       --discovery-token-ca-cert-hash sha256:<hash>
#
# ---------------------------------------------------------------------------
#  Verify (run on the MASTER — kubectl is not configured on workers)
# ---------------------------------------------------------------------------
#  kubectl get nodes -o wide                       # worker listed, STATUS Ready
#  kubectl describe node <worker-name>             # details, conditions
#  kubectl get pods -n calico-system -o wide       # calico-node pod on each node
#  kubectl label node <worker-name> node-role.kubernetes.io/worker=worker
#
# ---------------------------------------------------------------------------
#  Test pods land on the worker (run on the MASTER)
# ---------------------------------------------------------------------------
#  kubectl create deployment nginx-deployment --image=nginx --replicas=2
#  kubectl expose deployment nginx-deployment --type=NodePort --port=80
#  kubectl get pods -o wide                        # NODE column shows the worker
#  kubectl get service nginx-deployment            # PORT(S) e.g. 80:31014/TCP
#  curl http://<worker-ip>:<nodeport>              # NGINX welcome page
#
# ---------------------------------------------------------------------------
#  Check from the WORKER itself
# ---------------------------------------------------------------------------
#  sudo systemctl status kubelet                   # should be active (running)
#  sudo journalctl -u kubelet -f                   # kubelet logs (live)
#  sudo systemctl status containerd                # containerd status
#  sudo crictl ps                                  # running containers on this node
#  grep SystemdCgroup /etc/containerd/config.toml  # must be "true"
#  nc -zv <master-ip> 6443                         # can we reach the API server?
#  free -h                                         # Swap must show 0B
#
# ---------------------------------------------------------------------------
#  Optional — use kubectl on the worker
# ---------------------------------------------------------------------------
#  On master:  cat ~/.kube/config                  # copy the content
#  On worker:  mkdir -p ~/.kube && nano ~/.kube/config   # paste it, save
#
# ---------------------------------------------------------------------------
#  Troubleshooting the join
# ---------------------------------------------------------------------------
#  "token not found / expired"     -> create a new one on master (token create)
#  "connection refused/timeout"    -> NSG must allow TCP 6443 worker -> master
#  "[ERROR Swap]"                  -> sudo swapoff -a
#  "[ERROR FileAvailable...]"      -> node already joined: sudo kubeadm reset -f
#  Worker stays NotReady           -> NSG must allow 179/TCP + 4789/UDP between nodes;
#                                     check: kubectl get pods -n calico-system -o wide
#  Version mismatch                -> K8S_VERSION here must equal the master's
#
# ---------------------------------------------------------------------------
#  Remove this worker and re-join
# ---------------------------------------------------------------------------
#  MASTER: kubectl drain <worker> --ignore-daemonsets --delete-emptydir-data
#  MASTER: kubectl delete node <worker>
#  WORKER: sudo kubeadm reset -f
#  WORKER: sudo rm -rf /etc/cni/net.d
#  WORKER: ./kubernetesworkernode.sh               # join again with a fresh command
#
# ############################################################################
