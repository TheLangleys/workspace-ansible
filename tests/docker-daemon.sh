#!/usr/bin/env bash
# Checks Docker-in-Docker /etc/docker/daemon.json deployment, detection, fork overrides,
# pre-install JSON validation, and live SIGHUP reload behavior using the production tasks
# from container.yml and tasks/docker.yml against a temporary directory. Never modifies /etc.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

ansible_py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')
fail() { echo "FAIL: $*" >&2; exit 1; }

# Fake s6 helpers that record s6-svc invocations to S6_LOG.
mkdir -p "$tmp/fake-s6"
cat > "$tmp/fake-s6/s6-svok" <<'SH'
#!/usr/bin/env bash
[ -f "$1/supervised" ]
SH
cat > "$tmp/fake-s6/s6-svstat" <<'SH'
#!/usr/bin/env bash
# Called as: s6-svstat -o up <svc>
cat "$3/up"
SH
cat > "$tmp/fake-s6/s6-svc" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${S6_LOG:?}"
SH
chmod 0755 "$tmp/fake-s6/s6-svok" "$tmp/fake-s6/s6-svstat" "$tmp/fake-s6/s6-svc"

# Build a per-case playbook copied directly from container.yml (workspace options,
# workspace_docker_mode capture, fork overlay discovery/vars, generic /etc renderer) plus
# tasks/docker.yml, with /etc relocated to the case directory and owner/group/become stripped.
build_case_playbook() {
    local case_dir=$1
    mkdir -p "$case_dir/play/tasks" "$case_dir/play/templates/etc" "$case_dir/etc"
    cp "$root/templates/docker-daemon.json.j2" "$case_dir/play/templates/docker-daemon.json.j2"
    if [ -d "$case_dir/fork" ]; then
        rm -rf "$case_dir/play/fork"
        cp -a "$case_dir/fork" "$case_dir/play/fork"
    fi

    "$ansible_py" -I - "$root/container.yml" "$root/tasks/docker.yml" "$case_dir" <<'PY'
import sys, yaml

container_src, docker_src, case_dir = sys.argv[1:]
play = yaml.safe_load(open(container_src))[0]
tasks = play["tasks"]
root_block = next(t for t in tasks if t["name"] == "Apply system-wide configurations as root")
inner = root_block["block"]
inames = [t["name"] for t in inner]

prefix = [
    t for t in tasks
    if t["name"] in (
        "Load variables from workspace options",
        "Record workspace Docker mode before fork overrides",
        "Look for the fork overlay",
        "Load the fork's variables",
    )
]
etc_loop = [
    t for t in inner[: inames.index("Render and deploy templates to /etc") + 1]
    if t["name"] in (
        "Find all template files locally",
        "Find the fork's template files locally",
        "Choose the template for each file under /etc",
        "Ensure target subdirectories exist under /etc",
        "Render and deploy templates to /etc",
    )
]
docker_tasks = yaml.safe_load(open(docker_src))

def strip_privs(task_list):
    for t in task_list:
        t.pop("become", None)
        for mod in t.values():
            if isinstance(mod, dict):
                mod.pop("owner", None)
                mod.pop("group", None)

strip_privs(prefix)
strip_privs(etc_loop)
strip_privs(docker_tasks)

with open(case_dir + "/play/tasks/docker.yml", "w") as f:
    yaml.safe_dump(docker_tasks, f, sort_keys=False)

out = [{
    "name": "docker-daemon test",
    "hosts": "localhost",
    "connection": "local",
    "gather_facts": False,
    "tasks": prefix + [{
        "name": "root",
        "vars": root_block["vars"],
        "block": etc_loop + [{"name": "Configure Docker-in-Docker daemon settings", "ansible.builtin.import_tasks": "tasks/docker.yml"}],
    }],
}]
body = yaml.safe_dump(out, sort_keys=False)
body = body.replace("/etc/workspace/config.yml", case_dir + "/config.yml")
body = body.replace("/etc/{{", case_dir + "/etc/{{").replace('"/etc/{{', '"' + case_dir + '/etc/{{')
with open(case_dir + "/play/play.yml", "w") as f:
    f.write(body)
PY
}

