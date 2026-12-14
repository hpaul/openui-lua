--[[
The component gallery of the OpenUI plugin (Tools > OpenUI gallery; plan
D11): every component of the official OpenUI chat library
(examples/library/openui-chat.json) drawn in the e-ink adapter's hand, as
the pages of a paper app (hosts/koreader/paper_app.lua) that is never
connected to the bridge.

The pages are hosts/koreader/gallery/*.oui (PAGES, in order). They live in
memory only: nothing is saved, nothing is sent, and ink written on them is
forgotten when the gallery closes, so the gallery never mixes with the
user's document. Swipes and the page buttons turn the pages; a button
press on a page turns to the next one.

    local gallery = require("koreader.gallery")
    UIManager:show(gallery.new{ repo = <folder with hosts/ and examples/>, settings = s })
]]

local M = {}

M.DIR = "hosts/koreader/gallery" -- under opts.repo
M.PAGES = { "01-text", "02-tags", "03-fields", "04-choices", "05-pickers", "06-table", "07-cards", "08-lists",
  "09-sections", "10-lines", "11-areas", "12-shares", "13-radar", "14-code", "15-slides" }
M.TITLE = "gallery"
-- Type size and spacing of the gallery pages: nil follows the paper app's
-- own (paper_app.lua M.SCALE, M.SPACE), so the gallery shows components at
-- the size answers have. Each gallery page fits the screen at that size.
M.SCALE = nil
M.SPACE = nil

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

--- The gallery pages: { { id =, text = }, ... }; a missing file is left out.
function M.pages(repo)
  local list = {}
  for i, name in ipairs(M.PAGES) do
    local text = read(repo .. "/" .. M.DIR .. "/" .. name .. ".oui")
    if text then list[#list + 1] = { id = "gallery-" .. i, text = text } end
  end
  return list
end

--- The gallery app: a paper app over the gallery pages.
function M.new(opts)
  return require("koreader.paper_app").new{ repo = opts.repo, settings = opts.settings,
    gallery = { title = M.TITLE, pages = M.pages(opts.repo), scale = M.SCALE, space = M.SPACE } }
end

return M
