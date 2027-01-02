# rex-agents-blocks

Custom blocks for Rex, published under the `im.sush` namespace.

## Layout

```
blocks/
  im/
    sush/
      diff/
        README.md    # Review block details
        init.lua     # Rex plugin module: im.sush.diff
        shortcut.lua # toggle_diff_review / open_diff_review actions
        hook.py      # completion hook (Claude Code Stop/StopFailure)
        pi.js        # Pi agent_settled extension bridge
hooks/
  worktree-session.py    # dedicated Rex session per linked worktree
  worktree-session-pi.js # Pi session_start / session_shutdown bridge
  README.md
skills/
  worktree-session/
    SKILL.md             # Claude Code skill: use worktree-session for parallel work
```

## Setup

Link the repo's `blocks/im` directory into Rex's config directory:

```sh
ln -sfn "$PWD/blocks/im" ~/.config/rex/im
```

Then declare the plugin in `~/.config/rex/init.lua`:

```lua
rex.plugin{
  name = "im.sush.diff",
  module = "im.sush.diff",
}
require("im.sush.diff.shortcut")
```

Verify and reload:

```sh
rex config check
rex config reload
```

## Blocks

- `im.sush.diff.review` — combined Review panel: Claude / OpenCode Go / Codex
  usage header plus git diff review with file list, worktree picker, commit
  history, hunk navigation, and line comments.

See [`blocks/im/sush/diff/README.md`](blocks/im/sush/diff/README.md) for keys,
behavior, shortcuts, and hook setup.

## Worktree sessions

See [`hooks/README.md`](hooks/README.md). Claude Code and Pi hooks create a
`<repo>@<worktree>` Rex session while an agent works in a linked worktree, and
remove it when the last agent session there ends.
