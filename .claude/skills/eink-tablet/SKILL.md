---
name: eink-tablet
description: Use the user's Kobo e-ink tablet as paper through the openui-tablet MCP server. Load this whenever the user mentions the tablet, the Kobo, e-ink, the paper, the pen, handwriting, or drawing or asking things on the tablet, or wants a page shown, a question asked, or an answer read from it.
---

# E-ink tablet as paper

## What it is

A Kobo Libra Colour (7 inch, 300 ppi, 1264x1680, e-ink, slow refresh, mostly grayscale) running KOReader with our openui-lua plugin. It draws OpenUI Lang pages by hand (handwriting fonts, rough strokes). The user answers with a pen.

The tablet keeps a **document**, like a paper notebook:

- Every page you `show` or `ask` is added at the end, and the tablet turns to it. Pages from the bridge's own Claude and blank pages the user adds also join it.
- There is no Ask button. When the user writes free ink on a page and the pen leaves the screen for 1.5 s (no pen frame, hovering included), the tablet asks about that page by itself (`"auto": true`). If they write again before the answer's first text, that ask is cancelled and made again after the next pause. To ask again, the user writes more.
- An answer that does not fit the screen continues on a new page right after it ("continued on next page" / "continued"). Nothing is cut off.
- The user's ink stays on the page. A strike-through removes a component (it is hidden in place, nothing moves).
- Pages shown while the tablet was offline all arrive in order, and an edit arrives after its page. Remote (document) pages are drawn bigger (type scale 1.2).
- The document survives closing the demo.

## Start and check

