#!/usr/bin/env bats
# dnsmasq actually forwards the mesh zone to mitmproxy's WireGuard DNS address
# and leaves every other name on the normal upstream.

setup() {
	load test_helper
	if [[ -x /usr/sbin/dnsmasq ]]; then
		export PATH="/usr/sbin:${PATH}"
	fi
	DNS_CONF="$BATS_TEST_TMPDIR/dns.conf"
	DNSMASQ_OUT="$BATS_TEST_TMPDIR/dnsmasq.conf"
	PIDS="$BATS_TEST_TMPDIR/pids"
	: >"$PIDS"
	unset NETBIRD_DNS_DOMAIN MITMPROXY_WG_DNS
}

teardown() {
	local pid
	if [[ -f "${PIDS:-}" ]]; then
		while read -r pid; do
			[[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
		done <"$PIDS"
	fi
	unstub_all
}

_start() {
	"$@" &
	echo $! >>"$PIDS"
}

@test "a mesh name resolves through dnsmasq and a public name does not" {
	command -v dnsmasq >/dev/null || skip "dnsmasq is not installed"
	command -v python3 >/dev/null || skip "python3 is not installed"

	# 10.0.0.53 is mitmproxy's WireGuard DNS. This host cannot own that
	# address, so the test points the same server= line at a local stub and
	# the unit test checks the default is 10.0.0.53.
	local mesh_stub="$BATS_TEST_TMPDIR/mesh_stub.py"
	cat >"$mesh_stub" <<'PY'
import socket, sys

def name_at(data, off):
    labels = []
    while data[off] != 0:
        n = data[off]
        off += 1
        labels.append(data[off:off + n].decode())
        off += n
    return ".".join(labels), off + 1

def encode(name):
    out = b""
    for label in name.split("."):
        out += bytes([len(label)]) + label.encode()
    return out + b"\x00"

bind_ip, bind_port, answers = sys.argv[1], int(sys.argv[2]), {}
for item in sys.argv[3:]:
    host, ip = item.split("=", 1)
    answers[host] = ip

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind((bind_ip, bind_port))
while True:
    data, addr = sock.recvfrom(512)
    qname, qend = name_at(data, 12)
    tid = data[:2]
    if qname not in answers:
        # NXDOMAIN, copy the question.
        sock.sendto(tid + b"\x81\x83" + data[4:6] + b"\x00\x00\x00\x00\x00\x00" + data[12:qend + 4], addr)
        continue
    ip = answers[qname]
    rdata = bytes(int(p) for p in ip.split("."))
    answer = b"\xc0\x0c" + b"\x00\x01\x00\x01" + b"\x00\x00\x00\x3c" + b"\x00\x04" + rdata
    header = tid + b"\x81\x80" + data[4:6] + b"\x00\x01" + b"\x00\x00\x00\x00"
    sock.sendto(header + data[12:qend + 4] + answer, addr)
PY

	# Mesh resolver answers only the mesh name. Upstream would answer that
	# same name with a different address if dnsmasq failed to split the zone.
	# High ports: GitHub runners cannot bind port 53. The generated line is
	# still server=/netbird.selfhosted/127.0.0.2; dnsmasq's #port suffix is
	# added only for this unprivileged process.
	local mesh_port=15353 upstream_port=15354 listen_port=15355
	_start python3 "$mesh_stub" 127.0.0.2 "$mesh_port" \
		"proxy-peer.netbird.selfhosted=100.79.0.10"
	_start python3 "$mesh_stub" 127.0.0.3 "$upstream_port" \
		"proxy-peer.netbird.selfhosted=203.0.113.9" \
		"example.com=9.9.9.9"
	python3 - "$mesh_port" "$upstream_port" <<'PY'
import socket, sys, time
mesh_port, upstream_port = int(sys.argv[1]), int(sys.argv[2])
def probe(ip, port):
    msg = b"\x00\x11\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(0.2)
    s.sendto(msg, (ip, port))
    s.recvfrom(512)
for ip, port in (("127.0.0.2", mesh_port), ("127.0.0.3", upstream_port)):
    last = None
    for _ in range(25):
        try:
            probe(ip, port)
            break
        except OSError as exc:
            last = exc
            time.sleep(0.05)
    else:
        raise SystemExit(f"{ip}:{port} did not answer: {last}")
PY

	printf '127.0.0.3\n' >"$DNS_CONF"
	export NETBIRD_DNS_DOMAIN="netbird.selfhosted"
	export MITMPROXY_WG_DNS="127.0.0.2"
	write_dnsmasq_conf "$DNS_CONF" "$DNSMASQ_OUT"
	run grep -F 'server=/netbird.selfhosted/127.0.0.2' "$DNSMASQ_OUT"
	assert_success
	sed -i \
		-e "s|server=/netbird.selfhosted/127.0.0.2|server=/netbird.selfhosted/127.0.0.2#${mesh_port}|" \
		-e "s|server=127.0.0.3|server=127.0.0.3#${upstream_port}|" \
		"$DNSMASQ_OUT"
	printf 'port=%s\n' "$listen_port" >>"$DNSMASQ_OUT"

	_start dnsmasq --conf-file="$DNSMASQ_OUT" --keep-in-foreground --pid-file="$BATS_TEST_TMPDIR/dnsmasq.pid"
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		python3 -c 'import socket,sys; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(0.2); s.sendto(b"\x00\x01\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01", ("127.0.0.1", int(sys.argv[1]))); s.recvfrom(512)' "$listen_port" \
			&& break
		sleep 0.1
	done

	run python3 - "$listen_port" <<'PY'
import socket, sys

def query(server, port, name):
    msg = b"\x00\x02\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"
    for label in name.split("."):
        msg += bytes([len(label)]) + label.encode()
    msg += b"\x00\x00\x01\x00\x01"
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(2)
    sock.sendto(msg, (server, port))
    data, _ = sock.recvfrom(512)
    # Last four bytes of an A answer are the address. NXDOMAIN has no answer.
    ancount = int.from_bytes(data[6:8], "big")
    if ancount == 0:
        return "NXDOMAIN"
    return ".".join(str(b) for b in data[-4:])

port = int(sys.argv[1])
mesh = query("127.0.0.1", port, "proxy-peer.netbird.selfhosted")
public = query("127.0.0.1", port, "example.com")
if mesh != "100.79.0.10":
    raise SystemExit(f"mesh name resolved to {mesh}, want 100.79.0.10")
if public != "9.9.9.9":
    raise SystemExit(f"example.com resolved to {public}, want 9.9.9.9")
print("ok")
PY
	assert_success
	assert_output "ok"
}
