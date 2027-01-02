#!/usr/bin/python3
"""Manage Rex sessions tied to linked git worktrees.

Commands:
  start [cwd] [ref] [--pin]        Ensure a worktree session and register ref
  end [cwd] [ref] [--final]        Remove a ref; kill the session when last one ends
  pin <worktree> / unpin <worktree>
  create <name> [options] [-- cmd...]
  remove <name> [--force]
  list [--json]

Hooks call `start`/`end` with `--hook` to stay silent on errors and exit 0.
"""
import argparse
import contextlib
import fcntl
import json
import os
import shutil
import subprocess
import sys
import time

PIN_REF = "__pinned__"
LOG_PATH = os.path.expanduser("~/.cache/rex-blocks/worktree-session.log")


class ToolError(Exception):
    pass


def log(message):
    try:
        os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
        stamp = time.strftime("%Y-%m-%d %H:%M:%S")
        line = " ".join(str(message).splitlines())
        with open(LOG_PATH, "a", encoding="utf-8") as fh:
            fh.write(f"{stamp} {line}\n")
    except Exception:
        pass


def run(cmd, cwd=None, timeout=15, env=None, input_text=None):
    try:
        return subprocess.run(
            cmd,
            cwd=cwd,
            capture_output=True,
            timeout=timeout,
            env=env,
            input=input_text,
            text=True,
        )
    except Exception:
        return None


def git_raw(root, *args):
    r = run(["git", "-C", root, *args], timeout=15)
    if r is None:
        return "", 1
    return r.stdout or "", r.returncode


def find_rex():
    exe = os.environ.get("REX_BIN")
    if exe and os.path.exists(exe):
        return exe
    candidates = []
    bin_dir = os.environ.get("REX_BIN_DIR")
    if bin_dir:
        candidates.append(os.path.join(bin_dir, "rex"))
    candidates.append(
        os.path.expanduser(
            "~/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
        )
    )
    for cand in candidates:
        if os.path.exists(cand):
            return cand
    return shutil.which("rex")


def require_rex():
    rex = find_rex()
    if not rex:
        raise ToolError("rex executable not found")
    return rex


def absolute_git_dir(root):
    out, rc = git_raw(root, "rev-parse", "--absolute-git-dir")
    if rc == 0 and out.strip():
        return out.strip()
    return os.path.join(root, ".git")


def is_linked_worktree(root):
    gd = absolute_git_dir(root)
    common_out, rc = git_raw(root, "rev-parse", "--git-common-dir")
    if rc != 0:
        return False
    common = common_out.strip()
    if not common:
        return False
    if not os.path.isabs(common):
        common = os.path.join(root, common)
    return os.path.realpath(gd) != os.path.realpath(common)


def worktree_list(root):
    out, rc = git_raw(root, "worktree", "list", "--porcelain")
    if rc != 0:
        return []
    items = []
    cur = {}
    for line in out.splitlines():
        if line.startswith("worktree "):
            if cur.get("path"):
                items.append(cur)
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
                items.append(cur)
                cur = {}
    if cur.get("path"):
        items.append(cur)
    return items


def main_root_of(root):
    items = worktree_list(root)
    return items[0]["path"] if items else root


def current_root(cwd=None):
    r = run(["git", "-C", cwd or os.getcwd(), "rev-parse", "--show-toplevel"], timeout=10)
    if r is None or r.returncode != 0:
        return None
    return (r.stdout or "").strip() or None


def resolve_worktree(repo_root, target):
    target_expanded = os.path.abspath(os.path.expanduser(target))
    items = worktree_list(repo_root)
    for wt in items:
        if os.path.realpath(wt["path"]) == os.path.realpath(target_expanded):
            return wt
    for wt in items:
        if os.path.basename(wt["path"].rstrip("/")) == target:
            return wt
    raise ToolError(f"worktree not found: {target}")


def repo_root_from_arg(repo_arg=None):
    root = current_root(repo_arg)
    if not root:
        raise ToolError("not in a git repository")
    return main_root_of(root)


@contextlib.contextmanager
def state_lock(git_dir):
    os.makedirs(git_dir, exist_ok=True)
    path = os.path.join(git_dir, "rex-session.lock")
    with open(path, "a+", encoding="utf-8") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


def read_refs(git_dir):
    path = os.path.join(git_dir, "rex-session-refs")
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, list):
            return [str(x) for x in data if x]
    except Exception:
        pass
    return []


