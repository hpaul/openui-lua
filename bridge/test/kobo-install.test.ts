// `openui-kobo install` (src/kobo-install.ts) into a fake Kobo mount in a temp
// folder: the tree, bridge-url.txt, the replaced folders, and the Clay stamp.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { REPO } from "../src/config.ts";
import { CLAY_SO, CLAY_STAMP, checkClay, claySourcesStamp, install, sshArgs } from "../src/kobo-install.ts";

const CLI = new URL("../src/cli.ts", import.meta.url).pathname;
let scratch: string;

function fakeMount(name: string): string {
  const mount = join(scratch, name);
  mkdirSync(join(mount, ".adds/koreader/plugins"), { recursive: true });
  return mount;
}

before(() => {
  scratch = mkdtempSync(join(tmpdir(), "openui-install-"));
});
after(() => rmSync(scratch, { recursive: true, force: true }));

describe("install", () => {
  it("writes the plugin, its repo/ and the fonts, with the bridge URL", async () => {
    const mount = fakeMount("usb");
    const plugin = join(mount, ".adds/koreader/plugins/openui.koplugin");
    // An old install with a file that no longer exists, and AppleDouble junk.
    mkdirSync(join(plugin, "repo/old"), { recursive: true });
    writeFileSync(join(plugin, "repo/old/gone.lua"), "");
    writeFileSync(join(mount, ".adds/._junk"), "");
    const lines: string[] = [];
    await install({ mount, bridgeUrl: "http://10.0.0.2:8787", say: (l) => lines.push(l) });

    assert.equal(readFileSync(join(plugin, "bridge-url.txt"), "utf8"), "http://10.0.0.2:8787\n");
    for (const f of ["main.lua", "_meta.lua", "NOTICE.md", "lib/openui_clay.so", "repo/examples/library/openui-chat.json"]) {
      assert.ok(existsSync(join(plugin, f)), f);
    }
    assert.deepEqual(readdirSync(join(plugin, "repo")).sort(), ["adapters", "core", "examples", "hosts"]);
    assert.ok(existsSync(join(plugin, "repo/core/openui")));
    assert.ok(!existsSync(join(plugin, "repo/adapters/eink/fonts")), "no fonts under repo/");
    assert.ok(!existsSync(join(plugin, "repo/hosts/koreader/openui.koplugin")), "no plugin inside repo/");
    assert.deepEqual(readFileSync(join(plugin, "lib/openui_clay.so")), readFileSync(join(REPO, CLAY_SO)));
    const fonts = readdirSync(join(mount, ".adds/koreader/fonts/openui"));
    assert.ok(fonts.some((f) => f.startsWith("Caveat")));
    assert.ok(fonts.includes("NotoEmoji-VF.ttf") && fonts.includes("NotoEmoji-OFL.txt"), "the emoji font and its licence");
    assert.ok(!fonts.some((f) => f.startsWith("Kalam-") || f.startsWith("PatrickHand-")));
    assert.ok(!existsSync(join(mount, ".adds/._junk")), "AppleDouble files removed");
    assert.match(lines.join("\n"), /Bridge: http:\/\/10\.0\.0\.2:8787/);
  });

  it("the command line refuses a folder without KOReader", () => {
    const r = spawnSync(process.execPath, [CLI, "install", join(scratch, "nothing"), "--bridge-url", "http://x:1"], { encoding: "utf8" });
    assert.equal(r.status, 1);
    assert.match(r.stderr, /No KOReader at/);
  });

  it("the Clay stamp matches the sources, and a change makes the install stop", () => {
    assert.equal(checkClay(REPO), undefined, "the committed module is up to date");
    const repo = join(scratch, "repo");
    for (const dir of ["native/clay", "third_party/clay", "third_party/clay_lua_bindings", "prebuilt/kobo"]) {
      cpSync(join(REPO, dir), join(repo, dir), { recursive: true });
    }
    mkdirSync(join(repo, ".git"));
    assert.equal(checkClay(repo), undefined);
    assert.equal(claySourcesStamp(repo), readFileSync(join(REPO, CLAY_STAMP), "utf8"));
    writeFileSync(join(repo, "native/clay/new.c"), "/* new */\n");
    assert.match(checkClay(repo) ?? "", /older than its sources/);
    rmSync(join(repo, ".git"), { recursive: true });
    assert.equal(checkClay(repo), undefined, "no check without a checkout (the package)");
  });

  it("ssh uses the options of tools/kobo/ssh.sh", () => {
    const args = sshArgs("192.168.1.9", "true", { KOBO_SSH_PORT: "2200", KOBO_SSH_KEY: "/k", KOBO_SSH_KNOWN_HOSTS: "/nope" });
    assert.deepEqual(args.slice(0, 4), ["-i", "/k", "-p", "2200"]);
    assert.ok(args.includes("BatchMode=yes") && args.includes("StrictHostKeyChecking=accept-new"));
    assert.ok(!args.some((a) => a.startsWith("UserKnownHostsFile")));
    assert.deepEqual(args.slice(-2), ["root@192.168.1.9", "true"]);
  });

  it("guide prints the install skill", () => {
    const r = spawnSync(process.execPath, [CLI, "guide"], { encoding: "utf8" });
    assert.equal(r.status, 0);
    assert.equal(r.stdout, readFileSync(join(REPO, "skills/kobo-install/SKILL.md"), "utf8"));
    const bad = spawnSync(process.execPath, [CLI, "guide", "../x"], { encoding: "utf8" });
    assert.equal(bad.status, 1);
  });
});
