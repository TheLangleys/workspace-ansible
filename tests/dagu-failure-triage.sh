#!/usr/bin/env bash
# Exercises Dagu failure triage configuration rendering, notification
# reconciliation, secret preservation, silenced-route preservation, coverage
# auditing, first-boot maintenance, and Ansible disabled-mode gating against
# isolated local Dagu 2.27 instances (auth.mode: none and auth.mode: builtin).
#
# Usage: tests/dagu-failure-triage.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/agent.XXXXXXXX)"
pid=""
wh_pid=""
extra_pids=()
cleanup() {
    for p in "${pid:-}" "${wh_pid:-}" "${extra_pids[@]:-}"; do
        if [ -n "$p" ]; then
            kill "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        fi
    done
    rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
checks=0
pass() { checks=$((checks + 1)); echo "ok   $*"; }

# ---------------------------------------------------------------------------
# 1. Template rendering (legacy 0.0.0.0 vs loopback 127.0.0.1 + fork overlay override)
# ---------------------------------------------------------------------------
mkdir -p "$tmp/play/templates/etc/dagu" "$tmp/etc" "$tmp/out"
cp "$root/templates/etc/dagu/triage.json.j2" "$root/templates/etc/dagu/config.yml.j2" "$tmp/play/templates/etc/dagu/"
printf 'workspace: demo\nname: Demo\norg: example-org\ndomain_name: demo.alpha.internal\n' >"$tmp/etc/config.yml"
printf '#!/usr/bin/env bash\nexec /usr/local/bin/dagu start-all --host 0.0.0.0 --port 8080 --config /etc/dagu/config.yml "$@"\n' >"$tmp/dagu-service-legacy"
printf '#!/usr/bin/env bash\nexec /usr/local/bin/dagu start-all --host 127.0.0.1 --port 8080 --config /etc/dagu/config.yml "$@"\n' >"$tmp/dagu-service-loopback"
printf '#!/usr/bin/env bash\nexec /usr/local/bin/dagu start-all --host="::1" --port="52823" --config /etc/dagu/config.yml "$@"\n' >"$tmp/dagu-service-ipv6"

"$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/container.yml" "$tmp" <<'PY'
import sys, yaml
src, tmp = sys.argv[1:]
play = yaml.safe_load(open(src))[0]
tasks = play["tasks"]
root_block = next(t for t in tasks if t["name"] == "Apply system-wide configurations as root")
inner = root_block["block"]
inames = [t["name"] for t in inner]
keep = [t for t in tasks if t["name"] in (
    "Load variables from workspace options", "Look for the fork overlay", "Load the fork's variables")]
block = inner[: inames.index("Render and deploy templates to /etc") + 1]
for t in block:
    for module in t.values():
        if isinstance(module, dict):
            module.pop("owner", None); module.pop("group", None)
    t.pop("become", None)
    if "ansible.builtin.file" in t:
        t["ansible.builtin.file"]["path"] = t["ansible.builtin.file"]["path"].replace('"/etc/', '"' + tmp + '/out/etc/')
out = [{"name": "triage-template", "hosts": "localhost", "connection": "local", "gather_facts": False,
        "tasks": keep + [{"name": "root", "vars": root_block["vars"], "block": block}]}]
body = yaml.safe_dump(out).replace("/etc/workspace/config.yml", tmp + "/etc/config.yml")
body = body.replace("/etc/{{", tmp + "/out/etc/{{").replace('"/etc/{{', '"' + tmp + '/out/etc/{{')
open(tmp + "/play/play.yml", "w").write(body)
PY

rendered="$tmp/out/etc/dagu/triage.json"
dagu_cfg="$tmp/out/etc/dagu/config.yml"

# 1a. Legacy 0.0.0.0 container MUST retain auth.mode: builtin and keep triage off by default.
ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" -e "dagu_service_script=$tmp/dagu-service-legacy" >/dev/null
[ -f "$rendered" ] || fail "triage.json was not rendered"
[ -f "$dagu_cfg" ] || fail "dagu config.yml was not rendered"
grep -Eq '^[[:space:]]+mode:[[:space:]]*builtin$' "$dagu_cfg" || fail "legacy 0.0.0.0 container must keep auth.mode: builtin"
[ "$(jq -r '.enabled' "$rendered")" = "false" ] || fail "legacy 0.0.0.0 container must keep triage disabled by default"
pass "legacy 0.0.0.0 dagu-service keeps auth.mode: builtin and triage disabled by default"

# 1b. Rebuilt loopback 127.0.0.1 container defaults to auth.mode: none and triage enabled.
ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" -e "dagu_service_script=$tmp/dagu-service-loopback" >/dev/null
grep -Eq '^[[:space:]]+mode:[[:space:]]*none$' "$dagu_cfg" || fail "loopback dagu auth.mode must be none"
[ "$(jq -r '.enabled' "$rendered")" = "true" ] || fail "loopback default enabled must be true"
[ "$(jq -r '.command_timeout_sec' "$rendered")" = "25" ] || fail "default command_timeout_sec must be 25"
[ "$(jq -r '.dagu_auth_vault_path' "$rendered")" = "" ] || fail "default dagu_auth_vault_path must be empty"
[ "$(jq -r '.dagu_public_url' "$rendered")" = "https://workflows.demo.alpha.internal" ] || fail "dagu_public_url mismatch"
[ "$(jq -r '.workspace' "$rendered")" = "demo" ] || fail "workspace mismatch"
[ "$(jq -r '.t3_provider' "$rendered")" = "antigravity" ] || fail "provider mismatch"
[ "$(jq -r '.t3_model' "$rendered")" = "gemini-4-neon" ] || fail "model mismatch"
[ "$(jq -r '.t3_options[0]' "$rendered")" = "thought_level=high" ] || fail "thought_level option mismatch"
[ "$(jq -r '.t3_project' "$rendered")" = "/workflows/local" ] || fail "default project mismatch"
pass "loopback 127.0.0.1 template default rendering (auth.mode: none + triage enabled)"

# 1c. Quoted IPv6 loopback (--host="::1" --port="52823") propagates http://[::1]:52823 consistently.
ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" -e "dagu_service_script=$tmp/dagu-service-ipv6" >/dev/null
grep -Eq '^[[:space:]]+mode:[[:space:]]*none$' "$dagu_cfg" || fail "ipv6 loopback dagu auth.mode must be none"
[ "$(jq -r '.enabled' "$rendered")" = "true" ] || fail "ipv6 loopback default enabled must be true"
[ "$(jq -r '.dagu_url' "$rendered")" = "http://[::1]:52823" ] || fail "ipv6 loopback dagu_url mismatch: $(jq -r '.dagu_url' "$rendered")"
pass "quoted IPv6 loopback (--host=\"::1\" --port=\"52823\") propagates http://[::1]:52823 consistently"

mkdir -p "$tmp/play/fork"
cat >"$tmp/play/fork/vars.yml" <<'YAML'
dagu_auth_mode: builtin
dagu_triage_enabled: false
dagu_triage_escalation_target: oncall
dagu_triage_max_threads_per_hour: 3
YAML
ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" >/dev/null
grep -Eq '^[[:space:]]+mode:[[:space:]]*builtin$' "$dagu_cfg" || fail "fork override dagu_auth_mode failed"
[ "$(jq -r '.enabled' "$rendered")" = "false" ] || fail "fork override enabled failed"
[ "$(jq -r '.escalation_target' "$rendered")" = "oncall" ] || fail "fork override escalation_target failed"
[ "$(jq -r '.max_threads_per_hour' "$rendered")" = "3" ] || fail "fork override max_threads_per_hour failed"
pass "template fork-overlay overrides"

# ---------------------------------------------------------------------------
# 2. Reconciler, secret preservation, silenced routes, audit & maintain (auth.mode: none)
# ---------------------------------------------------------------------------
reconcile="$root/templates/usr/local/bin/dagu-triage-reconcile"
chmod +x "$reconcile" "$root/templates/usr/local/bin/dagu-triage-hook"

mkdir -p "$tmp/dagu1/dags" "$tmp/dagu1/home" "$tmp/state1" "$tmp/stubs"
for d in custom-dag silenced-dag narrow-dag; do
    cat >"$tmp/dagu1/dags/$d.yml" <<'YAML'
steps:
  - name: hello
    run: echo hi
YAML
done
cat >"$tmp/dagu1/config.yml" <<YAML
skip_examples: true
auth:
  mode: none
paths:
  dags_dir: $tmp/dagu1/dags
YAML

# Local HTTP receiver to verify inline webhook Authorization header survives reconcile unmasked.
wh_port=$((18400 + RANDOM % 1000))
python3 - "$wh_port" "$tmp/webhook-received.jsonl" <<'PY' &
import http.server, json, sys
port, out_path = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8", errors="replace")
        with open(out_path, "a") as fh:
            fh.write(json.dumps({"auth": self.headers.get("Authorization"), "body": body}) + "\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
wh_pid=$!

cat >"$tmp/stubs/notify-send" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/gap-alerts.log"
SH
chmod +x "$tmp/stubs/notify-send"

cat >"$tmp/stubs/ensure-t3-project" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/ensure-project.log"
echo "Registered project"
SH
chmod +x "$tmp/stubs/ensure-t3-project"

port1=$((18200 + RANDOM % 1000))
DAGU_COORDINATOR_ENABLED=false DAGU_HOME="$tmp/dagu1/home" \
    dagu start-all --host 127.0.0.1 --port "$port1" --config "$tmp/dagu1/config.yml" >"$tmp/dagu1.log" 2>&1 &
pid=$!
for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:$port1/api/v1/health" >/dev/null 2>&1; then break; fi
    sleep 0.25
done

# Pre-seed an existing webhook channel, a DISABLED global route set, a non-inheriting workspace route,
# an inline webhook with an Authorization secret on custom-dag, a disabled DAG override (silenced-dag),
# and a narrow-event DAG override (narrow-dag).
wh_id=$(curl -fsS -X POST "http://127.0.0.1:$port1/api/v1/notification-channels" \
    -H 'Content-Type: application/json' \
    -d '{"name":"existing-webhook","type":"webhook","enabled":true,"webhook":{"url":"https://example.invalid/hook"}}' \
    | jq -r '.id')

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/notification-routes/global" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":false,\"routes\":[{\"id\":\"keep-global\",\"channelId\":\"$wh_id\",\"enabled\":true,\"events\":[\"dag.run.failed\"]}]}" \
    >/dev/null

curl -fsS -X POST "http://127.0.0.1:$port1/api/v1/workspaces" \
    -H 'Content-Type: application/json' \
    -d '{"name":"ops"}' >/dev/null

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/notification-routes/workspaces/ops" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"inheritGlobal\":false,\"routes\":[{\"id\":\"keep-ops\",\"channelId\":\"$wh_id\",\"enabled\":true,\"events\":[\"dag.run.failed\"]}]}" \
    >/dev/null

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/dags/custom-dag/notifications" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"events\":[\"dag.run.failed\"],\"targets\":[{\"id\":\"inline-wh\",\"name\":\"secret-wh\",\"type\":\"webhook\",\"enabled\":true,\"webhook\":{\"url\":\"http://127.0.0.1:$wh_port/hook\",\"headers\":{\"Authorization\":\"Bearer distinct-fixture-secret\"},\"allowInsecureHttp\":true,\"allowPrivateNetwork\":true}}],\"subscriptions\":[{\"id\":\"keep-dag\",\"channelId\":\"$wh_id\",\"enabled\":true,\"events\":[\"dag.run.failed\"]}]}" \
    >/dev/null

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/dags/silenced-dag/notifications" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":false,\"events\":[\"dag.run.failed\"],\"subscriptions\":[{\"id\":\"keep-silenced\",\"channelId\":\"$wh_id\",\"enabled\":true}]}" \
    >/dev/null

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/dags/narrow-dag/notifications" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"events\":[\"dag.run.failed\"],\"subscriptions\":[{\"id\":\"keep-narrow\",\"channelId\":\"$wh_id\",\"enabled\":true}]}" \
    >/dev/null

# Verify baseline webhook delivery receives the unmasked Authorization header.
curl -fsS -X POST "http://127.0.0.1:$port1/api/v1/dags/custom-dag/notifications/test" \
    -H 'Content-Type: application/json' -d '{"targetId":"inline-wh"}' >/dev/null
[ "$(jq -r '.auth' "$tmp/webhook-received.jsonl" | tail -n1)" = "Bearer distinct-fixture-secret" ] || fail "baseline webhook auth header mismatch"

cat >"$tmp/triage1.json" <<JSON
{
  "enabled": true,
  "workspace": "fixture",
  "dagu_url": "http://127.0.0.1:$port1",
  "dagu_auth_vault_path": "",
  "t3_project": "/workflows/local",
  "state_dir": "$tmp/state1"
}
JSON

# First-boot --maintain registers T3 project, bootstraps Dagu routes, writes provisioned.json.
maint1=$(DAGU_TRIAGE_ENSURE_PROJECT_BIN="$tmp/stubs/ensure-t3-project" \
    DAGU_TRIAGE_NOTIFY_BIN="$tmp/stubs/notify-send" \
    python3 "$reconcile" --config "$tmp/triage1.json" --maintain --notify-on-gap)
[ "$(jq -r '.ok' <<<"$maint1")" = "true" ] || fail "first-boot maintain failed: $maint1"
[ "$(jq -r '.bootstrapped' <<<"$maint1")" = "true" ] || fail "first-boot expected bootstrapped=true: $maint1"
[ "$(jq -r '.scopesChecked' <<<"$maint1")" = "5" ] || fail "expected 5 scopes checked: $maint1"
[ -f "$tmp/state1/provisioned.json" ] || fail "provisioned.json marker not created"
grep -Fq "/workflows/local" "$tmp/ensure-project.log" || fail "ensure-t3-project not called on first-boot maintain"
ch_id=$(jq -r '.channelId' <<<"$maint1")
pass "first-boot --maintain registers project, reconciles 5 scopes, writes marker"

# Verify inline webhook Authorization header was NOT overwritten with a masked preview!
curl -fsS -X POST "http://127.0.0.1:$port1/api/v1/dags/custom-dag/notifications/test" \
    -H 'Content-Type: application/json' -d '{"targetId":"inline-wh"}' >/dev/null
[ "$(jq -r '.auth' "$tmp/webhook-received.jsonl" | tail -n1)" = "Bearer distinct-fixture-secret" ] || fail "reconcile overwrote inline webhook Authorization header!"
pass "inline webhook Authorization secret preserved unmasked after reconcile"

# Verify deliberately silenced routes/subscriptions stayed silenced and narrow subscriptions kept narrow events!
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-routes/global" \
    | jq -e '.routes[] | select(.id=="keep-global") | .enabled == false' >/dev/null || fail "silenced global route was activated!"
curl -fsS "http://127.0.0.1:$port1/api/v1/dags/silenced-dag/notifications" \
    | jq -e '.subscriptions[] | select(.id=="keep-silenced") | .enabled == false' >/dev/null || fail "silenced DAG subscription was activated!"
curl -fsS "http://127.0.0.1:$port1/api/v1/dags/narrow-dag/notifications" \
    | jq -e '.subscriptions[] | select(.id=="keep-narrow") | (.events == ["dag.run.failed"])' >/dev/null || fail "narrow DAG subscription had its event filter widened!"
curl -fsS "http://127.0.0.1:$port1/api/v1/dags/custom-dag/notifications" \
    | jq -e '.targets[] | select(.id=="inline-wh") | (.events == ["dag.run.failed"])' >/dev/null || fail "inline-wh target had its event filter widened!"
pass "silenced destinations stay silent and narrow filters stay narrow"

# Idempotent reapply -> changed=false.
out2=$(python3 "$reconcile" --config "$tmp/triage1.json")
[ "$(jq -r '.changed' <<<"$out2")" = "false" ] || fail "reconcile not idempotent: $out2"
[ "$(jq -r '.ok' <<<"$out2")" = "true" ] || fail "second reconcile not ok: $out2"
pass "reconcile is idempotent on reapply"

# Audit MUST FAIL when DAG-wide events omit partially_succeeded even if subscription lists both!
curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/dags/narrow-dag/notifications" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"events\":[\"dag.run.failed\"],\"subscriptions\":[{\"id\":\"dagu-failure-triage\",\"channelId\":\"$ch_id\",\"enabled\":true,\"events\":[\"dag.run.failed\",\"dag.run.partially_succeeded\"]}]}" \
    >/dev/null

set +e
audit_gap=$(DAGU_TRIAGE_ENSURE_PROJECT_BIN="$tmp/stubs/ensure-t3-project" \
    DAGU_TRIAGE_NOTIFY_BIN="$tmp/stubs/notify-send" \
    python3 "$reconcile" --config "$tmp/triage1.json" --maintain --notify-on-gap)
audit_rc=$?
set -e
[ "$audit_rc" -ne 0 ] || fail "audit/maintain must fail when DAG-wide events drop partially_succeeded"
grep -Fq "narrow-dag" <<<"$audit_gap" || fail "audit output missing narrow-dag gap: $audit_gap"
grep -Fq "narrow-dag" "$tmp/gap-alerts.log" || fail "independent notify-on-gap alert did not fire on drift"
pass "maintain/audit catches narrow DAG-wide event filter drift and alerts independently"

# Disable (rollback) -> disables managed channel, removes marker, keeps silenced destinations silent.
jq '.enabled = false' "$tmp/triage1.json" >"$tmp/triage1-off.json"
out_off=$(python3 "$reconcile" --config "$tmp/triage1-off.json")
[ "$(jq -r '.changed' <<<"$out_off")" = "true" ] || fail "disable should mark changed=true"
[ ! -e "$tmp/state1/provisioned.json" ] || fail "provisioned.json should be removed on disable"
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-channels/$ch_id" | jq -e '.enabled == false' >/dev/null || fail "managed channel was not disabled"
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-channels/$wh_id" | jq -e '.enabled == true' >/dev/null || fail "existing webhook channel was disturbed"
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-routes/global" | jq -e '.routes[] | select(.id=="keep-global") | .enabled == false' >/dev/null || fail "silenced global route changed on disable"
curl -fsS "http://127.0.0.1:$port1/api/v1/dags/silenced-dag/notifications" | jq -e '.subscriptions[] | select(.id=="keep-silenced") | .enabled == false' >/dev/null || fail "silenced DAG subscription changed on disable"
pass "rollback disables managed channel, removes marker, keeps silenced routes silent"

kill "$pid"; wait "$pid" 2>/dev/null || true; pid=""
kill "$wh_pid"; wait "$wh_pid" 2>/dev/null || true; wh_pid=""

# ---------------------------------------------------------------------------
# 3. Authenticated Dagu 2.27 (auth.mode: builtin + Wyrwood/bao + disabled Ansible gate)
# ---------------------------------------------------------------------------
mkdir -p "$tmp/dagu2/dags" "$tmp/dagu2/home" "$tmp/state2"
cat >"$tmp/dagu2/config.yml" <<YAML
skip_examples: true
auth:
  mode: builtin
paths:
  dags_dir: $tmp/dagu2/dags
YAML

port2=$((18300 + RANDOM % 1000))
DAGU_COORDINATOR_ENABLED=false DAGU_HOME="$tmp/dagu2/home" \
    dagu start-all --host 127.0.0.1 --port "$port2" --config "$tmp/dagu2/config.yml" >"$tmp/dagu2.log" 2>&1 &
pid=$!
for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:$port2/api/v1/health" >/dev/null 2>&1; then break; fi
    sleep 0.25
done

# Bootstrap builtin admin user and seed an UNRELATED webhook channel.
curl -fsS -X POST "http://127.0.0.1:$port2/api/v1/auth/setup" \
    -H 'Content-Type: application/json' \
    -d '{"username":"admin","password":"TestAdminPassword123!"}' >/dev/null
admin_tok=$(curl -fsS -X POST "http://127.0.0.1:$port2/api/v1/auth/login" \
    -H 'Content-Type: application/json' \
    -d '{"username":"admin","password":"TestAdminPassword123!"}' | jq -r '.token')
curl -fsS -X POST "http://127.0.0.1:$port2/api/v1/notification-channels" \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer $admin_tok" \
    -d '{"name":"unrelated-webhook","type":"webhook","enabled":true,"webhook":{"url":"https://example.invalid/other"}}' >/dev/null

# Verify Ansible disabled-mode tasks DO NOT call reconcile when an unrelated channel exists without provisioned.json!
"$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/container.yml" "$tmp" "$port2" "$reconcile" <<'PY'
import sys, yaml
src, tmp, port2, reconcile_bin = sys.argv[1:]
play = yaml.safe_load(open(src))[0]
vscode_block = next(t for t in play["tasks"] if t["name"] == "Apply system-wide configurations as vscode")
names = {
    "Check whether local Dagu server is reachable",
    "Record Dagu reachability status",
    "Check for Dagu failure triage provisioning marker when disabled (for rollback)",
    "Reconcile Dagu failure triage notification routes",
}
selected = [t for t in vscode_block["block"] if t.get("name") in names]
out = [{
    "name": "disabled-gate",
    "hosts": "localhost",
    "connection": "local",
    "gather_facts": False,
    "vars": {
        "dagu_triage_enabled": False,
        "dagu_triage_dagu_url": f"http://127.0.0.1:{port2}",
        "container_path": "{{ lookup('env', 'PATH') }}",
        "dagu_triage_state_dir": f"{tmp}/state2",
    },
    "tasks": selected,
}]
body = yaml.safe_dump(out).replace("/usr/local/bin/dagu-triage-reconcile", reconcile_bin)
open(f"{tmp}/disabled-gate.yml", "w").write(body)
PY

cat >"$tmp/stubs/bao" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$tmp/stubs/bao"

PATH="$tmp/stubs:$PATH" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/disabled-gate.yml" >/dev/null
pass "disabled Ansible playbook skips reconcile cleanly when only unrelated channels exist"

cat >"$tmp/triage2.json" <<JSON
{
  "enabled": true,
  "workspace": "fixture-auth",
  "dagu_url": "http://127.0.0.1:$port2",
  "dagu_auth_vault_path": "kv/workspace/dagu/admin",
  "state_dir": "$tmp/state2"
}
JSON

# Without credentials, reconciler fails clearly on 401.
set +e
unauth_err=$(PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$tmp/triage2.json" 2>&1)
unauth_rc=$?
set -e
[ "$unauth_rc" -ne 0 ] || fail "expected 401 failure without credentials"
grep -Fq "HTTP 401" <<<"$unauth_err" || fail "expected HTTP 401 message: $unauth_err"
pass "authenticated Dagu rejects unauthenticated reconcile cleanly"

# With Wyrwood (stubbed bao) returning admin username/password, render a fork overlay
# combining dagu_auth_mode: builtin + dagu_triage_enabled: true + dagu_triage_auth_vault_path
# and verify end-to-end login + reconcile + audit using the rendered triage.json.
cat >"$tmp/play/fork/vars.yml" <<YAML
dagu_auth_mode: builtin
dagu_triage_enabled: true
dagu_triage_dagu_url: http://127.0.0.1:$port2
dagu_triage_auth_vault_path: kv/workspace/dagu/admin
dagu_triage_state_dir: $tmp/state2
YAML
ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" >/dev/null
grep -Eq '^[[:space:]]+mode:[[:space:]]*builtin$' "$dagu_cfg" || fail "builtin+triage fork overlay failed to render auth.mode: builtin"
[ "$(jq -r '.enabled' "$rendered")" = "true" ] || fail "builtin+triage fork overlay enabled mismatch"
[ "$(jq -r '.dagu_auth_vault_path' "$rendered")" = "kv/workspace/dagu/admin" ] || fail "builtin+triage fork overlay vault path mismatch"

cat >"$tmp/stubs/bao" <<'SH'
#!/usr/bin/env bash
printf '{"data":{"data":{"username":"admin","password":"TestAdminPassword123!"}}}\n'
SH
chmod +x "$tmp/stubs/bao"
auth_out=$(PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$rendered")
[ "$(jq -r '.ok' <<<"$auth_out")" = "true" ] || fail "authenticated reconcile failed: $auth_out"
auth_audit=$(PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$rendered" --audit)
[ "$(jq -r '.ok' <<<"$auth_audit")" = "true" ] || fail "authenticated audit failed: $auth_audit"
pass "fork overlay (auth.mode: builtin + triage enabled + vault path) reconciles and audits cleanly"

# ---------------------------------------------------------------------------
# 4. Partial provisioning failure still records ownership so disabled Ansible rolls back
# ---------------------------------------------------------------------------
mkdir -p "$tmp/state3"
cat >"$tmp/triage3-on.json" <<JSON
{
  "enabled": true,
  "workspace": "fixture-partial",
  "dagu_url": "http://127.0.0.1:0",
  "dagu_auth_vault_path": "kv/workspace/dagu/admin",
  "state_dir": "$tmp/state3"
}
JSON

# Start a tiny proxy in front of Dagu (port2) that fails GET /api/v1/notification-routes with 503
# after channel creation + global route PUT succeed.
proxy_port=$((18500 + RANDOM % 1000))
python3 - "$proxy_port" "$port2" <<'PY' &
import http.server, sys, urllib.request, urllib.error
pport, target = int(sys.argv[1]), int(sys.argv[2])
class P(http.server.BaseHTTPRequestHandler):
    def _handle(self):
        if self.command == "GET" and self.path == "/api/v1/notification-routes":
            self.send_response(503); self.end_headers(); self.wfile.write(b"injected 503"); return
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n) if n else None
        headers = {k: v for k, v in self.headers.items() if k.lower() in ("authorization", "content-type", "accept")}
        req = urllib.request.Request(f"http://127.0.0.1:{target}{self.path}", data=body, headers=headers, method=self.command)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                data = r.read()
                self.send_response(r.status); self.send_header("Content-Type", r.headers.get("Content-Type", "application/json")); self.end_headers(); self.wfile.write(data)
        except urllib.error.HTTPError as e:
            data = e.read()
            self.send_response(e.code); self.end_headers(); self.wfile.write(data)
    do_GET = do_POST = do_PUT = do_DELETE = _handle
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", pport), P).serve_forever()
PY
wh_pid=$!
sleep 0.3

# Clear the global route and delete the channel created in test 3 so partial reconcile creates a fresh one.
prev_ch=$(jq -r '.channelId' <<<"$auth_out")
curl -fsS -X PUT "http://127.0.0.1:$port2/api/v1/notification-routes/global" \
    -H 'Content-Type: application/json' -H "Authorization: Bearer $admin_tok" \
    -d '{"enabled":false,"routes":[]}' >/dev/null
curl -fsS -X DELETE "http://127.0.0.1:$port2/api/v1/notification-channels/$prev_ch" -H "Authorization: Bearer $admin_tok" >/dev/null
jq --arg u "http://127.0.0.1:$proxy_port" '.dagu_url = $u' "$tmp/triage3-on.json" >"$tmp/triage3-proxy.json"

set +e
PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$tmp/triage3-proxy.json" >/dev/null 2>&1
partial_rc=$?
set -e
[ "$partial_rc" -ne 0 ] || fail "expected partial reconcile to fail on injected 503"
[ -f "$tmp/state3/provisioned.json" ] || fail "partial reconcile failed to record provisioned.json ownership marker"
[ "$(jq -r '.complete' "$tmp/state3/provisioned.json")" = "false" ] || fail "partial marker should have complete=false"
partial_ch=$(jq -r '.channelId' "$tmp/state3/provisioned.json")
[ -n "$partial_ch" ] || fail "partial marker missing channelId"

# Now disable triage and run the actual Ansible disabled-mode tasks against healthy Dagu (port2):
# Ansible MUST detect provisioned.json, disable the partially created channel, and clear the marker!
cat >"$tmp/triage3-off.json" <<JSON
{
  "enabled": false,
  "workspace": "fixture-partial",
  "dagu_url": "http://127.0.0.1:$port2",
  "dagu_auth_vault_path": "kv/workspace/dagu/admin",
  "state_dir": "$tmp/state3"
}
JSON
sed -e "s|$tmp/state2|$tmp/state3|g" -e "s|/etc/dagu/triage.json|$tmp/triage3-off.json|g" \
    "$tmp/disabled-gate.yml" >"$tmp/disabled-rollback.yml"
PATH="$tmp/stubs:$PATH" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/disabled-rollback.yml" >/dev/null

[ ! -e "$tmp/state3/provisioned.json" ] || fail "rollback did not clear provisioned.json"
curl -fsS "http://127.0.0.1:$port2/api/v1/notification-channels/$partial_ch" \
    -H "Authorization: Bearer $admin_tok" | jq -e '.enabled == false' >/dev/null || fail "partially provisioned channel stayed enabled after disabled-mode rollback"
pass "partial provisioning records ownership before mutation and disabled Ansible rolls it back cleanly"

kill "$pid"; wait "$pid" 2>/dev/null || true; pid=""
kill "$wh_pid"; wait "$wh_pid" 2>/dev/null || true; wh_pid=""

# ---------------------------------------------------------------------------
# 5. Restart task: error propagation, down-service skip, and live s6-svc -wr PID swap
# ---------------------------------------------------------------------------
# 5a. Failing s6-svc must fail the Ansible task (rc != 0) and never report changed=true.
mkdir -p "$tmp/s6-fail-bin"
cat >"$tmp/s6-fail-bin/s6-svok" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat >"$tmp/s6-fail-bin/s6-svstat" <<'SH'
#!/usr/bin/env bash
echo true
SH
cat >"$tmp/s6-fail-bin/s6-svc" <<'SH'
#!/usr/bin/env bash
echo "s6-svc simulated failure" >&2
exit 111
SH
chmod +x "$tmp/s6-fail-bin/"*

"$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/container.yml" "$tmp" <<'PY'
import sys, yaml
src, tmp = sys.argv[1:]
play = yaml.safe_load(open(src))[0]
root_block = next(t for t in play["tasks"] if t["name"] == "Apply system-wide configurations as root")
restart_task = next(t for t in root_block["block"] if t.get("name") == "Restart dagu when its server configuration changed")

def write_play(out_path, cmd_prefix, svc_dir):
    t = yaml.safe_load(yaml.safe_dump(restart_task))
    t["ansible.builtin.shell"]["cmd"] = (
        t["ansible.builtin.shell"]["cmd"]
        .replace("/command/", cmd_prefix + "/")
        .replace("/run/service/dagu", svc_dir)
    )
    out = [{
        "name": "restart-test",
        "hosts": "localhost",
        "connection": "local",
        "gather_facts": False,
        "vars": {
            "rendered_templates": {"results": [{"changed": True, "dest": "/etc/dagu/config.yml"}]}
        },
        "tasks": [t],
    }]
    open(out_path, "w").write(yaml.safe_dump(out))

write_play(f"{tmp}/restart-fail.yml", f"{tmp}/s6-fail-bin", f"{tmp}/fake-svc")
write_play(f"{tmp}/restart-live.yml", "/command", f"{tmp}/live-s6-svc")
PY

set +e
fail_out=$(ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/restart-fail.yml" 2>&1)
fail_rc=$?
set -e
[ "$fail_rc" -ne 0 ] || fail "restart task masked failing s6-svc: $fail_out"
grep -Fq "failed=1" <<<"$fail_out" || fail "expected failed=1 in ansible output: $fail_out"
grep -Fq "changed=0" <<<"$fail_out" || fail "failing s6-svc must not report changed: $fail_out"
pass "restart task propagates s6-svc failure instead of reporting changed=true"

# 5b. Real s6-supervise: down service is skipped cleanly; up service swaps PID before task returns.
mkdir -p "$tmp/live-s6-svc"
touch "$tmp/live-s6-svc/down"
cat >"$tmp/live-s6-svc/run" <<'SH'
#!/bin/sh
trap 'sleep 0.3; exit 0' TERM
while true; do sleep 0.1; done
SH
chmod +x "$tmp/live-s6-svc/run"

/command/s6-supervise "$tmp/live-s6-svc" >/dev/null 2>&1 &
sup_pid=$!
extra_pids+=("$sup_pid")
for _ in $(seq 1 40); do
    if /command/s6-svok "$tmp/live-s6-svc" 2>/dev/null; then break; fi
    sleep 0.05
done

down_out=$(ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/restart-live.yml")
grep -Fq "changed=0" <<<"$down_out" || fail "supervised-but-down service should not restart: $down_out"

/command/s6-svc -u "$tmp/live-s6-svc"
pid_before=""
for _ in $(seq 1 40); do
    pid_before=$(/command/s6-svstat -p "$tmp/live-s6-svc" 2>/dev/null || true)
    if [[ "$pid_before" =~ ^[0-9]+$ ]]; then break; fi
    sleep 0.05
done
[ -n "$pid_before" ] || fail "failed to start test s6 service"

up_out=$(ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/restart-live.yml")
pid_after=$(/command/s6-svstat -p "$tmp/live-s6-svc")
grep -Fq "changed=1" <<<"$up_out" || fail "running s6 service restart did not report changed=1: $up_out"
[ "$pid_before" != "$pid_after" ] || fail "s6-svc -wr returned before PID changed ($pid_before == $pid_after)"
/command/s6-svc -dx "$tmp/live-s6-svc" || true
wait "$sup_pid" 2>/dev/null || true
pass "restart task skips down service and confirms process replacement via s6-svc -wr"

# ---------------------------------------------------------------------------
# 6. Post-restart health wait enforces a single wall-clock deadline
# ---------------------------------------------------------------------------
"$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/container.yml" "$tmp" <<'PY'
import sys, yaml
src, tmp = sys.argv[1:]
play = yaml.safe_load(open(src))[0]
vscode_block = next(t for t in play["tasks"] if t["name"] == "Apply system-wide configurations as vscode")
names = {
    "Wait for restarted local Dagu server to become healthy",
    "Check whether local Dagu server is reachable",
    "Record Dagu reachability status",
}
selected = [t for t in vscode_block["block"] if t.get("name") in names]
selected.append({
    "name": "Write reachability result",
    "ansible.builtin.copy": {
        "content": "{{ dagu_reachable | to_json }}",
        "dest": "{{ result_file }}",
    },
})
out = [{
    "name": "health-wait-test",
    "hosts": "localhost",
    "connection": "local",
    "gather_facts": False,
    "vars": {
        "dagu_restarted": {"changed": True},
    },
    "tasks": selected,
}]
open(f"{tmp}/health-wait.yml", "w").write(yaml.safe_dump(out))
PY

health_port=$((18600 + RANDOM % 1000))
python3 - "$health_port" <<'PY' &
import http.server, sys, time
port = int(sys.argv[1])
flaky_calls = {"n": 0}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/503"):
            self.send_response(503); self.end_headers(); self.wfile.write(b"unavailable")
        elif self.path.startswith("/slow"):
            time.sleep(5)
            try:
                self.send_response(503); self.end_headers()
            except OSError:
                pass
        elif self.path.startswith("/flaky"):
            flaky_calls["n"] += 1
            if flaky_calls["n"] == 1:
                self.send_response(503); self.end_headers()
            else:
                self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
        elif self.path.startswith("/trickle200") or self.path.startswith("/trickle503"):
            status = "200 OK" if self.path.startswith("/trickle200") else "503 Service Unavailable"
            try:
                self.wfile.write(f"HTTP/1.1 {status}\r\n".encode())
                self.wfile.flush()
                for i in range(10):
                    time.sleep(0.4)
                    self.wfile.write(f"X-Pad-{i}: ok\r\n".encode())
                    self.wfile.flush()
                self.wfile.write(b"Content-Length: 2\r\n\r\nok")
                self.wfile.flush()
            except OSError:
                pass
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *args): pass
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
PY
health_pid=$!
extra_pids+=("$health_pid")
sleep 0.2

python3 - "$tmp/health-wait.yml" "$health_port" "$tmp" <<'PY'
import json, os, subprocess, sys, time
play, port, tmp = sys.argv[1], int(sys.argv[2]), sys.argv[3]
env = dict(os.environ, ANSIBLE_LOCALHOST_WARNING="False", ANSIBLE_INVENTORY_UNPARSED_WARNING="False")

def run_case(prefix, wait_sec, expect_reachable, max_wall_sec):
    res_file = f"{tmp}/reach-{prefix}.json"
    t0 = time.monotonic()
    r = subprocess.run(
        ["ansible-playbook", play,
         "-e", f"dagu_triage_dagu_url=http://127.0.0.1:{port}/{prefix}",
         "-e", f"dagu_restart_wait_sec={wait_sec}",
         "-e", f"result_file={res_file}"],
        env=env, capture_output=True, text=True, check=True,
    )
    elapsed = time.monotonic() - t0
    val = json.loads(open(res_file).read())
    assert val is expect_reachable, f"{prefix}: expected dagu_reachable={expect_reachable}, got {val}"
    assert elapsed <= max_wall_sec, f"{prefix}: wall time {elapsed:.2f}s exceeded {max_wall_sec}s"
    return elapsed

# Measure warm Ansible baseline on the quick flaky-to-200 case, then verify strict budgets on 503, slow, and trickling headers.
e_flaky = run_case("flaky", 5, True, 4.5)
e_503 = run_case("503", 3, False, 4.8)
e_slow = run_case("slow", 2, False, 3.8)
e_trickle503 = run_case("trickle503", 2, False, 3.8)
e_trickle200 = run_case("trickle200", 2, False, 3.8)
print(
    f"health-wait timings: flaky={e_flaky:.2f}s (200), 503={e_503:.2f}s (3s), "
    f"slow={e_slow:.2f}s (2s), trickle503={e_trickle503:.2f}s (2s), trickle200={e_trickle200:.2f}s (2s)"
)
PY
pass "post-restart health wait enforces wall-clock deadline on 503, slow, and trickling-header endpoints"

# ---------------------------------------------------------------------------
# 7. In-container Caddy mTLS proxy in front of loopback Dagu 2.27
# ---------------------------------------------------------------------------
if command -v caddy >/dev/null 2>&1; then
    mkdir -p "$tmp/mtls/etc/caddy/system.d" "$tmp/mtls/dags" "$tmp/mtls/home" "$tmp/mtls/play/templates"
    cp "$root/templates/dagu-proxy.caddy.j2" "$tmp/mtls/play/templates/"
    cat >"$tmp/mtls/etc/caddy/Caddyfile" <<CADDY
{
	admin unix/$tmp/mtls/admin.sock
	auto_https disable_redirects
}

import $tmp/mtls/etc/caddy/system.d/*.caddy
CADDY

    # Create test homelab CA and client certificates (single-SAN, multi-SAN, other, suffix/prefix/space spoofs).
    /usr/bin/openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout "$tmp/mtls/ca.key" -out "$tmp/mtls/ca.crt" -days 1 -nodes \
        -subj "/CN=Test Homelab Root CA" >/dev/null 2>&1
    for spec in \
        'edge|DNS:edge.homelab.internal' \
        'edge_multi|DNS:ingress.homelab.internal,DNS:edge.homelab.internal' \
        'other|DNS:other.homelab.internal' \
        'suffix_spoof|DNS:badedge.homelab.internal' \
        'prefix_spoof|DNS:edge.homelab.internal.evil' \
        'space_spoof|DNS:"evil edge.homelab.internal"'; do
        cname="${spec%%|*}"
        csan="${spec#*|}"
        printf 'subjectAltName=%s\nextendedKeyUsage=clientAuth\n' "$csan" >"$tmp/mtls/$cname.ext"
        /usr/bin/openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -keyout "$tmp/mtls/$cname.key" -out "$tmp/mtls/$cname.csr" -nodes \
            -subj "/CN=$cname" >/dev/null 2>&1
        /usr/bin/openssl x509 -req -in "$tmp/mtls/$cname.csr" \
            -CA "$tmp/mtls/ca.crt" -CAkey "$tmp/mtls/ca.key" -CAcreateserial \
            -out "$tmp/mtls/$cname.crt" -days 1 -extfile "$tmp/mtls/$cname.ext" >/dev/null 2>&1
    done

    read -r dagu_mtls_port proxy_mtls_port edge_mtls_port < <(python3 -c '
import socket
socks = []
ports = []
for _ in range(3):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    ports.append(str(s.getsockname()[1]))
    socks.append(s)
for s in socks:
    s.close()
print(" ".join(ports))
')

    cat >"$tmp/mtls/dagu.yml" <<YAML
skip_examples: true
auth:
  mode: none
paths:
  dags_dir: $tmp/mtls/dags
YAML
    DAGU_COORDINATOR_ENABLED=false DAGU_HOME="$tmp/mtls/home" \
        dagu start-all --host 127.0.0.1 --port "$dagu_mtls_port" --config "$tmp/mtls/dagu.yml" >"$tmp/mtls/dagu.log" 2>&1 &
    dagu_mtls_pid=$!
    extra_pids+=("$dagu_mtls_pid")
    for _ in $(seq 1 40); do
        if curl -fsS "http://127.0.0.1:$dagu_mtls_port/api/v1/health" >/dev/null 2>&1; then break; fi
        sleep 0.25
    done

    "$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/container.yml" "$tmp" "$dagu_mtls_port" "$proxy_mtls_port" <<'PY'
import sys, yaml
src, tmp, dagu_port, proxy_port = sys.argv[1:]
play = yaml.safe_load(open(src))[0]
root_block = next(t for t in play["tasks"] if t["name"] == "Apply system-wide configurations as root")
names = {
    "Check homelab CA certificate and Caddy installation for Dagu mTLS proxy",
    "Ensure self-signed TLS certificate exists for Dagu mTLS proxy",
    "Deploy Caddy mTLS proxy snippet for Dagu",
    "Remove Caddy mTLS proxy snippet for Dagu when disabled",
    "Reload caddy when its configuration changed",
}
selected = []
for t in root_block["block"]:
    if t.get("name") in names:
        t = yaml.safe_load(yaml.safe_dump(t))
        for module in t.values():
            if isinstance(module, dict):
                module.pop("owner", None); module.pop("group", None)
        selected.append(t)
selected = yaml.safe_load(yaml.safe_dump(selected).replace("/etc/caddy/", f"{tmp}/mtls/etc/caddy/"))
out = [{
    "name": "mtls-proxy-test",
    "hosts": "localhost",
    "connection": "local",
    "gather_facts": False,
    "vars": {
        "dagu_proxy_enabled": True,
        "dagu_proxy_port": int(proxy_port),
        "dagu_proxy_cert_file": f"{tmp}/mtls/etc/caddy/dagu-proxy.crt",
        "dagu_proxy_key_file": f"{tmp}/mtls/etc/caddy/dagu-proxy.key",
        "dagu_proxy_client_ca_file": f"{tmp}/mtls/ca.crt",
        "caddy_config_file": f"{tmp}/mtls/etc/caddy/Caddyfile",
        "caddy_admin_socket": f"{tmp}/mtls/admin.sock",
        "dagu_triage_dagu_url": f"http://127.0.0.1:{dagu_port}",
    },
    "tasks": selected,
}]
open(f"{tmp}/mtls/play/play.yml", "w").write(yaml.safe_dump(out))
PY

    ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$tmp/mtls/play/play.yml" >/dev/null
    [ -s "$tmp/mtls/etc/caddy/dagu-proxy.crt" ] || fail "dagu-proxy.crt was not generated"
    [ -s "$tmp/mtls/etc/caddy/dagu-proxy.key" ] || fail "dagu-proxy.key was not generated"
    [ -s "$tmp/mtls/etc/caddy/system.d/dagu-proxy.caddy" ] || fail "dagu-proxy.caddy was not rendered"

    # Re-run must be idempotent (changed=0).
    idem_out=$(ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$tmp/mtls/play/play.yml")
    grep -Fq "changed=0" <<<"$idem_out" || fail "dagu mTLS proxy tasks not idempotent: $idem_out"

    # Validate and start workspace Caddy (with live admin socket) + simulated host edge Caddy.
    caddy validate --config "$tmp/mtls/etc/caddy/Caddyfile" --adapter caddyfile >/dev/null 2>&1 || fail "rendered dagu-proxy.caddy failed caddy validate"
    caddy run --config "$tmp/mtls/etc/caddy/Caddyfile" --adapter caddyfile >"$tmp/mtls/ws-caddy.log" 2>&1 &
    ws_caddy_pid=$!
    extra_pids+=("$ws_caddy_pid")
    for _ in $(seq 1 40); do
        if [ -S "$tmp/mtls/admin.sock" ]; then break; fi
        sleep 0.1
    done
    [ -S "$tmp/mtls/admin.sock" ] || fail "workspace Caddy admin socket did not appear"

    cat >"$tmp/mtls/edge.Caddyfile" <<CADDY
{
	admin off
	auto_https off
}

http://:$edge_mtls_port {
	reverse_proxy 127.0.0.1:$proxy_mtls_port {
		header_up Host dagu-proxy.local
		header_up X-Forwarded-Host {http.request.host}
		transport http {
			tls
			tls_insecure_skip_verify
			tls_server_name dagu-proxy.local
			tls_client_auth $tmp/mtls/edge.crt $tmp/mtls/edge.key
		}
	}
}
CADDY
    caddy run --config "$tmp/mtls/edge.Caddyfile" --adapter caddyfile >"$tmp/mtls/edge-caddy.log" 2>&1 &
    edge_caddy_pid=$!
    extra_pids+=("$edge_caddy_pid")
    sleep 0.8

    # 1. Through host edge Caddy -> reaches Dagu 2.27 health endpoint (HTTP 200, healthy).
    edge_body=$(curl -fsS -H "Host: workflows.demo.alpha.internal" "http://127.0.0.1:$edge_mtls_port/api/v1/health")
    [ "$(jq -r '.status' <<<"$edge_body")" = "healthy" ] || fail "edge mTLS proxy did not reach Dagu health: $edge_body"

    # 2. Multi-SAN edge cert directly to workspace Caddy -> HTTP 200.
    multi_code=$(curl -sk -o /dev/null -w '%{http_code}' \
        --resolve "dagu-proxy.local:$proxy_mtls_port:127.0.0.1" \
        --cert "$tmp/mtls/edge_multi.crt" --key "$tmp/mtls/edge_multi.key" \
        "https://dagu-proxy.local:$proxy_mtls_port/api/v1/health")
    [ "$multi_code" = "200" ] || fail "multi-SAN edge cert expected 200, got $multi_code"

    # 3. Missing client cert -> TLS handshake failure.
    set +e
    curl -sk --resolve "dagu-proxy.local:$proxy_mtls_port:127.0.0.1" \
        "https://dagu-proxy.local:$proxy_mtls_port/api/v1/health" >/dev/null 2>&1
    nocert_rc=$?
    set -e
    [ "$nocert_rc" -ne 0 ] || fail "unauthenticated TLS request without client cert was accepted!"

    # 4. Wrong SAN and prefix/suffix/space spoofed SANs signed by the same CA -> HTTP 403.
    for bad in other suffix_spoof prefix_spoof space_spoof; do
        bad_code=$(curl -sk -o /dev/null -w '%{http_code}' \
            --resolve "dagu-proxy.local:$proxy_mtls_port:127.0.0.1" \
            --cert "$tmp/mtls/$bad.crt" --key "$tmp/mtls/$bad.key" \
            "https://dagu-proxy.local:$proxy_mtls_port/api/v1/health")
        [ "$bad_code" = "403" ] || fail "client cert $bad expected 403, got $bad_code"
    done

    # 5. Mismatched cert/key pair is detected, regenerated, and activated via forced Caddy reload (serial changes over TLS).
    serial_before=$(/usr/bin/openssl s_client -connect "127.0.0.1:$proxy_mtls_port" -servername dagu-proxy.local \
        -cert "$tmp/mtls/edge.crt" -key "$tmp/mtls/edge.key" </dev/null 2>/dev/null \
        | /usr/bin/openssl x509 -noout -serial)
    [ -n "$serial_before" ] || fail "failed to read served TLS certificate serial before rotation"
    # Replace private key with an unrelated valid ECDSA key so cert and key no longer match.
    cp "$tmp/mtls/other.key" "$tmp/mtls/etc/caddy/dagu-proxy.key"
    ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$tmp/mtls/play/play.yml" >/dev/null
    serial_after=$(/usr/bin/openssl s_client -connect "127.0.0.1:$proxy_mtls_port" -servername dagu-proxy.local \
        -cert "$tmp/mtls/edge.crt" -key "$tmp/mtls/edge.key" </dev/null 2>/dev/null \
        | /usr/bin/openssl x509 -noout -serial)
    [ -n "$serial_after" ] || fail "failed to read served TLS certificate serial after rotation"
    [ "$serial_before" != "$serial_after" ] || fail "forced Caddy reload did not activate rotated cert ($serial_before == $serial_after)"

    # 6. Disabling dagu_proxy_enabled removes dagu-proxy.caddy AND reloads live Caddy so the listener stops serving.
    ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$tmp/mtls/play/play.yml" -e "dagu_proxy_enabled=false" >/dev/null
    [ ! -e "$tmp/mtls/etc/caddy/system.d/dagu-proxy.caddy" ] || fail "disabling dagu_proxy_enabled did not remove dagu-proxy.caddy"
    set +e
    curl -sk --resolve "dagu-proxy.local:$proxy_mtls_port:127.0.0.1" \
        --cert "$tmp/mtls/edge.crt" --key "$tmp/mtls/edge.key" \
        "https://dagu-proxy.local:$proxy_mtls_port/api/v1/health" >/dev/null 2>&1
    disabled_rc=$?
    set -e
    [ "$disabled_rc" -ne 0 ] || fail "disabled mTLS proxy listener kept serving requests after reload!"

    pass "in-container Caddy mTLS proxy enforces typed SANs, repairs/reloads rotated certs, and shuts down live listener when disabled"
fi

echo "PASSED: $checks checks"
