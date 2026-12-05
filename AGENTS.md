# AGENTS.md — derfleischmann.screensaver-dim

Guidance for agents and humans editing this plugin. Read before touching
`Service.qml` or `Model.js`. `README.md` has the user-facing description.

## What this is

A `service`-only Omarchy shell plugin (no bar widget, no panel). It watches the
Omarchy screensaver's `wlr-layer-shell` surfaces, saves each enabled monitor's
brightness, sets them to 1%, and restores on the last close.

Three files, ~230 lines total. The whole thing is small; the risk is not
complexity, it is leaving a display stuck at 1% or restoring a stale value.

## Layout

- `manifest.json` — `schemaVersion: 1`, `kinds: ["service"]`,
  `entryPoints.service: "Service.qml"`, `keepLoaded: true`.
- `Service.qml` — the event handler, the surface count, the startup query, and
  the three `Process` runs.
- `Model.js` — pure functions only, no QML types. Node-testable.

## Invariants — breaking any of these can strand the user at 1%

1. **Save before dim, and save every monitor in the same shell run.**
   `Model.dimCommand` truncates the state file, reads each monitor, appends
   `monitor=value`, then sets 1% — all inside one `bash -lc`. Do not split this
   into several QML `Process` round-trips: a failure between "read" and "write"
   is exactly how a dim with no recorded value gets committed, which is
   unrecoverable by the plugin.
2. **Restore is idempotent and always ends by deleting the state file.** If the
   file is missing or empty, `restoreCommand` exits 0 without touching anything.
   Startup restore and screensaver-close restore both rely on this.
3. **Startup restore is mandatory, not a nicety.** `Component.onCompleted`
   calls `restoreBrightness("startup")`. That clears any stale state from a
   shell restart mid-screensaver. The startup layer count that follows is also
   mandatory: Hyprland does not replay events, so without
   `refreshScreensaverSurfaces("startup-recovery")` a screensaver that is still
   running would stay at full brightness until it closes.
4. **Only the 0→1 edge dims.** `handleLayerEvent` dims when the count becomes 1.
   Dimming again on the second output would save the already-dimmed 1% and lose
   the real value.
5. **Count surfaces, do not assume one.** The native screensaver creates one
   surface per output and Hyprland emits one `openlayer`/`closelayer` event per
   surface. The payload is only the namespace — there is no address to track —
   so `Model.layerCountAfter` refcounts and clamps at zero.
6. **A layer event during the startup count invalidates the count.** The event
   handler bumps `layerEventSerial`; `layerCountProcess` compares it with
   `countedSerial` and re-queries instead of applying a snapshot that may
   predate the event. Without this, a screensaver starting during startup can
   be missed and stay bright.
7. **`busy` guards all three Process runs.** Dim, restore, and the layer count
   share one `busy` flag. Do not add a fourth Process without extending the
   guard, and keep the startup retry outside the old run's `onExited` before
   starting the next one.
8. **Never write state inside `~/.config`.** The state path is
   `$XDG_STATE_HOME/derfleischmann.screensaver-dim/brightness`. Anything written
   under `~/.config/omarchy/plugins/` triggers a plugin rescan, which would
   rebuild this service mid-screensaver.
9. **`FileView` has no `exists` property.** Track toggle-file existence through
   `onLoaded` (present) / `onLoadFailed` (absent), and call `reload()` in
   `onFileChanged` — `text()` is stale in the change signal itself. This is the
   same pattern `Commons/Color.qml` uses for `~/.config/omarchy/shell.toml`.
10. **The toggle-file watch guards the one path `closelayer` never covers.**
    `omarchy-toggle-screensaver` only flips a flag file; a screensaver surface
    that is already running keeps running, so no `closelayer` event fires and
    the normal restore never triggers. The `FileView` on
    `~/.local/state/omarchy/toggles/screensaver-off` (backed by a slow poll, in
    case `watchChanges` misses a same-second create) is what restores in that
    case. Do not remove it — the failure it guards (display stuck at 1% with no
    close event coming) is exactly invariant 1's risk.

## Omarchy shell facts this plugin depends on

Established by reading the shell source; re-verify if the shell is upgraded.

- **Omarchy 4.6 changed the screensaver from a toplevel window to a native
  layer-shell overlay.** `/usr/lib/omarchy-screensaver/omarchy-screensaver` is a
  Rust + Wayland + ttfx binary that creates one `zwlr_layer_surface_v1` per
  output with namespace `org.omarchy.screensaver`. There is no terminal, no Qt,
  and no Hyprland client/window class any more. This is the regression that
  broke 0.1: `openwindow`/`closewindow` never fire for it. Verify with:
  `hyprctl layers -j | jq -r '.[] | .levels | to_entries[] | .value[] | .namespace'`.
- **Third-party services get no QML parent.** `shell.qml` `ensureService` calls
  `comp.createObject(..., null)` for third-party plugins, so the instance is
  rooted only by the shell's service map. Nothing to parent to; a plain `Item`
  root is correct.
- **Enabling is `plugins[]` in shell.json.** `PluginRegistry.isEnabled` returns
  `findEntryLocation(...).found` for third-party, which matches
  `{"id": "<plugin-id>"}` in the `plugins` array. There is no separate enabled
  flag, and `disabledPlugins` takes precedence.
