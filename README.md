# WayStep Image Viewer

`waystep-image-viewer` is GNOME's Image Viewer
([Loupe](https://gitlab.gnome.org/GNOME/loupe)) for WayStep, drawn with
WayStep's toolkit in the same look as the control centre and the file
manager.

- **Pictures:** PNG, JPEG, TIFF, WebP, SVG, XPM and PNM through wstk's
  decoders, and GIF, BMP, ICO, TGA, JPEG XL and whatever else gdk-pixbuf's
  loaders read. Animated GIFs (and animated WebP or PNG, where a loader
  reads them) play. Photos are turned upright as their EXIF data says.
- **A folder at a time:** opening a picture opens its folder; the arrow
  keys, Home and End, the toolbar or a sideways touchpad swipe step
  through it, in name order with numbers compared as numbers. Pictures
  next to the one shown are decoded ahead on a worker thread. The folder
  is watched: pictures added, removed or changed by other programs show
  at once. Several pictures named on the command line, or dropped
  together, are shown as a set; a folder shows its pictures.
- **Zoom and pan:** best fit (never larger than the picture's own size),
  100%, 200% and 300% from the zoom button, zoom in and out by 1.5×, the
  wheel zooming at the pointer, Ctrl with a touchpad's two-finger scroll
  zooming smoothly, and dragging or two-finger scrolling to pan a picture
  larger than the window. Zoomed in, pixels show as sharp squares; zoomed
  out, the picture is drawn from halved copies so fine detail does not
  shimmer. Zoom is in device pixels: 100% shows each picture pixel on one
  screen pixel at any output scale.
- **Turn:** a quarter either way, keeping the point at the middle.
- **Background:** Loupe's light background, or its darker one for a
  transparent picture drawn mostly in colours too light to show on it.
- **Edit:** turn, mirror and crop PNG, JPEG, TIFF, BMP and ICO pictures,
  the crop free or at the picture's own ratio, square, 5:4, 4:3, 3:2 or
  16:9, then Save over the original or Save As. Saving writes a temporary
  file and renames it over the picture, so a failure leaves it as it was.
- **Properties** (F9): image size, physical size and pixel density, format,
  file size and date, folder, and from EXIF the date taken, place, camera,
  lens, aperture, exposure, ISO, focal length, software, creator,
  copyright and comment.
- **File work:** Move to Trash (with Undo, as the freedesktop Trash
  specification keeps it, like the file manager), Delete Permanently
  after asking, Copy (the picture as PNG and its file), Open With (the
  desktop portal's application chooser), Set as Background
  (`waystep-setbg`, filling the screen), Open (the portal's file chooser),
  New Window, and dragging a picture that fits out to other programs.
- **Fullscreen** (F11 or a double click), and Keyboard Shortcuts (F1).

## Keys

| Key | Action |
| --- | --- |
| Right, Left, Home, End | Next, previous, first, last picture |
| Ctrl+O, Ctrl+N | Open, New Window |
| Ctrl+C | Copy |
| Delete, Shift+Delete | Move to Trash, Delete Permanently |
| Ctrl+Shift+O | Open With |
| Ctrl+F8 | Set as Background |
| Ctrl+R, Ctrl+Shift+R | Rotate clockwise, counterclockwise |
| Ctrl++ or +, Ctrl+- or - | Zoom in, out |
| Ctrl+0 or 0, Ctrl+1 or 1, Ctrl+2 or 2 | Best fit, 100%, 200% |
| Ctrl+Arrows | Pan |
| F11, Escape | Fullscreen, leave it |
| F9, Alt+Return | Properties |
| F10, right click | Main menu |
| E | Edit; then Ctrl+S saves, Ctrl+Shift+S saves as, H and V mirror, Escape cancels |
| F1, Ctrl+? | Keyboard Shortcuts |
| Ctrl+W, Ctrl+Q | Close |

## Not in this viewer

Loupe's GPU tiling for very large pictures (here a picture is decoded
whole, up to wstk's 20 000 pixel side), its sandboxed glycin decoders,
pinch and rotate touch gestures, printing, and colour management (ICC
profiles are not applied). HEIF and AVIF show only where a gdk-pixbuf
loader for them is installed.

## Building

It builds against [wstk](https://github.com/iainh/wstk), the WayStep
Toolkit, which `zig build` fetches at the version `build.zig.zon` pins
(`zig build --fork=../wstk` uses a checkout instead). Beyond its
requirements it needs gdk-pixbuf and libdbus.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

## Testing

`zig build test` runs the unit tests: EXIF parsing, the zoom and pan
arithmetic, orientation, halving and the renderer, the crop, the folder's
order, and the Trash. `scripts/capture.sh` runs the viewer in a headless
WayStep on generated test pictures (which need Python's Pillow), captures
best fit, 200%, the properties, the menu, the editing view, a turned and
a transparent picture and the empty window, and checks that editing saves
a turned picture and that Move to Trash moves it. `OUTPUTS=1280x1024@2`
captures at scale 2. It needs WayStep built in `../waystep/zig-out` and
writes captures to `.amp/in/artifacts`.

Its icon, in `data/icons`, installs into the hicolor theme at 64, 128 and
256 pixels.

Licence: GPL-2.0-or-later, like WayStep. See `COPYING`.
