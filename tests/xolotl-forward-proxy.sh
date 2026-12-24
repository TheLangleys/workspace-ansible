#!/usr/bin/env bash
# Checks templates/etc/xolotl-forward-proxy/config.json.j2, templates/etc/t3code/policy.json.j2,
# container.yml's effective-settings facts, and templates/usr/local/bin/xolotl-forward-proxy in
# isolation against a local TLS mock Xolotl forward proxy. Writes only to a temporary directory.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
bridge=$root/templates/usr/local/bin/xolotl-forward-proxy

# 1. Render config.json and policy.json through container.yml's real fact and template tasks.
"$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/container.yml" "$tmp" <<'PY'
import sys, yaml
src, tmp = sys.argv[1:]
play = yaml.safe_load(open(src))[0]
tasks = play["tasks"]
root_block = next(t for t in tasks if t["name"] == "Apply system-wide configurations as root")
inner = root_block["block"]
inames = [t["name"] for t in inner]
keep = [t for t in tasks if t["name"] in (
    "Load variables from workspace options", "Look for the fork overlay", "Load the fork's variables",
    "Read the Xolotl key name from the container")]
block = inner[: inames.index("Render and deploy templates to /etc") + 1]
for t in block:
    for module in t.values():
        if isinstance(module, dict):
            module.pop("owner", None); module.pop("group", None)
    t.pop("become", None)
    if "ansible.builtin.file" in t:
        t["ansible.builtin.file"]["path"] = t["ansible.builtin.file"]["path"].replace('"/etc/', '"' + tmp + '/out/etc/')
out = [{"name": "render", "hosts": "localhost", "connection": "local", "gather_facts": False,
        "vars": {"container_environment_dir": tmp + "/container-environment"},
        "tasks": keep + [{"name": "root", "vars": root_block["vars"], "block": block}]}]
body = yaml.safe_dump(out).replace("/etc/workspace/config.yml", tmp + "/etc/config.yml")
body = body.replace("/etc/{{", tmp + "/out/etc/{{").replace('"/etc/{{', '"' + tmp + '/out/etc/{{')
open(tmp + "/play.yml", "w").write(body)
PY

mkdir -p "$tmp/play/templates/etc/xolotl-forward-proxy" "$tmp/play/templates/etc/t3code" "$tmp/etc"
cp "$root/templates/etc/xolotl-forward-proxy/config.json.j2" "$tmp/play/templates/etc/xolotl-forward-proxy/"
cp "$root/templates/etc/t3code/policy.json.j2" "$tmp/play/templates/etc/t3code/"
mv "$tmp/play.yml" "$tmp/play/play.yml"

run_play() {
  rm -rf "$tmp/out"
  mkdir -p "$tmp/out"
  ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" >"$tmp/ansible.log" 2>&1 || { cat "$tmp/ansible.log"; fail "playbook failed"; }
}

# 1a. Default enabled case (derived overlay alias from xolotl_url)
printf 'workspace: ws\norg: wyrd-company\nxolotl_url: https://xolotl.internal\nxolotl_key: devcontainer/ws\n' > "$tmp/etc/config.yml"
run_play
jq -e '.listen_host == "127.0.0.1" and .listen_port == 18318 and .upstream == "https://xolotl-proxy.internal:8318" and .key_command == ["/usr/local/bin/xolotl-api-key"] and .upstream_user == "agy"' \
  "$tmp/out/etc/xolotl-forward-proxy/config.json" >/dev/null || fail "default config.json: $(cat "$tmp/out/etc/xolotl-forward-proxy/config.json")"
jq -e '.schemaVersion == 1 and .organization == "wyrd-company" and .limits.providers.instances.antigravity.locked == true and (.limits.providers.instances.antigravity.environment | map(select(.name == "HTTPS_PROXY" and .value == "http://127.0.0.1:18318")) | length) == 1 and (.limits.providers.instances.antigravity.environment | map(select(.name == "NO_PROXY" and .value == "localhost,127.0.0.1,::1,.internal,.local")) | length) == 1' \
  "$tmp/out/etc/t3code/policy.json" >/dev/null || fail "default policy.json: $(cat "$tmp/out/etc/t3code/policy.json")"

