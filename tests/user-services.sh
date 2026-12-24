#!/usr/bin/env bash
# Checks tasks/user-services.yml deployment, idempotency, no-restart-on-change behavior, root
# privilege-drop hygiene, and live s6-svscan supervision from the shipped run script against
# temporary directories. Never modifies /etc or /run.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
svscan_pid=""
cleanup() {
    if [ -n "$svscan_pid" ]; then
        kill "$svscan_pid" 2>/dev/null || true
        wait "$svscan_pid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

ansible_py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Verify container.yml imports tasks/user-services.yml and passes syntax-check.
grep -q 'import_tasks: tasks/user-services.yml' "$root/container.yml" \
    || fail "container.yml does not import tasks/user-services.yml"
ansible-playbook --syntax-check "$root/container.yml" >/dev/null \
    || fail "container.yml failed ansible-playbook --syntax-check"

# 2. Verify tasks/user-services.yml in a relocated playbook with a stub s6-legacy-service.
mkdir -p "$tmp/play/tasks" "$tmp/play/templates/etc/services.d/user-services" \
    "$tmp/play/templates/usr/local/bin" "$tmp/etc/services.d" "$tmp/usr/local/bin"
cp "$root/templates/etc/services.d/user-services/run" \
    "$tmp/play/templates/etc/services.d/user-services/run"

# Stub s6-legacy-service that records calls and reports added/restarted like the real helper.
cat > "$tmp/play/templates/usr/local/bin/s6-legacy-service" <<'SH'
#!/bin/sh
set -eu
log="${S6_LEGACY_LOG:?}"
state="${S6_LEGACY_STATE:?}"
printf '%s|%s\n' "${1:-}" "${2:-}" >> "$log"
if [ ! -f "$state" ]; then
    : > "$state"
    echo added
elif [ "${2:-}" = restart ]; then
    echo restarted
fi
SH
chmod 0755 "$tmp/play/templates/usr/local/bin/s6-legacy-service"

"$ansible_py" -I - "$root/tasks/user-services.yml" "$tmp" <<'PY'
import sys, yaml

src, tmp = sys.argv[1:]
tasks = yaml.safe_load(open(src))
def rewrite(obj):
    if isinstance(obj, dict):
        return {k: (v if k == "src" else rewrite(v)) for k, v in obj.items() if k not in ("become", "owner", "group")}
    if isinstance(obj, list):
        return [rewrite(v) for v in obj]
    if isinstance(obj, str):
        if obj.startswith("/etc/services.d"):
            return tmp + obj
        if obj.startswith("/usr/local/bin/s6-legacy-service"):
            return tmp + obj
    return obj

tasks = rewrite(tasks)
out = [{
    "name": "user-services test",
    "hosts": "localhost",
    "connection": "local",
    "gather_facts": False,
    "tasks": tasks,
}]
with open(tmp + "/play/site.yml", "w") as f:
    yaml.safe_dump(out, f, sort_keys=False)
PY

export S6_LEGACY_LOG="$tmp/s6-legacy.log"
export S6_LEGACY_STATE="$tmp/s6-legacy.state"
: > "$S6_LEGACY_LOG"

# First run: installs run script and calls s6-legacy-service user-services (no restart arg).
ansible-playbook "$tmp/play/site.yml" >/dev/null
[ -x "$tmp/etc/services.d/user-services/run" ] || fail "run script not installed or not executable"
grep -qx 'user-services|' "$S6_LEGACY_LOG" || fail "unexpected first call: $(cat "$S6_LEGACY_LOG")"

# Second run (unchanged): must not pass restart.
: > "$S6_LEGACY_LOG"
ansible-playbook "$tmp/play/site.yml" >/dev/null
grep -qx 'user-services|' "$S6_LEGACY_LOG" || fail "unchanged run should not restart: $(cat "$S6_LEGACY_LOG")"

# Third run (changed run script): must STILL not pass restart, so running user services stay up
# and the updated run script applies at the next container start.
printf '\n# test change\n' >> "$tmp/play/templates/etc/services.d/user-services/run"
: > "$S6_LEGACY_LOG"
ansible-playbook "$tmp/play/site.yml" >/dev/null
grep -qx 'user-services|' "$S6_LEGACY_LOG" || fail "changed run must not restart live supervisor: $(cat "$S6_LEGACY_LOG")"
echo "ok: tasks/user-services.yml installs, stays idempotent, and never restarts a live supervisor"

# 3. Verify the exact root-executed lines of templates/etc/services.d/user-services/run.
run_script="$root/templates/etc/services.d/user-services/run"
bash -n "$run_script" || fail "run script failed bash -n"
head -1 "$run_script" | grep -qx '#!/bin/bash -p' \
    || fail "run script must start with #!/bin/bash -p"

actual_root_lines=$(awk '
    NR == 1 { next }
    /^[[:space:]]*(#|$)/ { next }
    { print }
    /^exec / { exit }
' "$run_script")
expected_root_lines=$(cat <<'EOF'
set -euo pipefail
service_path=$PATH
export PATH=/command:/usr/sbin:/usr/bin:/sbin:/bin
[ "${S6_KEEP_ENV:-}" != 1 ] || PATH=$service_path
exec /command/s6-setuidgid vscode /command/with-contenv /bin/sh -c '
EOF
)
[ "$actual_root_lines" = "$expected_root_lines" ] \
    || fail "root privilege-drop preamble does not match expected sequence:\n$actual_root_lines"
echo "ok: run script sets fixed root PATH and drops privileges before loading container env"

# 4. Run the shipped run script (with only the root user switch and scan dir substituted) under s6.
if [ -x /command/s6-svscan ]; then
    scandir="$tmp/user-services"
    test_run="$tmp/run-as-user"
    sed -e 's#/command/s6-setuidgid vscode ##' \
        -e "s#/home/vscode/.local/state/user-services#$scandir#" \
        "$run_script" > "$test_run"
    chmod 0755 "$test_run"
    ! cmp -s "$run_script" "$test_run" || fail "sed substitution did not alter test copy of run script"

    "$test_run" >/dev/null 2>&1 &
    svscan_pid=$!
    for _ in $(seq 30); do
        [ -p "$scandir/.s6-svscan/control" ] && break
        sleep 0.1
    done
    [ -p "$scandir/.s6-svscan/control" ] || fail "shipped run script did not initialize s6-svscan control fifo"

    mkdir -p "$tmp/staging/probe"
    cat > "$tmp/staging/probe/run" <<SH
#!/bin/sh
printf '%s\n' "\$PATH" > "$tmp/probe.path"
exec sleep 60
SH
    chmod 0755 "$tmp/staging/probe/run"
    mv "$tmp/staging/probe" "$scandir/probe"
    /command/s6-svscanctl -a "$scandir"

    for _ in $(seq 30); do
        [ -s "$tmp/probe.path" ] && break
        sleep 0.1
    done
    [ -s "$tmp/probe.path" ] || fail "supervised probe service did not start"
    grep -q '/home/vscode/.local/bin' "$tmp/probe.path" || fail "probe PATH missing ~/.local/bin"
    grep -q '/home/vscode/.npm-global/bin' "$tmp/probe.path" || fail "probe PATH missing ~/.npm-global/bin"

    /command/s6-svc -d "$scandir/probe"
    mv "$scandir/probe" "$scandir/.removing-probe"
    /command/s6-svscanctl -an "$scandir"
    echo "ok: shipped run script supervises a user service with expected PATH"
else
    echo "skipped: /command/s6-svscan not installed; live supervision check did not run"
fi

echo PASS
