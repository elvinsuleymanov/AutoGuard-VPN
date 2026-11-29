#!/bin/sh
# Keeps wg0's live peers in step with the files in PEERS_DIR.
#
# The files are the complete list of who may connect: wg0.conf has no [Peer]
# sections, auth-service writes one file per registered device, and
# remove-device.sh deletes them. A new or moved-in file is loaded on the spot;
# a deleted or moved-out one drops its peer, so removing a device takes effect
# immediately, whether through remove-device.sh or a plain `rm`.

PEERS_DIR="/config/peers"
INTERFACE="wg0"

log() { echo "[peer-watcher] $*"; }

# Remove every live peer whose public key no longer appears in any file.
reconcile() {
    # Read the files before listing live peers. A peer only goes live after its
    # file exists, so one registered while this runs is already in the list and
    # cannot be dropped by mistake.
    wanted=$(cat "${PEERS_DIR}"/*.conf 2>/dev/null \
        | sed -n 's/^PublicKey[[:space:]]*=[[:space:]]*//p' | tr -d '\r ')

    for key in $(wg show "${INTERFACE}" peers); do
        printf '%s\n' "${wanted}" | grep -qxF -- "${key}" && continue
        if wg set "${INTERFACE}" peer "${key}" remove; then
            log "removed: ${key}"
        else
            log "failed to remove: ${key}"
        fi
    done
}

until wg show "${INTERFACE}" >/dev/null 2>&1; do
    sleep 1
done

mkdir -p /config/keys
wg show "${INTERFACE}" public-key > /config/keys/server_public.key

mkdir -p "${PEERS_DIR}"

for f in "${PEERS_DIR}"/*.conf; do
    [ -f "$f" ] || continue
    wg addconf "${INTERFACE}" "$f" \
        && log "loaded: $(basename "$f")" \
        || log "failed: $(basename "$f")"
done

# Catches peers whose files were deleted while this service was not running,
# e.g. a restart that kept the interface up.
reconcile

# %e is a comma-separated list such as CLOSE_WRITE,CLOSE or MOVED_FROM. The
# filename comes last so one containing spaces still lands whole in $filename.
inotifywait -m -e close_write -e moved_to -e delete -e moved_from \
    --format '%e %f' "${PEERS_DIR}" | \
while IFS=' ' read -r events filename; do
    case "${filename}" in
        *.conf) ;;
        *) continue ;;
    esac

    case "${events}" in
        *DELETE*|*MOVED_FROM*)
            reconcile
            ;;
        *)
            wg addconf "${INTERFACE}" "${PEERS_DIR}/${filename}" \
                && log "added: ${filename}" \
                || log "error: ${filename}"
            ;;
    esac
done
