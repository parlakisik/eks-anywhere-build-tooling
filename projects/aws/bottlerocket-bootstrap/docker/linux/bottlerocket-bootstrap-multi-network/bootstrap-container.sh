#!/usr/bin/env sh
set -euo pipefail

# Check reboot marker first - skip if already processed
INSTANCE_REBOOTED=/.bottlerocket/bootstrap-containers/current/rebooted
if [[ -f "$INSTANCE_REBOOTED" ]]; then
    echo "Configuration already processed"
    exit 0
fi

# Function to extract static IP configuration from guestinfo.metadata
# CAPV stores the allocated IP from CAPI IPAM in guestinfo.metadata
get_static_ip_config() {
    # Try to read guestinfo.metadata from VMware tools
    if ! command -v vmtoolsd >/dev/null 2>&1; then
        echo "vmtoolsd not available, using DHCP" >&2
        return 1
    fi

    local metadata_b64
    metadata_b64=$(vmtoolsd --cmd 'info-get guestinfo.metadata' 2>/dev/null) || return 1

    if [ -z "$metadata_b64" ]; then
        echo "No guestinfo.metadata found, using DHCP" >&2
        return 1
    fi

    # Decode base64 metadata
    local metadata
    metadata=$(echo "$metadata_b64" | base64 -d 2>/dev/null) || return 1

    if [ -z "$metadata" ]; then
        echo "Empty metadata after decode, using DHCP" >&2
        return 1
    fi

    echo "$metadata"
    return 0
}

# Parse cloud-init network-config v2 YAML and extract IP configuration
# Format from CAPV with addressesFromPools:
#   network:
#     version: 2
#     ethernets:
#       id0:
#         match:
#           macaddress: "00:50:56:xx:xx:xx"
#         addresses:
#           - 192.168.1.100/24
#         gateway4: 192.168.1.1
#         nameservers:
#           addresses:
#             - 8.8.8.8
parse_network_config() {
    local metadata="$1"
    local interface="$2"
    local mac_address="$3"

    # Extract the addresses line for the matching MAC address
    # This is a simplified parser - metadata is YAML but we use grep/sed
    local address=""
    local gateway=""
    local nameservers=""

    # Try to find address in the metadata (look for addresses: block)
    # The format could vary, so we try multiple patterns

    # Pattern 1: Look for address directly after macaddress match
    local in_matching_block=false
    local current_mac=""

    # Normalize mac address for comparison (lowercase)
    local mac_lower=$(echo "$mac_address" | tr '[:upper:]' '[:lower:]')

    # Parse line by line
    while IFS= read -r line; do
        # Check for macaddress line
        if echo "$line" | grep -q "macaddress"; then
            current_mac=$(echo "$line" | sed 's/.*macaddress[^"]*"\([^"]*\)".*/\1/' | tr '[:upper:]' '[:lower:]')
            if [ "$current_mac" = "$mac_lower" ]; then
                in_matching_block=true
            else
                in_matching_block=false
            fi
        fi

        # If we're in the matching block, extract values
        if [ "$in_matching_block" = true ]; then
            # Extract address (look for "- x.x.x.x/xx" pattern under addresses)
            if echo "$line" | grep -qE '^\s*-\s*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+'; then
                if [ -z "$address" ]; then
                    address=$(echo "$line" | sed 's/.*-\s*\([0-9.\/]*\).*/\1/')
                fi
            fi

            # Extract gateway4
            if echo "$line" | grep -q "gateway4"; then
                gateway=$(echo "$line" | sed 's/.*gateway4[^0-9]*\([0-9.]*\).*/\1/')
            fi
        fi

        # Extract nameservers (global in cloud-init v2)
        if echo "$line" | grep -qE '^\s*-\s*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\s*$' && echo "$prev_line" | grep -q "addresses"; then
            if [ -z "$nameservers" ]; then
                nameservers=$(echo "$line" | sed 's/.*-\s*\([0-9.]*\).*/\1/')
            else
                nameservers="$nameservers $(echo "$line" | sed 's/.*-\s*\([0-9.]*\).*/\1/')"
            fi
        fi

        prev_line="$line"
    done <<EOF
$metadata
EOF

    # Return the extracted values
    echo "address=$address"
    echo "gateway=$gateway"
    echo "nameservers=$nameservers"
}

# Build net.toml configuration as a string
NET_CONFIG="version = 3\n"

# Get list of network interfaces (excluding loopback)
INTERFACE_LIST=$(ip -o link | grep -v 'lo' | awk '{print $2}' | sed 's/://g')

# Try to get static IP configuration from guestinfo.metadata
METADATA=""
if METADATA=$(get_static_ip_config); then
    echo "Found guestinfo.metadata, checking for static IP configuration"
else
    echo "No static IP configuration found in metadata, will use DHCP"
fi

# Configure each interface
INDEX=0
for INTERFACE in $INTERFACE_LIST; do
    NET_CONFIG+="[$INTERFACE]\n"

    # Get MAC address for this interface
    MAC_ADDR=$(ip link show "$INTERFACE" | grep -o 'link/ether [^ ]*' | awk '{print $2}')

    STATIC_IP=""
    GATEWAY=""
    NAMESERVERS=""

    # Try to get static IP config for this interface
    if [ -n "$METADATA" ] && [ -n "$MAC_ADDR" ]; then
        # Parse the network config for this interface's MAC address
        eval $(parse_network_config "$METADATA" "$INTERFACE" "$MAC_ADDR")
        STATIC_IP="$address"
        GATEWAY="$gateway"
        NAMESERVERS="$nameservers"
    fi

    if [ -n "$STATIC_IP" ]; then
        # Use static IP configuration
        echo "Configuring $INTERFACE with static IP: $STATIC_IP"
        NET_CONFIG+="dhcp4 = false\n"
        NET_CONFIG+="[[${INTERFACE}.static4]]\n"
        NET_CONFIG+="address = \"$STATIC_IP\"\n"

        if [ -n "$GATEWAY" ]; then
            NET_CONFIG+="[${INTERFACE}.route]\n"
            NET_CONFIG+="gateway = \"$GATEWAY\"\n"
        fi

        if [ -n "$NAMESERVERS" ]; then
            for ns in $NAMESERVERS; do
                NET_CONFIG+="[[${INTERFACE}.dns.name-servers]]\n"
                NET_CONFIG+="address = \"$ns\"\n"
            done
        fi
    else
        # Fall back to DHCP
        echo "Configuring $INTERFACE with DHCP"
        NET_CONFIG+="dhcp4 = true\n"
    fi

    # Set first interface as primary
    if [ $INDEX -eq 0 ]; then
        NET_CONFIG+="primary = true\n"
    fi

    INDEX=$((INDEX + 1))
done

echo "Generated network configuration:"
echo -e "$NET_CONFIG"

# Encode the configuration to base64
NET_CONFIG_BASE64=$(echo -e "$NET_CONFIG" | base64 -w 0)

# Apply network configuration
apiclient network configure "base64:$NET_CONFIG_BASE64"


# Current system - handle reboot ourselves
touch "$INSTANCE_REBOOTED"
apiclient reboot
