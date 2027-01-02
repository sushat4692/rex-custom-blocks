---
name: worktree-session
description: >
  Use this skill when the user asks for parallel implementation, isolated
  branches, git worktrees, or delegating coding work to another agent/session.
  Create a dedicated git worktree and Rex session with `worktree-session
  create`, launch `claude` inside that session, and report the resulting
  session and paths. Use this instead of Claude's built-in subagents
  (Task/Agent) for implementation work that should run in parallel or in
  isolation.
---

# Worktree sessions

When work should run in parallel or isolated in its own branch, do **not**
use Claude's internal subagents (Task/Agent). Instead launch a separate
Claude in its own git worktree and Rex session with `worktree-session`.

## Creating a worker

1. Pick a short kebab-case worker name (used for the worktree directory,
   branch when `--branch` is omitted, and session label).
2. Choose the base branch: use the one the user named, otherwise the current
   branch or its upstream (e.g. `origin/staging`).
3. Run:

```sh
worktree-session create <name> --branch <branch> --base <base> -- claude -n <name> "<full task prompt>"
```

- Everything after `--` is the command run in the worktree's Rex session.
- Put the full self-contained prompt (context, scope, constraints, tests,
  expected result) in the last argument. The worker has its own session and
  does not see this conversation.
- The command returns JSON with `path`, `branch`, `base`, `session_id`,
  `window_id`, `block_id`, and `pinned`. Report these to the user.
- The worktree session is pinned by default, so it stays open until removed
  explicitly.
- To launch several workers, run `worktree-session create` once per worker;
  each runs in the background in its own Rex session.

## Checking and cleaning up

```sh
worktree-session list
worktree-session remove <name>
```

- `remove` refuses if the worktree has uncommitted changes or unpushed commits
  and lists them; resolve those first.
- Use `worktree-session pin <name>` / `unpin <name>` to control whether agent
  hooks may close the session automatically.

## When not to use this

- Small, single-file edits, quick investigations, or tasks the user wants in
  the current session.
- When the user explicitly asks to use subagents or the current branch.
