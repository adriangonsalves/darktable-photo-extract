# photo extract

A darktable panel that finds the photo or document in a picture, then straightens and crops it.
It is made for old prints photographed with a camera: select hundreds, click once, check the few it is unsure about.

![Eight prints after one click: straightened and cropped](docs/images/after.jpg)

- **No copies.** It fills in darktable's own *rotate and perspective* and *crop* modules. Your raws stay raw,
  and you can change or undo every crop in the darkroom.
- **Any background.** Plain card, a table or a patterned book cover.
- **Two crops.** *Full* keeps the whole photo with as much background as you like. *Tight* shows no background.
- **It says when it is unsure.** Doubtful photos are tagged for review.
- **Nothing leaves your computer.** There is no AI model and no online service.

## What you need

- darktable 5.8 or newer with Lua scripts, on Windows, macOS or Linux.
- On macOS and Linux, Python 3.10 or newer, or [uv](https://docs.astral.sh/uv/). On Windows, the installer takes care of
  Python.

It has been tested with 5.8.0 and a 5.9 build on macOS. Windows support is new: an automatic test runs the panel in
darktable 5.8.0 for Windows, but it has had little everyday use. It has not been tested on Linux.

## Install on Windows

1. Start darktable once, so that it creates its settings folder, and close it again.
2. Download [the files](https://github.com/adriangonsalves/darktable-photo-extract/archive/refs/heads/main.zip), right-click
   the zip file and choose **Extract All**. Pick a folder where it can stay, such as `C:\photo-extract`. The panel runs
   from there.
3. In that folder, double-click **install.bat**. If Windows shows a warning, choose **More info** and **Run anyway**. It
   downloads Python and a few packages into this folder and adds the panel to darktable.
4. Start darktable. **photo extract** is in the right panel of the lighttable. If you don't see it, open the **scripts**
   panel at the bottom left and switch it on there.

If your settings are not in `%LOCALAPPDATA%\darktable`, start the installer from a command prompt with the right folder:
`install.bat "D:\my settings"`

darktable for Windows can't run scripts from folders with accented or other non-English letters in their names. That
includes your user folder, if your user name has such letters.

A small black window appears for a moment each time you click **extract photos**. That is normal.

## Install on macOS and Linux

1. Close darktable.
2. Download this repository to a folder where it can stay. The panel runs from there.

   ```sh
   git clone https://github.com/adriangonsalves/darktable-photo-extract.git
   cd darktable-photo-extract
   ```

3. Run the installer. It puts the Python packages in this folder and adds the panel to darktable.

   ```sh
   ./install.sh
   ```

   If your settings are not in `~/.config/darktable`, add the folder: `./install.sh /path/to/settings`

4. Start darktable. If you don't see **photo extract** in the right panel of the lighttable, open the **scripts**
   panel at the bottom left and switch it on there.

## Update, move or remove

**Update on Windows:** close darktable and double-click **update.bat** in the panel's folder. It downloads the latest
version, replaces the files and runs the installer.

**Update on macOS and Linux:** run `git pull`, then restart darktable.

**Move the folder:** run the installer again from the new place. darktable then uses that folder.

**Remove:** delete `lua/contrib/photo_extract.lua` from darktable's settings folder, or the `photo_extract.lua` line
from its `luarc` file. Your crops stay.

## Use

1. Select the pictures in the lighttable. Each should show **one** photo or document.
2. Choose the settings:
   - **crop:** *full* or *tight*.
   - **margin:** (full only) how many pixels of background to keep around the photo. The default is 10.
   - **lens correction first (raws):** switches on darktable's lens correction before looking for the edges. It only
     does this for raw files where lens correction has not been set yet. If you correct the lens yourself, do it before
     extracting, because doing it afterwards moves the edges slightly.
   - **mark photos to review:** how to point out photos that need a look, because something was doubtful or no photo was
     found. Use a tag, a color label, a rating, or any combination.
3. Click **extract photos**.
4. When it has finished, open the **collections** panel, choose **tag**, and look at **photo extract**:

| Tag | Meaning |
|---|---|
| `done` | All four edges are clear and the result was checked. |
| `needs review` | Cropped, but something was doubtful. Have a look. |
| `not found` | No photo was found. The picture was not cropped. |

**About the marks:** your own color labels stay, and a rating that was replaced comes back when a later run finds nothing
wrong. Take the marks off once you have looked at a photo. If you run the panel again on photos that are still marked,
they get the kind of mark that is chosen now. darktable may give new pictures 1 star when it imports them, so choose
another rating to tell them apart. Without the tag, cropped photos that need review are tagged `done`, because the panel
uses that tag to recognize its own crops.

**Change the crop or margin later:** select the photos and run it again with other settings. This is nearly instant.

**Turned a photo in the lighttable?** Run it again as well. The rotate buttons there turn the photo but leave the crop
where it was, which is a fault in darktable (seen in 5.8.0). Running the panel again puts the crop back in place. The
*orientation* module in the darkroom does not have this problem.

**Correct a crop:** change *crop* or *rotate and perspective* in the darkroom. Don't run the panel on that photo again,
because it would replace your correction.

**Pictures you cropped yourself** are skipped. So are pictures that use the *borders* or *enlarge canvas* modules.

**Undo:** in the darkroom's **history** panel, click the step before *rotate and perspective*.

### Tips for photographing prints

- Leave some space around all four sides.
- Use a background that differs from the edge of the print. White on white is the hardest case.
- Use soft light from both sides, so that lifted corners cast less shadow.
- Keep the print within about 15 degrees of straight. Upside down and sideways are fine.
- An aperture of about f/8 keeps all four edges sharp.

## How it works

`photo_extract.lua` runs inside darktable and `find_edges.py` runs next to it. While darktable exports one
picture, the edge finder works on the ones before it.

### 1. Export

darktable exports the picture at full size with its current edits to a temporary folder. HDR exports (PQ and HLG)
are first turned into an ordinary picture, scaled so that bright areas keep their detail.

### 2. Find the four sides

A photo lying on something has four long, straight edges that end at its corners. Drawings behind it and things
pictured in it rarely do. So the finder looks for lines, and never needs to know what the background is.

- On a copy about 1000 pixels wide, it measures how clearly the color changes at every point, compared with the area
  around it. That keeps busy textures from counting as edges.
- It collects up to 40 strong lines in each direction, at up to about 15 degrees from straight.
- It tries every combination of two lines across and two down. Each outline is scored on how strong its sides are, on
  its weakest side and weakest stretch, and on whether the lines stop at the corners.
- If two outlines are nearly equal and differ in one side only, it checks whether the edges really carry on to the
  longer one.
- If there is a slightly larger outline with a band of plain paper all along its inside, the photo has a white
  border, and the larger outline is used.

### 3. Find the exact edges

On the full-size picture, it looks across each side at 160 places and finds the gentle curve with the strongest color
change along it. Prints are rarely quite flat, so the sides may bend. The corners are where neighboring curves cross,
which also works when the corners themselves are rounded or worn.

### 4. Work out the settings

It solves for the five *rotate and perspective* settings (rotation, two lens shifts, shear and aspect) that turn the
four corners into a rectangle. The proportions come from the average length of opposite sides. The crop is then set
from the bent sides:

- **Full:** outside the outermost point of each side, by the margin you chose. Doubtful photos get 20 pixels more.
- **Tight:** 10 pixels inside the innermost point of each side.

The settings are applied as a temporary darktable style, which is deleted afterwards.

### 5. Check

darktable exports the result once more, smaller, and it is compared with what the settings should show. If they
don't match, the photo is marked for review.

### When a photo needs review

- the outline is faint
- the exact edge can be seen along less than 55 % of a side
- another, clearly different outline is almost as good
- a corner lies outside the picture
- the outline covers less than 30 % of the picture
- the camera's orientation could not be read
- darktable's result differs from the plan

## Limits

- One photo in each picture. Several prints in one shot are not separated.
- Bent sides are not straightened, because darktable's modules can't do that. *Full* shows a little background along
  them and *tight* trims a little more.
- Rounded corners show background in both crops.
- Creases and strongly curled prints can't be flattened.
- It depends on the current versions of darktable's *rotate and perspective* (5) and *crop* (3) settings. A later
  darktable may need an update here.

### How well it does

- **55 pictures**, nearly all of real prints on plain card or a patterned cover: every print was outlined correctly,
  and 47 pictures needed no review. The finder was tuned on this set.
- **60 made-up pictures** with exactly known corners, many with white borders: 56 were right, usually to within a
  pixel, and 37 of those were still marked for review. The 4 wrong ones were all marked for review too.

So it tends to ask for a second look rather than get something wrong unnoticed. Twelve pictures took 30 to 40
seconds on a laptop.

## Where things are kept

- **Exports:** in a `photo-extract-…` folder in the system's temporary folder. Each is deleted once its photo is
  finished, and the folder goes at the end. If darktable is closed or crashes, it is removed after about 5 minutes.
- **Found settings:** in `photo_extract` in darktable's settings folder. They are small and make changing the crop
  or margin quick. If you delete them, the photos are searched again.
- **Your crops:** in darktable's library and `.xmp` files, like any other edit.

## Something went wrong?

| What you see | What to try |
|---|---|
| The panel is missing | Switch it on in the **scripts** panel. Start darktable with `darktable -d lua` to see messages. |
| Everything is "not found", "the edge finder stopped" | Run the installer again, then look at `photo_extract/v3/error.txt` in the settings folder. |
| A photo is skipped | It already has a crop or perspective correction. Switch that off first. |

## Files

- `photo_extract.lua`: the panel in darktable
- `find_edges.py`: finds the edges and works out the settings
- `install.sh`, `install.bat` and `install.ps1`: set up Python and add the panel
- `update.bat`: gets the latest version on Windows
- `tests/` and `.github/`: the automatic test on Windows
- `docs/`: the web page

## Pictures

The prints in the screenshots are from the Library of Congress Photochrom collection (no known restrictions), placed on
backgrounds digitally.

## License

GPL-3.0, see [LICENSE](LICENSE). The perspective math follows darktable's own `src/iop/ashift.c`.

This project was written with AI assistance (Claude).
