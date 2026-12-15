# E-ink layout: differences from OpenUI's React renderer

The e-ink adapter lays out OpenUI programs with Clay (`clay.lua`, `box.lua`,
`layout.lua`) and draws them by hand (`hand.lua`, `draw.lua`,
`components/*.lua`). Where the result differs from what OpenUI's React
renderer and CSS flexbox would do, it is listed here with its reason.

## Flex (Stack and Card props)

| CSS / React | Here | Why |
| --- | --- | --- |
| `flex-wrap: wrap` | a Lua wrap pass: each child's max-content width is estimated, children are broken into lines greedily, one Clay row per line (`Decl:wrapped`) | Clay has no flex-wrap |
| `justify-content: space-between` | GROW spacer elements between the children | Clay aligns only start, center and end |
| `space-around` | laid out as `space-evenly` (spacers before, between and after) | Clay cannot tell the two apart; the difference is half a gap at the ends |
| children of a row: `flex: 0 1 auto` | FIT; when a row overflows, Clay shrinks the widest children first, levelling them | CSS shrinks in proportion to the flex basis |
| Cards in a row: `flex: 1; min-width: 0` | each Card takes an equal share of the room left by the other children (computed from the previous pass) | Clay's GROW starts from content sizes, so equal cards would differ |
| `align-items: stretch` (default) | GROW height across the row | as CSS |
| `align-items: baseline` | treated as `stretch` | Clay has no baselines |
| a run of two or more Tags in a column without `align` | flows like words, `m` apart, lines `xs` apart | the e-ink look before Clay; CSS would stack them |
| a name still to come in a row (streaming) | takes a Card's share and, in a row of only such names, three lines' height | the row keeps its columns while it streams |

## Text

| CSS / React | Here | Why |
| --- | --- | --- |
| line breaks by the browser | Clay's word wrap with the host's measure of each word (and of a space) | the breaks use the same font metrics that draw the text |
| a word wider than its box overflows or breaks | overflows; words longer than 512 bytes are split | a 31 KB word crashed Clay (P0) |
| one font per role | body text and headings in Caveat (headings with a drawn underline); labels in Playpen Sans | handwriting; the user chose Caveat for everything (14 Dec 2026) |
| colour emoji from the system's emoji font | black-and-white emoji from Noto Emoji, for characters neither the role's font nor KOReader's own fallback fonts have (`hosts/koreader/paint.lua`) | the screen has no colour, and no font on the device had emoji: they drew as empty boxes |
| letters drawn as set | each word of body text gets a seeded baseline shift (±6 % of the line), size (±3 %, at most a quarter space wider) and gap (±15 % of a space); headings are not varied | handwriting should not look printed (plan §16, D17) |
| a text being written shows what has arrived | the last line waits until the next one starts, but its height is already kept | no half words on paper, and nothing below jumps when it appears |

## Components

| Component | Here | Why |
| --- | --- | --- |
| Table | column widths in Lua (min-content = widest word, max-content = whole cell, shared by max-content), cells FIXED wide, text wrapped in cells, no horizontal scroll | paper cannot scroll |
| Steps | equal columns, but never narrower than a step's widest word and a gap; when that does not fit, the steps go one under another | step labels touched ("ComparePractice") on narrow cards |
| charts, images | Clay gives the width; the height comes from the chart's own drawing code | Clay's aspect ratio is not used (below) |
| Tabs, Carousel | only the open page is drawn; the host keeps which | paper does not animate |
| Accordion, SectionBlock | each title has a hand chevron; a pen tap opens or closes it. An Accordion opens one item at a time (the first by default); a foldable SectionBlock opens each section on its own (the first by default); a SectionBlock with `isFoldable` false stays open | the paper shows only what is open, and the host keeps which |

## Clay guards (adapters/eink/clay.lua)

Clay crashes or loops for ever on some inputs (P0 H5, P7 fuzzing), so the
facade refuses or changes them before they reach C; a refused page is a
plain hand-written error card (plan D2):

- no aspect ratios at all (two different endless loops in `endLayout`);
- no squeezed columns: an element with children has no FIXED, PERCENT or
  maximum height, and content that could be taller than 1,000,000 px
  (every word on its own line) is refused (Clay's 32-bit floats stop
  moving past ~131,072 px, and its sizing loop never ends);
- per-layout limits: 4,000 elements, 1,500 texts, 20,000 bytes and 6,000
  words of text, depth 64, sizes up to 20,000 px, paddings and gaps 0..255;
- element ids unique per layout; floating overlays only on an element
  declared before them; never more closes than opens.
