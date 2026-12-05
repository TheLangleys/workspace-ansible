#!/usr/bin/env bash
# Checks the GitHub App map (vars/github_apps.yml, docs/github-apps.md): the play selects the entry for
# `org`, a fork's entry from fork/vars.yml replaces upstream's map, and a missing entry or App stops it.
# Never runs the real playbook. The tasks are taken from container.yml: "Load variables from workspace
# options" to "Check this organisation's GitHub Apps", then the templates that use the map, rendered
# into a temporary directory instead of /etc.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/play" "$tmp/etc"
# Ansible's Python, which has PyYAML
py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')

"$py" -I - "$root" "$tmp" <<'PY'
import sys, yaml
root, tmp = sys.argv[1:]
play = yaml.safe_load(open(root + "/container.yml"))[0]
names = [t["name"] for t in play["tasks"]]
tasks = play["tasks"][: names.index("Check this organisation's GitHub Apps") + 1]
for t in tasks:
    if "ansible.builtin.import_tasks" in t:
        t["ansible.builtin.import_tasks"] = root + "/" + t["ansible.builtin.import_tasks"]
templates = {
    "etc/gh-vault-agent-app-token/config.yml.j2": "gh-config.yml",
    "etc/claude-code/managed-settings.json.j2": "managed-settings.json",
    "etc/codex/config.toml.j2": "codex-config.toml",
    "etc/dagu/base.yml.j2": "dagu-base.yml",
    "usr/local/bin/git-automation.j2": "git-automation",
}
for src, dest in templates.items():
    tasks.append({"name": "render " + dest, "ansible.builtin.template": {
        "src": root + "/templates/" + src, "dest": tmp + "/out/" + dest}})
tasks.append({"name": "record the automation env", "ansible.builtin.copy": {
    "content": "{{ automation_git_env | to_nice_json }}", "dest": tmp + "/out/automation-env.json"}})
tasks.append({"name": "record the organisations in the effective map", "ansible.builtin.copy": {
    "content": "{{ github_apps.keys() | list | to_json }}", "dest": tmp + "/out/github-apps-keys.json"}})
out = [{"name": "github-apps", "hosts": "localhost", "connection": "local", "gather_facts": False,
        "vars_files": [root + "/" + f for f in play["vars_files"]], "vars": play["vars"], "tasks": tasks}]
body = yaml.safe_dump(out, width=1000, sort_keys=False).replace("/etc/workspace/config.yml", tmp + "/etc/config.yml")
open(tmp + "/play/play.yml", "w").write(body)
PY

fail() { echo "FAIL: $*" >&2; exit 1; }
# config ORG; then run [expect-failure]
config() {
  printf 'name: Test\nworkspace: ws\norg: %s\nupstream_org: ""\nxolotl_url: https://xolotl.test\nxolotl_key: test\n' \
    "$1" >"$tmp/etc/config.yml"
}
run() {
  rm -rf "$tmp/out"; mkdir -p "$tmp/out"
  if ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False ANSIBLE_NOCOLOR=1 \
    ansible-playbook "$tmp/play/play.yml" >"$tmp/log" 2>&1; then
    [ "${1:-}" != fails ] || { cat "$tmp/log"; fail "playbook passed, expected it to stop"; }
  else
    [ "${1:-}" = fails ] || { cat "$tmp/log"; fail "playbook failed"; }
  fi
}
# The GH_LOGIN Claude Code's managed settings give every process it starts, stdio MCP servers included
claude_login() { "$py" -c 'import json, sys; print(json.load(open(sys.argv[1]))["env"]["GH_LOGIN"])' "$tmp/out/managed-settings.json"; }
yq() { "$py" -c 'import json, sys, yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))[sys.argv[2]], sort_keys=True))' "$@"; }

# 1. Upstream, org wyrd-company: Wyrd's entry, the identities workspaces have used so far
config wyrd-company
run
grep -q 'wyrd-claude\[bot\]' "$tmp/out/gh-config.yml" || fail "wyrd: claude App missing"
[ "$(yq "$tmp/out/gh-config.yml" harnesses)" = '{"antigravity": "wyrd-gemini[bot]", "claude": "wyrd-claude[bot]", "codex": "wyrd-codex[bot]", "grok": "wyrd-grok[bot]", "pi": "wyrd-pi[bot]"}' ] \
  || fail "wyrd: harnesses differ: $(yq "$tmp/out/gh-config.yml" harnesses)"
[ "$(yq "$tmp/out/gh-config.yml" apps | python3 -c 'import json,sys; print(sorted((k, v["app_id"], v["transit_key"]) for k, v in json.load(sys.stdin).items()))')" \
  = "[('wyrd-automation[bot]', 5551515, 'gh-app-wyrd-automation'), ('wyrd-claude[bot]', 5573846, 'gh-app-wyrd-claude'), ('wyrd-codex[bot]', 5573885, 'gh-app-wyrd-codex'), ('wyrd-gemini[bot]', 5849531, 'gh-app-wyrd-gemini'), ('wyrd-grok[bot]', 5573930, 'gh-app-wyrd-grok'), ('wyrd-pi[bot]', 5573912, 'gh-app-wyrd-pi')]" ] \
  || fail "wyrd: apps differ"
grep -q '"GIT_AUTHOR_EMAIL": "350608332+wyrd-automation\[bot\]@users.noreply.github.com"' "$tmp/out/automation-env.json" \
  || fail "wyrd: automation email differs"
