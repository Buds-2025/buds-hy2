"""Targeted HY2 regressions using temporary files and mocked system commands.

Run: python scripts/test_regressions.py (Python 3 and Bash required).
"""
from pathlib import Path
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from types import ModuleType, SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")
OPENSSL = shutil.which("openssl")
if os.name == "nt":
    BASH = str(Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Git/bin/bash.exe")
    OPENSSL = str(Path(BASH).parents[1] / "usr/bin/openssl.exe")


class Regressions(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="buds-hy2-regression-")
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.sandbox = self.directory.as_posix()
        if os.name == "nt":
            self.sandbox = subprocess.check_output(
                [BASH, "-c", 'cygpath -u "$1"', "test", str(self.directory)], text=True
            ).strip()
        self.config = self.directory / "etc/hysteria"
        self.config.mkdir(parents=True)
        (self.directory / "run").mkdir()
        self.sources = {}
        for name in ("buds", "install.sh"):
            source = (ROOT / name).read_text(encoding="utf-8")
            source = source.rsplit('\nmain "$@"', 1)[0] if name == "install.sh" else source.rsplit("\ncheck_root\n", 1)[0]
            # Redirect absolute runtime paths before loading the real function definitions.
            for prefix in ("/etc/", "/usr/local/", "/var/log/", "/run/"):
                source = source.replace(prefix, self.sandbox + prefix)
            self.sources[name] = source

    def shell(self, script, source="buds", expected=0, timeout=15):
        prelude = f"""
set -eo pipefail
SANDBOX={shlex.quote(self.sandbox)}
ACTION_FILE="$SANDBOX/actions"
: > "$ACTION_FILE"
info() {{ :; }}
success() {{ :; }}
warn() {{ echo "WARN: $*"; }}
error() {{ echo "ERROR: $*"; }}
chown() {{ :; }}
setcap() {{ echo "setcap $*" >> "$ACTION_FILE"; }}
systemctl() {{ echo "systemctl $*" >> "$ACTION_FILE"; }}
rc-service() {{ echo "rc-service $*" >> "$ACTION_FILE"; }}
rc-update() {{ echo "rc-update $*" >> "$ACTION_FILE"; }}
openrc-run() {{ :; }}
pkill() {{ echo "pkill $*" >> "$ACTION_FILE"; }}
# MSYS 无法创建符号链接；脚本用 ln -sfn 链接托管单元，这里以硬链接模拟其"同一文件"语义。
ln() {{ if [[ "${{1:-}}" == -sfn ]]; then shift; command ln -f "$@"; else command ln "$@"; fi; }}
killall() {{ echo "killall $*" >> "$ACTION_FILE"; }}
nginx() {{ echo "nginx $*" >> "$ACTION_FILE"; }}
sleep() {{ :; }}
"""
        result = subprocess.run(
            [BASH, "--noprofile", "--norc", "-s"],
            input=self.sources[source] + "\n" + prelude + script,
            text=True, encoding="utf-8", capture_output=True, timeout=timeout,
        )
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result.stdout

    def actions(self):
        return (self.directory / "actions").read_text(encoding="utf-8")

    def test_nodes_menu_dispatches_all_actions_and_requires_matching_delete_confirmation(self):
        edits = [
            ("1\nproxy.example.org\ny", "--domain proxy.example.org"),
            ("2\n3443:3474\ny", "--ports 3443:3474"),
            ("3\nsame\ny", "--public-ports same"),
            ("4\ny", "--auth random --obfs random"),
            ("5\n1", "--auth custom"), ("5\n2", "--obfs custom"),
            ("5\n3\ny", "--auth random"), ("5\n4\ny", "--obfs random"),
            ("6\nhttps://example.org/\ny", "--masquerade https://example.org/"),
            ("7\nself\ny", "--tls self"),
        ]
        entries = ["1", "2\nfailed", "2\ntaken\nwork",
                   "3\n999\n1", "4\n2", "5\n2", "6\n2", "7\n2", "8\n2\ny", "9\n2\ny",
                   "10\n2\n" + "\n\n".join(keys for keys, _ in edits) + "\n\n0",
                   "11\n1\nwrong", "11\n1\nwork", "12", "13", "14", "0"]
        # Each completed action pauses exactly once. Leaving the edit screen returns directly.
        keys = "\n\n".join(entries[:10]) + "\n\n" + entries[10] + "\n" + "\n\n".join(entries[11:])
        out = self.shell(r'''nodes_manage() {
  echo "$*" >> "$ACTION_FILE"
  case "$1" in
    list) echo '节点列表结果' ;;
    names) printf '%s\n' main work ;;
    quick-add) case "$2" in taken) return 3 ;; failed) return 1 ;; esac ;;
  esac
}
renew_test() { echo renew >> "$ACTION_FILE"; }
log() { echo live >> "$ACTION_FILE"; }
uninstall() { echo uninstall >> "$ACTION_FILE"; return 1; }
panel_clear() { echo '<刷新>'; }
panel_pause() { echo "按回车返回$1"; read -r ignored; }
nodes_menu <<'INPUT'
''' + keys + "\nINPUT\n")
        self.assertIn("节点列表结果\n按回车返回A 区\n<刷新>", out)
        self.assertIn("新增未完成", out)
        self.assertIn("已取消删除", out)
        self.assertIn("请从列表中选择一个节点编号", out)
        self.assertEqual([a for a in self.actions().splitlines() if a not in ("names", "detail work", "port-guide work")], [
            "list", "quick-add failed", "quick-add taken", "quick-add work", "link work",
            "link main", "client work", "status work", "log work", "start work", "stop work", "restart work",
            *["edit work " + args for _, args in edits],
            "delete work --yes", "renew", "live", "uninstall",
        ])

    def test_home_lists_both_sections_and_requires_a_letter_before_dispatch(self):
        output = self.shell(r'''check_remote_version() { echo "$SCRIPT_VERSION"; }
nodes_menu() { echo A >> "$ACTION_FILE"; }
warp_menu() { echo B >> "$ACTION_FILE"; }
ports_menu() { echo C >> "$ACTION_FILE"; }
update_script() { echo U >> "$ACTION_FILE"; return 1; }
show_menu <<'INPUT'
1
11
12
8
a
B
c
A
b
C
u
0
INPUT
''')
        self.assertEqual(self.actions().splitlines(), ["A", "B", "C", "A", "B", "C", "U"])
        self.assertEqual(output.count("请先输入 A、B 或 C"), 4)
        nodes = output.split("A 节点管理", 1)[1].split("B WARP 分流管理", 1)[0]
        warp = output.split("B WARP 分流管理", 1)[1].split("C 端口与防火墙", 1)[0]
        ports_sec = output.split("C 端口与防火墙", 1)[1].split("U. 更新脚本", 1)[0]
        for menu, n in ((nodes, 14), (warp, 5), (ports_sec, 6)):
            self.assertEqual(list(map(int, re.findall(r"\b(\d+)\. ", menu))), list(range(1, n + 1)))

    def test_panel_logo_and_numbered_grid_at_different_widths(self):
        import unicodedata
        def cells(line):
            return sum(2 if unicodedata.east_asian_width(char) in ("F", "W") else 1 for char in line)

        for width, columns in ((32, 1), (38, 1), (52, 2), (80, 3), (120, 3)):
            with self.subTest(width=width):
                output = self.shell(f"COLUMNS={width}\nw=$(panel_width)\npanel_logo \"$w\"\necho '---'\nnodes_options \"$w\"\necho '---'\nports_options \"$w\"\n")
                logo, menu, pmenu = output.split("---\n")
                self.assertNotIn("\x1b", output)
                self.assertIn("✧", logo)
                self.assertIn("✦", logo)
                self.assertIn("█▀▀█ █  █ █▀▀▄ █▀▀▀", logo)
                self.assertIn("█  █ █  █ █▀▀█", logo)
                self.assertEqual("High-Performance Protocol Suite" in logo, width >= 52)
                self.assertEqual(len(logo.splitlines()), 10 if width < 38 else 6)
                self.assertLessEqual(max(map(cells, output.splitlines())), width)
                self.assertEqual(len(menu.splitlines()), (14 + columns - 1) // columns)
                self.assertEqual(len(pmenu.splitlines()), (6 + columns - 1) // columns)
                for line in menu.splitlines() + pmenu.splitlines():
                    # Numbers are right-aligned so their periods share a column.
                    ends = [cells(line[:m.end()]) for m in re.finditer(r"\d+\.", line)]
                    self.assertEqual(ends, [4 + i * 26 for i in range(len(ends))])

    def test_update_success_reopens_installed_cli_and_confirmed_uninstall_exits(self):
        self.shell(r'''check_remote_version() { echo "$SCRIPT_VERSION"; }
update_script() { echo updated >> "$ACTION_FILE"; }
mkdir -p "$(dirname "$BUDS_CLI")"
printf '#!/usr/bin/env bash\necho "reopen $1" >> "%s"\n' "$ACTION_FILE" > "$BUDS_CLI"
chmod +x "$BUDS_CLI"
show_menu <<< U
''')
        self.assertEqual(self.actions().splitlines(), ["updated", "reopen hy2"])
        self.shell("uninstall() { echo removed >> \"$ACTION_FILE\"; }\nnodes_menu <<< 14\necho unexpected >> \"$ACTION_FILE\"\n")
        self.assertEqual(self.actions().splitlines(), ["removed"])

    def node_manager(self, primary_public="443"):
        source = (ROOT / "buds").read_text(encoding="utf-8")
        source = source.split("nodes_source() {\n    cat <<'PY'\n", 1)[1].split("\ntry:\n    main()", 1)[0]
        manager = {}
        with patch.object(sys, "argv", ["nodes", str(self.config), "443", primary_public, "proxy.example.com"]):
            with patch.dict(sys.modules, {name: ModuleType(name) for name in ("grp", "pwd")}):
                exec(compile(source, "buds:nodes_source", "exec"), manager)
        return manager

    def test_quick_add_retries_invalid_fields_and_only_asks_for_public_mapping_when_needed(self):
        for public, answers, expected_public in [
            ("443", ["a" * 64 + ".net", "", "0", "32000"], "32000"),
            ("30443", ["https://broken", "proxy.example.com", "32000:32003", "30443", "42000-42003"], "42000-42003"),
        ]:
            with self.subTest(public=public):
                manager = self.node_manager(public)
                manager["UNITS"] = self.directory / "units"
                manager["port_conflicts"] = lambda _: ([], [((int(public), int(public)), "main")])
                manager["check_hopping"] = lambda _: None
                with patch("builtins.input", side_effect=answers) as read:
                    with redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                        saved = manager["quick_add_preferences"]("alpha")
                self.assertEqual(read.call_count, len(answers))
                self.assertEqual(saved.domain, "proxy.example.com")
                self.assertEqual(saved.public_ports, expected_public)
                self.assertEqual((saved.auth, saved.obfs, saved.tls), ("random", "random", None))

    def test_nodes_reserve_the_entire_range_and_reject_unsafe_hopping_versions(self):
        manager = self.node_manager()
        choose_ports = manager["choose_ports"]
        reservations = [((20000, 30002), "first node"), ((30006, 60999), "second node")]
        self.assertEqual(choose_ports("auto:3", reservations), (30003, 30005))
        with self.assertRaisesRegex(ValueError, "second node"):
            choose_ports("30003-30006", reservations)
        with self.assertRaisesRegex(ValueError, "未找到可用端口"):
            choose_ports("auto:4", reservations)
        manager["run"] = lambda *args: SimpleNamespace(stdout="Version:\tv2.12.2\n")
        manager["check_hopping"]((30003, 30003))
        with self.assertRaisesRegex(ValueError, "2.12.3"):
            manager["check_hopping"]((30003, 30005))

    def test_primary_edit_rolls_back_and_preserves_custom_settings_and_stopped_state(self):
        self.node_config(public="443", local="443")
        server = self.config / "config.yaml"
        client = self.config / "client.yaml"
        server.write_text(server.read_text() + '# keep local policy\nacl:\n  inline: ["reject(127.0.0.1)"]\n')
        client.write_text(client.read_text() + 'auth: "test-password"\nobfs:\n  salamander:\n    password: "test-obfs"\n')
        manager = self.node_manager()
        unit = self.directory / "hysteria-server.service"
        unit.write_text("[Service]\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n")
        manager["UNITS"] = self.directory
        changes = []
        def run(*args, **kwargs):
            changes.append(args)
            return SimpleNamespace(stdout="argv[]=/usr/local/bin/hysteria server --config " + str(server) + " ;")
        manager["listeners"] = lambda: []
        manager.update(sync_reserved_ports=lambda **kwargs: changes.append(("reserve", kwargs)), run=run, active=lambda _: True, check_hopping=lambda _: None,
                       port_conflicts=lambda _: ([((45000, 45031), "其他节点")], []),
                       primary_firewall=lambda *args: changes.append((args[0], args[-1])))
        args = SimpleNamespace(tls=None, domain=None, masquerade=None, ports="45000", public_ports=None, auth="random", obfs="random")
        with self.assertRaisesRegex(ValueError, "其他节点"):
            manager["edit_primary"](args)
        args.ports = "41000:41031"
        def start(data):
            changes.append(("start", data["ports"]))
            if data["ports"] != "443":
                raise ValueError("启动验证失败")
        manager["start_node"] = start
        before = [p.read_bytes() for p in (server, client, unit)]
        with patch.object(os, "fchown", create=True), patch.object(os, "fchmod", create=True):
            with self.assertRaisesRegex(ValueError, "启动验证失败"):
                manager["edit_primary"](args)
            self.assertEqual(before, [p.read_bytes() for p in (server, client, unit)])
            self.assertFalse((self.config / ".public_port").exists())
            self.assertIn(("start", "443"), changes)
            self.assertLess(changes.index(("reserve", {"extra": "41000-41031"})), changes.index(("open", "41000-41031")))
            changes.clear()
            manager["active"] = lambda _: False
            with redirect_stdout(StringIO()):
                manager["edit_primary"](args)
            self.assertNotIn(("start", "41000-41031"), changes)
            self.assertIn('"CAP_NET_ADMIN"', json.dumps(unit.read_text().split("=")[-1].split()))
            self.assertIn(("reserve", {"primary": "41000-41031"}), changes)
            self.assertIn('# keep local policy\nacl:', server.read_text())
            self.assertIn('server: "proxy.example.com:41000-41031"', client.read_text())
            self.assertNotIn('test-password', client.read_text())
            self.assertEqual((self.config / ".public_port").read_text().strip(), "41000-41031")
            manager.update(PRIMARY_LISTEN="41000-41031", PRIMARY_PUBLIC="41000-41031", active=lambda _: True)
            args.ports, args.public_ports, args.auth, args.obfs = None, "42000-42031", "keep", "keep"
            changes.clear()
            with redirect_stdout(StringIO()):
                manager["edit_primary"](args)
            self.assertFalse(any("stop" in call or "start" in call or "open" in call for call in changes))
            self.assertEqual((self.config / ".public_port").read_text().strip(), "42000-42031")

    def test_primary_appears_in_node_picker_and_can_show_ports_without_applying(self):
        output = self.shell('''
nodes_manage() {
    echo "$*" >> "$ACTION_FILE"
    case "$1" in names) printf '%s\\n' main work ;; port-guide) echo '本机可选范围' ;; esac
}
nodes_menu <<'INPUT'
10
1
2
auto:32
n
0
0
0
INPUT
''')
        self.assertIn("main（主节点）", output)
        self.assertIn("本机可选范围", output)
        self.assertIn("port-guide main", self.actions())
        self.assertNotIn("edit main", self.actions())

    def test_uninstall_preserves_existing_secondary_nodes(self):
        node = self.config / "nodes/personal"
        node.mkdir(parents=True)
        metadata = node / "node.json"
        metadata.write_text('{}', encoding="utf-8")
        self.shell("uninstall <<<'y'\n", expected=1)
        self.assertEqual(metadata.read_text(encoding="utf-8"), '{}')
        self.assertEqual(self.actions(), "")

    def test_warp_domain_policy_and_profile_import(self):
        profile = self.directory / "wgcf.conf"
        profile.write_text("[Interface]\nAddress=172.16.0.2/32\nAddress=fd42::2/128\n"
                           "PrivateKey=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n"
                           "PostUp=touch injected\n[Peer]\nEndpoint=[2001:db8::1]:2408\n"
                           "PublicKey=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=\n"
                           "AllowedIPs=0.0.0.0/0, ::/0\n")
        python = shlex.quote(Path(sys.executable).as_posix())
        self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + """
cd "$SANDBOX"
warp_domains > domains
warp_config wgcf.conf domains 1.13.0 > split.json
""")
        config = json.loads((self.directory / "split.json").read_text())
        dns_rule = config["dns"]["rules"][0]
        domains = set(dns_rule["domain_suffix"])
        for host in ("play.google.com", "scholar.google.co.uk", "gemini.google.com", "www.youtube.com",
                     "video.googlevideo.com", "gemini.app.google", "notebooklm.google", "antigravity.google"):
            self.assertTrue(any(host == d or host.endswith("." + d) for d in domains), host)
        for host in ("x.com", "github.com", "google.com.example.org", "chatgpt.com", "openai.com",
                     "cdn.oaistatic.com", "api.anthropic.com", "claude.ai", "claude.com"):
            self.assertFalse(any(host == d or host.endswith("." + d) for d in domains), host)
        self.assertEqual(set(dns_rule["query_type"]), {"A", "AAAA"})
        self.assertEqual(config["route"]["rules"][-1]["action"], "reject")
        self.assertFalse(config["inbounds"][0]["auto_route"])
        wg = config["endpoints"][0]
        self.assertFalse(wg["system"])
        self.assertEqual(wg["address"], ["172.16.0.2/32", "fd42::2/128"])
        self.assertEqual(wg["peers"][0]["address"], "2001:db8::1")
        self.assertEqual(wg["peers"][0]["persistent_keepalive_interval"], 25)
        self.assertFalse((self.directory / "injected").exists())
        if os.environ.get("BUDS_TEST_SING_BOX"):
            subprocess.run([os.environ["BUDS_TEST_SING_BOX"], "check", "-c", "split.json"],
                           cwd=self.directory, check=True, capture_output=True)

    def test_warp_cleanup_preserves_foreign_unit(self):
        self.shell("""
mkdir -p "$WARP_DIR"
touch "$WARP_DIR/config.json" "$WARP_DIR/.buds-managed"
systemctl() { echo "$*" >> "$ACTION_FILE"; echo loaded; }
if warp_remove; then exit 9; fi
test -e "$WARP_DIR/config.json"
""")
        self.assertNotIn("disable", self.actions())
        self.assertNotIn("stop", self.actions())

    def test_warp_policy_migrates_old_install_and_renders_empty_policy(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + """
umask 077
mkdir -p "$WARP_DIR"
cd "$WARP_DIR"
touch .buds-managed
echo 'google.com chatgpt.com' > domains
cat > legacy.conf <<'WG'
[Interface]
Address=172.16.0.2/32
PrivateKey=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
[Peer]
PublicKey=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=
Endpoint=192.0.2.1:2408
AllowedIPs=0.0.0.0/0
WG
warp_config legacy.conf domains 1.13.0 > config.json
# 旧版配置没有保活；升级托管文件时补上，不改其他隧道参数。
python3 -c 'import json,sys; p=sys.argv[1]; c=json.load(open(p)); c["endpoints"][0]["peers"][0]["persistent_keepalive_interval"]=0; json.dump(c, open(p,"w"))' config.json
warp_prepare_policy
[[ -x "$WARP_DIR/healthcheck" ]]
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["endpoints"][0]["peers"][0]["persistent_keepalive_interval"]==25' "$WARP_DIR/base.json"
python3 policy.py render base.json ../warp-domains .
grep -Fxq chatgpt.com domains
warp_domains > "$WARP_LIST"
python3 policy.py render base.json ../warp-domains .
if grep -Fxq chatgpt.com domains; then exit 9; fi
grep -Fxq google.com domains
: > "$WARP_LIST"
python3 policy.py render base.json ../warp-domains .
bash link-up
test ! -s domains
""")
        root = self.directory / "etc/buds-hy2/warp-split"
        backup = json.loads((root / "base.json").read_text())
        config = json.loads((root / "config.json").read_text())
        self.assertEqual(backup["endpoints"], config["endpoints"])
        self.assertEqual(config["route"]["rules"], [{"action": "reject"}])
        if os.environ.get("BUDS_TEST_SING_BOX"):
            subprocess.run([os.environ["BUDS_TEST_SING_BOX"], "check", "-c", "config.json"],
                           cwd=root, check=True, capture_output=True)

    def test_gemini_region_and_request_count(self):
        function = self.sources["buds"].split("warp_gemini_check() {", 1)[1]
        probe = function.split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
        family = self.directory / "family"
        family.write_text("ipv4")
        for status, tag, curl_rc, has_ipv4, expected, calls in (
            (200, "USA", 0, True, 0, 1),
            (200, "CHN", 0, True, 2, 1),
            (200, "", 0, True, 3, 1),
            (302, "USA", 0, True, 3, 1),
            (0, "", 28, True, 1, 2),
            (0, "", 0, False, 4, 0),
        ):
            with self.subTest(status=status, tag=tag, has_ipv4=has_ipv4):
                af, addr = ((socket.AF_INET, "198.18.248.1") if has_ipv4 else
                            (socket.AF_INET6, "fd42:6275:6473:1::8"))
                dns = [(af, socket.SOCK_STREAM, 6, "", (addr, 443))]
                response = f'[1,null,null,1,1,"{tag}"]\n{status:03}'.encode()
                result = subprocess.CompletedProcess([], curl_rc, response)
                with patch.object(sys, "argv", ["-", str(family)]), \
                     patch.object(socket, "getaddrinfo", return_value=dns), \
                     patch.object(subprocess, "run", return_value=result) as curl, \
                     redirect_stdout(StringIO()), self.assertRaises(SystemExit) as exit_info:
                    exec(probe, {})
                self.assertEqual(exit_info.exception.code, expected)
                self.assertEqual(curl.call_count, calls)

    def test_warp_gemini_family_only_changes_selected_names_and_requires_tunnel_family(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + """
cd "$SANDBOX"
warp_policy_tool > policy.py
cat > fixture.conf <<'WG'
[Interface]
Address=172.16.0.2/32, fd42::2/128
PrivateKey=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
[Peer]
PublicKey=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=
Endpoint=192.0.2.1:2408
AllowedIPs=0.0.0.0/0, ::/0
WG
printf '%s\\n' google.com gstatic.com > selected
printf '%s\\n' ipv6 > family
warp_config fixture.conf selected 1.13.0 > base.json
python3 policy.py render base.json selected . family
cp config.json restricted.json
printf '%s\\n' gstatic.com > selected
python3 policy.py render base.json selected . family
cp config.json excluded.json
sed 's/, ::\\/0//' fixture.conf > ipv4.conf
printf '%s\\n' google.com > selected
warp_config ipv4.conf selected 1.13.0 > ipv4.json
if python3 policy.py render ipv4.json selected . family; then exit 9; fi
""")
        config = json.loads((self.directory / "restricted.json").read_text())
        route = config["route"]["rules"]
        resolves = [rule for rule in route if rule["action"] == "resolve"]
        self.assertEqual(resolves[0]["strategy"], "ipv6_only")
        self.assertEqual(set(resolves[0]["domain_suffix"]), {
            "gemini.google.com", "geminiweb-pa.clients6.google.com",
            "aistudio.google.com", "alkalimakersuite-pa.clients6.google.com", "notebooklm.google.com",
        })
        self.assertEqual(resolves[1]["strategy"], "prefer_ipv4")
        self.assertEqual(route[route.index(resolves[0]) + 1], {
            "domain_suffix": resolves[0]["domain_suffix"], "action": "route", "outbound": "warp"})
        self.assertEqual(config["dns"]["rules"][0], {
            "inbound": "split", "domain_suffix": resolves[0]["domain_suffix"], "query_type": ["A"],
            "action": "predefined", "rcode": "NOERROR"})
        self.assertEqual(resolves[1]["domain_suffix"], ["google.com", "gstatic.com"])
        excluded = json.loads((self.directory / "excluded.json").read_text())["route"]["rules"]
        self.assertFalse(any(rule.get("strategy") == "ipv6_only" for rule in excluded))
        if os.environ.get("BUDS_TEST_SING_BOX"):
            subprocess.run([os.environ["BUDS_TEST_SING_BOX"], "check", "-c", "restricted.json"],
                           cwd=self.directory, check=True, capture_output=True)

    def test_warp_checks_competing_resolved_domains(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        out = self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + """
cd "$SANDBOX"
warp_policy_tool > policy.py
printf '%s\n' team.example.com > domains
printf '%s\n' 'Global: ~. example.com' 'Link 3 (vpn0): ~other.example.com' \
    'Link 4 (buds-warp0): ~team.example.com' | python3 -I policy.py check-resolved domains
for conflict in 'Global: ~TEAM.EXAMPLE.COM.' 'Link 3 (vpn0): team.example.com' \
    'Link 3 (vpn0): ~branch.team.example.com'; do
    if printf '%s\n' "$conflict" | python3 -I policy.py check-resolved domains 2>&1; then exit 9; fi
done
if printf '%s\n' 'Global: ~.' 'Link 3 (vpn0):' '     ~branch.team.example.com' \
    | python3 -I policy.py check-resolved domains 2>&1; then exit 9; fi
""")
        self.assertEqual(out.count("DNS 路由域冲突"), 4)

    def test_warp_finds_a_manual_sing_box_installation_outside_path(self):
        self.shell("""
mkdir -p "$SANDBOX/etc/s-box"
cat > "$SANDBOX/etc/s-box/sing-box" <<'SING_BOX'
#!/usr/bin/env bash
echo 'sing-box version 1.14.2'
SING_BOX
chmod 755 "$SANDBOX/etc/s-box/sing-box"
warp_exec_safe() { :; }
systemctl() { echo 0; }
found=$(warp_find_binary)
[[ "$found" == "$SANDBOX/etc/s-box/sing-box 1.14.2" ]]
""")

    @unittest.skipUnless(os.name == "posix", "requires filesystem symlinks")
    def test_warp_dns_switch_and_restore_preserve_the_static_resolver(self):
        self.shell("""
mkdir -p "$(dirname "$WARP_STUB")"
printf '%s\n' 'nameserver 127.0.0.53' > "$WARP_STUB"
printf '%s\n' '# original' 'nameserver 8.8.8.8' 'nameserver 8.8.4.4' > "$SANDBOX/etc/resolv.conf"
cp "$SANDBOX/etc/resolv.conf" "$SANDBOX/original"
timeout() { return "$DNS_TEST_RESULT"; }
DNS_TEST_RESULT=1
if warp_dns_switch; then exit 9; fi
cmp "$SANDBOX/etc/resolv.conf" "$SANDBOX/original"
[[ ! -e "$WARP_DNS_DROPIN" && ! -e "$WARP_DNS_STATE" ]]
DNS_TEST_RESULT=0
warp_dns_switch
[[ $(readlink "$SANDBOX/etc/resolv.conf") == "$WARP_STUB" ]]
grep -Fx 'DNS=8.8.8.8 8.8.4.4' "$WARP_DNS_DROPIN"
warp_dns_restore
cmp "$SANDBOX/etc/resolv.conf" "$SANDBOX/original"
[[ ! -e "$WARP_DNS_DROPIN" && ! -e "$WARP_DNS_STATE" ]]
""")

    def test_warp_trace_detects_swapped_exits(self):
        self.shell("""
mkdir -p "$WARP_DIR"
echo chatgpt.com > "$WARP_DIR/domains"
curl() { case "${!#}" in *chatgpt.com/*) echo warp=on ;; *) echo warp=off ;; esac; }
warp_trace
curl() { echo warp=off; }
if warp_trace; then exit 9; fi
echo google.com > "$WARP_DIR/domains"
warp_trace
""")

    def test_warp_menu_keeps_options_available_after_cancellation_and_failure(self):
        output = self.shell(r'''
systemctl() { return 1; }
warp_manage() {
    printf '%s\n' "$*" >> "$ACTION_FILE"
    [[ "$1" != check ]]
}
nodes_manage() { echo "nodes $*" >> "$ACTION_FILE"; }
warp_menu_begin() { echo wizard >> "$ACTION_FILE"; mkdir -p "$WARP_DIR"; }
warp_menu <<'INPUT'
5
1
2
1
2
example.org one.test
3
example.org
4
one.test
two.test
5
/tmp/example
n
5
/tmp/example
y
6
n
6
y
0
3
ipv6
5
n
5
y
4
11
auto
1
2
3
4
5
6
n
6
y
7
n
7
y
8

9
n
9
y
10
0
0
INPUT
''')
        self.assertIn("已取消 DNS 迁移", output)
        self.assertIn("已取消关闭", output)
        self.assertIn("已取消 DNS 恢复", output)
        self.assertEqual(self.actions().splitlines(), [
            "wizard", "check", "domains list", "domains add example.org one.test",
            "domains remove example.org", "domains replace one.test two.test",
            "domains import /tmp/example", "domains reset", "egress-family ipv6",
            "disable", "gemini-family", "gemini-family auto", "doctor", "status", "setup", "setup --managed-core", "setup --new-profile",
            "dns-switch", "dns-restore", "enable ", "repair", "nodes reserve-ports", "refresh",
        ])

    def test_warp_wizard_reverts_only_dns_it_changed_for_this_attempt(self):
        self.shell(r"""
systemctl() { return 1; }
warp_requirements() { [[ "$1" == before-dns ]]; }
warp_check_stub() { return "$STUB_STATUS"; }
warp_manage() {
    echo "$*" >> "$ACTION_FILE"
    if [[ "$1" == enable ]]; then return 1; fi
}
STUB_STATUS=1
if warp_menu_begin <<< y; then exit 9; fi
STUB_STATUS=0
if warp_menu_begin; then exit 9; fi
""")
        self.assertEqual(self.actions().splitlines(),
                         ["setup", "dns-switch", "enable", "dns-restore", "setup", "enable"])

    def test_warp_requires_exclusive_stub(self):
        self.shell("""
resolv="$SANDBOX/etc/resolv.conf"
printf '%s\n' '#nameserver 9.9.9.9' '  nameserver 127.0.0.53' > "$resolv"
warp_check_stub
printf '%s\n' 'nameserver 9.9.9.9' 'options rotate' >> "$resolv"
if warp_check_stub; then exit 9; fi
: > "$resolv"
if warp_check_stub; then exit 9; fi
""")

    def test_warp_tunnel_probe_requires_confirmed_exit(self):
        self.shell("""
mkdir -p "$WARP_DIR"
echo custom.example > "$WARP_DIR/domains"
curl() {
    [[ " $* " == *' --resolve one.one.one.one:443:198.18.240.3 '* ]] || return 1
    printf '%s\r\n' "$response"
}
response=warp=on
warp_tunnel_probe
response=warp=off
if warp_tunnel_probe; then exit 9; fi
response=
if warp_tunnel_probe; then exit 9; fi
        : > "$WARP_DIR/domains"
        warp_tunnel_probe
    """)

    def test_warp_link_up_fails_the_unit_until_the_tunnel_answers(self):
        self.shell(r"""
        mkdir -p "$SANDBOX/link" && cd "$SANDBOX/link"
        echo google.com > domains
        printf '%s\n' '{"route":{"rules":[{"ip_cidr":"198.18.240.3/32"}]}}' > config.json
        ip() { :; }
        resolvectl() { :; }
        export -f sleep ip resolvectl
        export ACTION_FILE
        curl() { echo "$*" >> "$ACTION_FILE"; return 1; }
        export -f curl
        warp_link_up_file > link-up
        if bash link-up 2>/dev/null; then exit 9; fi
        [[ $(grep -c -- '--resolve one.one.one.one:443:198.18.240.3' "$ACTION_FILE") == 8 ]]
        curl() {
            echo "$*" >> "$ACTION_FILE"
            [[ " $* " == *' --noproxy '* && " $* " == *' https://one.one.one.one/cdn-cgi/trace '* ]] || return 1
            printf '%s\r\n' 'fl=abc' 'warp=on'
        }
        export -f curl
        bash link-up
        [[ $(grep -c -- '--resolve one.one.one.one:443:198.18.240.3' "$ACTION_FILE") == 9 ]]
        printf '%s\n' '{"route":{"rules":[]}}' > config.json
        : > "$ACTION_FILE"
        bash link-up
        [[ ! -s "$ACTION_FILE" ]]
        """, timeout=60)

    def test_warp_watchdog_revives_failed_units_and_restarts_stalled_tunnels(self):
        self.shell(r"""
        mkdir -p "$SANDBOX/watch" && cd "$SANDBOX/watch"
        echo google.com > domains
        printf '%s\n' '{"route":{"rules":[{"ip_cidr":"198.18.240.3/32"}]}}' > config.json
        warp_target_check() { :; }
        warp_healthcheck_file > healthcheck
        export -f sleep
        export ACTION_FILE
        flock() { :; }
        export -f flock
        systemctl() {
            echo "$*" >> "$ACTION_FILE"
            if [[ "$1" == show ]]; then echo unique; return; fi
            [[ "$1" == is-active && "$2" == buds-warp-split.service ]] || return 0
            echo "$WATCH_STATE"
        }
        export -f systemctl
        export WATCH_STATE
        WATCH_STATE=active
        curl() { [[ " $* " == *" one.one.one.one:443:1.1.1.1 "* ]]; }
        export -f curl
        if bash healthcheck; then exit 9; fi
        if grep -q restart "$ACTION_FILE"; then exit 9; fi
        echo "unique $(( $(date +%s) - 300 ))" > "$SANDBOX/run/buds-warp-watch.failure"
        bash healthcheck
        [[ $(grep -c 'restart buds-warp-split.service' "$ACTION_FILE") == 1 ]]
        : > "$ACTION_FILE"
        WATCH_STATE=active
        curl() { printf '%s\n' 'warp=off'; }
        export -f curl
        echo "unique $(( $(date +%s) - 300 ))" > "$SANDBOX/run/buds-warp-watch.failure"
        if bash healthcheck 2>/dev/null; then :; fi
        [[ $(grep -c 'restart buds-warp-split.service' "$ACTION_FILE") == 1 ]]
        : > "$ACTION_FILE"
        WATCH_STATE=active
        curl() { printf '%s\n' 'warp=on'; }
        export -f curl
        bash healthcheck
        [[ "$(<"$ACTION_FILE")" == "is-active buds-warp-split.service" ]]
        : > "$ACTION_FILE"
        WATCH_STATE=active
        curl() { [[ " $* " == *' https://www.google.com/generate_204 '* ]] && echo '204 198.18.248.5'; }
        export -f curl
        bash healthcheck
        if grep -q restart "$ACTION_FILE"; then exit 9; fi
        : > "$ACTION_FILE"
        curl() { return 1; }
        export -f curl
        if bash healthcheck; then exit 9; fi
        if grep -q restart "$ACTION_FILE"; then exit 9; fi
        : > "$ACTION_FILE"
        WATCH_STATE=activating
        bash healthcheck
        if grep -Eq '^(reset-failed|start|restart) ' "$ACTION_FILE"; then exit 9; fi
        : > "$ACTION_FILE"
        WATCH_STATE=failed
        systemctl() {
            echo "$*" >> "$ACTION_FILE"
            [[ "$1" == is-active ]] && { echo "$WATCH_STATE"; return 0; }
            return 0
        }
        export -f systemctl
        bash healthcheck
        grep -Fxq 'reset-failed buds-warp-split.service' "$ACTION_FILE"
        grep -Fxq 'start buds-warp-split.service' "$ACTION_FILE"
        if grep -q 'restart buds-warp-split.service' "$ACTION_FILE"; then exit 9; fi
        : > "$ACTION_FILE"
        WATCH_STATE=failed
        systemctl() {
            echo "$*" >> "$ACTION_FILE"
            [[ "$1" == is-active ]] && { echo "$WATCH_STATE"; return 0; }
            [[ "$1" == reset-failed || "$1" == is-enabled ]] || return 1
        }
        export -f systemctl
        if bash healthcheck; then exit 9; fi
        [[ -s "$ACTION_FILE" ]]
        : > "$ACTION_FILE"
        flock() { return 1; }
        export -f flock
        WATCH_STATE=active
        if bash healthcheck; then :; fi
        [[ ! -s "$ACTION_FILE" ]]
        """, timeout=60)

    def test_warp_sync_units_upgrades_managed_installs_once_and_removes_with_them(self):
        self.shell(r"""
        mkdir -p "$WARP_DIR" "$SANDBOX/bin" "$SANDBOX/etc/systemd/system"
        touch "$WARP_DIR/.buds-managed"
        printf '%s\n' '#!/usr/bin/env bash' > "$SANDBOX/bin/sing-box"
        chmod 755 "$SANDBOX/bin/sing-box"
        warp_exec_safe() { :; }
        printf 'ExecStart=%s/bin/sing-box run -c %s/config.json\n' "$SANDBOX" "$WARP_DIR" > "$WARP_DIR/$WARP_UNIT"
        ln "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
        systemctl() {
            echo "$*" >> "$ACTION_FILE"
            case "$1" in
                is-enabled) return 0 ;;
                enable) shift; for unit in "$@"; do ln -f "$unit" "$SANDBOX/etc/systemd/system/${unit##*/}"; done ;;
                start) [[ "$2" == "$WARP_TIMER" ]] ;;
                daemon-reload) : ;;
                cat) [[ -e "$SANDBOX/etc/systemd/system/$WARP_TIMER" ]] ;;
                disable) if [[ "$2" == --now ]]; then rm -f "$SANDBOX/etc/systemd/system/$WARP_TIMER"
                          else rm -f "$SANDBOX/etc/systemd/system/$WARP_UNIT"; fi ;;
                stop) : ;;
                *) return 1 ;;
            esac
        }
        warp_sync_units
        grep -Fxq 'StartLimitBurst=5' "$WARP_DIR/$WARP_UNIT"
        grep -Fxq "ExecStart=$SANDBOX/bin/sing-box run -c $WARP_DIR/config.json" "$WARP_DIR/$WARP_UNIT"
        grep -Fq "ExecStartPost=/usr/bin/env bash $WARP_DIR/link-up" "$WARP_DIR/$WARP_UNIT"
        grep -Fq "ExecStart=/usr/bin/env bash $WARP_DIR/healthcheck" "$WARP_DIR/$WARP_WATCH"
        grep -Fxq 'OnUnitActiveSec=5min' "$WARP_DIR/$WARP_TIMER"
        [[ -e "$SANDBOX/etc/systemd/system/$WARP_TIMER" && -e "$SANDBOX/etc/systemd/system/$WARP_WATCH" ]]
        [[ $(grep -c 'daemon-reload' "$ACTION_FILE") == 1 ]]
        [[ $(grep -c "start $WARP_TIMER" "$ACTION_FILE") == 1 ]]
        # 真实安装中 /etc/systemd/system 下是指向托管文件的符号链接；此处硬链接在文件被替换后需重新指向。
        ln -f "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
        : > "$ACTION_FILE"
        warp_sync_units
        if grep -q 'daemon-reload' "$ACTION_FILE"; then exit 9; fi
        grep -Fxq "start $WARP_TIMER" "$ACTION_FILE"
        touch "$WARP_DIR/config.json" "$WARP_DIR/healthcheck"
        # 真实安装中 /etc/systemd/system 下是指向托管文件的符号链接；此处用硬链接模拟，刷新后需重新指向。
        ln -f "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
        warp_remove
        test ! -e "$WARP_DIR" && test ! -e "$SANDBOX/etc/systemd/system/$WARP_TIMER" && test ! -e "$SANDBOX/etc/systemd/system/$WARP_WATCH"
        grep -q -- "disable --now .*$WARP_TIMER" "$ACTION_FILE"
        """)

    def test_warp_repair_brings_an_old_install_up_to_date_without_reenabling(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + r"""
        mkdir -p "$WARP_DIR" "$SANDBOX/bin" "$SANDBOX/etc/systemd/system"
        touch "$WARP_DIR/.buds-managed"
        printf '%s\n' '#!/usr/bin/env bash' > "$SANDBOX/bin/sing-box"
        chmod 755 "$SANDBOX/bin/sing-box"
        warp_exec_safe() { :; }
        printf 'ExecStart=%s/bin/sing-box run -c %s/config.json\n' "$SANDBOX" "$WARP_DIR" > "$WARP_DIR/$WARP_UNIT"
        ln "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
        echo google.com > "$WARP_DIR/domains"
        printf '%s\n' '{"route":{"rules":[{"ip_cidr":"198.18.240.3/32"}]}}' > "$WARP_DIR/config.json"
        printf '%s\n' '# old link-up' > "$WARP_DIR/link-up"
        systemctl() {
            echo "$*" >> "$ACTION_FILE"
            case "$1" in
                is-active|is-enabled|daemon-reload|enable|start|restart) return 0 ;;
                *) return 1 ;;
            esac
        }
        has_systemd() { :; }
        flock() { :; }
        PROBES=0
        warp_tunnel_probe() { PROBES=$((PROBES+1)); (( PROBES > 2 )); }
        warp_verify() { :; }
        warp_trace() { :; }
        warp_gemini_check() { :; }
        warp_target_check() { :; }
        if warp_manage check; then exit 9; fi
        [[ ! -e "$WARP_DIR/healthcheck" ]]
        if grep -Eq '^(start|restart|enable|daemon-reload|reset-failed) ' "$ACTION_FILE"; then exit 9; fi
        PROBES=0
        # 旧安装：缺少 healthcheck、link-up 无探测、隧道不通 → 升级、重启一次、再验证通过。
        warp_manage repair
        [[ -x "$WARP_DIR/healthcheck" ]]
        grep -q 'cdn-cgi/trace' "$WARP_DIR/link-up"
        [[ -e "$WARP_DIR/$WARP_TIMER" ]]
        grep -Fxq "enable $WARP_DIR/$WARP_TIMER" "$ACTION_FILE"
        grep -Fxq "start $WARP_TIMER" "$ACTION_FILE"
        [[ $(grep -c 'restart buds-warp-split.service' "$ACTION_FILE") == 1 ]]
        if grep -qE ' (stop|disable) ' "$ACTION_FILE"; then exit 9; fi
        ln -f "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
        # 隧道持续不通：报告失败而不是伪装成功。
        : > "$ACTION_FILE"
        warp_tunnel_probe() { return 1; }
        if warp_manage repair 2>/dev/null; then exit 9; fi
        [[ $(grep -c 'restart buds-warp-split.service' "$ACTION_FILE") == 1 ]]
        # 服务未运行（如重启限额停住）：清除状态并启动，不做重启。
        : > "$ACTION_FILE"
        systemctl() {
            echo "$*" >> "$ACTION_FILE"
            case "$1" in
                is-active) return 1 ;;
                *) return 0 ;;
            esac
        }
        warp_tunnel_probe() { :; }
        warp_manage repair
        grep -Fxq 'reset-failed buds-warp-split.service' "$ACTION_FILE"
        grep -Fxq 'start buds-warp-split.service' "$ACTION_FILE"
        if grep -q 'restart buds-warp-split.service' "$ACTION_FILE"; then exit 9; fi
        """)

    def test_hop_ranges_are_reserved_as_source_ports_and_converge(self):
        manager = self.node_manager()
        sync = manager["sync_reserved_ports"]
        target = self.directory / "sysctl.d/99-buds-hy2-reserved-ports.conf"
        manager["SYSCTL_FILE"] = target
        other = self.directory / "site.conf"
        manager["external_reservation_files"] = lambda: [other] if other.exists() else []
        state = {"current": "40000,50000-50010", "port_range": "32768 60999", "writable": True}
        writes = []
        def run(*args):
            if args[1] == "-n":
                key = args[-1]
                if key == "net.ipv4.ip_local_port_range":
                    return SimpleNamespace(stdout=state["port_range"])
                return SimpleNamespace(stdout=state["current"])
            if not state["writable"]:
                raise ValueError("read only")
            key, val = args[-1].split("=", 1)
            if key == "net.ipv4.ip_local_port_range":
                state["port_range"] = val
            else:
                state["current"] = val
            writes.append((key, val))
        manager["run"] = run
        (self.config / "config.yaml").touch()
        manager["PRIMARY_LISTEN"] = "28965-49652"
        with patch.object(os, "fchown", create=True), patch.object(os, "fchmod", create=True), redirect_stdout(StringIO()):
            sync()
            self.assertEqual(state["current"], "28965-49652,50000-50010")
            self.assertEqual(state["port_range"], "50011 65535")
            text = target.read_text()
            self.assertIn("# owned: 28965-39999,40001-49652", text)
            self.assertIn("# orig_port_range: 32768 60999", text)
            self.assertIn("net.ipv4.ip_local_reserved_ports = 28965-49652,50000-50010", text)
            self.assertIn("net.ipv4.ip_local_port_range = 50011 65535", text)
            sync()
            self.assertEqual(len(writes), 2)
            with self.assertRaisesRegex(ValueError, "耗尽"):
                sync(extra="30000-62000")
            state["writable"] = False
            with self.assertRaisesRegex(ValueError, "read only"):
                sync(primary="24443")
            self.assertIn("28965", target.read_text())
            state["writable"] = True
            sync(primary="24443")
            self.assertEqual(state["current"], "40000,50000-50010")
            self.assertEqual(state["port_range"], "32768 60999")
            self.assertFalse(target.exists())
            # Respect external ip_local_port_range management (do not overwrite admin's port range).
            other.write_text("net.ipv4.ip_local_port_range = 10240 65000\n")
            state["port_range"] = "10240 65000"
            state["current"] = "50000-50010"
            sync()
            self.assertEqual(state["port_range"], "10240 65000")
            self.assertNotIn("net.ipv4.ip_local_port_range", target.read_text())
            sync(primary="24443")
            self.assertFalse(target.exists())
            other.unlink()
            state["port_range"] = "32768 60999"
            state["current"] = "40000,50000-50010"
            other.write_text("net.ipv4.ip_local_reserved_ports = 443,444")
            with self.assertRaisesRegex(ValueError, "site.conf"):
                sync()
            self.assertFalse(target.exists())
            state["current"] = "28965-49652"
            other.write_text("net.ipv4.ip_local_reserved_ports = 28965-49652")
            sync()
            self.assertFalse(target.exists())

    def test_warp_ephemeral_overlap_warning(self):
        rfile = self.directory / "range"
        sfile = self.directory / "reserved"
        rfile.write_text("32768\t60999\n", encoding="utf-8")
        sfile.write_text("28965-49652\n", encoding="utf-8")
        out_bad = self.shell(f"""
python3() {{ {shlex.quote(sys.executable)} -X utf8 "$@"; }}
body=$(declare -f warp_check_ephemeral_overlap)
body="${{body//\\/proc\\/sys\\/net\\/ipv4\\/ip_local_port_range/{rfile.as_posix()}}}"
body="${{body//\\/proc\\/sys\\/net\\/ipv4\\/ip_local_reserved_ports/{sfile.as_posix()}}}"
eval "$body"
warp_check_ephemeral_overlap 2>&1
printf '49653\\t65535\\n' > {shlex.quote(rfile.as_posix())}
out=$(warp_check_ephemeral_overlap 2>&1)
[[ -z "$out" ]] || {{ echo "unexpected: $out"; exit 9; }}
""")
        self.assertIn("大段重叠", out_bad)
        self.assertIn("16885", out_bad)

    def test_fallback_changes_only_runtime_port_for_default_cloudflare_peer(self):
        self.shell('cd "$SANDBOX"; warp_policy_tool > policy.py')
        script = self.directory / "policy.py"
        def invoke(action):
            subprocess.run([sys.executable, "-I", script, action], cwd=self.directory,
                           check=True, capture_output=True)
        peer = {"address": "162.159.192.1", "public_key": "fixture", "port": 2408}
        runtime = self.directory / "config.json"
        template = self.directory / "base.json"
        def config():
            return json.dumps({"endpoints": [{"tag": "warp", "peers": [peer]}]})
        template.write_text(config())
        runtime.write_text(config())
        for port in (500, 1701, 4500, 2408):
            invoke("next-port")
            runtime.write_text(template.read_text())
            invoke("apply-port")
            self.assertEqual(json.loads(runtime.read_text())["endpoints"][0]["peers"][0]["port"], port)
        self.assertEqual(template.read_text(), config())
        invoke("next-port")
        for field, value in (("address", "192.0.2.1"), ("port", 51820), ("public_key", "new")):
            previous = peer[field]
            peer[field] = value
            template.write_text(config())
            runtime.write_text(config())
            invoke("apply-port")
            self.assertEqual(runtime.read_text(), config())
            peer[field] = previous

    def test_installer_refuses_hopping_before_writing_a_node_on_reservation_failure(self):
        self.shell(r"""
check_root() { :; }
detect_virtualization() { :; }; detect_init_system() { :; }
install_dependencies() { :; }; setup_certificates() { :; }; install_official_core() { :; }
collect_parameters() { IS_PORT_HOPPING=true; LISTEN_STR=:39000-39031; }
prepare_install_ports() { echo "prepare $1" >> "$ACTION_FILE"; return 1; }
generate_server_config() { echo config >> "$ACTION_FILE"; }
configure_service() { echo service >> "$ACTION_FILE"; }
configure_firewall() { echo firewall >> "$ACTION_FILE"; }
start_service() { echo start >> "$ACTION_FILE"; }
if main; then exit 9; fi
""", "install.sh")
        self.assertEqual(self.actions().splitlines(), ["prepare 39000-39031"])

    def test_existing_udp_socket_after_reservation_aborts_and_reconciles(self):
        manager = self.node_manager()
        calls = []
        manager["sync_reserved_ports"] = lambda **kwargs: calls.append(kwargs)
        manager["listeners"] = lambda: [(40512, set())]
        with self.assertRaisesRegex(ValueError, "40512"):
            manager["protect_new_range"]("40500-40600", "40500-40510")
        self.assertEqual(calls, [{"extra": "40500-40600"}, {}])

    def test_target_check_reports_partial_family_and_wrong_http_code(self):
        result = self.shell(r"""
warp_domain_selected() { [[ "$1" == www.google.com ]]; }
python3() { cat >/dev/null; printf '%s\n' '4 198.18.248.2' '6 fd42:6275:6473:1::2'; }
curl() {
    echo "$*" >> "$ACTION_FILE"
    case " $* " in
        *' www.google.com:443:198.18.248.2 '*) echo 204 ;;
        *' www.google.com:443:[fd42:6275:6473:1::2] '*) echo 302 ;;
        *) return 77 ;;
    esac
}
if warp_target_check 2>&1; then exit 9; fi
""")
        self.assertIn("IPv4 HTTPS 204", result)
        self.assertIn("IPv6 业务探测失败", result)
        self.assertEqual(len(self.actions().splitlines()), 3)

    def test_refresh_updates_next_watch_and_boot_without_systemctl_actions(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + r"""
mkdir -p "$WARP_DIR" "$SANDBOX/etc/systemd/system"
touch "$WARP_DIR/.buds-managed" "$WARP_DIR/$WARP_UNIT"
ln "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
echo '{"endpoints":[]}' > "$WARP_DIR/base.json"
echo original > "$WARP_DIR/config.json"
has_systemd() { :; }; flock() { :; }
warp_manage refresh
[[ $(cat "$WARP_DIR/config.json") == original ]]
[[ ! -s "$ACTION_FILE" ]]
bash -n "$WARP_DIR/healthcheck" && bash -n "$WARP_DIR/link-up"
grep -q 'apply-port' "$WARP_DIR/preflight"
grep -q 'InvocationID' "$WARP_DIR/healthcheck"
""")

    def test_warp_partial_install_cleanup_is_retryable(self):
        self.shell("""
mkdir -p "$WARP_DIR"
touch "$WARP_DIR/config.json" "$WARP_DIR/.buds-managed" "$WARP_DIR/unrelated"
systemctl() { if [[ "$1" == show ]]; then echo not-found; fi; }
if warp_remove; then exit 9; fi
test -f "$WARP_DIR/unrelated" && test -f "$WARP_DIR/.buds-managed"
rm "$WARP_DIR/unrelated"
warp_remove
test ! -e "$WARP_DIR"
warp_remove
""")

    def test_warp_rollback_clears_only_start_rate_limit(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        for result in ("start-limit-hit", "exit-code"):
            with self.subTest(result=result):
                output = self.shell(f'PYTHON_BIN={python}\nRESULT={result}\n' + """
mkdir -p "$WARP_DIR" "$SANDBOX/etc/systemd/system"
touch "$WARP_DIR/.buds-managed" "$WARP_DIR/$WARP_UNIT"
ln -f "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
echo previous.example > "$WARP_LIST"
cp "$WARP_LIST" "$WARP_DIR/domains"
warp_prepare_policy() { :; }
warp_runtime_binary() { echo sing-box; }
python3() {
    case " $* " in *"policy.py render "*) return 0 ;; esac
    "$PYTHON_BIN" -X utf8 "$@"
}
sing-box() { :; }
systemctl() {
    echo "$*" >> "$ACTION_FILE"
    case "$1" in
        is-active) return 0 ;;
        restart) return 1 ;;
        show) echo "$RESULT" ;;
        reset-failed) [[ "$RESULT" == start-limit-hit ]] ;;
        start) [[ $(cat "$WARP_LIST") == previous.example ]] ;;
        *) return 1 ;;
    esac
}
if warp_edit_domains add next.example 2>&1; then exit 9; fi
[[ $(cat "$WARP_LIST") == previous.example ]]
""")
                actions = self.actions().splitlines()
                self.assertEqual(actions.count("restart buds-warp-split.service"), 2)
                expected = int(result == "start-limit-hit")
                self.assertEqual(actions.count("reset-failed buds-warp-split.service"), expected)
                self.assertEqual(actions.count("start buds-warp-split.service"), expected)
                self.assertIn("已恢复原清单和服务" if expected else "恢复失败", output)

    def test_warp_enable_failure_rollback_and_repeat_enable(self):
        # Use a harmless character device for the TUN presence check.
        self.sources["buds"] = self.sources["buds"].replace("/dev/net/tun", "/dev/null")
        python = shlex.quote(Path(sys.executable).as_posix())
        self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + """
mkdir -p "$SANDBOX/bin" "$SANDBOX/run/systemd/system" "$SANDBOX/etc/systemd/system"
printf 'nameserver 127.0.0.53\n' > "$SANDBOX/etc/resolv.conf"
cat > "$SANDBOX/bin/sing-box" <<'SB'
#!/usr/bin/env bash
case "$1" in
    version) echo 'sing-box version 1.13.0' ;;
    check) test -s "$3" ;;
    *) exit 1 ;;
esac
SB
chmod +x "$SANDBOX/bin/sing-box"
export PATH="$SANDBOX/bin:$PATH"
warp_exec_safe() { :; }
profile_path="$SANDBOX/wg.conf"
printf '%s\n' '[Interface]' 'Address=172.16.0.2/32' 'PrivateKey=fixture' '[Peer]' \\
    'PublicKey=fixture' 'Endpoint=Peer.Example.NET:2408' 'AllowedIPs=0.0.0.0/0' > "$profile_path"
unit_path="$SANDBOX/etc/systemd/system/$WARP_UNIT"
resolvectl() { :; }
ip() { :; }
flock() { :; }
systemctl() {
    echo "$*" >> "$ACTION_FILE"
    case "$1" in
        is-active) [[ "${!#}" == systemd-resolved || -f "$SANDBOX/active" ]] ;;
        show) echo not-found ;;
        enable) shift; for unit in "$@"; do ln -f "$unit" "$SANDBOX/etc/systemd/system/${unit##*/}"; done ;;
        start|restart)
            (cd "$WARP_DIR" && python3 policy.py render base.json ../warp-domains . ../warp-gemini-family ../warp-egress-family) || return 1
            if [[ -e "$SANDBOX/fail-once" ]]; then rm "$SANDBOX/fail-once"; return 1; fi
            touch "$SANDBOX/active" ;;
        stop) rm -f "$SANDBOX/active" ;;
        cat) [[ -e "$SANDBOX/etc/systemd/system/$WARP_TIMER" ]] ;;
        disable) rm -f "$SANDBOX/etc/systemd/system/$WARP_TIMER" "$unit_path" ;;
        daemon-reload) : ;;
        *) return 1 ;;
    esac
}
warp_verify() { return "$verify_rc"; }
warp_trace() { :; }
warp_tunnel_probe() { :; }
verify_rc=1
if warp_manage enable "$profile_path"; then exit 9; fi
[[ ! -e "$WARP_DIR" && ! -e "$unit_path" && ! -e "$SANDBOX/active" ]]
verify_rc=0
warp_manage domains add 'Example.COM.' example.com
warp_manage domains list > "$SANDBOX/policy"
[[ $(grep -cx 'example.com' "$SANDBOX/policy") == 1 ]]
if warp_manage domains add 'https://wrong.example/path' accepted.example; then exit 9; fi
if grep -Fxq accepted.example "$WARP_LIST"; then exit 9; fi
warp_manage enable "$profile_path"
[[ $(cat "$WARP_EGRESS_FAMILY") == ipv4 ]] || exit 9
[[ -s "$WARP_DIR/config.json" && -e "$unit_path" && -e "$SANDBOX/active" ]]
[[ -e "$SANDBOX/etc/systemd/system/$WARP_TIMER" && -e "$SANDBOX/etc/systemd/system/$WARP_WATCH" && -x "$WARP_DIR/healthcheck" ]]
python3 -c 'import json,sys; p=sys.argv[1]; c=json.load(open(p)); c["endpoints"][0]["peers"][0].update(address="192.0.2.1",port=500); open(p,"w").write(json.dumps(c))' "$WARP_DIR/config.json"
restart_count=$(grep -c '^restart ' "$ACTION_FILE" || :)
warp_manage domains add example.com
[[ $(grep -c '^restart ' "$ACTION_FILE" || :) == "$restart_count" ]] || exit 9
if warp_manage domains add example.net; then exit 9; fi
if grep -Fxq example.net "$WARP_LIST"; then exit 9; fi
warp_domain_selected child.example.com
if warp_domain_selected badexample.com; then exit 9; fi
warp_manage domains replace example.com new.example
warp_domain_selected new.example
if warp_domain_selected example.com; then exit 9; fi
touch "$SANDBOX/fail-once"
if warp_manage domains remove new.example; then exit 9; fi
warp_domain_selected new.example
grep -Fxq new.example "$WARP_LIST"
warp_manage domains remove new.example
if warp_domain_selected new.example; then exit 9; fi
printf '%s\n' '# Custom' 'chatgpt.com' > "$SANDBOX/list.txt"
warp_manage domains import "$SANDBOX/list.txt"
[[ $(cat "$WARP_DIR/domains") == chatgpt.com ]]
: > "$SANDBOX/list.txt"
warp_manage domains import "$SANDBOX/list.txt"
[[ ! -s "$WARP_DIR/domains" ]]
python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); assert c["route"]["rules"] == [{"action":"reject"}] and not c["dns"]["rules"]' "$WARP_DIR/config.json"
warp_manage domains add only.example
warp_manage enable "$profile_path"
warp_manage disable
[[ ! -e "$SANDBOX/etc/systemd/system/$WARP_WATCH" && ! -e "$SANDBOX/etc/systemd/system/$WARP_TIMER" ]]
warp_manage disable
[[ ! -e "$WARP_DIR" && ! -e "$unit_path" && ! -e "$SANDBOX/active" && -s "$profile_path" ]]
[[ $(warp_manage domains list) == only.example ]]
warp_manage domains reset
grep -Fxq google.com "$WARP_LIST"
if grep -Eq 'only.example|openai.com|chatgpt.com|anthropic.com' "$WARP_LIST"; then exit 9; fi
""", timeout=45)
        self.assertEqual(self.actions().splitlines().count("start buds-warp-split.service"), 2)
        self.assertEqual(self.actions().count("stop buds-warp-split.service"), 2)

    def journal(self, contents):
        (self.config / ".firewall_rule").write_text(contents, encoding="utf-8", newline="\n")

    def certificates(self):
        def openssl(*args):
            subprocess.run([OPENSSL, *args], check=True, capture_output=True)
        for filename, subject in (("server", "node.example.com"), ("ca", "Test CA")):
            openssl("req", "-new", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-nodes", "-days", "1", "-subj", "/CN=" + subject,
                    "-keyout", str(self.config / (filename + ".key")),
                    "-out", str(self.config / (filename + ".crt")))
        openssl("req", "-new", "-key", str(self.config / "server.key"), "-subj", "/CN=node.example.com",
                "-out", str(self.directory / "node.csr"))
        openssl("x509", "-req", "-in", str(self.directory / "node.csr"), "-days", "1",
                "-CA", str(self.config / "ca.crt"), "-CAkey", str(self.config / "ca.key"),
                "-set_serial", "2", "-out", str(self.directory / "signed.crt"))

    def node_config(self, public="19957", local="24443"):
        (self.config / "config.yaml").write_text(
            f'listen: :{local}\nauth:\n  password: "test-password"\n'
            'obfs:\n  type: salamander\n  salamander:\n    password: "test-obfs"\n', encoding="utf-8")
        (self.config / "client.yaml").write_text(
            f'server: node.example.com:{public}\ntls:\n  sni: node.example.com\n  insecure: false\n', encoding="utf-8")

    def test_real_certificates_and_export_consistency(self):
        self.certificates()
        self.node_config()
        for source in ("buds", "install.sh"):
            self.shell("is_cert_self_signed\n", source)
        output = self.shell("link\nclient\n")
        self.assertIn("node.example.com:19957?sni=", output)
        self.assertIn("pinSHA256=", output)
        self.assertRegex(output, r":19957/\?sni=node\.example\.com&pinSHA256=[0-9a-f]{64}&insecure=1")
        self.assertNotIn("allowInsecure", output)
        self.assertIn("insecure: true", output)
        shutil.copyfile(self.directory / "signed.crt", self.config / "server.crt")
        for source in ("buds", "install.sh"):
            self.shell("if is_cert_self_signed; then exit 9; fi\n", source)
        output = self.shell("link\nclient\n")
        self.assertNotIn("allowInsecure", output)
        self.assertNotIn("insecure=", output)
        self.assertIn("insecure: false", output)
        self.assertNotIn("insecure=1", output)

    def test_installer_yaml_uses_same_cert_predicate(self):
        def predicate(path):
            text = (ROOT / path).read_text(encoding="utf-8")
            return re.search(r"is_cert_self_signed\(\) \{.*?\n\}", text, re.S).group()
        self.assertEqual(predicate("buds"), predicate("install.sh"))
        self.certificates()
        # Stop setup_cli after YAML generation, before deploying the global CLI.
        self.sources["install.sh"] = self.sources["install.sh"].split("    # 生成极客优雅的全局管理命令")[0] + "\n}\n"
        self.shell("DOMAIN=node.example.com; CLIENT_PORT_STR=19957; AUTH_PASSWORD=pass; OBFS_PASSWORD=obfs\nsetup_cli\n", "install.sh")
        self.assertIn("insecure: true", (self.config / "client.yaml").read_text(encoding="utf-8"))
        self.assertEqual((self.config / ".public_port").read_text(encoding="utf-8").strip(), "19957")

    def test_invalid_certificate_does_not_disable_validation(self):
        (self.config / "server.crt").write_text("invalid certificate")
        self.shell("if is_cert_self_signed; then exit 9; fi\n", "install.sh")

    def test_installer_uses_embedded_cli_instead_of_a_sibling_file(self):
        self.shell("""
mkdir -p "$SANDBOX/usr/local/bin"
cd "$SANDBOX"
printf 'unsigned sibling\n' > buds
DOMAIN=node.example.com; CLIENT_PORT_STR=19957; AUTH_PASSWORD=pass; OBFS_PASSWORD=obfs
setup_cli
""", "install.sh")
        installed_cli = (self.directory / "usr/local/bin/buds").read_text(encoding="utf-8")
        version_line = re.search(r'^SCRIPT_VERSION="[0-9]+\.[0-9]+\.[0-9]+"$', self.sources["install.sh"], re.M)
        self.assertIsNotNone(version_line)
        self.assertIn(version_line.group(), installed_cli.splitlines())
        self.assertNotIn("unsigned sibling", installed_cli)

    def test_init_detection_requires_commands_and_runtime(self):
        for source in ("buds", "install.sh"):
            self.shell("""
mkdir -p "$SANDBOX/etc/init.d" "$SANDBOX/run/systemd/system"
command() { if [[ "$1" == -v && "$2" =~ ^(systemctl|rc-service|rc-update|openrc-run)$ ]]; then return 1; fi; builtin command "$@"; }
if has_systemd || has_openrc; then exit 9; fi
""", source)
        target = (self.directory / "run/systemd").resolve()
        self.assertTrue(target.is_relative_to(self.directory.resolve()))
        shutil.rmtree(target)
        self.shell("detect_init_system\n[[ \"$INIT_SYSTEM\" == other ]]\n", "install.sh")
        self.shell("""
mkdir -p "$SANDBOX/run/openrc"; touch "$SANDBOX/run/openrc/softlevel"
has_openrc
detect_init_system
[[ "$INIT_SYSTEM" == openrc ]]
""", "install.sh")
        self.shell('mkdir -p "$SANDBOX/run/systemd/system"\nhas_systemd\ndetect_init_system\n[[ "$INIT_SYSTEM" == systemd ]]\n', "install.sh")

    def test_openrc_cli_controls(self):
        self.shell('mkdir -p "$SANDBOX/run/openrc"; touch "$SANDBOX/run/openrc/softlevel"\nstart\nstop\nrestart\n')
        self.assertEqual(self.actions().splitlines(), [
            "rc-service hysteria-server start", "rc-service hysteria-server stop", "rc-service hysteria-server restart"])

    def test_systemd_direct_download_gets_complete_service(self):
        self.shell("INIT_SYSTEM=systemd\nconfigure_service\n", "install.sh")
        unit = (self.directory / "etc/systemd/system/hysteria-server.service").read_text(encoding="utf-8")
        self.assertIn("ExecStart=", unit)
        self.assertIn("hysteria server --config", unit)
        self.assertIn("WantedBy=multi-user.target", unit)
        self.assertIn("AmbientCapabilities=CAP_NET_BIND_SERVICE", unit)
        self.assertNotIn("CAP_NET_ADMIN", unit)
        self.assertTrue((self.directory / "etc/systemd/system/hysteria-server.service.d/override.conf").exists())
        self.assertIn("systemctl daemon-reload", self.actions())

    def test_port_hopping_retains_required_net_admin_capability(self):
        self.shell("INIT_SYSTEM=systemd; IS_PORT_HOPPING=true\nconfigure_service\n", "install.sh")
        unit = (self.directory / "etc/systemd/system/hysteria-server.service").read_text(encoding="utf-8")
        self.assertIn("CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_ADMIN", unit)
        self.assertIn("AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_ADMIN", unit)
        self.assertNotIn("CAP_NET_RAW", unit)
        self.assertNotIn("setcap", self.actions())
        self.shell("""
INIT_SYSTEM=openrc; IS_PORT_HOPPING=true
mkdir -p "$SANDBOX/etc/init.d"
id() { return 0; }
service_group_exists() { return 0; }
supervise-daemon() { return 1; }
configure_service
""", "install.sh")
        unit = (self.directory / "etc/init.d/hysteria-server").read_text(encoding="utf-8")
        self.assertIn('command_user="root:root"', unit)
        self.assertNotIn("capabilities=", unit)

    def test_openrc_capability_is_set_on_service(self):
        self.shell("""
id() { return 0; }
service_group_exists() { return 0; }
supervise-daemon() {
    [[ "$RC_SVCNAME" == hysteria-server && "$*" == 'hysteria-server --help' ]] || return 1
    printf '%s\\n' '--capabilities'
}
mkdir -p "$SANDBOX/etc/init.d" "$SANDBOX/usr/local/bin"
touch "$SANDBOX/usr/local/bin/hysteria"
INIT_SYSTEM=openrc; IS_PORT_HOPPING=true
configure_service
""", "install.sh")
        unit = (self.directory / "etc/init.d/hysteria-server").read_text(encoding="utf-8")
        self.assertIn('command_user="hysteria:hysteria"', unit)
        self.assertIn('capabilities="^cap_net_admin"', unit)
        self.assertNotIn("cap_net_raw", unit)
        self.assertNotIn("setcap", self.actions())

    def test_openrc_single_port_omits_capability_option(self):
        self.shell("""
id() { return 0; }
service_group_exists() { return 0; }
mkdir -p "$SANDBOX/etc/init.d"
INIT_SYSTEM=openrc; IS_PORT_HOPPING=false
configure_service
""", "install.sh")
        unit = (self.directory / "etc/init.d/hysteria-server").read_text(encoding="utf-8")
        self.assertIn('command_user="hysteria:hysteria"', unit)
        self.assertNotIn("capabilities=", unit)

    def test_openrc_missing_user_uses_root_fallback(self):
        self.shell('id() { return 1; }\nmkdir -p "$SANDBOX/etc/init.d" "$SANDBOX/usr/local/bin"; touch "$SANDBOX/usr/local/bin/hysteria"\nINIT_SYSTEM=openrc; IS_PORT_HOPPING=true\nconfigure_service\n', "install.sh")
        unit = (self.directory / "etc/init.d/hysteria-server").read_text(encoding="utf-8")
        self.assertIn('command_user="root:root"', unit)
        self.assertNotIn("cap_net_admin", unit)

    def test_busybox_creates_dedicated_service_group_before_user(self):
        self.shell("""
service_group_exists() { return 1; }
id() { return 1; }
command() {
    if [[ "$1" == -v && "$2" =~ ^(groupadd|useradd)$ ]]; then return 1; fi
    builtin command "$@"
}
addgroup() { echo "addgroup $*" >> "$ACTION_FILE"; }
adduser() { echo "adduser $*" >> "$ACTION_FILE"; }
ensure_service_account
""", "install.sh")
        self.assertEqual(self.actions().splitlines(), [
            "addgroup -S hysteria",
            "adduser -S -D -H -G hysteria -s /sbin/nologin hysteria",
        ])

    def test_start_service_reloads_new_configuration(self):
        self.shell("INIT_SYSTEM=systemd\nstart_service\n", "install.sh")
        actions = self.actions()
        self.assertIn("systemctl enable hysteria-server", actions)
        self.assertIn("systemctl restart hysteria-server", actions)

    def test_no_init_container_gets_lightweight_runner(self):
        self.shell('mkdir -p "$SANDBOX/usr/local/bin"\nINIT_SYSTEM=other\nconfigure_service\n', "install.sh")
        self.assertTrue((self.directory / "usr/local/bin/hysteria-service").exists())
        self.assertNotIn("rc-service", self.actions())

    def test_nat_public_port_collection_and_defaults(self):
        common = """
validate_domain() { :; }
generate_random_port() { echo 24443; }
generate_random_string() { echo 0123456789abcdef01234567; }
check_port_available() { return 0; }
IS_NAT=true; IS_CONTAINER=true
"""
        self.shell(common + """collect_parameters <<'INPUT'
node.example.com
24443
bad
443
INPUT
[[ "$LISTEN_STR" == :24443 && "$CLIENT_PORT_STR" == 443 && "$UFW_PORT_RULE" == 24443/udp ]]
""", "install.sh")
        self.shell(common + """collect_parameters <<'INPUT'
node.example.com
24443
bad

INPUT
[[ "$CLIENT_PORT_STR" == 24443 ]]
""", "install.sh")

    def test_nat_range_export_and_missing_client_recovery(self):
        self.certificates()
        self.node_config(public="30000-30009", local="20000-20009")
        output = self.shell("link\n")
        self.assertIn("node.example.com:30000?sni=", output)
        self.assertIn("&mport=30000-30009", output)
        (self.config / ".public_port").write_text("30000-30009\n")
        (self.config / "client.yaml").unlink()
        output = self.shell("client\n")
        self.assertIn("server: node.example.com:30000-30009", output)
        self.assertIn("insecure: true", output)

    def test_port_boundaries(self):
        self.shell("""
[[ "$(normalize_ports 00080)" == 80 ]]
[[ "$(normalize_ports 20000:20009)" == 20000-20009 ]]
[[ "$(normalize_ports 1-65535)" == 1-65535 ]]
for input in 0 65536 18446744073709553664 20000-20000 30000-20000 abc 000080; do
  if normalize_ports "$input"; then exit 9; fi
done
if normalize_ports 443 1024; then exit 9; fi
""", "install.sh")

    def test_repeat_install_opens_menu_without_overwriting(self):
        self.node_config()
        original = (self.config / "config.yaml").read_bytes()
        cli = self.directory / "usr/local/bin/buds"
        cli.parent.mkdir(parents=True)
        cli.write_text('#!/usr/bin/env bash\nprintf "MANAGEMENT:%s\\n" "$1"\n')
        cli.chmod(0o755)
        output = self.shell("check_root() { :; }\ndetect_virtualization() { exit 9; }\nmain\n", "install.sh")
        self.assertIn("MANAGEMENT:hy2", output)
        self.assertEqual(original, (self.config / "config.yaml").read_bytes())

    def test_existing_config_without_cli_is_protected(self):
        self.node_config()
        original = (self.config / "config.yaml").read_bytes()
        self.shell("check_root() { :; }\nmain\n", "install.sh", expected=1)
        self.assertEqual(original, (self.config / "config.yaml").read_bytes())

    def test_certificate_failure_preserves_other_services(self):
        for nginx_running in (True, False):
            self.shell(f"""
IS_NAT=false; IS_CONTAINER=false; HAVE_CERTBOT=true; DOMAIN=node.example.com
mkdir -p "$SANDBOX/webroot"
curl() {{ return 7; }}
is_nginx_running() {{ return {0 if nginx_running else 1}; }}
is_port_80_listening() {{ return 0; }}
find_nginx_webroot() {{ echo "$SANDBOX/webroot"; }}
certbot() {{ echo "certbot $*" >> "$ACTION_FILE"; return 1; }}
generate_self_signed_cert() {{ echo self-signed >> "$ACTION_FILE"; }}
setup_certificates <<<'1'
""", "install.sh")
            actions = self.actions()
            self.assertIn("self-signed", actions)
            for forbidden in ("stop", "pkill", "killall", "--standalone", "systemctl", "rc-service"):
                self.assertNotIn(forbidden, actions)
            if nginx_running:
                self.assertIn("--nginx", actions)
                self.assertIn("--webroot", actions)

    def test_standalone_only_with_free_port(self):
        self.shell("""
IS_NAT=false; IS_CONTAINER=false; HAVE_CERTBOT=true; DOMAIN=node.example.com
is_nginx_running() { return 1; }; is_port_80_listening() { return 1; }
certbot() { echo "certbot $*" >> "$ACTION_FILE"; return 1; }
generate_self_signed_cert() { echo self-signed >> "$ACTION_FILE"; }
setup_certificates <<<'1'
""", "install.sh")
        self.assertIn("--standalone", self.actions())
        self.assertIn("self-signed", self.actions())

    def test_ufw_preserves_existing_and_records_only_added_rule(self):
        self.shell("""
ufw() { [[ "$1" == status ]] && { printf 'Status: active\\n24443/udp ALLOW Anywhere # existing\\n'; return 0; }; echo "ufw $*" >> "$ACTION_FILE"; }
add_ufw_rule 24443/udp
add_ufw_rule 80/tcp
""", "install.sh")
        self.assertEqual(self.actions().strip(), "ufw allow in proto tcp from 0.0.0.0/0 to any port 80 comment buds-hy2")
        self.assertEqual((self.config / ".firewall_rule").read_text(encoding="utf-8"), "ufw|4|runtime|80/tcp\n")

    def test_ufw_cleanup_deletes_only_owned_numbered_rules(self):
        self.journal("ufw|-|runtime|24443/udp\n")
        self.shell("""
ufw() {
 if [[ "$1" == status ]]; then
   printf 'Status: active\\n[ 1] 24443/udp ALLOW IN Anywhere # existing\\n[ 2] 24443/udp ALLOW IN Anywhere # buds-hy2\\n[ 3] 24443/udp (v6) ALLOW IN Anywhere (v6) # buds-hy2\\n'
 else echo "ufw $*" >> "$ACTION_FILE"; fi
}
cleanup_firewall
""")
        self.assertEqual(self.actions().splitlines(), ["ufw --force delete 3", "ufw --force delete 2"])
        self.assertFalse((self.config / ".firewall_rule").exists())

    def test_disabled_ufw_checks_saved_comment(self):
        self.journal("ufw|-|runtime|24443/udp\n")
        self.shell("""
ufw() {
 if [[ "$1" == status ]]; then echo 'Status: inactive'
 elif [[ "$1" == show ]]; then echo "ufw allow 24443/udp comment 'buds-hy2'"
 else echo "ufw $*" >> "$ACTION_FILE"; fi
}
cleanup_firewall
""")
        self.assertEqual(self.actions().strip(), "ufw --force delete allow 24443/udp comment buds-hy2")

    def test_firewall_cleanup_failure_has_no_plain_fallback(self):
        self.journal("iptables|INPUT|runtime|24443/udp\n")
        self.shell("""
iptables() { echo "iptables $*" >> "$ACTION_FILE"; [[ "$1" == -C ]]; }
cleanup_firewall
""", expected=1)
        self.assertTrue((self.config / ".firewall_rule").exists())
        self.assertEqual(len(self.actions().splitlines()), 2)
        self.assertTrue(all("--comment buds-hy2" in line for line in self.actions().splitlines()))

    def test_disabled_ufw_mixed_ownership_keeps_record(self):
        self.journal("ufw|-|runtime|24443/udp\n")
        self.shell("""
ufw() {
 if [[ "$1" == status ]]; then echo 'Status: inactive'
 elif [[ "$1" == show ]]; then
   echo "ufw allow 24443/udp comment 'buds-hy2'"
   echo "ufw allow 24443/udp comment 'existing'"
 else echo "ufw $*" >> "$ACTION_FILE"; fi
}
cleanup_firewall
""", expected=1)
        self.assertEqual(self.actions(), "")
        self.assertTrue((self.config / ".firewall_rule").exists())

    def test_iptables_saved_cleanup_is_retried_even_after_rule_disappears(self):
        self.journal("iptables|INPUT|runtime|24443/udp\n")
        save = self.directory / "etc/init.d/iptables"
        save.parent.mkdir(parents=True)
        save.write_text('#!/usr/bin/env bash\ntouch ' + shlex.quote(self.sandbox + '/saved') + '\n', newline="\n")
        save.chmod(0o755)
        self.shell('iptables() { return 1; }\ncleanup_firewall\n')
        self.assertTrue((self.directory / "saved").exists())
        self.assertFalse((self.config / ".firewall_rule").exists())

    def test_successful_uninstall_removes_node_metadata_and_reinstall_is_fresh(self):
        self.node_config()
        (self.config / ".public_port").write_text("19957\n")
        binary_dir = self.directory / "usr/local/bin"
        binary_dir.mkdir(parents=True)
        for name in ("buds", "hysteria"):
            (binary_dir / name).write_text("old-install")
        os.link(binary_dir / "buds", binary_dir / "hy2")
        runner = binary_dir / "hysteria-service"
        runner.write_text('#!/usr/bin/env bash\n[[ "$1" == stop ]]\n', encoding="utf-8", newline="\n")
        runner.chmod(0o755)
        self.shell("uninstall <<<'y'\n")
        self.assertFalse(self.config.exists())
        self.assertTrue(all(not (binary_dir / name).exists() for name in ("buds", "hy2", "hysteria", "hysteria-service")))
        self.shell("""
check_root() { :; }
detect_virtualization() { :; }; detect_init_system() { :; }
install_dependencies() { :; }; setup_certificates() { :; }
install_official_core() { :; }; tune_kernel_network() { :; }
configure_service() { :; }; configure_firewall() { :; }; start_service() { :; }
setup_cli() { :; }; display_summary() { :; }
collect_parameters() { DOMAIN=new.example.com; AUTH_PASSWORD=new-password; }
generate_server_config() { mkdir -p "$CONFIG_DIR"; printf '%s\\n' "$DOMAIN" "$AUTH_PASSWORD" > "$CONFIG_FILE"; }
main
""", "install.sh")
        self.assertEqual((self.config / "config.yaml").read_text(encoding="utf-8"), "new.example.com\nnew-password\n")

    def test_firewalld_runtime_and_permanent_ownership(self):
        self.shell("""
command() { if [[ "$1" == -v && "$2" == ufw ]]; then return 1; fi; builtin command "$@"; }
firewall-cmd() {
 case "$*" in
  --state) return 0;;
  --get-default-zone) echo public;;
  *--query-port=*) [[ "$*" != *--permanent* ]];;
  *) echo "firewall-cmd $*" >> "$ACTION_FILE";;
 esac
}
UFW_PORT_RULE=24443/udp
configure_firewall
""", "install.sh")
        self.assertEqual((self.config / ".firewall_rule").read_text(encoding="utf-8"), "firewalld|public|permanent|24443/udp\n")
        self.assertNotIn("--reload", self.actions())
        self.shell('firewall-cmd() { echo "firewall-cmd $*" >> "$ACTION_FILE"; }\ncleanup_firewall\n')
        self.assertIn("--permanent --remove-port=24443/udp", self.actions())
        self.assertNotIn("--reload", self.actions())

    def test_iptables_existing_or_failed_rule_is_not_claimed(self):
        for existing in (True, False):
            self.shell(f"""
command() {{ if [[ "$1" == -v && "$2" =~ ^(ufw|firewall-cmd)$ ]]; then return 1; fi; builtin command "$@"; }}
iptables() {{ echo "iptables $*" >> "$ACTION_FILE"; return {0 if existing else 1}; }}
UFW_PORT_RULE=24443/udp
configure_firewall
""", "install.sh")
            self.assertFalse((self.config / ".firewall_rule").exists())
            if not existing:
                insertions = [line for line in self.actions().splitlines() if "-I " in line]
                self.assertEqual(len(insertions), 1)
                self.assertIn("--comment buds-hy2", insertions[0])



    def test_dns_failure_falls_back_and_all_failed_is_explicit(self):
        script = """
PUBLIC_IP=203.0.113.1; DOMAIN=node.example.com
getent() { return 2; }
dig() { echo 203.0.113.1; }
validate_domain
echo REACHED_NEXT_STEP
"""
        output = self.shell(script, "install.sh")
        self.assertIn("REACHED_NEXT_STEP", output)
        self.assertNotIn("WARN:", output)
        output = self.shell("""
PUBLIC_IP=203.0.113.1; DOMAIN=missing.example
getent() { return 2; }; dig() { return 1; }
host() { return 1; }; nslookup() { return 1; }
validate_domain
echo REACHED_NEXT_STEP
""", "install.sh")
        self.assertIn("WARN:", output)
        self.assertIn("REACHED_NEXT_STEP", output)

    def test_nslookup_does_not_use_dns_server_address_as_domain_answer(self):
        output = self.shell("""
PUBLIC_IP=203.0.113.1; DOMAIN=missing.example
command() { if [[ "$1" == -v && "$2" =~ ^(getent|dig|host)$ ]]; then return 1; fi; builtin command "$@"; }
nslookup() { printf 'Server: 8.8.8.8\\nAddress: 8.8.8.8#53\\n'; return 1; }
validate_domain
""", "install.sh")
        self.assertIn("暂未查询到", output)
        self.assertNotIn("8.8.8.8", output)

    def test_missing_required_dependencies_fail_before_configuration(self):
        output = self.shell("""
command() { if [[ "$1" == -v ]]; then return 1; fi; builtin command "$@"; }
install_dependencies
echo SHOULD_NOT_REACH
""", "install.sh", expected=1)
        self.assertIn("缺少必需工具", output)
        self.assertNotIn("SHOULD_NOT_REACH", output)

    def test_certbot_is_optional_and_arch_does_not_refresh_or_upgrade_system(self):
        self.shell("""
command() { if [[ "$1" == -v && "$2" =~ ^(apt-get|apk|dnf|yum|certbot)$ ]]; then return 1; fi; builtin command "$@"; }
pacman() { echo "pacman $*" >> "$ACTION_FILE"; }
pgrep() { return 1; }
install_dependencies
[[ "$HAVE_CERTBOT" == false ]]
""", "install.sh")
        self.assertTrue(self.actions())
        for command in self.actions().splitlines():
            self.assertIn("pacman -S --needed --noconfirm", command)
            self.assertNotIn("-Sy", command)
            self.assertNotIn("-Su", command)
        self.assertNotIn("openssl certbot", self.actions())

    def test_ufw_restricted_source_and_outbound_rules_do_not_count_as_open(self):
        for rule in ("24443/udp ALLOW IN 192.0.2.10", "24443/udp ALLOW OUT Anywhere"):
            self.shell(f"""
ufw() {{ if [[ "$1" == status ]]; then printf 'Status: active\\n{rule}\\n'; else echo "ufw $*" >> "$ACTION_FILE"; fi; }}
add_ufw_rule 24443/udp
""", "install.sh")
            self.assertIn("from 0.0.0.0/0 to any port 24443", self.actions())

    def test_ufw_ipv4_add_does_not_overwrite_existing_ipv6_rule(self):
        config = self.directory / "etc/default/ufw"
        config.parent.mkdir(parents=True)
        config.write_text("IPV6=yes\n", newline="\n")
        self.shell("""
ufw() {
 if [[ "$1" == status ]]; then printf 'Status: active\\n24443/udp (v6) ALLOW IN Anywhere (v6) # existing\\n'
 else echo "ufw $*" >> "$ACTION_FILE"; fi
}
add_ufw_rule 24443/udp
""", "install.sh")
        self.assertIn("from 0.0.0.0/0", self.actions())
        self.assertNotIn("from ::/0", self.actions())
        self.assertEqual((self.config / ".firewall_rule").read_text(encoding="utf-8"), "ufw|4|runtime|24443/udp\n")

    def test_lightweight_failed_restart_returns_failure(self):
        output = self.shell("""
mkdir -p "$SANDBOX/usr/local/bin" "$SANDBOX/var/log"
INIT_SYSTEM=other; configure_service
pgrep() { return 1; }; nohup() { return 1; }
export -f pgrep nohup sleep
bash "$SANDBOX/usr/local/bin/hysteria-service" restart
""", "install.sh", expected=1)
        self.assertNotIn("重启完成", output)

    def test_lightweight_start_stop_restart_checks_own_process(self):
        self.shell("""
mkdir -p "$SANDBOX/usr/local/bin" "$SANDBOX/var/log"
INIT_SYSTEM=other; configure_service
pgrep() { [[ -f "$SANDBOX/running" ]]; }
nohup() { touch "$SANDBOX/running"; }
pkill() { rm -f "$SANDBOX/running"; }
sleep() { wait; }
export SANDBOX
export -f pgrep nohup pkill sleep
bash "$SANDBOX/usr/local/bin/hysteria-service" start
bash "$SANDBOX/usr/local/bin/hysteria-service" restart
bash "$SANDBOX/usr/local/bin/hysteria-service" stop
[[ ! -f "$SANDBOX/running" ]]
""", "install.sh")

    def test_uninstall_removes_only_own_startup_line(self):
        self.node_config()
        startup = self.directory / "etc/rc.local"
        startup.write_text(
            "#!/bin/sh\necho keep-this\n" + self.sandbox + "/usr/local/bin/hysteria-service start\nexit 0\n",
            newline="\n",
        )
        self.shell("uninstall <<<'y'\n")
        self.assertEqual(startup.read_text(encoding="utf-8"), "#!/bin/sh\necho keep-this\nexit 0\n")

    def test_self_signed_pin_matches_der_sha256_and_is_exported(self):
        import hashlib
        self.certificates()
        self.node_config()
        der = subprocess.check_output(
            [OPENSSL, "x509", "-in", str(self.config / "server.crt"), "-outform", "DER"]
        )
        expected = hashlib.sha256(der).hexdigest()
        for source in ("buds", "install.sh"):
            self.assertEqual(self.shell("get_cert_pin\n", source).strip(), expected)
        output = self.shell("link\nclient\nclient\n")
        self.assertIn("&pinSHA256=" + expected, output)
        yaml = (self.config / "client.yaml").read_text(encoding="utf-8")
        self.assertEqual(yaml.count("pinSHA256:"), 1)
        self.assertIn("pinSHA256: " + expected, yaml)
        shutil.copyfile(self.directory / "signed.crt", self.config / "server.crt")
        output = self.shell("link\nclient\n")
        self.assertNotIn("pinSHA256", output)
        self.assertIn("insecure: false", output)

    def test_split_legacy_client_recovers_nat_port_and_credentials_without_losing_options(self):
        self.node_config()
        path = self.config / "client.yaml"
        path.write_text('server: node.example.com\nnode.example.com:19957-19959\nauth: ""\n'
                        'tls:\n  sni: node.example.com\nnode.example.com\n  insecure: false\n'
                        'obfs:\n  type: salamander\n  salamander:\n    password: ""\n'
                        'socks5:\n  listen: 127.0.0.1:1088\n', encoding="utf-8")
        self.assertEqual(self.shell("get_public_ports\n").strip(), "19957-19959")
        self.shell("client >/dev/null\n")
        recovered = path.read_text(encoding="utf-8")
        self.assertIn("server: node.example.com:19957-19959\n", recovered)
        self.assertNotIn("\nnode.example.com", recovered)
        self.assertIn('auth: "test-password"', recovered)
        self.assertIn('password: "test-obfs"', recovered)
        self.assertIn("127.0.0.1:1088", recovered)
        self.shell("client >/dev/null\n")
        self.assertEqual(path.read_text(encoding="utf-8"), recovered)

    def test_pin_is_added_when_existing_yaml_has_no_tls_block(self):
        self.certificates()
        self.node_config()
        (self.config / "client.yaml").write_text(
            "server: node.example.com:19957\nauth: keep-me\n", newline="\n"
        )
        self.shell("client\n")
        result = (self.config / "client.yaml").read_text(encoding="utf-8")
        self.assertIn("auth: keep-me", result)
        self.assertIn("pinSHA256:", result)
        self.assertIn("insecure: true", result)

    def test_sing_box_export_is_valid_and_requires_self_signed_pin(self):
        self.certificates()
        self.node_config(public="19957-19959")
        output = self.shell("link\nclient\n")
        self.assertRegex(output, r":19957-19959/\?sni=[^&]+&pinSHA256=[0-9a-f]{64}&insecure=1")
        outbound = json.loads(re.search(r"(?ms)^\{\n.*?^\}", output).group())
        self.assertEqual(outbound["server_ports"], ["19957:19959"])
        self.assertNotIn("server_port", outbound)
        self.assertFalse(outbound["tls"]["insecure"])
        self.assertRegex(outbound["tls"]["certificate_public_key_sha256"][0], r"^[A-Za-z0-9+/]{43}=$")
        output = self.shell("get_spki_pin() { return 1; }\nclient\n")
        self.assertIn("已跳过 sing-box 配置", output)
        self.assertNotIn('"type": "hysteria2"', output)

    def test_pin_failure_refuses_unverified_self_signed_export(self):
        self.certificates()
        self.node_config()
        for action in ("link", "client"):
            output = self.shell("get_cert_pin() { return 1; }\n" + action + "\n", expected=1)
            self.assertNotIn("hysteria2://", output)

    def download_fixture(self, digest=None, valid_version=True, valid_binary=True):
        import hashlib
        payload = "test-core-fixture"
        digest = digest or hashlib.sha256(payload.encode()).hexdigest()
        version = "app/v2.13.0" if valid_version else "unexpected"
        validation = 0 if valid_binary else 1
        return f"""
EXPECTED_DIGEST={shlex.quote(digest)}
PAYLOAD={shlex.quote(payload)}
uname() {{ echo x86_64; }}
validate_core_binary() {{ echo VALIDATE >> "$ACTION_FILE"; return {validation}; }}
curl() {{
 local url="" output=""
 while (( $# )); do
  case "$1" in
   -o) shift; output="$1";;
   https://*) url="$1";;
  esac
  shift
 done
 echo "curl $url" >> "$ACTION_FILE"
 case "$url" in
  */releases/latest) printf 'HTTP/2 302\\nlocation: https://github.com/HyNetworks/hysteria/releases/tag/{version}\\n';;
  */hashes.txt) printf '%s  build/hysteria-linux-amd64\\n' "$EXPECTED_DIGEST" > "$output";;
  */hysteria-linux-amd64) printf '%s' "$PAYLOAD" > "$output";;
  *) return 1;;
 esac
}}
"""

    def test_download_hash_mismatch_preserves_old_binary_and_never_executes(self):
        binary = self.directory / "usr/local/bin/hysteria"
        binary.parent.mkdir(parents=True)
        binary.write_text("existing-core")
        self.shell(self.download_fixture(digest="0" * 64) + "install_official_core\n", "install.sh", expected=1)
        self.assertEqual(binary.read_text(encoding="utf-8"), "existing-core")
        self.assertNotIn("VALIDATE", self.actions())
        self.assertFalse(list(binary.parent.glob(".buds-hy2-download.*")))

    def test_verified_download_is_fixed_version_and_temp_is_removed(self):
        self.shell(self.download_fixture() + "install_official_core\n", "install.sh")
        binary = self.directory / "usr/local/bin/hysteria"
        self.assertEqual(binary.read_text(encoding="utf-8"), "test-core-fixture")
        self.assertIn("VALIDATE", self.actions())
        downloads = [line for line in self.actions().splitlines() if "/download/" in line]
        self.assertEqual(len(downloads), 2)
        self.assertTrue(all("/download/app/v2.13.0/" in line for line in downloads))
        self.assertFalse(list(binary.parent.glob(".buds-hy2-download.*")))

    def test_invalid_metadata_or_nonrunning_binary_cannot_replace_core(self):
        binary = self.directory / "usr/local/bin/hysteria"
        binary.parent.mkdir(parents=True)
        binary.write_text("existing-core")
        for fixture in (self.download_fixture(valid_version=False), self.download_fixture(valid_binary=False)):
            self.shell(fixture + "install_official_core\n", "install.sh", expected=1)
            self.assertEqual(binary.read_text(encoding="utf-8"), "existing-core")
            self.assertFalse(list(binary.parent.glob(".buds-hy2-download.*")))

    def test_non_elf_download_is_not_executed(self):
        payload = self.directory / "payload"
        payload.write_text('#!/usr/bin/env bash\necho EXECUTED\n', newline="\n")
        payload.chmod(0o755)
        output = self.shell('if validate_core_binary "$SANDBOX/payload"; then exit 9; fi\n', "install.sh")
        self.assertNotIn("EXECUTED", output)

    def test_existing_renewal_timer_is_enabled_without_duplicate(self):
        self.shell("""
has_systemd() { return 0; }
certbot() { :; }
systemctl() { echo "systemctl $*" >> "$ACTION_FILE"; }
configure_renewal
""", "install.sh")
        self.assertIn("enable --now certbot.timer", self.actions())
        self.assertFalse((self.directory / "etc/systemd/system/buds-hy2-renew.timer").exists())

    def test_missing_renewal_timer_gets_owned_service_and_timer(self):
        self.shell("""
mkdir -p "$SANDBOX/etc/systemd/system"
has_systemd() { return 0; }
certbot() { :; }
systemctl() { echo "systemctl $*" >> "$ACTION_FILE"; [[ "$1" != cat ]]; }
configure_renewal
""", "install.sh")
        unit = (self.directory / "etc/systemd/system/buds-hy2-renew.service").read_text(encoding="utf-8")
        self.assertIn("renew --quiet --run-deploy-hooks", unit)
        self.assertIn("enable --now buds-hy2-renew.timer", self.actions())

    def test_existing_cron_renewal_is_reused(self):
        path = self.directory / "etc/cron.d/foreign-certbot"
        path.parent.mkdir(parents=True)
        contents = "0 1 * * * root /usr/bin/certbot renew\n"
        path.write_text(contents, newline="\n")
        self.shell("""
has_systemd() { return 0; }
certbot() { :; }; systemctl() { return 1; }
ensure_cron_running() { echo CRON_READY >> "$ACTION_FILE"; }
configure_renewal
""", "install.sh")
        self.assertIn("CRON_READY", self.actions())
        self.assertEqual(path.read_text(encoding="utf-8"), contents)
        self.assertFalse((self.directory / "etc/systemd/system/buds-hy2-renew.timer").exists())

    def test_owned_cron_job_is_idempotent_and_uninstall_preserves_other_jobs(self):
        root_cron = self.directory / "root-cron"
        original = "5 1 * * * echo keep-this\n"
        root_cron.write_text(original, newline="\n")
        common = """
crontab() { if [[ "$1" == -l ]]; then cat "$SANDBOX/root-cron"; else cat > "$SANDBOX/root-cron"; fi; }
"""
        self.shell(common + """
certbot() { :; }
ensure_cron_running() { return 0; }
configure_renewal
configure_renewal
""", "install.sh")
        self.assertEqual(root_cron.read_text(encoding="utf-8").count("# buds-hy2-renew"), 1)
        self.shell(common + "cleanup_renewal\n")
        self.assertEqual(root_cron.read_text(encoding="utf-8"), original)

    def test_crontab_read_failure_never_overwrites_other_jobs(self):
        self.shell("""
crontab() { if [[ "$1" == -l ]]; then echo 'permission denied' >&2; return 1; else echo OVERWRITE >> "$ACTION_FILE"; fi; }
cleanup_renewal
""", expected=1)
        self.assertNotIn("OVERWRITE", self.actions())

    def test_main_content_update_and_failed_download_preserve_working_cli(self):
        cli = self.directory / "usr/local/bin/buds"
        cli.parent.mkdir(parents=True)
        initial = '#!/usr/bin/env bash\nSCRIPT_VERSION="1.8.0"\necho old\n'
        cli.write_text(initial)
        fixture = self.directory / "repo"
        valid = initial.replace('echo old', 'echo "buds-hy2 v1.8.0"') + '# end buds-hy2 CLI\n'
        mock = """flock() { :; }
curl() { [[ "$*" == *"/main/buds "* ]] && cp "$SANDBOX/repo" "${!#}"; }
"""
        for content in ("<html>", valid.replace("# end buds-hy2 CLI", ""), valid.replace("echo ", "if then ")):
            fixture.write_text(content, newline="\n")
            self.shell(mock + "update_script", expected=1)
            self.assertEqual(cli.read_text(), initial)
        fixture.write_text(valid, newline="\n")
        self.assertIn("可更新", self.shell(mock + "update_script check"))
        self.assertEqual(cli.read_text(), initial)
        self.shell(mock + "update_script")
        self.assertEqual(cli.read_text(), valid)
        self.assertEqual(cli.with_name("buds.previous").read_text(), initial)
        self.assertIn("已与 main 一致", self.shell(mock + "update_script"))
        self.shell("flock() { :; }; curl() { return 22; }; update_script", expected=1)
        self.assertEqual(cli.read_text(), valid)

    def test_hourly_timer_is_idempotent_and_preserves_custom_units(self):
        self.shell("""has_systemd() { :; }; flock() { :; }
mkdir -p "$SANDBOX/etc/systemd/system"
auto_update enable
auto_update enable
timer="$SANDBOX/etc/systemd/system/buds-hy2-update.timer"
grep -Fxq OnCalendar=hourly "$timer"
echo custom >> "$timer"
if auto_update disable; then exit 9; fi
grep -Fxq custom "$timer"
sed -i '/^custom$/d' "$timer"
auto_update disable
[[ ! -e "$timer" ]]
""")

    @unittest.skipUnless(os.name == "posix", "requires Linux flock")
    def test_concurrent_updates_install_once_and_keep_original_backup(self):
        cli = self.directory / "usr/local/bin/buds"
        cli.parent.mkdir(parents=True)
        cli.write_text("old cli\n")
        candidate = self.directory / "repo"
        candidate.write_text('#!/usr/bin/env bash\nSCRIPT_VERSION="1.8.0"\necho "buds-hy2 v1.8.0"\n# end buds-hy2 CLI\n')
        self.shell('''
curl() { command sleep 0.2; cp "$SANDBOX/repo" "${!#}"; }
update_script & a=$!
update_script & b=$!
wait "$a"; wait "$b"
''')
        self.assertEqual(cli.read_bytes(), candidate.read_bytes())
        self.assertEqual(cli.with_name("buds.previous").read_text(), "old cli\n")

    def test_disabled_ufw_matches_proto_from_format(self):
        self.journal("ufw|4|runtime|24443/udp\n")
        self.shell("""
ufw() {
 if [[ "$1" == status ]]; then echo 'Status: inactive'
 elif [[ "$1" == show ]]; then echo "ufw allow in proto udp from 0.0.0.0/0 to any port 24443 comment 'buds-hy2'"
 else echo "ufw $*" >> "$ACTION_FILE"; fi
}
cleanup_firewall
""")
        self.assertEqual(
            self.actions().strip(),
            "ufw --force delete allow in proto udp from 0.0.0.0/0 to any port 24443 comment buds-hy2",
        )
        self.assertFalse((self.config / ".firewall_rule").exists())

    def test_uninstall_preserves_external_periodic_certbot_and_removes_logrotate(self):
        self.node_config()
        periodic = self.directory / "etc/periodic/daily/certbot-renew"
        periodic.parent.mkdir(parents=True)
        periodic.write_text("#!/bin/sh\ncertbot renew\n", encoding="utf-8")
        logrotate = self.directory / "etc/logrotate.d/hysteria"
        logrotate.parent.mkdir(parents=True)
        logrotate.write_text("/var/log/hysteria.log {}\n", encoding="utf-8")
        self.shell("uninstall <<<'y'\n")
        self.assertTrue(periodic.exists())
        self.assertFalse(logrotate.exists())

    def test_get_listen_and_url_encoding_with_special_chars(self):
        self.certificates()
        (self.config / "config.yaml").write_text(
            'listen: 0.0.0.0:8443\nauth:\n  type: password\n  password: "p@ss#1&2"\n'
            'obfs:\n  type: salamander\n  salamander:\n    password: "obf$1+2"\n'
            'masquerade:\n  type: proxy\n  proxy:\n    url: https://example.org/\n',
            encoding="utf-8",
        )
        (self.config / "client.yaml").write_text(
            'server: [2001:db8::1]:8443\ntls:\n  sni: node.example.com\n',
            encoding="utf-8",
        )
        out = self.shell("get_listen\nget_public_ports\nlink\n")
        self.assertIn("8443", out)
        self.assertIn("p%40ss%231%262@", out)
        self.assertIn("obfs-password=obf%241%2B2", out)
        self.assertIn("https://example.org/", out)

    def test_uninstall_failure_preserves_recovery_metadata(self):
        self.node_config()
        self.journal("ufw|-|runtime|24443/udp\n")
        (self.config / ".public_port").write_text("19957\n")
        unit = self.directory / "etc/systemd/system/hysteria-server.service"
        unit.parent.mkdir(parents=True)
        unit.touch()
        out = self.shell("""
has_systemd() { return 0; }
crontab() { echo "no crontab"; return 1; }
ufw() { return 1; }
uninstall 2>&1 <<<'y'
""", expected=1)
        self.assertTrue(self.config.exists())
        self.assertTrue((self.config / ".firewall_rule").exists())
        self.assertTrue(unit.exists())
        self.assertIn("防火墙清理失败", out)

    def test_uninstall_removes_owned_periodic_job_only(self):
        self.node_config()
        periodic = self.directory / "etc/periodic/daily/certbot-renew"
        periodic.parent.mkdir(parents=True)
        periodic.write_text("#!/bin/sh\n# buds-hy2-renew\ncertbot renew\n", encoding="utf-8")
        self.shell("uninstall <<<'y'\n")
        self.assertFalse(periodic.exists())

    def test_uninstall_keeps_old_firewall_journal_if_replacement_fails(self):
        self.node_config()
        journal = "ufw|-|runtime|24443/udp\n"
        self.journal(journal)
        self.shell("""
crontab() { echo "no crontab"; return 1; }
ufw() { return 1; }
mv() { return 1; }
uninstall <<<'y'
""", expected=1)
        self.assertEqual((self.config / ".firewall_rule").read_text(encoding="utf-8"), journal)

    def test_uninstall_can_retry_after_service_definition_was_removed(self):
        self.node_config()
        self.shell("""
has_systemd() { return 0; }
has_openrc() { return 1; }
systemctl() {
    case "$1" in stop|is-active) return 1 ;; esac
}
pgrep() { return 1; }
uninstall <<<'y'
""")
        self.assertFalse(self.config.exists())

    def test_cert_hook_filters_lineage_and_validates_pair_before_live_install(self):
        self.certificates()
        exported = self.directory / "etc/letsencrypt/live/node.example.com"
        exported.mkdir(parents=True)
        shutil.copy(self.directory / "signed.crt", exported / "fullchain.pem")
        shutil.copy(self.config / "server.key", exported / "privkey.pem")
        hook = self.directory / "etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh"
        self.shell(r"""
mkdir -p "$HOOK_DIR"
write_cert_hook "$HOOK_FILE" node.example.com
[[ $(cert_hook_kind "$HOOK_FILE") == current ]] || exit 9
export ACTION_FILE
export BUDS_SSL_CA_FILE="$CONFIG_DIR/ca.crt"
systemctl() { echo unexpected-service-action >> "$ACTION_FILE"; return 1; }
export -f systemctl chown
RENEWED_LINEAGE=/unrelated bash "$HOOK_FILE"
! cmp -s "$CONFIG_DIR/server.crt" "$SANDBOX/signed.crt" || exit 9
bash "$HOOK_FILE"
cmp "$CONFIG_DIR/server.crt" "$SANDBOX/signed.crt"
[[ ! -s "$ACTION_FILE" ]]
""", "install.sh")
        before = [(self.config / name).read_bytes() for name in ("server.crt", "server.key")]
        shutil.copy(self.config / "ca.key", exported / "privkey.pem")
        self.shell('export BUDS_SSL_CA_FILE="$CONFIG_DIR/ca.crt"; export -f chown; if bash "$HOOK_FILE"; then exit 9; fi', "install.sh")
        self.assertEqual(before, [(self.config / name).read_bytes() for name in ("server.crt", "server.key")])
        self.assertIn("sync_node_certificate", hook.read_text())

    def test_uninstall_preserves_other_configs_units_and_command(self):
        self.node_config()
        self.shell(r"""
has_systemd() { :; }; has_openrc() { return 1; }
dir="$SANDBOX/etc/systemd/system"
mkdir -p "$dir/hysteria-server.service.d" "$SANDBOX/usr/local/bin"
touch "$dir/hysteria-server@.service" "$dir/hysteria-server.service.d/override.conf"
touch "$CONFIG_DIR/other.yaml" "$SANDBOX/usr/local/bin/hy2"
hook="$SANDBOX/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh"
mkdir -p "$(dirname "$hook")"
printf '%s\n' '# locally maintained' > "$hook"
uninstall <<<'y'
grep -Fxq '# locally maintained' "$hook"
[[ -f "$CONFIG_DIR/other.yaml" && ! -e "$CONFIG_FILE" && -f "$SANDBOX/usr/local/bin/hy2" ]]
[[ -f "$dir/hysteria-server@.service" && -f "$dir/hysteria-server.service.d/override.conf" ]]
""")

    def test_renewal_dry_run_only_selects_the_node_certificate(self):
        self.shell("""
hook="$SANDBOX/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh"
mkdir -p "$(dirname "$hook")"
touch "$hook"
is_cert_self_signed() { return 1; }
get_domain() { echo node.example.com; }
certbot() { echo "$*" >> "$ACTION_FILE"; }
renew_test
""")
        self.assertEqual(self.actions().strip(), "renew --cert-name node.example.com --dry-run --run-deploy-hooks")

    def test_additional_node_public_port_edit_preserves_runtime_and_recovers_from_failed_save(self):
        m = self.node_manager()
        node = self.config / "nodes/work"
        node.mkdir(parents=True)
        old = {"name": "work", "domain": "node.example.com", "public_ports": "24443", "ports": "24443"}
        path = node / "client.yaml"
        original = "server: node.example.com:24443\n# custom client content\n"
        path.write_text(original)
        m.update(load_node=lambda _: old, apply_preferences=lambda *_: dict(old, public_ports="30300"),
                 check_unit_link=lambda _: None)
        args = SimpleNamespace(name="work", action="edit")
        def fail_metadata(target, value):
            if target.name == "node.json":
                raise OSError("disk full")
            target.write_text(value)
        m["atomic_text"] = fail_metadata
        with self.assertRaisesRegex(OSError, "disk full"):
            m["save_node"](args)
        self.assertEqual(path.read_text(), original)
        m["atomic_text"] = lambda target, value: target.write_text(value)
        with redirect_stdout(StringIO()):
            m["save_node"](args)
        self.assertEqual(path.read_text(), original.replace("24443", "30300"))
        self.assertEqual(json.loads((node / "node.json").read_text())["public_ports"], "30300")

    def test_random_port_and_credential_generation_fail_closed(self):
        self.shell(r"""
ss() { printf '%s\n' 'ESTAB 0 0 [::]:42000 [::]:32000'; }
if check_port_available 42000; then exit 9; fi
check_port_available 32000
check_port_available() { return 1; }
if generate_random_port; then exit 9; fi
openssl() { return 1; }
if generate_random_string; then exit 9; fi
""", "install.sh")

    def test_range_port_check_is_awk_compatible(self):
        output = self.shell("""
ss() { printf 'UNCONN 0 0 0.0.0.0:20005 0.0.0.0:* users:(("other",pid=1,fd=1))\\n'; }
validate_domain() { :; }; generate_random_port() { echo 24443; }
generate_random_string() { echo 0123456789abcdef01234567; }
IS_NAT=false; IS_CONTAINER=false
collect_parameters <<'INPUT'
node.example.com
20000-20010
21000-21010
INPUT
[[ "$LISTEN_STR" == :21000-21010 ]]
""", "install.sh")
        self.assertIn("20005", output)

    def test_cloudflare_proxy_ip_detection_and_coexistence_precheck(self):
        out = self.shell(r"""
for cf_ip in 104.16.1.2 172.64.5.6 198.41.129.1 2606:4700::6810:102; do
    is_cloudflare_proxy_ip "$cf_ip" || exit 9
done
for plain_ip in 1.1.1.1 8.8.8.8 64.188.31.169 203.0.113.10 2606:4700:4700::1111; do
    if is_cloudflare_proxy_ip "$plain_ip"; then exit 9; fi
done
ss() {
    cat <<'SS'
tcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=101,fd=6))
tcp LISTEN 0 511 [::]:443 [::]:* users:(("nginx",pid=101,fd=7))
udp UNCONN 0 0 0.0.0.0:443 0.0.0.0:* users:(("caddy",pid=202,fd=8))
SS
}
inspect_web_coexistence "  "
""")
        self.assertIn("TCP 80 (IPv4, nginx)", out)
        self.assertIn("TCP 443 (IPv6, nginx)", out)
        self.assertIn("UDP 443 已被 caddy 占用（如 HTTP/3 QUIC）", out)
        manager = self.node_manager()
        (self.config / "config.yaml").touch()
        def mock_run(*args, **kwargs):
            if args[:2] == ("ss", "-H"):
                return SimpleNamespace(stdout='UNCONN 0 0 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=101,fd=9))\n', returncode=0)
            return SimpleNamespace(stdout="0", returncode=1)
        manager["run"] = mock_run
        reserves, _ = manager["port_conflicts"]("work")
        self.assertTrue(any(span == (443, 443) and "HTTP/3" in desc for span, desc in reserves))

    def test_certificate_reuse_multi_site_webroot_and_cloudflare_dns01(self):
        self.certificates()
        openssl_bin = shlex.quote(Path(OPENSSL).as_posix())
        # Create a SAN certificate under a non-domain lineage name ("wildcard-site") covering node.example.com.
        san_cnf = self.directory / "san.cnf"
        san_cnf.write_text(
            "[req]\nprompt=no\ndistinguished_name=dn\nreq_extensions=ext\n"
            "[dn]\nCN=example.com\n[ext]\nsubjectAltName=DNS:example.com,DNS:*.example.com\n",
            encoding="utf-8",
        )
        subprocess.run([OPENSSL, "req", "-new", "-key", str(self.config / "server.key"),
                        "-config", str(san_cnf), "-out", str(self.directory / "san.csr")],
                       check=True, capture_output=True)
        subprocess.run([OPENSSL, "x509", "-req", "-in", str(self.directory / "san.csr"),
                        "-days", "30", "-CA", str(self.config / "ca.crt"), "-CAkey", str(self.config / "ca.key"),
                        "-CAcreateserial", "-extensions", "ext", "-extfile", str(san_cnf),
                        "-out", str(self.directory / "san.crt")],
                       check=True, capture_output=True)
        live = self.directory / "etc/letsencrypt/live/wildcard-site"
        live.mkdir(parents=True)
        (live / "fullchain.pem").write_bytes(
            (self.directory / "san.crt").read_bytes() + (self.config / "ca.crt").read_bytes()
        )
        shutil.copy(self.config / "server.key", live / "privkey.pem")
        # Remove pre-existing server.crt/key in config so reuse must populate them.
        (self.config / "server.crt").unlink()
        (self.config / "server.key").unlink()
        out = self.shell(f"""
openssl() {{ {openssl_bin} "$@"; }}
success() {{ echo "$*"; }}
export BUDS_SSL_CA_FILE="$CONFIG_DIR/ca.crt"
export -f openssl chown
IS_NAT=false; IS_CONTAINER=false; HAVE_CERTBOT=true; DOMAIN=node.example.com
ufw() {{ echo "ufw $*" >> "$ACTION_FILE"; return 0; }}
certbot() {{ echo "certbot $*" >> "$ACTION_FILE"; return 0; }}
configure_renewal() {{ echo renewal-ok >> "$ACTION_FILE"; }}
setup_certificates <<<'1'
get_cert_lineage node.example.com
""", "install.sh")
        self.assertIn("已安全复用现有证书 (wildcard-site)", out)
        self.assertEqual(out.splitlines()[-1], "wildcard-site")
        self.assertNotIn("certbot", self.actions())
        self.assertNotIn("ufw", self.actions())
        self.assertTrue((self.config / "server.crt").is_file())
        # Verify renew_test selects the reused lineage name ("wildcard-site") rather than domain.
        self.actions()
        (self.directory / "actions").write_text("")
        self.shell(f"""
openssl() {{ {openssl_bin} "$@"; }}
is_cert_self_signed() {{ return 1; }}
get_domain() {{ echo node.example.com; }}
certbot() {{ echo "$*" >> "$ACTION_FILE"; }}
renew_test
""")
        self.assertEqual(self.actions().strip(), "renew --cert-name wildcard-site --dry-run --run-deploy-hooks")

        # Multi-site Nginx webroot matching by server_name across sites-enabled.
        sites = self.directory / "etc/nginx/sites-enabled"
        sites.mkdir(parents=True)
        w_other = self.directory / "var/www/other"
        w_node = self.directory / "var/www/node"
        w_other.mkdir(parents=True); w_node.mkdir(parents=True)
        (sites / "00-other.conf").write_text(f"server {{\n  server_name other.org;\n  root {self.sandbox}/var/www/other;\n}}\n")
        (sites / "10-node.conf").write_text(f"server {{\n  server_name *.example.com;\n  root {self.sandbox}/var/www/node;\n}}\n")
        matched_root = self.shell("find_nginx_webroot node.example.com\n").strip()
        self.assertEqual(matched_root, f"{self.sandbox}/var/www/node")

        # Cloudflare DNS-01 secret permissions, token redaction on failure, and cleanup.
        secret_token = "cf_secret_token_AbCdEfGh1234567890XYZ"
        fail_out = self.shell(f"""
certbot() {{
    if [[ "$1" == plugins ]]; then echo "dns-cloudflare"; return 0; fi
    echo "Error with token {secret_token}" >&2
    return 1
}}
if issue_cloudflare_dns01_cert node.example.com <<<'{secret_token}' 2>&1; then exit 9; fi
""")
        self.assertIn("[REDACTED]", fail_out)
        self.assertNotIn(secret_token, fail_out)
        secret_file = self.directory / "etc/letsencrypt/.secrets/buds-hy2-cloudflare-node.example.com.ini"
        self.assertFalse(secret_file.exists())
        self.shell(f"""
certbot() {{
    if [[ "$1" == plugins ]]; then echo "dns-cloudflare"; return 0; fi
    [[ -f "$SANDBOX/etc/letsencrypt/.secrets/buds-hy2-cloudflare-node.example.com.ini" ]] || return 1
    return 0
}}
issue_cloudflare_dns01_cert node.example.com <<<'{secret_token}'
""")
        self.assertTrue(secret_file.is_file())
        self.assertIn(secret_token, secret_file.read_text())

        # Custom hook preservation by default vs explicit --migrate-custom backup (binding wildcard-site!).
        hook = self.directory / "etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh"
        hook.write_text("#!/usr/bin/env bash\necho custom-nginx-and-hy2\n")
        self.node_config()
        self.shell("if upgrade_cert_hook 2>/dev/null; then exit 9; fi\n")
        self.assertIn("custom-nginx-and-hy2", hook.read_text())
        self.shell(f'export BUDS_SSL_CA_FILE="$CONFIG_DIR/ca.crt"; openssl() {{ {openssl_bin} "$@"; }}; upgrade_cert_hook --migrate-custom\n')
        self.assertEqual(self.shell(f'openssl() {{ {openssl_bin} "$@"; }}; cert_hook_kind "$SANDBOX/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh"\n').strip(), "current")
        self.assertEqual(self.shell("get_cert_lineage node.example.com\n").strip(), "wildcard-site")
        self.assertTrue(list(self.config.glob("hysteria-sync.sh.bak.*")))

    def test_warp_check_runs_all_stages_independently_and_domain_presets(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        out = self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + r"""
mkdir -p "$WARP_DIR"
printf '%s\n' google.com youtube.com gemini.google.com > "$WARP_DIR/domains"
printf '%s\n' '{"route":{"rules":[{"ip_cidr":"198.18.240.3/32"}]}}' > "$WARP_DIR/config.json"
has_systemd() { :; }
flock() { :; }
systemctl() { [[ "$1" == is-active ]]; }
warp_tunnel_probe() { echo "WARP 隧道 HTTPS 出口验证通过。 地区 US（Cloudflare）"; return 0; }
warp_verify() { echo "gemini.google.com → buds-warp0 198.18.248.9"; return 0; }
warp_trace() { echo "www.cloudflare.com  warp=off "; return 0; }
warp_target_check() { echo "www.youtube.com IPv6 业务探测失败" >&2; return 1; }
warp_gemini_check() { echo "Gemini IPv4 入口：HTTP 200（第1次成功，0.2 秒）· 未登录页面地区标记 USA"; return 0; }
if warp_manage check 2>&1; then exit 9; fi
""")
        # Even though warp_target_check failed, warp_gemini_check MUST run and summary MUST appear!
        self.assertIn("www.youtube.com IPv6 业务探测失败", out)
        self.assertIn("Gemini IPv4 入口：HTTP 200", out)
        self.assertIn("诊断汇总 → WARP隧道:通过 · 系统选路:通过 · 原生对照:通过 · Google/YouTube:失败 · Gemini:通过", out)

        # Transient first timeout followed by retry 204 succeeds in warp_target_check.
        retry_out = self.shell(r"""
warp_domain_selected() { [[ "$1" == www.youtube.com ]]; }
python3() { cat >/dev/null; printf '%s\n' '6 fd42:6275:6473:1::8'; }
echo 0 > "$SANDBOX/att"
curl() {
    local att=$(( $(<"$SANDBOX/att") + 1 ))
    echo "$att" > "$SANDBOX/att"
    if (( att == 1 )); then echo "000 12.0"; return 28; fi
    echo "204 0.35"
    return 0
}
warp_target_check 2>&1
""")
        self.assertIn("首次超时后第 2 次重试成功", retry_out)

        # Domain presets (gemini-only, openai, claude) and match query + self-domain warning.
        self.node_config()
        preset_out = self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + r"""
rm -rf "$WARP_DIR"
flock() { :; }
warp_manage domains preset gemini-only
warp_manage domains match gemini.google.com www.youtube.com aistudio.google.com
warp_manage domains preset add-openai
warp_manage domains match chatgpt.com
warp_manage domains add example.com 2>&1
""")
        self.assertIn("gemini.google.com → 走 WARP 分流", preset_out)
        self.assertIn("aistudio.google.com → 走 WARP 分流", preset_out)
        self.assertIn("www.youtube.com → 走本机原有直连出口", preset_out)
        self.assertIn("chatgpt.com → 走 WARP 分流", preset_out)
        self.assertIn("覆盖了本机节点/站点域名 node.example.com", preset_out)

    def test_cli_rollback_disables_auto_update_and_verify_nodes_end_to_end(self):
        cli = self.directory / "usr/local/bin/buds"
        cli.parent.mkdir(parents=True)
        prev_text = '#!/usr/bin/env bash\nSCRIPT_VERSION="1.8.0"\necho "buds-hy2 v1.8.0"\n# end buds-hy2 CLI\n'
        bad_text = '#!/usr/bin/env bash\nSCRIPT_VERSION="1.8.1"\necho "buds-hy2 v1.8.1"\n# end buds-hy2 CLI\n'
        cli.write_text(bad_text, newline="\n")
        cli.with_name("buds.previous").write_text(prev_text, newline="\n")
        out = self.shell("""
has_systemd() { :; }
flock() { :; }
mkdir -p "$SANDBOX/etc/systemd/system"
auto_update enable
[[ -f "$SANDBOX/etc/systemd/system/buds-hy2-update.timer" ]]
rollback_script
[[ ! -e "$SANDBOX/etc/systemd/system/buds-hy2-update.timer" ]]
""")
        self.assertIn("回退至 v1.8.0", out)
        self.assertIn("已同时暂停每小时自动更新", out)
        self.assertEqual(cli.read_text(), prev_text)
        self.assertEqual(cli.with_name("buds.rolled-back").read_text(), bad_text)
        self.assertNotIn("hysteria-server", self.actions())

        # End-to-end read-only verify_nodes with mocked hysteria client & curl probes.
        self.certificates()
        self.node_config()
        core = self.directory / "usr/local/bin/hysteria"
        core.write_text('#!/usr/bin/env bash\nsleep 2\n', newline="\n")
        core.chmod(0o755)
        (self.directory / "actions").write_text("")
        verify_out = self.shell("""
has_systemd() { :; }
systemctl() { echo "systemctl $*" >> "$ACTION_FILE"; [[ "$1" == is-active && "$3" == hysteria-server ]]; }
resolve_domain_ipv4() { echo 203.0.113.20; }
ss() {
    if [[ "$*" == *-lntp* ]]; then echo 'LISTEN 0 511 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=55,fd=6))'
    elif [[ "$*" == *-lnt* ]]; then echo 'LISTEN 0 128 127.0.0.1:31080 0.0.0.0:*'; fi
}
python3() { echo 31080; }
curl() {
    case "$*" in
        *--resolve*127.0.0.1*) printf '200' ;;
        *socks5h://*trace*) printf 'warp=off\\nloc=US\\n' ;;
        *socks5h://*generate_204*)
            local prev=""
            for arg in "$@"; do
                if [[ "$prev" == "-o" ]]; then printf 'source=warp' > "$arg"; fi
                prev="$arg"
            done
            printf '204 0.12' ;;
        *socks5://*ip-probe*) printf 'source=native-ip\\n' ;;
        *socks5h://*https://node.example.com/*) return 7 ;;
    esac
}
BUDS_VERIFY_IP_URL="http://198.51.100.1/ip-probe" verify_nodes all
""")
        self.assertIn("真实握手与对照站：成功（经节点访问普通域名 → warp=off loc=US）", verify_out)
        self.assertIn("经节点按域名访问目标：HTTP 204", verify_out)
        self.assertIn("客户端预解析真实 IP 边界：source=native-ip", verify_out)
        self.assertIn("切勿放宽服务端出站隔离", verify_out)
        # Ensure verify_nodes NEVER stopped or restarted any service!
        for action in self.actions().splitlines():
            self.assertNotIn("restart", action)
            self.assertNotIn("stop", action)

    def test_adversarial_cert_trust_chain_and_certbot_0001_suffix(self):
        self.certificates()
        openssl_bin = shlex.quote(Path(OPENSSL).as_posix())
        # 1. Self-signed and untrusted Staging CA certs in /etc/letsencrypt/live MUST be rejected.
        self_dir = self.directory / "etc/letsencrypt/live/self-signed-test"
        self_dir.mkdir(parents=True)
        shutil.copy(self.config / "server.crt", self_dir / "fullchain.pem")
        shutil.copy(self.config / "server.key", self_dir / "privkey.pem")

        staging_dir = self.directory / "etc/letsencrypt/live/node.example.com"
        staging_dir.mkdir(parents=True)
        subprocess.run([OPENSSL, "req", "-new", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                        "-nodes", "-days", "1", "-subj", "/CN=(STAGING) Pretend Pear X1",
                        "-keyout", str(self.directory / "stg.key"), "-out", str(self.directory / "stg.crt")],
                       check=True, capture_output=True)
        subprocess.run([OPENSSL, "x509", "-req", "-in", str(self.directory / "node.csr"), "-days", "1",
                        "-CA", str(self.directory / "stg.crt"), "-CAkey", str(self.directory / "stg.key"),
                        "-CAcreateserial", "-out", str(self.directory / "stg-leaf.crt")],
                       check=True, capture_output=True)
        (staging_dir / "fullchain.pem").write_bytes(
            (self.directory / "stg-leaf.crt").read_bytes() + (self.directory / "stg.crt").read_bytes()
        )
        shutil.copy(self.config / "server.key", staging_dir / "privkey.pem")

        discovered = self.shell(f"""
export BUDS_SSL_CA_FILE="$CONFIG_DIR/ca.crt"
openssl() {{ {openssl_bin} "$@"; }}
discover_matching_lineages node.example.com
""").strip()
        self.assertEqual(discovered, "")

        # 2. When Certbot issues into node.example.com-0001 because node.example.com has old/staging files,
        # setup_certificates MUST select and bind node.example.com-0001 rather than node.example.com!
        (self.config / "server.crt").unlink()
        (self.config / "server.key").unlink()
        valid_0001 = self.directory / "etc/letsencrypt/live/node.example.com-0001"
        out = self.shell(f"""
export BUDS_SSL_CA_FILE="$CONFIG_DIR/ca.crt"
openssl() {{ {openssl_bin} "$@"; }}
export -f openssl chown
IS_NAT=false; IS_CONTAINER=false; HAVE_CERTBOT=true; DOMAIN=node.example.com
is_nginx_running() {{ return 1; }}; is_port_80_listening() {{ return 1; }}
configure_renewal() {{ :; }}
certbot() {{
    mkdir -p "{valid_0001.as_posix() if os.name != 'nt' else self.sandbox + '/etc/letsencrypt/live/node.example.com-0001'}"
    cat "$SANDBOX/signed.crt" "$CONFIG_DIR/ca.crt" > "$SANDBOX/etc/letsencrypt/live/node.example.com-0001/fullchain.pem"
    cp "$CONFIG_DIR/server_valid.key" "$SANDBOX/etc/letsencrypt/live/node.example.com-0001/privkey.pem" 2>/dev/null || true
    return 0
}}
cp "$SANDBOX/etc/letsencrypt/live/node.example.com/privkey.pem" "$CONFIG_DIR/server_valid.key"
setup_certificates <<<'1'
rm -f "$CONFIG_DIR/server_valid.key"
get_cert_lineage node.example.com
""", "install.sh")
        self.assertEqual(out.strip().splitlines()[-1], "node.example.com-0001")
        self.assertTrue((self.config / "server.crt").is_file())
        self.assertIn("node.example.com-0001", (self.directory / "etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh").read_text())

    def test_adversarial_nginx_brace_depth_webroot_block_and_dns01_secret_notice(self):
        sites = self.directory / "etc/nginx/sites-enabled"
        sites.mkdir(parents=True)
        w_main = self.directory / "var/www/main"
        w_static = self.directory / "var/www/static"
        w_acme = self.directory / "var/www/acme"
        w_other = self.directory / "var/www/other"
        for d in (w_main, w_static, w_acme, w_other):
            d.mkdir(parents=True)
        # Nested location /assets/ { root .../static; } MUST NOT overwrite server-level root .../main!
        (sites / "site.conf").write_text(
            f"server {{\n  server_name node.example.com;\n  root {self.sandbox}/var/www/main;\n"
            f"  location /assets/ {{\n    root {self.sandbox}/var/www/static;\n  }}\n}}\n",
            encoding="utf-8",
        )
        self.assertEqual(self.shell("find_nginx_webroot node.example.com\n").strip(), f"{self.sandbox}/var/www/main")
        # Explicit location ^~ /.well-known/acme-challenge/ { root .../acme; } SHOULD be preferred over server root.
        (sites / "site.conf").write_text(
            f"server {{\n  server_name node.example.com;\n  root {self.sandbox}/var/www/main;\n"
            f"  location ^~ /.well-known/acme-challenge/ {{\n    root {self.sandbox}/var/www/acme;\n  }}\n"
            f"  location /assets/ {{\n    root {self.sandbox}/var/www/static;\n  }}\n}}\n",
            encoding="utf-8",
        )
        self.assertEqual(self.shell("find_nginx_webroot node.example.com\n").strip(), f"{self.sandbox}/var/www/acme")

        # When local HTTP :80 responds with wrong content (e.g. another vhost), setup_certificates MUST block --webroot
        # and leave zero .well-known residue in the directory.
        (self.directory / "actions").write_text("")
        self.shell(f"""
IS_NAT=false; IS_CONTAINER=false; HAVE_CERTBOT=true; DOMAIN=node.example.com
is_nginx_running() {{ return 0; }}; is_port_80_listening() {{ return 0; }}
find_nginx_webroot() {{ echo "{self.sandbox}/var/www/other"; }}
curl() {{ printf 'wrong-vhost-body\\n200'; return 0; }}
certbot() {{ echo "certbot $*" >> "$ACTION_FILE"; return 1; }}
generate_self_signed_cert() {{ echo self-signed >> "$ACTION_FILE"; }}
setup_certificates <<<'1\ny'
""", "install.sh")
        self.assertIn("--nginx", self.actions())
        self.assertNotIn("--webroot", self.actions())
        self.assertFalse((w_other / ".well-known").exists())

        # DNS-01 credential atomic overwrite & explicit retention security warning on uninstall.
        secret_dir = self.directory / "etc/letsencrypt/.secrets"
        secret_dir.mkdir(parents=True)
        cred = secret_dir / "buds-hy2-cloudflare-node.example.com.ini"
        cred.write_text("old\n")
        renewal = self.directory / "etc/letsencrypt/renewal"
        renewal.mkdir(parents=True)
        (renewal / "node.example.com.conf").write_text(
            f"dns_cloudflare_credentials = {self.sandbox}/etc/letsencrypt/.secrets/buds-hy2-cloudflare-node.example.com.ini\n"
        )
        self.shell("""
certbot() { [[ "$1" == plugins ]] && { echo dns-cloudflare; return 0; }; return 0; }
issue_cloudflare_dns01_cert node.example.com <<<'cf_valid_token_1234567890abcdef'
""")
        self.assertIn("cf_valid_token_1234567890abcdef", cred.read_text())
        self.node_config()
        uninst_out = self.shell("uninstall <<<'y'\n")
        self.assertTrue(cred.exists())
        self.assertIn("安全提示", uninst_out)
        self.assertIn("buds-hy2-cloudflare-node.example.com.ini", uninst_out)
        # Explicit --purge-secrets deletes it cleanly.
        self.config.mkdir(parents=True, exist_ok=True)
        self.node_config()
        self.shell("uninstall --purge-secrets <<<'y'\n")
        self.assertFalse(cred.exists())

    def test_adversarial_rollback_custom_timer_and_double_rollback_idempotency(self):
        cli = self.directory / "usr/local/bin/buds"
        cli.parent.mkdir(parents=True)
        prev_text = '#!/usr/bin/env bash\nSCRIPT_VERSION="1.8.0"\necho "buds-hy2 v1.8.0"\n# end buds-hy2 CLI\n'
        bad_text = '#!/usr/bin/env bash\nSCRIPT_VERSION="1.8.2"\necho "broken-release"\n# end buds-hy2 CLI\n'
        cli.write_text(bad_text, newline="\n")
        cli.with_name("buds.previous").write_text(prev_text, newline="\n")
        timer = self.directory / "etc/systemd/system/buds-hy2-update.timer"
        timer.parent.mkdir(parents=True)
        timer.write_text("[Timer]\nOnCalendar=daily\n# admin customized schedule\n", newline="\n")
        out1 = self.shell("""
has_systemd() { :; }
flock() { :; }
rollback_script
""")
        self.assertIn("回退至 v1.8.0", out1)
        self.assertIn("保留原单元文件", out1)
        self.assertTrue(timer.is_file())
        self.assertIn("OnCalendar=daily", timer.read_text())
        self.assertIn("systemctl disable --now buds-hy2-update.timer", self.actions())
        self.assertEqual(cli.read_text(), prev_text)
        self.assertEqual(cli.with_name("buds.rolled-back").read_text(), bad_text)
        # Second consecutive rollback MUST NOT overwrite buds.rolled-back with prev_text!
        out2 = self.shell("has_systemd() { :; }; flock() { :; }; rollback_script\n")
        self.assertIn("已是备份版本 v1.8.0", out2)
        self.assertEqual(cli.with_name("buds.rolled-back").read_text(), bad_text)

    def test_adversarial_verify_catches_warp_bypass_direct_leak_explicit_bind_and_hopping(self):
        self.certificates()
        (self.config / "config.yaml").write_text(
            'listen: 203.0.113.10:28965-28990\nauth:\n  password: "test-password"\n'
            'obfs:\n  type: salamander\n  salamander:\n    password: "test-obfs"\n',
            encoding="utf-8",
        )
        (self.config / "client.yaml").write_text(
            'server: node.example.com:28965-28990\ntls:\n  sni: node.example.com\n  insecure: true\n',
            encoding="utf-8",
        )
        core = self.directory / "usr/local/bin/hysteria"
        core.parent.mkdir(parents=True, exist_ok=True)
        core.write_text('#!/usr/bin/env bash\ncp "$3" "$SANDBOX/captured-client.yaml"\nsleep 1\n', newline="\n")
        core.chmod(0o755)
        warp_dir = self.directory / "etc/buds-hy2/warp-split"
        warp_dir.mkdir(parents=True)
        (warp_dir / "domains").write_text("google.com\n", encoding="utf-8")
        (self.directory / "etc/resolv.conf").write_text("nameserver 127.0.0.53\n", encoding="utf-8")
        python = shlex.quote(Path(sys.executable).as_posix())

        # Case 1: direct_url unexpectedly reports warp=on (global takeover leak) AND missing hopping redirect -> FAIL!
        fail_out = self.shell(f'PYTHON_BIN={python}\nexport SANDBOX\n' + r"""
mkdir -p "$SANDBOX/bin"
printf '%s\n' '#!/usr/bin/env bash' 'echo "{\"nftables\":[]}"' > "$SANDBOX/bin/nft"
printf '%s\r\n' '@echo {"nftables":[]}' > "$SANDBOX/bin/nft.cmd"
chmod +x "$SANDBOX/bin/nft"
export PATH="$SANDBOX/bin:$PATH"
has_systemd() { :; }
systemctl() { [[ "$1" == is-active ]]; }
resolve_domain_ipv4() { echo 203.0.113.10; }
python3() {
    if [[ "$*" == *getsockname* ]]; then echo 31081; else "$PYTHON_BIN" -X utf8 "$@"; fi
}
ss() { [[ "$*" == *-lnt* ]] && echo 'LISTEN 0 128 127.0.0.1:31081 0.0.0.0:*'; }
curl() {
    case "$*" in
        *socks5h://*trace*) printf 'warp=on\nip=104.28.1.1\nloc=US\n' ;;
        *socks5h://*generate_204*)
            local prev=""
            for arg in "$@"; do
                if [[ "$prev" == "-o" ]]; then printf 'warp=off\nip=203.0.113.10\n' > "$arg"; fi
                prev="$arg"
            done
            printf '204 0.05' ;;
    esac
}
if verify_nodes main 2>&1; then exit 9; fi
""")
        self.assertIn("server: 203.0.113.10:28965", (self.directory / "captured-client.yaml").read_text())
        self.assertIn("端口跳跃转发：未在 nftables/iptables PREROUTING 中检测到", fail_out)
        self.assertIn("对照站分流边界异常", fail_out)
        self.assertIn("分流出口核验失败", fail_out)

    def test_warp_dual_stack_isolation_and_autonomous_single_family_self_healing(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        # Simulate the live RackNerd scenario: dual-stack WARP where 1.1.1.1 tunnel probe passes,
        # IPv6 targets succeed in 0.09s, while IPv4 targets consistently time out (rc=28).
        out = self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\n' + r"""
mkdir -p "$WARP_DIR" "$SANDBOX/bin" "$SANDBOX/etc/systemd/system"
touch "$WARP_DIR/.buds-managed"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$SANDBOX/bin/sing-box"
chmod 755 "$SANDBOX/bin/sing-box"
warp_exec_safe() { :; }
printf 'ExecStart=%s/bin/sing-box run -c %s/config.json\n' "$SANDBOX" "$WARP_DIR" > "$WARP_DIR/$WARP_UNIT"
ln "$WARP_DIR/$WARP_UNIT" "$SANDBOX/etc/systemd/system/$WARP_UNIT"
cat > "$SANDBOX/dual.conf" <<'WG'
[Interface]
Address = 172.16.0.2/32, 2606:4700:110::2/128
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
[Peer]
PublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=
Endpoint = 162.159.192.1:2408
AllowedIPs = 0.0.0.0/0, ::/0
WG
printf '%s\n' google.com youtube.com > "$WARP_LIST"
cp "$WARP_LIST" "$WARP_DIR/domains"
warp_config "$SANDBOX/dual.conf" "$WARP_DIR/domains" 1.14.4 > "$WARP_DIR/base.json"
warp_prepare_policy files-only
(cd "$WARP_DIR" && python3 -I policy.py render base.json "$WARP_LIST" .)
cp "$WARP_DIR/config.json" "$SANDBOX/initial_dual.json"

has_systemd() { :; }
flock() { :; }
resolvectl() { :; }
systemctl() {
    echo "$*" >> "$ACTION_FILE"
    if [[ "$1" == restart && "$2" == "$WARP_UNIT" ]]; then
        (cd "$WARP_DIR" && python3 -I policy.py render base.json "$WARP_LIST" . "$WARP_GEMINI_FAMILY" "$WARP_EGRESS_FAMILY")
    fi
    return 0
}
warp_tunnel_probe() { echo "WARP 隧道 HTTPS 出口验证通过。 地区 US（Cloudflare）"; return 0; }
warp_verify() { return 0; }
warp_trace() { return 0; }
warp_gemini_check() { return 0; }
# Mock target check DNS: reflects whether A records were suppressed in config.json!
warp_target_check() {
    local v4_enabled=true
    if grep -Fq '"query_type": ["A"], "action": "predefined"' "$WARP_DIR/config.json"; then
        v4_enabled=false
    fi
    if [[ "$v4_enabled" == true ]]; then
        echo "www.google.com IPv4 业务探测失败（连续 2 次失败，HTTP 和耗时：000 8.001），请核对该地址族的分流出口。" >&2
        echo "www.google.com IPv6 HTTPS 204（首次成功，耗时 0.091 秒）"
        [[ -n "${WARP_TARGET_REPORT:-}" ]] && printf '0 1 1 0\n' > "$WARP_TARGET_REPORT"
        return 1
    fi
    echo "www.google.com IPv6 HTTPS 204（首次成功，耗时 0.088 秒）"
    echo "www.youtube.com IPv6 HTTPS 204（首次成功，耗时 0.092 秒）"
    [[ -n "${WARP_TARGET_REPORT:-}" ]] && printf '0 0 2 0\n' > "$WARP_TARGET_REPORT"
    return 0
}
warp_manage repair 2>&1
warp_manage egress-family
""")
        # 1. Verify initial dual-stack config isolates IPv4 FakeIP -> prefer_ipv4 and IPv6 FakeIP -> prefer_ipv6!
        initial_cfg = json.loads((self.directory / "initial_dual.json").read_text())
        resolves = [r for r in initial_cfg["route"]["rules"] if r.get("action") == "resolve"]
        self.assertEqual(len(resolves), 2)
        self.assertEqual(resolves[0]["source_ip_cidr"], "198.18.240.1/32")
        self.assertEqual(resolves[0]["strategy"], "prefer_ipv4")
        self.assertEqual(resolves[1]["source_ip_cidr"], "fd42:6275:6473::1/128")
        self.assertEqual(resolves[1]["strategy"], "prefer_ipv6")
        # 2. Verify repair autonomously converged to healthy IPv6 and passed!
        self.assertIn("已自动将分流收敛至健康的 IPV6 出口", out)
        self.assertIn("诊断汇总 → WARP隧道:通过 · 系统选路:通过 · 原生对照:通过 · Google/YouTube:通过 · Gemini:通过", out)
        self.assertIn("自愈修复已完成", out)
        self.assertIn("当前自愈收敛为 ipv6", out)
        healed_cfg = json.loads((self.directory / "etc/buds-hy2/warp-split/config.json").read_text())
        healed_resolves = [r for r in healed_cfg["route"]["rules"] if r.get("action") == "resolve"]
        self.assertEqual(len(healed_resolves), 1)
        self.assertEqual(healed_resolves[0]["strategy"], "ipv6_only")

    def test_ports_menu_and_cross_backend_port_manager(self):
        python = shlex.quote(Path(sys.executable).as_posix())
        # 1. Interactive C menu dispatch across options 1-6 (open/close/clean-dnat/check/reset + cancellations).
        menu_out = self.shell(r"""
ports_manage() {
    echo "ports $*" >> "$ACTION_FILE"
    if [[ "$1" == clean-dnat && "${2:-}" != --yes ]]; then
        echo "检测到残留规则"
        return 1
    fi
    return 0
}
ports_menu <<'INPUT'
1
2
17456 8880
1
2
15440
3
3
8880
2
n
3
8880
2
y
4
n
4
y
5
17456 54987
6
n
6
y
0
INPUT
""")
        self.assertIn("已取消关闭端口", menu_out)
        self.assertIn("已取消清理", menu_out)
        self.assertIn("已取消清空", menu_out)
        self.assertEqual(self.actions().splitlines(), [
            "ports list",
            "ports open 17456 8880 --proto both",
            "ports open 15440 --proto udp",
            "ports close 8880 --proto tcp --yes",
            "ports clean-dnat",
            "ports clean-dnat",
            "ports clean-dnat --yes",
            "ports check 17456 54987",
            "ports reset --yes",
        ])

        # 2. End-to-end stateful mock of iptables/ip6tables (INPUT ACCEPT + orphan nat PREROUTING DNAT) + ss listeners!
        self.node_config(public="28965-49652", local="28965-49652")
        ssh_dir = self.directory / "etc/ssh"
        ssh_dir.mkdir(parents=True, exist_ok=True)
        (ssh_dir / "sshd_config").write_text("Port 22\n", encoding="utf-8")
        ipt_dir = self.directory / "etc/iptables"
        ipt_dir.mkdir(parents=True, exist_ok=True)
        state_dir = self.directory / "ipt_state"
        state_dir.mkdir(parents=True, exist_ok=True)
        (state_dir / "v4_filter").write_text("-P INPUT ACCEPT\n-A INPUT -p udp --dport 28965:49652 -m comment --comment buds-hy2 -j ACCEPT\n", encoding="utf-8")
        (state_dir / "v6_filter").write_text("-P INPUT ACCEPT\n", encoding="utf-8")
        (state_dir / "v4_nat").write_text(
            "-P PREROUTING ACCEPT\n"
            "-A PREROUTING -p udp -m udp --dport 34679:59872 -j DNAT --to-destination :18569\n"
            "-A PREROUTING -p udp -m udp --dport 61000:61010 -j DNAT --to-destination :15440\n",
            encoding="utf-8",
        )
        (state_dir / "v6_nat").write_text(
            "-P PREROUTING ACCEPT\n"
            "-A PREROUTING -p udp -m udp --dport 45434:55632 -j DNAT --to-destination :23178\n",
            encoding="utf-8",
        )

        # Create portable Python-backed mock binaries for iptables, ip6tables, iptables-save, ip6tables-save, ss
        bin_dir = self.directory / "mockbin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        mock_ipt = bin_dir / "ipt_sim.py"
        mock_ipt.write_text(r'''import pathlib, sys
state = pathlib.Path(sys.argv[1])
fam = sys.argv[2]
mode = sys.argv[3]
args = sys.argv[4:]
table = "filter"
rest = []
i = 0
while i < len(args):
    if args[i] == "-t" and i + 1 < len(args):
        table = args[i + 1]; i += 2
    else:
        rest.append(args[i]); i += 1
fpath = state / f"{fam}_{table}"
lines = fpath.read_text(encoding="utf-8").splitlines() if fpath.is_file() else [f"-P {'PREROUTING' if table=='nat' else 'INPUT'} ACCEPT"]
if mode == "save":
    if "-t" in args:
        print(f"*{table}")
        for l in lines:
            print(l)
        print("COMMIT")
    else:
        for t in ("filter", "nat"):
            p = state / f"{fam}_{t}"
            if p.is_file():
                print(f"*{t}")
                print(p.read_text(encoding="utf-8").rstrip())
                print("COMMIT")
    sys.exit(0)
if rest[:1] == ["-S"]:
    for l in lines:
        print(l)
    sys.exit(0)
op = rest[0]
chain = rest[1]
idx_rest = 2
if op == "-I" and len(rest) > 2 and rest[2].isdigit():
    idx_rest = 3
rule_line = f"-A {chain} " + " ".join(rest[idx_rest:])
if op == "-C":
    sys.exit(0 if rule_line in lines else 1)
elif op == "-I":
    lines.insert(1 if lines and lines[0].startswith("-P ") else 0, rule_line)
    fpath.write_text("\n".join(lines) + "\n", encoding="utf-8")
elif op == "-D":
    if rule_line not in lines:
        sys.exit(1)
    lines.remove(rule_line)
    fpath.write_text("\n".join(lines) + "\n", encoding="utf-8")
''', encoding="utf-8")

        for tool, fam, mode in (
            ("iptables", "v4", "cli"),
            ("ip6tables", "v6", "cli"),
            ("iptables-save", "v4", "save"),
            ("ip6tables-save", "v6", "save"),
        ):
            sh_file = bin_dir / tool
            sh_file.write_text(f'#!/usr/bin/env bash\nexec {python} "{mock_ipt.as_posix()}" "{state_dir.as_posix()}" {fam} {mode} "$@"\n', newline="\n")
            sh_file.chmod(0o755)

        ss_file = bin_dir / "ss"
        ss_file.write_text(
            '#!/usr/bin/env bash\ncat <<\'EOF\'\n'
            'tcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=10,fd=3))\n'
            'tcp LISTEN 0 511 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=20,fd=6))\n'
            'tcp LISTEN 0 128 127.0.0.1:3789 0.0.0.0:* users:(("node",pid=30,fd=8))\n'
            'udp UNCONN 0 0 *:15440 *:* users:(("sing-box",pid=40,fd=11))\n'
            'udp UNCONN 0 0 *:28965 *:* users:(("hysteria",pid=50,fd=4))\n'
            'EOF\n',
            newline="\n",
        )
        ss_file.chmod(0o755)

        bash_bin_dir = self.sandbox + "/mockbin"
        ports_out = self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\nexport PATH="{bash_bin_dir}:$PATH"\n' + r"""
flock() { :; }
# Open 5 ports (TCP+UDP)
ports_manage open "17456 8880 15440 28422 54987" --proto both
# Check & List should flag dead :18569 and :23178 DNAT rules while keeping live :15440 DNAT healthy!
ports_manage list
ports_manage check 8880 54987
# Safety guards MUST block SSH port 22, HY2 hopping port 29000/udp, and unconfirmed web port 443/tcp!
if ports_manage close 22 --proto tcp --yes 2>/dev/null; then exit 9; fi
if ports_manage close 29000 --proto udp --yes 2>/dev/null; then exit 9; fi
if ports_manage close 443 --proto tcp 2>/dev/null; then exit 9; fi
# Closing 8880/tcp on an INPUT ACCEPT firewall MUST install stateful non-loopback DROP rule!
ports_manage close 8880 --proto tcp --yes
# Clean orphan DNAT rules: removes :18569 and :23178 while preserving live :15440!
ports_manage clean-dnat --yes
""")
        self.assertIn("已开放端口：17456/TCP、17456/UDP、8880/TCP", ports_out)
        self.assertIn("残留死规则（目标 :18569 无监听进程", ports_out)
        self.assertIn("仅本机回环监听（外部不可直连）：3789/tcp(node)", ports_out)
        self.assertIn("已清理 2 条残留 PREROUTING 转发规则", ports_out)
        # Verify rules.v4 persisted stateful DROP for 8880/tcp, kept buds-hy2, removed dead :18569 DNAT, kept live :15440 DNAT!
        saved_v4 = (ipt_dir / "rules.v4").read_text(encoding="utf-8")
        self.assertIn("! -i lo -p tcp --dport 8880 -m conntrack --ctstate NEW -m comment --comment buds-port-block -j DROP", saved_v4)
        self.assertIn("--comment buds-hy2", saved_v4)
        self.assertNotIn(":18569", saved_v4)
        self.assertIn(":15440", saved_v4)
        # Reset removes all buds-open-port and buds-port-block rules while keeping buds-hy2 intact!
        self.shell(f'python3() {{ {python} -X utf8 "$@"; }}\nexport PATH="{bash_bin_dir}:$PATH"\nflock() {{ :; }}\nports_manage reset --yes\n')
        after_reset = (ipt_dir / "rules.v4").read_text(encoding="utf-8")
        self.assertNotIn("buds-open-port", after_reset)
        self.assertNotIn("buds-port-block", after_reset)
        self.assertIn("buds-hy2", after_reset)

def verify_linux_source_ports():
    import socket
    if os.geteuid() != 0 or os.path.samefile("/proc/self/ns/net", "/proc/1/ns/net"):
        raise RuntimeError("Requires root in a disposable network namespace")
    key = "net.ipv4.ip_local_reserved_ports"
    subprocess.run(["sysctl", "-qw", "net.ipv4.ip_local_port_range=38000 43001"], check=True)
    subprocess.run(["sysctl", "-qw", f"{key}=40123,42500"], check=True)
    case = Regressions()
    case.setUp()
    try:
        manager = case.node_manager()
        target = case.directory / "sysctl.d/99-buds-hy2.conf"
        manager.update(SYSCTL_FILE=target, external_reservation_files=lambda: [], PRIMARY_LISTEN="40000-42000")
        (case.config / "config.yaml").touch()
        sync = manager["sync_reserved_ports"]
        sync()
        shifted_range = subprocess.check_output(["sysctl", "-n", "net.ipv4.ip_local_port_range"], text=True).split()
        if shifted_range != ["42501", "65535"]:
            raise AssertionError(f"Expected shifted ephemeral port range 42501-65535, got {shifted_range}")
        # Model a fresh boot loading the generated file; the kernel itself allocates each socket.
        subprocess.run(["sysctl", "-qw", f"{key}="], check=True)
        subprocess.run(["sysctl", "-qw", "net.ipv4.ip_local_port_range=38000 43001"], check=True)
        subprocess.run(["sysctl", "-qp", str(target)], check=True)
        reloaded_range = subprocess.check_output(["sysctl", "-n", "net.ipv4.ip_local_port_range"], text=True).split()
        if reloaded_range != ["42501", "65535"]:
            raise AssertionError(f"Expected sysctl reload to restore shifted port range, got {reloaded_range}")
        sockets = []
        bound_ports = []
        try:
            for _ in range(512):
                stream = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                sockets.append(stream)
                stream.bind(("0.0.0.0", 0))
                port = stream.getsockname()[1]
                if 40000 <= port <= 42000 or port == 42500:
                    raise AssertionError(f"Kernel allocated reserved port {port}")
                bound_ports.append(port)
            if len(set(bound_ports)) < 480:
                raise AssertionError(f"Unexpected ephemeral port collision pileup: {len(set(bound_ports))}/512 unique")
        finally:
            for stream in sockets:
                stream.close()
        sync(primary="24443")
        remaining = subprocess.check_output(["sysctl", "-n", key], text=True).strip()
        restored_range = subprocess.check_output(["sysctl", "-n", "net.ipv4.ip_local_port_range"], text=True).split()
        if remaining != "40123,42500" or target.exists() or restored_range != ["38000", "43001"]:
            raise AssertionError(f"External reservation or port range restoration failed: rem={remaining}, range={restored_range}")
        # Also verify kernel split-route table isolation between native interface and buds-warp0 TUN/dummy.
        if shutil.which("ip"):
            subprocess.run(["ip", "link", "set", "lo", "up"], check=True)
            subprocess.run(["ip", "link", "add", "eth-native", "type", "dummy"], check=True)
            subprocess.run(["ip", "addr", "add", "198.51.100.2/24", "dev", "eth-native"], check=True)
            subprocess.run(["ip", "link", "set", "eth-native", "up"], check=True)
            subprocess.run(["ip", "route", "add", "default", "via", "198.51.100.1", "dev", "eth-native"], check=True)
            subprocess.run(["ip", "link", "add", "buds-warp0", "type", "dummy"], check=True)
            subprocess.run(["ip", "addr", "add", "198.18.240.1/32", "dev", "buds-warp0"], check=True)
            subprocess.run(["ip", "link", "set", "buds-warp0", "up"], check=True)
            subprocess.run(["ip", "route", "add", "198.18.248.0/21", "dev", "buds-warp0"], check=True)
            split_dev = json.loads(subprocess.check_output(["ip", "-j", "route", "get", "198.18.248.10"], text=True))[0]["dev"]
            direct_dev = json.loads(subprocess.check_output(["ip", "-j", "route", "get", "1.1.1.1"], text=True))[0]["dev"]
            if split_dev != "buds-warp0" or direct_dev != "eth-native":
                raise AssertionError(f"Unexpected dual-egress kernel routes: split={split_dev}, direct={direct_dev}")
    finally:
        case.doCleanups()
    print("Kernel sysctl reload, 512 concurrent UDP binds, reservation cleanup, and dual-egress routes passed.")


if __name__ == "__main__":
    if sys.argv[1:] == ["--verify-netns"]:
        verify_linux_source_ports()
    else:
        unittest.main(verbosity=2)