run_case() {
    local case_dir=$1
    shift
    build_case_playbook "$case_dir"
    S6_LOG="$case_dir/s6.log" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$case_dir/play/play.yml" \
        -e "docker_daemon_config_path=$case_dir/etc/docker/daemon.json" \
        -e "docker_in_docker_s6_rc_dir=$case_dir/s6-rc.d/docker-in-docker" \
        -e "docker_in_docker_service_dir=$case_dir/run-svc/docker-in-docker" \
        -e "s6_command_dir=$tmp/fake-s6" \
        "$@" > "$case_dir/ansible.log" 2>&1 || { cat "$case_dir/ansible.log"; fail "playbook failed for $case_dir"; }
}

run_case_expect_fail() {
    local case_dir=$1
    shift
    build_case_playbook "$case_dir"
    if S6_LOG="$case_dir/s6.log" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$case_dir/play/play.yml" \
        -e "docker_daemon_config_path=$case_dir/etc/docker/daemon.json" \
        -e "docker_in_docker_s6_rc_dir=$case_dir/s6-rc.d/docker-in-docker" \
        -e "docker_in_docker_service_dir=$case_dir/run-svc/docker-in-docker" \
        -e "s6_command_dir=$tmp/fake-s6" \
        "$@" > "$case_dir/ansible.log" 2>&1; then
        cat "$case_dir/ansible.log"
        fail "expected playbook failure for $case_dir"
    fi
}

assert_json() {
    local path=$1 expr=$2
    python3 - "$path" "$expr" <<'PY' || fail "JSON check failed for $path: $expr"
import json, sys
data = json.load(open(sys.argv[1]))
assert eval(sys.argv[2], {"__builtins__": {}}, {"data": data}), f"got {data!r}"
PY
}

# 1. docker: docker-in-docker creates daemon.json with defaults; live running service gets SIGHUP once; second run is idempotent.
c1="$tmp/c1"
mkdir -p "$c1/run-svc/docker-in-docker"
touch "$c1/run-svc/docker-in-docker/supervised"
echo "true" > "$c1/run-svc/docker-in-docker/up"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c1/config.yml"
run_case "$c1"
[ -f "$c1/etc/docker/daemon.json" ] || fail "c1: daemon.json not created"
assert_json "$c1/etc/docker/daemon.json" \
    "data == {'log-driver': 'json-file', 'log-opts': {'max-size': '10m', 'max-file': '3'}, 'builder': {'gc': {'enabled': True, 'defaultKeepStorage': '10GB'}}}"
[ "$(wc -l < "$c1/s6.log")" -eq 1 ] || fail "c1: expected 1 SIGHUP on initial change"
grep -qx -- "-h $c1/run-svc/docker-in-docker" "$c1/s6.log" || fail "c1: unexpected s6-svc args: $(cat "$c1/s6.log")"

# Idempotent second run: no additional SIGHUP.
run_case "$c1"
[ "$(wc -l < "$c1/s6.log")" -eq 1 ] || fail "c1: unexpected SIGHUP on idempotent rerun"

# 2. Boot-time (docker-in-docker supervised but not yet up): creates daemon.json and sends no SIGHUP.
c2="$tmp/c2"
mkdir -p "$c2/run-svc/docker-in-docker"
touch "$c2/run-svc/docker-in-docker/supervised"
echo "false" > "$c2/run-svc/docker-in-docker/up"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c2/config.yml"
run_case "$c2"
[ -f "$c2/etc/docker/daemon.json" ] || fail "c2: daemon.json not created at boot"
[ ! -e "$c2/s6.log" ] || fail "c2: sent SIGHUP while service was down"

# 3. docker: none and docker: docker-outside-of-docker leave /etc/docker untouched, even with s6 dir AND a fork template present.
for mode in none docker-outside-of-docker; do
    cm="$tmp/c-$mode"
    mkdir -p "$cm/s6-rc.d/docker-in-docker" "$cm/fork/templates/etc/docker"
    printf 'workspace: ws\ndocker: %s\n' "$mode" > "$cm/config.yml"
    printf '{"log-driver": "local"}\n' > "$cm/fork/templates/etc/docker/daemon.json.j2"
    run_case "$cm"
    [ ! -e "$cm/etc/docker/daemon.json" ] || fail "$mode: daemon.json should not be created (even with fork template)"
    [ ! -d "$cm/etc/docker" ] || fail "$mode: /etc/docker directory should not be created"
