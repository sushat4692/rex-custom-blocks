#!/usr/bin/python3
"""Create/reuse a dedicated Rex session for a linked git worktree.

Use from agent lifecycle hooks:
  worktree-session.py start [cwd] [ref]
  worktree-session.py end   [cwd] [ref]

With no cwd argument, reads the Claude Code hook JSON from stdin.
When a worktree has no active agent references left, its Rex session is killed.
"""
import json
import os
import shutil
import subprocess
import sys
import time


def run(cmd, cwd=None, timeout=10):
    try:
        return subprocess.run(cmd, cwd=cwd, capture_output=True, timeout=timeout)
    except Exception:
        return None


def git_raw(root, *args):
    r = run(["git", "-C", root, *args], timeout=5)
    if r is None:
        return b"", 1
    return r.stdout or b"", r.returncode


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


def absolute_git_dir(root):
    gd, rc = git_raw(root, "rev-parse", "--absolute-git-dir")
    if rc == 0 and gd.strip():
        return gd.decode("utf-8", "replace").strip()
    return os.path.join(root, ".git")


def is_linked_worktree(root):
    gd = absolute_git_dir(root)
    common_b, rc = git_raw(root, "rev-parse", "--git-common-dir")
    if rc != 0:
        return False
    common = common_b.decode("utf-8", "replace").strip()
    if not common:
        return False
    if not os.path.isabs(common):
        common = os.path.join(root, common)
    return os.path.realpath(gd) != os.path.realpath(common)


def main_root_of(root):
    wl = run(["git", "-C", root, "worktree", "list", "--porcelain"], timeout=5)
    if wl is not None and wl.returncode == 0:
        for line in wl.stdout.decode("utf-8", "replace").splitlines():
            if line.startswith("worktree "):
                return line[len("worktree "):].strip()
    return None


def read_refs(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, list):
            return [str(x) for x in data if x]
    except Exception:
        pass
    return []


def write_refs(path, refs):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(refs, fh)
    os.replace(tmp, path)


def session_alive(rex, sid):
    if not sid:
        return False
    r = run([rex, "-s", sid, "block", "ls", "--json"], timeout=5)
    return r is not None and r.returncode == 0


