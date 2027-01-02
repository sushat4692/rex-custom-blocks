# Worktree session hooks

Manage dedicated Rex sessions for linked git worktrees while agents work in
them.

## Commands

```sh
worktree-session.py [--hook] start [cwd] [ref] [--pin]
worktree-session.py [--hook] end [cwd] [ref] [--final]
worktree-session.py pin <worktree>
worktree-session.py unpin <worktree>
worktree-session.py create <name> [--branch B] [--base REF] [--path P] [--repo DIR] [--no-pin] [-- command...]
worktree-session.py remove <name> [--repo DIR] [--force] [--delete-branch]
worktree-session.py list [--repo DIR] [--json]
```

- `start`: ensures a Rex session for the worktree (`<repo>@<worktree>`) and
  registers an agent reference (defaults to the Claude/Pi session id from hook
  JSON). `--pin` keeps the session alive until explicitly unpinned/removed.
  Without `cwd`/`ref`, reads Claude hook JSON from stdin.
- `end`: removes only a registered reference; unknown references do nothing.
  Removes the session only when no references and no pin remain. While the
  caller itself runs inside the worktree session, non-`--final` ends are
  ignored. `--final` (used by `SessionEnd` / `session_shutdown`) is allowed to
  close the session.
- `pin` / `unpin`: add/remove the persistent `__pinned__` reference.
- `create`: creates a new worktree (default `<repo>/.claude/worktrees/<name>`,
  branch `--branch` defaulting to `<name>`, based on `--base` or `HEAD`), a
  single Rex session window (optionally running `-- command...`, no extra
  empty shell), and prints JSON:
  `{"path","branch","base","session_id","window_id","block_id","pinned"}`.
  Pinned by default (`--no-pin` to opt out). Stores the base commit in
  `rex-base`. Rolls back the worktree if session creation fails.
- `remove`: refuses if the worktree has uncommitted changes or unpushed commits
  (unless `--force`), closes its Rex session, and removes the worktree.
- `list`: shows worktrees with branch, live session state, pin, and agent refs.

## Behavior

- Session order: the parent session (from `REX_BLOCK`) and all
  `<repo>@<worktree>` sessions are kept grouped together, with worktree sessions
  contiguous after the parent.
- Empty-session watcher: each worktree session has a detached watcher that kills
  the session when it has no windows left, so no empty group remains.
- Locking: state files (`rex-session-id`, `rex-session-refs`, etc.) are updated
  under an `flock` lock (`rex-session.lock`) in the worktree's git dir.
- Errors: `--hook` mode is silent and exits 0 (errors go to
  `~/.cache/rex-blocks/worktree-session.log`); manual invocation prints errors
  to stderr and exits non-zero, and also logs.
- Works with `git rev-parse --absolute-git-dir`, so linked worktrees keep state
  in `.git/worktrees/<name>/`.

## Install

```sh
ln -sfn "$PWD/hooks/worktree-session.py" ~/.claude/hooks/rex-worktree-session.py
ln -sfn "$PWD/hooks/worktree-session-pi.js" ~/.pi/agent/extensions/rex-worktree-session.js
```

Claude Code hooks (`~/.claude/settings.json`; `SessionEnd` is supported and
verified against Claude Code 2.1.358):

```json
"UserPromptSubmit": [
  {"hooks": [{"type": "command", "command": "/usr/bin/python3 '/Users/sush/.claude/hooks/rex-worktree-session.py' --hook start", "timeout": 10}]}
],
"Stop": [
  {"hooks": [{"type": "command", "command": "/usr/bin/python3 '/Users/sush/.claude/hooks/rex-worktree-session.py' --hook end", "timeout": 10}]}
],
"StopFailure": [
  {"hooks": [{"type": "command", "command": "/usr/bin/python3 '/Users/sush/.claude/hooks/rex-worktree-session.py' --hook end", "timeout": 10}]}
],
"SessionEnd": [
  {"hooks": [{"type": "command", "command": "/usr/bin/python3 '/Users/sush/.claude/hooks/rex-worktree-session.py' --hook end --final", "timeout": 10}]}
]
```

Pi extension: `agent_start` → `start`, `agent_settled` → `end`,
`session_shutdown` → `end --final`.