done

# 4. Pre-rebuild fallback: docker omitted from config.yml -> uses s6-rc.d/docker-in-docker presence.
c4_yes="$tmp/c4-yes"
mkdir -p "$c4_yes/s6-rc.d/docker-in-docker"
printf 'workspace: ws\n' > "$c4_yes/config.yml"
run_case "$c4_yes"
[ -f "$c4_yes/etc/docker/daemon.json" ] || fail "c4-yes: pre-rebuild DinD fallback did not create daemon.json"

c4_no="$tmp/c4-no"
mkdir -p "$c4_no"
printf 'workspace: ws\n' > "$c4_no/config.yml"
run_case "$c4_no"
[ ! -e "$c4_no/etc/docker/daemon.json" ] || fail "c4-no: non-DinD workspace without docker key created daemon.json"

# 5. Fork vars override individual defaults (including integer max-file coerced to string) and merge extra config.
c5="$tmp/c5"
mkdir -p "$c5/fork"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c5/config.yml"
cat > "$c5/fork/vars.yml" <<'YAML'
docker_daemon_log_driver: local
docker_daemon_log_max_size: 25m
docker_daemon_log_max_file: 5
docker_daemon_buildkit_gc_default_keep_storage: 20GB
docker_daemon_config:
  live-restore: true
YAML
run_case "$c5"
assert_json "$c5/etc/docker/daemon.json" \
    "data == {'log-driver': 'local', 'log-opts': {'max-size': '25m', 'max-file': '5'}, 'builder': {'gc': {'enabled': True, 'defaultKeepStorage': '20GB'}}, 'live-restore': True}"

# 6. fork/vars.yml cannot override workspace docker: none to trigger daemon.json writes.
c6_override="$tmp/c6-override"
mkdir -p "$c6_override/fork"
printf 'workspace: ws\ndocker: none\n' > "$c6_override/config.yml"
printf 'docker: docker-in-docker\n' > "$c6_override/fork/vars.yml"
run_case "$c6_override"
[ ! -e "$c6_override/etc/docker/daemon.json" ] || fail "c6-override: fork/vars.yml docker override must not enable daemon.json on docker: none"

# 7. docker_daemon_managed: false opts out cleanly (even if a fork template exists).
c7="$tmp/c7"
mkdir -p "$c7/fork/templates/etc/docker"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c7/config.yml"
printf 'docker_daemon_managed: false\n' > "$c7/fork/vars.yml"
printf '{"log-driver": "local"}\n' > "$c7/fork/templates/etc/docker/daemon.json.j2"
run_case "$c7"
[ ! -e "$c7/etc/docker/daemon.json" ] || fail "c7: docker_daemon_managed: false still created daemon.json"

# 8. Valid fork template overlay at fork/templates/etc/docker/daemon.json.j2 is deployed, validated, and triggers SIGHUP.
c8="$tmp/c8"
mkdir -p "$c8/fork/templates/etc/docker" "$c8/run-svc/docker-in-docker"
touch "$c8/run-svc/docker-in-docker/supervised"
echo "true" > "$c8/run-svc/docker-in-docker/up"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c8/config.yml"
printf '{"log-driver": "none"}\n' > "$c8/fork/templates/etc/docker/daemon.json.j2"
run_case "$c8"
assert_json "$c8/etc/docker/daemon.json" "data == {'log-driver': 'none'}"
[ "$(wc -l < "$c8/s6.log")" -eq 1 ] || fail "c8: fork template change did not trigger SIGHUP"

# 9. Malformed fork template fails pre-install JSON validation and leaves an existing valid daemon.json intact.
printf '{invalid\n' > "$c8/fork/templates/etc/docker/daemon.json.j2"
run_case_expect_fail "$c8"
assert_json "$c8/etc/docker/daemon.json" "data == {'log-driver': 'none'}"
[ "$(wc -l < "$c8/s6.log")" -eq 1 ] || fail "c8: failed validation must not trigger SIGHUP"

echo ok