grep -q '"GH_LOGIN": "wyrd-automation\[bot\]"' "$tmp/out/automation-env.json" || fail "wyrd: automation login differs"
[ "$(claude_login)" = 'wyrd-claude[bot]' ] || fail "wyrd: managed settings GH_LOGIN is '$(claude_login)'"
! grep -q 'No GitHub App for the' "$tmp/log" || fail "wyrd: unexpected missing-harness warning"
"$py" -I - "$tmp/out" <<'PY'
import json, sys, tomllib, yaml
from pathlib import Path

out = Path(sys.argv[1])
base = yaml.safe_load((out / "dagu-base.yml").read_text())
env = {key: value for entry in base["env"] for key, value in entry.items()}
assert env["OPERATOR"] == "automation" and "GIT_OPERATOR" not in env, env.keys()
automation = json.loads((out / "automation-env.json").read_text())
assert {"OPERATOR", "GIT_OPERATOR"}.isdisjoint(automation), automation.keys()
codex = tomllib.loads((out / "codex-config.toml").read_text())
forwarded = codex["mcp_servers"]["mnemonic"]["env_vars"]
assert {"OPERATOR", "T3CODE_THREAD_ID", "XDG_STATE_HOME"} <= set(forwarded), forwarded
assert "GIT_OPERATOR" not in forwarded, forwarded
PY

# 2. A fork: its own organisation's entry in fork/vars.yml, without a grok App
mkdir -p "$tmp/play/fork"
cat >"$tmp/play/fork/vars.yml" <<'EOF'
github_apps:
  forkorg:
    harnesses:
      antigravity: forkorg-gemini[bot]
      claude: forkorg-claude[bot]
      codex: forkorg-codex[bot]
      pi: forkorg-codex[bot]
    automation:
      login: forkorg-automation[bot]
      user_id: 12345
    apps:
      forkorg-automation[bot]: {app_id: 11, transit_key: gh-app-forkorg-automation}
      forkorg-claude[bot]: {app_id: 12, transit_key: gh-app-forkorg-claude}
      forkorg-codex[bot]: {app_id: 13, transit_key: gh-app-forkorg-codex}
      forkorg-gemini[bot]: {app_id: 14, transit_key: gh-app-forkorg-gemini}
EOF
config forkorg
run
# fork/vars.yml replaces the whole map: Wyrd's entry is gone, not merged with the fork's
[ "$(cat "$tmp/out/github-apps-keys.json")" = '["forkorg"]' ] || fail "fork: map holds $(cat "$tmp/out/github-apps-keys.json")"
[ "$(claude_login)" = 'forkorg-claude[bot]' ] || fail "fork: managed settings GH_LOGIN is '$(claude_login)'"
# Wyrd's identities: its App logins, App keys and automation user id. (The wyrd-company plugin marketplace in
# managed-settings.json is not an identity.)
! grep -rnE 'wyrd-[a-z]+\[bot\]|gh-app-wyrd|350608332' "$tmp/out" || fail "fork: a Wyrd identity is in the rendered output"
grep -q 'claude: forkorg-claude\[bot\]' "$tmp/out/gh-config.yml" || fail "fork: claude App missing"
grep -q '"GIT_COMMITTER_EMAIL": "12345+forkorg-automation\[bot\]@users.noreply.github.com"' "$tmp/out/automation-env.json" \
  || fail "fork: automation email"
! grep -q '^  grok:' "$tmp/out/gh-config.yml" || fail "fork: grok mapped without an App"
grep -q "No GitHub App for the 'grok' harness in organisation 'forkorg'" "$tmp/log" || fail "fork: no warning for grok"

# 3. A fork's organisation with no entry: stops, naming the organisation, and never uses Wyrd's
rm -rf "$tmp/play/fork"
config forkorg
run fails
grep -q "has no entry for organisation 'forkorg'" "$tmp/log" || { cat "$tmp/log"; fail "missing entry: no clear error"; }
[ ! -e "$tmp/out/gh-config.yml" ] || fail "missing entry: rendered anyway"

# 4. A harness whose App is not under apps: stops, naming both
mkdir -p "$tmp/play/fork"
cat >"$tmp/play/fork/vars.yml" <<'EOF'
github_apps:
  forkorg:
    harnesses:
      claude: forkorg-claude[bot]
    automation:
      login: forkorg-automation[bot]
      user_id: 1
    apps:
      forkorg-automation[bot]:
        app_id: 1
        transit_key: k
EOF
run fails
grep -q "harnesses.claude is 'forkorg-claude\[bot\]', which has no entry" "$tmp/log" || { cat "$tmp/log"; fail "unknown App: no clear error"; }

# 5. A fork without a Claude App: managed settings name a login no App has, so Claude's gh calls stop with an
# error naming the harness and organisation, instead of going unauthenticated or using an inherited login
cat >"$tmp/play/fork/vars.yml" <<'EOF'
github_apps:
  forkorg:
    harnesses:
      codex: forkorg-codex[bot]
    automation:
      login: forkorg-automation[bot]
      user_id: 1
    apps:
      forkorg-automation[bot]:
        app_id: 1
        transit_key: k
      forkorg-codex[bot]:
        app_id: 2
        transit_key: k2
EOF
run
[ "$(claude_login)" = 'no GitHub App for harness claude in organisation forkorg' ] \
  || fail "no Claude App: managed settings GH_LOGIN is '$(claude_login)'"
grep -q "No GitHub App for the 'claude' harness in organisation 'forkorg'" "$tmp/log" || fail "no Claude App: no warning"

echo ok
