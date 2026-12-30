# Review block (`im.sush.diff.review`)

Combined Review panel for Rex:

- usage header for Claude, OpenCode Go, and Codex
- git diff review with file list, worktree picker, commit history, hunk
  navigation, and line comments

## Opening

```sh
rex block new im.sush.diff.review '{"cwd":"/path/to/repo"}'
```

Options:

- `cwd`: repository or worktree path to show
- `base`: optional git ref to compare against (defaults to `HEAD`; in a linked
  worktree the merge-base with the main worktree's `HEAD` is used)

## Keys

- `j` / `k`: move line (or file in file list, worktree in worktree picker,
  commit in history picker)
- `n` / `p`: next / previous hunk
- `f` / `F`: next / previous file
- `Tab` / `l`: toggle file list (hidden by default so diff uses full width)
- `w`: toggle worktree picker (`j`/`k` select, `Enter` switch)
- `h`: toggle commit history (`j`/`k` select, `Enter` open commit; shows commit
  message, changed files, and diff; `u` returns to working changes)
- `c`: add a comment on the selected line (or selected range)
- `v`: start / clear a range selection (`j`/`k` extend it)
- `esc`: cancel a range selection
- `r`: refresh diff + usage
- `q`: close

## Behavior

- Long diff lines wrap to the pane width (display-width aware for multibyte
  text) instead of being cut off.
- Diff refreshes every 2 seconds and preserves the selected line.
- Multiple Review blocks share polling inside the plugin: diff fetching is
  deduplicated per `cwd`/base/commit mode, and usage is fetched once per 120
  seconds for the whole plugin. Selection state stays per block; changed
  results propagate to all blocks watching the same key.
- Git worktrees are supported:
  - changes are compared against the merge-base with the main worktree's HEAD,
    so commits on the worktree branch are included
  - comments and hook markers live in the worktree's real git dir
    (`git rev-parse --absolute-git-dir`)
  - when the completion hook runs in a linked worktree, it creates (or reuses)
    a dedicated Rex session named `<repo>@<worktree>` for that worktree, with
    a shell there and the Review pane split on the right. The session ID is
    kept in the worktree's git dir (`rex-session-id`) and the session is
    selected in connected app clients when allowed.
- Commit history shows commits compared against their first parent (so merge
  commits show their PR changes).
- Comments are saved in `<git-dir>/rex-review-comments.json`.
- Usage reads:
  - Claude: macOS Keychain `Claude Code-credentials`
  - OpenCode Go: `~/.local/share/opencode/auth.json` or `OPENCODE_API_KEY`
  - Codex: `~/.codex/auth.json`
- Tokens are never stored or logged. Usage values are cached under
  `~/.cache/rex-blocks/` and 429 responses back off using `retry-after`.

## Shortcut and hooks

- `alt+cmd+d` (`option+cmd+d`): toggles/focuses the Review block for the
  current repository (`toggle_diff_review` action)
- `diff/hook.py` is linked at `~/.claude/hooks/rex-diff-review.py` and called
  from Claude Code `Stop` / `StopFailure`
- `diff/pi.js` is linked at `~/.pi/agent/extensions/rex-diff-review.js` and
  listens to Pi `agent_settled`
- Hooks compute a diff fingerprint (including worktree branch commits) so the
  Review block only appears/updates when files changed since the last automatic
  open
