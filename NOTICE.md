# Third-party notices

openui-lua is MIT licensed. These parts come from other projects, under their own licences. `openui-kobo install` copies this file into the KOReader plugin.

| Part | From | Licence | Where |
| --- | --- | --- | --- |
| Free-place search, camera transforms | Ink Away (ink-away.koplugin), Copyright (c) 2026 Emir Devlet Ertörer | MIT | adapted in `adapters/eink/canvas/place.lua` and `adapters/eink/canvas/camera.lua`; each file says what it adapted |
| Clay layout engine | Clay, Copyright (c) 2024 Nic Barker | zlib | `third_party/clay/` (unchanged, `LICENSE.md` there); compiled into the plugin's `lib/openui_clay.so` |
| Lua bindings for Clay | clay_lua_bindings, Copyright (c) 2026 revolucas | MIT | `third_party/clay_lua_bindings/` (unchanged, `LICENSE` there); compiled into `lib/openui_clay.so` |
| Handwriting fonts | Caveat, Kalam, Patrick Hand, Playpen Sans | SIL Open Font License 1.1 | `adapters/eink/fonts/`, with each font's `*-OFL.txt` |
| Emoji font | Noto Emoji (monochrome), Copyright 2013 Google LLC, from github.com/google/fonts (`ofl/notoemoji`) | SIL Open Font License 1.1 | `adapters/eink/fonts/NotoEmoji-VF.ttf` (unchanged), with `NotoEmoji-OFL.txt` |
| Component library | OpenUI, Copyright (c) 2011-2024 Thesys Inc. | MIT (`examples/library/LICENSE`) | `examples/library/openui-chat.json` (unchanged, see its `UPSTREAM`) |

The MIT licence of Ink Away and of clay_lua_bindings asks that their copyright notice and permission notice go with copies of substantial portions:

```text
Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

Clay's zlib licence asks that altered versions be marked as such. Clay is vendored unaltered; `native/clay/openui_clay.c` is our own file.
