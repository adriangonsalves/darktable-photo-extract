--[[ photo extract: find the photo or document in each selected picture, then straighten and crop it
     with darktable's own rotate and perspective and crop modules. nothing is copied and the settings
     stay editable. the edges are found by extract_corners.py, which has to be in the same folder as this file ]]

local dt = require "darktable"

local TOOL = os.getenv("PHOTO_EXTRACT_DIR") or debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$")
local STORE = dt.configuration.config_dir .. "/photo_extract/v2"   -- a new folder makes the panel find every photo afresh
local AHEAD = 5         -- exported pictures that may wait for the edge finder
-- a photo that already uses one of these is left alone
local BUSY = { ashift = true, crop = true, clipping = true, borders = true, enlargecanvas = true }
local TAG_DONE, TAG_REVIEW, TAG_FAIL = "photo extract|done", "photo extract|needs review", "photo extract|not found"

local M = {}

local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local function read(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function write(path, text)
  local f = assert(io.open(path, "w")); f:write(text); f:close()
end

-- the edge finder runs next to darktable, so that it can work while the next picture is exported
local function start_finder()
  local dir = string.format("%s/photo-extract-%d-%d", dt.configuration.tmp_dir, os.time(), math.random(1, 999999))
  dt.control.execute("mkdir -p " .. quote(dir) .. " " .. quote(STORE))
  write(dir .. "/alive", "")
  dt.control.execute(table.concat({ quote(TOOL .. "/venv/bin/python"), quote(TOOL .. "/extract_corners.py"), "serve", quote(dir),
                                    ">/dev/null 2>", quote(STORE .. "/error.txt"), "&" }, " "))
  return dir
end

local function submit(dir, id, kind, fields)
  local name = dir .. "/" .. id .. "." .. kind
  write(name .. ".new", table.concat(fields, "\t") .. "\n"); os.rename(name .. ".new", name .. ".job")
end

local function result(dir, id, kind)
  local name = dir .. "/" .. id .. "." .. kind .. ".result"
  local s = read(name); if not s then return nil end
  os.remove(name)
  local _, status, note = s:match("^([^\t]*)\t([^\t]*)\t?([^\n]*)")
  return { status = status or "fail", note = note or "" }
end

local function find_style(name)
  for _, s in ipairs(dt.styles) do if s.name == name then return s end end
end

-- one name per picture. no _ or %: darktable's style search takes them as wildcards
local function key(image)
  local h, s = 5381, image.path .. "/" .. image.filename .. "/" .. image.duplicate_index
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 2 ^ 48 end
  return string.format("photo-extract-%012x", math.floor(h))
end

-- is a module in use that would get in the way, and how has the picture been turned
local function inspect(image, dir)
  if not image.is_altered then return nil, -1 end
  local name = key(image) .. "-edit"
  local old = find_style(name); if old then dt.styles.delete(old) end
  dt.styles.create(image, name, "")
  local style = find_style(name)
  if not style then return "its edit can't be read", -1 end
  dt.styles.export(style, dir, true); dt.styles.delete(style)
  local xml = read(dir .. "/" .. name .. ".dtstyle")
  if not xml then return "its edit can't be read", -1 end
  local on, turn = {}, -1
  for p in xml:gmatch("<plugin>(.-)</plugin>") do
    local op, enabled = p:match("<operation>(.-)</operation>"), p:match("<enabled>(.-)</enabled>") == "1"
    if op then on[op] = enabled end
    if op == "flip" and enabled then
      local b = p:match("<op_params>(%x%x)")
      if b then turn = tonumber(b, 16); if turn > 7 then turn = -1 end end
    end
  end
  local what
  for op in pairs(BUSY) do
    if on[op] then what = (op == "ashift" or op == "crop") and (what or "straightened") or "other" end
    if what == "other" then break end
  end
  return what and "already straightened or cropped", turn, what == "straightened"
end

local function export(image, file, size)
  local f = dt.new_format("jpeg"); f.quality = 95; f.max_width = size; f.max_height = size
  return f:write_image(image, file, false)
end

local function apply(image, file)
  local name = file:match("([^/]+)%.dtstyle$")
  local old = find_style(name); if old then dt.styles.delete(old) end
  dt.styles.import(file)
  local style = find_style(name); if not style then return false end
  dt.styles.apply(style, image); dt.styles.delete(style)
  local used = dt.tags.find("darktable|style|" .. name)   -- darktable tags pictures with the styles they got
  if used then image:detach_tag(used); dt.tags.delete(used) end
  return true
end

-- switch rotate and perspective and crop off, to look at the whole picture again
local function reset_crop(image, dir)
  local name = key(image) .. "-off"
  local f = assert(io.open(dir .. "/" .. name .. ".dtstyle", "w"))
  f:write('<?xml version="1.0" encoding="UTF-8"?>\n<darktable_style version="1.0"><info><name>', name,
          '</name><description></description></info><style>')
  local ashift = string.pack("<ffffffffi4i4ffff", 0, 0, 0, 0, 28, 1, 100, 1, 0, 0, 0, 1, 0, 1) .. string.rep("\0", 836)
  local crop = string.pack("<ffffi4i4", 0, 0, 1, 1, -1, -1)
  for i, p in ipairs({ { 5, "ashift", ashift }, { 3, "crop", crop } }) do
    f:write("<plugin><num>", i - 1, "</num><module>", p[1], "</module><operation>", p[2], "</operation><op_params>",
            (p[3]:gsub(".", function(c) return string.format("%02x", c:byte()) end)),
            "</op_params><enabled>0</enabled><blendop_params></blendop_params><blendop_version>0</blendop_version>",
            "<multi_priority>0</multi_priority><multi_name></multi_name><multi_name_hand_edited>0</multi_name_hand_edited></plugin>")
  end
  f:write("</style></darktable_style>\n"); f:close()
  return apply(image, dir .. "/" .. name .. ".dtstyle")
end

local function has_tag(image, name)
  for _, t in ipairs(image:get_tags()) do if t.name == name then return true end end
  return false
end

local function mark(image, name)
  for _, n in ipairs({ TAG_DONE, TAG_REVIEW, TAG_FAIL }) do
    local t = dt.tags.find(n)
    if n ~= name and t then image:detach_tag(t) end
  end
  image:attach_tag(dt.tags.create(name))
end

-- mode is "full" or "tight". returns how many went which way, and a note for each picture.
-- progress(finished, text) is called often; when it returns false, no new pictures are started
local function process(images, mode, progress, dir)
  local n = { ok = 0, review = 0, fail = 0, skip = 0 }; local notes = {}
  local waiting, checking, todo, done = {}, {}, 0, 0       -- todo: how many are waiting or checking
  local stopped, heard = false, os.time()

  local function tell(text)
    write(dir .. "/alive", "")
    if progress and not progress(done, text) then stopped = true end
  end
  local function finish(image, what, why, tag)
    if tag then mark(image, tag) end
    n[what] = n[what] + 1; done = done + 1; notes[#notes + 1] = { image = image, what = what, why = why or "" }
  end

  -- take whatever the edge finder has ready
  local function collect()
    local got = false
    for id, a in pairs(waiting) do
      local r = result(dir, id, "detect")
      if r then
        got = true; waiting[id] = nil; a.found = r
        local file = a.base .. "-" .. mode .. ".dtstyle"
        if r.status ~= "fail" and apply(a.image, file) then
          tell("checking " .. a.image.filename)
          a.after = dir .. "/" .. id .. "-after.jpg"; export(a.image, a.after, 1600)
          submit(dir, id, "verify", { id, a.before, a.after, file }); checking[id] = a
        else
          os.remove(a.before); todo = todo - 1; finish(a.image, "fail", r.note, TAG_FAIL)
        end
        break                                              -- the tables may have changed
      end
    end
    for id, a in pairs(checking) do
      local r = result(dir, id, "verify")
      if r then
        got = true; checking[id] = nil; todo = todo - 1; os.remove(a.before); os.remove(a.after)
        if a.found.status == "ok" and r.status == "ok" then finish(a.image, "ok", "", TAG_DONE)
        else finish(a.image, "review", r.status ~= "ok" and r.note or a.found.note, TAG_REVIEW) end
        break
      end
    end
    if got then heard = os.time() end
    return got
  end

  -- work through results until at most this many are left
  local function wait(limit)
    while todo > limit do
      if not collect() then
        if os.time() - heard > 120 then                    -- the edge finder is gone
          for _, t in ipairs({ waiting, checking }) do
            for id, a in pairs(t) do finish(a.image, a.found and "review" or "fail", "the edge finder stopped", a.found and TAG_REVIEW or TAG_FAIL) end
          end
          waiting, checking, todo = {}, {}, 0; return
        end
        tell("finding edges"); dt.control.sleep(100)
      end
    end
  end

  for i, image in ipairs(images) do
    if stopped then break end
    local base = STORE .. "/" .. key(image)
    if (has_tag(image, TAG_DONE) or has_tag(image, TAG_REVIEW)) and read(base .. "-" .. mode .. ".dtstyle") then
      -- found before: only switch between full and tight
      tell("switching " .. image.filename)
      if apply(image, base .. "-" .. mode .. ".dtstyle") then finish(image, "ok", "switched to " .. mode)
      else finish(image, "fail", "settings could not be applied") end
    else
      local busy, turn, ours = inspect(image, dir)
      -- cropped by an earlier version of this script: do it again
      if busy and ours and (has_tag(image, TAG_DONE) or has_tag(image, TAG_REVIEW)) and reset_crop(image, dir) then busy = nil end
      local id = tostring(i); local before = dir .. "/" .. id .. "-before.jpg"
      if busy then finish(image, "skip", busy)
      else
        tell("exporting " .. image.filename)
        if export(image, before, 0) then
          submit(dir, id, "detect", { id, before, tostring(turn), image.path .. "/" .. image.filename, base })
          if todo == 0 then heard = os.time() end
          waiting[id] = { image = image, base = base, before = before }; todo = todo + 1
        else finish(image, "fail", "could not be exported") end
      end
      while collect() do end
      wait(AHEAD)
    end
  end
  wait(0)
  return n, notes
end

function M.process(images, mode, progress)
  local dir = start_finder()
  local ok, n, notes = pcall(process, images, mode, progress, dir)
  write(dir .. "/stop", "")                                -- the edge finder removes the folder with the exports
  if not ok then error(n, 0) end
  return n, notes
end

-- ------------------------------------------------------------------ panel

local busy = false
local status = dt.new_widget("label") { label = "select photos, then extract", halign = "start" }
local mode = dt.new_widget("combobox") {
  label = "crop",
  tooltip = "full: keep the whole photo, with a thin strip of background\ntight: no background, trims a sliver of the photo",
  value = math.max(1, dt.preferences.read("photo_extract", "mode", "integer")),
  changed_callback = function(w) dt.preferences.write("photo_extract", "mode", "integer", w.selected) end,
  "full", "tight" }

local button = dt.new_widget("button") {
  label = "extract photos",
  tooltip = "straighten and crop the selected pictures. pictures that are already cropped or straightened are skipped",
  clicked_callback = function()
    if busy then dt.print("photo extract is still running"); return end
    local images = {}; for _, i in ipairs(dt.gui.action_images) do images[#images + 1] = i end
    if #images == 0 then dt.print("no photos selected"); return end
    busy = true
    local stop = false
    local job = dt.gui.create_job("extracting photos", true, function(j) stop = true; j.valid = false end)
    local ok, n = pcall(M.process, images, mode.value, function(done, text)
      if stop then status.label = "stopping: finishing the photos already started"; return false end
      job.percent = done / #images; status.label = string.format("%d of %d done, %s", done, #images, text); return true
    end)
    if job.valid then job.valid = false end
    busy = false
    if ok then
      local text = string.format("%d extracted, %d need review, %d not found, %d skipped", n.ok, n.review, n.fail, n.skip)
      status.label = text; dt.print(text)
    else
      status.label = "stopped by an error"; dt.print("photo extract: " .. tostring(n)); dt.print_error(tostring(n))
    end
  end }

local function install()
  if M.installed then return end
  M.installed = true
  dt.register_lib("photo_extract", "photo extract", true, false,
    { [dt.gui.views.lighttable] = { "DT_UI_CONTAINER_PANEL_RIGHT_CENTER", 90 } },
    dt.new_widget("box") { orientation = "vertical", mode, button, status }, nil, nil)
end

if dt.gui.current_view().id == "lighttable" then install()
else
  dt.register_event("photo_extract", "view-changed", function(_, _, new)
    if new.id == "lighttable" then install() end
  end)
end

M.button, M.mode = button, mode

-- for darktable's script manager: switching the script off hides the panel
local function visible(on) if M.installed then dt.gui.libs["photo_extract"].visible = on end end
M.destroy = function() visible(false) end
M.restart = function() visible(true) end
M.show = M.restart
M.destroy_method = "hide"

return M
