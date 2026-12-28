import { describe, expect, it } from "vitest";
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { jobEnv } from "../cloud/runner-agent.mjs";

// Ticket 71 (2026-12-28): the runner is a systemd service and ran every job as `bash -lc spec.cmd` with no SHLVL, so the
// job's login shell started at SHLVL=1. On the `exit` builtin a login shell reads ~/.bash_logout; Ubuntu's runs
// `clear_console -q` at SHLVL=1, which fails with no tty, and under errexit that failure replaced the job's exit code
// with 1 (V brivio-b1 as the job user: `set -e; exit 0` -> 1, `set -e; exit 64` -> 1).
function findBash(): string | null {
    if (process.platform !== "win32") return "bash";
    // Git for Windows' bash, not WSL's (C:\Windows\System32\bash.exe). The `git` on PATH can be a MinGit without bash.
    const cands: string[] = [];
    try {
        const root = path.join(execFileSync("git", ["--exec-path"], { encoding: "utf8" }).trim(), "..", "..", "..");
        cands.push(path.join(root, "bin", "bash.exe"), path.join(root, "usr", "bin", "bash.exe"));
    } catch {
        /* no git on PATH */
    }
    for (const v of ["ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"])
        if (process.env[v]) cands.push(path.join(process.env[v] as string, v === "LOCALAPPDATA" ? "Programs" : "", "Git", "bin", "bash.exe"));
    return cands.find((c) => fs.existsSync(c)) ?? null;
}

describe("runner job env (ticket 71)", () => {
    it("keeps a job's own exit code through its login shell's ~/.bash_logout", () => {
        const bash = findBash();
        expect(bash, "no bash to run the job's login shell").toBeTruthy();
        const home = fs.mkdtempSync(path.join(os.tmpdir(), "aq71-"));
        try {
            // Stands in for Ubuntu's ~/.bash_logout: `clear_console -q` at SHLVL=1 fails without a tty.
            fs.writeFileSync(path.join(home, ".bash_logout"), 'if [ "$SHLVL" = 1 ]; then false; fi\n');
            const base: NodeJS.ProcessEnv = { ...process.env, HOME: home };
            delete base.SHLVL;
            const run = (env: NodeJS.ProcessEnv) =>
                spawnSync(bash as string, ["-lc", "set -e; exit 64"], { env, stdio: "ignore" }).status;
            // The fixture bites: started the way the runner used to start it, the job reports 1, not its 64.
            expect(run(base)).toBe(1);
            expect(run(jobEnv({ id: "t71" }, { bucket: "b" }, "", base))).toBe(64);
            // A job that sets its own SHLVL keeps it.
            expect(jobEnv({ id: "t71", env: { SHLVL: "5" } }, { bucket: "b" }, "", base).SHLVL).toBe("5");
        } finally {
            fs.rmSync(home, { recursive: true, force: true });
        }
    });
});
