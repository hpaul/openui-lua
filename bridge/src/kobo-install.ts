// `openui-kobo install`: copies the OpenUI plugin onto a Kobo that already
// runs KOReader (installed through NickelMenu).
//
//   openui-kobo install [mount]            over USB, default /Volumes/KOBOeReader
//   openui-kobo install --ssh HOST         over Wi-Fi, to KOReader's SSH server
//                                          (Tools > More tools > SSH server);
//                                          KOBO_SSH_PORT (default 2222), KOBO_SSH_KEY
//                                          (default ~/.ssh/kobo_ed25519), KOBO_SSH_KNOWN_HOSTS
//   --bridge-url URL (or BRIDGE_URL)       the bridge address the plugin starts with
//
// It writes two folders under .adds/koreader on the Kobo, and replaces them on
// every run:
//   plugins/openui.koplugin/  the plugin (main.lua, _meta.lua, NOTICE.md,
//       bridge-url.txt), the Clay module in lib/, and under repo/ the core, the
//       e-ink adapter, the KOReader host and the chat library, in the
//       repository's own layout
//   fonts/openui/             the handwriting fonts and Noto Emoji (the
//       fallback for emoji), the path hosts/koreader/paint.lua asks KOReader
//       for (not Kalam nor Patrick Hand: Caveat is used for all prose,
//       14 Dec 2026)
// bridge-url.txt is the address of the bridge the plugin connects to until
// OpenUI settings > Bridge address says otherwise: --bridge-url, else this
// Mac's address toward HOST (--ssh) or of the default route (net.ts), with
// port BRIDGE_PORT (default 8787).
// The Clay module is prebuilt/kobo/openui_clay.so (tools/clay/build.sh kobo).
// In a git checkout the install stops when it is older than its sources
// (the stamp beside it); the package ships no sources, so it skips the check.
// The ssh options are also in tools/kobo/ssh.sh and tools/kobo/demo/ssh.mts
// (keep the three in step; tools/ never ships).

import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, join, relative } from "node:path";
import { DEFAULTS, REPO } from "./config.ts";
import { routeAddress } from "./net.ts";

export const DEFAULT_MOUNT = "/Volumes/KOBOeReader";
export const CLAY_SO = "prebuilt/kobo/openui_clay.so";
/** One line per source file, `<sha256>  <path from the repository>`, sorted by path (tools/clay/build.sh kobo). */
export const CLAY_STAMP = "prebuilt/kobo/openui_clay.sources.sha256";
/** The folders the Kobo Clay module is built from. */
export const CLAY_SOURCES = ["native/clay", "third_party/clay", "third_party/clay_lua_bindings"];
const SKIPPED_FONTS = /^(Kalam-|PatrickHand-)/;

export interface InstallOptions {
  /** The Kobo's mount point (USB); ignored with ssh. */
  mount: string;
  /** The Kobo's address for an install over Wi-Fi. */
  ssh?: string;
  /** The bridge URL written into bridge-url.txt; default from the network (bridgeUrl). */
  bridgeUrl?: string;
  /** Where the files come from (default the package or the checkout). */
  repo?: string;
  /** Progress and result lines (default stdout). */
  say?: (line: string) => void;
}

/** Junk that macOS leaves next to files; never copied. */
function junk(name: string): boolean {
  return name.startsWith("._") || name === ".DS_Store";
}

/** Copies the folder `from` to `to` (made fresh), skipping junk and the top-level names in `skip`. */
function copyTree(from: string, to: string, skip: (name: string, top: boolean) => boolean = () => false): void {
  rmSync(to, { recursive: true, force: true });
  cpSync(from, to, {
    recursive: true,
    filter: (src) => {
      if (src === from) return true;
      const rel = relative(from, src);
      const name = basename(src);
      return !junk(name) && !skip(name, !rel.includes("/"));
    },
  });
}

/** The stamp of the Clay sources under `repo`, in the format of CLAY_STAMP. */
export function claySourcesStamp(repo: string): string {
  const files: string[] = [];
  const walk = (dir: string) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) walk(path);
      else if (entry.isFile() && !junk(entry.name)) files.push(relative(repo, path));
    }
  };
  for (const dir of CLAY_SOURCES) if (existsSync(join(repo, dir))) walk(join(repo, dir));
  files.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  return files.map((f) => `${createHash("sha256").update(readFileSync(join(repo, f))).digest("hex")}  ${f}\n`).join("");
}

