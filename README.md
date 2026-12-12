# openui-lua

openui-lua is a pure-Lua implementation of OpenUI Lang. OpenUI Lang is the declarative UI language from [OpenUI](https://www.openui.com). An LLM writes it, and a renderer turns it into native UI while the text is still streaming.

The library is general. It is not tied to any host or editor. It has no dependencies and runs on Lua 5.1, LuaJIT and Lua 5.4+.

## Layers

Dependencies point down only.

1. **Core** (`core/`): the streaming parser and the evaluator. It never draws. It returns a program tree and changesets.
2. **Surface adapter**: look and behaviour for one kind of surface. The first one is e-ink: refresh policy, pen input, pages. Any e-ink host can reuse it.
3. **Host**: draws with the host's own widgets and reads its input. The first host is KOReader, an open-source e-reader app. The target device is a Kobo Libra Colour with the Kobo Stylus 2 pen.

## Status

The core is under construction. The surface adapter and the host are not written yet.

Tests use the pinned OpenUI 1.0 conformance fixtures in `tests/fixtures/openui-1.0/`.

## Emulator tooling

There is a KOReader desktop emulator setup for development. See `tools/koreader-emulator/README.md`.

## Documentation

`docs/NOTES.md` has the decisions, the plan and links to the research notes.

## License

MIT. See `LICENSE`.
