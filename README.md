# workspace-ansible
Ansible playbooks for workspaces

The playbook provides the root-owned Xolotl MCP configuration: Codex's connection in `/etc/codex/config.toml` and `/usr/local/bin/xolotl-mcp-headers`. The helper reads the workspace's key from `kv/xolotl/keys/<xolotl_key>` through Wyrwood with `bao` and returns a JSON Authorization header. No key is saved in client configuration. The key's Xolotl policy must grant the `mcp` scope and allow the upstream servers in `mcp_servers`.

Codex uses `http_headers_helper` and sets the Wyrwood socket address explicitly because Codex does not pass `BAO_ADDR` or `VAULT_ADDR` to the helper. Claude Code's user-owned connection in `~/.claude.json` is managed by workspace-dotfiles, which reads `xolotl_url` from `/etc/workspace/config.yml` and uses the same helper as `headersHelper`. Claude's `managedMcpServers` setting rejects header helpers, and `managed-mcp.json` would disable plugin servers such as mnemonic. Root configuration belongs here; user configuration belongs in workspace-dotfiles. Run `ansible-sync` to apply the configuration to an existing workspace, then start a new client session.

The playbook owns `$CARGO_HOME/config.toml` and caps Cargo at four parallel compile jobs, since agents build at once. The workspace template mounts only the registry and Git caches under `CARGO_HOME` (`/usr/local/cargo`). The playbook reapplies the cap in each Rust workspace on rebuild. `~/.cargo/config.toml` would apply only to builds under the home folder. Builds under `/workspace` use the Cargo home setting. Override it for one build with `-j N` or `CARGO_BUILD_JOBS=N`. Workspaces without Rust have no Cargo home, and the playbook skips the cap there.

Grok reads `/etc/grok/managed_config.toml`: the grok-4.7 model route through Xolotl (the model key comes from `/usr/local/bin/xolotl-api-key`, which reads it through Wyrwood on demand), the git-operator SessionStart hook and the mnemonic MCP server. Its Xolotl MCP connection uses `headers_helper` (Grok Build 1.0.88 and later), with the same helper as Codex and Claude Code. Both helpers default `BAO_ADDR` to the Wyrwood socket, since clients may not pass it.

For clients whose remote MCP configuration supports only static HTTP URLs (such as Antigravity), the playbook also configures a loopback-only Caddy proxy at `http://127.0.0.1:18317/mcp` (`/etc/caddy/system.d/xolotl-mcp.caddy`) backed by `caddy-header-auth` (`/etc/caddy-header-auth/conf.d/xolotl-mcp.json`), which invokes `/usr/local/bin/xolotl-mcp-headers` per request and copies the `Authorization` header upstream to `{{ xolotl_url }}/mcp`.

For Antigravity's HTTPS forward-proxy capture through Xolotl, the playbook installs `/usr/local/bin/xolotl-forward-proxy` (configured by `/etc/xolotl-forward-proxy/config.json` and supervised as a legacy s6 service at `/etc/services.d/xolotl-forward-proxy`) and renders T3 Code's managed policy at `/etc/t3code/policy.json`. The bridge listens on `127.0.0.1:18318` without client credentials, invokes `/usr/local/bin/xolotl-api-key` on each `CONNECT` to read the workspace's key through Wyrwood, and forwards authenticated `CONNECT` requests over verified TLS to Xolotl's forward-proxy listener (defaulting to `<label>-proxy.<domain>:8318` derived from `xolotl_url`, or `xolotl_forward_proxy_upstream`). The managed policy pins `HTTPS_PROXY` and `NO_PROXY` on all Antigravity instances (`locked: true`), validates `/etc/t3code/policy.json` with `t3 policy check` when supported, and restarts `t3code-server` only when `/etc/t3code/policy.json` changes. Set `xolotl_forward_proxy_enabled: false` in workspace options or `fork/vars.yml` to disable the bridge and leave `/etc/t3code/policy.json` without Antigravity proxy limits.

See [Toha project and repo repair](docs/toha-repair.md) for the installed templates, T3 Code project registration and repair of existing folders.

Trowel wakes T3 Code threads for their Discord conversations. Its `<workspace>-deck` relay consumes the deck service's `DECK` stream (`deck.>`) and runs `/usr/local/bin/deck-wake-t3` with each activity event on stdin. The helper runs `deck resolve` against the workspace's own deck store, from the client configuration workspace-dotfiles manages, and sends each resolved session with a `T3CODE_THREAD_ID` a notice through `t3 thread send`, asking it to run `deck read`. The notice carries no Discord content. Discord's thread starter reference (message type 21), which opens a thread started from a text channel message, is skipped, so a post does not wake the thread that made it. Activity in a thread no local session touched resolves to no session and wakes nothing, so every workspace can consume every event. A failed resolve or send fails the delivery, and Trowel retries it. Run `DECK_WAKE_T3_DRY_RUN=1 deck-wake-t3 < activity.json` to see the sends without making them.

The GitHub Apps that agents and automation act as come from one map keyed by organisation, `github_apps` in `vars/github_apps.yml`; the playbook renders the entry for `org` to `/etc/gh-vault-agent-app-token/config.yml` and the automation identity. See
[GitHub Apps](docs/github-apps.md).

