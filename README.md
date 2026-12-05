# derfleischmann.screensaver-dim

A headless Omarchy shell plugin that dims your displays to 1% while the Omarchy
screensaver is running, then puts the previous brightness back when it closes.

Since Omarchy 4.6 the screensaver is a native Wayland layer-shell overlay that
animates the Omarchy branding (an ASCII logo) with `ttfx`-style effects on a
black background, one surface per output. An OLED at full brightness next to a
big glowing animation wastes power and glows through the night; at 1% the
animation is still visible and the panel is effectively off.

![Screenshot](screenshot.png)

## Requirements

Omarchy 4.6 or newer. The 4.6 screensaver replaced the old terminal window with
a `wlr-layer-shell` overlay (namespace `org.omarchy.screensaver`), which is what
this version watches. Earlier Omarchy releases used a terminal window with the
class `org.omarchy.screensaver`; version 0.1 of this plugin watched that.

## Files

| File | Purpose |
|---|---|
| `manifest.json` | Omarchy plugin manifest, `service`-only entry point, `keepLoaded: true` |
| `Service.qml` | The whole service: Hyprland layer watcher, startup reconciliation, dim/restore orchestration, `Process` runs |
| `Model.js` | Pure logic: event parsing, layer-surface refcounting, `hyprctl layers` query, bash command builders, shell quoting |

## Behavior

- **Trigger**: any layer-shell surface with namespace
  `org.omarchy.screensaver`. That is the namespace the native screensaver uses,
  so this covers the idle screensaver, `omarchy-launch-screensaver` run by hand,
  and `omarchy-toggle-screensaver`.
- **On the first screensaver surface**: record the current brightness of every
  enabled monitor, then set each to 1%. Recorded values are `monitor=value`
  lines in the state file.
- **On the last screensaver surface closing**: replay the recorded values and
  delete the state file. Restoring with no state file is a no-op, so a double
  restore cannot do harm.
- **Multi-monitor**: the screensaver creates one surface per output, and
  Hyprland emits one `openlayer`/`closelayer` event for each. The service keeps a
  count, dims on the 0→1 edge, and restores when the count returns to 0. Dimming
  again on a second output would save the already-dimmed 1% and lose the real
  value, so only the first surface dims.
- **Startup recovery**: if the shell starts while a screensaver is already up,
  the service first restores any stale saved brightness, then asks Hyprland how
  many screensaver surfaces are on screen. If one is still up it dims again, so
  a shell restart neither leaves the display stuck at 1% nor leaves the
  screensaver at full brightness for the rest of its run.
- **Disabled-while-running safety net**: `omarchy-toggle-screensaver` only
  flips a flag; it does not close a running screensaver, so a toggle while the
  screensaver is up used to leave the display stuck at 1% (the close restore
  never fires). The service watches the `screensaver-off` toggle file
  (`~/.local/state/omarchy/toggles/screensaver-off`) with a `FileView` plus a
  slow poll; if the toggle flips while the service is dimmed or still tracking
  surfaces, it restores immediately instead of waiting for a close that never
  comes.
- **No OSD**: `--no-osd` is passed so no brightness popup appears behind the
  screensaver or on wake.

## Settings

Edit the properties at the top of `Service.qml`:

```qml
readonly property int  dimPercent: 1
readonly property bool noOsd: true
```

`dimPercent` is passed straight through to `omarchy-brightness-display`, so any
value it accepts works. `noOsd: false` restores the on-screen indicator.

## Install

The plugin is installed by hand, not from git, so `omarchy plugin add/update`
(which need a remote) do not apply. To install elsewhere:

1. Copy this directory to `~/.config/omarchy/plugins/derfleischmann.screensaver-dim/`.
2. Add the enablement entry to `~/.config/omarchy/shell.json`:

```json
"plugins": [
  { "id": "derfleischmann.screensaver-dim" }
]
```

3. Validate and load:

```bash
omarchy plugin validate ~/.config/omarchy/plugins/derfleischmann.screensaver-dim
omarchy-restart-shell
```

To remove, drop the directory and the `plugins[]` entry, then restart the shell.

## Verify

```bash
# before
ddcutil --bus 6 --skip-ddc-checks getvcp 10 --brief     # VCP 10 C 80 100

omarchy-launch-screensaver
hyprctl layers -j | jq -r '.[] | .levels | to_entries[] | .value[] | .namespace' | grep org.omarchy.screensaver
ddcutil --bus 6 --skip-ddc-checks getvcp 10 --brief     # VCP 10 C 1 100
cat ~/.local/state/derfleischmann.screensaver-dim/brightness

# dismiss the screensaver (mouse, keypress, or: wtype -k Escape)
ddcutil --bus 6 --skip-ddc-checks getvcp 10 --brief     # back to 80

journalctl --user --since "5 min ago" | grep screensaver-dim
```

For a hands-off check, `timeout 10 omarchy-launch-screensaver force` lets the
screensaver close itself and still exercises both edges.

Logs read `screensaver layer opened, count 1` and
`dimming to 1% (screensaver-opened)`, then
`restoring saved brightness (screensaver-closed)`.

## Hardware note

Brightness goes through `omarchy-brightness-display`, which routes internal
panels to `brightnessctl` and external DDC/CI monitors to `ddcutil`. This was
developed against a single external LG ULTRAGEAR over HDMI
(`ddcutil --bus 6 --skip-ddc-checks getvcp 10 --brief`). On a laptop panel the
same code applies, but the internal backlight clamps differently and DDC is not
involved.

Keyboard backlight is deliberately untouched: locking the screen already drives
it via `omarchy-brightness-keyboard`, and fighting that would leave the keyboard
dark after a lock.
