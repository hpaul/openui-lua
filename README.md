# openui-lua

A pure-Lua implementation of [OpenUI Lang](https://www.openui.com), the declarative UI language that an LLM writes and a renderer draws while the text is still streaming. The first host is a Kobo e-ink tablet: Claude draws OpenUI pages, and you answer with the pen.

## Try it on a Kobo

Give Claude Code this prompt:

```text
Set up openui-lua on my Kobo: run `npx -y openui-kobo guide` and follow it step by step with me.
```

The guide asks you before each download and before it writes anything to the Kobo. It never asks for your passwords and never updates the Kobo's firmware.

You need:

- A Kobo with a pen. The project is built on a Kobo Libra Colour with the Kobo Stylus 2. NickelMenu, which starts KOReader, works on Kobo firmware 4.x only (see the [NickelMenu page](https://pgaskin.net/NickelMenu/)).
- A Mac on the same Wi-Fi network as the Kobo.
- Node.js 24 or newer.
- Claude Code or Claude Desktop.

### Commands

| Command | What it does |
| --- | --- |
| `npx -y openui-kobo guide` | Prints the install guide. |
| `npx -y openui-kobo install [mount] [--ssh HOST] [--bridge-url URL]` | Copies the plugin onto a Kobo that already runs KOReader. Default mount: `/Volumes/KOBOeReader`. `--ssh HOST` installs over Wi-Fi through KOReader's SSH server. |
| `npx -y openui-kobo` | The MCP server, over stdio. An MCP client starts it. |

To run the latest code from GitHub instead of the npm release, use `npx -y github:hpaul/openui-lua` in place of `npx -y openui-kobo`.

To let Claude draw on the tablet, add the MCP server. In Claude Code:

```sh
claude mcp add --scope user openui-tablet -- npx -y openui-kobo
```

In Claude Desktop, add this to `~/Library/Application Support/Claude/claude_desktop_config.json`, then quit and reopen the app:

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

The MCP client starts the bridge itself. The bridge also listens on port 8787 for the Kobo. Details: [bridge/README.md](bridge/README.md).

## The library

openui-lua is general. It is not tied to a host or an editor, has no dependencies, and runs on Lua 5.1, LuaJIT and Lua 5.4+. Dependencies point down only:

1. **Core** (`core/`): the streaming parser and the evaluator, the state store, actions, queries and mutations, and the session API with changesets ([core/API.md](core/API.md)). It never draws. Differences from OpenUI's reference implementation are in [core/PROVENANCE.md](core/PROVENANCE.md).
2. **Surface adapter** (`adapters/eink/`): look and behaviour for one kind of surface. The first one is e-ink: refresh policy, pen input, pages. Differences from OpenUI's React renderer are in [adapters/eink/PROVENANCE.md](adapters/eink/PROVENANCE.md).
3. **Host** (`hosts/koreader/`): draws with KOReader's widgets and reads the Kobo pen.

### Tests

The tests use the pinned OpenUI 1.0 conformance fixtures in `tests/fixtures/openui-1.0/`. Run each one under both interpreters:

```sh
luajit tests/conformance.lua   # Level 1
lua tests/conformance.lua
luajit tests/interactions.lua  # Level 2
lua tests/interactions.lua
```

On 15 Dec 2026 all 59 Level 1 cases and all 12 Level 2 cases pass under LuaJIT, and the Level 1 cases pass under Lua 5.5. The bridge tests run with `npm test`.

### More

- [docs/NOTES.md](docs/NOTES.md): the contest, the device, the decisions.
- `tools/koreader-emulator/README.md`: the KOReader desktop emulator for development.
- `tools/` is development tooling and is never installed on the Kobo.

## License

MIT. See `LICENSE`.