See [Approval watcher](docs/approval-watcher.md) to configure or test the `t3c-approvals` service.

A workspace on forks adds its own vars, `/etc` templates and tasks under `fork/`, which upstream never commits to; see [docs/fork-overlay.md](docs/fork-overlay.md).

## Standard workflows

Ansible installs `/workflows/local/dags/_managed/workspace-standard.yml` and runs its sync script before Dagu starts. If the seed fails, Ansible prints a warning and Dagu retries on its five-minute schedule. The DAG sends a notification if its sync fails. Trowel's `<workspace>-workflows` relay also enqueues it on workflows pushes. The DAG skips refs other than `refs/heads/main` and syncs from the current head of `main`.

The copies and their source commit live under `/workflows/local/dags/_standard/`, which Ansible adds to Git's `info/exclude`. Run `/workflows/main/bin/workspace-standard status` to check whether the installed copies match GitHub.

Dagu 2.27 needs the full path to enqueue this DAG by hand.

```sh
dagu enqueue --config /etc/dagu/config.yml /workflows/local/dags/_managed/workspace-standard.yml
```

Run `tests/workspace-standard-sync.sh` to check that a failed fetch still restores the cached copies and reports failure.

## Dagu failure triage

The playbook configures Dagu with `auth.mode: none` by default (overrideable via `dagu_auth_mode`, restarting `/run/service/dagu` via `s6-svc -wr` when `/etc/dagu/config.yml` changes), renders `/etc/dagu/triage.json` (from `dagu_triage_*` variables, enabled by default; set `dagu_triage_enabled: false` to roll back), installs `/usr/local/bin/dagu-triage-hook` and `/usr/local/bin/dagu-triage-reconcile`, creates persistent incident state under `~/.local/share/dagu/triage-state`, and (when enabled) deploys a scheduled recovery DAG under `/workflows/local/dags/_managed/dagu-triage-recover.yml` (git-excluded via `info/exclude`), registers `/workflows/local` as a T3 Code project through `ensure-t3-project`, and reconciles Dagu's built-in notification command channel and routes across the global route set, non-inheriting workspace route sets, and per-DAG notification overrides while preserving existing destinations.

Note on authentication and network isolation: `workspace-template` binds Dagu to `127.0.0.1:8080` so other containers on the shared `homelab` Docker network cannot reach Dagu directly. This playbook checks `/usr/local/bin/dagu-service` and defaults Dagu to `auth.mode: none` (and enables failure triage by default) **only** when Dagu binds loopback (`127.0.0.1`, `localhost`, or `::1`). Pre-rebuild containers that still bind `0.0.0.0:8080` automatically keep `auth.mode: builtin` (and keep triage disabled unless `dagu_triage_auth_vault_path` or `dagu_triage_enabled` is explicitly configured), so merging this playbook before rebuilding workspaces never removes authentication from a `0.0.0.0:8080` listener. Meanwhile, this playbook deploys an in-container Caddy mTLS proxy at `/etc/caddy/system.d/dagu-proxy.caddy` (port `18080`, using a local self-signed server certificate at `/etc/caddy/dagu-proxy.{crt,key}`) that requires a client certificate signed by `/usr/local/share/ca-certificates/homelab-root.crt` whose DNS SAN matches `edge.homelab.internal` (overrideable via `dagu_proxy_*` variables), forwarding verified requests from host Caddy (which enforces Pocket ID OIDC login) to `127.0.0.1:8080`. Safe rollout order: deploy host Caddy `roles/edge` (`thelangleys/homelab`), then merge/sync `workspace-ansible`, then rebuild workspaces with updated `workspace-template`. Forks that restore builtin authentication while keeping triage enabled must also set `dagu_triage_auth_vault_path` in `fork/vars.yml` (it defaults to empty under `auth.mode: none`, so leaving it unset causes `dagu-triage-reconcile` to fail with HTTP 401):

```yaml
# fork/vars.yml
dagu_auth_mode: builtin
dagu_triage_enabled: true
dagu_triage_auth_vault_path: kv/workspace/dagu/admin
```

The secret at `dagu_triage_auth_vault_path` (read on demand through Wyrwood) must provide `username` and `password` (or a `token`).

`dagu-triage-reconcile --audit` checks coverage across every effective scope (including both DAG-wide and subscription event filters) and `--notify-on-gap` sends an independent `notify-send` alert on drift. The scheduled `dagu-triage-recover` DAG runs `dagu-triage-reconcile --maintain --notify-on-gap` before draining pending incidents so fresh containers finish T3 project registration and route reconciliation automatically after Dagu and T3 Code start, and ongoing route drift is surfaced automatically. Disabling `dagu_triage_enabled` removes the recovery schedule and disables the managed command channel only when triage was provisioned here (via `triage-state/provisioned.json`), retaining incident state, inline target secrets, and unrelated notification configuration untouched. `tests/dagu-failure-triage.sh` verifies template rendering, fork overrides (including `auth.mode: builtin` with triage enabled and Wyrwood credentials), s6 restart confirmation and error propagation, bounded post-restart health waits, reconciliation, secret preservation against a live webhook receiver, silenced route preservation, coverage audits, first-boot maintenance, and both unauthenticated and authenticated (`auth.mode: builtin`) Dagu 2.27 instances.
