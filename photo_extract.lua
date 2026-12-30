--[[ photo extract: find the photo or document in each selected picture, then straighten and crop it
     with darktable's own rotate and perspective and crop modules. nothing is copied and the settings
     stay editable. the edges are found by find_edges.py, which has to be in the same folder as this file ]]

local dt = require "darktable"

local TOOL = os.getenv("PHOTO_EXTRACT_DIR") or debug.getinfo(1, "S").source:match("^@(.*)[/\\][^/\\]*$")
local WINDOWS = dt.configuration.running_os == "windows"
local STORE = dt.configuration.config_dir .. "/photo_extract/v3"   -- a new folder makes the panel find every photo afresh
local AHEAD = 5         -- exported pictures that may wait for the edge finder
local TIGHT = 10         -- pixels that tight goes inside the edge
local UNSURE = 20        -- extra pixels for full when the edges are doubtful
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
  if WINDOWS then
    -- cmd can't run a line with several quoted parts, so the commands go into a file. chcp is for letters like é in paths
    local function q(s) return '"' .. s:gsub("/", "\\"):gsub("%%", "%%%%") .. '"' end
    local bat = dir .. ".bat"
    write(bat, table.concat({ "@echo off", "chcp 65001>nul", "mkdir " .. q(dir), "if not exist " .. q(STORE) .. " mkdir " .. q(STORE),
      'start "" ' .. table.concat({ q(TOOL .. "/venv/Scripts/pythonw.exe"), q(TOOL .. "/find_edges.py"), "serve", q(dir), q(STORE .. "/error.txt") }, " "),
      "" }, "\n"))
    dt.control.execute('""' .. bat:gsub("/", "\\") .. '""')
    os.remove(bat)
  else
    dt.control.execute("mkdir -p " .. quote(dir) .. " " .. quote(STORE))
    dt.control.execute(table.concat({ quote(TOOL .. "/venv/bin/python"), quote(TOOL .. "/find_edges.py"), "serve", quote(dir),
                                      quote(STORE .. "/error.txt"), ">/dev/null 2>&1 &" }, " "))
  end
  write(dir .. "/alive", "")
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

-- is a module in use that would get in the way, how has the picture been turned, is the crop one of ours,
-- and has lens correction been set (on or off)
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
  -- the style has every step of the history. what counts is the last one of each module
  local last, on, turn = {}, {}, -1
  for p in xml:gmatch("<plugin>(.-)</plugin>") do
    local op, num = p:match("<operation>(.-)</operation>"), tonumber(p:match("<num>(%d+)</num>"))
    if op and num and num >= (last[op] or -1) then
      last[op] = num; on[op] = p:match("<enabled>(.-)</enabled>") == "1"
      if op == "flip" then
        turn = on[op] and tonumber(p:match("<op_params>(%x%x)") or "ff", 16) or -1
        if turn > 7 then turn = -1 end
      end
    end
  end
  local what
  for op in pairs(BUSY) do
    if on[op] then what = (op == "ashift" or op == "crop") and (what or "straightened") or "other" end
    if what == "other" then break end
  end
  return what and "already straightened or cropped", turn, what == "straightened", on.lens ~= nil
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

