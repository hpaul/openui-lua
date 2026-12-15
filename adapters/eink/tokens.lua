--[[
Design tokens for the e-ink adapter, from docs/eink/handwriting.md section 12.
Sizes are device pixels on a 300 ppi panel (Kobo Libra Colour). They are a
starting point: tune them on the device.

Pure data plus one helper. No host calls.
]]

local T = {}

T.dpi = 300

-- rough.js numbers are in CSS pixels (96 per inch). `unit` scales them to the
-- panel, so a rough.js offset of 2 is 2 x 300/96 = 6.25 device pixels.
T.unit = T.dpi / 96

-- Three pens (stroke widths).
T.pen = { fine = 2, medium = 3, bold = 4 }

-- Corner radii of rounded frames.
T.radius = { s = 16, m = 26 }

-- Roughness levels. rough.js defaults: roughness 1, bowing 1, two strokes,
-- maxRandomnessOffset 2 (https://github.com/rough-stuff/rough/wiki).
T.rough = {
  frame = { roughness = 1.0, bowing = 1, strokes = 2 },
  rule = { roughness = 0.4, bowing = 0, strokes = 1 },
  data = { roughness = 0, bowing = 0, strokes = 1 },
  mark = { roughness = 0.8, bowing = 1, strokes = 1 },
  max_offset = 2,
  -- Shapes smaller than this (CSS px) use half the roughness (Excalidraw).
  small_w = 50,
  small_h = 20,
}

-- Spacing scale: 1, 2, 3, 4, 6, 8 mm. The names are OpenUI's gap names
-- (Stack and Card `gap`; "none" is 0).
T.space = { xs = 12, s = 24, m = 36, l = 48, xl = 72, ["2xl"] = 96 }

-- The look of a page, as scales of the token sizes: its type size and
-- spacing, and the type sizes of the header and the status line. The paper
-- app and the canvas's cards use them, so a page reads the same in both.
T.page = { scale = 1.0, space = 0.85, chrome = 0.85, status = 0.75 }

-- Type roles. `font` names a host font slot; the host maps it to a file.
T.type = {
  prose = { size = 54, font = "prose" },
  heading = { size = 72, font = "prose", bold = true },
  label = { size = 42, font = "label" },
  data = { size = 38, font = "label" },
  code = { size = 34, font = "code" },
}

-- The prose hands (font slots for the prose role): each card writes its
-- body text in one, chosen from its id (plan §16). Headings are written in
-- `heading_hand`, with their hand-drawn underline. User decision, 14 Dec
-- 2026 (replaces D16): Caveat for everything, on every card, so the list
-- holds Caveat only; a second hand would go here (and in the host's
-- koreader.paint HANDS). Labels, data and code keep their own fonts.
T.hands = { "caveat" }
T.heading_hand = "caveat"

-- Per-word variation of handwriting (plan §16, D17), from a seed per word:
-- the baseline moves by up to `baseline` x the line height, the size by up
-- to `size`, the gap before a word by up to `space` x a space. No rotation.
T.vary = { baseline = 0.06, size = 0.03, space = 0.15 }

-- Hatching: lines at -41 degrees, gap = 4 x pen (rough.js hachure defaults).
T.hatch = { angle = -41, gap = 4 }

-- Limits on numbers from the model, so a bad value can neither make a loop
-- run for ever nor a shape grow past the page (model output is untrusted).
-- Values outside them are clamped.
T.limits = {
  text_rows = 30, -- TextArea rows: about one page of prose
  slider_ticks = 12, -- Slider: a tick and number per step, up to this many steps
}

-- Batching and the pen mark (docs/eink/refresh-policy.md, yous-dev tips).
T.batch = {
  interval = 1.5, -- seconds between content refreshes while streaming
  pen_tick = 0.4, -- seconds between pen-mark steps
  pen_steps = 8, -- steps for the pen mark to draw its full scribble
}

-- One stroke style per roughness level, built once.
local styles = {}
for name, r in pairs(T.rough) do
  if type(r) == "table" then
    styles[name] = {
      roughness = r.roughness,
      bowing = r.bowing,
      strokes = r.strokes,
      max_offset = T.rough.max_offset,
      unit = T.unit,
      small_w = T.rough.small_w * T.unit,
      small_h = T.rough.small_h * T.unit,
    }
  end
end

--- A stroke style: one roughness level plus the shared numbers. A name
--- gives the same table every time, so callers must not change it.
function T.style(name)
  return styles[name] or styles.frame
end

return T
