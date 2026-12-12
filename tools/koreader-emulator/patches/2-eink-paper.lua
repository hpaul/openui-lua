--[[
Emulator-only "paper filter": makes KOReader's desktop emulator look closer to
a Kobo Libra Colour (Kaleido 3 e-ink). It changes only what reaches the SDL
window, never KOReader's own framebuffer, and does nothing on a real device.

  - paper instead of white, soft ink instead of black
  - washed-out colour at half resolution (Kaleido colour is 150 ppi, text 300 ppi)
  - a fixed paper grain
  - ghosting: a faint trace of the previous frame stays after each refresh

Environment variables:
  EINK_PAPER=0     turn the filter off
  EINK_GHOST=0.12  ghost strength, 0 to 0.5
  EINK_SAT=0.4     colour saturation, 0 (grayscale) to 1
]]

local Device = require("device")
if not Device:isEmulator() then return end
if os.getenv("EINK_PAPER") == "0" then return end

local ffi = require("ffi")
local SDL = require("ffi/SDL3")
local logger = require("logger")

local screen = Device.screen
if screen.dummy then return end

local function clamp01(v) return math.max(0, math.min(1, v)) end
local GHOST = clamp01(tonumber(os.getenv("EINK_GHOST")) or 0.12)
local SAT = clamp01(tonumber(os.getenv("EINK_SAT")) or 0.4)

-- Paper and ink colours, roughly a Kaleido 3 panel under room light.
local PAPER_R, PAPER_G, PAPER_B = 226, 222, 211
local INK_R, INK_G, INK_B = 44, 44, 48
local SPAN_R, SPAN_G, SPAN_B = PAPER_R - INK_R, PAPER_G - INK_G, PAPER_B - INK_B

local floor = math.floor
local u8p = ffi.typeof("uint8_t*")

-- Last displayed frame (RGB), used for ghosting. Sized to the SDL texture.
local prev, prev_w, prev_h = nil, 0, 0
-- Set by a full refresh's flash frame: the next frame is drawn ghost-free.
local clear_next = false
local function ensurePrev(w, h)
    if prev and prev_w == w and prev_h == h then return end
    prev = ffi.new("uint8_t[?]", w * h * 3)
    ffi.fill(prev, w * h * 3, 255)
    prev_w, prev_h = w, h
end

-- A fixed grain per physical pixel, -1.5..+1.5, so the paper texture does not shimmer.
local function grain(x, y)
    local n = (x * 374761393 + y * 668265263) % 2147483647
    n = (n * n) % 7
    return (n - 3) * 0.5
end

local function clampByte(v)
    if v < 0 then return 0 elseif v > 255 then return 255 end
    return floor(v + 0.5)
end

local orig_render = screen._render

function screen:_render(bb, x, y, w, h)
    local ok, err = pcall(function()
        local px, py, pw, ph = bb:getPhysicalRect(x, y, w, h)
        local bb_rect = bb:viewport(x, y, w, h)
        local src = ffi.cast(u8p, bb_rect.data)
        local stride = bb_rect.stride

        local tex_w, tex_h = SDL.w, SDL.h
        ensurePrev(tex_w, tex_h)
        -- The flash frame of EMULATE_READER_FLASH is drawn from sdl_bb:
        -- show it, but do not let it leave a ghost.
        local is_flash = (bb == self.sdl_bb)
        -- A full refresh flashes first; on a real panel that flash clears
        -- the ghosting, so the frame right after it gets no ghost either.
        local ghost = (is_flash or clear_next) and 0 or GHOST
        if is_flash then clear_next = true elseif clear_next then clear_next = false end

        local out = ffi.new("uint8_t[?]", pw * ph * 4)
        for row = 0, ph - 1 do
            local srow = src + row * stride
            local crow = src + (row - row % 2) * stride  -- colour at half resolution
            local gy = py + row
            local orow = out + row * pw * 4
            for col = 0, pw - 1 do
                local p = srow + col * 4
                local r, g, b = p[0], p[1], p[2]
                local L = 0.299 * r + 0.587 * g + 0.114 * b

                -- Chroma from the top-left pixel of the 2x2 block, scaled down.
                local cp = crow + (col - col % 2) * 4
                local cr, cg, cb = cp[0], cp[1], cp[2]
                local cL = 0.299 * cr + 0.587 * cg + 0.114 * cb
                local vr = (L + (cr - cL) * SAT) / 255
                local vg = (L + (cg - cL) * SAT) / 255
                local vb = (L + (cb - cL) * SAT) / 255

                local gx = px + col
                local n = grain(gx, gy)
                local tr = INK_R + SPAN_R * vr + n
                local tg = INK_G + SPAN_G * vg + n
                local tb = INK_B + SPAN_B * vb + n

                local pi = (gy * tex_w + gx) * 3
                if ghost > 0 and gx < tex_w and gy < tex_h then
                    tr = tr * (1 - ghost) + prev[pi] * ghost
                    tg = tg * (1 - ghost) + prev[pi + 1] * ghost
                    tb = tb * (1 - ghost) + prev[pi + 2] * ghost
                end
                tr, tg, tb = clampByte(tr), clampByte(tg), clampByte(tb)

                if not is_flash and gx < tex_w and gy < tex_h then
                    prev[pi], prev[pi + 1], prev[pi + 2] = tr, tg, tb
                end
                local o = orow + col * 4
                o[0], o[1], o[2], o[3] = tr, tg, tb, 255
            end
        end

        SDL.SDL.SDL_UpdateTexture(SDL.texture, SDL.rect(px, py, pw, ph), out, pw * 4)
        SDL.SDL.SDL_RenderClear(SDL.renderer)
        SDL.SDL.SDL_RenderTexture(SDL.renderer, SDL.texture, nil, nil)
        SDL.SDL.SDL_RenderPresent(SDL.renderer)
    end)
    if not ok then
        -- Never take the emulator down: fall back to the normal renderer.
        logger.warn("eink-paper: filter failed, using plain render:", err)
        screen._render = orig_render
        return orig_render(self, bb, x, y, w, h)
    end
end

-- Pen / partial updates without the flash, like a real panel's fast modes.
-- Only full and "flash" refreshes keep the EMULATE_READER_FLASH inversion.
-- Turn off with EINK_PEN_FAST=0.
if os.getenv("EINK_PEN_FAST") ~= "0" and screen.sdl_bb then
    function screen:refreshPartialImp(x, y, w, h)
        local bb = self.full_bb or self.bb
        x, y, w, h = bb:getBoundedRect(x, y, w, h)
        -- keep the flash shadow buffer in sync for the next full refresh
        self.sdl_bb:setRotation(bb:getRotation())
        self.sdl_bb:setInverse(bb:getInverse())
        self.sdl_bb:blitFrom(bb, x, y, x, y, w, h)
        self:_render(bb, x, y, w, h)
    end
    logger.info("eink-paper: fast pen mode on (no flash for partial, ui, fast and a2 refreshes)")
end

-- Repaint once so the first screen also gets the paper look.
local UIManager = require("ui/uimanager")
UIManager:nextTick(function() UIManager:setDirty("all", "full") end)
logger.info("eink-paper: emulator paper filter on, ghost", GHOST, "saturation", SAT)