def read_sid(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read().strip() or None
    except OSError:
        return None


def session_list(rex):
    r = run([rex, "session", "ls", "--json"], timeout=5)
    if r is None or r.returncode != 0:
        return []
    try:
        data = json.loads(r.stdout.decode("utf-8", "replace"))
        return data.get("sessions") or []
    except Exception:
        return []


def parent_session_id(rex):
    block = os.environ.get("REX_BLOCK")
    if not block:
        return None
    r = run([rex, "block", "inspect", block, "--json"], timeout=5)
    if r is None or r.returncode != 0:
        return None
    try:
        data = json.loads(r.stdout.decode("utf-8", "replace"))
        return data.get("session_id")
    except Exception:
        return None


def arrange_group(rex, root, sid):
    parent = parent_session_id(rex)
    main_root = main_root_of(root) or root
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
        run([rex, "session", "move", item, "--after", anchor], timeout=5)
        anchor = item

def do_start(rex, root, git_dir, ref):
    sid_path = os.path.join(git_dir, "rex-session-id")
    refs_path = os.path.join(git_dir, "rex-session-refs")
    sid = read_sid(sid_path)
    if not session_alive(rex, sid):
        main_root = main_root_of(root) or root
        repo = os.path.basename(main_root.rstrip("/")) or "repo"
        wt = os.path.basename(root.rstrip("/")) or repo
        label = f"{repo}@{wt}" if wt != repo else repo
        r = run([rex, "new", label, "--cwd", root, "--json"], timeout=10)
        if r is None or r.returncode != 0:
            return
        try:
            data = json.loads(r.stdout.decode("utf-8", "replace"))
            sid = data.get("session_id")
        except Exception:
            sid = None
        if not sid:
            return
        try:
            with open(sid_path, "w", encoding="utf-8") as fh:
                fh.write(sid)
        except OSError:
            return
        # A new session has none of the refs from a previous one.
        try:
            write_refs(refs_path, [])
        except OSError:
            pass
    refs = read_refs(refs_path)
    if ref not in refs:
        refs.append(ref)
    try:
        write_refs(refs_path, refs)
    except OSError:
        pass
    arrange_group(rex, root, sid)
    ensure_watcher(rex, sid, git_dir)


def do_end(rex, root, git_dir, ref):
    sid_path = os.path.join(git_dir, "rex-session-id")
    refs_path = os.path.join(git_dir, "rex-session-refs")
    sid = read_sid(sid_path)
    if not sid:
        return
    refs = read_refs(refs_path)
    if ref in refs:
        refs = [x for x in refs if x != ref]
    else:
        # Unknown ref: only end if it was the last one or refs are empty/missing.
        if len(refs) > 1:
            refs = refs[1:]
    if refs:
        try:
            write_refs(refs_path, refs)
        except OSError:
            pass
        return
    run([rex, "kill", sid], timeout=10)
    for path in (sid_path, refs_path, os.path.join(git_dir, "rex-diff-review-last"), watcher_pid_path(git_dir)):
        try:
            os.remove(path)
        except OSError:
            pass


def watcher_pid_path(git_dir):
    return os.path.join(git_dir, "rex-session-watcher")


def watcher_alive(git_dir):
    path = watcher_pid_path(git_dir)
    try:
        with open(path, "r", encoding="utf-8") as fh:
            pid = int(fh.read().strip())
    except Exception:
        return False
    if pid <= 1:
        return False
    try:
        os.kill(pid, 0)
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
    except Exception:
        pass


def watch_session(rex, sid, git_dir):
    pid_path = watcher_pid_path(git_dir)
    my_pid = str(os.getpid())
    try:
        while True:
            time.sleep(2)
            v = run([rex, "api", "call", "session.view", json.dumps({"session_id": sid})], timeout=5)
            if v is None or v.returncode != 0:
                return
            try:
                data = json.loads(v.stdout.decode("utf-8", "replace"))
            except Exception:
                return
            windows = data.get("windows")
            if windows:
                continue
            run([rex, "kill", sid], timeout=10)
            for path in (
                os.path.join(git_dir, "rex-session-id"),
                os.path.join(git_dir, "rex-session-refs"),
                os.path.join(git_dir, "rex-diff-review-last"),
                pid_path,
            ):
                try:
                    os.remove(path)
                except OSError:
                    pass
            return
    finally:
        try:
            with open(pid_path, "r", encoding="utf-8") as fh:
                cur = fh.read().strip()
            if cur == my_pid:
                os.remove(pid_path)
        except OSError:
            pass


def main():
    action = sys.argv[1] if len(sys.argv) > 1 else ""
    if action == "_watch":
        if len(sys.argv) < 4:
            return
        sid = sys.argv[2]
        git_dir = sys.argv[3]
        rex = find_rex()
        if rex:
            watch_session(rex, sid, git_dir)
        return
    if action not in ("start", "end"):
        return
    cwd = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else None
    ref = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else None
    if not cwd:
        try:
            raw = sys.stdin.read()
            if raw.strip():
                data = json.loads(raw)
                cwd = data.get("cwd")
                if not ref:
                    ref = data.get("session_id")
        except Exception:
            pass
    if not cwd:
        cwd = os.getcwd()
    if not ref:
        ref = f"pid:{os.getpid()}:{int(time.time())}"

    r = run(["git", "-C", cwd, "rev-parse", "--show-toplevel"], timeout=5)
    if r is None or r.returncode != 0:
        return
    root = r.stdout.decode("utf-8", "replace").strip()
    if not root:
        return
    if not is_linked_worktree(root):
        return
    rex = find_rex()
    if not rex:
        return
    git_dir = absolute_git_dir(root)
    if action == "start":
        do_start(rex, root, git_dir, str(ref))
    else:
        do_end(rex, root, git_dir, str(ref))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
