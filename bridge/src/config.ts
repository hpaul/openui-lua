// Settings from the command line and the environment. The API key is read
// from ANTHROPIC_API_KEY, or from bridge.env in the state folder (STATE_DIR)
// when that file exists. It is never printed.
//
// The reply source (BRIDGE_SOURCE): "api" (the key), "claude-code" (the
// `claude` CLI with the user's Claude Code login, see claude-code.ts) or
// "fake". --fake or BRIDGE_FAKE=1 always means fake. Unset: api when a key
// is set, else claude-code when the `claude` command is found, else none:
// the bridge still starts for the tablet MCP server, and POST /turn and
// POST /kobo/ask answer 503.

import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { loadEnvFile } from "node:process";
import { delimiter, join, resolve } from "node:path";
import { findOnPath } from "./claude-code.ts";

/**
 * The repository root, which is also the npm package's root (this file is bridge/src/config.ts, or
 * bridge/dist/config.js once built).
 */
export const REPO = resolve(import.meta.dirname, "../..");
export const BRIDGE_DIR = resolve(import.meta.dirname, "..");

/** The npm package: its name answers GET /bridge, so a second copy can tell a live bridge from another program. */
export const PACKAGE: { name: string; version: string } = (() => {
  const raw = JSON.parse(readFileSync(resolve(REPO, "package.json"), "utf8")) as { name?: unknown; version?: unknown };
  return { name: String(raw.name ?? "openui-kobo"), version: String(raw.version ?? "0.0.0") };
})();

/**
 * Where the bridge keeps its files (bridge.env, the event log): OPENUI_HOME when set; else, in a development
 * checkout (REPO/.git exists), the repository's .local/ as before; else ~/.openui-lua/ (the installed package,
 * which may be replaced on every run).
 */
export function stateDir(env: NodeJS.ProcessEnv = process.env, repo = REPO): string {
  const home = env["OPENUI_HOME"];
  if (home) return resolve(home);
  if (existsSync(join(repo, ".git"))) return join(repo, ".local");
  return join(homedir(), ".openui-lua");
}
export const STATE_DIR = stateDir();
/** The skills shipped in the package (skills/<name>/SKILL.md): `openui-kobo guide` prints one, mcp.ts serves one. */
export const SKILLS_DIR = resolve(REPO, "skills");

/** The text of skills/<name>/SKILL.md. Throws an Error with a message for the user. */
export function readSkill(name: string): string {
  if (!/^[a-z0-9][a-z0-9-]*$/.test(name)) throw new Error(`no skill named "${name}"`);
  const file = join(SKILLS_DIR, name, "SKILL.md");
  if (!existsSync(file)) throw new Error(`no skill named "${name}" (${file} is missing)`);
  return readFileSync(file, "utf8");
}
export const ENV_FILE = join(STATE_DIR, "bridge.env");
/** One JSON line per tablet event, for `tail -F` (Claude Code's Monitor tool). */
export const EVENTS_FILE = join(STATE_DIR, "kobo-events.jsonl");

/**
 * The folders where `claude` usually is when it is not on PATH: Claude Desktop may start the bridge with a short
 * PATH. Searched in this order after PATH.
 */
export function claudeDirs(home = homedir()): string[] {
  return [join(home, ".local/bin"), join(home, ".claude/local"), "/opt/homebrew/bin", "/usr/local/bin"];
}

/** The `claude` executable: BRIDGE_CLAUDE_BIN, else `claude` on PATH, else in the first of claudeDirs(). */
export function findClaude(env: NodeJS.ProcessEnv = process.env, dirs = claudeDirs()): string | undefined {
  return env["BRIDGE_CLAUDE_BIN"] || findOnPath("claude", env["PATH"] ?? "") || findOnPath("claude", dirs.join(delimiter));
}

export const DEFAULTS = {
  host: "0.0.0.0",
  port: 8787,
  model: "claude-opus-5-5",
  /** One answer page is a few hundred to a few thousand tokens; thinking counts too. */
  maxTokens: 16000,
  effort: "medium",
  fakeFile: "tests/fixtures/pages/cafe/1-try.oui",
  /** Characters per second in fake mode. */
  fakeCps: 300,
  /** Characters per chunk in fake mode. */
  fakeChunk: 6,
  /** Largest request body (base64 images included). */
  maxBodyBytes: 20 * 1024 * 1024,
  /** Characters per second at which a page from an MCP client is paced out to the tablet. */
  pageCps: 300,
  /** Characters per HTTP chunk of a paced page. */
  pageChunk: 6,
} as const;

export type Effort = "low" | "medium" | "high" | "xhigh" | "max";
const EFFORTS: readonly Effort[] = ["low", "medium", "high", "xhigh", "max"];

/**
 * Whether a stdio front pushes the tablet's asks to its client as Claude Code channel events (BRIDGE_CHANNEL,
 * channel.ts): "auto" (unset) when the `claude` command that started it loads this server as a development channel
 * (stdio.ts channelSession), "on" always, "off" never.
 */
export type ChannelSetting = "auto" | "on" | "off";
const CHANNEL_SETTINGS: readonly ChannelSetting[] = ["auto", "on", "off"];

