// SSH to the Kobo (KOReader's SSH server) for tools/kobo/mirror.sh and
// tools/kobo/watch.sh, and what else both scripts share (the repository
// root, fail). Development tooling. The ssh options are also in
// tools/kobo/ssh.sh and bridge/src/kobo-install.ts (keep the three in step).
//
//   KOBO_SSH_PORT (default 2222), KOBO_SSH_KEY (default ~/.ssh/kobo_ed25519),
//   KOBO_SSH_KNOWN_HOSTS (default ~/.ssh/known_hosts_kobo when it exists)

import { spawn, type ChildProcess, type SpawnOptions } from "node:child_process";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const KOREADER = "/mnt/onboard/.adds/koreader";

/** The repository's root folder. */
export const REPO = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");

/** Writes `message` to stderr and exits with code 2 (a bad command line). */
export function fail(message: string): never {
  process.stderr.write(`${message}\n`);
  process.exit(2);
}

/** The ssh arguments up to and including the destination. */
function sshArgs(host: string): string[] {
  const env = process.env;
  const known = env["KOBO_SSH_KNOWN_HOSTS"] || join(homedir(), ".ssh/known_hosts_kobo");
  return [
    "-i", env["KOBO_SSH_KEY"] || join(homedir(), ".ssh/kobo_ed25519"),
    "-p", env["KOBO_SSH_PORT"] || "2222",
    "-o", "IdentitiesOnly=yes",
    "-o", "BatchMode=yes",
    "-o", "StrictHostKeyChecking=accept-new",
    ...(existsSync(known) ? ["-o", `UserKnownHostsFile=${known}`] : []),
    "-o", "ConnectTimeout=6",
    "-o", "ServerAliveInterval=3",
    "-o", "ServerAliveCountMax=3",
    "-o", "LogLevel=ERROR",
    `root@${host}`,
  ];
}

/** Starts `command` on the Kobo. */
export function kobo(host: string, command: string, opts: SpawnOptions = {}): ChildProcess {
  return spawn("ssh", [...sshArgs(host), command], { stdio: ["ignore", "pipe", "pipe"], ...opts });
}

/** Runs `command` on the Kobo and returns its exit code and output (code -1: timed out). */
export function koboRun(host: string, command: string, timeoutMs = 8_000): Promise<{ code: number; out: string; err: string }> {
  return new Promise((resolve) => {
    const child = kobo(host, command);
    let out = "";
    let err = "";
    child.stdout?.on("data", (d: Buffer) => (out += d.toString()));
    child.stderr?.on("data", (d: Buffer) => (err += d.toString()));
    const timer = setTimeout(() => child.kill("SIGKILL"), timeoutMs);
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({ code: code ?? -1, out, err });
    });
  });
}

/** Seconds between two tries to reach the Kobo again (mirror and watch). */
export const RECONNECT_S = 3;

/** What to check when the Kobo does not answer. */
export const RECONNECT_HINT =
  "Check that the Kobo is awake, on Wi-Fi, and that KOReader's SSH server runs (Tools > More tools > SSH server).";