# Validate rendered policy with real t3 CLI when installed
t3_bin=""
if [ -x /usr/local/lib/t3code-server/t3code-runtime ]; then
  t3_bin="$(HOME=/home/vscode /usr/local/lib/t3code-server/t3code-runtime selected-entry 2>/dev/null || true)"
fi
if [ -n "$t3_bin" ] && [ -x "$t3_bin" ] && env -u SUDO_USER HOME=/home/vscode "$t3_bin" policy --help >/dev/null 2>&1; then
  env -u SUDO_USER HOME=/home/vscode "$t3_bin" policy check "$tmp/out/etc/t3code/policy.json" >/dev/null \
    || fail "t3 policy check rejected enabled policy"
fi

# 1b. Disabled when xolotl_key is empty (even if xolotl_forward_proxy_enabled is explicitly true)
printf 'workspace: ws\norg: wyrd-company\nxolotl_url: https://xolotl.internal\nxolotl_key: ""\nxolotl_forward_proxy_enabled: true\n' > "$tmp/etc/config.yml"
run_play
jq -e '.schemaVersion == 1 and .organization == "wyrd-company" and (.limits | not)' \
  "$tmp/out/etc/t3code/policy.json" >/dev/null || fail "empty key with explicit enabled=true policy.json: $(cat "$tmp/out/etc/t3code/policy.json")"
if [ -n "$t3_bin" ] && [ -x "$t3_bin" ] && env -u SUDO_USER HOME=/home/vscode "$t3_bin" policy --help >/dev/null 2>&1; then
  env -u SUDO_USER HOME=/home/vscode "$t3_bin" policy check "$tmp/out/etc/t3code/policy.json" >/dev/null \
    || fail "t3 policy check rejected disabled policy"
fi

# The workspace options look the key name up in the environment, which root does not get: the container's file has it
printf 'workspace: ws\norg: wyrd-company\nxolotl_url: https://xolotl.internal\nxolotl_key: "{{ lookup(%s) }}"\n' "'env', 'NOT_IN_THE_ENVIRONMENT'" > "$tmp/etc/config.yml"
mkdir -p "$tmp/container-environment"
printf 'devcontainer/ws' > "$tmp/container-environment/MENAGERIE_XOLOTL_KEY"
run_play
jq -e '.limits.providers.instances.antigravity.locked == true' "$tmp/out/etc/t3code/policy.json" >/dev/null \
  || fail "key name from the container's file: $(cat "$tmp/out/etc/t3code/policy.json")"

# A fork that sets the key name to nothing keeps the proxy disabled
mkdir -p "$tmp/play/fork"
printf 'xolotl_key: ""\n' > "$tmp/play/fork/vars.yml"
run_play
rm -r "$tmp/play/fork" "$tmp/container-environment"
jq -e '.limits | not' "$tmp/out/etc/t3code/policy.json" >/dev/null \
  || fail "empty key name of the fork: $(cat "$tmp/out/etc/t3code/policy.json")"

# 1c. Explicit upstream override, custom org, and IPv6/IPv4/single-label/already-proxy derivation
printf 'workspace: ws\norg: acme\nt3code_policy_organization: Acme Corp\nxolotl_url: https://[fd00::1]:8443\nxolotl_key: k\nxolotl_forward_proxy_port: 9443\n' > "$tmp/etc/config.yml"
run_play
jq -e '.upstream == "https://[fd00::1]:9443"' "$tmp/out/etc/xolotl-forward-proxy/config.json" >/dev/null \
  || fail "ipv6 derived upstream: $(cat "$tmp/out/etc/xolotl-forward-proxy/config.json")"
jq -e '.organization == "Acme Corp"' "$tmp/out/etc/t3code/policy.json" >/dev/null \
  || fail "custom organization: $(cat "$tmp/out/etc/t3code/policy.json")"

