# GitHub Apps

Each agent harness acts on GitHub as its own GitHub App, and automation (this playbook, Dagu and `git automation`) acts and commits as another. The `gh` shim from workspace-dotfiles mints an installation token for the right App with the `gh vault-agent-app-token` extension, which signs the App's JWT with an OpenBao Transit key.

Which Apps those are depends on the organisation the workspace runs in, so they are kept in one map, `github_apps` in [`vars/github_apps.yml`](../vars/github_apps.yml), keyed by organisation. The play uses only the entry for `org` in `/etc/workspace/config.yml`, as `github_app`:

```yaml
github_apps:
  wyrd-company:
    harnesses:  # harness name -> the App login its agents act as
      claude: wyrd-claude[bot]
    automation:  # the App automation acts and commits as
      login: wyrd-automation[bot]
      user_id: 350608332  # its GitHub user id, for the noreply commit email
    apps:  # App login -> the extension's settings for it
      wyrd-claude[bot]:
        app_id: 5573846
        transit_key: gh-app-wyrd-claude
```

`harnesses` uses the extension's harness names (`claude`, `codex`, `cursor`, `pi`, `copilot`, `antigravity`, `grok`), which it detects from each harness's environment marker. An entry under `apps` takes any setting the extension accepts for an App, such as `signer: azure-key-vault` or static `installations`.

## What it renders

| From the entry | Rendered to | Read by |
| --- | --- | --- |
| `harnesses`, `apps` | `/etc/gh-vault-agent-app-token/config.yml` | The extension, through `~/.config/gh-vault-agent-app-token/config.yml`, a link workspace-dotfiles makes. The dotfiles also render each harness's "Your `gh` identity is ..." instruction from it. |
| `harnesses.claude` | `GH_LOGIN` in `/etc/claude-code/managed-settings.json` | Every process Claude Code starts. |
| `automation` | `automation_git_env` in `container.yml` | This playbook's git and gh calls, Dagu (`/etc/dagu/base.yml`) and `/usr/local/bin/git-automation`: `GH_LOGIN` and the commit name and email. |

The extension picks the App from `GH_LOGIN` before the harness markers. Claude Code's managed settings set `GH_LOGIN` to the Claude App, so it reaches stdio MCP servers, which may not get the `CLAUDECODE` marker, and replaces a login the session inherited, such as automation's. With no Claude App in the entry, they set it to `no GitHub App for harness claude in organisation <org>`, which no App has: Claude's `gh` calls stop with the extension's `no app configured for '...'`, instead of using an inherited login or running unauthenticated. `tests/claude-mcp-env.sh` checks with the installed Claude Code that a stdio MCP server gets the deployed `GH_LOGIN`, over an inherited one too.

Dagu sets `OPERATOR=automation` in its base configuration. Mnemonic's Git library filters inherited `GIT_*` variables, so the Git shim uses `OPERATOR` to restore the automation App's commit identity when Mnemonic runs in a workflow. Workflow launchers clear both `OPERATOR` and the old `GIT_OPERATOR` before starting a T3 thread. T3 commits use the thread's registered human operator.

### Roll out the Dagu selector

1. Deploy the updated shared workflows first. The upstream watcher now passes its GitHub posting login as `POSTING_LOGIN`, and the thread launchers clear both Git selectors. The dependency merge workflow accepts both versions of the Dagu base configuration during rollout.
2. Deploy the compatible Git shim from workspace-dotfiles. Confirm the dotfiles update ran in each workspace before applying the Ansible change there. The shim still accepts the old configuration during this step.
3. Apply workspace-ansible to update the Dagu base and managed Codex Mnemonic configuration. The standalone Codex Mnemonic plugin also requires the updated shim when using an explicit operator.

## Checks

`tasks/github_apps.yml` runs right after the fork's variables are loaded, before anything uses the entry:

- No entry for `org`: the play stops, naming the organisation. It never uses another organisation's entry.
- An `automation` without a `login` under `apps` or a numeric `user_id`, or a harness whose login is not under `apps`: the play stops, naming the key.
- A harness in `github_app_harnesses` (the harnesses workspaces run) with no App in the entry: the play warns, naming the harness and the organisation, and goes on. That harness's `gh` calls then stop with the extension's error (`... no login is mapped for harness '<name>'`; for Claude, `no app configured for '...'`, above), and its instructions say there is no App for it in the organisation. A fork that has not set up an App for a harness upstream added gets this.

## On a fork

A fork sets its own organisation's entry in `fork/vars.yml`, which replaces upstream's whole `github_apps`. See [Fork overlay](fork-overlay.md#github-apps).

## Adding an App

Create the GitHub App, import its private key as an OpenBao Transit key, grant the workspace's Wyrwood policy `update` on `transit/sign/<transit_key>` (workspace-dotfiles `docs/vault.md`), and add it to the organisation's entry. Run `ansible-sync`, then start a new session of the harness.

`tests/github-apps.sh` renders the files above for Wyrd's entry, for a fork's entry from `fork/vars.yml`, and for the failures, without running the playbook.
