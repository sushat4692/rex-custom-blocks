import { spawn } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

const HOOK = join(
  homedir(),
  "Repository",
  "rex-agents-blocks",
  "hooks",
  "worktree-session.py",
);

function runHook(action, cwd, ref) {
  try {
    const args = [HOOK, action];
    if (cwd) {
      args.push(cwd);
      if (ref) args.push(ref);
    }
    const child = spawn("/usr/bin/python3", args, {
      detached: true,
      stdio: "ignore",
    });
    child.on("error", () => {});
    child.unref();
  } catch {}
}

export default function (pi) {
  let fallbackRef = `pi:${process.pid}:${Date.now()}`;

  pi.on("session_start", async (_event, ctx) => {
    const cwd = ctx && typeof ctx.cwd === "string" && ctx.cwd ? ctx.cwd : process.cwd();
    let ref = fallbackRef;
    try {
      const id = ctx?.sessionManager?.getSessionId?.();
      if (typeof id === "string" && id) ref = `pi:${id}`;
    } catch {}
    runHook("start", cwd, ref);
  });

  pi.on("session_shutdown", async (_event, ctx) => {
    const cwd = ctx && typeof ctx.cwd === "string" && ctx.cwd ? ctx.cwd : process.cwd();
    let ref = fallbackRef;
    try {
      const id = ctx?.sessionManager?.getSessionId?.();
      if (typeof id === "string" && id) ref = `pi:${id}`;
    } catch {}
    runHook("end", cwd, ref);
    fallbackRef = `pi:${process.pid}:${Date.now()}`;
  });
}