1. `tools/bridge/start.sh status` tells you if the bridge answers on port 8787.
2. Not running: `tools/bridge/start.sh` starts it detached. Default reply source is `claude-code` (the user's Claude Code login from `CLAUDE_CONFIG_DIR`). Log: `.local/bridge.log`. Ask before restarting a running bridge: other sessions share it.
3. The MCP server `openui-tablet` (`http://localhost:8787/mcp`) is registered for this project. `/mcp` shows it.
4. On the Kobo the user opens KOReader > Tools (wrench) > OpenUI demo. The example `remote` is the document.
5. Call `state`. If it says "not connected": the demo is closed, the Kobo sleeps, or Wi-Fi is off after sleep (KOReader's "Restore Wi-Fi connection on resume" is on). Ask the user to wake it or open the demo.

## Tools

| Tool | Input | Result |
| --- | --- | --- |
| `show` | `openui` (max 20,000 chars) | Appends a page. Returns when the tablet has all of it. Error after ~10 s with no tablet (the page is kept and drawn on connect). |
| `ask` | `openui`, `timeout_s` (default 300, max 3600) | Appends the page, then waits for the user's next action. |
| `wait_for_action` | `timeout_s` | Next action on your latest page; one that came earlier returns at once. Works before the first page too. |
| `edit_page` | `page` (number or id; default last), `patch` (max 20,000 chars) | Changes the page in place with an OpenUI edit-mode patch (spec section 7): a statement with an existing name replaces it, a new name is appended, `x = null` deletes it, statements root no longer reaches are dropped. Returns once the tablet has merged it. Offline: the edit is kept and applied on connect, in order. |
| `state` | none | Latest page text, page count, connected or not, last seen, latest `formState`. |
| `list_pages` | none | One line per page, oldest first: number, id, title, blank or not, ink, removed count, image or not. Also JSON. Shows edits applied. |
| `read_page` | `page` (number or id; default last) | Page text (edits applied), form state, removed components, ink flag, the page image as drawn, and any edit still on its way (its patch). |
| `new_document` | none | Archives the tablet's document and starts empty. Only when the user asks for a fresh start. |

What an answer from `ask` or `wait_for_action` contains:

- A text summary: the action (`type`, `humanFriendlyMessage`, `params`, `formName`) and the `formState`.
- One PNG per field written by hand. That field has the value `"(handwriting)"` in `formState`. Read the text from the image.
- Last, one PNG of the whole page as drawn: the user's free ink included, removed parts hidden.
- A note when the user changed other pages meanwhile. Use `read_page` on them.

An action of type `ask` (the user wrote on a page and lifted the pen, or pressed a button on an answer page) carries the page number, `formState`, field-ink PNGs, the page PNG, the page's current program, `auto`, and `space`: about how many short lines fit below the user's writing. See "Who gets the answer".

Timeout and replacement notes: on timeout, call `wait_for_action` to keep waiting. If you add a newer page, answers come from that one.

Answers count only on your latest page. If the user wrote or drew on an older page or a blank page, find it with `list_pages` and look with `read_page`.

Other MCP parts: resource `openui://system-prompt` (OpenUI's official chat library prompt, the language reference), resource `openui://eink-note` (how pages look and how the user answers), prompt `openui-tablet` (both). Read `openui://system-prompt` before your first page.

## Answer on the page

By default answer with `edit_page` on the page the user wrote or asked on. Do not add a new page.

- Parts an edit adds are drawn below the user's lowest ink, so the reply appears under their writing. Keep it within the lines the ask says are left.
- Write `root` first, then each new part in reading order: the tablet draws each part as soon as its statement is complete (an edit is paced to the tablet like a page).
- To append, re-declare `root` (or the container you add to) with the new parts at the end, and keep every existing name:

```
root = Card([head, form, reply])
reply = Callout("info", "Answer", "Fish today.")
```

- A blank page the user wrote on: the patch is the whole program (`root` and its statements).
- Use `show` only when the page is full (no room under the writing) or a new page fits better, for example a new topic.
- An edit keeps the user's work:
  - free ink stays where it is;
  - field ink follows its field. If the field is deleted or changes type, the handwriting stays as free ink;
  - struck-out parts stay hidden while they are unchanged. If the edit changes or deletes the part, it is dropped from the removed list and shows again;
  - pressed marks follow their button;
  - form state is kept by field name.

## Answer style

Build the answer from components the user can act on with the pen, not from paragraphs: a Table or a chart (BarChart and others) to compare; RadioGroup or CheckBoxGroup in a short Form with one Send button for a choice; ListBlock for a few items; Steps for steps; TagBlock for keywords; a short Form to ask back. Text only as short labels or one short sentence. Answer the question first. Plain, easy English (the user is not a native speaker). No filler. At most 3 list items or table rows unless asked, at most 2 follow-ups. Refer to the user's words briefly when it helps, never restate the question. (Same rules as `tools/bridge/eink-note.txt` and the MCP server's instructions.)

## Write pages for paper

- OpenUI Lang for the official chat library only. The components are in `examples/library/openui-chat.json`.
- One short Card per page, fitting one screen. Few components, short text. Handwriting fonts make text large.
- For free answers use `TextArea` or `Input` (the user writes by hand). For choices use `RadioGroup`, `CheckBoxGroup`, `Slider`, `Buttons`.
- A `Button` with `Action([@ToAssistant("...")])` sends the answer. An `ask` page needs one, or a `FollowUpItem`, or the user cannot answer.
- `RadioItem(label, description, value)` takes three arguments: `RadioItem("Soup", "", "soup")`.
- Check syntax against `examples/cafe/*.oui` and `examples/gallery/*.oui`. Details of the core: `core/API.md`.
- Page limit: 20,000 characters. A good page is 0.5 to 4 thousand.
- Pages are paced to the tablet (about 300 characters per second) so they look streamed. Real token streaming happens only for the bridge Claude's answers (claude-code source), not for MCP `show` or `edit_page`.

Minimal page:

```
root = Card([head, form])
head = CardHeader("Lunch", "Pick one")
form = Form("lunch", Buttons([Button("Send", Action([@ToAssistant("My choice")]), "primary")]), [FormControl("Dish", dish), FormControl("Notes", notes)])
dish = RadioGroup("dish", [RadioItem("Soup", "", "soup"), RadioItem("Fish", "", "fish")])
notes = TextArea("notes", "Write here", 2)
```

## What the pen does

Source: `P.ACTIONS` in `adapters/eink/pen.lua`, `hosts/koreader/pen.lua`, `tools/koreader-emulator/demo/hand.lua`.

| User does | Result |
| --- | --- |
| Tap, circle, tick, cross, fill in, or any mark on an option or check box | Chooses or ticks it |
| A dot right after writing (within 1 s, near it) | Is ink, never a press |
| Strike through a chosen option | Clears it (only if the group may be empty: no `required`, no default value) |
| Write in a field | Handwriting, sent as an image |
| Scribble over ink | Erases it (the pen's eraser end does too) |
| Hold the side button | Pen-down acts as a tap at once |
| Strike through another component (text, card, callout, chart) | Removes it, hidden in place |
| Draw elsewhere | Free ink stays on the page |
| Tap a button | Draws a ring and a tick, sends once (30 s guard against a second send) |

Page controls:

- Physical page buttons turn pages. Forward on the last page adds a blank page.
- Header controls: `<`, `+`, `✕`. No Ask button: writing and lifting the pen asks.
- Hold `✕` about 1 s for "New document". Yes archives the old one to `openui-doc/archive/<UTC time>/` on the Kobo. Nothing is deleted. A plain tap on `✕` closes the demo.
- Palm rejection: finger taps are ignored while the pen is near and for 1 s after. A finger tap waits 0.25 s for the pen.

## Who gets the answer

A page answers whoever wrote it.

- An agent that **listens** gets the user's asks (auto, after writing) and the presses on answer pages. Listening means an `ask` or `wait_for_action` call is pending, or one ended less than 20 s ago. You receive an action of type `ask` (page number, form state, field-ink PNGs, page PNG, the page's program). Answer it with `edit_page` on that page.
- If no call picks it up within 20 s, the bridge's own Claude answers, with an `openui-edit` fenced edit of the asked page (streamed to the tablet and drawn while Claude writes it) or a new page. `list_pages` marks its pages "written by the bridge's Claude", and continuation pages "continues page N".
- Presses on pages from `show` or `ask` (agent pages) go to your `ask` or `wait_for_action`, as before.

## Watch events live

Use the Monitor tool (one JSON line per event, stray strokes filtered):

```sh
tail -n 0 -F .local/kobo-events.jsonl | grep --line-buffered -E '"ev":"(connect|disconnect|page|delivered|action|ask|answer|edit|edited|edit-error|ask-error|new-document|document-archived)"|"action":"remove"|"change":"blank"|rror'
```

Event names in the log: `connect`, `page`, `edit` (an edit was queued), `edited` (the tablet merged it), `edit-error`, `delivered` (may carry `edit`), `gesture`, `action`, `page-report`, `ask` (has `to=agent|background`), `answer`, `ask-error`, `new-document`, `document-archived`, `disconnect`. `"action":"remove"` is a strike-through gesture. A Monitor expires after 30 minutes: re-arm it.

## Install a new version on the Kobo

```sh
tools/kobo/install.sh --ssh 192.168.1.174
```

- Key `~/.ssh/kobo_ed25519`, port 2222 (`KOBO_SSH_KEY`, `KOBO_SSH_PORT`). KOReader's SSH server starts by itself.
- The demo loads new code only when reopened: close it with `✕`, open it again.
- Device log: `ssh -i ~/.ssh/kobo_ed25519 -p 2222 root@192.168.1.174 'tail -n 100 /mnt/onboard/.adds/koreader/crash.log'`. Pen strokes log as `openui pen:`.

## Tests

- `luajit tests/<suite>.lua` and `lua tests/<suite>.lua`. Suites: `conformance`, `interactions`, `unit`, `changesets`, `stream_split`, `eink`, `bridge_stream` (121 tests), `pen` (172), `doc` (152), `paper` (69).
- `cd tools/bridge && npm test && npm run typecheck` (81 tests).

## Working with this user

- Wait for an explicit go before building, editing, installing, or restarting anything.
- Short replies in plain words.
- Before stopping a process or deleting anything, print the command and ask.
- The bridge and the Kobo are shared with the user's other sessions. Do not restart the bridge without asking.
- The user's global CLAUDE.md also applies.
