#!/usr/bin/env bats
# Tests for mitmproxy-init.sh NetBird DNS publishing into the shared volume.

setup() {
	load "$BATS_TEST_DIRNAME/../wg-client/test_helper"
	export NB_PEER_NAME="test-proxy"
	export NETBIRD_PEER_LIFECYCLE_PATH="$SCT_TEMPLATEDIR/devcontainer/sandcat/scripts/netbird-peer-lifecycle.sh"
	# Re-source mitmproxy-init after wg-client helper (which sources wg-client-init).
	# shellcheck source=../../templates/devcontainer/sandcat/scripts/mitmproxy-init.sh
	source "$SCT_TEMPLATEDIR/devcontainer/sandcat/scripts/mitmproxy-init.sh"

	NETBIRD_DNS_DOMAIN="netbird.selfhosted"
	NETBIRD_DNS_CONF_PATH="$BATS_TEST_TMPDIR/netbird-peers.conf"
	export NETBIRD_DNS_DOMAIN NETBIRD_DNS_CONF_PATH
	rm -f "$NETBIRD_DNS_CONF_PATH"

	STATUS_JSON="$BATS_TEST_TMPDIR/netbird-status.json"
}

teardown() {
	unstub_all
}

_install_netbird_status() {
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/netbird" <<EOF
#!/bin/sh
cat "$STATUS_JSON"
EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/netbird"
	export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "publish_netbird_dns does not give dnsmasq mesh answers" {
	# Connected peers and a zone nameserver used to become host-record=,
	# address=, local=, and server= lines. dnsmasq then answered the zone
	# itself, so mitmproxy dns_request rules never saw the lookup.
	cat >"$STATUS_JSON" <<'JSON'
{
  "dnsServers": [
	{
	  "domains": ["netbird.selfhosted"],
	  "servers": ["100.64.0.1:53"]
	}
  ],
  "peers": {
	"total": 1,
	"connected": 1,
	"details": [
	  {
		"fqdn": "test-proxy-peer.netbird.selfhosted",
		"netbirdIp": "100.79.176.190",
		"status": "Connected"
	  }
	]
  }
}
JSON
	_install_netbird_status

	publish_netbird_dns

	if [[ -f "$NETBIRD_DNS_CONF_PATH" ]]; then
		run grep -E '^(host-record|address|local|server)=' "$NETBIRD_DNS_CONF_PATH"
		assert_failure
	fi
}

@test "publish_netbird_dns clears previously published mesh answers" {
	printf '%s\n' \
		'local=/netbird.selfhosted/' \
		'host-record=peer.netbird.selfhosted,100.64.0.5' \
		'address=/peer.netbird.selfhosted/100.64.0.5' \
		'server=/netbird.selfhosted/100.64.0.1' \
		>"$NETBIRD_DNS_CONF_PATH"
	printf '%s\n' '{"peers":{"details":[{"fqdn":"peer.netbird.selfhosted","netbirdIp":"100.64.0.5"}]}}' \
		>"$STATUS_JSON"
	_install_netbird_status

	publish_netbird_dns

	run grep -E '^(host-record|address|local|server)=' "$NETBIRD_DNS_CONF_PATH"
	assert_failure
}

@test "clear_mitmproxy_health_sentinels deletes stale dns.conf and published CA first" {
	MITMPROXY_HOME="$BATS_TEST_TMPDIR/mitm-home"
	MITMPROXY_PUBLIC="$BATS_TEST_TMPDIR/mitm-public"
	mkdir -p "$MITMPROXY_HOME" "$MITMPROXY_PUBLIC"
	printf 'stale\n' >"$MITMPROXY_HOME/dns.conf"
	printf 'old-ca\n' >"$MITMPROXY_PUBLIC/mitmproxy-ca-cert.pem"

	clear_mitmproxy_health_sentinels

	[[ ! -e "$MITMPROXY_HOME/dns.conf" ]]
	[[ ! -e "$MITMPROXY_PUBLIC/mitmproxy-ca-cert.pem" ]]
}

@test "ensure_mitmweb_password persists a generated password" {
	MITMPROXY_HOME="$BATS_TEST_TMPDIR/mitm-home"
	MITMPROXY_WEB_PASSWORD_FILE="$MITMPROXY_HOME/web_password"
	mkdir -p "$MITMPROXY_HOME"

	ensure_mitmweb_password >/dev/null
	local pw
	pw=$(cat "$MITMPROXY_WEB_PASSWORD_FILE")
	[[ ${#pw} -ge 16 ]]
	ensure_mitmweb_password >/dev/null
	[[ "$(cat "$MITMPROXY_WEB_PASSWORD_FILE")" == "$pw" ]]
}

@test "install_upstream_ca_bundles copies PEMs into the trust store" {
	UPSTREAM_CA_DIR="$BATS_TEST_TMPDIR/upstream-ca"
	UPSTREAM_CA_INSTALL_DIR="$BATS_TEST_TMPDIR/ca-certificates"
	UPSTREAM_CA_CERTIFI_BUNDLE="$BATS_TEST_TMPDIR/certifi.pem"
	mkdir -p "$UPSTREAM_CA_DIR"
	printf '%s\n' '-----BEGIN CERTIFICATE-----' 'ABC' '-----END CERTIFICATE-----' \
		>"$UPSTREAM_CA_DIR/000-company.crt"
	: >"$UPSTREAM_CA_CERTIFI_BUNDLE"

	install_upstream_ca_bundles

	[[ -f "$UPSTREAM_CA_INSTALL_DIR/000-company.crt" ]]
	run grep -F 'BEGIN CERTIFICATE' "$UPSTREAM_CA_CERTIFI_BUNDLE"
	assert_success
}

@test "lockdown_wt0_ingress default-denies new INPUT on wt0" {
	local log="$BATS_TEST_TMPDIR/iptables.log"
	: >"$log"
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/iptables" <<EOF
#!/bin/sh
echo "\$(basename "\$0") \$*" >>"$log"
case "\$*" in
	*-C*) exit 1 ;;
esac
exit 0
EOF
	cp "$BATS_TEST_TMPDIR/bin/iptables" "$BATS_TEST_TMPDIR/bin/ip6tables"
	# unstub runs every program left in the mock bin. The function no longer
	# calls ip; this stub only has to exit 0 so teardown is quiet.
	cat >"$BATS_TEST_TMPDIR/bin/ip" <<'EOF'
#!/bin/sh
exit 0
EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/iptables" "$BATS_TEST_TMPDIR/bin/ip6tables" "$BATS_TEST_TMPDIR/bin/ip"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" lockdown_wt0_ingress wt0

	run grep -F 'INPUT -i wt0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT' "$log"
	assert_success
	run grep -F 'INPUT -i wt0 -j DROP' "$log"
	assert_success
	run grep -F 'FORWARD -i wt0 -j DROP' "$log"
	assert_success
	run grep -F 'mangle -I PREROUTING 1 -i wt0 -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP' "$log"
	assert_success
	run grep -F 'ip6tables -t mangle -I PREROUTING 1 -i wt0 -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP' "$log"
	assert_success
	run grep -F 'ip6tables -I INPUT -i wt0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT' "$log"
	assert_success
}

@test "lockdown_wt0_ingress fails when ip6tables is missing" {
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/iptables" <<'EOF'
#!/bin/sh
exit 0
EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/iptables"

	# /usr/sbin is omitted: that is where the real ip6tables lives, and this
	# case is "the binary is not installed". /usr/bin stays so bats can mktemp.
	PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin" run lockdown_wt0_ingress wt0
	assert_failure
}

@test "lockdown_wt0_ingress fails when an insert fails" {
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/iptables" <<'EOF'
#!/bin/sh
case "$*" in
	-C\ INPUT*|*-C\ INPUT*) exit 1 ;;
	-I\ INPUT*|*-I\ INPUT*) exit 1 ;;
esac
exit 0
EOF
	cat >"$BATS_TEST_TMPDIR/bin/ip6tables" <<'EOF'
#!/bin/sh
exit 0
EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/iptables" "$BATS_TEST_TMPDIR/bin/ip6tables"

	PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin" run lockdown_wt0_ingress wt0
	assert_failure
}

@test "a failed wt0 lockdown does not start mesh supervisors" {
	lockdown_wt0_ingress() { return 1; }
	start_mesh_supervisors() { echo supervised; }
	supervise_netbird_daemon() { echo supervised-daemon; }
	supervise_netbird_dns_publish() { echo supervised-dns; }
	export NB_SETUP_KEY="setup-key"

	run maybe_start_netbird_mesh

	assert_success
	assert_output --partial "lockdown failed"
	refute_output --partial "supervised"
}

@test "lockdown failure from start_netbird does not start mesh supervisors" {
	lockdown_wt0_ingress() { return 0; }
	start_netbird() { return 2; }
	netbird_prepare_enroll_credentials() { return 0; }
	start_mesh_supervisors() { echo supervised; }
	supervise_netbird_daemon() { echo supervised-daemon; }
	supervise_netbird_dns_publish() { echo supervised-dns; }
	export NB_SETUP_KEY="setup-key"

	run maybe_start_netbird_mesh

	assert_success
	assert_output --partial "lockdown failed"
	refute_output --partial "supervised"
}

@test "enrollment failure still starts mesh supervisors" {
	lockdown_wt0_ingress() { return 0; }
	start_netbird() { return 1; }
	netbird_prepare_enroll_credentials() { return 0; }
	start_mesh_supervisors() { echo supervised; }
	supervise_netbird_daemon() { echo supervised-daemon; }
	supervise_netbird_dns_publish() { echo supervised-dns; }
	export NB_SETUP_KEY="setup-key"

	run maybe_start_netbird_mesh

	assert_success
	assert_output --partial "supervised"
	assert_output --partial "enrollment failed"
}

@test "mitmproxy_child_args points the resolver at the pinned NetBird DNS" {
	export NETBIRD_DNS_RESOLVER_ADDRESS="127.0.0.1:53"

	run mitmproxy_child_args "secret" mitmweb --mode wireguard --set web_password=mitmproxy

	assert_success
	assert_line "--set"
	assert_line "web_password=secret"
	assert_line "dns_name_servers=127.0.0.1"
}

@test "netbird_require_dns_resolver_address accepts IPv4 port 53" {
	export NETBIRD_DNS_RESOLVER_ADDRESS="127.0.0.1:53"
	netbird_require_dns_resolver_address
	[[ "$NETBIRD_DNS_RESOLVER_ADDRESS" == "127.0.0.1:53" ]]

	# NetBird 0.72.4 rejects a bare address. A missing port is pinned to 53
	# so enrollment and mitmproxy agree.
	export NETBIRD_DNS_RESOLVER_ADDRESS="10.0.0.53"
	netbird_require_dns_resolver_address
	[[ "$NETBIRD_DNS_RESOLVER_ADDRESS" == "10.0.0.53:53" ]]
}

@test "netbird_require_dns_resolver_address rejects a non-53 port" {
	export NETBIRD_DNS_RESOLVER_ADDRESS="127.0.0.1:5053"
	run netbird_require_dns_resolver_address
	assert_failure
	assert_output --partial "port 53"
}

@test "netbird_require_dns_resolver_address rejects IPv6" {
	export NETBIRD_DNS_RESOLVER_ADDRESS="::1"
	run netbird_require_dns_resolver_address
	assert_failure
	assert_output --partial "IPv4"

	export NETBIRD_DNS_RESOLVER_ADDRESS="[::1]:53"
	run netbird_require_dns_resolver_address
	assert_failure
}

@test "main exits before the proxy when the resolver address is rejected" {
	export NETBIRD_DNS_RESOLVER_ADDRESS="127.0.0.1:5053"
	clear_mitmproxy_health_sentinels() { echo cleared; }
	publish_netbird_dns() { echo published; }
	install_upstream_ca_bundles() { return 0; }
	publish_mitmproxy_ca_loop() { echo ca-loop; }
	ensure_mitmweb_password() { echo secret; }
	maybe_start_netbird_mesh() { echo mesh-started; }
	docker-entrypoint.sh() { echo proxy-started; }
	netbird_shutdown() { echo shutdown; }

	run main

	assert_failure
	assert_output --partial "port 53"
	refute_output --partial "cleared"
	refute_output --partial "proxy-started"
}

@test "a new wt0 packet to 8081 is dropped after NetBird's filter ACCEPT" {
	# NetBird 0.72 inserts `-I INPUT 1 -i wt0 -j ACCEPT` once the filter table
	# exists. The filter DROP stays below that ACCEPT. mangle PREROUTING still
	# drops the new connection; an established reply is not dropped.
	local state="$BATS_TEST_TMPDIR/wt0-rules.json"
	local bin="$BATS_TEST_TMPDIR/wt0-bin"
	local helper="$BATS_TEST_DIRNAME/wt0_rules.py"
	rm -f "$state"
	mkdir -p "$bin"
	cat >"$bin/iptables" <<EOF
#!/bin/sh
exec python3 "$helper" iptables "\$@"
EOF
	cp "$bin/iptables" "$bin/ip6tables"
	chmod +x "$bin/iptables" "$bin/ip6tables"
	export WT0_RULES_STATE="$state"
	PATH="$bin:$PATH" lockdown_wt0_ingress wt0
	PATH="$bin:$PATH" iptables -I INPUT 1 -i wt0 -j ACCEPT
	PATH="$bin:$PATH" iptables -I FORWARD 1 -i wt0 -j ACCEPT
	PATH="$bin:$PATH" lockdown_wt0_ingress wt0

	run python3 "$helper" first-input
	assert_success
	assert_output "ACCEPT -"
	run python3 "$helper" verdict NEW
	assert_success
	assert_output "DROP"
	run python3 "$helper" verdict ESTABLISHED
	assert_success
	assert_output "ACCEPT"
}

@test "a mesh peer cannot connect to 8081" {
	if ! sudo -n true 2>/dev/null; then
		skip "needs passwordless sudo to build a wt0 peer namespace"
	fi
	local script="$BATS_TEST_TMPDIR/wt0-peer.sh"
	local init="$SCT_TEMPLATEDIR/devcontainer/sandcat/scripts/mitmproxy-init.sh"
	local lifecycle="$SCT_TEMPLATEDIR/devcontainer/sandcat/scripts/netbird-peer-lifecycle.sh"
	local id
	id=$(basename "$BATS_TEST_TMPDIR" | tr -cd 'a-zA-Z0-9' | tail -c 8)
	cat >"$script" <<EOF
#!/bin/bash
set -euo pipefail
proxy_ns="scp${id}"
peer_ns="sce${id}"
init="$init"
lifecycle="$lifecycle"
cleanup() {
	ip netns pids "\$proxy_ns" 2>/dev/null | xargs -r kill 2>/dev/null || true
	ip netns pids "\$peer_ns" 2>/dev/null | xargs -r kill 2>/dev/null || true
	ip netns del "\$proxy_ns" 2>/dev/null || true
	ip netns del "\$peer_ns" 2>/dev/null || true
}
trap cleanup EXIT
ip netns add "\$proxy_ns"
ip netns add "\$peer_ns"
ip link add "p${id}a" type veth peer name "p${id}b"
ip link set "p${id}a" netns "\$proxy_ns"
ip link set "p${id}b" netns "\$peer_ns"
ip netns exec "\$proxy_ns" ip link set "p${id}a" name wt0
ip netns exec "\$proxy_ns" ip addr add 100.64.0.1/24 dev wt0
ip netns exec "\$proxy_ns" ip link set wt0 up
ip netns exec "\$proxy_ns" ip link set lo up
ip netns exec "\$peer_ns" ip addr add 100.64.0.2/24 dev "p${id}b"
ip netns exec "\$peer_ns" ip link set "p${id}b" up
ip netns exec "\$peer_ns" ip link set lo up

ip netns exec "\$proxy_ns" python3 -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("100.64.0.1", 8081))
s.listen(1)
print("listen-8081", flush=True)
s.settimeout(20)
while True:
    try:
        c, _ = s.accept()
        c.close()
    except OSError:
        break
' &
ip netns exec "\$peer_ns" python3 -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("100.64.0.2", 9090))
s.listen(1)
print("listen-9090", flush=True)
s.settimeout(20)
while True:
    try:
        c, _ = s.accept()
        c.close()
    except OSError:
        break
