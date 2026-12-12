--[[
Emulator-only: keep the KOReader window above other windows, and give it the
Kobo Libra Colour's size (1264x1680 pixels = 632x840 points on a Retina Mac).

Environment variables:
  EMU_ON_TOP=0         do not keep the window on top
  EMU_WIN_W / EMU_WIN_H  window size in points (default 632 x 840)
]]

local Device = require("device")
if not Device:isEmulator() then return end

local ffi = require("ffi")
local SDL = require("ffi/SDL3")
local logger = require("logger")

-- These two are not in KOReader's SDL declarations; declare them once.
pcall(ffi.cdef, [[
bool SDL_SetWindowAlwaysOnTop(SDL_Window *window, bool on_top);
bool SDL_SetWindowSize(SDL_Window *window, int w, int h);
]])

local win = SDL.screen
if win == nil then
    logger.warn("window-on-top: no SDL window")
    return
end

local w = tonumber(os.getenv("EMU_WIN_W")) or 632
local h = tonumber(os.getenv("EMU_WIN_H")) or 840
local ok_size, err_size = pcall(function() return SDL.SDL.SDL_SetWindowSize(win, w, h) end)
if not ok_size then logger.warn("window-on-top: could not resize:", err_size) end

if os.getenv("EMU_ON_TOP") ~= "0" then
    local ok_top, res = pcall(function() return SDL.SDL.SDL_SetWindowAlwaysOnTop(win, true) end)
    logger.info("window-on-top: always on top:", ok_top and res or res, "size", w, "x", h)
end