- **`keepLoaded: true` is load-bearing for reloads.** Without it, writing any
  file in the plugin dir tears the service down and rebuilds it. With it, the
  instance survives — which also means **code changes need
  `omarchy-restart-shell`, not just a save.** This cost real debugging time: an
  `import Quickshell` fix appeared not to apply until the shell was restarted.
- **No host API is needed.** Detection uses the global `Hyprland` singleton via
  `Connections { target: Hyprland; function onRawEvent(event) }`. The injected
  `shell` and `manifest` properties are declared but unused; keep them declared
  so the shell does not warn.
- **Layer event shapes**: `openlayer>>org.omarchy.screensaver` and
  `closelayer>>org.omarchy.screensaver`. The payload is just the namespace, with
  no comma-separated fields and no address. `Model.eventParts` still prefers
  `event.parse()` and falls back to `event.data.split(",")`; both paths yield
  the namespace as element 0. Keep both.
- **Startup query**: `hyprctl layers -j` nests surfaces under
  `monitor.levels.<level>[]`, each with a `namespace`. `Model.layerCountCommand`
  counts them with `jq --arg ns ... '[.. | objects | select(.namespace? == $ns)] | length'`.
  Keep the `--arg` quoting; the namespace is not interpolated raw into the jq
  expression.
- **The old terminal screen is gone in 4.6.** 0.1 watched class
  `org.omarchy.screensaver`; this version intentionally does not, because
  current Omarchy never produces that class. If support for pre-4.6 is ever
  needed, add it as a separate path rather than replacing the layer path.

## Bash generation gotcha that already bit once

`Model.dimCommand` / `restoreCommand` build multi-line scripts and MUST join with
`"\n"`, never `"; "`. Joining with `"; "` produces `for ...; do;  cmd; done`,
which is a bash syntax error (`bash: syntax error near unexpected token ';'`).
The failure is silent in the shell log because stderr was empty. If you change
either array, run `bash -n` on the generated string before trusting it.

`layerCountCommand` is a one-liner but still gets a `bash -n` check, and
`bash /tmp/count.sh` should print `0` or a positive integer outside a
screensaver.

## Testing `Model.js`

`.pragma library` prevents `import`, so strip it and eval:

```bash
node -e '
const fs = require("fs");
let src = fs.readFileSync("Model.js", "utf8").replace(".pragma library", "");
eval(src + "; /* assertions here */");
'
```

Worth covering: the layer count across open/close and clamping at zero
(`layerCountAfter`), the namespace predicate (`isScreensaverLayer`),
`eventParts` with both a `parse` object and a plain `data` string, `shellQuote`
on a name containing a single quote, and `bash -n` on all three command
builders. A quick loop that also writes the scripts to `/tmp/opencode` is the
fastest way to syntax-check them.

## Manual verification loop

The plugin dimmed and restored real hardware during development; there is no
automated test for the QML side.

```bash
# syntax-check the generated bash before running it
# (generate via the node snippet above, then:)
bash -n dim.sh && bash -n restore.sh && bash -n count.sh

# end to end; timeout closes the screensaver itself so both edges fire
timeout 10 omarchy-launch-screensaver force

# while it runs, from another terminal:
hyprctl layers -j | jq -r '.[] | .levels | to_entries[] | .value[] | .namespace' | grep org.omarchy.screensaver
ddcutil --bus 6 --skip-ddc-checks getvcp 10 --brief     # expect 1
cat ~/.local/state/derfleischmann.screensaver-dim/brightness   # monitor=original

# after it closes: expect the original value back, state file gone

# recovery path: shell restart mid-screensaver
timeout 20 omarchy-launch-screensaver force
omarchy-restart-shell   # expect startup restore, then re-dim because the layer is still up

journalctl --user --since "2 min ago" | grep screensaver-dim
```

The logs now read `screensaver layer opened, count 1`,
`dimming to 1% (screensaver-opened)`, `layer count ... output=1` on a startup
recovery, and `restoring saved brightness (screensaver-closed)`.

**Dismissing the screensaver for an interactive test**: `wtype -k Escape` is
the verified way. Do not use `pkill -f omarchy-screensaver` — it matches the
killing shell's own command line and can deadlock the tool session. The clean
hands-off option is `timeout N omarchy-launch-screensaver force`: the timeout
kills the client, Hyprland emits `closelayer`, and the restore path runs.

There is no `hyprctl closewindow` for a layer surface, and Hyprland 0.56+
parses `hyprctl dispatch` as Lua, so the old keyword form is a syntax error.

## House style

- Properties are `readonly` unless something writes them (`screensaverSurfaces`,
  `isDimmed`, `screensaverDisabled`, `busy`, `lastRestoreReason`,
  `layerEventSerial`, `countedSerial`).
- Comments explain *why*, not what. The 0→1 edge, the startup count, and the
  state-path location each have a comment because the reasoning is not obvious
  from the code.
- Monitor names come from the compositor and may contain spaces; every
  interpolation goes through `shellQuote` or explicit quoting. Keep it that way.
- After editing, run `omarchy plugin validate` and restart the shell, then
  confirm in the log rather than assuming.

## Repository workflow

This plugin lives in its own private GitHub repository
(`joschariedl/derfleischmann.screensaver-dim`). Any change made here must be committed, pushed to that
repository, and merged into the default branch (`main`) automatically — do
not leave changes uncommitted or only local. Commit with a clear message, push
the branch, and merge (fast-forward when possible) so the repository stays in
sync with this working copy.
