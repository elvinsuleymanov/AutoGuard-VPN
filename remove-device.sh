#!/bin/bash
set -euo pipefail

# ==============================================================================
# AutoGuard VPN — list or remove devices
#
# A device is one peer file in peers/, written when it registered. Deleting
# that file is the whole removal: peer-watcher inside the WireGuard container
# notices and drops the peer from the live interface, and the device's address
# goes back into the pool.
#
# Everything goes through `docker exec`, because the peer files are written by
# the auth container as root with mode 600 -- the user running this script
# could not read or delete them directly.
#
# Run on the server, from the repository root:
#
#   ./remove-device.sh --list
#   ./remove-device.sh <10.13.26.N or public key>
# ==============================================================================

CYAN='\033[0;36m'
BOLD='\033[1m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

error()       { echo -e "\n${RED}❌ ERROR: $1${NC}\n" >&2; exit 1; }
log_success() { echo -e "${GREEN}${BOLD}✅ $1${NC}"; }
log_warn()    { echo -e "${YELLOW}⚠️  $1${NC}"; }

ENV_FILE=".env"
WG_CONTAINER="wireguard"
INTERFACE="wg0"
PEERS_IN_CONTAINER="/config/peers"

# The shape of a base64-encoded 32-byte WireGuard key.
KEY_RE='^[A-Za-z0-9+/]{43}=$'
# The names auth-service gives peer files: the first 16 hex digits of
# sha256(public key).
FILE_RE='^[0-9a-f]{16}\.conf$'

usage() {
    cat <<'USAGE'
Usage: ./remove-device.sh [--yes] <address | public-key>
       ./remove-device.sh --list

Removes a device from the VPN. It is disconnected at once, cannot reconnect,
and its address is freed for the next device.

Identify the device by its VPN address (e.g. 10.13.26.5) or its public key;
--list shows both for every registered device.

  -l, --list   List registered devices and exit.
  -y, --yes    Do not ask for confirmation (required without a terminal).
  -h, --help   Show this message.

A laptop or desktop that still has its client script can register again with
it. To shut that door too, run ./setup.sh --rotate-token afterwards and hand
the new scripts in scripts/ to the devices you are keeping.
USAGE
}

LIST_ONLY="no"
ASSUME_YES="no"
TARGET=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -l|--list) LIST_ONLY="yes" ;;
        -y|--yes)  ASSUME_YES="yes" ;;
        -*)        error "Unknown option: $1 (try --help)" ;;
        *)
            [ -z "$TARGET" ] || error "Expected one device, got '${TARGET}' and '$1'."
            TARGET="$1"
            ;;
    esac
    shift
done

# ------------------------------------------------------------------------------
# Preconditions
# ------------------------------------------------------------------------------
[ -f "$ENV_FILE" ] || error "No .env here. Run this from the repository root, after ./setup.sh."

# Sourced without exporting: only INTERNAL_SUBNET is needed from it.
# shellcheck source=/dev/null
. "$ENV_FILE"
[ -n "${INTERNAL_SUBNET:-}" ] || error "INTERNAL_SUBNET is missing from .env. Re-run ./setup.sh."
SUBNET_PREFIX="${INTERNAL_SUBNET%.*}"

command -v docker >/dev/null 2>&1 || error "docker is not installed."
docker info >/dev/null 2>&1 || error "Cannot talk to the Docker daemon.
Is it running, and is your user in the 'docker' group?"

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]; }
running "$WG_CONTAINER" || error "${WG_CONTAINER} is not running. Start the stack with ./setup.sh."

# ------------------------------------------------------------------------------
# What is registered (peer files) and what is live (the wg0 interface)
# ------------------------------------------------------------------------------
# FILES is the set of peer file names; FILE_* hold what each one says, and
# KEY_FILE maps a public key back to its file.
declare -A FILES=() FILE_KEY=() FILE_IP=() KEY_FILE=()
# Keyed by public key, for every peer on the live interface.
declare -A LIVE_IP=() LIVE_HS=() LIVE_RX=() LIVE_TX=()

