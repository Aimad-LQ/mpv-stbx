# Keyboard Layouts Pack (`layouts/`)

Ready-to-use keyboard layout files for `mpv-stbx.lua` so mpv shortcuts keep working seamlessly without switching your OS keyboard language — **100% config-driven, with zero edits needed inside `mpv-stbx.lua`**.

## Available Layouts

| File | Layout Key (`keyboard_layout=...`) | Keyboard Type |
| :--- | :--- | :--- |
| `ar-101.conf` | `ar` | Arabic (Windows 101, QWERTY) |
| `ar-102.conf` | `ar_102` | Arabic (Windows 102, QWERTY) |
| `ar-102-azerty.conf` | `ar_azerty` | Arabic (Windows 102, AZERTY) |
| `fr-azerty.conf` | `fr_azerty` | French AZERTY (102-key -> QWERTY physical keys) |
| `de-qwertz.conf` | `de_qwertz` | German QWERTZ (102-key -> QWERTY physical keys) |
| `ru-jcuken.conf` | `ru` | Russian (ЙЦУКЕН / JCUKEN) |
| `uk-jcuken.conf` | `uk` | Ukrainian (ЙЦУКЕН) |
| `fa-standard.conf` | `fa` | Persian / Farsi (Standard) |
| `el-greek.conf` | `el` | Greek (Standard) |

## How to Use

1. **Single language:** Copy your chosen `.conf` file from `layouts/` into your mpv `script-opts/` folder and rename it to `stbx_layouts.conf`.
2. **Multiple languages at once:** Paste the `[<name>]`, `[<name>:shift]`, `[<name>:override]`, and `[<name>:vk]` sections from any layout files into a single `script-opts/stbx_layouts.conf` file (keeping one `[modifiers]` block at the top).
3. **Activate in `script-opts/mpv-stbx.conf`:**
   ```ini
   keyboard_layout=ar           # single layout
   keyboard_layout=ar,fr_azerty # multiple layouts simultaneously
   keyboard_layout=off          # disable completely
   ```
4. **Add your own custom language:** Just add a new `[my_lang]` section in `stbx_layouts.conf` and set `keyboard_layout=my_lang` in `mpv-stbx.conf` — you never need to touch `mpv-stbx.lua`.
