# Creates 3 Ubuntu VMs for a kubeadm Kubernetes lab, all in one resource group and one VNet.
# PowerShell version of create-azure-vms.sh.
#
#   Resource group : K8SRG
#   VNet / Subnet  : K8SvNET 10.0.0.0/16  /  K8SSubnet 10.0.1.0/24
#   VMs            : K8SVM1 (10.0.1.4, control plane), K8SVM2 (10.0.1.5), K8SVM3 (10.0.1.6)
#   Size           : Standard_D2s_v7 (2 vCPU, 8 GB RAM, Intel x64), Ubuntu 22.04 LTS (Gen2)
#
#   Why not Standard_D2s_v3? It is not offered to this subscription in canadacentral, so
#   "az vm create" is rejected before anything is created. D2s_v7 is the same shape (2 vCPU / 8 GB).
#   v7 sizes support NVMe disks only, so the script sets --disk-controller-type NVMe.
#
# Run (Windows PowerShell 5.1 or PowerShell 7, Azure CLI installed):
#   az login
#   .\create-azure-vms.ps1                                    # canadacentral, Standard_D2s_v7
#   .\create-azure-vms.ps1 -Location eastus -VMSize Standard_D2s_v5   # other region / size
# Check which 2 vCPU / 8 GB sizes your subscription can use in a region:
#   az vm list-skus -l canadacentral --resource-type virtualMachines --query "[?starts_with(name,'Standard_D2')].name" -o tsv
# Safe to re-run: existing network resources are reused.
# If scripts are blocked:  Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

param(
    [string]$Location = "canadacentral",
    [string]$VMSize   = "Standard_D2s_v7"
)

$ErrorActionPreference = "Stop"

# ---------- Settings ----------
$RG           = "K8SSEPRG"
$VNet         = "K8SvNET"
$VNetPrefix   = "10.0.0.0/16"
$Subnet       = "K8SSubnet"
$SubnetPrefix = "10.0.1.0/24"
$NSG          = "K8SNSG"
# Ubuntu 22.04 Gen2 image - supports both SCSI and NVMe disk controllers
$Image        = "Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest"
$AdminUser    = "devopsuser"
$VMs = @(
    @{ Name = "K8SMasterNode"; IP = "10.0.1.4" },
    @{ Name = "K8SWorkerNode1"; IP = "10.0.1.5" },
    @{ Name = "K8SWorkerNode2"; IP = "10.0.1.6" }
)

# Stop the script if an az command fails ($ErrorActionPreference does not catch native exe errors)
function Test-Az($step) {
    if ($LASTEXITCODE -ne 0) { throw "Step failed: $step" }
}

# Write-Host "==> 0. Checking that $VMSize is available in $Location" -ForegroundColor Cyan
# $sku = az vm list-skus -l $Location --size $VMSize --resource-type virtualMachines -o json | ConvertFrom-Json
# if (-not $sku -or @($sku).Count -eq 0) {
#     throw "$VMSize is not offered to this subscription in $Location. Pick another size with -VMSize (see the list-skus command at the top)."
# }
# if (@($sku)[0].restrictions) {
#     throw "$VMSize is restricted in $Location ($(@($sku)[0].restrictions[0].reasonCode)). Pick another size or region."
# }
# NVMe-only sizes (v6/v7) need the NVMe disk controller; others use the default (SCSI)
$controllers = (@($sku)[0].capabilities | Where-Object { $_.name -eq 'DiskControllerTypes' }).value
$DiskArgs = @()
if ($controllers -eq 'NVMe') { $DiskArgs = @('--disk-controller-type', 'NVMe') }
Write-Host "    OK (disk controller: $(if ($controllers) { $controllers } else { 'SCSI' }))"

Write-Host "==> 1. Resource group $RG ($Location)" -ForegroundColor Cyan
az group create --name $RG --location $Location -o table
Test-Az "resource group"

Write-Host "==> 2. VNet $VNet ($VNetPrefix) with subnet $Subnet ($SubnetPrefix)" -ForegroundColor Cyan
az network vnet create --resource-group $RG --name $VNet --address-prefix $VNetPrefix `
    --subnet-name $Subnet --subnet-prefix $SubnetPrefix -o table
Test-Az "vnet"

Write-Host "==> 3. NSG $NSG (SSH, API server, NodePorts) attached to the subnet" -ForegroundColor Cyan
az network nsg create --resource-group $RG --name $NSG -o none
Test-Az "nsg"
# Traffic between the VMs inside the VNet is already allowed by Azure's default rule (AllowVnetInBound).
az network nsg rule create -g $RG --nsg-name $NSG -n Allow-SSH --priority 100 `
    --access Allow --protocol Tcp --direction Inbound --destination-port-ranges 22 -o none
Test-Az "nsg rule SSH"
az network nsg rule create -g $RG --nsg-name $NSG -n Allow-K8S-API --priority 110 `
    --access Allow --protocol Tcp --direction Inbound --destination-port-ranges 6443 -o none
Test-Az "nsg rule 6443"
az network nsg rule create -g $RG --nsg-name $NSG -n Allow-NodePorts --priority 120 `
    --access Allow --protocol Tcp --direction Inbound --destination-port-ranges 30000-32767 -o none
Test-Az "nsg rule NodePorts"
az network vnet subnet update -g $RG --vnet-name $VNet -n $Subnet --network-security-group $NSG -o none
Test-Az "attach nsg to subnet"

Write-Host "==> 4. Public IPs and NICs (fixed private IPs)" -ForegroundColor Cyan
foreach ($vm in $VMs) {
    $name = $vm.Name
    az network public-ip create -g $RG -n "$name-pip" --sku Standard -o none
    Test-Az "public ip $name"
    az network nic create -g $RG -n "$name-nic" --vnet-name $VNet --subnet $Subnet `
        --private-ip-address $vm.IP --public-ip-address "$name-pip" -o none
    Test-Az "nic $name"
    Write-Host "    $name-nic  private IP $($vm.IP)"
}

Write-Host "==> 5. Creating VMs (in parallel)" -ForegroundColor Cyan
foreach ($vm in $VMs) {
    $name = $vm.Name
    az vm create --resource-group $RG --name $name --image $Image --size $VMSize `
        --admin-username $AdminUser --generate-ssh-keys `
        --nics "$name-nic" --os-disk-size-gb 30 @DiskArgs --no-wait
    Test-Az "vm $name"
}
foreach ($vm in $VMs) {
    az vm wait --resource-group $RG --name $vm.Name --created
    Test-Az "wait $($vm.Name)"
    Write-Host "    $($vm.Name) created"
}

Write-Host ""
Write-Host "==> Done. VM IP addresses:" -ForegroundColor Green
az vm list-ip-addresses --resource-group $RG `
    --query '[].{VM:virtualMachine.name, PrivateIP:virtualMachine.network.privateIpAddresses[0], PublicIP:virtualMachine.network.publicIpAddresses[0].ipAddress}' `
    -o table

Write-Host ""
Write-Host "Connect:   ssh $AdminUser@<PublicIP>      (key: $env:USERPROFILE\.ssh\id_rsa)"
Write-Host "Next:      follow InstallK8S.md - K8SMasterNode = control plane (10.0.1.4), K8SWorkerNode1/2 = workers"
Write-Host "Stop VMs when not in use:  az vm deallocate -g $RG -n K8SMasterNode   (repeat for 2 and 3)"
Write-Host "Delete everything:         .\delete-azure-vms.ps1"
