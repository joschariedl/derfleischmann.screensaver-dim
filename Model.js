.pragma library

// Pure helpers for the screensaver dim service. Everything here is a function of
// its arguments so the QML layer only has to orchestrate calls.

// Omarchy 4.6 renders the screensaver as one wlr-layer-shell overlay per output
// with this namespace. It is no longer a terminal window, so there is no
// toplevel class to watch.
var screensaverNamespace = "org.omarchy.screensaver"

// Hyprland delivers layer events as `openlayer>>namespace` and
// `closelayer>>namespace`; the same events can also arrive as a typed object
// with parse(). Prefer parse() and fall back to splitting the raw payload.
function eventParts(event, count) {
  try {
    if (event && event.parse) return event.parse(count)
  } catch (error) {
  }
  return String(event && event.data ? event.data : "").split(",")
}

function isScreensaverLayer(namespace) {
  return String(namespace || "") === screensaverNamespace
}

// Reference count of the screensaver's layer surfaces. Hyprland emits one
// openlayer/closelayer event per output, all with the same namespace, and
// closelayer carries no address, so a counter is enough. Clamping at zero
// makes a close after a forced reset (screensaver toggled off while running)
// harmless.
function layerCountAfter(count, namespace, opened) {
  if (!isScreensaverLayer(namespace)) return Math.max(0, Number(count) || 0)
  var next = (Number(count) || 0) + (opened ? 1 : -1)
  return next < 0 ? 0 : next
}

// Hyprland does not replay events to a new client, so startup has to ask for
// the surfaces that are already up. This counts every nested layer-surface
// object with the screensaver namespace across monitors and levels.
function layerCountCommand(hyprctlBin) {
  return hyprctlBin + " layers -j | jq --arg ns " + shellQuote(screensaverNamespace) +
    " -r '[.. | objects | select(.namespace? == $ns)] | length'"
}

// A bash body that records every enabled monitor's current brightness into the
// state file and then sets it to `percent`. Quoting is defensive: monitor names
// come from the compositor and may contain spaces.
function dimCommand(brightnessBin, statePath, percent, noOsd) {
  var osd = noOsd ? "--no-osd " : ""
  return [
    "mkdir -p " + shellQuote(dirname(statePath)),
    ": > " + shellQuote(statePath),
    "for m in $(hyprctl monitors -j | jq -r '.[] | select(.disabled != true) | .name'); do",
    "  v=$(" + brightnessBin + " --monitor \"$m\" 2>/dev/null) || continue",
    "  case \"$v\" in (*[!0-9]*|'') continue ;; esac",
    "  printf '%s=%s\\n' \"$m\" \"$v\" >> " + shellQuote(statePath),
    "  " + brightnessBin + " " + osd + "--monitor \"$m\" " + percent + "% >/dev/null 2>&1",
    "done",
  ].join("\n")
}

// A bash body that replays the state file back onto each monitor and removes
// it. Nothing is written when no state exists, so restoring twice is a no-op.
function restoreCommand(brightnessBin, statePath, noOsd) {
  var osd = noOsd ? "--no-osd " : ""
  return [
    "[ -s " + shellQuote(statePath) + " ] || exit 0",
    "while IFS='=' read -r m v; do",
    "  [ -n \"$m\" ] || continue",
    "  " + brightnessBin + " " + osd + "--monitor \"$m\" \"$v%\" >/dev/null 2>&1",
    "done < " + shellQuote(statePath),
    "rm -f " + shellQuote(statePath),
  ].join("\n")
}

function dirname(path) {
  var text = String(path || "")
  var slash = text.lastIndexOf("/")
  if (slash <= 0) return "/"
  return text.slice(0, slash)
}

// Single-quote for bash. Embedded quotes are closed, escaped, reopened.
function shellQuote(value) {
  return "'" + String(value === undefined || value === null ? "" : value).replace(/'/g, "'\\''") + "'"
}
