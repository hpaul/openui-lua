# Bridge

The Mac side of OpenUI on the Kobo, shipped as the npm package `openui-kobo` (the repository root is the package; this folder holds its code). A small HTTP server on the Mac with two uses on one port:

- chat mode: it passes the Kobo's conversation to Claude and streams the answer back as OpenUI Lang (`POST /turn`);
- tablet MCP server: an agent (Claude Code, Claude Desktop, any MCP client) draws OpenUI pages on the Kobo and gets the pen answers back (`POST /mcp`, see [Tablet MCP server](#tablet-mcp-server));
- Ask: the user writes on a page of the Kobo's document and lifts the pen; the tablet asks by itself (there is no Ask button). The page goes as an image to an agent that listens, or else to the bridge's own Claude, whose answer is written under the user's handwriting while Claude writes it (an edit of the asked page), or comes as a new page (`POST /kobo/ask`, see [Ask](#ask)). A button pressed on such an answer page goes the same way ([A page answers whoever wrote it](#a-page-answers-whoever-wrote-it)).
- New document: a clean slate on the Kobo, the old document archived ([New document](#new-document)).

Answers come from one of three sources (`BRIDGE_SOURCE`): the Claude API with a key (`api`), Claude Code's print mode with your Claude Code login (`claude-code`, no key, see [Claude Code source](#claude-code-source)), or a fake that replays an example file (`fake`).

The Kobo side is `hosts/koreader/stream.lua`.

## Run it

From the repository root. In development Node 24 runs the TypeScript directly (type stripping); the package runs the JavaScript that `npm run build` writes to `bridge/dist/` (Node does not strip types under `node_modules`, and `prepare` builds it on a git install).

```sh
npm ci            # once (also builds bridge/dist through prepare)
npm run fake      # no API call: replays an example file
npm start         # real model: the API key if set, else Claude Code (the `claude` command)
npm run typecheck
npm test          # node:test, against a fake tablet
npm run build     # bridge/dist, what the package's bin runs
```

The command line is `bridge/src/cli.ts` (`bridge/dist/cli.js` in the package, bin `openui-kobo`):

| Command | What it does |
| --- | --- |
| `openui-kobo` | The MCP server over stdio for the client that starts it, plus the bridge's HTTP port for the Kobo (see [Stdio mode](#stdio-mode)). With a terminal on stdin it prints the help instead. |
| `openui-kobo serve [--fake]` | The HTTP bridge only (`npm start`, `npm run fake`, `start.sh`). |
| `openui-kobo install [mount] [--ssh HOST] [--bridge-url URL]` | Copies the plugin onto the Kobo (`src/kobo-install.ts`; see `tools/kobo/README.md`). |
| `openui-kobo guide [name]` | Prints `skills/<name>/SKILL.md`, default `kobo-install`. |
| `openui-kobo --version` | The package version. |

The bridge keeps its files (`bridge.env`, the event log) in a state folder: `OPENUI_HOME` when set; in a git checkout the repository's `.local/`; else `~/.openui-lua/`.

The key comes from `ANTHROPIC_API_KEY`, or from `bridge.env` in the state folder (`.local/bridge.env` in a checkout; one line, `ANTHROPIC_API_KEY=...`). A variable already set in the shell wins over the file. The bridge never prints the key. Without a key, `npm start` uses Claude Code if the `claude` command is on `PATH` or in one of the usual places (`~/.local/bin`, `~/.claude/local`, `/opt/homebrew/bin`, `/usr/local/bin`, for clients such as Claude Desktop that start the bridge with a short `PATH`). Without either it still runs the tablet MCP server, and `POST /turn` and `POST /kobo/ask` answer 503.

To run it detached in the background (it outlives the terminal), with `BRIDGE_SOURCE` defaulting to `claude-code`:

```sh
bridge/start.sh          # start, unless it already answers on the port
bridge/start.sh status
bridge/start.sh stop     # only the process this script started
```

Log: `.local/bridge.log`; process id: `.local/bridge.pid`.

To run it with your Claude Code login in a terminal pane (stop any other bridge on port 8787 first, with Ctrl-C in its pane):

```sh
cd ~/source/openui-lua && CLAUDE_CONFIG_DIR="$HOME/.claude-sogood" BRIDGE_SOURCE=claude-code npm start
```

The repository's `.envrc` already sets `CLAUDE_CONFIG_DIR` when direnv is on; the command sets it anyway, so it works in any pane.

At start the bridge prints the addresses the Kobo can use, for example `http://192.168.1.171:8787/turn`.

| Variable | Default | Meaning |
| --- | --- | --- |
| `BRIDGE_PORT` | `8787` | Port, on all interfaces (`BRIDGE_HOST`, default `0.0.0.0`). |
| `BRIDGE_SOURCE` | see above | `api`, `claude-code` or `fake`. `--fake` and `BRIDGE_FAKE=1` win over it. |
| `BRIDGE_CLAUDE_BIN` | `claude` on `PATH`, else the usual places | The Claude Code executable for `claude-code`. |
| `BRIDGE_MODEL` | `claude-opus-5-5` | Model. |
| `BRIDGE_EFFORT` | `medium` | `low`, `medium`, `high`, `xhigh` or `max`. |
| `BRIDGE_MAX_TOKENS` | `16000` | Output limit, thinking included (API source only). |
| `BRIDGE_FAKE` | unset | `1` is the same as `--fake`. |
| `BRIDGE_FAKE_FILE` | `tests/fixtures/pages/cafe/1-try.oui` | File replayed in fake mode, relative to the repository. |
| `BRIDGE_FAKE_CPS` | `300` | Characters per second in fake mode. |
| `BRIDGE_FAKE_CHUNK` | `6` | Characters per chunk in fake mode. |
| `BRIDGE_PAGE_CPS` | `300` | Characters per second at which an MCP page is paced out to the Kobo. |
| `BRIDGE_PAGE_CHUNK` | `6` | Characters per chunk of an MCP page. |
| `BRIDGE_EVENTS_FILE` | `kobo-events.jsonl` in the state folder | The tablet event log. |
| `OPENUI_HOME` | see above | The state folder. |

## Protocol

`POST /turn` with a JSON body:

```json
{ "turns": [
  { "role": "user", "text": "Hotel in Funchal?", "images": ["<base64 PNG>"] },
  { "role": "assistant", "text": "root = Card([...])" },
  { "role": "user", "images": ["<base64 PNG>"] }
] }
```

Each turn needs `text` or `images` (images only on user turns, base64 without a `data:` prefix). The last turn must be a user turn. The body may be at most 20 MB.

The answer is `200`, `text/plain; charset=utf-8`, in HTTP/1.1 chunked encoding, one chunk per text delta from the model. Before the first chunk, an error comes back as a short plain-text body with status 400, 404, 405, 413 or 502. After it, the bridge logs the error and closes the connection without the last chunk, so the client sees a cut reply as an error.

`GET /health` answers `ok`, to test the network from the Kobo.

Each turn writes one log line, for example:

```
turn model=claude-opus-5-5 in=21 cache_read=11000 cache_write=0 out=345 stop=end_turn first=4.20s total=9.80s bytes=665
```

`first` is the time from the request to the first chunk, `total` to the end.

## Stdio mode

`openui-kobo` with no arguments is what an MCP client starts (`claude mcp add --scope user openui-tablet -- npx -y openui-kobo`, or `npx -y github:hpaul/openui-lua` before the package is published). `src/stdio.ts`:

1. It tries to bind the bridge's port (`BRIDGE_PORT`, default 8787). Bound: this copy is the owner and runs the whole bridge in its process, the Kobo routes and its own Claude included.
2. The port is taken: it asks `GET /bridge`. A live bridge answers `{"name": "openui-kobo", "version", "pid"}`, and this copy forwards to it. Anything else: it writes `port 8787 is used by another program; set BRIDGE_PORT to another port` to stderr and exits 1.
3. In both roles each JSON-RPC line from stdin is POSTed to `http://127.0.0.1:PORT/mcp` (the stateless endpoint above), and each message of the reply is written to stdout as one line. So a second Claude session shares the first one's bridge and tablet.
4. When the owner's client ends, the owner closes; a forwarder's next call cannot connect, so it binds the port itself and sends the call again. A call cut in the middle is not sent again (a `show` would draw twice): it answers an error that says to call again. The bridge's memory (page history, asks) starts afresh, as after a restart; the tablet keeps its document and reconnects to the same URL.
5. stdout carries only JSON-RPC; every log line goes to stderr (Claude Desktop writes it to `~/Library/Logs/Claude/mcp-server-openui-tablet.log`).

When stdin closes, the calls under way get up to 10 s to finish; SIGTERM stops at once.

## Tablet MCP server

`POST /mcp` is an MCP server over Streamable HTTP (`@modelcontextprotocol/sdk`, stateless: one server per request). It answers only this machine: the peer address must be loopback, the `Host` header `localhost` or `127.0.0.1`, and an `Origin` header, if any, local too (`src/mcp.ts`, `localOnly`). The Kobo routes stay on the LAN.

Register it in Claude Code with `claude mcp add --transport http openui-tablet http://localhost:8787/mcp` when a bridge already runs, or let the client start it (see [Stdio mode](#stdio-mode)).

The tablet keeps a document, like a paper notebook: every page the agent shows is added at the end and the tablet turns to it, and the user turns back and forth with the page buttons. On any page the user may draw (the ink stays), rub ink out, and strike out components to remove them (hidden in place, nothing moves). The user may add blank pages to draw on. Answers (button presses) count only on the agent's latest page, and a press on a page the bridge's Claude wrote goes to that Claude, not to the agent, unless an agent is listening (see [Ask](#ask)). The bridge keeps what it knows of the document, at most 200 pages (`MAX_HISTORY` in `src/tablet.ts`): each page's text, and the latest form state, removed components and image the tablet sent.

| Tool | Input | Result |
| --- | --- | --- |
| `show` | `openui` (OpenUI Lang, at most 20,000 characters) | Adds the page at the end of the document. Returns once the tablet has the whole page; an error after about 10 s without a tablet (the page is kept). |
| `ask` | `openui`, `timeout_s` (default 300, at most 3600) | Adds the page, then waits for the user's next action: a text summary with the action (`type`, `humanFriendlyMessage`, `params`, `formName`), the `formState`, one PNG image per field written by hand, and last a PNG of the whole page as drawn. It also names other pages the user changed meanwhile. On timeout, a note. |
| `wait_for_action` | `timeout_s` | The next action on the agent's latest page (one that came while nobody waited comes at once). Works before the first page too. |
| `edit_page` | `page` (number or id; default the last page), `patch` (at most 20,000 characters) | Changes the page in place with an OpenUI edit-mode patch (OpenUI spec section 7): a statement with an existing name is replaced in place, a new name is appended, `x = null` deletes a statement, statements `root` no longer reaches are dropped. Returns once the tablet has merged the patch. With no tablet the edit is kept and applied on connect, in order with new pages. A blank page the user wrote on can be edited too: the patch is then the whole program. |
| `state` | none | The latest page's text, the number of pages, whether a tablet is connected, when it was last seen, the latest `formState`. |
| `list_pages` | none | One line per page, oldest first: number, id, title (the first string in its text), blank page or not, user ink, removed count, image or not, last change, edits applied; then the same as JSON. |
| `read_page` | `page` (number from `list_pages` or id; default the last page) | The page's text, latest form state, removed components (statement name and type), whether it has user ink, edits applied and edits still on the way (their patches), and its latest image (a PNG of the page as drawn, when the tablet sent one). |
| `new_document` | none | Starts a new, empty document (see [New document](#new-document)). A `wait_for_action` under way ends with a note. Says whether the tablet archives now or on its next connect. |

An `ask` or `wait_for_action` call makes the agent a listener: while it is under way, and for `agentGraceMs` (20 s) after it ends, the user's asks and presses on answer pages go to the agent as an action of type `ask` (page number, form state, field-ink PNGs, page PNG, the page's current program). See [Ask](#ask).

Resources: `openui://system-prompt` (`system-prompt.txt`, the OpenUI Lang reference), `openui://eink-note` and `openui://kobo-install` (the install guide, `skills/kobo-install/SKILL.md`). Prompts: `openui-tablet` (the first two) and `kobo-install` (the guide, for a client without a shell). While `ask` or `wait_for_action` waits, the server sends progress notifications every 10 s to clients that send a progress token.

The Kobo routes (`src/kobo.ts` has the details):

- `GET /kobo/listen?have=<page id>`: long poll. A page other than `have` comes as `200`, `X-OpenUI-Page: <id>`, the text in small chunks at `BRIDGE_PAGE_CPS`. Otherwise `200`, `X-OpenUI-Page: none` at once, and the empty body ends after 25 s or when a page comes. The Kobo asks again at once with the last page it drew whole; that request is the bridge's receipt for `show`. A page's head also has `X-OpenUI-Kind: answer` (Claude's answer to the user) or `agent` (an agent's `show` or `ask`). An edit (`edit_page`, or Claude's answer as an edit) comes the same way, in order with the pages: an agent's edit paced like a page, Claude's answer while Claude writes it (a live edit, logged `"live": true`; a reconnect gets the text so far, then the rest); `X-OpenUI-Page` is the edit's own id (so `have` acknowledges it like a page), `X-OpenUI-Edit` is the page it changes, `X-OpenUI-Kind` says who wrote it, and the body is the patch. Pages and edits made while the tablet was offline arrive in order, each edit after its page. After an agent's `new_document`, every head carries `X-OpenUI-Reset: <token>`.
- `POST /kobo/action`: `{ "page", "type", "humanFriendlyMessage", "params", "formName", "formState", "ink": [ { "id", "name", "png" } ], "pagePng" }`. `pagePng` is the whole page as drawn (grey PNG, longer side at most 1120 px). On an agent's page it goes to `wait_for_action`; on an answer page the bridge makes it the next turn of Claude's conversation instead.
- `POST /kobo/event`: `{ "page", "gesture", "action", "target" }`, one per recognized pen gesture.
- `POST /kobo/page`: `{ "page", "kind": "claude" | "blank", "change", "number", "count", "ink", "removed": [ { "path", "name", "type" } ], "formState", "png" }`, a change the user made on a page of the document (a blank page added, ink kept or rubbed out, components removed, a form changed). After an edit the tablet reports with `"edit": "<edit id>"` and `"text"` (the merged program, which becomes the page's text), or `"editError"` (why it did not apply the edit). When an answer did not fit, the tablet reports the page with `"change": "split"` and its new `"text"`, and the continuation page it added right after with `"change": "continued"`, `"continues": "<page id>"` and its `"text"` (it answers like the page it continues; see [What does not fit](#what-does-not-fit)). The Kobo sends it a few seconds after the last change, or at once when the user turns the page; fire-and-forget.
- `POST /kobo/ask`: the same body as `/kobo/page`, with `png` required and `"ask"` in `change`, and `"fieldInk": [ { "id", "name", "png" } ]` (the handwriting of fields, as an action's `ink`), `"auto": true` (the tablet asked by itself) and `"space": { "lines", "px", "width" }` (the room left under the user's lowest ink, see [Ask](#ask)). With `"action": { "type", "humanFriendlyMessage", "params", "formName" }` it is a press on an answer page (`png` may then be left out). The reply is `page <id>` (Claude writes a new page), `edit <id>` (Claude writes an edit of page `<id>`) or `agent` (an agent that listens got it). See [Ask](#ask).
- `POST /kobo/new-document`: `{ "archived", "archives", "doc" }`, the user started a new document; the bridge starts afresh. A second POST with the same `doc` (a retry) does nothing. With `"reset": "<token>"` the Kobo only reports that it archived its document for an agent's `new_document`. Fire-and-forget.

Every tablet event is one JSON line in the event log (`.local/kobo-events.jsonl` in a checkout) (`connect`, `page`, `edit` (queued), `edited` (merged by the tablet), `edit-error`, `delivered` (may carry `edit`), `gesture`, `action`, `page-report`, `ask` (with `to=agent|background`, `auto` and `lines`), `answer`, `ask-error`, `new-document`, `document-archived`, `disconnect`), without image data (image sizes only, as `"png":"84 KB"`). Follow it with `tail -n 0 -F .local/kobo-events.jsonl`.

`list_pages` and `read_page` show Claude's answer pages ("written by the bridge's Claude when the user asked on page 3", "continues page 4") and which pages the user asked about.

## Ask

There is no Ask button: the paper answers the user's writing (`hosts/koreader/asker.lua`, timing rules in `hosts/koreader/paper.lua`).

1. The user writes free ink on a page (ink that stays on the paper; not marks on components, not handwriting in a form's fields). When the pen has left the screen, with no pen frame at all, hovering included, for `AUTO_ASK_PAUSE` (1.5 s), the tablet asks about that page. `READING_SIGN` (0.3 s) after the pen left, the pen scribble already starts right under the user's lowest ink, where the answer will go, and the status line says `Claude is thinking…` while the question is on its way.
2. It posts the page to `POST /kobo/ask` (`hosts/koreader/stream.lua`, `stream.ask`) with `"auto": true`: a PNG of the whole page as drawn, its form state, its removed parts, the handwriting of its fields (`fieldInk`), and `space`: how many short lines of prose (`lines`, at the page's type size) and pixels (`px`) are left below the user's writing.
3. The bridge (`src/ask.ts`) records the page and the ask in its page history and decides who answers (below). The message to Claude, and the agent's `ask` action, say that the user wrote by hand and lifted the pen, that the answer appears directly under their handwriting, "About N short lines fit below the user's writing (P px at this page's type size); keep the answer inside that, or the rest moves to a new page", and to refer to the user's words briefly, never restating the question.
4. The bridge's Claude answers on the page with an edit, which streams to the tablet while Claude writes it (a live edit). The tablet draws it as it comes, like a page: each part as soon as its statement is complete, a pencil underdrawing for parts named but not written yet, text line by line, the pen scribble at the writing point, batched refreshes; the status line says `Claude is writing`. When the patch is whole the tablet merges it as OpenUI's edit mode says (spec section 7); that merge is what the page keeps. An answer as a new page is drawn the same way.

If the user writes again before the answer's first text, the tablet drops the request, the bridge stops Claude (the child process ends), and the page is asked about again after the next pause. Writing while the answer is drawn is asked about after it, under the newest ink. A page is asked about only when it has new free ink since the last ask. The plugin's setting OpenUI settings > Auto-answer (`openui_auto_ask`), or `OPENUI_AUTO_ASK=0` in the emulator, turns this off.

Who answers: an agent that **listens** (an `ask` or `wait_for_action` call under way, or one that ended less than `agentGraceMs` = 20 s ago) gets the ask as an action of type `ask` (with `auto` and `space`), and the reply is `agent`. If no call picks it up within `agentPickupMs` (20 s, counted from a call that finds none under way), the bridge's Claude answers after all. Both values are `TABLET_DEFAULTS` in `src/tablet.ts`, not environment variables.

The bridge's Claude answers on the asked page by default: its answer starts with a fenced block tagged `openui-edit` that holds an edit patch (`EDIT_FENCE` in `src/ask.ts`; the reply is `edit <id>`), or it is a new page in plain OpenUI Lang (`page <id>`). When the bridge does not have the page's program, it answers with a new page.

The conversation is the document's asks, oldest first: each asked page's image (with a line that says which page it was and its form state) as a user turn, and the OpenUI text of Claude's answer page as the assistant turn. Only asks with a whole answer count.

### A page answers whoever wrote it

A button or follow-up pressed on one of Claude's answer pages goes the same way as an ask: to an agent that listens, else to the bridge's Claude as the next turn of its conversation. The Kobo knows an answer page from `X-OpenUI-Kind: answer` on the listen (and from its own ask's reply), and keeps it in its document (`answer` in `doc.json`). It sends the press like an ask: `POST /kobo/ask` with the page report, the page PNG, the form state and `action`. For the bridge's Claude, the bridge records it, sends the user turn (the press's `humanFriendlyMessage`, `params` and form state as text, with the page image) and resumes the Claude Code session, and Claude's answer streams as a new answer page or an edit. The press mark, the one-answer guard (30 s) and the status lines (`Claude is thinking…`, `Claude is writing`) are the same as for an ask. A press that still comes as `POST /kobo/action` for a page the bridge knows as an answer page (an older Kobo document without the mark) is turned into the same turn. On an agent's page (`show`, `ask`) a press goes to `POST /kobo/action` and `wait_for_action`.

### What an edit does to the page

The tablet merges the patch with the core (`openui.merge`), redraws the page in place and refreshes only what changed (`hosts/koreader/doc.lua`). Parts the edit adds are drawn below the user's lowest ink.

- Free ink stays where it is.
- Field ink follows its field. If the field is deleted or changes type, the handwriting stays on the page as free ink.
- Struck-out parts stay hidden while they are unchanged. An edit that changes or deletes the part drops the removal.
- Pressed marks follow their button.
- Form state is kept by field name.

Limits: one ask at a time (a second gets `409`); on the Kobo, a press is sent once per page within 30 s (`RESEND`), and nothing is asked while a page or an edit streams. If the Kobo drops the request before Claude writes, the turn is cancelled. A page from an agent (`show`, `ask`) while Claude writes stops Claude; the answer keeps what was written. An error after the answer started is logged (`ask-error`); the page keeps what was written. Before that, the status line shows `Claude could not answer: ...`, and the page may be asked again at once.

### What does not fit

Nothing is cut off. When an answer (an edit or a new page) is whole and still runs past the bottom of the screen, the tablet splits the page's root container at the first child that does not fit: that child and the rest move to a new page right after it, which starts with a small "continued" note, and the page ends with "continued on next page" (`fitPage` in `hosts/koreader/paper_app.lua`, `paper.split` in `hosts/koreader/paper.lua`). Both programs are the page's program with `root` re-declared and merged by the core, so each keeps the statements it needs (state statements included) and parses without errors. What the user did on the moved parts (struck out, handwriting, pressed marks) and the form state go with them; the free ink stays. A continuation page answers like the page it continues: presses on an answer's continuation go to Claude, actions on an agent's continuation go to the agent as actions on its page.

## New document

A clean slate, for example before recording a demo. Nothing is deleted.

- On the Kobo, hold a finger on the `✕` in the header for about 1 s (`NEW_DOC_HOLD` in `hosts/koreader/paper_app.lua`; KOReader's `hold` gesture comes after 0.5 s and the app waits the rest). A card asks "Start a new document? The current one is archived." with **Yes** and **No**, for the pen or a finger. A plain tap on `✕` still closes the app.
- Yes saves the document and moves its files (`doc.json` and every page file) to `openui-doc/archive/<UTC time>/`, for example `archive/20261212T140405Z/` (`hosts/koreader/doc.lua`, `doc.archive`; a rename, not a copy). Archives are never removed; the log line says how many there are. Then the document starts empty at page 1, and the status line says `waiting for Claude`, as on a fresh install. The Kobo posts `POST /kobo/new-document` through its outbox (5 tries).
- The bridge drops its page history, the ask conversation, the page on show (a live answer stops) and the Claude Code session mapping, so the next ask starts a new conversation. It logs `new-document` with the Kobo's archived page count.
- The `new_document` tool does the same from the agent's side. The bridge then sets a new token, sent as `X-OpenUI-Reset` on every listen answer; held listens end at once, so a connected Kobo archives within a moment, and an offline one on its next connect. The Kobo remembers the token (`reset` in `doc.json`), so it acts once per token, and reports back with `POST /kobo/new-document` and `reset` (logged as `document-archived`).

## Claude Code source

`src/claude-code.ts` runs Claude Code (`claude`, tested with 2.1.346) once per turn, and forwards each text delta as it arrives. It uses the Claude Code login in `CLAUDE_CONFIG_DIR` (the bridge's environment; `~/.claude` when unset), not an API key: `ANTHROPIC_API_KEY` is removed from the child's environment. **Every turn counts against that account's Claude plan** (its usage limits), like a Claude Code prompt.

The command, per turn:

```sh
claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages \
  --tools "" --safe-mode --model <BRIDGE_MODEL> --effort <BRIDGE_EFFORT> \
  --system-prompt "<system-prompt.txt + eink-note.txt + edit-note.txt>" --session-id <uuid> | --resume <uuid>
```

- One stream-json line on stdin: the user turn, images first, then text. The bridge reads `stream_event` text deltas, the model from `system`/`init`, and tokens and errors from the `result` line.
- `--tools ""`: no tools. `--safe-mode`: no CLAUDE.md, skills, plugins, hooks or MCP servers. The child runs in a neutral folder (`$TMPDIR/openui-bridge-claude-code`), so no project settings apply. Claude Code still adds a short environment block, the model's name, the date and the account's email to the context; nothing else (checked in a session transcript).
- Conversation memory: each turn is a Claude Code session, kept on disk. When the next request's earlier turns are the conversation that session holds (same texts and images), the turn resumes it and sends only the new turn; the system prompt is then read from the cache. Otherwise (a new bridge process, a failed turn, a different history) it starts a new session and sends the earlier turns in one message, with the images of the last 4 user turns. This works for `POST /turn` too.
- Named limits (`CLAUDE_CODE_LIMITS`): 170 s to the first text, 60 s of silence, 600 s per turn; then the child is stopped (SIGTERM, SIGKILL 2 s later). A client that goes away stops it too.
- The log line has `session=new|resume|replay` and the tokens from the result, for example `ask model=claude-opus-5-5 session=resume in=4 cache_read=18927 cache_write=601 out=389 stop=end_turn first=1.45s total=5.07s bytes=835`.
- Privacy: Claude Code keeps each session's transcript, page images included, under `$CLAUDE_CONFIG_DIR/projects/` (the folder named after `openui-bridge-claude-code`), and removes old ones by its own cleanup setting.
- `BRIDGE_MAX_TOKENS` does not apply (print mode has no such flag).

`test/fake-claude.ts` stands in for `claude` in the tests. To try the ask flow without a model, run the bridge from the repository root with `BRIDGE_SOURCE=claude-code BRIDGE_CLAUDE_BIN=$PWD/bridge/test/fake-claude.ts FAKE_CLAUDE_TEXT=<file.oui>` (a fenced `openui-edit` patch shows the live edit; `FAKE_CLAUDE_CHUNK` and `FAKE_CLAUDE_DELAY_MS` set its pace), and write on a page in the emulator with the right mouse button.

`node bridge/test/e2e-client.ts show|ask <file.oui> [timeout_s]` or `node bridge/test/e2e-client.ts state` calls the tools like an agent.

## Request to Claude

For the API source, `src/reply.ts` streams with `client.beta.messages.stream` from `@anthropic-ai/sdk` (pinned in `package.json`) and forwards every `text` event. Thinking is left at the model's default (adaptive; its text is not returned). Two settings beyond the model, effort and `max_tokens`:

- The system prompt carries a cache breakpoint, so turns after the first read its 42,000 characters from the cache instead of paying for them in full.
- No refusal fallback: if the model declines, the refusal reaches the Kobo as it is.

## System prompt

The system prompt is three text blocks (`SYSTEM_FILES` in `src/reply.ts`):

1. `system-prompt.txt`: OpenUI's chat system prompt, unchanged.
2. `eink-note.txt`: written for this project. It tells the model that the answer is drawn by hand on a small e-ink tablet, directly under the user's handwriting, within the room the message gives, and sets the answer style: components the user can act on with the pen (Table, charts, RadioGroup or CheckBoxGroup in a short Form, ListBlock, Steps, TagBlock, a short Form to ask back), text only as short labels or one short sentence, the answer first, plain easy English, no filler, at most 3 list items or table rows unless asked, at most 2 follow-ups. The MCP server's instructions and tool descriptions carry the same rules for agents (`STYLE` and `ON_THE_PAGE` in `src/mcp.ts`).
3. `edit-note.txt`: how to answer on the asked page with an `openui-edit` fenced patch (append after what is there, root first and then each new part in reading order so the tablet draws each part as it is complete, whole program on a blank page, a new page only when the page is full or a new topic fits better), followed by OpenUI's own edit-mode rules (spec section 7).

### Where `system-prompt.txt` comes from

OpenUI builds the chat prompt with `openuiChatLibrary.prompt(openuiChatPromptOptions)` (`packages/react-ui`, used for example by `packages/assistant-ui/src/instructions.tsx`). `library.prompt(options)` (`packages/lang-core/src/library.ts`) calls `generatePrompt({ root, components, componentGroups, ...options })` from `packages/lang-core/src/parser/prompt.ts`.

The file was generated once with that code, from the OpenUI repository at commit `d347e541969ff2757e9f699977e5177bbfa3eb97`:

- library: `examples/library/openui-chat.json` in this repository, the unchanged copy of OpenUI's `docs/generated/chat-system-prompt.spec.json` (sha256 `34c125678869bc6018bc3c8b509c02ffa14234fd332eec969a70317a78af5472`), without its `schema` key, which `library.prompt()` does not pass either;
- options: `openuiChatPromptOptions` (`examples` and `additionalRules`) from `packages/react-ui/src/genui-lib/prompt-options/index.ts`, no preamble, so OpenUI's default preamble is used;
- run with `tsx` 4.23.15 and `zod` 4.4.3 (the version OpenUI's lockfile gives lang-core), telemetry off (`OPENUI_TELEMETRY_DISABLED=1`).

The generator also checked that `generateSystemPrompt({ library: spec, promptOptions: openuiChatPromptOptions })` gives the same text. Result: 42,056 characters, no final newline, sha256 `6f59ee0dbe550e6554fd5c7ed21911510d7675d3d9f1f21fb2ed9bad894084a4`.

To generate it again, copy `packages/lang-core/src` and `packages/react-ui/src/genui-lib/prompt-options/index.ts` from the OpenUI clone into a folder with `zod` and `tsx` installed, and run:

```ts
import { readFileSync, writeFileSync } from "node:fs";
import { generatePrompt } from "./lang-core/src/parser/prompt.ts";
import { openuiChatPromptOptions } from "./react-ui/prompt-options.ts";

const { schema: _schema, ...spec } = JSON.parse(readFileSync(process.argv[2], "utf8"));
writeFileSync(process.argv[3], generatePrompt({ ...spec, ...openuiChatPromptOptions }));
```
