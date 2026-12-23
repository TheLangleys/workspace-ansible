<{{repo}}-context-instructions>
This is the folder for working with {{org}}/{{repo}}. It is a repository folder inside a project folder, its parent (`..`). The project's memory, references and tasks are in the parent: `../memory`, `../references` and `../tasks`. Never create them here.

```tree
.
├── {{repo}}.git/      # The bare git repo
├── {{branch}}/      # The default branch worktree. Do not edit, only pull. Keep it up to date with origin/{{branch}}.
└── worktrees/ # Worktrees for {{repo}}. Use semantic worktree folders.
```
<!-- >>> toha:repo local instructions >>> -->
<!-- <<< toha:repo local instructions <<< -->
</{{repo}}-context-instructions>
