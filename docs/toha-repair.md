# Toha project and repo repair

The installed Toha `project` template asks for an optional remote URL. Toha initializes the project as a Git repository even when the URL is empty, so it can save `.toha.json` for template tracking and updates. A target already inside a repository uses that repository unchanged.

Apply the `repo` template inside a project. It uses the project's Git repository and records its application in the project's `.toha.json`, without asking for a separate remote or initializing another setup repository. The cloned repository keeps its own remote and history.

Both templates register their folder as a T3 Code project through `ensure-t3-project`, which the playbook installs in `/usr/local/bin`. A project folder is named `$WORKSPACE_NAME <project>`, and its after-apply message asks for an icon to be set with T3's `t3_project_update`, since the `t3` CLI cannot set one. A repo folder is named for the repository; when the default branch worktree has an icon, in one of T3 Code's own locations or under `docs/user/assets/`, the hook records it as `iconPath` in the repo folder's `t3.json`; without one, the after-apply message asks for an icon as for a project folder. A folder that is already a T3 project keeps its title. The hook skips the temporary checkouts of toha's `--update` and `--baseline` modes, and does nothing where there is no `t3` CLI.

The generated ignore rules exclude nested clones and worktrees while keeping the setup files and template record available for version control.

The `project` template also adds a `.mnemonic` exception to `memory/.gitignore`, so shared memories can be tracked even when a user's global ignore file excludes `.mnemonic/`. Reapplying the template repairs existing memory worktrees without replacing their ignore rules. Mnemonic's own exclusions inside `.mnemonic/` continue to apply.

To repair only an existing memory worktree, run `/usr/local/share/toha/project/scripts/ensure-memory-gitignore memory` from the project folder. Toha's `--update` and `--baseline` modes run hooks in a temporary checkout, so they do not repair the separate memory repository in place.

For a folder made before these templates, start with a dry run of the installed `project` or `repo` template. For a scripted dry run, write an `--answers` file using the interview questions in the corresponding template definition ([project](../toha/project/template.yml) or [repo](../toha/repo/template.yml)). Installed templates have no versioned revision. Review every reported conflict against the existing file before a reapply with `--force`, which overwrites those files. Read hook output as well as the apply result. Check the resulting `.toha.json` and, for a project, the memory ignore exception. A second apply with the same answers should leave the result unchanged.
