# Repository working agreement

Read [docs/development.md](docs/development.md) before changing this repository.

- Develop on a task branch in its own checkout/worktree. Do not commit feature work on `main`, change another active worker's branch, discard unrelated edits, or force-push shared branches.
- Start each task on its own branch from the latest `origin/main` (`feat/<area>-<topic>`, `fix/<area>-<topic>`, `docs/<topic>`). Apple work happens in the Mac checkout; server work happens in `/home/yuweijie/projects/myrss-rsshub`. The server's `/home/yuweijie/projects/myrss` checkout is the `main` baseline, not a development directory. Merge reviewed branches back to `main` and pin production to a `main` commit.
- Production runs from `/home/yuweijie/projects/myrss-deploy`, pinned to a reviewed commit. Never run production Compose commands from the baseline or a development checkout. Preserve the existing Compose project, environment, volumes, and user data.
- Before editing, verify the working directory, branch, HEAD, and working tree status. Before delivery, review the diff, run checks appropriate to the changed component, and report the commit and remaining limitations.
- Keep Apple implementation changes under `clients/apple/`; coordinate server and shared contract changes with the other active worker. Do not mix unrelated feature changes in a commit.
- Delegate code writing, testing, and verification to Codex `gpt-6.1-sol` with `high` effort through Orca. The coordinating agent writes the task spec, reviews the diff and test evidence, and handles deployment decisions.
- Coordinate remote coding agents through Orca. Target the actual feature worktree, not the `main` workspace. Use authenticated SSH for ordinary file transfer when needed, not for launching unmanaged coding agents.
- The user has explicitly requested persistent Codex defaults on both hosts: top-level `sandbox_mode = "danger-full-access"` and `approval_policy = "never"` in that host's `~/.codex/config.toml`. Preserve other configuration. Launch a fresh Codex process after changes; do not assume an existing process has reloaded them. Never print configuration secrets.
- Keep API authentication enabled. This task explicitly uses a private local credential file on macOS instead of Keychain, without reading or migrating the old Keychain token. Preserve existing valid credentials. Never put tokens, provider keys, `.env` contents, Chrome profile data, or database dumps in Git, agent messages, or logs.
- Complete work within the user's existing authorization. Routine implementation, verification, and reversible fixes do not need another confirmation. Report an actual blocker precisely instead of claiming an untested outcome.