printf 'workspace: ws\norg: acme\nxolotl_url: https://127.0.0.1:8317\nxolotl_key: k\n' > "$tmp/etc/config.yml"
run_play
jq -e '.upstream == "https://127.0.0.1:8318"' "$tmp/out/etc/xolotl-forward-proxy/config.json" >/dev/null \
  || fail "ipv4 derived upstream: $(cat "$tmp/out/etc/xolotl-forward-proxy/config.json")"

printf 'workspace: ws\norg: acme\nxolotl_url: https://xolotl:8317\nxolotl_key: k\n' > "$tmp/etc/config.yml"
run_play
jq -e '.upstream == "https://xolotl:8318"' "$tmp/out/etc/xolotl-forward-proxy/config.json" >/dev/null \
  || fail "single-label derived upstream: $(cat "$tmp/out/etc/xolotl-forward-proxy/config.json")"

printf 'workspace: ws\norg: acme\nxolotl_url: https://xolotl-proxy.internal\nxolotl_key: k\n' > "$tmp/etc/config.yml"
run_play
jq -e '.upstream == "https://xolotl-proxy.internal:8318"' "$tmp/out/etc/xolotl-forward-proxy/config.json" >/dev/null \
  || fail "already-proxy derived upstream: $(cat "$tmp/out/etc/xolotl-forward-proxy/config.json")"

# 1d. Fork vars override and fork template replacement
mkdir -p "$tmp/play/fork/templates/etc/t3code"
printf 'xolotl_forward_proxy_upstream: https://proxy.fork.internal:9999\n' > "$tmp/play/fork/vars.yml"
printf '{"schemaVersion":1,"organization":"Fork Org"}\n' > "$tmp/play/fork/templates/etc/t3code/policy.json.j2"
run_play
jq -e '.upstream == "https://proxy.fork.internal:9999"' "$tmp/out/etc/xolotl-forward-proxy/config.json" >/dev/null \
  || fail "fork upstream override failed"
jq -e '.organization == "Fork Org"' "$tmp/out/etc/t3code/policy.json" >/dev/null \
  || fail "fork template replacement failed"
echo "ok: templates render defaults, overrides, disabled state and fork overlays"

# 2. Live bridge behavior against ephemeral TLS mock Xolotl proxy
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout "$tmp/ca.key" -out "$tmp/ca.crt" -days 1 -subj "/CN=Test CA" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -addext "subjectKeyIdentifier=hash" >/dev/null 2>&1
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout "$tmp/srv.key" -out "$tmp/srv.csr" -subj "/CN=localhost" >/dev/null 2>&1
printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nauthorityKeyIdentifier=keyid,issuer\n' > "$tmp/srv.ext"
openssl x509 -req -in "$tmp/srv.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" -CAcreateserial \
  -out "$tmp/srv.crt" -days 1 -extfile "$tmp/srv.ext" >/dev/null 2>&1
# Second untrusted CA for TLS verification failure test
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout "$tmp/bad.key" -out "$tmp/bad.crt" -days 1 -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1

/usr/bin/python3 - "$bridge" "$tmp" <<'PY'
import asyncio
import base64
import json
import os
import socket
import ssl
import subprocess
import sys
import tempfile
from pathlib import Path

bridge_path = sys.argv[1]
tmp = Path(sys.argv[2])

# Loopback-only guard
res = subprocess.run(
    ["/usr/bin/python3", bridge_path, "--listen-host", "0.0.0.0", "--upstream", "https://localhost:8318"],
    capture_output=True, text=True, timeout=5,
)
assert res.returncode != 0 and "loopback" in res.stderr.lower(), f"accepted non-loopback: {res.stderr}"

