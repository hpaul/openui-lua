# tools/kobo

Development tooling for the Kobo (KOReader over Wi-Fi). Nothing here is
installed on the device.

| Script | What it does |
| --- | --- |
| `bench.sh HOST` | Runs the canvas benchmark inside KOReader and prints the results. |
| `mirror.sh HOST` | Shows the Kobo's screen live on the Mac; `--record FILE.mp4` also saves it as a video. |
| `watch.sh HOST` | A plain live feed of the canvas's events and the bridge's (Claude's) answers. |

The plugin itself is installed with `node bridge/src/cli.ts install [mount]` or
`install --ssh HOST` from the repository root (`npx -y openui-kobo install`
without a clone; see `bridge/src/kobo-install.ts`).

All of them need KOReader's SSH server on the Kobo (Tools > More tools >
SSH server) and the key in `~/.ssh/kobo_ed25519` (`KOBO_SSH_KEY`,
`KOBO_SSH_PORT` change them). `mirror.sh` and `watch.sh` also take the
address from `KOBO_HOST`, so `export KOBO_HOST=192.168.1.174` once is enough.

## Record a demo

The mirror and the feed run side by side on the Mac while you use the Kobo.

1. Start the bridge as usual (`bridge/start.sh`, or in its Rex pane) and
   open Tools > OpenUI canvas on the Kobo.
2. Start the mirror. In Rex it draws in its own pane, below the current one:

   ```sh
   rex split -b "$REX_BLOCK" --split=below -- tools/kobo/mirror.sh 192.168.1.174
   ```

   Outside Rex, `tools/kobo/mirror.sh 192.168.1.174` opens a window titled
   "Kobo" (built with `swiftc` the first time, which needs the Xcode command
   line tools). Add `--window` or `--term` to choose.
3. Start the feed in another pane:

   ```sh
   tools/kobo/watch.sh 192.168.1.174
   ```

4. Place the mirror and the feed side by side, then press Cmd+Shift+5 and
   choose "Record Selected Portion" around both. Stop the recording from the
   menu bar.
5. For a clean video of the Kobo's screen alone (to edit later), add
   `--record ~/Movies/kobo-demo.mp4` to the mirror. The file has 30 frames
   per second at the Kobo's full size (1264 x 1680), and its time is real
   time, so it lines up with the screen recording.
6. Stop the mirror and the feed with Ctrl-C (or `q` in the mirror's pane, or
   by closing the window). The mirror stops its loop on the Kobo and checks
   with `ps` that none is left.

To check that the pane or the window can show pictures, without the Kobo:

```sh
rex split -b "$REX_BLOCK" --split=below -- tools/kobo/mirror.sh --test
```

A black bar should move down the picture, a row of blocks at the bottom
should grow, and the status line should count frames (5 a second).

## What the mirror costs the Kobo

The loop on the Kobo (`demo/grab.lua`, under KOReader's own LuaJIT, at the
lowest priority) compares the screen with the last frame it sent, 5 times a
second while it changes and twice a second when it is still, and sends only
the rows that changed, in grey, compressed with zstd. When the screen is
still it uses about 1 % of the Kobo's one processor core. A change reaches
the Mac 0.1 to 0.6 s after KOReader draws it (the first change after a still
moment is the slowest); e-ink takes a similar time to show it on the Kobo.
With `--record`, ffmpeg uses about a sixth of one Mac core.

If the Wi-Fi drops, the mirror keeps the last picture (and the recording
keeps running), says so, and reconnects by itself every 3 s.

## The feed

`watch.sh` prints one line per event, with the local time:

```
14:18:50 kobo   new ink card ink-11
14:18:56 kobo   pen rested 1.5 s: ink-11 is written, asking
14:18:56 kobo   ask sent for ink-11 (room for 8 lines)
14:18:57 bridge ask received for the ink of ink-11 (2 KB picture) -> Claude thinking...
14:18:59 bridge Claude starts writing mxnc6kvf-4 (2.2 s after the ask), streaming to the Kobo
14:18:59 kobo   answer mxnc6kvf-4 placed: region r1 below
14:19:00 kobo   answer mxnc6kvf-4 drawn: 2 batches in 1.7 s
14:19:01 bridge done in 4 s: mxnc6kvf-4, 436 characters (first text after 2.2 s)
```

About 3 s after an answer is complete, a line such as `answer mxnc6kvf-4
shows Card, Table, FollowUpBlock` names its components (read from the
answer's card file on the Kobo).

The `kobo` lines come from KOReader's log on the Kobo (`crash.log`, read
over SSH); the `bridge` lines from `.local/kobo-events.jsonl`. Lines wait
about a second so the two sources come out in time order. `--last 200`
starts with the last 200 lines of each log; `--all` also shows the lines the
feed does not know. Without a HOST it shows only the bridge.
