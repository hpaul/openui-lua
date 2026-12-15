---
name: kobo-install
description: Install and set up OpenUI on a Kobo e-ink tablet (KOReader, NickelMenu, the OpenUI plugin, the openui-tablet MCP server). Use when the user wants to install, set up, update or fix OpenUI, openui-lua or the pen canvas on their Kobo.
---

# Install OpenUI on a Kobo

You guide a user through this setup. The user may not be technical, and may not be a native English speaker. Use short sentences and plain words. Say what you will do and why before each step.

## Rules

- Ask before every download, and before every write to the Kobo. One question at a time. Name the file, its size and where it comes from.
- Never ask for the user's passwords, and never type them. The Kobo needs no login for this setup.
- Never update the Kobo's firmware. Do not sign in to a Kobo account for this setup.
- Download into a new, empty folder. Do not run anything you downloaded, except the commands in this guide.
- If a step fails, say what you saw and stop. Do not try a different method without asking.
- Do not claim a step worked until you have checked it (a file exists, a command printed the expected line, the user confirms the screen).

## Step 1: What is the Kobo?

Ask the user to open Settings > Device information on the Kobo, and tell you the model and the software version (for example `4.38.23429`).

| Firmware | What to do |
| --- | --- |
| 4.6 or newer, 4.x | Continue with Step 2. This is the tested path. |
| 5.x | Stop. Explain below. |

On 5.x, NickelMenu does not load. NickelMenu's own page says "NickelMenu is not currently compatible with firmware 5.x". Tell the user there are two ways, and that you cannot do either of them in this guide:

1. KOReader publishes a separate build for newer firmware, `koreader-kobov5-<version>.zip`, next to the normal Kobo package on its releases page. Start-up on 5.x (through KFMon) is not described in the KOReader install page this guide was written from. Say so, and point the user to the KOReader wiki and the MobileRead forums.
2. Some users go back to firmware 4.x with a community method (MobileRead). It changes the device's software, so it is the user's own decision. Do not do it for them.

Then ask the user how they want to go on. Do not continue to Step 2 on 5.x.

## Step 2: Download KOReader and NickelMenu

Say what you are about to download and ask. After a yes:

1. KOReader: the latest release at https://github.com/koreader/koreader/releases/latest. The file is `koreader-kobo-<version>.zip`. Not the `kobov5` file, not `kindle`, not `android`. It is about 40 MB.
2. NickelMenu: the latest release at https://github.com/pgaskin/NickelMenu/releases/latest. The file is `KoboRoot.tgz`. It is about 65 KB.

With `gh` you can list them: `gh release view --repo koreader/koreader --json assets` and `gh release download --repo pgaskin/NickelMenu --pattern KoboRoot.tgz --dir <new empty folder>`. Check the file names and sizes before you ask.

## Step 3: Put them on the Kobo

Connect the Kobo with its USB cable. On the Kobo, tap "Connect" if it asks. It appears on the Mac as `/Volumes/KOBOeReader`. If it does not, ask the user to check the cable and the Kobo screen.