# Key command that rotates on each call
key_state = tmp / "key_seq"
key_state.write_text("0")
key_script = tmp / "fake-key"
key_script.write_text(
    "#!/usr/bin/env python3\n"
    "import fcntl, sys\n"
    "from pathlib import Path\n"
    f"p = Path({str(key_state)!r})\n"
    "with open(str(p) + '.lock', 'w') as lf:\n"
    "    fcntl.flock(lf, fcntl.LOCK_EX)\n"
    "    mode = p.read_text().strip()\n"
    "    if mode == 'fail':\n"
    "        sys.stderr.write('secret-on-stderr-do-not-log\\n')\n"
    "        raise SystemExit(1)\n"
    "    if mode == 'empty': raise SystemExit(0)\n"
    "    n = int(mode) + 1\n"
    "    p.write_text(str(n))\n"
    "    print(f'super-secret-key-v{n}')\n"
)
key_script.chmod(0o755)


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


async def run_tests():
    seen_auths: list[str] = []
    seen_targets: list[str] = []

    # Mock TLS Xolotl forward proxy
    async def mock_xolotl(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        try:
            raw = await reader.readuntil(b"\r\n\r\n")
            lines = raw.decode("latin-1").split("\r\n")
            method, target, _ = lines[0].split(" ", 2)
            assert method == "CONNECT", f"unexpected method: {method}"
            headers = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            seen_targets.append(target)
            seen_auths.append(headers.get("proxy-authorization", ""))
            if target == "forbidden.example:443":
                writer.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                await writer.drain()
                return
            if target == "reauth.example:443":
                writer.write(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                await writer.drain()
                return
            writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await writer.drain()
            # Echo tunnel bytes prefixed with target to verify bidirectional relay
            while True:
                data = await reader.read(4096)
                if not data:
                    break
                writer.write(b"ECHO:" + data)
                await writer.drain()
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except OSError:
                pass

    srv_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    srv_ctx.load_cert_chain(str(tmp / "srv.crt"), str(tmp / "srv.key"))
    mock_port = free_port()
    mock_server = await asyncio.start_server(mock_xolotl, "127.0.0.1", mock_port, ssl=srv_ctx)

    bad_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    bad_ctx.load_cert_chain(str(tmp / "bad.crt"), str(tmp / "bad.key"))
    bad_port = free_port()
    bad_server = await asyncio.start_server(mock_xolotl, "127.0.0.1", bad_port, ssl=bad_ctx)

    bridge_port = free_port()
    cfg_path = tmp / "bridge.json"
    cfg_path.write_text(json.dumps({
        "listen_host": "127.0.0.1",
        "listen_port": bridge_port,
        "upstream": f"https://localhost:{mock_port}",
        "key_command": [str(key_script)],
        "upstream_user": "agy",
        "ca_file": str(tmp / "ca.crt"),
        "connect_timeout_secs": 5,
    }))
    bridge_log = tmp / "bridge.stderr"
    proc = await asyncio.create_subprocess_exec(
        "/usr/bin/python3", bridge_path, "--config", str(cfg_path),
        stderr=open(bridge_log, "wb"),
    )

    try:
        # Wait for bridge to listen
        for _ in range(50):
            try:
                r, w = await asyncio.open_connection("127.0.0.1", bridge_port)
                w.close()
                await w.wait_closed()
                break
            except OSError:
                await asyncio.sleep(0.05)
        else:
            raise RuntimeError("bridge did not start")

        async def raw_request(payload: bytes) -> bytes:
            r, w = await asyncio.open_connection("127.0.0.1", bridge_port)
            w.write(payload)
            await w.drain()
            out = await r.read(4096)
            w.close()
            await w.wait_closed()
            return out

        # Non-CONNECT -> 405
        resp = await raw_request(b"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n")
        assert resp.startswith(b"HTTP/1.1 405 "), f"expected 405: {resp!r}"

        # Malformed target -> 400
        resp = await raw_request(b"CONNECT no-port HTTP/1.1\r\nHost: no-port\r\n\r\n")
        assert resp.startswith(b"HTTP/1.1 400 "), f"expected 400: {resp!r}"

        # Oversized head -> 431
        resp = await raw_request(b"CONNECT example.com:443 HTTP/1.1\r\nX-Pad: " + b"A" * 17000 + b"\r\n\r\n")
        assert resp.startswith(b"HTTP/1.1 431 "), f"expected 431: {resp!r}"

        # Two concurrent tunnels verify rotation (v1, v2) and pipelined data
        async def do_tunnel(target: str, msg: bytes):
            r, w = await asyncio.open_connection("127.0.0.1", bridge_port)
            w.write(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n".encode("ascii") + msg)
            await w.drain()
            head = await r.readuntil(b"\r\n\r\n")
            assert head.startswith(b"HTTP/1.1 200 "), (
                f"expected 200: {head!r}; bridge log: {bridge_log.read_text(errors='replace')}"
            )
            reply = await r.readexactly(len(b"ECHO:" + msg))
            assert reply == b"ECHO:" + msg, f"bad echo: {reply!r}"
            w.close()
            await w.wait_closed()

        await asyncio.gather(
            do_tunnel("daily-cloudcode-pa.googleapis.com:443", b"hello-1"),
            do_tunnel("daily-cloudcode-pa.googleapis.com:443", b"hello-2"),
        )
        expected_auths = {
            "Basic " + base64.b64encode(b"agy:super-secret-key-v1").decode("ascii"),
            "Basic " + base64.b64encode(b"agy:super-secret-key-v2").decode("ascii"),
        }
        assert set(seen_auths) == expected_auths, f"auth mismatch: {seen_auths!r}"

        # Upstream 403 -> client 403; upstream 407 -> client 502 (never leaks 407 locally)
        resp = await raw_request(b"CONNECT forbidden.example:443 HTTP/1.1\r\nHost: forbidden.example:443\r\n\r\n")
        assert resp.startswith(b"HTTP/1.1 403 "), f"expected 403: {resp!r}"
        resp = await raw_request(b"CONNECT reauth.example:443 HTTP/1.1\r\nHost: reauth.example:443\r\n\r\n")
        assert resp.startswith(b"HTTP/1.1 502 "), f"expected 502 for upstream 407: {resp!r}"

        # Failing and empty key commands -> 502
        for mode in ("fail", "empty"):
            key_state.write_text(mode)
            resp = await raw_request(b"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
            assert resp.startswith(b"HTTP/1.1 502 "), f"expected 502 on key {mode}: {resp!r}"
        key_state.write_text("10")

        # Verify no secret (stdout or stderr from helper) was ever written to stderr logs
        logs = bridge_log.read_text(encoding="utf-8", errors="replace")
        assert "super-secret-key" not in logs, f"secret leaked into logs: {logs}"
        assert "secret-on-stderr-do-not-log" not in logs, f"helper stderr leaked into logs: {logs}"
    finally:
        proc.terminate()
        await proc.wait()

    # Untrusted upstream CA must fail TLS verification -> 502
    bad_bridge_port = free_port()
    proc2 = await asyncio.create_subprocess_exec(
        "/usr/bin/python3", bridge_path,
        "--listen-host", "127.0.0.1",
        "--listen-port", str(bad_bridge_port),
        "--upstream", f"https://localhost:{bad_port}",
        "--key-command", str(key_script),
        "--ca-file", str(tmp / "ca.crt"),
        stderr=asyncio.subprocess.PIPE,
    )
    try:
        for _ in range(50):
            try:
                r, w = await asyncio.open_connection("127.0.0.1", bad_bridge_port)
                w.close()
                await w.wait_closed()
                break
            except OSError:
                await asyncio.sleep(0.05)
        r, w = await asyncio.open_connection("127.0.0.1", bad_bridge_port)
        w.write(b"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
        await w.drain()
        resp = await r.read(4096)
        assert resp.startswith(b"HTTP/1.1 502 "), f"expected 502 on untrusted CA: {resp!r}"
        w.close()
        await w.wait_closed()
    finally:
        proc2.terminate()
        await proc2.wait()

    mock_server.close()
    await mock_server.wait_closed()
    bad_server.close()
    await bad_server.wait_closed()


asyncio.run(run_tests())
print("ok: bridge framing, auth rotation, TLS verification, error mapping and secret redaction")
PY

# 3. Validate policy-check gating of t3code-server restart in tasks/xolotl-forward-proxy.yml
mkdir -p "$tmp/fake-s6" "$tmp/fake-t3"
cat > "$tmp/fake-s6/s6-svok" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$tmp/fake-s6/s6-svstat" <<'SH'
#!/bin/sh
echo true
SH
cat > "$tmp/fake-s6/s6-svc" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/s6-svc.calls"
SH
cat > "$tmp/fake-t3/t3-no-policy" <<'SH'
#!/bin/sh
exit 1
SH
cat > "$tmp/fake-t3/t3-invalid" <<'SH'
#!/bin/sh
if [ "$1" = "policy" ] && [ "$2" = "--help" ]; then exit 0; fi
exit 1
SH
cat > "$tmp/fake-t3/t3-valid" <<'SH'
#!/bin/sh
if [ "$1" = "policy" ] && [ "$2" = "--help" ]; then exit 0; fi
if [ "$1" = "policy" ] && [ "$2" = "check" ]; then exit 0; fi
exit 1
SH
chmod +x "$tmp/fake-s6/"* "$tmp/fake-t3/"*
printf '{"schemaVersion":1,"organization":"wyrd-company"}\n' > "$tmp/policy.json"

"$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/tasks/xolotl-forward-proxy.yml" "$tmp" <<'PY'
import sys, yaml
src, tmp = sys.argv[1:]
tasks = yaml.safe_load(open(src))
picked = [t for t in tasks if t["name"] in (
    "Validate T3 Code managed policy when t3 CLI supports policy check",
    "Restart t3code-server when its managed policy changed",
)]
play = [{
    "name": "policy-restart-guard",
    "hosts": "localhost",
    "connection": "local",
    "gather_facts": False,
    "vars": {
        "t3code_policy_path": tmp + "/policy.json",
        "s6_command_dir": tmp + "/fake-s6",
        "t3code_service_dir": tmp + "/fake-svc",
        "rendered_templates": {"results": [{"changed": True, "dest": tmp + "/policy.json"}]},
    },
    "tasks": picked,
}]
open(tmp + "/guard-play.yml", "w").write(yaml.safe_dump(play))
PY

run_guard() {
  : > "$tmp/s6-svc.calls"
  ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/guard-play.yml" -e "t3code_cli_path=$1" >"$tmp/guard.log" 2>&1
}

# Missing checker -> succeeds without restarting
run_guard "$tmp/fake-t3/missing" || { cat "$tmp/guard.log"; fail "missing checker failed"; }
[ ! -s "$tmp/s6-svc.calls" ] || fail "restarted without checker: $(cat "$tmp/s6-svc.calls")"

# CLI without policy subcommand -> succeeds without restarting
run_guard "$tmp/fake-t3/t3-no-policy" || { cat "$tmp/guard.log"; fail "no-policy checker failed"; }
[ ! -s "$tmp/s6-svc.calls" ] || fail "restarted without policy check support: $(cat "$tmp/s6-svc.calls")"

# Invalid policy -> fails validation and does not restart
if run_guard "$tmp/fake-t3/t3-invalid"; then
  fail "invalid policy unexpectedly passed"
fi
[ ! -s "$tmp/s6-svc.calls" ] || fail "restarted after failed policy check: $(cat "$tmp/s6-svc.calls")"

# Valid policy -> passes and restarts once
run_guard "$tmp/fake-t3/t3-valid" || { cat "$tmp/guard.log"; fail "valid policy failed"; }
[ "$(wc -l < "$tmp/s6-svc.calls")" -eq 1 ] || fail "expected 1 restart call, got: $(cat "$tmp/s6-svc.calls")"
echo "ok: policy validation gates t3code-server restart"

echo PASS
