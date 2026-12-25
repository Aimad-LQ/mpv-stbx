# mpv-stbx v1.0 (Statebox Core for mpv)

An all-in-one, event-driven core script for **mpv** that unifies session state persistence, smart watch-later/resume, playlist management, bookmarks, seek undo/redo, color menus, and non-Latin/non-QWERTY keyboard layout remapping into a single lightweight core.

> **Standalone & Modular:** `mpv-stbx.lua` works **completely standalone on its own** — you do **not** need `mpv-stbx-clip`, `social_guides`, or even `user-input.lua` unless you want custom playlist name prompts. Every built-in module can also be enabled or disabled individually in `mpv-stbx.conf`.
>
> **Note:** Built for personal use with AI assistance and shared as-is under the MIT License, without guaranteed ongoing support.
> Looking for the standalone FFmpeg/NVENC video clipper & social framing guides? See **`mpv-stbx-clip`**.

## Features & Problems Solved

| Feature | Problem It Solves |
| :--- | :--- |
| **Property Persistence & Profiles** | Prevents losing volume, subtitle, and picture settings between sessions, while excluding specific folders (`excluded_folders`) or toggling a clean `Native/RAW Mode` for color-accurate work. |
| **History & Smart Watch-Later** | Remembers your last played file/playlist and avoids cluttering watch-later with intros or already-finished credits (also supports local proxy/torrent streams via `active-source`). |
| **Autoload, Directory Scanner & Playlist Sorter** | Replaces manual file queuing with batched natural episode sorting, item pinning, and playlist locking so large folders stay fast and in order. |
| **Playlist Saver & Custom Naming** | Lets you save and reload `.m3u8` playlists on the fly with a custom name prompt (uses the included `uosc`-enhanced `user-input.lua`). |
| **Event-Driven Seek Undo / Redo** | Fixes accidental seeks instantly without the CPU overhead or periodic timers of heavier undo/redo scripts. |
| **Bookmarks (`uosc` Menu)** | Lets you mark, merge, and jump back to key moments in long videos using clean chapter-style bookmarks. |
| **Color & Quality Menu** | Gives quick `uosc` menu controls to tweak or reset contrast, brightness, gamma, saturation, sharpness, and deband without memorizing keybinds. |
| **Keyboard Layout Remapper (`layouts/`)** | Fixes broken mpv shortcuts when your OS keyboard is set to Arabic (101/102/AZERTY), French AZERTY, German QWERTZ, Russian, Ukrainian, Persian, or Greek — **100% config-driven, without editing the script**. |
| **Alpha Background Switcher** | Lets you cycle solid background colors (black, white, gray, etc.) behind transparent/alpha videos or renders. |
| **Repeatable Frame Stepping** | Smooth, delay-controlled frame-by-frame forward/backward stepping (`.` / `,`) for precise inspection. |
| **Smart Pause & Panscan** | Automatically pauses playback when minimizing the window and remembers zoom/panscan preference. |
| **Master PID Lock & Shared Event Dispatcher** | Prevents multiple open mpv windows from overwriting each other's saved state and avoids conflicts from running 10+ separate scripts. |

## What You Need (Requirements)

