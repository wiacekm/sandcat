#!/usr/bin/env bash
# cli/templates/devcontainer/sandcat/scripts/mitmproxy-init.sh
#
# Entrypoint wrapper for the mitmproxy container when NetBird is enabled.
# Clears healthcheck sentinels, publishes the CA cert, optionally enrolls
# mitmproxy as a NetBird peer on wt0 in the background, then runs
# docker-entrypoint.sh as a child so SIGTERM can call netbird down.
#
# NetBird enrollment is optional: if NB_SETUP_KEY is not set (directly or via
# settings.json), mitmproxy starts normally without mesh connectivity.
#
# Expects:
#   NB_SETUP_KEY          - NetBird enrollment key (optional; read from settings
#                           if absent from environment)
#   NB_MANAGEMENT_URL     - NetBird management server URL (optional; default
#                           api.netbird.io; read from settings if absent)
#   NB_PEER_NAME          - Stable peer hostname in the NetBird management UI
#                           (required; set by compose)
#   NETBIRD_IFACE         - WireGuard interface name for NetBird mesh
#                           (default: wt0)
#   NETBIRD_WG_PORT       - UDP listen port for NetBird's wt0 (default: 51821).
#                           Must NOT be 51820: that port belongs to mitmproxy's
#                           userspace WireGuard server that wg-client dials.
#   NETBIRD_DNS_DOMAIN    - NetBird mesh DNS domain (default: netbird.selfhosted)
#   NETBIRD_DNS_CONF_PATH - Volume path of a legacy dnsmasq peers file. Mesh
#                           lookups are not published there; wg-client forwards
#                           them to mitmproxy. An older file is truncated.

set -euo pipefail

NB_MANAGEMENT_URL="${NB_MANAGEMENT_URL:-}"
NB_PEER_NAME="${NB_PEER_NAME:?NB_PEER_NAME must be set by compose}"
NETBIRD_IFACE="${NETBIRD_IFACE:-wt0}"
# mitmproxy --mode wireguard binds UDP 51820; NetBird must use another port or
# mitmweb/mitmdump fails with "Failed to bind UDP socket to 0.0.0.0:51820".
NETBIRD_WG_PORT="${NETBIRD_WG_PORT:-51821}"
NETBIRD_DNS_DOMAIN="${NETBIRD_DNS_DOMAIN:-netbird.selfhosted}"
# NetBird otherwise picks a listener at runtime (mesh IP, 127.0.0.1, or
# 127.0.0.153). mitmproxy reads resolv.conf once at start, and enrollment is
# still in the background, so the address has to be known before `netbird up`.
# mitmproxy queries dns_name_servers on port 53 and accepts an IPv4 address.
# A non-53 port or an IPv6 value is rejected: NetBird would listen where
# mitmproxy never queries.
NETBIRD_DNS_RESOLVER_ADDRESS="${NETBIRD_DNS_RESOLVER_ADDRESS:-127.0.0.1:53}"
export NETBIRD_DNS_RESOLVER_ADDRESS
# Legacy peers file on the mitmproxy-config volume. wg-client still merges it
# into dnsmasq. Mesh names must not be answered here, or dns_request rules
# never see the lookup. publish_netbird_dns truncates a file left by an
# older image.
NETBIRD_DNS_CONF_PATH="${NETBIRD_DNS_CONF_PATH:-/home/mitmproxy/.mitmproxy/netbird-peers.conf}"
NETBIRD_PEER_LOG_PREFIX="${NETBIRD_PEER_LOG_PREFIX:-mitmproxy}"
NETBIRD_PEER_LIFECYCLE_PATH="${NETBIRD_PEER_LIFECYCLE_PATH:-/usr/local/lib/netbird-peer-lifecycle.sh}"
MITMPROXY_HOME="${MITMPROXY_HOME:-/home/mitmproxy/.mitmproxy}"
MITMPROXY_PUBLIC="${MITMPROXY_PUBLIC:-/mitmproxy-public}"
MITMPROXY_WEB_PASSWORD_FILE="${MITMPROXY_WEB_PASSWORD_FILE:-$MITMPROXY_HOME/web_password}"

# shellcheck source=/usr/local/lib/netbird-peer-lifecycle.sh
source "$NETBIRD_PEER_LIFECYCLE_PATH"