local function hex(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end

-- set modules by way of a temporary style: { operation, version, settings, on or off }. without settings, darktable
-- fills in what it would use for this picture
local function set_modules(image, dir, name, modules)
  local file = dir .. "/" .. key(image) .. "-" .. name .. ".dtstyle"
  local t = { '<?xml version="1.0" encoding="UTF-8"?>\n<darktable_style version="1.0"><info><name>', key(image), "-", name,
              "</name><description></description></info><style>" }
  for i, m in ipairs(modules) do
    t[#t + 1] = "<plugin><num>" .. i - 1 .. "</num><module>" .. m[2] .. "</module><operation>" .. m[1] .. "</operation><op_params>"
      .. hex(m[3]) .. "</op_params><enabled>" .. (m[4] and 1 or 0) .. "</enabled><blendop_params></blendop_params>"
      .. "<blendop_version>0</blendop_version><multi_priority>0</multi_priority><multi_name></multi_name>"
      .. "<multi_name_hand_edited>0</multi_name_hand_edited></plugin>"
  end
  t[#t + 1] = "</style></darktable_style>\n"
  write(file, table.concat(t))
  local ok = apply(image, file); os.remove(file)
  return ok
end

-- settings of rotate and perspective (version 5) and crop (version 3)
local function ashift(rotation, shift_v, shift_h, shear, aspect)
  return string.pack("<ffffffffi4i4ffff", rotation, shift_v, shift_h, shear, 28, 1, 0, aspect, 1, 0, 0, 1, 0, 1) .. string.rep("\0", 836)
end
local function crop(l, t, r, b) return string.pack("<ffffi4i4", l, t, r, b, -1, -1) end

-- switch rotate and perspective and crop off, to look at the whole picture again
local function reset_crop(image, dir)
  return set_modules(image, dir, "off", { { "ashift", 5, ashift(0, 0, 0, 0, 1), false }, { "crop", 3, crop(0, 0, 1, 1), false } })
end

local function use_lens_correction(image, dir) return set_modules(image, dir, "lens", { { "lens", 10, "", true } }) end

-- what find_edges.py wrote about a picture
local function recall(file)
  local s = read(file); if not s then return nil end
  local f = {}
  for line in s:gmatch("[^\n]+") do
    local k, rest = line:match("^(%S+) (.*)$"); f[k] = {}
    for n in rest:gmatch("%S+") do table.insert(f[k], tonumber(n)) end
  end
  return f
end

-- the crop for a photo that is now turned to orientation o. crops are stored as seen after turning, so they have to
-- be moved along when the photo was turned since
local function crop_for(f, mode, margin, o)
  local d = mode == "full" and margin + (f.unsure[1] == 1 and UNSURE or 0) or -TIGHT
  local b, px = mode == "full" and f.outer or f.inner, f.pixel
  local x1, y1, x2, y2 = b[1] - d * px[1], b[2] - d * px[2], b[3] + d * px[1], b[4] + d * px[2]
  local was = math.floor(f.orientation[1])
  if o ~= was then
    if was & 4 ~= 0 then x1, y1, x2, y2 = y1, x1, y2, x2 end
    if was & 2 ~= 0 then x1, x2 = 1 - x2, 1 - x1 end
    if was & 1 ~= 0 then y1, y2 = 1 - y2, 1 - y1 end
    if o & 2 ~= 0 then x1, x2 = 1 - x2, 1 - x1 end
    if o & 1 ~= 0 then y1, y2 = 1 - y2, 1 - y1 end
    if o & 4 ~= 0 then x1, y1, x2, y2 = y1, x1, y2, x2 end
  end
  local function fit(v) return math.max(0, math.min(1, v)) end
  return { fit(x1), fit(y1), fit(x2), fit(y2) }
end

local function set_crop(image, dir, f, c)
  return set_modules(image, dir, "set", { { "ashift", 5, ashift(table.unpack(f.ashift)), true }, { "crop", 3, crop(table.unpack(c)), true } })
end

local function has_tag(image, name)
  for _, t in ipairs(image:get_tags()) do if t.name == name then return true end end
  return false
end

local function set_tag(image, name)
  for _, n in ipairs({ TAG_DONE, TAG_REVIEW, TAG_FAIL }) do
    local t = dt.tags.find(n)
    if n ~= name and t then image:detach_tag(t) end
  end
  if name then image:attach_tag(dt.tags.create(name)) end
end

-- photos to look at are marked in the ways chosen in the panel. what was changed is written down next to what was found,
-- so that it can be taken back when a later run finds nothing wrong
local function marks_of(base)
  local m = {}
  for k, v in (read(base .. ".marks") or ""):gmatch("(%S+) ([^\n]*)\n") do m[k] = v end
  return m
end

local function unmark(image, base)
  local m = marks_of(base)
  if m.color and image[m.color] then image[m.color] = false end
  if m.rating then
    local before, set = m.rating:match("^(%S+) (%S+)$")
    if image.rating == tonumber(set) then image.rating = tonumber(before) end      -- unless it was rated since
  end
  os.remove(base .. ".marks")
end

-- how: tag (true or false), color ("red", ... or nil), rating (-1 to 5 or nil)
local function mark(image, base, how, tag)
  unmark(image, base)
  local m = {}
  if how.color and not image[how.color] then image[how.color] = true; m[#m + 1] = "color " .. how.color .. "\n" end
  if how.rating and image.rating ~= how.rating then
    m[#m + 1] = "rating " .. math.floor(image.rating) .. " " .. how.rating .. "\n"; image.rating = how.rating
  end
  if #m > 0 then write(base .. ".marks", table.concat(m)) end
  -- the panel recognizes its own crops by a tag, so a cropped photo always has one
  if how.tag then set_tag(image, tag) else set_tag(image, tag == TAG_REVIEW and TAG_DONE or nil) end
end

-- is it still marked, or has somebody looked at it and taken the marks off
local function is_marked(image, base)
  if has_tag(image, TAG_REVIEW) then return true end
  local m = marks_of(base)
  return m.color and image[m.color] or m.rating and image.rating == tonumber(m.rating:match("(%S+)$")) or false
end

-- options: mode ("full" or "tight"), margin (pixels around the photo for full), lens (lens correction for raws
-- first) and mark (how to mark photos to look at, see mark() above; only a tag when left out). returns how many went which way, and a note for each picture.
-- progress(finished, text) is called often; when it returns false, no new pictures are started
local function process(images, options, progress, dir)
  local mode, margin, how = options.mode, options.margin or 10, options.mark or { tag = true }
  local n = { ok = 0, review = 0, fail = 0, skip = 0 }; local notes = {}
  local waiting, checking, todo, done = {}, {}, 0, 0       -- todo: how many are waiting or checking
  local stopped, heard = false, os.time()

  local function tell(text)
    write(dir .. "/alive", "")
    if progress and not progress(done, text) then stopped = true end
  end
  local function finish(image, what, why, base)
    if base then
      if what == "ok" then unmark(image, base); set_tag(image, TAG_DONE)
      else mark(image, base, how, what == "review" and TAG_REVIEW or TAG_FAIL) end
    end
    n[what] = n[what] + 1; done = done + 1; notes[#notes + 1] = { image = image, what = what, why = why or "" }
  end

  -- take whatever the edge finder has ready
  local function collect()
    local got = false
    for id, a in pairs(waiting) do
      local r = result(dir, id, "detect")
      if r then
        got = true; waiting[id] = nil; a.found = r
        local f = r.status ~= "fail" and recall(a.base)
        local c = f and crop_for(f, mode, margin, math.floor(f.orientation[1]))
        if f and set_crop(a.image, dir, f, c) then
          tell("checking " .. a.image.filename)
          a.after = dir .. "/" .. id .. "-after.jpg"; export(a.image, a.after, 1600)
          submit(dir, id, "verify", { id, a.before, a.after, a.base, table.unpack(c) }); checking[id] = a
        else
          os.remove(a.before); todo = todo - 1; finish(a.image, "fail", r.note, a.base)
        end
        break                                              -- the tables may have changed
      end
    end
    for id, a in pairs(checking) do
      local r = result(dir, id, "verify")
      if r then
        got = true; checking[id] = nil; todo = todo - 1; os.remove(a.before); os.remove(a.after)
        if a.found.status == "ok" and r.status == "ok" then finish(a.image, "ok", "", a.base)
        else finish(a.image, "review", r.status ~= "ok" and r.note or a.found.note, a.base) end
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
            for id, a in pairs(t) do finish(a.image, a.found and "review" or "fail", "the edge finder stopped", a.base) end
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
    local known = (has_tag(image, TAG_DONE) or has_tag(image, TAG_REVIEW)) and recall(base)
    local busy, turn, ours, lens = inspect(image, dir)
    local want_lens = options.lens and image.is_raw and not lens
    if known then
      -- how it is turned now. if only the file says so, that has to be how it was measured as well
      local now = turn >= 0 and turn or known.auto[1] == 1 and math.floor(known.orientation[1]) or nil
      if want_lens or not now or not (ours or not busy) then known = nil else known.now = now end
    end
    if known then
      -- found before: only change the crop
      tell("changing " .. image.filename)
      if set_crop(image, dir, known, crop_for(known, mode, margin, known.now)) then
        if is_marked(image, base) then finish(image, "review", "changed to " .. mode .. ", still marked for review", base)
        else finish(image, "ok", "changed to " .. mode) end
      else finish(image, "fail", "settings could not be applied") end
    else
      -- cropped by this script, but it has to be done again
      if busy and ours and (has_tag(image, TAG_DONE) or has_tag(image, TAG_REVIEW)) and reset_crop(image, dir) then busy = nil end
      local id = tostring(i); local before = dir .. "/" .. id .. "-before.jpg"
      if busy then finish(image, "skip", busy)
      else
        tell("exporting " .. image.filename)
        if want_lens then use_lens_correction(image, dir) end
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

function M.process(images, options, progress)
  local dir = start_finder()
  local ok, n, notes = pcall(process, images, options, progress, dir)
  write(dir .. "/stop", "")                                -- the edge finder removes the folder with the exports
  if not ok then error(n, 0) end
  return n, notes
end

-- ------------------------------------------------------------------ panel

local busy = false
local status = dt.new_widget("label") { label = "select photos, then extract", halign = "start" }
local margin                -- only full uses it, so it is hidden for tight
local function show_margin(mode) margin.visible = mode.value ~= "tight" end

local mode = dt.new_widget("combobox") {
  label = "crop",
  tooltip = "full: keep the whole photo, with a thin strip of background\ntight: no background, trims a sliver of the photo",
  value = math.max(1, dt.preferences.read("photo_extract", "mode", "integer")),
  changed_callback = function(w)
    dt.preferences.write("photo_extract", "mode", "integer", w.selected)
    if margin then show_margin(w) end
  end,
  "full", "tight" }

margin = dt.new_widget("slider") {
  label = "margin", tooltip = "pixels of background to keep around the photo",
  soft_min = 0, soft_max = 100, hard_min = 0, hard_max = 500, step = 1, digits = 0 }
-- set once the slider knows its range, or it is rounded to a step of the wrong size
margin.value = tonumber(dt.preferences.read("photo_extract", "margin", "string")) or 10

local lens = dt.new_widget("check_button") {
  label = "lens correction first (raws)",
  tooltip = "switch on lens correction before looking for the edges. only for raw files where it has not been set yet",
  value = dt.preferences.read("photo_extract", "lens", "bool"),
  clicked_callback = function(w) dt.preferences.write("photo_extract", "lens", "bool", w.value) end }

-- how to mark photos that need a look. any combination works
local COLORS, RATINGS = { "red", "yellow", "green", "blue", "purple" }, { -1, 1, 2, 3, 4, 5 }
local function choice(name, first, label, tooltip, ...)
  local saved = tonumber(dt.preferences.read("photo_extract", name, "string")) or first
  return dt.new_widget("combobox") {
    label = label, tooltip = tooltip, value = saved,
    changed_callback = function(w) dt.preferences.write("photo_extract", name, "string", tostring(w.selected)) end, ... }
end
local mark_label = dt.new_widget("section_label") { label = "mark photos to review" }
local mark_tag = choice("mark_tag", 1, "tag", "adds the tag photo extract|needs review, or photo extract|not found", "yes", "no")
local mark_color = choice("mark_color", 1, "color label", "adds this color label", "none", table.unpack(COLORS))
local mark_rating = choice("mark_rating", 1, "rating", "sets this rating. the one before comes back when a later run finds nothing wrong",
  "unchanged", "rejected", "1 star", "2 stars", "3 stars", "4 stars", "5 stars")

local button = dt.new_widget("button") {
  label = "extract photos",
  tooltip = "straighten and crop the selected pictures. pictures that are already cropped or straightened are skipped",
  clicked_callback = function()
    if busy then dt.print("photo extract is still running"); return end
    local images = {}; for _, i in ipairs(dt.gui.action_images) do images[#images + 1] = i end
    if #images == 0 then dt.print("no photos selected"); return end
    busy = true
    local keep = math.floor(margin.value + .5); dt.preferences.write("photo_extract", "margin", "string", tostring(keep))
    local stop = false
    local job = dt.gui.create_job("extracting photos", true, function(j) stop = true; j.valid = false end)
    local ok, n = pcall(M.process, images, { mode = mode.value, margin = keep, lens = lens.value,
      mark = { tag = mark_tag.selected == 1, color = COLORS[mark_color.selected - 1], rating = RATINGS[mark_rating.selected - 1] } }, function(done, text)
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
    dt.new_widget("box") { orientation = "vertical", mode, margin, lens, mark_label, mark_tag, mark_color, mark_rating, button, status }, nil, nil)
  show_margin(mode)         -- after the panel is built, which shows everything in it
end

if dt.gui.current_view().id == "lighttable" then install()
else
  dt.register_event("photo_extract", "view-changed", function(_, _, new)
    if new.id == "lighttable" then install() end
  end)
end

M.button, M.mode, M.margin, M.lens = button, mode, margin, lens
M.mark_tag, M.mark_color, M.mark_rating = mark_tag, mark_color, mark_rating

-- for darktable's script manager: switching the script off hides the panel
local function visible(on) if M.installed then dt.gui.libs["photo_extract"].visible = on end end
M.destroy = function() visible(false) end
M.restart = function() visible(true) end
M.show = M.restart
M.destroy_method = "hide"

return M
