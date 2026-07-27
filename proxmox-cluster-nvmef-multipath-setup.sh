#!/bin/bash
# ==========================================
# Proxmox 3-Node Cluster NVMe-oF Setup
# Configures Dual-Path Multipath & Shared LVM
# ==========================================

# Color output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo_error() { echo -e "${RED}Error: $1${NC}" >&2; }
echo_success() { echo -e "${GREEN}✅ $1${NC}"; }
echo_info() { echo -e "${YELLOW}ℹ️  $1${NC}"; }

# Root check
if [[ $EUID -ne 0 ]]; then
   echo_error "This script must be run as root"
   exit 1
fi

# Ensure NVMe multipath is enabled
echo_info "Ensuring NVMe native multipath is enabled..."
if [[ ! -f /etc/modprobe.d/nvme_core.conf ]] || ! grep -q "multipath=Y" /etc/modprobe.d/nvme_core.conf; then
    echo "options nvme_core multipath=Y" > /etc/modprobe.d/nvme_core.conf
    update-initramfs -u -k all &>/dev/null
    echo_success "Multipath enabled in kernel configuration."
fi
echo "Y" > /sys/module/nvme_core/parameters/multipath 2>/dev/null || true

# Get TrueNAS IPs
while true; do
    read -rp "Enter TrueNAS IP for Path 1: " TRUENAS_IP1
    if [[ $TRUENAS_IP1 =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then break; fi
    echo_error "Invalid IP format."
done

while true; do
    read -rp "Enter TrueNAS IP for Path 2: " TRUENAS_IP2
    if [[ $TRUENAS_IP2 =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then break; fi
    echo_error "Invalid IP format."
done

apt install -y nvme-cli lvm2

# Discover targets
echo_info "Discovering NVMe-oF targets on Path 1 ($TRUENAS_IP1)..."
DISCOVERY=$(nvme discover -t tcp -a "$TRUENAS_IP1" -s 4420 2>&1)
if [[ $? -ne 0 ]]; then
    echo_error "Failed to discover targets."
    exit 1
fi

SUBSYSTEMS=$(echo "$DISCOVERY" | awk '/subtype: *nvme/ {subnqn=""} /subnqn:/ {subnqn=$2} /traddr:/ {traddr=$2; if(subnqn !~ /discovery/ && subnqn!="" && traddr!="") print subnqn}')
SUBSYSTEMS=$(echo "$SUBSYSTEMS" | sort -u)

if [[ -z "$SUBSYSTEMS" ]]; then
    echo_error "No NVMe-oF subsystems found."
    exit 1
fi

# Select target
echo ""
echo "Available NVMe-oF targets:"
i=1
declare -A SUBS
while read -r nqn; do
    SUBS[$i]="$nqn"
    echo "[$i] $nqn"
    ((i++))
done <<< "$SUBSYSTEMS"

echo ""
while true; do
    read -rp "Select target (enter number): " TARGET_INDEX
    if [[ "$TARGET_INDEX" =~ ^[0-9]+$ ]] && [[ -n "${SUBS[$TARGET_INDEX]:-}" ]]; then break; fi
    echo_error "Invalid selection."
done

NQN="${SUBS[$TARGET_INDEX]}"
echo_info "Selected NQN: $NQN"

# Name the Storage
read -rp "Enter a name for this storage (e.g., truenas-nvme): " STORAGE_NAME

# Snapshot existing devices
DEVICES_BEFORE=$(lsblk -ndo NAME | grep -E '^nvme[0-9]+n[0-9]+$' || true)

# Connect to paths
echo_info "Connecting to Path 1 and Path 2..."
nvme connect -t tcp -a "$TRUENAS_IP1" -s 4420 -n "$NQN" 2>/dev/null
nvme connect -t tcp -a "$TRUENAS_IP2" -s 4420 -n "$NQN" 2>/dev/null
sleep 3

# Find multipath device
DEVICES_AFTER=$(lsblk -ndo NAME | grep -E '^nvme[0-9]+n[0-9]+$' || true)
DEVICE=$(comm -13 <(echo "$DEVICES_BEFORE" | sort) <(echo "$DEVICES_AFTER" | sort) | head -n1)

if [[ -z "$DEVICE" ]]; then
    DEVICE=$(lsblk -ndo NAME | grep -E '^nvme[0-9]+n[0-9]+$' | head -n1)
fi

DEVICE="/dev/$DEVICE"
echo_success "Multipath Device detected: $DEVICE"

# Initialize LVM (Only on Node 1)
echo ""
read -rp "Is this the FIRST node being set up? (Type 'yes' to format with LVM, 'no' to skip): " IS_FIRST_NODE

if [[ "$IS_FIRST_NODE" == "yes" ]]; then
    echo_info "Wiping old signatures and initializing LVM Volume Group '$STORAGE_NAME'..."
    wipefs -a "$DEVICE"
    pvcreate "$DEVICE"
    vgcreate "$STORAGE_NAME" "$DEVICE"
    echo_success "LVM Volume Group created."
else
    echo_info "Skipping LVM creation. Proxmox will detect the volume group automatically."
fi

# Create Boot Service
echo_info "Creating boot connection service..."
SERVICE_NAME="nvme-connect-${STORAGE_NAME}"

cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=Connect NVMe-oF Multipath for ${STORAGE_NAME}
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 5
ExecStart=/usr/sbin/nvme connect -t tcp -a ${TRUENAS_IP1} -s 4420 -n ${NQN}
ExecStart=/usr/sbin/nvme connect -t tcp -a ${TRUENAS_IP2} -s 4420 -n ${NQN}
ExecStop=/usr/sbin/nvme disconnect -n ${NQN}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable "${SERVICE_NAME}.service"
systemctl start "${SERVICE_NAME}.service" 2>/dev/null || true

echo ""
echo_success "Node Setup Complete!"
echo "----------------------------------------------------"
if [[ "$IS_FIRST_NODE" == "yes" ]]; then
    echo_info "Now go to the Proxmox Web GUI:"
    echo "1. Datacenter -> Storage -> Add -> LVM"
    echo "2. ID: $STORAGE_NAME"
    echo "3. Volume group: $STORAGE_NAME"
    echo "4. Nodes: All (leave blank)"
    echo "5. Check the 'Shared' box (CRITICAL!)"
fi
echo_info "Run this exact script on your other cluster nodes and select 'no' when asked to format."