# Drop dnsmasq answers for the mesh zone. wg-client forwards the lookup to
# mitmproxy, where dns_request rules can allow or refuse it. A file left by
# an older image is truncated so the next merge removes host-record=,
# address=, local=, and server=/ lines.
publish_netbird_dns() {
    if [[ ! -s "$NETBIRD_DNS_CONF_PATH" ]]; then
        return 0
    fi
    : > "${NETBIRD_DNS_CONF_PATH}.tmp"
    mv "${NETBIRD_DNS_CONF_PATH}.tmp" "$NETBIRD_DNS_CONF_PATH"
    echo "[mitmproxy] Cleared NetBird dnsmasq records; ${NETBIRD_DNS_DOMAIN} lookups go through mitmproxy." >&2
}

# Periodically publish NetBird peer DNS records to the shared volume.
supervise_netbird_dns_publish() {
    while true; do
        sleep 10
        publish_netbird_dns 2>/dev/null || true
    done
}

# Drop stale healthcheck sentinels before mitmweb or NetBird start. The
# mitmproxy-config volume persists across restarts; leaving dns.conf in place
# lets the healthcheck pass and wg-client read the previous run's upstream.
clear_mitmproxy_health_sentinels() {
    mkdir -p "$MITMPROXY_PUBLIC" "$MITMPROXY_HOME"
    chown -R mitmproxy:mitmproxy "$MITMPROXY_PUBLIC" 2>/dev/null || true
    rm -f "$MITMPROXY_HOME/dns.conf" "$MITMPROXY_PUBLIC/mitmproxy-ca-cert.pem"
}

# Copy the CA cert onto the agent-facing volume once mitmproxy writes it.
# Healthcheck gates on this file (same as the stock compose entrypoint).
publish_mitmproxy_ca_loop() {
    (
        while [[ ! -f "$MITMPROXY_HOME/mitmproxy-ca-cert.pem" ]]; do
            sleep 1
        done
        cp "$MITMPROXY_HOME/mitmproxy-ca-cert.pem" "$MITMPROXY_PUBLIC/mitmproxy-ca-cert.pem.tmp"
        mv "$MITMPROXY_PUBLIC/mitmproxy-ca-cert.pem.tmp" "$MITMPROXY_PUBLIC/mitmproxy-ca-cert.pem"
    ) &
}

