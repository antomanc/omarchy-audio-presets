# Audio Presets

Switch output and microphone together between saved presets, from the Omarchy bar or a hotkey.

![Audio Presets: the preset list and the editor](preview.png)

A preset is an output (speakers, monitor, headphones, Bluetooth…) plus, optionally, a microphone. Picking one moves both at once, along with any audio that is already playing. The bar shows the name of the preset in use.

- **Bar:** left click opens the panel, right click goes to the next connected preset, middle click to the previous one.
- **Panel:** click a preset to apply it. Disconnected devices are greyed out and skipped when cycling, and the list updates when you plug something in.
- **Editor:** name, icon, output and microphone (picked from the devices you have now), and a shortcut. New presets start from your current setup. Presets can be reordered and deleted (with a confirmation).
- **Shortcuts:** record them in the panel by pressing the keys. You can give each preset its own, and add one each for next preset, previous preset and opening the panel. If the combination is already taken, the panel tells you by what, and you can take it over or pick another.
- **Robust matching:** devices are matched by part of their name, so a preset keeps working when a USB or Bluetooth device comes back with a new ID.

Languages: English, Italian. It follows the language picked in Omarchy.

## Install

```bash
omarchy plugin add https://github.com/antomanc/omarchy-audio-presets --enable
```

Or from the Omarchy plugin marketplace once it is listed. Then click the widget in the bar. With no presets saved, every connected output stands in as one: press **n**, or the save icon on a row, to start your own list.

## Remove

```bash
omarchy plugin remove antomanc.audio-presets
```

Removing the widget also removes the shortcuts it registered. A combination you took over from another bind comes back after the next Hyprland config reload (`hyprctl reload`).

## Keyboard

In the panel:

| Key | Action |
| --- | --- |
| ↑ ↓ | Move the selection |
| Enter / Space | Apply the selected preset |
| 1-9 | Apply the preset in that position |
| n | New preset |
| e | Edit the selected preset |
| s | Shortcuts |
| Ctrl ↑ ↓ | Reorder |
| x | Delete (press twice) |
| Esc | Back / close |

While recording a shortcut, Esc cancels and Backspace removes the shortcut. Super+Escape and a 15 second timeout also stop the recording.

## How it works

- **Switching:** devices are read with `pactl`, and a preset is applied with Omarchy's own `omarchy-audio-output-set-default` and `omarchy-audio-input-set-default`, which also move streams that are already playing.
- **Settings:** presets and shortcuts are stored in this widget's entry in `~/.config/omarchy/shell.json`, written by the panel. You never need to edit the file, but you can: each preset is `{ "name", "icon", "output", "input", "shortcut" }`, where `output` and `input` are case-insensitive fragments of a device's name or description.
- **Shortcuts:** they are bound in Hyprland at runtime with `hyprctl eval` and bound again after every config reload. Your Hyprland config files are never edited. They show up in Omarchy's keybindings menu as "Audio preset: …", "Next audio preset" and so on.
- **Recording:** while you record a shortcut, Hyprland switches to an empty submap, so every key reaches the panel. That includes combinations another bind already uses, which is how the panel can tell you which one.

### IPC

For scripts and your own keybindings:

```bash
omarchy-shell antomanc.audio-presets next          # next connected preset
omarchy-shell antomanc.audio-presets previous
omarchy-shell antomanc.audio-presets slot 2        # preset in position 2
omarchy-shell antomanc.audio-presets apply Desk    # preset by name
omarchy-shell antomanc.audio-presets current       # name of the preset in use
omarchy-shell antomanc.audio-presets list
omarchy-shell antomanc.audio-presets create        # open the editor for a new preset
omarchy-shell antomanc.audio-presets edit 1
omarchy-shell antomanc.audio-presets shortcuts
omarchy-shell antomanc.audio-presets toggle        # open/close the panel
```

## FAQ

**How do I switch audio output and microphone together on Omarchy?**
Save each setup (say, headset, or speakers with the webcam mic) as a preset, then pick it from the
bar, a keyboard shortcut or `omarchy-shell antomanc.audio-presets apply <name>`. Audio that is
already playing moves too.

**Can I switch between headphones and speakers with a hotkey on Hyprland?**
On Omarchy, yes: record a shortcut for each preset, or one for "next preset", in the panel. The
plugin binds it in Hyprland at runtime without editing your config files.

**My Bluetooth or USB headset gets a new ID every time it reconnects. Will the preset still work?**
Yes. Presets match part of the device name, not its ID, and disconnected devices are skipped.

**Does it work on plain Hyprland without Omarchy?**
No. It is a plugin for Omarchy's Quickshell-based shell and uses Omarchy's audio commands.

## Requirements

Omarchy with the Quickshell-based shell (Quattro), PipeWire with `pipewire-pulse` (for `pactl`) and `jq`. All of them ship with Omarchy.

## Development

```bash
node tests/model.test.js
omarchy plugin validate .
omarchy agent look plugin .
```

`Model.js` holds the logic (matching, cycling, editing, shortcut parsing and binding) with no QML in it, so the tests run under plain Node.

## License

MIT, see [LICENSE](LICENSE).
