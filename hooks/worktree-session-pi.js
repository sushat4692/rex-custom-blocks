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

function runHook(action, cwd, ref, final) {
  try {
    const args = [HOOK, "--hook", action];
    if (final) args.push("--final");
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

  function info(ctx) {
    const cwd = ctx && typeof ctx.cwd === "string" && ctx.cwd ? ctx.cwd : process.cwd();
    let ref = fallbackRef;
    try {
      const id = ctx?.sessionManager?.getSessionId?.();
      if (typeof id === "string" && id) ref = `pi:${id}`;
    } catch {}
    return { cwd, ref };
  }

  pi.on("agent_start", async (_event, ctx) => {
    const { cwd, ref } = info(ctx);
    runHook("start", cwd, ref);
  });

  pi.on("agent_settled", async (_event, ctx) => {
    const { cwd, ref } = info(ctx);
    runHook("end", cwd, ref);
  });

  pi.on("session_shutdown", async (_event, ctx) => {
    const { cwd, ref } = info(ctx);
    runHook("end", cwd, ref, true);
    fallbackRef = `pi:${process.pid}:${Date.now()}`;
  });
}