Ask first. Then, in this order (steps from the [KOReader wiki, Installation on Kobo devices](https://github.com/koreader/koreader/wiki/Installation-on-Kobo-devices) and the [NickelMenu page](https://pgaskin.net/NickelMenu/)):

1. Copy `KoboRoot.tgz` (NickelMenu) into `/Volumes/KOBOeReader/.kobo/`.
2. Unzip the KOReader zip into a new folder. Copy its `koreader` folder into `/Volumes/KOBOeReader/.adds/` (create `.adds` if it is missing). When you copy or archive on a Mac, set `COPYFILE_DISABLE=1`, so no `._` files are written.
3. Create the file `/Volumes/KOBOeReader/.adds/nm/koreader` with this one line:

   ```text
   menu_item:main:KOReader:cmd_spawn:quiet:exec /mnt/onboard/.adds/koreader/koreader.sh
   ```

4. On firmware 4.17 or newer, Nickel scans hidden folders such as `.adds`. The KOReader wiki says to stop that. Add these lines to `/Volumes/KOBOeReader/.kobo/Kobo/Kobo eReader.conf` (if the file or the `[FeatureSettings]` section already exists, add only the missing line):

   ```text
   [FeatureSettings]
   ExcludeSyncFolders=(\\.(?!kobo|adobe).+|([^.][^/]*/)+\\..+)
   ```

   Show the user the exact edit and ask before you write it.

5. Eject the Kobo in Finder, then unplug it. The Kobo installs NickelMenu and restarts. This takes a few minutes. When it is back, a "KOReader" item appears in the main menu (top-left; on firmware 4.23.15505 and newer, with NickelMenu 0.3.2 or newer, bottom-right).
6. Ask the user to tap KOReader once, to check that it starts, and then to quit it (menu > Exit), because the plugin goes into KOReader's folder on the next step. If KOReader does not start, stop and report what the screen shows.

Firmware updates do not remove NickelMenu (KOReader wiki), but an update may change things, so tell the user not to update the Kobo during this setup.

## Step 4: Install the OpenUI plugin

Reconnect the Kobo with USB. The Mac and the Kobo must be on the same Wi-Fi network later, and the plugin needs this Mac's address now. Ask, then run:

```sh
npx -y openui-kobo install
```

The default mount point is `/Volumes/KOBOeReader`. For another mount point, put it after `install`. The command copies the plugin into `.adds/koreader/plugins/openui.koplugin` and the handwriting fonts into `.adds/koreader/fonts/openui`, and writes `bridge-url.txt` with this Mac's address and port 8787. It prints that address. It replaces both folders on every run, so it is also the update command.

Check the printed line `Bridge: http://<address>:8787`:

- The address must be the Mac's Wi-Fi address (System Settings > Wi-Fi > Details, then TCP/IP). If it is different (a VPN, a cable adapter), run the command again with `--bridge-url http://<right address>:8787`.
- The address may change when the router gives a new one. A fixed address for the Mac in the router settings (a DHCP reservation) avoids that.

Eject the Kobo and unplug it.

## Step 5: Start it

1. On the Kobo, turn Wi-Fi on and join the same network as the Mac (Settings > Wi-Fi, or KOReader's network menu).
2. Tap KOReader in the main menu. The OpenUI canvas opens by itself when KOReader starts in the file browser. This is the setting "Open the canvas when KOReader starts" (on by default). If it did not open, use Tools > OpenUI canvas.
3. On the Mac, the first connection may show a macOS question about incoming connections for `node`. Tell the user to allow it.

## Step 6: Let Claude draw on the tablet (MCP server)

Claude starts the bridge itself when the MCP server is added. There is no separate program to run and nothing to keep open. If another Claude on the Mac already runs it, the second one shares it.

The bridge needs Node.js 24 or newer (`node --version`).

Claude Code. Ask, then run:

```sh
claude mcp add --scope user openui-tablet -- npx -y openui-kobo
```

A server added in a running session may need `/mcp` to reconnect, or a restart of Claude Code.

Claude Desktop. Open Settings > Developer > Edit Config (the file is `~/Library/Application Support/Claude/claude_desktop_config.json`; source: [MCP docs](https://modelcontextprotocol.io/docs/develop/connect-local-servers)). Add the server to `mcpServers`, keep any servers that are already there, then quit Claude Desktop completely and open it again:

```json
{
  "mcpServers": {
    "openui-tablet": {
      "command": "npx",
      "args": ["-y", "openui-kobo"]
    }
  }
}
```

If the server does not show up, look at `~/Library/Logs/Claude/mcp-server-openui-tablet.log`. If it says `spawn npx ENOENT`, Desktop could not find `npx`. Then use the full path from `which npx` as `command`.

The first start takes a few seconds, because npx downloads the package from npm.

The bridge does not answer the user's handwriting itself, and it needs no API key for that. The question goes to the user's own Claude Code session. That session must be started with the channel flag (Step 7).

Check: from the Mac, `curl http://<mac address>:8787/health` answers `ok` (the bridge runs while the MCP client is open). Then use the `state` tool of `openui-tablet`. It reports whether the Kobo is connected.

## Step 7: Start Claude Code with the channel flag

Tell the user to quit Claude Code and start it again like this, in a terminal:

```sh
claude --dangerously-load-development-channels server:openui-tablet
```

- The first time, Claude Code shows a warning. The user chooses **I am using this for local development**. Say that this is expected, because channels are a research preview and this server is not on Anthropic's list yet.
- It must be an interactive session. With `claude -p` the flag is ignored and nothing arrives.
- It needs a claude.ai login or a Console API key. On a Team or Enterprise plan, an admin must enable channels first ([Claude Code channels docs](https://code.claude.com/docs/en/channels)). On Pro and Max, no admin step is needed.
- The user starts Claude this way each time they want to answer the tablet. Without the flag, the Kobo shows `Waiting: connect a Claude session (openui-tablet)`, and the question is kept until a session connects.
- Claude Desktop has no channels. There, a question waits until a chat calls `wait_for_action`. Do not promise more.

Check: write a word on the Kobo and underline it. The answer appears under the writing after a few seconds. If it shows `Waiting: connect a Claude session`, the session was not started with the flag. Ask the user to restart it.

## Step 8: Optional, updates over Wi-Fi

Without this, each update needs the USB cable. With it, `install --ssh` updates the plugin over Wi-Fi. Ask the user if they want it. It uses KOReader's SSH server ([KOReader wiki, SSH](https://github.com/koreader/koreader/wiki/SSH)).

1. On the Mac: `ssh-keygen -t ed25519 -f ~/.ssh/kobo_ed25519 -N ""`. This is the key file the install command looks for (`KOBO_SSH_KEY` changes it).
2. Over USB, put the public key (`~/.ssh/kobo_ed25519.pub`) as one line in `.adds/koreader/settings/SSH/authorized_keys` on the Kobo. The file has no extension, and it must be a file, not a folder. Ask before you write it.
3. On the Kobo, in KOReader: Tools > More tools > SSH server (on KOReader v2026.07.1), and tick "SSH server". A message shows the Kobo's address. The default port in KOReader is 2222, which is also the install command's default (`KOBO_SSH_PORT` changes it). Leave "Login without password" off.
4. Update: `npx -y openui-kobo install --ssh <Kobo address>`.

On some KOReader versions the menu path may differ a little. If the entry is not under More tools, look under Tools > Network (the KOReader wiki names that path).

## How to use it (tell the user)

- Write on the canvas with the pen. Underline what you wrote, and Claude answers under your writing. The underline may have curled ends and a gentle arc.
- To get a new answer, write more close to the old one (within about 12 mm) and underline again. The answer is written again in place.
- To choose a follow-up or a button, circle it (or tap it).
- Tap a folded item (a section with an arrow) to open it.
- Strike through a card or item to remove it.
- Scribble over ink to rub it out.
- Settings: Tools > OpenUI settings. "Answer when I" has two choices, "Underline" (the default) and "Pause" (Claude answers when the pen has been away a moment).

## Troubleshooting

| Problem | What to check |
| --- | --- |
| The Kobo shows no answer | Is Wi-Fi on, and is the Kobo awake? An asleep Kobo or one with Wi-Fi off cannot reach the Mac. Is Claude Code open (it runs the bridge), and was it started with `--dangerously-load-development-channels server:openui-tablet` (Step 7)? |
| The Kobo says `Waiting: connect a Claude session (openui-tablet)` | No Claude session can take the question. Start Claude Code with the channel flag (Step 7). On Team or Enterprise, check that an admin enabled channels. |
| The Kobo cannot reach the Mac | The Mac and the Kobo must be on the same network. A VPN on the Mac, a guest Wi-Fi, or the macOS firewall can block devices on the local network. Allow `node` in System Settings > Network > Firewall. From another device on the Wi-Fi, `curl http://<mac address>:8787/health` should print `ok`. |
| The address is wrong or changed | On the Kobo: Tools > OpenUI settings > Bridge address, and type `http://<Mac address>:8787`. Or run `install` again with `--bridge-url`. |
| "port 8787 is used by another program" | Another program uses the port. Stop it, or set `BRIDGE_PORT` to another number (in the MCP server's environment) and set the same port in the Kobo's Bridge address. |
| Claude Desktop: `spawn npx ENOENT` | Use the full path of `npx` as `command`. |
| `install` says "No KOReader at ..." | The Kobo is not mounted, or KOReader is not installed (Step 3). |
| The canvas did not open on start | Tools > OpenUI canvas. Check that the setting "Open the canvas when KOReader starts" is on. When KOReader opens a book directly, the canvas does not open. |

## Sources checked on 15 Dec 2026

- Claude Code channels: https://code.claude.com/docs/en/channels and https://code.claude.com/docs/en/channels-reference (research preview, the development flag and its warning, interactive only, admin setting for Team and Enterprise).
- KOReader wiki, Installation on Kobo devices: https://github.com/koreader/koreader/wiki/Installation-on-Kobo-devices (the NickelMenu method, firmware 4.6 or newer, the `.adds/nm/koreader` line, the `ExcludeSyncFolders` line).
- NickelMenu: https://pgaskin.net/NickelMenu/ (install steps, "not currently compatible with firmware 5.x", tested on 4.20.14622 to 4.31.19086).
- KOReader release v2026.07.1 has the assets `koreader-kobo-v2026.07.1.zip` and `koreader-kobov5-v2026.07.1.zip` (GitHub API).
- KOReader wiki, SSH: https://github.com/koreader/koreader/wiki/SSH (menu path, port 2222 in its examples, `settings/SSH/authorized_keys`).
- Claude Desktop config path and format: https://modelcontextprotocol.io/docs/develop/connect-local-servers
- MobileRead, on NickelMenu and 5.x: https://www.mobileread.com/forums/showthread.php?t=374547 (a user reports going back to 4.45.x by turning off accessibility options; unconfirmed beyond that post).