- **Required:** **mpv 0.38+** (minimum, required for `user-data/` & `~~state/` APIs) / **mpv 0.42+** (recommended) — [Official Website](https://mpv.io/) · [Downloads / Installation](https://mpv.io/installation/) · [Direct Release v0.42.0](https://github.com/mpv-player/mpv/releases/tag/v0.42.0)
- **Included in this repo:**
  - `mpv-stbx.lua` — standalone core script
  - `user-input.lua` — *(optional, enhanced for `uosc`)* a customized version of `mpv-user-input` improved specifically for seamless **`uosc` UI integration** (clean `uosc`-matched ASS/OSD styling, responsive OSD scaling, and smooth text prompts for custom playlist names & notes)
  - `mpv-stbx.conf` — main settings
  - `stbx_layouts.conf` — default Arabic 101 layout (plus 9 ready-made layouts in [`layouts/`](layouts/))
- **Recommended:** [uosc](https://github.com/tomasklaen/uosc) — required for interactive menus (Color & Quality, Remove Bookmark, Background Picker, and `uosc.conf` control buttons)

## Installation

1. Copy `mpv-stbx.lua` (and optionally `user-input.lua`) into your mpv `scripts/` folder.
2. Copy `mpv-stbx.conf` and `stbx_layouts.conf` into your mpv `script-opts/` folder.
3. Restart mpv.

## Using or Adding Keyboard Languages (Without Editing the Script)

The layout remapper is **100% config-driven** — you never need to modify `mpv-stbx.lua`:

1. Pick your layout file from [`layouts/`](layouts/) (e.g., `ar-101.conf`, `ar-102.conf`, `ar-102-azerty.conf`, `fr-azerty.conf`, `de-qwertz.conf`, `ru-jcuken.conf`, `uk-jcuken.conf`, `fa-standard.conf`, `el-greek.conf`) and copy it to `script-opts/stbx_layouts.conf` (or combine multiple language sections into one `stbx_layouts.conf`).
2. Set `keyboard_layout` in `script-opts/mpv-stbx.conf`:
   ```ini
   keyboard_layout=ar             # Arabic 101
   keyboard_layout=ar_azerty      # Arabic 102 AZERTY
   keyboard_layout=ar,fr_azerty   # Multiple layouts at once
   keyboard_layout=off            # Disable remapper
   ```
3. To support any other language, add `[<name>]` (and optional `[<name>:shift]`, `[<name>:override]`, `[<name>:vk]`) sections to `stbx_layouts.conf` and reference `<name>` in `mpv-stbx.conf`.

## Adding Buttons to `uosc.conf` & `input.conf`

### 1. `script-opts/uosc.conf` (`controls=` toolbar buttons)
You can add any of these buttons directly into your `controls=` line in `script-opts/uosc.conf`:

```ini
# Add Bookmark button
command:bookmark_add:script-message add-bookmark?Add Bookmark

# Auto Next toggle
cycle:arrow_right_alt:auto_next@mpv_stbx:no/yes!?Auto Next

# Smart Pause toggle
cycle:picture_in_picture_alt:smart_pause@mpv_stbx:no/yes!?Smart Pause

# Resume last session when idle & Stop button
<idle>command:play_arrow:script-message statebox-resume?Play
command:stop:script-message statebox-stop?Stop

# Zoom to Fill (Panscan) toggle
cycle:aspect_ratio:panscan@mpv_stbx:no/yes!?Zoom to Fill
```

### 2. `input.conf` (`uosc` menu entries & keybindings)
```ini
.                     script-binding mpv_stbx/perfect-forward-step
,                     script-binding mpv_stbx/perfect-backward-step
CTRL+z                script-binding mpv_stbx/undo
CTRL+SHIFT+z          script-binding mpv_stbx/redo
CTRL+p                script-binding mpv_stbx/save-playlist         #! Playlist > Save Playlist
CTRL+ALT+p            script-binding mpv_stbx/save-playlist-custom  #! Playlist > Save Playlist As...
ALT+b                 script-binding mpv_stbx/save-bookmark         #! Playlist > Bookmarks > Save
CTRL+ALT+b            script-binding mpv_stbx/save-bookmark-merge   #! Playlist > Bookmarks > Save & Merge
ALT+r                 script-binding mpv_stbx/remove-bookmark-menu  #! Playlist > Bookmarks > Remove
F10                   script-binding mpv_stbx/color-quality         #! Video > Color & Quality
CTRL+ALT+BS           script-message-to mpv_stbx color-reset-all    #! Video > Reset Color & Quality
CTRL+b                script-binding mpv_stbx/open_bg_menu          #! Studio > Background > Pick Color
SHIFT+b               script-binding mpv_stbx/toggle_bg             #! Studio > Background > Next Color
ALT+d                 script-message statebox-toggle-mode           #! Studio > Raw / Design Mode
```

## Performance Notes

- **Very Large Folders (1,000+ files):** Playlist sorting runs in batches (`sort_batch_size=50`, `sort_step_interval=10`) to keep the UI responsive; on slower CPUs/HDDs you can lower `sort_batch_size` or disable unused modules (`enable_color_menu=no`, `enable_undo_redo=no`, `keyboard_layout=off`) in `mpv-stbx.conf`.

## Works Great With (Optional Companion Scripts)

- [**mpv-stbx-clip**](https://github.com/Aimad-LQ/mpv-stbx-clip) — Fast FFmpeg/NVENC video & audio clipping.
- [**mpv-smart-drop**](https://github.com/Aimad-LQ/mpv-smart-drop) — Smart drag-and-drop with archive subtitles and `Shift`/`Ctrl` queuing (integrates with `statebox-skip-sort`).

## Credits, Licenses & Attributions

This project builds on and respects the work of the mpv open-source community:
- **Property Persistence:** Based on [mpv-persist-properties](https://github.com/d87/mpv-persist-properties) by **d87** (MIT License).
- **Text Input Prompts (`user-input.lua`):** Originally created by **CogentRedTester** ([mpv-user-input](https://github.com/CogentRedTester/mpv-user-input), MIT License), modified for seamless `uosc` UI integration.
- **Seek Undo / Redo:** Inspired by community seek undo/redo scripts such as **Eisa01**'s [mpv-undoredo](https://github.com/Eisa01/mpv-scripts), rewritten in a simplified, event-driven form with zero periodic timers.
- **Playlist & Autoload Concepts:** Inspired by mpv's built-in `autoload.lua` and **jonniek**'s [mpv-playlistmanager](https://github.com/jonniek/mpv-playlistmanager).
- **UI Menus:** Designed for integration with **tomasklaen**'s [uosc](https://github.com/tomasklaen/uosc).

## License

MIT License — see [LICENSE](LICENSE).
