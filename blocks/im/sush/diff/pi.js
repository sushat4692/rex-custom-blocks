import { spawn } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

const HOOK = join(
  homedir(),
  "Repository",
  "rex-agents-blocks",
  "blocks",
  "im",
  "sush",
  "diff",
  "hook.py",
);

export default function (pi) {
  pi.on("agent_settled", async (_event, ctx) => {
    const cwd = ctx && typeof ctx.cwd === "string" && ctx.cwd ? ctx.cwd : process.cwd();
    try {
      const child = spawn("/usr/bin/python3", [HOOK, cwd], {
        detached: true,
        stdio: "ignore",
      });
      child.on("error", () => {});
      child.unref();
    } catch {}
  });
}
