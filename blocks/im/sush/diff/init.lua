local style = rex.tui.style

local DIFF_PY = [==[
import sys, os, json, subprocess, re

def run(args, cwd=None, timeout=10):
    try:
        return subprocess.run(args, cwd=cwd, capture_output=True, timeout=timeout)
    except Exception:
        return None

def git(root, *args):
    r = run(["git", "-C", root, *args])
    if r is None:
        return b"", 1
    return r.stdout or b"", r.returncode

def parse_name_status(data):
    entries = []
    seen = set()
    parts = data.split(b"\0")
    i = 0
    while i < len(parts):
        tok = parts[i]
        i += 1
        if not tok:
            continue
        st = tok.decode("utf-8", "replace")
        if not st:
            continue
        if st[0] in "RC":
            if i + 1 >= len(parts):
                break
            old = parts[i].decode("utf-8", "replace")
            new = parts[i + 1].decode("utf-8", "replace")
            i += 2
            entries.append((new, st[0]))
            seen.add(new)
        else:
            if i >= len(parts):
                break
            path = parts[i].decode("utf-8", "replace")
            i += 1
            entries.append((path, st[0]))
            seen.add(path)
    return entries, seen

def parse_patch_sections(text):
    sections = {}
    chunks = re.split(r"(?m)^diff --git ", text)
    for chunk in chunks[1:]:
        lines = chunk.splitlines()
        path = None
        for line in lines:
            if line.startswith("+++ b/"):
                path = line[len("+++ b/"):]
                break
            if line.startswith("+++ "):
                val = line[4:].strip()
                if val == "/dev/null":
                    continue
                if val.startswith("b/"):
                    path = val[2:]
                    break
        if path is None:
            for line in lines:
                if line.startswith("--- a/"):
                    path = line[len("--- a/"):]
                    break
        if path:
            sections[path] = "diff --git " + chunk
    return sections

def main():
    cwd = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else os.getcwd()
    cwd = os.path.expanduser(cwd)
    base_arg = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else ""
    commit_sha = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else ""

    cwd_real = os.path.realpath(cwd)
    if os.path.exists(os.path.join(cwd_real, ".git")):
        root = cwd_real
    else:
        out, rc = git(cwd, "rev-parse", "--show-toplevel")
        if rc != 0:
            print(json.dumps({"ok": False, "error": (out.decode("utf-8", "replace") or "not a git repository").strip()[:200]}, separators=(",", ":")))
            return
        root = out.decode("utf-8", "replace").strip()

    gitpath = os.path.join(root, ".git")
    if os.path.isdir(gitpath):
        git_dir = gitpath
    elif os.path.isfile(gitpath):
        try:
            content = open(gitpath, "r", encoding="utf-8").read().strip()
        except Exception:
            content = ""
        if content.startswith("gitdir:"):
            gd = content[len("gitdir:"):].strip()
            if not os.path.isabs(gd):
                gd = os.path.normpath(os.path.join(root, gd))
            git_dir = os.path.realpath(gd)
        else:
            git_dir = os.path.join(root, ".git")
    else:
        gd_out, gd_rc = git(root, "rev-parse", "--absolute-git-dir")
        git_dir = gd_out.decode("utf-8", "replace").strip() if gd_rc == 0 and gd_out.strip() else os.path.join(root, ".git")

    head_out, head_rc = git(root, "rev-parse", "--verify", "HEAD")
    has_head = head_rc == 0
    head_sha = head_out.decode("utf-8", "replace").strip() if has_head else ""

    commits = []
    if has_head:
        log_out, log_rc = git(root, "log", "-n", "50", "--date=short", "--pretty=format:%h%x1f%H%x1f%ad%x1f%an%x1f%s")
        if log_rc == 0:
            for line in log_out.decode("utf-8", "replace").splitlines():
                if not line.strip():
                    continue
                parts = line.split("\x1f")
                if len(parts) >= 5:
                    commits.append({
                        "short": parts[0],
                        "sha": parts[1],
                        "date": parts[2],
                        "author": parts[3],
                        "subject": parts[4],
                    })

    worktrees = []
    wl_out, wl_rc = git(root, "worktree", "list", "--porcelain")
    if wl_rc == 0:
        cur = {}
        for line in wl_out.decode("utf-8", "replace").splitlines():
            if line.startswith("worktree "):
                if cur.get("path"):
                    worktrees.append(cur)
                cur = {"path": line[len("worktree "):].strip(), "branch": "", "head": ""}
            elif line.startswith("branch "):
                b = line[len("branch "):].strip()
                if b.startswith("refs/heads/"):
                    b = b[len("refs/heads/"):]
                cur["branch"] = b
            elif line.startswith("HEAD "):
                cur["head"] = line[len("HEAD "):].strip()
            elif line.strip() == "":
                if cur.get("path"):
                    worktrees.append(cur)
                    cur = {}
        if cur.get("path"):
            worktrees.append(cur)
        for i, wt in enumerate(worktrees):
            wt["current"] = os.path.realpath(wt["path"]) == os.path.realpath(root)
            wt["main"] = (i == 0)

    base_commit = None
    commit_base = None
    mode = "changes"
    commit = None
    entries = []
    seen = set()
    patch_text = ""
    untracked_entries = []

    if has_head and commit_sha:
        mode = "commit"
        meta_out, meta_rc = git(root, "show", "-s", "--format=%H%x00%h%x00%an%x00%aI%x00%P%x00%B", commit_sha)
        if meta_rc == 0:
            parts = meta_out.decode("utf-8", "replace").split("\x00", 5)
            if len(parts) >= 6:
                body = parts[5].strip()
                subject = body.splitlines()[0] if body else ""
                commit = {
                    "sha": parts[0],
                    "short": parts[1],
                    "author": parts[2],
                    "date": parts[3],
                    "parents": parts[4],
                    "subject": subject,
                    "body": body,
                }
        parents = (commit or {}).get("parents", "")
        if parents.strip():
            commit_base = parents.split()[0]
        else:
            commit_base = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
        ns, nsrc = git(root, "diff", "--name-status", "-z", commit_base, commit_sha, "--")
        if nsrc == 0 and ns:
            entries, seen = parse_name_status(ns)
        patch_text, _ = git(root, "diff", "--no-color", "--unified=3", commit_base, commit_sha, "--")
        patch_text = (patch_text or b"").decode("utf-8", "replace")
    elif has_head:
        base_candidate = None
        if base_arg:
            br, brc = git(root, "rev-parse", "--verify", base_arg + "^{commit}")
            if brc == 0:
                base_candidate = br.decode("utf-8", "replace").strip()
        main_root = worktrees[0]["path"] if worktrees else None
        in_worktree = bool(main_root and os.path.realpath(main_root) != os.path.realpath(root))
        if not base_candidate and in_worktree:
            mh, mhc = git(main_root, "rev-parse", "HEAD")
            if mhc == 0 and mh.strip():
                base_candidate = mh.decode("utf-8", "replace").strip()
        if not base_candidate:
            base_candidate = head_sha
        if base_candidate == head_sha:
            base_commit = head_sha
        else:
            mb, mbrc = git(root, "merge-base", "HEAD", base_candidate)
            base_commit = mb.decode("utf-8", "replace").strip() if mbrc == 0 and mb.strip() else base_candidate
        ns, nsrc = git(root, "diff", "--name-status", "-z", base_commit, "--")
        if nsrc == 0 and ns:
            entries, seen = parse_name_status(ns)
        untracked_out, _ = git(root, "ls-files", "--others", "--exclude-standard", "-z")
        for rel in untracked_out.split(b"\0"):
            if not rel:
                continue
            path = rel.decode("utf-8", "replace")
            if path not in seen:
                entries.append((path, "?"))
                seen.add(path)
                untracked_entries.append(path)
        patch_text, _ = git(root, "diff", "--no-color", "--unified=3", base_commit, "--")
        patch_text = (patch_text or b"").decode("utf-8", "replace")
    else:
        st_out, _ = git(root, "status", "--porcelain=v1", "-z", "-uall")
        parts = st_out.split(b"\0")
        i = 0
        while i < len(parts):
            item = parts[i]
            if not item:
                i += 1
                continue
            xy = item[:2].decode("utf-8", "replace")
            path = item[3:].decode("utf-8", "replace")
            if xy and (xy[0] in "RC" or xy[1] in "RC") and i + 1 < len(parts):
                i += 1
            i += 1
            status = "?" if xy == "??" else next((c for c in xy if c != " "), "M")
            if path not in seen:
                entries.append((path, status))
                seen.add(path)
                if status == "?":
                    untracked_entries.append(path)
        patch_text, _ = git(root, "diff", "--no-color", "--unified=3", "--cached", "--")
        patch_text = (patch_text or b"").decode("utf-8", "replace")

    patches = parse_patch_sections(patch_text)

    hunk_re = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$")

    def parse_hunks(text):
        hunks = []
        cur = None
        old_line = new_line = 0
        add = dele = 0
        truncated = False
        for raw in text.splitlines():
            m = hunk_re.match(raw)
            if m:
                old_line = int(m.group(1))
                new_line = int(m.group(3))
                cur = {
                    "header": raw,
                    "old_start": old_line,
                    "old_count": int(m.group(2) or "1"),
                    "new_start": new_line,
                    "new_count": int(m.group(4) or "1"),
                    "lines": [],
                }
                hunks.append(cur)
                continue
            if cur is None:
                continue
            if raw.startswith("+") and not raw.startswith("+++"):
                if len(cur["lines"]) < 1500:
                    cur["lines"].append({"kind": "+", "text": raw[1:], "old_line": None, "new_line": new_line})
                else:
                    truncated = True
                new_line += 1
                add += 1
            elif raw.startswith("-") and not raw.startswith("---"):
                if len(cur["lines"]) < 1500:
                    cur["lines"].append({"kind": "-", "text": raw[1:], "old_line": old_line, "new_line": None})
                else:
                    truncated = True
                old_line += 1
                dele += 1
            elif raw.startswith(" "):
                if len(cur["lines"]) < 1500:
                    cur["lines"].append({"kind": " ", "text": raw[1:], "old_line": old_line, "new_line": new_line})
                else:
                    truncated = True
                old_line += 1
                new_line += 1
        return hunks, add, dele, truncated

    files = []
    total_add = total_del = 0
    for path, status in entries:
        if status == "?":
            full = os.path.join(root, path)
            lines_out = []
            truncated = False
            add = 0
            try:
                with open(full, "r", encoding="utf-8", errors="replace") as fh:
                    for idx, line in enumerate(fh):
                        if idx >= 1500:
                            truncated = True
                            break
                        lines_out.append({"kind": "+", "text": line.rstrip("\n"), "old_line": None, "new_line": idx + 1})
                        add += 1
            except Exception:
                lines_out = []
            hunks = []
            if lines_out or not truncated:
                hunks.append({
                    "header": f"@@ -0,0 +1,{max(1, add)} @@",
                    "old_start": 0,
                    "old_count": 0,
                    "new_start": 1,
                    "new_count": add,
                    "lines": lines_out,
                })
            dele = 0
        else:
            hunks, add, dele, truncated = parse_hunks(patches.get(path, ""))
        total_add += add
        total_del += dele
        files.append({
            "path": path,
            "status": status,
            "additions": add,
            "deletions": dele,
            "hunks": hunks,
            "truncated": truncated,
        })

    comments = []
    cp = os.path.join(git_dir, "rex-review-comments.json")
    if os.path.exists(cp):
        try:
            with open(cp, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, list):
                comments = data
        except Exception:
            comments = []

    print(json.dumps({
        "ok": True,
        "root": root,
        "git_dir": git_dir,
        "base": base_commit,
        "mode": mode,
        "commit": commit,
        "commits": commits,
        "worktrees": worktrees,
        "files": files,
        "comments": comments,
        "totals": {"files": len(files), "additions": total_add, "deletions": total_del},
    }, separators=(",", ":")))

main()
]==]