load_state() {
    local files line file value dump first pub aips hs rx tx

    # One "name.conf:Field = value" line per field. -H keeps the file name even
    # when there is only one file; with none, the glob stays literal, grep
    # fails, and the result is simply empty.
    files=$(docker exec "$WG_CONTAINER" sh -c \
        "cd '${PEERS_IN_CONTAINER}' 2>/dev/null && grep -HE '^(PublicKey|AllowedIPs)' -- *.conf 2>/dev/null" \
        || true)

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        file=${line%%:*}
        value=${line#*:}
        value=${value#*=}
        value=${value//[[:space:]]/}
        FILES[$file]=1
        # An empty value would be an invalid array subscript below.
        [ -n "$value" ] || continue
        case "${line#*:}" in
            PublicKey*)  FILE_KEY[$file]=$value; KEY_FILE[$value]=$file ;;
            AllowedIPs*) FILE_IP[$file]=${value%%/*} ;;
        esac
    done <<< "$files"

    dump=$(docker exec "$WG_CONTAINER" wg show "$INTERFACE" dump) \
        || error "Could not read ${INTERFACE} in the ${WG_CONTAINER} container."

    # The first line describes the interface itself; every line after it is a
    # peer: key, preshared key, endpoint, allowed IPs, latest handshake (epoch
    # seconds, 0 if never), bytes received, bytes sent, keepalive.
    first=1
    while IFS=$'\t' read -r pub _ _ aips hs rx tx _; do
        if [ "$first" = 1 ]; then first=0; continue; fi
        [ -n "$pub" ] || continue
        LIVE_IP[$pub]=${aips%%/*}
        LIVE_HS[$pub]=$hs
        LIVE_RX[$pub]=$rx
        LIVE_TX[$pub]=$tx
    done <<< "$dump"
}

live_peers() { docker exec "$WG_CONTAINER" wg show "$INTERFACE" peers; }

is_live() {
    local peers
    peers=$(live_peers) || return 1
    grep -qxF -- "$1" <<< "$peers"
}

ago() {
    local ts=${1:-0} d
    if ! [[ $ts =~ ^[0-9]+$ ]] || [ "$ts" -eq 0 ]; then
        echo "never"
        return
    fi
    d=$(( $(date +%s) - ts ))
    if   (( d < 60 ));    then echo "$(( d < 0 ? 0 : d ))s ago"
    elif (( d < 3600 ));  then echo "$((d / 60))m ago"
    elif (( d < 86400 )); then echo "$((d / 3600))h ago"
    else                       echo "$((d / 86400))d ago"
    fi
}

human() {
    local b=${1:-0} i=0
    local units=(B KiB MiB GiB TiB)
    if ! [[ $b =~ ^[0-9]+$ ]]; then
        echo "-"
        return
    fi
    while (( b >= 1024 && i < 4 )); do b=$((b / 1024)); i=$((i + 1)); done
    echo "${b} ${units[$i]}"
}

# One table row: address, key, handshake, received, sent, state. It is
# prefixed with the address's last octet so the rows can be sorted by address,
# and the prefix is cut off afterwards.
row() {
    local octet=${1##*.}
    [[ $octet =~ ^[0-9]+$ ]] || octet=999
    printf '%s\t%-15s  %-44s  %-10s  %-9s  %-9s  %s\n' "$octet" "$@"
}

# A row for a peer on the live interface: key, address, state.
live_row() {
    row "$2" "$1" "$(ago "${LIVE_HS[$1]}")" "$(human "${LIVE_RX[$1]}")" "$(human "${LIVE_TX[$1]}")" "$3"
}

print_list() {
    local file key

    if [ "${#FILES[@]}" -eq 0 ] && [ "${#LIVE_IP[@]}" -eq 0 ]; then
        echo "No devices registered."
        return
    fi

    printf '%b%-15s  %-44s  %-10s  %-9s  %-9s  %s%b\n' "$BOLD" \
        "ADDRESS" "PUBLIC KEY" "HANDSHAKE" "RECEIVED" "SENT" "STATE" "$NC"
    {
        for file in "${!FILES[@]}"; do
            key=${FILE_KEY[$file]:-?}
            if [ -n "${LIVE_IP[$key]+x}" ]; then
                live_row "$key" "${FILE_IP[$file]:-?}" "active"
            else
                # Registered, but not on the interface: peer-watcher could not
                # load the file, or is not running.
                row "${FILE_IP[$file]:-?}" "$key" "-" "-" "-" "NOT LOADED"
            fi
        done

        # On the interface, but its file is gone: a removal peer-watcher has
        # not applied.
        for key in "${!LIVE_IP[@]}"; do
            [ -n "${KEY_FILE[$key]+x}" ] || live_row "$key" "${LIVE_IP[$key]}" "NO FILE"
        done
    } | sort -n -k1,1 | cut -f2-

    cat <<'LEGEND'

HANDSHAKE is the device's last handshake; within about 3 minutes means it is
connected now. RECEIVED and SENT count since the WireGuard container started.
NOT LOADED or NO FILE means peer-watcher is not keeping up; restart it with
docker compose restart wireguard.
LEGEND
}

load_state

if [ "$LIST_ONLY" = "yes" ]; then
    print_list
    exit 0
fi

if [ -z "$TARGET" ]; then
    usage
    echo
    print_list
    exit 0
fi

# ------------------------------------------------------------------------------
# Find the device
# ------------------------------------------------------------------------------
TARGET=${TARGET%/32}

if [[ $TARGET =~ $KEY_RE ]]; then
    BY="key"
    BY_LABEL="public key"
elif [[ $TARGET =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    [ "${TARGET%.*}" = "$SUBNET_PREFIX" ] || error "${TARGET} is not a VPN address. Devices have addresses ${SUBNET_PREFIX}.N."
    BY="ip"
    BY_LABEL="address"
else
    error "'${TARGET}' is neither a VPN address (${SUBNET_PREFIX}.N) nor a public key.
Run ./remove-device.sh --list to see both for every device."
fi

# Normally one file. More than one claiming the same address is possible only
# through an old bug or a hand-made file, and then guessing would be wrong.
matches=()
for file in "${!FILES[@]}"; do
    if [ "$BY" = "key" ]; then
        field=${FILE_KEY[$file]:-}
    else
        field=${FILE_IP[$file]:-}
    fi
    if [ "$field" = "$TARGET" ]; then
        matches+=("$file")
    fi
done

if [ "${#matches[@]}" -gt 1 ]; then
    msg="${TARGET} is claimed by ${#matches[@]} peer files:"
    for file in "${matches[@]}"; do
        msg+=$'\n'"  peers/${file}  ${FILE_KEY[$file]:-<no key>}"
    done
    msg+=$'\n'"Remove them one at a time by public key."
    error "$msg"
fi

FILE=""
KEY=""
IP=""

if [ "${#matches[@]}" -eq 1 ]; then
    FILE=${matches[0]}
    KEY=${FILE_KEY[$FILE]:-}
    IP=${FILE_IP[$FILE]:-?}
    [[ $FILE =~ $FILE_RE ]] || error "peers/${FILE} does not have the name auth-service gives peer files.
Look at it, and if it should go, delete it by hand:
  docker exec ${WG_CONTAINER} rm -- '${PEERS_IN_CONTAINER}/${FILE}'"
else
    # No file. A peer can still be live if its file was deleted while
    # peer-watcher was not running.
    for k in "${!LIVE_IP[@]}"; do
        if { [ "$BY" = "key" ] && [ "$k" = "$TARGET" ]; } \
            || { [ "$BY" = "ip" ] && [ "${LIVE_IP[$k]}" = "$TARGET" ]; }; then
            KEY=$k
        fi
    done
    [ -n "$KEY" ] || error "No device with ${BY_LABEL} ${TARGET}. Run ./remove-device.sh --list to see them all."
    IP=${LIVE_IP[$KEY]}
fi

# ------------------------------------------------------------------------------
# Confirm
# ------------------------------------------------------------------------------
echo
echo -e "${BOLD}About to remove:${NC}"
echo "  Address      ${IP}"
echo "  Public key   ${KEY:-<none in file>}"
if [ -n "$KEY" ] && [ -n "${LIVE_HS[$KEY]+x}" ]; then
    echo "  Handshake    $(ago "${LIVE_HS[$KEY]}")"
fi
if [ -n "$FILE" ]; then
    echo "  Peer file    peers/${FILE}"
else
    echo "  Peer file    none left -- only the live peer remains"
fi
echo

if [ "$ASSUME_YES" != "yes" ]; then
    [ -t 0 ] || error "No terminal to confirm on. Pass --yes to remove without asking."
    read -r -p "Remove this device? [y/N] " answer
    case "$answer" in
        [Yy]*) ;;
        *) echo "Nothing removed."; exit 0 ;;
    esac
fi

# ------------------------------------------------------------------------------
# Remove
# ------------------------------------------------------------------------------
if [ -n "$FILE" ]; then
    docker exec "$WG_CONTAINER" rm -f -- "${PEERS_IN_CONTAINER}/${FILE}" \
        || error "Could not delete peers/${FILE}. Nothing was removed."
fi

if [ -n "$KEY" ]; then
    # peer-watcher reacts to the deletion within a moment. Give it a few
    # seconds before concluding it is not running.
    for _ in 1 2 3 4 5; do
        is_live "$KEY" || break
        sleep 1
    done

    if is_live "$KEY"; then
        [ -z "$FILE" ] || log_warn "peer-watcher did not drop the peer -- it does not seem to be running.
   New devices will not connect either until it is. Restart it with:
     docker compose restart wireguard"
        docker exec "$WG_CONTAINER" wg set "$INTERFACE" peer "$KEY" remove \
            || error "Could not remove the peer from ${INTERFACE}. Restart the container to apply the removal:
  docker compose restart wireguard"
    fi
fi

log_success "Removed ${IP}. The device is disconnected and its address is free for the next one."

# ------------------------------------------------------------------------------
# What is left on the device
# ------------------------------------------------------------------------------
cat <<EOF

The device still has its tunnel, which can no longer connect. If you still
have the device, clean it up:

  Linux     sudo wg-quick down wg0 && sudo rm /etc/wireguard/wg0.conf
            Until the tunnel is down, its kill switch keeps the machine offline.
  Windows   In the WireGuard app, deactivate the tunnel, then delete it.
  Phone     In the WireGuard app, delete the tunnel.

To add it back later, run the client script again, or for a phone
./add-device.sh with a freshly generated key.

$(echo -e "${BOLD}A laptop or desktop that still has its client script can register itself again.${NC}")
If that is not wanted, rotate the registration token and redistribute
scripts/ to the devices you are keeping. Devices already connected are not
affected:

  ./setup.sh --rotate-token

EOF