/**
 * Checks the Clay module: it must exist, and in a git checkout its stamp must match the sources. Returns an error
 * message, or undefined when it is fine.
 */
export function checkClay(repo: string): string | undefined {
  const so = join(repo, CLAY_SO);
  if (!existsSync(so)) return `${so} is missing; build it with tools/clay/build.sh kobo`;
  if (!existsSync(join(repo, ".git")) || !existsSync(join(repo, CLAY_SOURCES[0]!))) return undefined;
  const stamp = join(repo, CLAY_STAMP);
  if (!existsSync(stamp)) return `${stamp} is missing; rebuild the module with tools/clay/build.sh kobo`;
  if (readFileSync(stamp, "utf8") !== claySourcesStamp(repo)) {
    return `${so} is older than its sources (${CLAY_STAMP} does not match); rebuild it with tools/clay/build.sh kobo`;
  }
  return undefined;
}

/** The bridge URL for the plugin: `wanted`, else BRIDGE_URL, else this machine's address toward `host`. */
export function bridgeUrl(wanted: string | undefined, host?: string, say: (line: string) => void = console.error): string {
  const given = wanted || process.env["BRIDGE_URL"];
  if (given) return given;
  let ip = routeAddress(host);
  if (ip === undefined) {
    say("install: no LAN address found; give --bridge-url http://IP:8787");
    ip = "127.0.0.1";
  }
  return `http://${ip}:${process.env["BRIDGE_PORT"] || DEFAULTS.port}`;
}

/** Lays out both folders under `koreader` (a KOReader folder: plugins/, fonts/). */
export function stage(repo: string, koreader: string, url: string): void {
  const plugin = join(koreader, "plugins/openui.koplugin");
  copyTree(join(repo, "hosts/koreader/openui.koplugin"), plugin, (name, top) => top && (name === "repo" || name === "lib"));
  writeFileSync(join(plugin, "bridge-url.txt"), `${url}\n`);
  cpSync(join(repo, "NOTICE.md"), join(plugin, "NOTICE.md"));
  mkdirSync(join(plugin, "lib"), { recursive: true });
  cpSync(join(repo, CLAY_SO), join(plugin, "lib/openui_clay.so"));
  copyTree(join(repo, "core"), join(plugin, "repo/core"));
  copyTree(join(repo, "adapters/eink"), join(plugin, "repo/adapters/eink"), (name, top) => top && name === "fonts");
  copyTree(join(repo, "hosts/koreader"), join(plugin, "repo/hosts/koreader"), (name, top) => top && name === "openui.koplugin");
  mkdirSync(join(plugin, "repo/examples/library"), { recursive: true });
  for (const f of ["openui-chat.json", "LICENSE"]) cpSync(join(repo, "examples/library", f), join(plugin, "repo/examples/library", f));
  copyTree(join(repo, "adapters/eink/fonts"), join(koreader, "fonts/openui"), (name) => SKIPPED_FONTS.test(name));
}

/** Removes every `._*` file under `dir` (macOS writes them onto FAT volumes). */
function removeAppleDouble(dir: string): void {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.name.startsWith("._") && !entry.isDirectory()) rmSync(path, { force: true });
    else if (entry.isDirectory()) removeAppleDouble(path);
  }
}

/** The size of a folder, for the result line ("1.2 MB"). */
function size(dir: string): string {
  let bytes = 0;
  const walk = (d: string) => {
    for (const entry of readdirSync(d, { withFileTypes: true })) {
      const path = join(d, entry.name);
      if (entry.isDirectory()) walk(path);
      else bytes += statSync(path).size;
    }
  };
  walk(dir);
  return bytes >= 1024 * 1024 ? `${(bytes / 1024 / 1024).toFixed(1)} MB` : `${Math.ceil(bytes / 1024)} KB`;
}

