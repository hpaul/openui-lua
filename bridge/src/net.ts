// This Mac's network addresses, in one place: the LAN addresses the bridge
// logs at start, and the address the Kobo should use to reach the bridge
// (kobo-install.ts writes it into bridge-url.txt).

import { execFileSync } from "node:child_process";
import { networkInterfaces } from "node:os";

/** Every non-internal IPv4 address of this machine. */
export function lanAddresses(): string[] {
  const out: string[] = [];
  for (const list of Object.values(networkInterfaces())) {
    for (const a of list ?? []) if (a.family === "IPv4" && !a.internal) out.push(a.address);
  }
  return out;
}

/** The output of a command, trimmed, or "" when it fails or is missing. */
function run(cmd: string, args: string[]): string {
  try {
    return execFileSync(cmd, args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000 }).trim();
  } catch {
    return "";
  }
}

/**
 * This machine's IPv4 address toward `host` (the Kobo), or toward the default route without one: on macOS the
 * interface from `route -n get`, then its address from `ipconfig getifaddr`; else, or when that finds nothing, the
 * first of lanAddresses(). Undefined when there is no LAN address at all.
 */
export function routeAddress(host?: string): string | undefined {
  if (process.platform === "darwin") {
    const iface = /interface:\s*(\S+)/.exec(run("route", ["-n", "get", host ?? "default"]))?.[1];
    if (iface !== undefined) {
      const ip = run("ipconfig", ["getifaddr", iface]);
      if (/^\d+\.\d+\.\d+\.\d+$/.test(ip)) return ip;
    }
  }
  return lanAddresses()[0];
}
