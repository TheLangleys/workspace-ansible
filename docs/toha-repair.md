# Toha project and repo repair

The installed Toha `project` template asks for an optional remote URL. Toha initializes the project as a Git repository even when the URL is empty, so it can save `.toha.json` for template tracking and updates. A target already inside a repository uses that repository unchanged.

Apply the `repo` template inside a project. It uses the project's Git repository and records its application in the project's `.toha.json`, without asking for a separate remote or initializing another setup repository. The cloned repository keeps its own remote and history.

Both templates register their folder as a T3 Code project through `ensure-t3-project`, which the playbook installs in `/usr/local/bin`. A project folder is named `$WORKSPACE_NAME <project>`, and its after-apply message asks for an icon to be set with T3's `t3_project_update`, since the `t3` CLI cannot set one. A repo folder is named for the repository; when the default branch worktree has an icon, in one of T3 Code's own locations or under `docs/user/assets/`, the hook records it as `iconPath` in the repo folder's `t3.json`; without one, the after-apply message asks for an icon as for a project folder. A folder that is already a T3 project keeps its title. The hook skips the temporary checkouts of toha's `--update` and `--baseline` modes, and does nothing where there is no `t3` CLI.

The generated ignore rules exclude nested clones and worktrees while keeping the setup files and template record available for version control.

The `project` template also adds a `.mnemonic` exception to `memory/.gitignore`, so shared memories can be tracked even when a user's global ignore file excludes `.mnemonic/`. Reapplying the template repairs existing memory worktrees without replacing their ignore rules. Mnemonic's own exclusions inside `.mnemonic/` continue to apply.

To repair only an existing memory worktree, run this from the project folder. Updates and baselines render in a temporary checkout, where the provisioning hooks skip the memory, tasks, repo and T3 Code setup.

```sh
template_dir=$(toha templates list --system --json | jq -er '.[] | select(.name == "project") | .path')
"$template_dir/scripts/ensure-memory-gitignore" memory
```

## Migrate existing folders

Run `ansible-sync` to upgrade Toha to at least 0.6.0 and install the versioned templates. The baseline writes a new `.toha.json` schema, so upgrade Toha for everyone who uses a shared project checkout before committing its baseline. Start with a clean project Git checkout and review the old answers in its `.toha.json`. A baseline asks the interview questions again. Use the original project remote, repository owner and fork choice where applicable.

From the directory containing `my-project`, preview and run its baseline:

```sh
toha apply project my-project --baseline --dry-run
toha apply project my-project --baseline
```

Review and commit the project baseline first. The project's ignore rules normally hide the setup files of its repo folders from Git. Before baselining each repo folder, force-add only its existing setup files to the project repository and commit them. This gives Toha a tracked copy to merge against. Use the same step after creating a new repo folder so its later updates can merge. For example, for the `my-repo` folder:

```sh
git -C my-project add -f -- my-repo/.gitignore my-repo/AGENTS.md my-repo/worktrees/.gitignore my-repo/worktrees/AGENTS.md
git -C my-project commit -m "Track my-repo template setup files"
toha apply repo my-project/my-repo --baseline --dry-run
toha apply repo my-project/my-repo --baseline
```

The baseline merges from an empty base. If it reports conflicts in a file such as a customized `AGENTS.md`, save your edits before proceeding. From the project repository root, read the template's rendered contents with `git show :3:AGENTS.md` or `git show :3:my-repo/AGENTS.md`. Replace the conflicting file with those contents, commit it, and rerun the baseline. Then restore and commit the local edits you want to keep, such as project instructions and repository listings. Review and commit the staged files and `.toha.json` after each baseline. Repo folder applications share their project's record. Older entries for `/usr/local/share/toha/project` or `/usr/local/share/toha/repo` can remain in that record. The template names now select the Git-backed entries.

For a scripted run, still pass the short name, such as `toha apply repo my-project/my-repo --baseline --answers repo.json`. Put the formal name from `toha templates list --system` inside the answers file along with the interview answers from the [project](../toha/project/template.yml) or [repo](../toha/repo/template.yml) template:

```json
{
  "template": "file:///workspace/.toha-template-history#toha/repo",
  "answers": {"org": "example", "fork": false, "proceed": true}
}
```

## Preview updates

```sh
toha apply project my-project --update --dry-run
toha apply repo my-project/my-repo --update --dry-run
```

The preview compares the recorded template revision with the installed revision and shows the changes Toha would merge into your committed files. Toha preserves local whole-file edits when it can merge them. A new playbook revision can change the recorded Git commit even when the rendered files stay the same. Review the preview before running the update without `--dry-run`. See the [Toha update guide](https://wyrd.foo/docs/toha/updating-projects).

## Publish template revisions

Bump the affected template's `version` in the same commit whenever you change any file under `toha/project/` or `toha/repo/`, including scripts and rendered files. Use a full semantic version and reserve each version for one set of template contents. The playbook installs from its committed Git revision and retains installed revisions in `/workspace/.toha-template-history` on the workspace mount so Toha can recreate the merge base after a container rebuild.