/** The ssh command line for the Kobo (the options of tools/kobo/ssh.sh). */
export function sshArgs(host: string, command: string, env: NodeJS.ProcessEnv = process.env): string[] {
  const known = env["KOBO_SSH_KNOWN_HOSTS"] || join(homedir(), ".ssh/known_hosts_kobo");
  return [
    "-i",
    env["KOBO_SSH_KEY"] || join(homedir(), ".ssh/kobo_ed25519"),
    "-p",
    env["KOBO_SSH_PORT"] || "2222",
    "-o", "IdentitiesOnly=yes",
    "-o", "BatchMode=yes",
    "-o", "StrictHostKeyChecking=accept-new",
    "-o", "ConnectTimeout=6",
    "-o", "ServerAliveInterval=3",
    "-o", "ServerAliveCountMax=3",
    "-o", "LogLevel=ERROR",
    ...(existsSync(known) ? ["-o", `UserKnownHostsFile=${known}`] : []),
    `root@${host}`,
    command,
  ];
}

/** Streams the staged folders as a ustar archive into `ssh HOST`, which replaces them on the Kobo. */
async function sendOverSsh(staged: string, host: string, say: (line: string) => void): Promise<void> {
  const remote =
    "cd /mnt/onboard/.adds/koreader && rm -rf plugins/openui.koplugin fonts/openui && tar -xf - && sync && " +
    'echo "Installed in $PWD/plugins/openui.koplugin ($(du -sh plugins/openui.koplugin | cut -f1))."';
  // ustar without macOS metadata, so the Kobo's busybox tar reads it cleanly.
  const tarArgs = ["-C", staged, "--format", "ustar", "--no-xattrs", ...(process.platform === "darwin" ? ["--no-mac-metadata"] : [])];
  const tar = spawn("tar", [...tarArgs, "-cf", "-", "plugins", "fonts"], {
    env: { ...process.env, COPYFILE_DISABLE: "1" },
    stdio: ["ignore", "pipe", "inherit"],
  });
  const ssh = spawn("ssh", sshArgs(host, remote), { stdio: ["pipe", "pipe", "inherit"] });
  tar.stdout.pipe(ssh.stdin);
  ssh.stdout.on("data", (b: Buffer) => say(b.toString("utf8").trimEnd()));
  const exit = (p: ReturnType<typeof spawn>, what: string) =>
    new Promise<void>((resolve, reject) => {
      p.on("error", reject);
      p.on("close", (code) => (code === 0 ? resolve() : reject(new Error(`${what} exited with code ${code}`))));
    });
  await Promise.all([exit(tar, "tar"), exit(ssh, `ssh root@${host}`)]);
}

/** Installs the plugin (see the top of the file). Throws an Error with a message for the user. */
export async function install(opts: InstallOptions): Promise<void> {
  const repo = opts.repo ?? REPO;
  const say = opts.say ?? ((line: string) => console.log(line));
  const bad = checkClay(repo);
  if (bad) throw new Error(bad);

  if (opts.ssh !== undefined) {
    const url = bridgeUrl(opts.bridgeUrl, opts.ssh);
    const staged = mkdtempSync(join(tmpdir(), "openui-kobo-"));
    try {
      stage(repo, staged, url);
      await sendOverSsh(staged, opts.ssh, say);
    } finally {
      rmSync(staged, { recursive: true, force: true });
    }
    say(`Bridge: ${url} (OpenUI settings > Bridge address changes it)`);
    say("Restart KOReader: the canvas opens by itself (or Tools > OpenUI canvas).");
    return;
  }

  const koreader = join(opts.mount, ".adds/koreader");
  if (!existsSync(join(koreader, "plugins"))) {
    throw new Error(`No KOReader at ${koreader}. Is the Kobo mounted, with KOReader installed?`);
  }
  const url = bridgeUrl(opts.bridgeUrl);
  stage(repo, koreader, url);
  removeAppleDouble(join(opts.mount, ".adds"));
  spawnSync("sync");
  const plugin = join(koreader, "plugins/openui.koplugin");
  say(`Installed in ${plugin} (${size(plugin)}), fonts in ${join(koreader, "fonts/openui")}.`);
  say(`Bridge: ${url} (OpenUI settings > Bridge address changes it)`);
  say("Eject the Kobo, then start KOReader: the canvas opens by itself (or Tools > OpenUI canvas).");
}