' &
ready=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
	if ip netns exec "\$proxy_ns" python3 -c 'import socket; socket.create_connection(("100.64.0.1", 8081), 0.2).close()' 2>/dev/null; then
		ready=1
		break
	fi
	sleep 0.1
done
if [[ "\$ready" -ne 1 ]]; then
	echo "8081 was not accepting before the firewall rules" >&2
	exit 1
fi

ip netns exec "\$proxy_ns" env NB_PEER_NAME=test-proxy NETBIRD_PEER_LIFECYCLE_PATH="\$lifecycle" \
	bash -c 'source "\$1"; lockdown_wt0_ingress wt0' _ "\$init"
ip netns exec "\$proxy_ns" iptables -I INPUT 1 -i wt0 -j ACCEPT
ip netns exec "\$proxy_ns" iptables -I FORWARD 1 -i wt0 -j ACCEPT
ip netns exec "\$proxy_ns" env NB_PEER_NAME=test-proxy NETBIRD_PEER_LIFECYCLE_PATH="\$lifecycle" \
	bash -c 'source "\$1"; lockdown_wt0_ingress wt0' _ "\$init"

ip netns exec "\$peer_ns" python3 -c '
import socket, sys
try:
    socket.create_connection(("100.64.0.1", 8081), timeout=1)
except TimeoutError:
    sys.exit(0)
except OSError as exc:
    print(f"expected a timeout, got {exc}", file=sys.stderr)
    sys.exit(1)
print("peer connected to 8081", file=sys.stderr)
sys.exit(1)
'
ip netns exec "\$proxy_ns" python3 -c 'import socket; socket.create_connection(("100.64.0.2", 9090), 2).close()'
EOF
	chmod +x "$script"
	run sudo -n env PATH="/usr/sbin:/usr/bin:/bin:${PATH}" bash "$script"
	assert_success
}