def write_refs(git_dir, refs):
    path = os.path.join(git_dir, "rex-session-refs")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(refs, fh)
    os.replace(tmp, path)


def read_sid(git_dir):
    path = os.path.join(git_dir, "rex-session-id")
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read().strip() or None
    except OSError:
        return None


def write_sid(git_dir, sid):
    with open(os.path.join(git_dir, "rex-session-id"), "w", encoding="utf-8") as fh:
        fh.write(sid)


def read_text_file(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return None


def watcher_pid_path(git_dir):
    return os.path.join(git_dir, "rex-session-watcher")


def session_view(rex, sid):
    r = run([rex, "api", "call", "session.view", json.dumps({"session_id": sid})], timeout=10)
    if r is None or r.returncode != 0:
        return None
    try:
        return json.loads(r.stdout or "{}")
    except Exception:
        return None


def session_status(rex, sid):
    """Return (exists, has_windows)."""
    view = session_view(rex, sid)
    if view is None:
        return False, False
    return True, bool(view.get("windows"))


def kill_session(rex, sid):
    if not sid:
        return
    run([rex, "kill", sid], timeout=15)


def cleanup_session_state(git_dir, keep_base=True):
    for name in (
        "rex-session-id",
        "rex-session-refs",
        "rex-session-watcher",
        "rex-diff-review-last",
    ):
        try:
            os.remove(os.path.join(git_dir, name))
        except OSError:
            pass


def watcher_alive(git_dir):
    pid = read_text_file(watcher_pid_path(git_dir))
    if not pid:
        return False
    try:
        pidn = int(pid)
    except Exception:
        return False
    if pidn <= 1:
        return False
    try:
        os.kill(pidn, 0)
        return True
    except OSError:
        return False


def ensure_watcher(rex, sid, git_dir):
    if watcher_alive(git_dir):
        return
    try:
        script = os.path.abspath(__file__)
        env = os.environ.copy()
        env["REX_BIN"] = rex
        child = subprocess.Popen(
            ["/usr/bin/python3", script, "_watch", sid, git_dir],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            env=env,
        )
        with open(watcher_pid_path(git_dir), "w", encoding="utf-8") as fh:
            fh.write(str(child.pid))
    except Exception as exc:
        log(f"watcher start failed: {exc}")


def watch_session(rex, sid, git_dir):
    pid_path = watcher_pid_path(git_dir)
    my_pid = str(os.getpid())
    try:
        while True:
            time.sleep(2)
            r = run([rex, "api", "call", "session.view", json.dumps({"session_id": sid})], timeout=5)
            if r is None or r.returncode != 0:
                return
            try:
                data = json.loads(r.stdout or "{}")
            except Exception:
                return
            if data.get("windows"):
                continue
            kill_session(rex, sid)
            try:
                with state_lock(git_dir):
                    cleanup_session_state(git_dir)
            except Exception:
                pass
            return
    finally:
        try:
            if read_text_file(pid_path) == my_pid:
                os.remove(pid_path)
        except OSError:
            pass


def parent_session_id(rex):
    block = os.environ.get("REX_BLOCK")
    if not block:
        return None
    r = run([rex, "block", "inspect", block, "--json"], timeout=10)
    if r is None or r.returncode != 0:
        return None
    try:
        data = json.loads(r.stdout or "{}")
        return data.get("session_id")
    except Exception:
        return None


def session_list(rex):
    r = run([rex, "session", "ls", "--json"], timeout=10)
    if r is None or r.returncode != 0:
        return []
    try:
        data = json.loads(r.stdout or "{}")
        return data.get("sessions") or []
    except Exception:
        return []


def arrange_group(rex, root, sid):
    parent = parent_session_id(rex)
    main_root = main_root_of(root)
    repo = os.path.basename(main_root.rstrip("/")) or "repo"
    sessions = session_list(rex)
    if not sessions:
        return

    def in_group(s):
        label = s.get("label") or ""
        return (
            s.get("session_id") == parent
            or label == repo
            or label.startswith(repo + "@")
        )

    ids = [s.get("session_id") for s in sessions]
    if sid not in ids:
        return
    group = [s.get("session_id") for s in sessions if in_group(s)]
    if sid not in group:
        group.append(sid)
    if parent and parent in group:
        order = [parent] + [x for x in group if x != parent]
    else:
        order = group
    if not order:
        return
    anchor = order[0]
    for item in order[1:]:
        if not item or item == anchor:
            continue
        run([rex, "session", "move", item, "--after", anchor], timeout=10)
        anchor = item


def initial_window(root, command=None, window_label=None, block_label=None):
    options = {"cwd": root}
    if command:
        options["command"] = list(command)
    block = {"flavor": "com.superlogical.terminal.shell", "options": options}
    if block_label:
        block["label"] = block_label
    window = {"layout": {"block": block}}
    if window_label:
        window["window_label"] = window_label
    return [window]


def api_create_session(rex, label, initial_windows=None):
    payload = {"label": label}
    if initial_windows:
        payload["initial_windows"] = initial_windows
    r = run([rex, "api", "call", "session.create", json.dumps(payload)], timeout=25)
    if r is None:
        raise ToolError("failed to run rex api call session.create")
    if r.returncode != 0:
        msg = (r.stderr or r.stdout or "session.create failed").strip()
        raise ToolError(msg[:300])
    try:
        data = json.loads(r.stdout or "{}")
    except Exception:
        raise ToolError("invalid session.create response")
    sid = data.get("session_id")
    if not sid:
        raise ToolError("session.create returned no session_id")
    windows = data.get("initial_windows") or []
    window_id = windows[0].get("window_id") if windows else None
    block_ids = windows[0].get("block_ids") if windows else []
    block_id = block_ids[0] if block_ids else None
    return sid, window_id, block_id


def worktree_label(root):
    main_root = main_root_of(root)
    repo = os.path.basename(main_root.rstrip("/")) or "repo"
    wt = os.path.basename(root.rstrip("/")) or repo
    return f"{repo}@{wt}" if wt != repo else repo


def ensure_session(rex, root, git_dir, pin=False, command=None, window_label=None, block_label=None,
                   refresh_windows=False):
    """Return (sid, window_id, block_id, created). Caller should hold state_lock."""
    sid = read_sid(git_dir)
    if sid:
        exists, has_windows = session_status(rex, sid)
        if exists and has_windows:
            if pin:
                refs = read_refs(git_dir)
                if PIN_REF not in refs:
                    refs.append(PIN_REF)
                    write_refs(git_dir, refs)
            ensure_watcher(rex, sid, git_dir)
            return sid, None, None, False
        if exists:
            kill_session(rex, sid)
        cleanup_session_state(git_dir)
        sid = None
    label = worktree_label(root)
    windows = initial_window(root, command=command, window_label=window_label, block_label=block_label)
    sid, window_id, block_id = api_create_session(rex, label, windows)
    write_sid(git_dir, sid)
    refs = [PIN_REF] if pin else []
    write_refs(git_dir, refs)
    ensure_watcher(rex, sid, git_dir)
    return sid, window_id, block_id, True


def do_start(cwd, ref, pin, rex, hook_mode):
    root = current_root(cwd)
    if not root or not is_linked_worktree(root):
        return None
    git_dir = absolute_git_dir(root)
    with state_lock(git_dir):
        sid, _, _, _ = ensure_session(rex, root, git_dir, pin=pin)
        refs = read_refs(git_dir)
        if ref and ref not in refs:
            refs.append(ref)
            write_refs(git_dir, refs)
        if pin and PIN_REF not in refs:
            refs.append(PIN_REF)
            write_refs(git_dir, refs)
    arrange_group(rex, root, sid)
    return {"session_id": sid, "path": root}


def do_end(cwd, ref, final, rex):
    root = current_root(cwd)
    if not root or not is_linked_worktree(root):
        return {"closed": False, "reason": "not a worktree"}
    git_dir = absolute_git_dir(root)
    closed = False
    with state_lock(git_dir):
        sid = read_sid(git_dir)
        if not sid:
            return {"closed": False, "reason": "no session"}
        refs = read_refs(git_dir)
        if not ref or ref not in refs:
            return {"closed": False, "reason": "unknown ref"}
        inside = parent_session_id(rex) == sid
        if inside and not final:
            return {"closed": False, "reason": "agent running inside session"}
        refs = [x for x in refs if x != ref]
        write_refs(git_dir, refs)
        pinned = PIN_REF in refs
        if not refs and not pinned:
            kill_session(rex, sid)
            cleanup_session_state(git_dir)
            closed = True
        elif not refs and pinned:
            pass
    return {"closed": closed, "session_id": sid}


def resolve_cwd_and_ref(args, stdin_data):
    cwd = args.cwd
    ref = args.ref
    if not cwd:
        cwd = (stdin_data or {}).get("cwd")
    if not ref:
        ref = (stdin_data or {}).get("session_id")
    if not cwd:
        cwd = os.getcwd()
    return cwd, ref


def do_pin(rex, repo, target, pin):
    wt = resolve_worktree(repo, target)
    git_dir = absolute_git_dir(wt["path"])
    with state_lock(git_dir):
        sid = read_sid(git_dir)
        if not sid:
            raise ToolError(f"no rex session recorded for worktree {wt['path']}")
        refs = read_refs(git_dir)
        changed = False
        if pin:
            if PIN_REF not in refs:
                refs.append(PIN_REF)
                changed = True
        else:
            if PIN_REF in refs:
                refs = [x for x in refs if x != PIN_REF]
                changed = True
        if changed:
            write_refs(git_dir, refs)
    return {"path": wt["path"], "branch": wt.get("branch", ""), "session_id": sid, "pinned": pin, "refs": [x for x in refs if x != PIN_REF]}


def do_create(rex, args, command):
    cwd_root = current_root(os.getcwd())
    repo = main_root_of(cwd_root) if cwd_root else None
    if args.repo:
        r = current_root(args.repo)
        if not r:
            raise ToolError(f"not a git repository: {args.repo}")
        repo = main_root_of(r)
    if not repo:
        raise ToolError("not in a git repository (use --repo)")
    name = args.name
    if not name or "/" in name or name in (".", ".."):
        raise ToolError("invalid worktree name")
    path = args.path or os.path.join(repo, ".claude", "worktrees", name)
    path = os.path.abspath(os.path.expanduser(path))
    branch = args.branch or name
    base = args.base

    existing = worktree_list(repo)
    if any(os.path.realpath(wt["path"]) == os.path.realpath(path) for wt in existing):
        raise ToolError(f"worktree already exists: {path}")
    if os.path.exists(path):
        raise ToolError(f"path already exists: {path}")

    branch_exists = git_raw(repo, "show-ref", "--verify", "--quiet", f"refs/heads/{branch}")[1] == 0
    if branch_exists:
        r = run(["git", "-C", repo, "worktree", "add", path, branch], timeout=60)
        created_branch = False
    else:
        base_ref = base or "HEAD"
        br, brc = git_raw(repo, "rev-parse", "--verify", f"{base_ref}^{{commit}}")
        if brc != 0:
            raise ToolError(f"base not found: {base_ref}")
        r = run(["git", "-C", repo, "worktree", "add", "-b", branch, path, base_ref], timeout=60)
        created_branch = True
    if r is None or r.returncode != 0:
        msg = (r.stderr or r.stdout or "git worktree add failed").strip()
        raise ToolError(msg[:400])

    wt_root = path
    git_dir = absolute_git_dir(wt_root)
    try:
        base_commit = base
        if not base_commit:
            if branch_exists:
                # Use main HEAD as fallback baseline.
                base_commit = git_raw(repo, "rev-parse", "HEAD")[0].strip()
            else:
                base_commit = git_raw(repo, "rev-parse", "HEAD")[0].strip()
        resolved_base, rc = git_raw(wt_root, "rev-parse", "--verify", f"{base_commit}^{{commit}}" if base_commit else "HEAD")
        resolved = resolved_base.strip() if rc == 0 and resolved_base.strip() else None
        if resolved:
            with open(os.path.join(git_dir, "rex-base"), "w", encoding="utf-8") as fh:
                fh.write(resolved)
        # Set upstream when base names a remote-tracking branch
        if base and created_branch:
            check, check_rc = git_raw(wt_root, "rev-parse", "--verify", f"refs/remotes/{base}")
            if check_rc == 0:
                run(["git", "-C", wt_root, "branch", "--set-upstream-to", base, branch], timeout=10)

        pin = not args.no_pin
        with state_lock(git_dir):
            sid, window_id, block_id, created = ensure_session(
                rex, wt_root, git_dir, pin=pin,
                command=command or None,
                window_label=name,
                block_label=name,
            )
        arrange_group(rex, wt_root, sid)
        return {
            "path": wt_root,
            "branch": branch,
            "base": resolved,
            "session_id": sid,
            "window_id": window_id,
            "block_id": block_id,
            "pinned": pin,
        }
    except Exception:
        # rollback newly added worktree on failure
        try:
            run(["git", "-C", repo, "worktree", "remove", "--force", wt_root], timeout=30)
            if created_branch:
                run(["git", "-C", repo, "branch", "-D", branch], timeout=10)
        except Exception:
            pass
        raise


def do_remove(rex, args):
    cwd_root = current_root(os.getcwd())
    repo = main_root_of(cwd_root) if cwd_root else None
    if args.repo:
        r = current_root(args.repo)
        if not r:
            raise ToolError(f"not a git repository: {args.repo}")
        repo = main_root_of(r)
    if not repo:
        raise ToolError("not in a git repository (use --repo)")
    wt = resolve_worktree(repo, args.name)
    wt_root = wt["path"]
    if os.path.realpath(wt_root) == os.path.realpath(repo):
        raise ToolError("refusing to remove the main worktree")
    git_dir = absolute_git_dir(wt_root)

    if not args.force:
        status_out, _ = git_raw(wt_root, "status", "--porcelain=v1", "-uall")
        if status_out.strip():
            lines = "\n".join(status_out.strip().splitlines()[:20])
            raise ToolError(f"worktree has uncommitted changes:\n{lines}")

        range_spec = None
        up_out, up_rc = git_raw(wt_root, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")
        if up_rc == 0 and up_out.strip():
            range_spec = "@{u}..HEAD"
        else:
            base = read_text_file(os.path.join(git_dir, "rex-base"))
            if base:
                range_spec = f"{base}..HEAD"
            else:
                main_head, mrc = git_raw(repo, "rev-parse", "--verify", "HEAD")
                if mrc == 0 and main_head.strip():
                    range_spec = f"{main_head.strip()}..HEAD"
        if range_spec:
            log_out, log_rc = git_raw(wt_root, "log", "--oneline", range_spec)
            if log_rc == 0 and log_out.strip():
                lines = "\n".join(log_out.strip().splitlines()[:20])
                raise ToolError(f"worktree has unpushed commits:\n{lines}")

    sid = read_sid(git_dir)
    if sid:
        kill_session(rex, sid)
    cleanup_session_state(git_dir)

    branch = wt.get("branch") or git_raw(wt_root, "branch", "--show-current")[0].strip()
    rm = run(["git", "-C", repo, "worktree", "remove", wt_root] + (["--force"] if args.force else []), timeout=30)
    if rm is None or rm.returncode != 0:
        msg = (rm.stderr or rm.stdout or "git worktree remove failed").strip() if rm else "git worktree remove failed"
        raise ToolError(msg[:400])
    if args.delete_branch and branch:
        run(["git", "-C", repo, "branch", "-D", branch], timeout=10)
    try:
        cleanup_session_state(git_dir)
    except OSError:
        pass
    return {"removed": True, "path": wt_root, "branch": branch, "session_id": sid}


def do_list(rex, repo):
    rows = []
    for wt in worktree_list(repo):
        git_dir = absolute_git_dir(wt["path"])
        sid = read_sid(git_dir)
        refs = read_refs(git_dir)
        pinned = PIN_REF in refs
        agent_refs = [x for x in refs if x != PIN_REF]
        exists, has_windows = session_status(rex, sid) if sid else (False, False)
        rows.append({
            "name": os.path.basename(wt["path"].rstrip("/")),
            "path": wt["path"],
            "branch": wt.get("branch", ""),
            "main": os.path.realpath(wt["path"]) == os.path.realpath(repo),
            "session_id": sid,
            "session_alive": exists,
            "session_has_windows": has_windows,
            "pinned": pinned,
            "refs": agent_refs,
        })
    return rows


def print_parser():
    return (
        "usage:\n"
        "  worktree-session.py [--hook] start [cwd] [ref] [--pin]\n"
        "  worktree-session.py [--hook] end [cwd] [ref] [--final]\n"
        "  worktree-session.py pin <worktree> | unpin <worktree>\n"
        "  worktree-session.py create <name> [--branch B] [--base REF] [--path P] [--repo DIR] [--no-pin] [-- command...]\n"
        "  worktree-session.py remove <name> [--repo DIR] [--force] [--delete-branch]\n"
        "  worktree-session.py list [--repo DIR] [--json]\n"
    )


def parse_args(argv):
    parser = argparse.ArgumentParser(add_help=True, usage=print_parser())
    sub = parser.add_subparsers(dest="command")

    p_start = sub.add_parser("start")
    p_start.add_argument("cwd", nargs="?")
    p_start.add_argument("ref", nargs="?")
    p_start.add_argument("--pin", action="store_true")

    p_end = sub.add_parser("end")
    p_end.add_argument("cwd", nargs="?")
    p_end.add_argument("ref", nargs="?")
    p_end.add_argument("--final", action="store_true")

    p_pin = sub.add_parser("pin")
    p_pin.add_argument("target")
    p_pin.add_argument("--repo")

    p_unpin = sub.add_parser("unpin")
    p_unpin.add_argument("target")
    p_unpin.add_argument("--repo")

    p_create = sub.add_parser("create")
    p_create.add_argument("name")
    p_create.add_argument("--branch")
    p_create.add_argument("--base")
    p_create.add_argument("--path")
    p_create.add_argument("--repo")
    p_create.add_argument("--no-pin", action="store_true")

    p_remove = sub.add_parser("remove")
    p_remove.add_argument("name")
    p_remove.add_argument("--repo")
    p_remove.add_argument("--force", action="store_true")
    p_remove.add_argument("--delete-branch", action="store_true")

    p_list = sub.add_parser("list")
    p_list.add_argument("--repo")
    p_list.add_argument("--json", action="store_true")

    return parser.parse_args(argv)


def main(argv):
    hook_mode = False
    if argv and argv[0] == "--hook":
        hook_mode = True
        argv = argv[1:]
    argv = [a for a in argv if a != "--hook"]
    if not argv:
        print(print_parser(), file=sys.stderr)
        return 2 if not hook_mode else 0

    action = argv[0]
    rest = argv[1:]

    if action == "_watch":
        if len(rest) < 2:
            return 0
        rex = find_rex()
        if not rex:
            return 0
        watch_session(rex, rest[0], rest[1])
        return 0

    command = []
    if action == "create" and "--" in rest:
        idx = rest.index("--")
        command = rest[idx + 1:]
        rest = rest[:idx]

    try:
        args = parse_args([action] + rest)
    except SystemExit as exc:
        return 0 if hook_mode else (exc.code or 2)

    try:
        rex = require_rex()
        if action == "start":
            stdin_data = None
            if not args.cwd or not args.ref:
                try:
                    if not sys.stdin.isatty():
                        raw = sys.stdin.read()
                        if raw.strip():
                            stdin_data = json.loads(raw)
                except Exception:
                    stdin_data = None
            cwd, ref = resolve_cwd_and_ref(args, stdin_data)
            result = do_start(cwd, ref, args.pin, rex, hook_mode)
            if result and not hook_mode:
                print(json.dumps(result))
            return 0

        if action == "end":
            stdin_data = None
            if not args.cwd or not args.ref:
                try:
                    if not sys.stdin.isatty():
                        raw = sys.stdin.read()
                        if raw.strip():
                            stdin_data = json.loads(raw)
                except Exception:
                    stdin_data = None
            cwd, ref = resolve_cwd_and_ref(args, stdin_data)
            result = do_end(cwd, ref, args.final, rex)
            if result and not hook_mode and result.get("closed") is not None:
                # Manual end: show what happened
                print(json.dumps(result))
            return 0

        if action in ("pin", "unpin"):
            repo = repo_root_from_arg(getattr(args, "repo", None))
            result = do_pin(rex, repo, args.target, action == "pin")
            print(json.dumps(result))
            return 0

        if action == "create":
            result = do_create(rex, args, command)
            print(json.dumps(result))
            return 0

        if action == "remove":
            result = do_remove(rex, args)
            print(json.dumps(result))
            return 0

        if action == "list":
            repo = repo_root_from_arg(getattr(args, "repo", None))
            rows = do_list(rex, repo)
            if args.json:
                print(json.dumps(rows))
            else:
                if not rows:
                    print("no worktrees")
                else:
                    print(f"{'NAME':24} {'BRANCH':24} {'SESSION':10} {'PIN':4} REFS")
                    for row in rows:
                        name = row["name"] + ("*" if row["main"] else "")
                        status = "alive" if row["session_alive"] else ("empty" if row["session_id"] else "-")
                        if row["session_alive"] and not row["session_has_windows"]:
                            status = "empty"
                        refs = ",".join(row["refs"])
                        print(f"{name:24} {row['branch'][:24]:24} {status:10} {'yes' if row['pinned'] else 'no':4} {refs}")
            return 0

        raise ToolError(f"unknown command: {action}")
    except ToolError as exc:
        log(f"{action}: {exc}")
        if not hook_mode:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        return 0
    except Exception as exc:
        log(f"{action}: unexpected {type(exc).__name__}: {exc}")
        if not hook_mode:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
