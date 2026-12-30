-- used by the automatic test: runs the panel on pictures in a throwaway darktable and writes down what happened
local dt = require "darktable"
local OUT = os.getenv("PE_OUT"):gsub("\\", "/")
local log = io.open(OUT .. "/log.txt", "w")
local function say(...) log:write(table.concat({ ... }, " "), "\n"); log:flush() end
dt.control.sleep(4000)
local ok, e = pcall(function()
  say("panel", tostring(PANEL ~= nil), "os", dt.configuration.running_os, "tmp", dt.configuration.tmp_dir)
  local images = {}
  for name in os.getenv("PE_PICTURES"):gmatch("[^;]+") do images[#images + 1] = dt.database.import((name:gsub("\\", "/"))) end
  say("pictures", #images)
  for _, step in ipairs({ { mode = "full", margin = 10 }, { mode = "tight" }, { mode = "full", margin = 40 } }) do
    local t = os.time()
    local n, notes = PANEL.process(images, step)
    say("RESULT", step.mode, "ok", n.ok, "review", n.review, "fail", n.fail, "skip", n.skip, "seconds", os.time() - t)
    for _, x in ipairs(notes) do say("  ", x.image.filename, x.what, x.why) end
    for _, i in ipairs(images) do
      local f = dt.new_format("jpeg"); f.quality = 90; f.max_width = 900; f.max_height = 900
      f:write_image(i, OUT .. "/" .. i.filename:gsub("%..*$", "") .. "-" .. step.mode .. (step.margin or "") .. ".jpg", false)
    end
  end
end)
say("finished", tostring(ok), tostring(e)); log:close(); dt.control.sleep(3000); os.exit(0)
