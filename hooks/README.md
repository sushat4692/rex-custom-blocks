# Worktree session hooks

Create a dedicated Rex session for a linked git worktree while an agent session
is active there, and remove it when the last agent session ends.

- `worktree-session.py start [cwd] [ref]` / `end [cwd] [ref]`
  - Detects linked worktrees via `git rev-parse --git-common-dir`
  - Creates (or reuses) a Rex session labelled `<repo>@<worktree>` with a shell
    at the worktree root
  - Keeps the parent session (from `REX_BLOCK`) and all `<repo>@*` worktree
    sessions grouped together in the session order, with the worktree sessions
    placed contiguously after the parent
  - Tracks active agent references in the worktree's git dir
    (`rex-session-refs`, `rex-session-id`); kills the session when the last ref
    ends
  - Runs a detached watcher per worktree session that removes the session when
    its last window closes, so no empty session group is left behind
  - Without `cwd`, reads Claude Code hook JSON from stdin (`cwd`, `session_id`)
- `worktree-session-pi.js`: Pi extension for `agent_start` (start) and
  `agent_settled` / `session_shutdown` (end)

## Install

```sh
ln -sfn "$PWD/hooks/worktree-session.py" ~/.claude/hooks/rex-worktree-session.py
ln -sfn "$PWD/hooks/worktree-session-pi.js" ~/.pi/agent/extensions/rex-worktree-session.js
```

Register the Claude Code hooks in `~/.claude/settings.json` (Claude Code does
not have a `SessionEnd` hook; tie the worktree session to each work turn):

```json
"UserPromptSubmit": [
  {"hooks": [{"type": "command", "command": "/usr/bin/python3 '/Users/sush/.claude/hooks/rex-worktree-session.py' start", "timeout": 10}]}
],
"Stop": [
  {"hooks": [{"type": "command", "command": "/usr/bin/python3 '/Users/sush/.claude/hooks/rex-worktree-session.py' end", "timeout": 10}]}
],
"StopFailure": [
  {"hooks": [{"type": "command", "command": "/usr/bin/python3 '/Users/sush/.claude/hooks/rex-worktree-session.py' end", "timeout": 10}]}
]
```

The worktree session (and its terminal) is created when the agent starts work
and removed when the work completes, so it does not linger after the task.