local SAVE_PY = [==[
import sys, json, os
d = json.load(sys.stdin)
base_dir = d.get("git_dir") or os.path.join(d["root"], ".git")
try:
    os.makedirs(base_dir, exist_ok=True)
except Exception:
    pass
path = os.path.join(base_dir, "rex-review-comments.json")
try:
    arr = json.load(open(path, "r", encoding="utf-8"))
    if not isinstance(arr, list):
        arr = []
except Exception:
    arr = []
arr.append(d["comment"])
with open(path, "w", encoding="utf-8") as fh:
    json.dump(arr, fh, ensure_ascii=False, indent=2)
print('{"ok":true}')
]==]

local USAGE_PY = [==[
import json, os, subprocess, urllib.request, urllib.error, datetime, time

CACHE_DIR = os.path.expanduser("~/.cache/rex-blocks")

def epoch(value):
    if not value:
        return None
    try:
        return int(datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp())
    except Exception:
        return None

def cache_read(name):
    try:
        with open(os.path.join(CACHE_DIR, name), "r", encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return None

def cache_write(name, value):
    try:
        os.makedirs(CACHE_DIR, exist_ok=True)
        tmp = os.path.join(CACHE_DIR, name + ".tmp")
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(value, fh, separators=(",", ":"))
        os.replace(tmp, os.path.join(CACHE_DIR, name))
    except Exception:
        pass

def fresh(cached):
    return bool(cached) and (time.time() - float(cached.get("updated", 0)) < 120)

def claude():
    cached = cache_read("usage-claude.json")
    err_cache = cache_read("usage-claude-error.json")
    if err_cache and time.time() < float(err_cache.get("retry_at", 0)):
        if cached:
            out = dict(cached)
            out["stale"] = True
            return out
        return {"ok": False, "error": err_cache.get("error", "rate limited")}
    if fresh(cached):
        return cached
    try:
        raw = subprocess.run(
            ["/usr/bin/security", "find-generic-password", "-s", "Claude Code-credentials", "-w"],
            capture_output=True, text=True, timeout=5,
        ).stdout
        creds = json.loads(raw).get("claudeAiOauth") or {}
        token = creds.get("accessToken")
        if not token:
            raise RuntimeError("no Claude OAuth token")
        req = urllib.request.Request(
            "https://api.anthropic.com/api/oauth/usage?skip_spend=1",
            headers={
                "Authorization": "Bearer " + token,
                "anthropic-beta": "oauth-2025-04-20",
                "Accept": "application/json",
                "User-Agent": "claude-code/2.1.358",
            },
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.load(resp)
        limits = []
        for item in data.get("limits") or []:
            kind = item.get("kind") or "limit"
            scope = item.get("scope") or {}
            model = (scope.get("model") or {}).get("display_name") if isinstance(scope, dict) else None
            label = {"session": "Session", "weekly_all": "Weekly", "weekly_scoped": "Weekly"}.get(kind, kind)
            if kind == "weekly_scoped":
                label = model or "Scoped"
            limits.append({
                "label": label,
                "percent": item.get("percent_precise", item.get("percent", 0)) or 0,
                "resets_at": epoch(item.get("resets_at")),
                "status": item.get("severity"),
            })
        tier = creds.get("rateLimitTier") or ""
        if tier.startswith("default_claude_"):
            tier = tier[len("default_claude_"):].replace("_", " ")
        plan = creds.get("subscriptionType") or ""
        if tier:
            plan = (plan + " · " + tier).strip(" ·")
        result = {"ok": True, "plan": plan, "limits": limits, "updated": int(time.time())}
        cache_write("usage-claude.json", result)
        return result
    except Exception as exc:
        retry_after = 0
        status = getattr(exc, "code", None)
        if status == 429:
            try:
                retry_after = int(getattr(exc, "headers", {}).get("retry-after", 300))
            except Exception:
                retry_after = 300
            cache_write("usage-claude-error.json", {
                "retry_at": time.time() + retry_after,
                "error": "rate limited (retry in %ds)" % retry_after,
            })
        if cached:
            out = dict(cached)
            out["stale"] = True
            return out
        if retry_after:
            return {"ok": False, "error": "rate limited (retry in %ds)" % retry_after}
        return {"ok": False, "error": str(exc)[:160]}

def opencode():
    cached = cache_read("usage-opencode.json")
    if fresh(cached):
        return cached
    try:
        token = os.environ.get("OPENCODE_API_KEY")
        if not token:
            auth_path = os.path.expanduser("~/.local/share/opencode/auth.json")
            with open(auth_path, "r", encoding="utf-8") as fh:
                auth = json.load(fh)
            token = (auth.get("opencode-go") or {}).get("key")
        if not token:
            raise RuntimeError("no OpenCode Go API key")
        req = urllib.request.Request(
            "https://opencode.ai/inference/go/v1/usage",
            headers={
                "Authorization": "Bearer " + token,
                "Accept": "application/json",
                "User-Agent": "opencode/1.19.5",
            },
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.load(resp)
        limits = []
        for key, label in (("rolling", "5h"), ("weekly", "Weekly"), ("monthly", "Monthly")):
            item = (data.get("usage") or {}).get(key)
            if not isinstance(item, dict):
                continue
            limits.append({
                "label": label,
                "percent": item.get("percent", 0) or 0,
                "resets_at": epoch(item.get("resetsAt")),
                "status": item.get("status") or "ok",
            })
        result = {"ok": True, "limits": limits, "updated": int(time.time())}
        cache_write("usage-opencode.json", result)
        return result
    except Exception as exc:
        if cached:
            out = dict(cached)
            out["stale"] = True
            return out
        return {"ok": False, "error": str(exc)[:160]}

def codex():
    cached = cache_read("usage-codex.json")
    err_cache = cache_read("usage-codex-error.json")
    if err_cache and time.time() < float(err_cache.get("retry_at", 0)):
        if cached:
            out = dict(cached)
            out["stale"] = True
            return out
        return {"ok": False, "error": err_cache.get("error", "rate limited")}
    if fresh(cached):
        return cached
    try:
        auth_path = os.path.expanduser("~/.codex/auth.json")
        with open(auth_path, "r", encoding="utf-8") as fh:
            auth = json.load(fh)
        tokens = auth.get("tokens") or {}
        token = tokens.get("access_token")
        account_id = tokens.get("account_id")
        if not token:
            raise RuntimeError("no Codex access token")
        headers = {
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "User-Agent": "codex_cli_rs/0.180.0",
        }
        if account_id:
            headers["chatgpt-account-id"] = account_id
        req = urllib.request.Request(
            "https://chatgpt.com/backend-api/codex/usage",
            headers=headers,
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.load(resp)
        rl = data.get("rate_limit") or {}
        blocked = (not rl.get("allowed", True)) or bool(rl.get("limit_reached"))
        limits = []
        for key, label in (("primary_window", "5h"), ("secondary_window", "Weekly")):
            w = rl.get(key)
            if not isinstance(w, dict):
                continue
            reset_at = w.get("reset_at")
            try:
                reset_at = int(reset_at) if reset_at is not None else None
            except Exception:
                reset_at = None
            limits.append({
                "label": label,
                "percent": w.get("used_percent", 0) or 0,
                "resets_at": reset_at,
                "status": "rate-limited" if blocked else "ok",
            })
        result = {"ok": True, "plan": data.get("plan_type") or "", "limits": limits, "updated": int(time.time())}
        cache_write("usage-codex.json", result)
        return result
    except Exception as exc:
        retry_after = 0
        status = getattr(exc, "code", None)
        if status == 429:
            try:
                retry_after = int(getattr(exc, "headers", {}).get("retry-after", 300))
            except Exception:
                retry_after = 300
            cache_write("usage-codex-error.json", {
                "retry_at": time.time() + retry_after,
                "error": "rate limited (retry in %ds)" % retry_after,
            })
        if cached:
            out = dict(cached)
            out["stale"] = True
            return out
        if retry_after:
            return {"ok": False, "error": "rate limited (retry in %ds)" % retry_after}
        return {"ok": False, "error": str(exc)[:160]}

print(json.dumps({
    "ok": True,
    "updated": int(time.time()),
    "claude": claude(),
    "opencode": opencode(),
    "codex": codex(),
}, separators=(",", ":")))
]==]

local blocks = {}
local POLL_INTERVAL = 1.8
local USAGE_INTERVAL = 120
local last_activity = 0
local shared_diff = {}
local shared_usage = {
  fetched = false,
  fetching = false,
  last_attempt = 0,
  data = nil,
  error = nil,
  generation = 0,
}

local function clamp(n, lo, hi)
  if n < lo then return lo end
  if n > hi then return hi end
  return n
end

local function get_block(self)
  local st = blocks[self.id]
  if not st then
    st = {
      snapshot = nil,
      last_error = nil,
      usage = nil,
      usage_error = nil,
      started = false,
      seen_generation = nil,
      usage_generation = nil,
      shared_key = nil,
      rows_cache = {},
      views = {},
      view = { file_index = 1, sel = 1, scroll = 0, show_files = false, show_worktrees = false, worktree_sel = 1, show_history = false, history_sel = 1, mode = "changes", commit_sha = nil, range_anchor = nil },
    }
    blocks[self.id] = st
  end
  return st
end

local function get_view(self)
  return get_block(self).view
end

local function comments_map(st)
  local map = {}
  if not st.snapshot then return map end
  for _, c in ipairs(st.snapshot.comments or {}) do
    local key = tostring(c.file or "") .. "|" .. tostring(c.side or "") .. "|" .. tostring(c.line or "")
    map[key] = map[key] or {}
    map[key][#map[key] + 1] = c
  end
  return map
end

local function file_comment_counts(st)
  local map = {}
  if not st.snapshot then return map end
  for _, c in ipairs(st.snapshot.comments or {}) do
    local f = tostring(c.file or "")
    map[f] = (map[f] or 0) + 1
  end
  return map
end

local build_rows

local function apply_snapshot(self, data)
  local st = get_block(self)
  local view = st.view
  local old_path, old_side, old_line = nil, nil, nil
  if st.snapshot and st.snapshot.files and st.snapshot.files[view.file_index] then
    local old_file = st.snapshot.files[view.file_index]
    old_path = old_file.path
    local old_rows, old_nav = build_rows(old_file, comments_map(st))
    if #old_nav > 0 then
      local old_sel = clamp(view.sel, 1, #old_nav)
      local old_row = old_rows[old_nav[old_sel]]
      if old_row then
        old_side, old_line = old_row.side, old_row.line
      end
    end
  end
  st.snapshot = data
  st.rows_cache = {}
  st.wrap_cache = nil
  if st.view then
    st.view.range_anchor = nil
  end
  local n = #(data.files or {})
  if n == 0 then
    view.file_index = 1
    view.sel = 1
    view.scroll = 0
    return
  end
  local idx = clamp(view.file_index, 1, n)
  if old_path then
    for i, f in ipairs(data.files) do
      if f.path == old_path then idx = i; break end
    end
  end
  view.file_index = clamp(idx, 1, n)
  local file = data.files[view.file_index]
  local rows, nav = build_rows(file, comments_map(st))
  local target_sel = 1
  if old_side and old_line then
    for i, ridx in ipairs(nav) do
      local row = rows[ridx]
      if row.side == old_side and row.line == old_line then
        target_sel = i
        break
      end
    end
  end
  view.sel = clamp(target_sel, 1, math.max(1, #nav))
end

local function fetch(self, force)
  local st = get_block(self)
  local cwd = st.cwd_override or (self.state and self.state.cwd) or ""
  if cwd == "" and self.options then
    cwd = self.options.cwd or self.options.repo or self.options.path or ""
  end
  if cwd == "" then
    cwd = os.getenv("PWD") or ""
  end
  local base = ""
  if self.options and self.options.base then
    base = tostring(self.options.base)
  end
  local commit_sha = ""
  if st.view.mode == "commit" and st.view.commit_sha then
    commit_sha = st.view.commit_sha
  end
  local key = tostring(cwd) .. "\0" .. tostring(base) .. "\0" .. tostring(commit_sha)
  st.shared_key = key
  local entry = shared_diff[key]
  if not entry then
    entry = {
      fetched = false,
      fetching = false,
      last_attempt = 0,
      raw = nil,
      data = nil,
      error = nil,
      generation = 0,
    }
    shared_diff[key] = entry
  end

  local now = rex.time.now()
  if force and not entry.fetching then
    entry.fetched = false
  end
  if not entry.fetched or (not entry.fetching and now - entry.last_attempt >= POLL_INTERVAL) then
    entry.fetching = true
    entry.last_attempt = now
    entry.fetched = true
    local r, err = rex.exec({ "/usr/bin/python3", "-c", DIFF_PY, cwd, base, commit_sha }, { timeout = 20 })
    entry.fetching = false
    if not r then
      entry.error = tostring(err or "failed to run python")
      rex.log("im.sush.diff: " .. entry.error)
    elseif not r.ok then
      local msg = (r.stderr ~= "" and r.stderr) or ("python exited " .. tostring(r.code))
      entry.error = msg:gsub("%s+", " "):sub(1, 180)
      rex.log("im.sush.diff: " .. entry.error)
    else
      if entry.raw ~= r.stdout then
        local ok, data = pcall(rex.json.decode, r.stdout)
        if not ok or type(data) ~= "table" then
          entry.error = "invalid diff JSON"
          rex.log("im.sush.diff: invalid JSON")
        elseif not data.ok then
          entry.error = tostring(data.error or "diff failed")
          rex.log("im.sush.diff: " .. entry.error)
        else
          entry.raw = r.stdout
          entry.error = nil
          data.updated = os.time()
          entry.data = data
          entry.generation = entry.generation + 1
        end
      else
        entry.error = nil
      end
    end
  end

  local changed = false
  if st.last_error ~= entry.error then
    st.last_error = entry.error
    changed = true
  end
  if entry.data and (st.seen_generation ~= entry.generation or st.snapshot ~= entry.data) then
    apply_snapshot(self, entry.data)
    st.seen_generation = entry.generation
    changed = true
  end
  return changed
end

local function fetch_usage(self, force)
  local now = rex.time.now()
  if force and not shared_usage.fetching then
    shared_usage.fetched = false
  end
  if not shared_usage.fetched or (not shared_usage.fetching and now - shared_usage.last_attempt >= USAGE_INTERVAL) then
    shared_usage.fetching = true
    shared_usage.last_attempt = now
    shared_usage.fetched = true
    local r, err = rex.exec({ "/usr/bin/python3", "-c", USAGE_PY }, { timeout = 20 })
    shared_usage.fetching = false
    if not r then
      shared_usage.error = tostring(err or "failed to run python")
    elseif not r.ok then
      local msg = (r.stderr ~= "" and r.stderr) or ("python exited " .. tostring(r.code))
      shared_usage.error = msg:gsub("%s+", " "):sub(1, 160)
    else
      local ok, data = pcall(rex.json.decode, r.stdout)
      if not ok or type(data) ~= "table" then
        shared_usage.error = "invalid usage JSON"
      elseif not data.ok then
        shared_usage.error = tostring(data.error or "usage failed")
      else
        shared_usage.data = data
        shared_usage.error = nil
        shared_usage.generation = shared_usage.generation + 1
      end
    end
  end
  local st = get_block(self)
  local changed = false
  if st.usage_generation ~= shared_usage.generation then
    st.usage = shared_usage.data
    st.usage_error = shared_usage.error
    st.usage_generation = shared_usage.generation
    changed = true
  elseif st.usage_error ~= shared_usage.error then
    st.usage_error = shared_usage.error
    changed = true
  end
  return changed
end

build_rows = function(file, cmap)
  local rows = {}
  local nav = {}
  local hunk_targets = {}
  if not file then return rows, nav, hunk_targets end
  if #(file.hunks or {}) == 0 then
    rows[#rows + 1] = { kind = "note", text = "No textual diff for this file." }
    return rows, nav, hunk_targets
  end
  for _, h in ipairs(file.hunks or {}) do
    rows[#rows + 1] = { kind = "hunk", text = h.header }
    local first_change = nil
    for _, line in ipairs(h.lines or {}) do
      local side, num
      if line.kind == "-" then
        side = "old"
        num = line.old_line
      else
        side = "new"
        num = line.new_line
      end
      local row = { kind = line.kind, text = line.text, side = side, line = num }
      rows[#rows + 1] = row
      nav[#nav + 1] = #rows
      if (line.kind == "+" or line.kind == "-") and not first_change then
        first_change = #rows
      end
      local key = file.path .. "|" .. side .. "|" .. tostring(num)
      local cs = cmap[key]
      if cs and #cs > 0 then
        local texts = {}
        for _, c in ipairs(cs) do
          local prefix = ""
          if c.line_start and c.line_start ~= c.line then
            prefix = string.format("L%s-%s: ", tostring(c.line_start), tostring(c.line))
          end
          texts[#texts + 1] = prefix .. tostring(c.text or "")
        end
        rows[#rows + 1] = { kind = "comment", text = "● " .. table.concat(texts, " · ") }
      end
    end
    if first_change then
      hunk_targets[#hunk_targets + 1] = first_change
    end
  end
  return rows, nav, hunk_targets
end

local function current_state(self)
  local st = get_block(self)
  local view = st.view
  if not st.snapshot or not st.snapshot.files or #st.snapshot.files == 0 then
    return view, nil, {}, {}, {}
  end
  local file = st.snapshot.files[clamp(view.file_index, 1, #st.snapshot.files)]
  local cached = st.rows_cache[file.path]
  if not cached then
    local rows, nav, hunk_targets = build_rows(file, comments_map(st))
    cached = { rows = rows, nav = nav, hunk_targets = hunk_targets }
    st.rows_cache[file.path] = cached
  end
  if #cached.nav > 0 then
    view.sel = clamp(view.sel, 1, #cached.nav)
  else
    view.sel = 1
  end
  return view, file, cached.rows, cached.nav, cached.hunk_targets
end

local function nav_index_for_row(nav, target)
  for i, r in ipairs(nav) do
    if r == target then return i end
  end
  return nil
end

local function touch()
  last_activity = rex.time.now()
end

local function toggle_files(self)
  touch()
  local view = get_view(self)
  view.show_files = not view.show_files
  if view.show_files then
    view.show_worktrees = false
    view.show_history = false
  end
  self:redraw()
  get_view(self).range_anchor = nil
end

local function toggle_worktrees(self)
  touch()
  local st = get_block(self)
  local view = st.view
  view.show_worktrees = not view.show_worktrees
  if view.show_worktrees then
    view.show_files = false
    view.show_history = false
    local wts = (st.snapshot and st.snapshot.worktrees) or {}
    local sel = 1
    for i, wt in ipairs(wts) do
      if wt.current then
        sel = i
        break
      end
    end
    view.worktree_sel = sel
  end
  self:redraw()
  get_view(self).range_anchor = nil
end

local function apply_cwd(self, cwd)
  touch()
  local st = get_block(self)
  local view = st.view
  if st.snapshot and st.snapshot.root then
    st.views[st.snapshot.root] = {
      file_index = view.file_index,
      sel = view.sel,
      scroll = view.scroll,
      show_files = view.show_files,
    }
  end
  st.cwd_override = cwd
  self.state = self.state or {}
  self.state.cwd = cwd
  st.raw = nil
  st.last_error = nil
  st.snapshot = nil
  view.file_index = 1
  view.sel = 1
  view.scroll = 0
  view.show_files = false
  view.show_worktrees = false
  view.show_history = false
  view.mode = "changes"
  view.commit_sha = nil
  view.saved_changes = nil
  view.range_anchor = nil
  fetch(self)
  local root = st.snapshot and st.snapshot.root
  if root and st.views[root] then
    local saved = st.views[root]
    view.file_index = saved.file_index or 1
    view.sel = saved.sel or 1
    view.scroll = saved.scroll or 0
    view.show_files = saved.show_files or false
  end
  return root or cwd
end

local function switch_worktree(self)
  touch()
  local st = get_block(self)
  local view = st.view
  local wts = (st.snapshot and st.snapshot.worktrees) or {}
  local wt = wts[view.worktree_sel or 1]
  if not wt then
    return
  end
  apply_cwd(self, wt.path)
  self:redraw()
  get_view(self).range_anchor = nil
end

local function toggle_history(self)
  touch()
  local st = get_block(self)
  local view = st.view
  view.show_history = not view.show_history
  if view.show_history then
    view.show_files = false
    view.show_worktrees = false
    local commits = (st.snapshot and st.snapshot.commits) or {}
    local sel = 1
    if view.mode == "commit" and view.commit_sha then
      for i, c in ipairs(commits) do
        if c.sha == view.commit_sha then
          sel = i
          break
        end
      end
    end
    view.history_sel = sel
  end
  self:redraw()
  get_view(self).range_anchor = nil
end

local function switch_history(self)
  touch()
  local st = get_block(self)
  local view = st.view
  local commits = (st.snapshot and st.snapshot.commits) or {}
  local c = commits[view.history_sel or 1]
  if not c then
    return
  end
  if view.mode == "changes" then
    view.saved_changes = {
      file_index = view.file_index,
      sel = view.sel,
      scroll = view.scroll,
      show_files = view.show_files,
    }
  end
  view.mode = "commit"
  view.commit_sha = c.sha
  view.show_history = false
  view.show_files = false
  view.show_worktrees = false
  view.file_index = 1
  view.sel = 1
  view.scroll = 0
  st.snapshot = nil
  st.raw = nil
  fetch(self)
  self:redraw()
  get_view(self).range_anchor = nil
end

local function show_changes(self)
  touch()
  local st = get_block(self)
  local view = st.view
  if view.mode ~= "commit" and not view.show_history then
    return
  end
  view.mode = "changes"
  view.commit_sha = nil
  view.show_history = false
  view.show_files = false
  view.show_worktrees = false
  if view.saved_changes then
    view.file_index = view.saved_changes.file_index or 1
    view.sel = view.saved_changes.sel or 1
    view.scroll = view.saved_changes.scroll or 0
    view.show_files = view.saved_changes.show_files or false
  else
    view.file_index = 1
    view.sel = 1
    view.scroll = 0
  end
  view.saved_changes = nil
  st.snapshot = nil
  st.raw = nil
  fetch(self)
  self:redraw()
  get_view(self).range_anchor = nil
end

local function move_file(self, delta)
  touch()
  local st = get_block(self)
  if not st.snapshot or not st.snapshot.files or #st.snapshot.files == 0 then return end
  local view = st.view
  local n = #st.snapshot.files
  view.file_index = ((view.file_index - 1 + delta) % n) + 1
  view.sel = 1
  view.scroll = 0
  view.range_anchor = nil
  self:redraw()
end

local function move_row(self, delta)
  touch()
  local st = get_block(self)
  local v = st.view
  if v.show_history and st.snapshot and st.snapshot.commits and #st.snapshot.commits > 0 then
    local n = #st.snapshot.commits
    v.history_sel = ((v.history_sel - 1 + delta) % n) + 1
    self:redraw()
    return
  end
  if v.show_worktrees and st.snapshot and st.snapshot.worktrees and #st.snapshot.worktrees > 0 then
    local n = #st.snapshot.worktrees
    v.worktree_sel = ((v.worktree_sel - 1 + delta) % n) + 1
    self:redraw()
    return
  end
  if v.show_files and st.snapshot and st.snapshot.files and #st.snapshot.files > 0 then
    local n = #st.snapshot.files
    v.file_index = ((v.file_index - 1 + delta) % n) + 1
    v.sel = 1
    v.scroll = 0
    self:redraw()
    return
  end
  local view, _, _, nav = current_state(self)
  if #nav == 0 then return end
  view.sel = clamp(view.sel + delta, 1, #nav)
  self:redraw()
end

local function move_hunk(self, delta)
  touch()
  local view, _, _, nav, targets = current_state(self)
  if #nav == 0 or #targets == 0 then return end
  local current_row = nav[clamp(view.sel, 1, #nav)]
  local target = nil
  if delta > 0 then
    for _, t in ipairs(targets) do
      if t > current_row then target = t; break end
    end
    if not target then target = targets[1] end
  else
    for i = #targets, 1, -1 do
      if targets[i] < current_row then target = targets[i]; break end
    end
    if not target then target = targets[#targets] end
  end
  local idx = nav_index_for_row(nav, target)
  if idx then
    view.sel = idx
    self:redraw()
  end
end

local function current_row_index(self)
  local view, _, _, nav = current_state(self)
  if #nav == 0 then
    return nil
  end
  return nav[clamp(view.sel, 1, #nav)]
end

local function toggle_range(self)
  touch()
  local view, file, rows, nav = current_state(self)
  if not file or #nav == 0 then
    return
  end
  if view.range_anchor then
    view.range_anchor = nil
  else
    view.range_anchor = nav[clamp(view.sel, 1, #nav)]
  end
  self:redraw()
end

local function clear_range(self)
  local view = get_view(self)
  if view.range_anchor then
    view.range_anchor = nil
    self:redraw()
  end
end

local function save_comment(root, git_dir, comment)
  local payload = rex.json.encode({ root = root, git_dir = git_dir, comment = comment })
  local r, err = rex.exec({ "/usr/bin/python3", "-c", SAVE_PY }, { stdin = payload, timeout = 5 })
  if not r or not r.ok then
    local msg = (r and r.stderr) or err or "save failed"
    rex.log("im.sush.diff: save comment failed: " .. tostring(msg):sub(1, 160))
    return false
  end
  return true
end

local function add_comment(self)
  touch()
  local st = get_block(self)
  local view, file, rows, nav = current_state(self)
  if not file or #nav == 0 then return end
  local cursor_row_idx = nav[clamp(view.sel, 1, #nav)]
  local start_row, end_row
  local anchor = view.range_anchor
  if anchor and anchor ~= cursor_row_idx then
    local lo = math.min(anchor, cursor_row_idx)
    local hi = math.max(anchor, cursor_row_idx)
    for idx = lo, hi do
      local r = rows[idx]
      if r and r.side and r.line and r.kind ~= "comment" and r.kind ~= "hunk" and r.kind ~= "note" then
        if not start_row then start_row = r end
        end_row = r
      end
    end
    if not start_row or not end_row then
      start_row = rows[cursor_row_idx]
      end_row = start_row
    end
  else
    start_row = rows[cursor_row_idx]
    end_row = start_row
  end
  if not start_row or not start_row.side or not start_row.line then return end
  if not end_row or not end_row.line then end_row = start_row end
  local is_range = (start_row.line ~= end_row.line) or (start_row.side ~= end_row.side) or (start_row ~= end_row)
  local title
  if start_row.line ~= end_row.line then
    title = string.format("Comment on %s:%s-%s", file.path, tostring(start_row.line), tostring(end_row.line))
  else
    title = string.format("Comment on %s:%s", file.path, tostring(end_row.line))
  end
  local text, why = self:input{ title = title, placeholder = "Write a comment", confirm = "Save" }
  if not text or text == "" then return end
  local comment = {
    file = file.path,
    side = end_row.side,
    line = end_row.line,
    line_start = start_row.line,
    start_side = start_row.side,
    snippet = rex.text.truncate(tostring(start_row.text or ""), 120),
    text = text,
    created_at = os.time(),
  }
  if not is_range then
    comment.line_start = nil
    comment.start_side = nil
  end
  if save_comment(st.snapshot.root, st.snapshot.git_dir, comment) then
    st.snapshot.comments = st.snapshot.comments or {}
    st.snapshot.comments[#st.snapshot.comments + 1] = comment
    local entry = st.shared_key and shared_diff[st.shared_key]
    if entry and entry.data == st.snapshot then
      entry.raw = nil
      entry.generation = entry.generation + 1
      st.seen_generation = entry.generation
    end
    st.rows_cache = {}
    st.wrap_cache = nil
    view.range_anchor = nil
  end
  self:redraw()
end

local function truncate(str, width)
  if width <= 0 then return "" end
  str = tostring(str or "")
  local ok_w, w = pcall(rex.text.width, str)
  if not ok_w then
    w = #str
  end
  if w <= width then
    return str
  end
  if width <= 1 then
    local ok_c, cut = pcall(rex.text.truncate, str, width)
    if ok_c then return cut end
    return str:sub(1, 1)
  end
  local ok_c, cut = pcall(rex.text.truncate, str, width - 1)
  if not ok_c then
    return str:sub(1, width - 1) .. "…"
  end
  return cut .. "…"
end

local function wrap_text(text, width)
  if width <= 0 then
    return { "" }
  end
  if text == "" then
    return { "" }
  end
  local ok, wrapped = pcall(rex.text.wrap, text, width)
  if not ok or type(wrapped) ~= "table" or #wrapped == 0 then
    return { truncate(text, width) }
  end
  return wrapped
end

local function build_display_rows(rows, width)
  local items = {}
  local first = {}
  local last = {}
  for idx, row in ipairs(rows) do
    local prefix = ""
    local stylecolor = nil
    if row.kind == "hunk" then
      prefix = "  "
    elseif row.kind == "comment" then
      prefix = "      "
    elseif row.kind == "note" then
      prefix = "  "
    else
      prefix = string.format("  %4s %s ", tostring(row.line or ""), row.kind)
    end
    local pwidth = rex.text.width(prefix)
    local body_width = math.max(1, width - pwidth)
    local wrapped = wrap_text(tostring(row.text or ""), body_width)
    first[idx] = #items + 1
    for si, seg in ipairs(wrapped) do
      local text
      if si == 1 then
        text = prefix .. seg
      else
        text = string.rep(" ", pwidth) .. seg
      end
      items[#items + 1] = { row_idx = idx, kind = row.kind, text = text }
    end
    last[idx] = #items
  end
  return { items = items, first = first, last = last, width = width }
end

local function get_display_rows(st, rows, width)
  local cache = st.wrap_cache
  if cache and cache.width == width and cache.rows == rows then
    return cache
  end
  local display = build_display_rows(rows, width)
  display.rows = rows
  st.wrap_cache = display
  return display
end

local function short_usage_label(label)
  local l = tostring(label or "")
  if l == "Session" or l == "rolling" or l == "5h" then return "5h" end
  if l == "Weekly" then return "Wk" end
  if l == "Monthly" then return "Mo" end
  return l
end

local function format_usage_pct(pct)
  pct = tonumber(pct) or 0
  if math.abs(pct - math.floor(pct + 0.5)) < 0.05 then
    return string.format("%d%%", math.floor(pct + 0.5))
  end
  return string.format("%.1f%%", pct)
end

local function color_for(pct, status)
  if status == "rate-limited" or status == "critical" or pct >= 95 then
    return "red"
  elseif status == "warning" or pct >= 75 then
    return "bright_yellow"
  end
  return "bright_green"
end

local function countdown(epoch)
  if not epoch then
    return ""
  end
  local secs = epoch - os.time()
  if secs <= 0 then
    return "now"
  end
  local days = math.floor(secs / 86400)
  local hours = math.floor((secs % 86400) / 3600)
  local mins = math.floor((secs % 3600) / 60)
  if days > 0 then
    return string.format("%dd%dh", days, hours)
  elseif hours > 0 then
    return string.format("%dh%02dm", hours, mins)
  else
    return string.format("%dm", mins)
  end
end

local function pad_right(str, width)
  local w = rex.text.width(str)
  if w >= width then
    return str
  end
  return str .. string.rep(" ", width - w)
end

local PROVIDER_LABEL_WIDTH = 8
local METRIC_LABEL_WIDTH = 5

local function print_usage_row(area, y, name, name_color, provider, bar_width)
  if y > area.height then return end
  local x = 1
  x = area:print(x, y, style{ fg = name_color, bold = true }(pad_right(name, PROVIDER_LABEL_WIDTH)))
  x = area:print(x, y, " ")
  if not provider then
    area:print(x, y, style{ fg = "bright_black" }("loading…"))
    return
  end
  if not provider.ok then
    area:print(x, y, style{ fg = "red" }(truncate(tostring(provider.error or "error"), math.max(0, area.width - x + 1))))
    return
  end
  local limits = provider.limits or {}
  for i, item in ipairs(limits) do
    if i > 1 then
      x = area:print(x, y, style{ fg = "bright_black" }(" · "))
    end
    local pct = tonumber(item.percent) or 0
    local col = color_for(pct, item.status)
    local filled = math.floor(math.max(0, math.min(100, pct)) / 100 * bar_width + 0.5)
    local bar = string.rep("█", filled) .. string.rep("░", bar_width - filled)
    x = area:print(x, y, style{ fg = "white" }(pad_right(short_usage_label(item.label), METRIC_LABEL_WIDTH)))
    x = area:print(x, y, " ")
    x = area:print(x, y, style{ fg = col, bold = true }(bar))
    x = area:print(x, y, " ")
    x = area:print(x, y, style{ fg = col, bold = true }(format_usage_pct(pct)))
    local rt = countdown(item.resets_at)
    if rt ~= "" then
      x = area:print(x, y, style{ fg = "bright_black" }(" " .. rt))
    end
  end
end

rex.log("im.sush.diff plugin loaded")

rex.block_type{
  name = "im.sush.diff.review",
  title = "Diff Review",
  description = "Review changed files and line comments.",
  methods = {
    cwd = {
      description = "Return the repository root shown by this block.",
      args = {},
      run = function(self, args)
        local st = get_block(self)
        local cwd = (st.snapshot and st.snapshot.root) or st.cwd_override or (self.state and self.state.cwd) or (self.options and self.options.cwd) or ""
        return { cwd = cwd }
      end,
    },
    set_cwd = {
      description = "Show another repository or git worktree.",
      args = { cwd = "string" },
      run = function(self, args)
        local cwd = args and args.cwd
        if type(cwd) ~= "string" or cwd == "" then
          error("cwd is required")
        end
        return { cwd = apply_cwd(self, cwd) }
      end,
    },
    worktrees = {
      description = "List git worktrees for the current repository.",
      args = {},
      run = function(self, args)
        local st = get_block(self)
        return { worktrees = (st.snapshot and st.snapshot.worktrees) or {} }
      end,
    },
  },
  repeats = { "j", "k", "n", "p", "f", "F" },
  keys = {
    j = function(self) move_row(self, 1) end,
    k = function(self) move_row(self, -1) end,
    n = function(self) move_hunk(self, 1) end,
    p = function(self) move_hunk(self, -1) end,
    f = function(self) move_file(self, 1) end,
    F = function(self) move_file(self, -1) end,
    tab = function(self) toggle_files(self) end,
    l = function(self) toggle_files(self) end,
    w = function(self) toggle_worktrees(self) end,
    h = function(self) toggle_history(self) end,
    u = function(self) show_changes(self) end,
    enter = function(self)
      local v = get_view(self)
      if v.show_history then
        switch_history(self)
      elseif v.show_worktrees then
        switch_worktree(self)
      end
    end,
    c = function(self) add_comment(self) end,
    v = function(self) toggle_range(self) end,
    esc = function(self) clear_range(self) end,
    r = function(self)
      touch()
      fetch(self, true)
      fetch_usage(self, true)
      self:redraw()
    end,
    q = function(self)
      self:close()
    end,
  },
  draw = function(self, frame)
    local st = get_block(self)
    if not st.started then
      st.started = true
      local ok, err = pcall(function()
        if self.after then
          self:after(0, function()
            fetch(self)
            fetch_usage(self)
            self:redraw()
          end)
        end
        if self.every then
          self:every(2, function()
            if rex.time.now() - last_activity < 2.5 then
              return
            end
            local changed = fetch(self)
            if fetch_usage(self) then
              changed = true
            end
            if changed then
              self:redraw()
            end
          end)
        end
      end)
      if not ok then
        rex.log("im.sush.diff: timer setup failed: " .. tostring(err))
      end
    end

    local normal = style{}
    frame:fill(normal)

    local usage_area, rest
    if frame.height > 3 then
      usage_area, rest = frame:cut_top(3)
    else
      usage_area, rest = frame, frame
    end
    usage_area:fill(normal)
    if usage_area.height >= 1 then
      local bar_width = frame.width >= 120 and 8 or (frame.width >= 80 and 6 or 4)
      print_usage_row(usage_area, 1, "Claude", "cyan", st.usage and st.usage.claude, bar_width)
      if usage_area.height >= 2 then
        print_usage_row(usage_area, 2, "OpenCode", "magenta", st.usage and st.usage.opencode, bar_width)
      end
      if usage_area.height >= 3 then
        print_usage_row(usage_area, 3, "Codex", "bright_blue", st.usage and st.usage.codex, bar_width)
      end
    end

    if st.snapshot and st.snapshot.mode == "commit" and st.snapshot.commit then
      local c = st.snapshot.commit
      local lines = {}
      if c.body and c.body ~= "" then
        for line in (c.body .. "\n"):gmatch("(.-)\n") do
          line = line:gsub("%s+$", "")
          if line ~= "" then lines[#lines + 1] = line end
        end
      end
      if #lines == 0 then
        lines[1] = c.subject or ""
      end
      local info_h = 1 + math.min(#lines, 4)
      if rest.height > info_h + 1 then
        local info
        info, rest = rest:cut_top(info_h)
        info:fill(normal)
        local meta = string.format("commit %s · %s · %s", c.short or "", c.author or "", c.date or "")
        info:print(1, 1, style{ fg = "bright_black" }(truncate(meta, info.width)))
        for i = 1, math.min(#lines, info_h - 1) do
          local fields = i == 1 and { fg = "white", bold = true } or { fg = "bright_white" }
          info:print(1, 1 + i, style(fields)(truncate(lines[i], info.width)))
        end
      end
    end

    local body, footer
    if rest.height > 1 then
      body, footer = rest:cut_top(rest.height - 1)
    else
      body = rest
    end
    body:fill(normal)

    if not st.snapshot then
      body:print(1, 1, st.last_error and style{ fg = "red" }("Error: " .. st.last_error) or "Loading diff…")
    else
      local view = get_view(self)
      local files = st.snapshot.files or {}
      local empty_text = st.snapshot.mode == "commit" and "No changes in this commit." or "Working tree is clean."
      if #files == 0 and not view.show_worktrees and not view.show_history then
        body:print(1, 1, style{ fg = "bright_black" }(empty_text))
      else
        local left, right = body, body
        if (view.show_files or view.show_worktrees or view.show_history) and frame.width >= 68 and body.width >= 50 then
          local left_width = clamp(math.floor(body.width * 0.28), 22, 34)
          left, right = body:cut_left(left_width)
        end
        if left ~= right then
          left:fill(normal)
          local h = left.height
          local y = 1
          if view.show_history then
            local commits = (st.snapshot and st.snapshot.commits) or {}
            local n = #commits
            if n == 0 then
              left:print(1, 1, style{ fg = "bright_black" }("No commits"))
            else
              local sel = clamp(view.history_sel or 1, 1, n)
              local start = clamp(sel - math.floor(h / 2), 1, math.max(1, n - h + 1))
              for i = start, n do
                if y > h then break end
                local c = commits[i]
                local selected = (i == sel)
                local mark = selected and "▸" or " "
                local line = string.format("%s %s %s", mark, c.short or "", c.subject or "")
                local fields = { fg = selected and "white" or "bright_white" }
                if selected then
                  fields.bold = true
                  fields.reverse = true
                end
                left:print(1, y, style(fields)(truncate(line, left.width)))
                y = y + 1
              end
            end
          elseif view.show_worktrees then
            local wts = (st.snapshot and st.snapshot.worktrees) or {}
            local n = #wts
            if n == 0 then
              left:print(1, 1, style{ fg = "bright_black" }("No worktrees"))
            else
              local sel = clamp(view.worktree_sel or 1, 1, n)
              local start = clamp(sel - math.floor(h / 2), 1, math.max(1, n - h + 1))
              for i = start, n do
                if y > h then break end
                local wt = wts[i]
                local selected = (i == sel)
                local base = (wt.path:gsub("/+$", ""):match("([^/]+)$")) or wt.path
                local mark = selected and "▸" or " "
                local cur = wt.current and "●" or " "
                local branch = (wt.branch and wt.branch ~= "" and (" " .. wt.branch)) or ""
                local line = string.format("%s %s %s%s", mark, cur, base, branch)
                local fields = { fg = selected and "white" or (wt.current and "bright_green" or "bright_white") }
                if selected then
                  fields.bold = true
                  fields.reverse = true
                end
                left:print(1, y, style(fields)(truncate(line, left.width)))
                y = y + 1
              end
            end
          else
            local counts = file_comment_counts(st)
            local n = #files
            local start = clamp(view.file_index - math.floor(h / 2), 1, math.max(1, n - h + 1))
            for i = start, n do
              if y > h then break end
              local f = files[i]
              local selected = (i == view.file_index)
              local ccount = counts[f.path] or 0
              local mark = selected and "▸" or " "
              local note = ccount > 0 and (" ●" .. ccount) or ""
              local line = string.format("%s %s %s%s", mark, f.status, f.path, note)
              local fields = { fg = selected and "white" or (f.status == "?" and "bright_green" or (f.status == "D" and "bright_red" or "bright_yellow")) }
              if selected then
                fields.bold = true
                fields.reverse = true
              end
              left:print(1, y, style(fields)(truncate(line, left.width)))
              y = y + 1
            end
          end
        end

        local _, file, rows, nav, hunk_targets = current_state(self)
        if file then
          local dhead, diffarea = right, right
          if right.height > 1 then
            dhead, diffarea = right:cut_top(1)
          end
          dhead:fill(normal)
          local hi = 1
          local target_row = #nav > 0 and nav[clamp(view.sel, 1, #nav)] or 0
          for i, t in ipairs(hunk_targets) do
            if t <= target_row then hi = i end
          end
          local fsummary = string.format("[%d/%d] %s %s  +%d -%d  hunk %d/%d", view.file_index, #files, file.status, file.path, file.additions or 0, file.deletions or 0, hi, math.max(1, #(file.hunks or {})))
          dhead:print(1, 1, style{ fg = "white", bold = true }(truncate(fsummary, dhead.width)))
          diffarea:fill(normal)

          local visible = math.max(0, diffarea.height)
          local selected_row = #nav > 0 and nav[clamp(view.sel, 1, #nav)] or 1
          if visible > 0 then
            local display = get_display_rows(st, rows, diffarea.width)
            local items = display.items
            local range_lo, range_hi = nil, nil
            if view.range_anchor then
              range_lo = math.min(view.range_anchor, selected_row)
              range_hi = math.max(view.range_anchor, selected_row)
            end
            local sel_first = display.first[selected_row] or 1
            local sel_last = display.last[selected_row] or sel_first
            if sel_first < view.scroll + 1 then
              view.scroll = sel_first - 1
            end
            if sel_last > view.scroll + visible then
              view.scroll = sel_last - visible
            end
            view.scroll = clamp(view.scroll, 0, math.max(0, #items - visible))
            local y = 1
            for d = view.scroll + 1, math.min(#items, view.scroll + visible) do
              local item = items[d]
              local row_idx = item.row_idx
              local is_first_line = (display.first[row_idx] == d)
              local is_cursor = (row_idx == selected_row)
              local in_range = range_lo and row_idx >= range_lo and row_idx <= range_hi
              local text = item.text
              if item.kind == "hunk" then
                diffarea:print(1, y, style{ fg = "cyan", bold = true }(truncate(text, diffarea.width)))
              elseif item.kind == "comment" then
                diffarea:print(1, y, style{ fg = "bright_yellow" }(truncate(text, diffarea.width)))
              elseif item.kind == "note" then
                diffarea:print(1, y, style{ fg = "bright_black" }(truncate(text, diffarea.width)))
              else
                local color = item.kind == "+" and "bright_green" or (item.kind == "-" and "bright_red" or nil)
                if is_cursor and is_first_line then
                  -- replace the two-cell indent with the selection marker
                  text = "›" .. text:sub(2)
                end
                local fields = { bold = is_cursor }
                if color then fields.fg = color end
                if is_cursor or in_range then fields.reverse = true end
                diffarea:print(1, y, style(fields)(truncate(text, diffarea.width)))
              end
              y = y + 1
            end
          end
        else
          right:print(1, 1, style{ fg = "bright_black" }(empty_text))
        end
      end
    end

    if footer then
      footer:fill(style{ fg = "bright_black" })
      local v = get_view(self)
      if v.show_history then
        footer:hints{
          { key = "j", label = "Down" },
          { key = "k", label = "Up" },
          { key = "Enter", label = "Open commit" },
          { key = "h", label = "Close" },
          { key = "u", label = "Changes" },
          { key = "q", label = "Quit" },
        }
      elseif v.show_worktrees then
        footer:hints{
          { key = "j", label = "Down" },
          { key = "k", label = "Up" },
          { key = "Enter", label = "Switch" },
          { key = "w", label = "Close" },
          { key = "q", label = "Quit" },
        }
      elseif v.show_files then
        footer:hints{
          { key = "j", label = "File down" },
          { key = "k", label = "File up" },
          { key = "f", label = "Next" },
          { key = "F", label = "Prev" },
          { key = "Tab", label = "Close files" },
          { key = "w", label = "Worktrees" },
          { key = "q", label = "Quit" },
        }
      elseif st.snapshot and st.snapshot.mode == "commit" then
        if v.range_anchor then
          footer:hints{
            { key = "c", label = "Comment range" },
            { key = "v", label = "Clear range" },
            { key = "esc", label = "Cancel" },
          }
        else
          footer:hints{
            { key = "u", label = "Changes" },
            { key = "h", label = "History" },
            { key = "f", label = "Next" },
            { key = "F", label = "Prev" },
            { key = "n", label = "Hunk" },
            { key = "v", label = "Range" },
            { key = "c", label = "Comment" },
            { key = "Tab", label = "Files" },
            { key = "r", label = "Refresh" },
            { key = "q", label = "Quit" },
          }
        end
      else
        if v.range_anchor then
          footer:hints{
            { key = "c", label = "Comment range" },
            { key = "v", label = "Clear range" },
            { key = "esc", label = "Cancel" },
          }
        else
          footer:hints{
            { key = "f", label = "Next" },
            { key = "F", label = "Prev" },
            { key = "n", label = "Hunk" },
            { key = "v", label = "Range" },
            { key = "c", label = "Comment" },
            { key = "Tab", label = "Files" },
            { key = "w", label = "Worktrees" },
            { key = "h", label = "History" },
            { key = "r", label = "Refresh" },
            { key = "q", label = "Quit" },
          }
        end
      end
      local updated = nil
      if st.snapshot and st.snapshot.updated then updated = st.snapshot.updated end
      if st.usage and st.usage.updated and (not updated or st.usage.updated > updated) then updated = st.usage.updated end
      if updated and frame.width >= 70 then
        footer:print_right(1, os.date("%H:%M:%S", updated))
      end
    end
  end,
}
