# rex-agents-blocks

Custom blocks for Rex, published under the `im.sush` namespace.

## Layout

```
blocks/
  im/
    sush/
      diff/
        init.lua     # Rex plugin module: im.sush.diff (Review block)
        shortcut.lua # toggle_diff_review / open_diff_review actions and key
        hook.py      # completion hook (Claude Code Stop/StopFailure)
        pi.js        # Pi agent_settled extension bridge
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

## Block

`im.sush.diff.review` — combined Review panel: Claude / OpenCode Go / Codex usage header
plus git diff review with file list, worktree picker, commit history, hunk
navigation, and line comments.

Open with options such as:

```sh
rex block new im.sush.diff.review '{"cwd":"/path/to/repo"}'
```

Keys:
- `j` / `k`: line (or file when the file list is open / worktree or commit when those pickers are open)
- `n` / `p`: hunk navigation
- `f` / `F`: next / previous file
- `Tab` / `l`: toggle file list (hidden by default so diff uses full width)
- `w`: toggle worktree picker (`j`/`k` select, `Enter` switch)
- `h`: toggle commit history (`j`/`k` select, `Enter` open commit; shows commit
  message, changed files and diff; `u` back to working changes)
- `c`: add comment on the selected line
- `r`: refresh (diff + usage)
- `q`: close

Behavior:
- Diff refreshes every 2 seconds and preserves the selected line.
- Git worktrees are supported: changes are compared against the merge-base with
  the main worktree's HEAD, so commits on the worktree branch are included.
  Comments and hook markers live in the worktree's real git dir.
- Comments are saved in `<git-dir>/rex-review-comments.json`.
- Usage reads Claude (`Claude Code-credentials`), OpenCode Go
  (`~/.local/share/opencode/auth.json`), and Codex (`~/.codex/auth.json`);
  tokens are never stored or logged. Values are cached under
  `~/.cache/rex-blocks/` and rate-limited refreshes back off.
- Multiple open Review blocks share polling inside the plugin: diff fetching is
  deduplicated per `cwd`/base/commit mode (one fetch per poll interval), and
  usage is fetched once per 120 seconds for the whole plugin. Selection state
  stays per block; changed results are propagated to all blocks watching the
  same key.

## Shortcut and hooks

- `alt+cmd+d` (`option+cmd+d`): toggles/focuses the Review block for the current
  repository.
- `diff/hook.py` is linked at `~/.claude/hooks/rex-diff-review.py` and called
  from Claude Code `Stop` / `StopFailure`.
- `diff/pi.js` is linked at `~/.pi/agent/extensions/rex-diff-review.js` and
  listens to Pi `agent_settled`.
- The hook computes a diff fingerprint so the Review block only appears/updates
  when files changed since the last automatic open.
