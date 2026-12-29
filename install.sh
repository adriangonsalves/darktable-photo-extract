#!/bin/bash
# sets up the Python packages and adds the panel to darktable
# usage: ./install.sh [darktable settings folder]   (default: ~/.config/darktable)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
config="${1:-$HOME/.config/darktable}"

if [ ! -d "$config" ]; then
  echo "There is no darktable settings folder at $config. Start darktable once, or give the right folder." >&2
  exit 1
fi

echo "Setting up Python packages in $here/venv"
if [ ! -x "$here/venv/bin/python" ]; then
  if command -v uv >/dev/null; then uv venv -q --python 3.12 "$here/venv"; else python3 -m venv "$here/venv"; fi
fi
if command -v uv >/dev/null; then
  uv pip install -q --python "$here/venv/bin/python" -r "$here/requirements.txt"
else
  "$here/venv/bin/python" -m pip install -q -r "$here/requirements.txt"
fi
"$here/venv/bin/python" -c 'import cv2, numpy, PIL.ImageCms'

command -v exiftool >/dev/null || echo "Note: exiftool was not found. Without it, photos taken with the camera turned are marked for review."

start="dofile(\"$here/photo_extract.lua\")"
if [ -f "$config/lua/tools/script_manager.lua" ]; then
  # this settings folder has its own copy of the darktable scripts: add one more script to it
  cat > "$config/lua/contrib/photo_extract.lua" <<LUA
--[[ photo extract: straighten and crop photos and documents that were photographed.
     this only starts the real script in $here ]]

local script_data = $start

script_data.metadata = {
  name = "photo extract",
  purpose = "straighten and crop photos and documents that were photographed",
  author = "photo-extract",
  help = ""
}

return script_data
LUA
  echo "Done. Restart darktable, then switch on 'photo extract' in the scripts panel in the lighttable."
else
  # darktable's built-in script manager runs luarc when it starts
  touch "$config/luarc"
  if ! grep -qF "photo_extract.lua" "$config/luarc"; then
    [ -s "$config/luarc" ] && [ -n "$(tail -c1 "$config/luarc")" ] && echo >> "$config/luarc"
    echo "$start" >> "$config/luarc"
  fi
  echo "Done. Restart darktable: 'photo extract' is in the right panel of the lighttable."
fi
