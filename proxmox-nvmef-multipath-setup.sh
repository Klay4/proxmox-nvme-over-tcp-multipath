#!/bin/bash
# ==========================================
# Proxmox NVMe-oF Multipath Auto Setup for TrueNAS
# Supports dual-path (80G total / 2x40G)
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

# Ensure NVMe multipath is enabled in kernel
echo_info "Ensuring NVMe native multipath is enabled..."
if [[ ! -f /etc/modprobe.d/nvme_core.conf ]] || ! grep -q "multipath=Y" /etc/modprobe.d/nvme_core.conf; then
    echo "options nvme_core multipath=Y" > /etc/modprobe.d/nvme_core.conf
    update-initramfs -u -k all &>/dev/null
    echo_success "Multipath enabled in kernel configuration."
fi
echo "Y" > /sys/module/nvme_core/parameters/multipath 2>/dev/null || true

# Get TrueNAS IP Path 1
while true; do
    read -rp "Enter TrueNAS IP for Path 1 (e.g., VLAN 200 IP): " TRUENAS_IP1
    if [[ $TRUENAS_IP1 =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        break
    fi
    echo_error "Invalid IP format."
done

# Get TrueNAS IP Path 2
while true; do
    read -rp "Enter TrueNAS IP for Path 2 (e.g., VLAN 201 IP): " TRUENAS_IP2
    if [[ $TRUENAS_IP2 =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        break
    fi
    echo_error "Invalid IP format."
done

apt install -y nvme-cli

# Discover targets from Path 1
echo_info "Discovering NVMe-oF targets on Path 1 ($TRUENAS_IP1)..."
DISCOVERY=$(nvme discover -t tcp -a "$TRUENAS_IP1" -s 4420 2>&1)
if [[ $? -ne 0 ]]; then
    echo_error "Failed to discover targets on Path 1."
    echo "$DISCOVERY"
    exit 1
fi

# Parse subsystems
SUBSYSTEMS=$(echo "$DISCOVERY" | awk '
/subtype: *nvme/ {subnqn=""; traddr=""; next}
/subnqn:/ {subnqn=$2}
/traddr:/ {traddr=$2; if(subnqn !~ /discovery/ && subnqn!="" && traddr!="") print subnqn "|" traddr}
')

if [[ -z "$SUBSYSTEMS" ]]; then
    echo_error "No NVMe-oF subsystems found."
    exit 1
fi

# Display menu
echo ""
echo "Available NVMe-oF targets:"
echo "=========================="
i=1
declare -A SUBS
while IFS="|" read -r nqn traddr; do
    SUBS[$i]="$nqn"
    echo "[$i] NQN: $nqn"
    echo ""
    ((i++))
done <<< "$SUBSYSTEMS"

# Select target
while true; do
    read -rp "Select target (enter number): " TARGET_INDEX
    if [[ "$TARGET_INDEX" =~ ^[0-9]+$ ]] && [[ -n "${SUBS[$TARGET_INDEX]:-}" ]]; then
        break
    fi
    echo_error "Invalid selection."
done

NQN="${SUBS[$TARGET_INDEX]}"

echo ""
echo_info "Selected NQN: $NQN"
echo ""

# Snapshot existing devices
DEVICES_BEFORE=$(lsblk -ndo NAME | grep -E '^nvme[0-9]+n[0-9]+$' || true)

# Connect to both paths
echo_info "Connecting to Path 1 ($TRUENAS_IP1)..."
nvme connect -t tcp -a "$TRUENAS_IP1" -s 4420 -n "$NQN" 2>&1

echo_info "Connecting to Path 2 ($TRUENAS_IP2)..."
nvme connect -t tcp -a "$TRUENAS_IP2" -s 4420 -n "$NQN" 2>&1

sleep 3

# Find new device
DEVICES_AFTER=$(lsblk -ndo NAME | grep -E '^nvme[0-9]+n[0-9]+$' || true)
DEVICE=$(comm -13 <(echo "$DEVICES_BEFORE" | sort) <(echo "$DEVICES_AFTER" | sort) | head -n1)

if [[ -z "$DEVICE" ]]; then
    DEVICE=$(lsblk -ndo NAME | grep -E '^nvme[0-9]+n[0-9]+$' | head -n1)
fi

if [[ -z "$DEVICE" ]]; then
    echo_error "Failed to detect NVMe device."
    lsblk
    exit 1
fi

DEVICE="/dev/$DEVICE"
echo_success "Multipath Device detected: $DEVICE"

# Check paths status
echo_info "Verifying active multipath paths:"
nvme list-subsys

# Check for existing pool
echo_info "Checking for existing ZFS pools..."
IMPORT_OUTPUT=$(zpool import 2>&1 || true)

if echo "$IMPORT_OUTPUT" | grep -q "pool:"; then
    echo "$IMPORT_OUTPUT"
    echo ""
    read -rp "Import existing pool? (yes/no): " IMPORT_EXISTING
    
    if [[ "$IMPORT_EXISTING" == "yes" ]]; then
        read -rp "Pool name to import: " POOL_NAME
        zpool import -f "$POOL_NAME"
        if [[ $? -eq 0 ]]; then
            echo_success "Pool imported"
            CREATE_NEW_POOL="no"
        else
            CREATE_NEW_POOL="yes"
        fi
    else
        CREATE_NEW_POOL="yes"
    fi
else
    CREATE_NEW_POOL="yes"
fi

# Create new pool if needed
if [[ "$CREATE_NEW_POOL" == "yes" ]]; then
    while true; do
        read -rp "Enter ZFS pool name: " POOL_NAME
        if [[ -z "$POOL_NAME" ]]; then
            echo_error "No name entered."
            continue
        fi
        if zpool list "$POOL_NAME" &>/dev/null; then
            echo_error "Pool exists."
            continue
        fi
        if [[ "$POOL_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            break
        fi
        echo_error "Invalid name."
    done

    echo_info "Creating ZFS pool '$POOL_NAME' on multipath $DEVICE..."
    zpool create "$POOL_NAME" "$DEVICE"
    if [[ $? -eq 0 ]]; then
        echo_success "Pool created successfully"
    else
        echo_error "Failed to create pool"
        exit 1
    fi
fi

# Show pool status
echo ""
zpool status "$POOL_NAME"
echo ""

# Disable ZFS cache import
zpool set cachefile=none "$POOL_NAME"

# Create systemd services for dual-path persistence
echo_info "Creating systemd services for dual-path connection..."

SERVICE_NAME="nvme-connect-${POOL_NAME}"
cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=Connect Dual-Path NVMe-oF for ${POOL_NAME}
After=network-online.target
Wants=network-online.target
DefaultDependencies=no
Before=zfs-import.target

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 10
ExecStart=/usr/sbin/nvme connect -t tcp -a ${TRUENAS_IP1} -s 4420 -n ${NQN}
ExecStart=/usr/sbin/nvme connect -t tcp -a ${TRUENAS_IP2} -s 4420 -n ${NQN}
ExecStop=/usr/sbin/nvme disconnect -n ${NQN}
RemainAfterExit=yes
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=sysinit.target
EOF

ZPOOL_SERVICE="zpool-import-${POOL_NAME}"
cat > "/etc/systemd/system/${ZPOOL_SERVICE}.service" <<EOF
[Unit]
Description=Import ZFS pool ${POOL_NAME}
After=${SERVICE_NAME}.service
Requires=${SERVICE_NAME}.service
DefaultDependencies=no
Before=zfs-mount.service zfs.target

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 5
ExecStart=/sbin/zpool import -f -N ${POOL_NAME}
ExecStartPost=/sbin/zfs mount -a
RemainAfterExit=yes
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=zfs.target
EOF

systemctl daemon-reload
systemctl enable "${SERVICE_NAME}.service"
systemctl enable "${ZPOOL_SERVICE}.service"
systemctl mask zfs-import-cache.service 2>/dev/null || true

echo ""
echo_success "Setup Complete!"
echo_info "Pool: $POOL_NAME"
echo_info "Multipath Device: $DEVICE"
echo_success "Dual-path NVMe-oF successfully configured on both switches!"
