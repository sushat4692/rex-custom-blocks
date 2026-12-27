#!/usr/bin/python3
"""Open/refresh Rex Diff Review when an agent run settles with changed files.

Used by the Claude Code Stop/StopFailure hooks and the Pi agent_settled extension.
Reads the Claude hook JSON from stdin, or takes the cwd as argv[1].
Works in git worktrees and includes commits made on the worktree branch relative
to its base.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys


def run(cmd, cwd=None, timeout=5):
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
    bin_dir = os.environ.get("REX_BIN_DIR")
    if bin_dir:
        cand = os.path.join(bin_dir, "rex")
        if os.path.exists(cand):
            return cand
    return shutil.which("rex")


def base_commit(root):
    r = run(["git", "-C", root, "rev-parse", "--verify", "HEAD"], timeout=5)
    if r is None or r.returncode != 0:
        return None
    main_root = None
    wl = run(["git", "-C", root, "worktree", "list", "--porcelain"], timeout=5)
    if wl is not None and wl.returncode == 0:
        for line in wl.stdout.decode("utf-8", "replace").splitlines():
            if line.startswith("worktree "):
                main_root = line[len("worktree "):].strip()
                break
    candidate = None
    if main_root and os.path.realpath(main_root) != os.path.realpath(root):
        mh, rc = git_raw(main_root, "rev-parse", "HEAD")
        if rc == 0 and mh.strip():
            candidate = mh.decode("utf-8", "replace").strip()
    if not candidate:
        candidate = r.stdout.decode("utf-8", "replace").strip()
    mb, rc = git_raw(root, "merge-base", "HEAD", candidate)
    if rc == 0 and mb.strip():
        return mb.decode("utf-8", "replace").strip()
    return candidate


def main():
    cwd = None
    if len(sys.argv) > 1 and sys.argv[1]:
        cwd = sys.argv[1]
    else:
        try:
            raw = sys.stdin.read()
            if raw.strip():
                data = json.loads(raw)
                if data.get("stop_hook_active"):
                    return
                cwd = data.get("cwd")
        except Exception:
            return
    if not cwd:
        cwd = os.getcwd()

    root_r = run(["git", "-C", cwd, "rev-parse", "--show-toplevel"], timeout=5)
    if root_r is None or root_r.returncode != 0:
        return
    root = root_r.stdout.decode("utf-8", "replace").strip()
    if not root:
        return

    gd, gdrc = git_raw(root, "rev-parse", "--absolute-git-dir")
    git_dir = gd.decode("utf-8", "replace").strip() if gdrc == 0 and gd.strip() else os.path.join(root, ".git")

    base = base_commit(root)
    untracked = git_raw(root, "ls-files", "--others", "--exclude-standard", "-z")[0]
    if base:
        changed, _ = git_raw(root, "diff", "--name-status", "-z", base, "--")
    else:
        changed, _ = git_raw(root, "status", "--porcelain=v1", "-z", "-uall")
    if not changed.strip() and not untracked.strip():
        return

    h = hashlib.sha256()
    h.update(changed)
    h.update(untracked)
    if base:
        h.update(git_raw(root, "diff", "--no-color", base, "--")[0])
    else:
        h.update(git_raw(root, "diff", "--no-color", "--cached", "--")[0])

    for rel in untracked.split(b"\0"):
        if not rel:
            continue
        path = os.path.join(root, rel.decode("utf-8", "replace"))
        try:
            st = os.stat(path)
            if os.path.isfile(path) and st.st_size <= 5 * 1024 * 1024:
                with open(path, "rb") as fh:
                    h.update(fh.read())
            else:
                h.update(f"{rel.decode('utf-8','replace')}:{st.st_size}:{int(st.st_mtime)}".encode())
        except OSError:
            pass

    fingerprint = h.hexdigest()
    marker = os.path.join(git_dir, "rex-diff-review-last")
    try:
        with open(marker, "r", encoding="utf-8") as fh:
            last = fh.read().strip()
    except OSError:
        last = ""
    if fingerprint == last:
        return

    rex = find_rex()
    if not rex:
        return
    r = run(
        [rex, "do", "open_diff_review", "--args", json.dumps({"cwd": root})],
        timeout=5,
    )
    if r is not None and r.returncode == 0:
        try:
            with open(marker, "w", encoding="utf-8") as fh:
                fh.write(fingerprint)
        except OSError:
            pass


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
