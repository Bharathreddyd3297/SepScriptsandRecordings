# Install Kubernetes with kubeadm on Ubuntu

A step-by-step guide to building a Kubernetes cluster on Ubuntu VMs (for example, Azure VMs) using **kubeadm**, **containerd**, and **Calico**.

> **Last updated:** 10 November 2026

---

## Versions used in this guide

| Component | Version | Notes |
|---|---|---|
| Kubernetes (kubeadm, kubelet, kubectl) | **v1.37** (latest stable minor) | Upgraded from v1.28, which is end-of-life. v1.38 is due mid-December 2026. To use it, change `K8S_VERSION` in Step 7. |
| Container runtime | **containerd** (from Ubuntu's apt repository) | Configured to use the `systemd` cgroup driver. |
| Pod network (CNI) | **Calico v3.32.0** | Replaces Weave Net. Weave Net is no longer maintained: Weaveworks shut down in 2024 and the project is archived. |
| OS | Ubuntu 22.04 / 24.04 LTS | Other Debian-based systems should work with small changes. |

> **Tip:** To check the newest Kubernetes minor version, see https://kubernetes.io/releases/. Then set `K8S_VERSION` in Step 7 to that version, for example `v1.38`.

---

## Prerequisites

- One or more Ubuntu VMs. Each needs at least **2 vCPU**, **2 GB RAM** (4 GB recommended), and **20 GB disk**.
- A unique hostname, MAC address, and `product_uuid` on every node.
- Full network connectivity between all nodes, on a private network or VNet.
- `sudo` access on every node.
- If you use Azure, allow these ports in the NSG between nodes:

| Port(s) | Protocol | Used by | Node |
|---|---|---|---|
| 6443 | TCP | Kubernetes API server | Control plane |
| 2379-2380 | TCP | etcd | Control plane |
| 10250 | TCP | kubelet API | All |
| 10257, 10259 | TCP | controller-manager, scheduler | Control plane |
| 30000-32767 | TCP | NodePort services | All |
| 179 | TCP | Calico BGP | All |
| 4789 | UDP | Calico VXLAN | All |

---

## Part A — Run on ALL nodes (control plane and workers)

### Step 1: Disable swap

By default, the kubelet does not start while swap is on, because Kubernetes needs predictable memory behaviour.

**Turn off swap now (until the next reboot):**
```bash
sudo swapoff -a
```

**Keep swap off after reboots.** This command comments out every swap line in `/etc/fstab`:
```bash
sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab
```

**Verify.** The `Swap:` row should show `0B`:
```bash
free -h
```

---

### Step 2: Disable the UFW firewall (lab setups only)

This turns off Ubuntu's host firewall so it cannot block cluster traffic. In production, leave UFW on and open the ports listed in the Prerequisites table instead.
```bash
sudo ufw disable
```

---

### Step 3: Load the required kernel modules

- `overlay` is the filesystem containerd uses for container image layers.
- `br_netfilter` lets iptables see traffic that crosses the Linux bridge, which Kubernetes networking needs.

**Load the modules at every boot.** This writes the module names to a config file that systemd reads at startup:
```bash
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
```

**Load the modules now, without rebooting:**
```bash
sudo modprobe overlay
sudo modprobe br_netfilter
```

**Verify that both modules are loaded:**
```bash
lsmod | grep -E 'overlay|br_netfilter'
```

---

### Step 4: Set the kernel networking parameters (sysctl)

These settings let bridged pod traffic pass through iptables and turn on IP forwarding, so the node can route packets between pods. The file in `/etc/sysctl.d/` keeps the settings after a reboot.
```bash
cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
```

**Apply the settings now, without rebooting.** This reloads every sysctl configuration file:
```bash
sudo sysctl --system
```

**Verify. All three values should be `1`:**
```bash
sysctl net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward
```

---

### Step 5: Install containerd (the container runtime)

containerd is the runtime that the kubelet uses to pull images and run containers.

**Refresh the package index:**
```bash
sudo apt-get update
```

**Install containerd:**
```bash
sudo apt-get install -y containerd
```

---

### Step 6: Configure containerd to use the systemd cgroup driver

The kubelet and containerd must use the same cgroup driver. kubeadm uses `systemd` by default, so containerd needs it too. If they don't match, pods restart in a loop and the node becomes unstable.

**1. Create the containerd configuration directory:**
```bash
sudo mkdir -p /etc/containerd
```

**2. Generate the default configuration and save it to `config.toml`:**
```bash
containerd config default | sudo tee /etc/containerd/config.toml > /dev/null
```

**3. Switch the runc runtime to the systemd cgroup driver.** This changes `SystemdCgroup = false` to `true`:
```bash
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
```

**Verify. The output should show `SystemdCgroup = true`:**
```bash
grep SystemdCgroup /etc/containerd/config.toml
```

**4. Restart containerd so it loads the new configuration, and start it automatically at boot:**
```bash
sudo systemctl restart containerd
sudo systemctl enable containerd
```

**Verify. The status should be `active (running)`:**
```bash
sudo systemctl status containerd --no-pager
```

---

### Step 7: Add the Kubernetes apt repository

Kubernetes packages come from the community repository at `pkgs.k8s.io`. Each minor version has its own repository, so choose the version first.

**Set the Kubernetes minor version to install.** Change this value to upgrade later:
```bash
K8S_VERSION=v1.37
```

**Install the tools needed to download packages over HTTPS and verify their signatures:**
```bash
sudo apt-get update
sudo apt-get install -y apt-transport-https ca-certificates curl gpg
```

**Create the keyring directory.** It doesn't exist by default on older Ubuntu releases:
```bash
sudo mkdir -p -m 755 /etc/apt/keyrings
```

**Download the repository's public signing key and save it in binary (dearmored) format.** apt uses this key to check that packages are genuine:
```bash
curl -fsSL https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
```

**Add the repository to apt's sources, linked to the signing key above:**
```bash
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" | sudo tee /etc/apt/sources.list.d/kubernetes.list
```

> Note the **double quotes** in the `echo` command. They make the shell expand `${K8S_VERSION}`. With single quotes, the variable would not be expanded.

---

### Step 8: Install kubelet, kubeadm, and kubectl

- **kubeadm** bootstraps the cluster (`init` and `join`).
- **kubelet** is the agent on every node that starts and manages pods.
- **kubectl** is the command-line client for working with the cluster.

**Refresh the package index so apt sees the new Kubernetes repository:**
```bash
sudo apt-get update
```

**Install the three tools:**
```bash
sudo apt-get install -y kubelet kubeadm kubectl
```

**Pin the versions so a routine `apt upgrade` doesn't upgrade Kubernetes by accident.** Cluster upgrades must follow the kubeadm upgrade process.
```bash
sudo apt-mark hold kubelet kubeadm kubectl
```

**Start the kubelet now and at boot.** It restarts every few seconds until `kubeadm init` or `kubeadm join` runs. This is expected.
```bash
sudo systemctl enable --now kubelet
```

**Verify the installed versions:**
```bash
kubeadm version
kubectl version --client
```

---

## Part B — Run on the CONTROL PLANE (master) node only

### Step 9: Initialize the Kubernetes control plane

This step sets up the control plane: the API server, etcd, the scheduler, and the controller-manager.

> ⚠️ **Check the network first.**
> The pod network CIDR **must not overlap** with the VM/VNet subnet.
> The old notes used `--pod-network-cidr=10.1.0.0/16` with a VM IP of `10.1.0.4`. Those ranges **overlap** and break pod networking.
> This guide uses `192.168.0.0/16`, which is Calico's default. If your VNet already uses 192.168.x.x, choose another range, such as `172.20.0.0/16`, and also use it in Step 12.

**Find the VM's private IP address.** This is the address the API server will advertise to the other nodes:
```bash
hostname -I | awk '{print $1}'
```

**Initialize the cluster.** Replace `10.1.0.4` with your VM's private IP:
```bash
sudo kubeadm init \
  --pod-network-cidr=192.168.0.0/16 \
  --apiserver-advertise-address=10.1.0.4
```

| Flag | What it does |
|---|---|
| `--pod-network-cidr` | The IP range that pods get addresses from. The CNI plugin (Calico) uses this range. |
| `--apiserver-advertise-address` | The private IP that the API server listens on and advertises to the other nodes. |

> 📋 **Save the `kubeadm join ...` command printed at the end of the output.** Worker nodes need it in Step 16.

---

### Step 10: Configure kubectl for the current user

`kubeadm init` writes an admin kubeconfig file to `/etc/kubernetes/admin.conf`. Copying it to your home directory lets you run `kubectl` without `sudo`.

**Create the `.kube` directory in your home folder:**
```bash
mkdir -p $HOME/.kube
```

**Copy the admin kubeconfig file to the location kubectl reads by default:**
```bash
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
```

**Make your user the owner of the file, so kubectl can read it without root:**
```bash
sudo chown $(id -u):$(id -g) $HOME/.kube/config
```

---

### Step 11: Verify the cluster status

**List the nodes.** The control-plane node shows **`NotReady`** until a pod network is installed in Step 12. This is expected.
```bash
kubectl get nodes
```

---

### Step 12: Install the Calico pod network (CNI)

Pods can't talk to each other, and nodes stay `NotReady`, until a CNI plugin is installed. Calico replaces Weave Net from the old notes.

**Set the Calico version:**
```bash
CALICO_VERSION=v3.32.0
```

**Install the Calico CRDs, then the Tigera operator, which installs and manages Calico.** Since Calico v3.30, the Custom Resource Definitions (CRDs) are in a separate `operator-crds.yaml` file that must be created first. Without it, the operator has nothing to manage and the next step fails. Use `create`, not `apply`, because the CRDs are too large for client-side apply.
```bash
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/operator-crds.yaml
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/tigera-operator.yaml
kubectl wait --for=condition=Established crd/installations.operator.tigera.io --timeout=120s
```

**Install the Calico custom resources.** These tell the operator how to configure Calico. The default pod CIDR is `192.168.0.0/16`, which matches Step 9.
```bash
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/custom-resources.yaml
```

> **If you used a different pod CIDR in Step 9,** download the file, edit the `cidr:` value, and then apply it:
> ```bash
> curl -O https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/custom-resources.yaml
> sed -i 's#192.168.0.0/16#172.20.0.0/16#' custom-resources.yaml
> kubectl create -f custom-resources.yaml
> ```

**Watch the Calico pods start.** Wait until all of them show `Running`, then press `Ctrl+C`:
```bash
watch kubectl get pods -n calico-system
```

<details>
<summary>Alternative: Flannel (simpler, with no network policy support)</summary>

Flannel's manifest expects `--pod-network-cidr=10.244.0.0/16` in Step 9.
```bash
kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
```
</details>

---

### Step 13: Wait for the node to become Ready

**Check the node again.** After the CNI pods are running, the status changes to **`Ready`**:
```bash
kubectl get nodes -o wide
```

---

### Step 14 (optional): Let workloads run on the control plane

By default, kubeadm adds a *taint* to the control-plane node so that ordinary pods aren't scheduled on it. On a **single-node cluster**, remove the taint so pods can run there. The trailing `-` removes the taint.
```bash
kubectl taint nodes --all node-role.kubernetes.io/control-plane-
```

> Skip this step if you add worker nodes in Part C.

---

## Part C — Join WORKER nodes (optional)

Complete **Part A (Steps 1–8)** on each worker node first.

### Step 15: Get the join command (on the control plane)

Join tokens expire after 24 hours. This command creates a new token and prints the full `kubeadm join` command:
```bash
kubeadm token create --print-join-command
```

### Step 16: Join the worker to the cluster (on each worker)

**Paste the command from Step 15 and run it with `sudo`.** It registers the worker with the control plane:
```bash
sudo kubeadm join 10.1.0.4:6443 --token <token> \
  --discovery-token-ca-cert-hash sha256:<hash>
```

### Step 17: Verify the workers (on the control plane)

**List all nodes.** Each worker should reach `Ready` within a minute or two:
```bash
kubectl get nodes
```

**Optional: label the workers so their role shows in `kubectl get nodes`:**
```bash
kubectl label node <worker-node-name> node-role.kubernetes.io/worker=worker
```

---

## Part D — Deploy a test application (NGINX)

### Step 18: Create an NGINX deployment

This creates a Deployment that runs one NGINX pod, using the official `nginx` image from Docker Hub:
```bash
kubectl create deployment nginx-deployment --image=nginx
```

### Step 19: Expose NGINX with a NodePort service

This creates a Service that opens a port (30000–32767) on **every node** and forwards traffic to port 80 in the NGINX pods:
```bash
kubectl expose deployment nginx-deployment --type=NodePort --port=80
```

### Step 20: Check the deployment and find the NodePort

**Show the service.** The value after `80:` in the `PORT(S)` column is the NodePort:
```bash
kubectl get service nginx-deployment
```

Example output:
```text
NAME               TYPE       CLUSTER-IP     EXTERNAL-IP   PORT(S)        AGE
nginx-deployment   NodePort   10.110.69.11   <none>        80:31014/TCP   2m8s
```
In this example, NGINX is reachable at `http://<node-ip>:31014`.

**Test it from the VM itself:**
```bash
curl http://localhost:31014
```

> To reach it from your browser on Azure, use the VM's **public IP**. Also allow the NodePort in the VM's NSG.

---

## Useful verification commands

| Command | What it shows |
|---|---|
| `kubectl get nodes -o wide` | All nodes, with status, roles, version, and IP addresses |
| `kubectl get pods` | Pods in the `default` namespace |
| `kubectl get pods --all-namespaces` (or `-A`) | Pods in every namespace, including system pods |
| `kubectl get namespaces` | All namespaces in the cluster |
| `kubectl get deployments` | Deployments in the current namespace, with ready and available replica counts |
| `kubectl get services` | Services, with their type, cluster IP, and ports |
| `kubectl describe pod <pod-name>` | Detailed pod information and events (useful when debugging) |
| `kubectl logs <pod-name>` | Container logs for a pod |
| `kubectl cluster-info` | Addresses of the control plane and core services |

---

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Node stays `NotReady` | The CNI is not installed or not running yet. Check with `kubectl get pods -n calico-system`. |
| `kubeadm init` fails with a swap error | Swap is still on. Run `sudo swapoff -a` and check `/etc/fstab`. |
| Pods restart repeatedly (`CrashLoopBackOff` on system pods) | A cgroup driver mismatch. Make sure `SystemdCgroup = true` is set in `/etc/containerd/config.toml`, then restart containerd. |
| Pods can't reach each other | The pod CIDR overlaps the VNet subnet, or the NSG blocks Calico ports 179 and 4789. |
| Join token is invalid or expired | Run `kubeadm token create --print-join-command` on the control plane. |
| Start over on a node | Run `sudo kubeadm reset -f`, then `sudo rm -rf /etc/cni/net.d $HOME/.kube/config`. |

---

## Changes from the previous version of these notes

- Upgraded Kubernetes from **v1.28** (end-of-life) to **v1.37**. The version is now a variable (`K8S_VERSION`).
- Replaced **Weave Net v2.8.1**, which is archived and unmaintained, with **Calico v3.32.0**.
- Fixed the **overlapping pod CIDR**: changed `10.1.0.0/16`, which clashed with the VM IP `10.1.0.4`, to `192.168.0.0/16`.
- Added `mkdir -p /etc/apt/keyrings`, `gpg` to the package list, and `systemctl enable --now kubelet`.
- Added verification commands after each step, the steps for joining worker nodes, and a troubleshooting table.
