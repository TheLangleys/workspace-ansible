#!/usr/bin/env bash
# Runs the provisioning seed and warning tasks with isolated commands and paths.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

cat >"$tmp/seed" <<'SCRIPT'
#!/bin/sh
echo 'fixture: standard DAG clashes with a workspace DAG' >&2
exit 1
SCRIPT
chmod +x "$tmp/seed"

# Keep the production failure handling and replace only the command and marker paths.
yq -o=json '.' "$root/tasks/workspace_standard.yml" |
  python3 -c '
import json
from pathlib import Path
import sys

tasks = json.load(sys.stdin)
seed = next(task for task in tasks if task["name"] == "Seed standard DAGs before Dagu starts")
warning = next(task for task in tasks if task["name"] == "Warn if the standard DAG seed failed")
tmp = Path(sys.argv[1])
seed["ansible.builtin.command"]["argv"] = [str(tmp / "seed")]
seed["ansible.builtin.command"]["creates"] = str(tmp / "unseeded")
play = {
    "hosts": "localhost",
    "connection": "local",
    "gather_facts": False,
    "vars": {"workspace_active_services": {"stdout_lines": []}, "automation_git_env": {}, "container_path": "/usr/bin:/bin"},
    "tasks": [seed, warning, {"ansible.builtin.debug": {"msg": "startup continued"}}],
}
(tmp / "play.json").write_text(json.dumps([play]))
' "$tmp"

ansible-playbook -i localhost, "$tmp/play.json" >"$tmp/log"
grep -F 'WARNING: workspace-standard seed failed (exit 1).' "$tmp/log"
grep -Fq 'fixture: standard DAG clashes with a workspace DAG' "$tmp/log"
grep -Fq 'startup continued' "$tmp/log"
echo 'ok - failed seed warned and the next startup task ran'
