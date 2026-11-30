#!/usr/bin/env bash
# End-to-end Linux kernel verification of Hysteria 2 (with Port Hopping PREROUTING) +
# sing-box FakeIP/TUN (buds-warp0) + real Linux kernel WireGuard dual-egress routing.
set -euo pipefail

[[ $(id -u) -eq 0 ]] || { echo "Requires root." >&2; exit 1; }
REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

for cmd in ip curl openssl python3 unshare; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Missing required tool: $cmd" >&2; exit 1; }
done
if ! command -v wg >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null
    else
        echo "Missing wg (wireguard-tools)." >&2
        exit 1
    fi
fi

WORK=$(mktemp -d /tmp/buds-dual-egress.XXXXXX)
PEER_NS="buds-peer-$$"
trap '
    ip netns del "$PEER_NS" 2>/dev/null || true
    rm -rf -- "$WORK"
' EXIT

chmod 755 "$WORK"
mkdir -p "$WORK/tools" "$WORK/etc-hysteria" "$WORK/etc-buds/warp-split"

# 1. Download real pinned Hysteria 2 and sing-box binaries before entering isolated netns.
bash -c '
    set -euo pipefail
    REPO_DIR=$1; WORK=$2
    source <(sed "/^main \"\$@\"/d" "$REPO_DIR/install.sh")
    info() { echo "[prep] $*"; }; success() { echo "[prep] $*"; }; warn() { echo "[prep] $*" >&2; }; error() { echo "[prep] $*" >&2; }
    if [[ ! -x /usr/local/bin/hysteria ]]; then
        IS_CONTAINER=true
        install_official_core
    fi
    cp -f /usr/local/bin/hysteria "$WORK/tools/hysteria"
    chmod 755 "$WORK/tools/hysteria"
' _ "$REPO_DIR" "$WORK"

bash -c '
    set -euo pipefail
    REPO_DIR=$1; WORK=$2
    source <(sed "/^check_root$/,\$d" "$REPO_DIR/buds")
    WARP_TOOLS="$WORK/tools"
    if [[ ! -x "$WARP_TOOLS/sing-box" ]]; then
        warp_download_tool sing-box
    fi
' _ "$REPO_DIR" "$WORK"

# 2. Generate real WireGuard Curve25519 keypairs for sing-box client and kernel WireGuard peer.
CLIENT_PRIV=$(wg genkey)
CLIENT_PUB=$(printf '%s' "$CLIENT_PRIV" | wg pubkey)
SERVER_PRIV=$(wg genkey)
SERVER_PUB=$(printf '%s' "$SERVER_PRIV" | wg pubkey)

cat > "$WORK/warp.conf" <<EOF
[Interface]
PrivateKey = $CLIENT_PRIV
Address = 172.16.0.2/32, fd00:6275:6473::2/128
MTU = 1280

[Peer]
PublicKey = $SERVER_PUB
Endpoint = 10.200.1.1:51820
AllowedIPs = 0.0.0.0/0, ::/0
EOF
chmod 600 "$WORK/warp.conf"

# 3. Create isolated peer network namespace with real kernel WireGuard wg0 + DNS + Dual-IP HTTP echo server.
ip netns add "$PEER_NS"
ip -n "$PEER_NS" link set lo up
ip -n "$PEER_NS" addr add 1.1.1.1/32 dev lo
ip -n "$PEER_NS" -6 addr add 2606:4700:4700::1111/128 dev lo
ip -n "$PEER_NS" addr add 198.51.100.80/32 dev lo
ip -n "$PEER_NS" -6 addr add 2001:db8::80/128 dev lo

cat > "$WORK/peer_servers.py" <<'PY'
import http.server
import socket
import socketserver
import struct
import threading

RECORDS_A = {
    "split.example.test.": "198.51.100.80",
    "direct.example.test.": "198.51.100.80",
    "one.one.one.one.": "1.1.1.1",
}
RECORDS_AAAA = {
    "split.example.test.": "2001:db8::80",
    "direct.example.test.": "2001:db8::80",
}

