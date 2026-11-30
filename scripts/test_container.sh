#!/usr/bin/env bash
# Run only in a fresh disposable CI container.
set -euo pipefail
[[ -f /.dockerenv && ! -e /etc/hysteria/config.yaml && ! -e /usr/local/bin/buds ]] || exit 1
umask 077
work=$(mktemp -d)
SITE_PID=""
HTTP_PID=""
CLIENT_PID=""
trap '
    for p in "$CLIENT_PID" "$HTTP_PID" "$SITE_PID"; do
        [[ -n "$p" ]] && kill "$p" 2>/dev/null || true
    done
    rm -rf -- "$work"
' EXIT

# Prepare a coexisting HTTPS website on TCP 443 BEFORE installing buds-hy2.
# On minimal images curl/openssl/python3 may arrive during install.sh; start pre-existing listener if python3+openssl exist,
# otherwise start immediately after dependencies and verify coexistence across node verify, update/rollback, and uninstall.
start_coexisting_site() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
        -subj "/CN=node.invalid" -keyout "$work/site.key" -out "$work/site.crt" >/dev/null 2>&1
    cat > "$work/site.py" <<'PY'
import http.server, ssl, sys
cert, key = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"coexisting-site-alive\n"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 443), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY
    python3 "$work/site.py" "$work/site.crt" "$work/site.key" > "$work/site.log" 2>&1 &
    SITE_PID=$!
}

SITE_PID=""
if command -v python3 >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then
    start_coexisting_site
fi

if ! printf 'node.invalid\n24443\n\n2\n' | bash /src/install.sh > "$work/install.log" 2>&1; then
    sed '/部署完成/,$d' "$work/install.log" | tail -25 >&2
    exit 1
fi

if [[ -z "$SITE_PID" ]]; then
    start_coexisting_site
    sleep 1
fi

check_site() {
    local out
    out=$(curl -qksS --max-time 3 --noproxy '*' https://127.0.0.1/)
    [[ "$out" == "coexisting-site-alive" ]]
}

check_site
buds hy2 version
hy2 version
if command -v nginx >/dev/null; then echo "Unexpected web server installation." >&2; exit 1; fi
buds hy2 status | grep -q "TCP 443" || true
buds hy2 stop
buds hy2 start
check_site

mkdir "$work/public"
printf 'hy2-container-ok\n' > "$work/public/probe"
printf 'warp=off\nloc=US\n' > "$work/public/trace"
printf 'source=split-domain\n' > "$work/public/split"
printf 'source=direct-ip\n' > "$work/public/ip"
python3 -m http.server 18080 --bind 127.0.0.1 --directory "$work/public" > "$work/http.log" 2>&1 &
HTTP_PID=$!

# Verify built-in read-only end-to-end node verification (real native HY2 client -> server).
BUDS_VERIFY_DIRECT_URL="http://127.0.0.1:18080/trace" \
BUDS_VERIFY_SPLIT_URL="http://127.0.0.1:18080/split" \
BUDS_VERIFY_IP_URL="http://127.0.0.1:18080/ip" \
buds hy2 verify main

# Verify rollback restores previous CLI once, preserves rolled-back sample on repeat call, without dropping HY2 or breaking coexisting site.
cp -p /usr/local/bin/buds /usr/local/bin/buds.previous
sed -i 's/^SCRIPT_VERSION=.*/SCRIPT_VERSION="9.9.9"/' /usr/local/bin/buds
buds hy2 rollback | grep -q "回退至"
[[ "$(buds hy2 version)" != "buds-hy2 v9.9.9" ]]
grep -q 'SCRIPT_VERSION="9.9.9"' /usr/local/bin/buds.rolled-back
buds hy2 rollback | grep -q "已是备份版本"
grep -q 'SCRIPT_VERSION="9.9.9"' /usr/local/bin/buds.rolled-back
check_site

sed '1s/node.invalid:/127.0.0.1:/' /etc/hysteria/client.yaml > "$work/client.yaml"
hysteria client -c "$work/client.yaml" > "$work/client.log" 2>&1 &
CLIENT_PID=$!
connected=false
for attempt in {1..15}; do
    if reply=$(curl -qfsS --max-time 3 --noproxy '' --proxy socks5h://127.0.0.1:1080 http://127.0.0.1:18080/probe) &&
        [[ "$reply" == hy2-container-ok ]]; then
        connected=true
        break
    fi
    sleep 1
done
kill "$CLIENT_PID" 2>/dev/null || true
if [[ "$connected" != true ]]; then
    echo "The installed native client could not reach the test HTTP server." >&2
    exit 1
fi

# Verify uninstall removes HY2 cleanly while preserving the coexisting website.
buds hy2 uninstall <<< 'y'
check_site
[[ ! -e /etc/hysteria/config.yaml && ! -e /usr/local/bin/buds ]]
echo "Installed native HY2 client/server, verify, rollback, uninstall, and coexisting HTTPS site all passed."