/** BRIDGE_CHANNEL as a setting. Throws an Error with a message for the user. */
export function channelSetting(raw: string | undefined): ChannelSetting {
  if (raw === undefined || raw === "") return "auto";
  const v = raw.toLowerCase();
  if (v === "1" || v === "true") return "on";
  if (v === "0" || v === "false") return "off";
  if ((CHANNEL_SETTINGS as readonly string[]).includes(v)) return v as ChannelSetting;
  throw new Error(`BRIDGE_CHANNEL must be one of ${CHANNEL_SETTINGS.join(", ")} (or 1, 0)`);
}

export type SourceName = "api" | "claude-code" | "fake";
const SOURCES: readonly SourceName[] = ["api", "claude-code", "fake"];

export interface Config {
  host: string;
  port: number;
  fake: boolean;
  /** Where answers come from; undefined: nowhere (see NO_SOURCE). */
  source: SourceName | undefined;
  /** The `claude` executable for the claude-code source (findClaude). */
  claudeBin: string | undefined;
  model: string;
  maxTokens: number;
  effort: Effort;
  apiKey: string | undefined;
  fakeFile: string;
  fakeCps: number;
  fakeChunk: number;
  maxBodyBytes: number;
  pageCps: number;
  pageChunk: number;
  eventsFile: string;
  /** The stdio front's channel pushes (BRIDGE_CHANNEL). */
  channel: ChannelSetting;
}

function positiveInt(name: string, fallback: number): number {
  const raw = process.env[name];
  if (raw === undefined || raw === "") return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n <= 0) throw new Error(`${name} must be a positive integer, got "${raw}"`);
  return n;
}

function isEffort(value: string): value is Effort {
  return (EFFORTS as readonly string[]).includes(value);
}

/** Why POST /turn and POST /kobo/ask cannot answer without a source. */
export const NO_SOURCE =
  "No reply source: ANTHROPIC_API_KEY is not set and the `claude` command (Claude Code) is not on PATH " +
  "or in the usual places. " +
  `Put ANTHROPIC_API_KEY=... in ${ENV_FILE} or export it, or install Claude Code and log in ` +
  "(or set BRIDGE_CLAUDE_BIN), or run in fake mode (npm run fake).";

function isSource(value: string): value is SourceName {
  return (SOURCES as readonly string[]).includes(value);
}

/** The source to use (see the top of the file). Throws an Error with a message for the user. */
export function chooseSource(
  fake: boolean,
  wanted: string | undefined,
  apiKey: string | undefined,
  claudeBin: string | undefined,
): SourceName | undefined {
  if (fake) return "fake";
  if (wanted !== undefined && wanted !== "") {
    if (!isSource(wanted)) throw new Error(`BRIDGE_SOURCE must be one of ${SOURCES.join(", ")}`);
    if (wanted === "api" && apiKey === undefined) {
      throw new Error(`BRIDGE_SOURCE=api needs ANTHROPIC_API_KEY (export it, or put it in ${ENV_FILE})`);
    }
    if (wanted === "claude-code" && claudeBin === undefined) {
      throw new Error("BRIDGE_SOURCE=claude-code needs the `claude` command on PATH, or BRIDGE_CLAUDE_BIN");
    }
    return wanted;
  }
  if (apiKey !== undefined) return "api";
  if (claudeBin !== undefined) return "claude-code";
  return undefined;
}

/** Reads the settings. Throws an Error with a message for the user. */
export function loadConfig(argv: readonly string[]): Config {
  if (existsSync(ENV_FILE)) loadEnvFile(ENV_FILE); // does not override variables already set
  const fake = argv.includes("--fake") || process.env["BRIDGE_FAKE"] === "1";
  const effort = process.env["BRIDGE_EFFORT"] || DEFAULTS.effort;
  if (!isEffort(effort)) throw new Error(`BRIDGE_EFFORT must be one of ${EFFORTS.join(", ")}`);
  const apiKey = process.env["ANTHROPIC_API_KEY"] || undefined;
  const claudeBin = findClaude();
  const source = chooseSource(fake, process.env["BRIDGE_SOURCE"], apiKey, claudeBin);
  return {
    host: process.env["BRIDGE_HOST"] || DEFAULTS.host,
    port: positiveInt("BRIDGE_PORT", DEFAULTS.port),
    fake: source === "fake",
    source,
    claudeBin,
    model: process.env["BRIDGE_MODEL"] || DEFAULTS.model,
    maxTokens: positiveInt("BRIDGE_MAX_TOKENS", DEFAULTS.maxTokens),
    effort,
    apiKey,
    fakeFile: resolve(REPO, process.env["BRIDGE_FAKE_FILE"] || DEFAULTS.fakeFile),
    fakeCps: positiveInt("BRIDGE_FAKE_CPS", DEFAULTS.fakeCps),
    fakeChunk: positiveInt("BRIDGE_FAKE_CHUNK", DEFAULTS.fakeChunk),
    maxBodyBytes: DEFAULTS.maxBodyBytes,
    pageCps: positiveInt("BRIDGE_PAGE_CPS", DEFAULTS.pageCps),
    pageChunk: positiveInt("BRIDGE_PAGE_CHUNK", DEFAULTS.pageChunk),
    eventsFile: process.env["BRIDGE_EVENTS_FILE"] || EVENTS_FILE,
    channel: channelSetting(process.env["BRIDGE_CHANNEL"]),
  };
}