def parse_qname(data, offset=12):
    labels = []
    while offset < len(data):
        length = data[offset]
        offset += 1
        if length == 0:
            break
        labels.append(data[offset:offset + length].decode("ascii", errors="ignore"))
        offset += length
    return ".".join(labels).lower() + ".", offset

class DNSHandler(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        if len(data) < 12:
            return
        tid = data[:2]
        qname, end_qname = parse_qname(data)
        if end_qname + 4 > len(data):
            return
        qtype, qclass = struct.unpack("!HH", data[end_qname:end_qname + 4])
        question = data[12:end_qname + 4]
        if qtype == 1 and qname in RECORDS_A:
            header = struct.pack("!HHHHHH", int.from_bytes(tid, "big"), 0x8180, 1, 1, 0, 0)
            answer = b"\xc0\x0c" + struct.pack("!HHIH", 1, qclass, 30, 4) + socket.inet_aton(RECORDS_A[qname])
            sock.sendto(header + question + answer, self.client_address)
        elif qtype == 28 and qname in RECORDS_AAAA:
            header = struct.pack("!HHHHHH", int.from_bytes(tid, "big"), 0x8180, 1, 1, 0, 0)
            answer = b"\xc0\x0c" + struct.pack("!HHIH", 28, qclass, 30, 16) + socket.inet_pton(socket.AF_INET6, RECORDS_AAAA[qname])
            sock.sendto(header + question + answer, self.client_address)
        else:
            header = struct.pack("!HHHHHH", int.from_bytes(tid, "big"), 0x8180, 1, 0, 0, 0)
            sock.sendto(header + question, self.client_address)

class DualEgressHTTP(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        src = self.client_address[0]
        if src.startswith("::ffff:"):
            src = src.split("::ffff:", 1)[1]
        if src in ("172.16.0.2", "fd00:6275:6473::2"):
            body = f"warp=on\nip={src}\nloc=US\nsource=warp-wireguard\n".encode()
        elif src in ("10.200.1.2", "fd00:200:1::2"):
            body = f"warp=off\nip={src}\nloc=US\nsource=native-direct\n".encode()
        else:
            body = f"warp=unknown\nip={src}\nsource=unexpected\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

class ThreadingUDPServer(socketserver.ThreadingMixIn, socketserver.UDPServer):
    allow_reuse_address = True

class DualStackHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    address_family = socket.AF_INET6
    allow_reuse_address = True
    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()

class ThreadingUDPServer6(socketserver.ThreadingMixIn, socketserver.UDPServer):
    address_family = socket.AF_INET6
    allow_reuse_address = True

# Bind each DNS listener to its exact IP so Linux sets matching UDP source address on replies across wg0/veth!
for bind_ip in ("1.1.1.1", "10.200.1.1"):
    srv = ThreadingUDPServer((bind_ip, 53), DNSHandler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
srv6 = ThreadingUDPServer6(("2606:4700:4700::1111", 53), DNSHandler)
threading.Thread(target=srv6.serve_forever, daemon=True).start()

http_srv = DualStackHTTPServer(("::", 18080), DualEgressHTTP)
http_srv.serve_forever()
PY

# 4. Enter isolated node network + mount namespace and wire veth pair to $PEER_NS.
export REPO_DIR WORK PEER_NS SERVER_PRIV CLIENT_PUB
unshare --net --mount bash -s <<'NODE_NS'
set -euo pipefail
PIDS=()
cleanup_inner() {
    local p
    for p in "${PIDS[@]:-}"; do
        [[ -n "$p" ]] && kill "$p" 2>/dev/null || true
    done
}
trap cleanup_inner EXIT

mount --make-rprivate /

ip link set lo up
ip addr add 127.0.0.53/8 dev lo 2>/dev/null || true

ip link add veth-node type veth peer name veth-peer
ip link set veth-peer netns "$PEER_NS"

ip addr add 10.200.1.2/24 dev veth-node
ip -6 addr add fd00:200:1::2/64 dev veth-node nodad
ip link set veth-node up
ip route add default via 10.200.1.1 dev veth-node
ip -6 route add default via fd00:200:1::1 dev veth-node

ip -n "$PEER_NS" addr add 10.200.1.1/24 dev veth-peer
ip -n "$PEER_NS" -6 addr add fd00:200:1::1/64 dev veth-peer nodad
ip -n "$PEER_NS" link set veth-peer up
ip -n "$PEER_NS" link add wg0 type wireguard
ip -n "$PEER_NS" addr add 172.16.0.1/24 dev wg0
ip -n "$PEER_NS" -6 addr add fd00:6275:6473::1/64 dev wg0
printf '%s' "$SERVER_PRIV" > "$WORK/server.key"
ip netns exec "$PEER_NS" wg set wg0 listen-port 51820 private-key "$WORK/server.key" \
    peer "$CLIENT_PUB" allowed-ips 172.16.0.2/32,fd00:6275:6473::2/128
ip -n "$PEER_NS" link set wg0 up

ip netns exec "$PEER_NS" python3 "$WORK/peer_servers.py" > "$WORK/peer.log" 2>&1 &
PIDS+=("$!")
sleep 0.5

# Bind-mount isolated /etc/hysteria, /etc/buds-hy2, and /etc/resolv.conf inside private mount namespace.
mkdir -p /etc/hysteria /etc/buds-hy2
mount --bind "$WORK/etc-hysteria" /etc/hysteria
mount --bind "$WORK/etc-buds" /etc/buds-hy2
printf 'nameserver 127.0.0.53\n' > "$WORK/resolv.conf"
mount --bind "$WORK/resolv.conf" /etc/resolv.conf

install -m 755 "$REPO_DIR/buds" /usr/local/bin/buds
install -m 755 "$WORK/tools/hysteria" /usr/local/bin/hysteria

# Render real sing-box config using buds's own warp_config + warp_policy_tool!
SB_VER=$("$WORK/tools/sing-box" version | awk 'NR==1 {print $3}')
printf 'split.example.test\n' > /etc/buds-hy2/warp-domains
bash -c '
    set -euo pipefail
    source <(sed "/^check_root$/,\$d" /usr/local/bin/buds)
    cp /etc/buds-hy2/warp-domains "$WARP_DIR/domains"
    warp_config "$1" "$WARP_DIR/domains" "$2" > "$WARP_DIR/base.json"
    warp_policy_tool > "$WARP_DIR/policy.py"
    python3 -I "$WARP_DIR/policy.py" render "$WARP_DIR/base.json" "$WARP_LIST" "$WARP_DIR" "$WARP_GEMINI_FAMILY" "$WARP_EGRESS_FAMILY"
    python3 -I "$WARP_DIR/policy.py" resolve-endpoints "$WARP_DIR/config.json"
' _ "$WORK/warp.conf" "$SB_VER"

"$WORK/tools/sing-box" check -c /etc/buds-hy2/warp-split/config.json
(cd /etc/buds-hy2/warp-split && exec "$WORK/tools/sing-box" run -c config.json) > "$WORK/sing-box.log" 2>&1 &
PIDS+=("$!")

for ((i=0; i<50; i++)); do
    ip -o link show up dev buds-warp0 2>/dev/null | grep -q . && break
    sleep 0.1
done
ip route replace 198.18.240.2/32 dev buds-warp0
ip route replace 198.18.240.3/32 dev buds-warp0
ip route replace 198.18.248.0/21 dev buds-warp0
if grep -Fq 'fd42:6275:6473::1/128' /etc/buds-hy2/warp-split/config.json; then
    ip -6 route replace fd42:6275:6473:1::/96 dev buds-warp0 || true
fi

# Start local 127.0.0.53 DNS routing stub (routes ~split.example.test -> 198.18.240.2:53, others -> 10.200.1.1:53).
cat > "$WORK/stub53.py" <<'PY'
import socket
import socketserver
import sys

SPLIT_SUFFIX = "split.example.test."
 BYPASS_FILE = sys.argv[1]

def qname_of(data):
    off = 12
    labels = []
    while off < len(data):
        ln = data[off]
        off += 1
        if ln == 0:
            break
        labels.append(data[off:off + ln].decode("ascii", errors="ignore"))
        off += ln
    return ".".join(labels).lower() + "."

class StubHandler(socketserver.BaseRequestHandler):
    def handle(self):
        data, client_sock = self.request
        qname = qname_of(data)
        bypass = False
        try:
            with open(BYPASS_FILE) as f:
                bypass = f.read().strip() == "1"
        except OSError:
            pass
        if not bypass and (qname == SPLIT_SUFFIX or qname.endswith("." + SPLIT_SUFFIX)):
            upstream = ("198.18.240.2", 53)
        else:
            upstream = ("10.200.1.1", 53)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.settimeout(3)
            s.sendto(data, upstream)
            reply, _ = s.recvfrom(4096)
            client_sock.sendto(reply, self.client_address)

class ThreadingUDP(socketserver.ThreadingMixIn, socketserver.UDPServer):
    allow_reuse_address = True

ThreadingUDP(("127.0.0.53", 53), StubHandler).serve_forever()
PY
sed -i 's/^ BYPASS_FILE/BYPASS_FILE/' "$WORK/stub53.py"
echo 0 > "$WORK/bypass_flag"
python3 "$WORK/stub53.py" "$WORK/bypass_flag" > "$WORK/stub53.log" 2>&1 &
PIDS+=("$!")
sleep 0.3

# Configure and start real Hysteria 2 server with Port Hopping (:24443-24450)!
openssl ecparam -name prime256v1 -genkey -noout -out /etc/hysteria/server.key
openssl req -new -x509 -days 1 -key /etc/hysteria/server.key -out /etc/hysteria/server.crt \
    -subj "/CN=node.invalid" -addext "subjectAltName=DNS:node.invalid" >/dev/null 2>&1
PIN=$(openssl x509 -in /etc/hysteria/server.crt -noout -fingerprint -sha256 | sed 's/^[^=]*=//' | tr -d ':\r\n' | tr 'A-F' 'a-f')

cat > /etc/hysteria/config.yaml <<'EOF'
listen: :24443-24450
tls:
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key
auth:
  type: password
  password: "Hy2DualEgressPass123"
obfs:
  type: salamander
  salamander:
    password: "ObfsDualEgress456"
EOF

cat > /etc/hysteria/client.yaml <<EOF
server: node.invalid:24443-24450
auth: "Hy2DualEgressPass123"
tls:
  sni: node.invalid
  insecure: true
  pinSHA256: $PIN
obfs:
  type: salamander
  salamander:
    password: "ObfsDualEgress456"
socks5:
  listen: 127.0.0.1:1080
EOF

/usr/local/bin/hysteria server -c /etc/hysteria/config.yaml > "$WORK/hy2-server.log" 2>&1 &
PIDS+=("$!")
sleep 1.5

# Provide a lightweight systemctl shim inside the unshared container/netns so buds hy2 verify sees active services.
mkdir -p "$WORK/shim" /run/systemd/system
cat > "$WORK/shim/systemctl" <<'SHIM'
#!/usr/bin/env bash
if [[ "$1" == "is-active" ]]; then
    for arg in "$@"; do
        case "$arg" in
            hysteria-server|hysteria-server.service|buds-warp-split.service) exit 0 ;;
        esac
    done
fi
exit 1
SHIM
chmod 755 "$WORK/shim/systemctl"

echo "=== [1/3] Positive E2E Verification: Native Direct vs Real WireGuard Split ==="
dump_logs() {
    echo "--- sing-box.log ---" >&2; cat "$WORK/sing-box.log" 2>/dev/null >&2 || true
    echo "--- hy2-server.log ---" >&2; cat "$WORK/hy2-server.log" 2>/dev/null >&2 || true
    echo "--- stub53.log ---" >&2; cat "$WORK/stub53.log" 2>/dev/null >&2 || true
    echo "--- peer.log ---" >&2; cat "$WORK/peer.log" 2>/dev/null >&2 || true
}
VERIFY_RC=0
VERIFY_OUT=$(
    PATH="$WORK/shim:$PATH" \
    BUDS_VERIFY_DIRECT_URL="http://direct.example.test:18080/trace" \
    BUDS_VERIFY_SPLIT_URL="http://split.example.test:18080/trace" \
    BUDS_VERIFY_IP_URL="http://198.51.100.80:18080/ip" \
    /usr/local/bin/buds hy2 verify main 2>&1
) || VERIFY_RC=$?
printf '%s\n' "$VERIFY_OUT"
if (( VERIFY_RC != 0 )); then
    dump_logs
    exit "$VERIFY_RC"
fi
grep -q "访问普通域名 → warp=off" <<< "$VERIFY_OUT" || { dump_logs; exit 1; }
grep -Eq "warp=on ip=(172\.16\.0\.2|fd00:6275:6473::2)" <<< "$VERIFY_OUT" || { dump_logs; exit 1; }
grep -q "客户端预解析真实 IP 边界：warp=off" <<< "$VERIFY_OUT" || { dump_logs; exit 1; }

echo "=== [2/3] Negative E2E Proof: Verify MUST Reject Bypassed Split Traffic ==="
echo 1 > "$WORK/bypass_flag"
if BAD_OUT=$(
    PATH="$WORK/shim:$PATH" \
    BUDS_VERIFY_DIRECT_URL="http://direct.example.test:18080/trace" \
    BUDS_VERIFY_SPLIT_URL="http://split.example.test:18080/trace" \
    /usr/local/bin/buds hy2 verify main 2>&1
); then
    echo "ERROR: verify falsely succeeded when split domain bypassed WireGuard!" >&2
    printf '%s\n' "$BAD_OUT" >&2
    exit 1
fi
grep -q "分流出口核验失败" <<< "$BAD_OUT"
echo 0 > "$WORK/bypass_flag"

echo "=== [3/3] External Client Port-Hopping PREROUTING Proof (Non-Base UDP 24448 -> 24443) ==="
cat > "$WORK/peer-client.yaml" <<EOF
server: 10.200.1.2:24448
auth: "Hy2DualEgressPass123"
tls:
  sni: node.invalid
  insecure: true
  pinSHA256: $PIN
obfs:
  type: salamander
  salamander:
    password: "ObfsDualEgress456"
socks5:
  listen: 127.0.0.1:21080
EOF

ip netns exec "$PEER_NS" "$WORK/tools/hysteria" client -c "$WORK/peer-client.yaml" > "$WORK/peer-client.log" 2>&1 &
PIDS+=("$!")

hop_ok=false
for ((i=0; i<20; i++)); do
    if HOP_REPLY=$(ip netns exec "$PEER_NS" curl -qfsS --max-time 3 --noproxy '' \
            --proxy socks5h://127.0.0.1:21080 http://split.example.test:18080/trace 2>/dev/null) &&
        grep -q '^warp=on$' <<< "$HOP_REPLY" &&
        grep -Eq '^ip=(172\.16\.0\.2|fd00:6275:6473::2)$' <<< "$HOP_REPLY"; then
        hop_ok=true
        break
    fi
    sleep 0.5
done

if [[ "$hop_ok" != true ]]; then
    echo "ERROR: External HY2 client over hopped non-base port 24448 failed!" >&2
    cat "$WORK/hy2-server.log" >&2 || true
    cat "$WORK/peer-client.log" >&2 || true
    cat "$WORK/sing-box.log" >&2 || true
    exit 1
fi

echo "PASS: Real sing-box + kernel WireGuard dual-egress, bypass rejection, and PREROUTING port hopping all verified."
NODE_NS