# Extra CA bundles bind-mounted by apply_upstream_ca_bundles. enable_netbird
# deletes the compose entrypoint that used to install them, so the NetBird
# image entrypoint must do it before docker-entrypoint.sh drops privileges.
install_upstream_ca_bundles() {
    local src="${UPSTREAM_CA_DIR:-/upstream-ca}"
    local dest="${UPSTREAM_CA_INSTALL_DIR:-/usr/local/share/ca-certificates}"
    local bundle="${UPSTREAM_CA_CERTIFI_BUNDLE:-}"
    [[ -d "$src" ]] || return 0
    shopt -s nullglob
    local certs=("$src"/*.crt)
    ((${#certs[@]} > 0)) || return 0
    mkdir -p "$dest"
    cp "$src"/*.crt "$dest/" || return 1
    if [[ "$dest" == "/usr/local/share/ca-certificates" ]] \
        && command -v update-ca-certificates >/dev/null 2>&1; then
        update-ca-certificates >/dev/null || return 1
    fi
    if [[ -z "$bundle" ]]; then
        command -v python3 >/dev/null 2>&1 || return 1
        bundle=$(python3 -c 'import certifi; print(certifi.where())') || return 1
    fi
    cat "$src"/*.crt >> "$bundle"
}

# wt0 is in this netns and NetBird's default policy is all-to-all. mitmproxy
# is a mesh client here: allow only replies to connections it initiated.
# A port list would miss mitmproxy's userspace WireGuard (UDP 51820).
#
# NetBird 0.72 inserts `-I INPUT 1 -i wt0 -j ACCEPT` and the same for FORWARD
# once any filter rule exists (acceptFilterRulesIptables). That ACCEPT sits
# above a filter DROP, and a later `-C` still finds the DROP so it is not
# moved. `--block-inbound` only withholds ACL accepts; it does not skip those
# inserts. New wt0 packets are dropped in mangle PREROUTING, which runs before
# filter and which that insert does not touch. The rule is inserted at
# position 1 before any older copy is removed, so a failed insert leaves
# the previous drop in place.
# One family. NetBird inserts a filter ACCEPT at position 1 once any filter
# rule exists, so the filter DROP does not hold. The mangle PREROUTING drop
# runs first and is the rule that blocks a new wt0 packet.
lockdown_wt0_family() {
    local cmd=$1
    local iface=$2
    local had_drop=0
    "$cmd" -C INPUT -i "$iface" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
        || "$cmd" -I INPUT -i "$iface" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT \
        || return 1
    "$cmd" -C INPUT -i "$iface" -j DROP 2>/dev/null \
        || "$cmd" -A INPUT -i "$iface" -j DROP \
        || return 1
    "$cmd" -C FORWARD -i "$iface" -j DROP 2>/dev/null \
        || "$cmd" -I FORWARD -i "$iface" -j DROP \
        || return 1
    # Insert first. -D by spec would remove the rule just inserted, because
    # that is the first match, so the previous copy is deleted by line number.
    # After an insert at position 1 the previous copy, which this function
    # also places at position 1, sits on line 2.
    if "$cmd" -t mangle -C PREROUTING -i "$iface" -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP 2>/dev/null; then
        had_drop=1
    fi
    "$cmd" -t mangle -I PREROUTING 1 -i "$iface" -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP \
        || return 1
    if [[ "$had_drop" -eq 1 ]]; then
        "$cmd" -t mangle -D PREROUTING 2 \
            || return 1
    fi
}

lockdown_wt0_ingress() {
    local iface="${1:-$NETBIRD_IFACE}"
    # Install before wt0 exists. iptables stores the interface name and
    # matches it once NetBird creates the device, so there is no open window
    # between `netbird up` and this function. Missing binaries or a failed
    # insert is a failure: the mesh must not come up without the drop.
    command -v iptables >/dev/null 2>&1 || return 1
    command -v ip6tables >/dev/null 2>&1 || return 1
    lockdown_wt0_family iptables "$iface" || return 1
    lockdown_wt0_family ip6tables "$iface" || return 1
}

# mitmproxy's dns_name_servers is an IPv4 address queried on port 53.
# NETBIRD_DNS_RESOLVER_ADDRESS is also passed whole to netbird up, which
# requires IP:Port (0.72.4 rejects a bare address). A bare IPv4 is pinned
# to port 53. Any other port, or an IPv6 address, is rejected.
netbird_require_dns_resolver_address() {
    local addr="${NETBIRD_DNS_RESOLVER_ADDRESS:-}"
    if [[ "$addr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        addr="${addr}:53"
        NETBIRD_DNS_RESOLVER_ADDRESS="$addr"
        export NETBIRD_DNS_RESOLVER_ADDRESS
        return 0
    fi
    if [[ "$addr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:53$ ]]; then
        return 0
    fi
    echo "[mitmproxy] NETBIRD_DNS_RESOLVER_ADDRESS must be an IPv4 address or IPv4:53 (mitmproxy queries port 53); got '${addr}'." >&2
    return 1
}

# mitmproxy reads resolv.conf once at start. Enrollment has not rewritten it
# yet, so point the resolver at the pinned NetBird listener. Queries sent to
# 10.0.0.53 are the only ones that use this resolver.
mitmproxy_child_args() {
    local password=$1
    shift
    local -a cmd_args=()
    local has_dns_resolver=0
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == "--set" && "${2-}" == web_password=* ]]; then
            cmd_args+=(--set "web_password=${password}")
            shift 2
            continue
        fi
        if [[ "$1" == "--set" && "${2-}" == dns_name_servers=* ]]; then
            has_dns_resolver=1
        fi
        cmd_args+=("$1")
        shift
    done
    if [[ "$has_dns_resolver" -eq 0 ]]; then
        cmd_args+=(--set "dns_name_servers=${NETBIRD_DNS_RESOLVER_ADDRESS%%:*}")
    fi
    printf '%s\n' "${cmd_args[@]}"
}

ensure_mitmweb_password() {
    local pwfile="${MITMPROXY_WEB_PASSWORD_FILE}"
    mkdir -p "$(dirname "$pwfile")"
    if [[ ! -s "$pwfile" ]]; then
        umask 077
        dd if=/dev/urandom bs=18 count=1 2>/dev/null | base64 | tr -d '/+\n=' >"$pwfile"
        echo "[mitmproxy] generated mitmweb password; cat $pwfile" >&2
    fi
    cat "$pwfile"
}

# Enrollment failure retries. A lockdown failure must not: the supervisor
# would call netbird up again and leave wt0 up without the drop.
start_mesh_supervisors() {
    supervise_netbird_daemon "$NETBIRD_IFACE" &
    supervise_netbird_dns_publish &
}

# Mesh enrollment must not block the L7 proxy (healthcheck / wg-client).
maybe_start_netbird_mesh() {
    export NETBIRD_AFTER_UP=lockdown_wt0_ingress
    # Rules must be in place before netbird up creates wt0. The after-up
    # hook installs them again; both calls are idempotent. A failed install
    # skips enrollment. The L7 proxy still starts.
    if ! lockdown_wt0_ingress "$NETBIRD_IFACE"; then
        echo "[mitmproxy] wt0 ingress lockdown failed; starting L7 proxy without mesh." >&2
        return 0
    fi
    local _settings_file="/config/settings.json"
    local _setup_key_from_compose=0
    [[ -n "${NB_SETUP_KEY:-}" ]] && _setup_key_from_compose=1
    # Management URLs come from the host environment (user settings). The
    # mounted project settings must not choose where the setup key is sent.

    if ! netbird_prepare_enroll_credentials; then
        echo "[mitmproxy] Failed to prepare NetBird enroll credentials; starting L7 proxy without mesh." >&2
        return 0
    elif [[ -n "${NB_SETUP_KEY:-}" ]]; then
        if [[ "$_setup_key_from_compose" -eq 0 ]]; then
            echo "[mitmproxy] Loaded NB_SETUP_KEY from $_settings_file (compose did not pass it)." >&2
        fi
        echo "[mitmproxy] NB_SETUP_KEY is set (${#NB_SETUP_KEY} chars); enrolling NetBird mesh." >&2
        local rc=0
        start_netbird "$NETBIRD_IFACE" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            netbird_set_dns_label
            publish_netbird_dns 2>/dev/null || true
            start_mesh_supervisors
        elif [[ "$rc" -eq 2 ]]; then
            echo "[mitmproxy] wt0 ingress lockdown failed; starting L7 proxy without mesh." >&2
        else
            echo "[mitmproxy] NetBird enrollment failed; starting L7 proxy without mesh." >&2
            echo "[mitmproxy] Check netbird_enrollment_key / NB_MANAGEMENT_URL, then recreate mitmproxy." >&2
            start_mesh_supervisors
        fi
    else
        echo "[mitmproxy] NB_SETUP_KEY not set; starting without NetBird mesh." >&2
        echo "[mitmproxy] Hint: ensure compose passes NB_SETUP_KEY (enable_netbird) and sandcat exports netbird_enrollment_key." >&2
    fi
}

netbird_mitmproxy_cleanup() {
    netbird_shutdown
    if [[ -n "${MITMPROXY_CHILD_PID:-}" ]]; then
        kill "$MITMPROXY_CHILD_PID" 2>/dev/null || true
    fi
    local job
    for job in $(jobs -p); do
        kill "$job" 2>/dev/null || true
    done
    if [[ -n "${MITMPROXY_CHILD_PID:-}" ]]; then
        wait "$MITMPROXY_CHILD_PID" 2>/dev/null || true
    fi
}

main() {
    netbird_require_dns_resolver_address || exit 1
    # Stay PID 1 so SIGTERM can run netbird down. Enrollment stays in the
    # background so NetBird cannot stall mitmweb / wg-client.
    clear_mitmproxy_health_sentinels
    # Before wg-client's healthcheck can pass and merge a leftover peers file.
    publish_netbird_dns
    install_upstream_ca_bundles || exit 1
    publish_mitmproxy_ca_loop

    local password
    password=$(ensure_mitmweb_password)
    local -a cmd_args=()
    mapfile -t cmd_args < <(mitmproxy_child_args "$password" "$@")

    maybe_start_netbird_mesh &

    docker-entrypoint.sh "${cmd_args[@]}" &
    MITMPROXY_CHILD_PID=$!
    trap netbird_mitmproxy_cleanup TERM INT
    wait "$MITMPROXY_CHILD_PID"
    local status=$?
    trap - TERM INT
    netbird_shutdown
    exit "$status"
}

if [[ "${BASH_SOURCE[0]}" = "${0}" ]]; then
    main "$@"
fi
