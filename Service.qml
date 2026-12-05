import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import "Model.js" as Model

// A headless singleton: watches the Omarchy screensaver's layer-shell
// surfaces, records the current brightness of every enabled monitor, drops
// them to `dimPercent`, then puts the recorded values back when the last
// surface closes.
//
// Omarchy 4.6 replaced the terminal-based screensaver with a native
// wlr-layer-shell overlay (namespace org.omarchy.screensaver), so this service
// listens to openlayer/closelayer instead of openwindow/closewindow.
//
// The service is constructed with no QML parent (third-party services are
// created with createObject(null)), and omarchy-shell keeps it alive in its
// service map. `keepLoaded` in the manifest stops a plugin hot-reload from
// tearing it down mid-screensaver.
Item {
  id: root

  // Injected by omarchy-shell. Unused today, declared so the shell does not
  // warn, and available if the plugin later needs to surface settings.
  property var shell: null
  property var manifest: null

  readonly property string brightnessBin: "omarchy-brightness-display"
  readonly property string hyprctlBin: "hyprctl"
  readonly property int dimPercent: 1
  readonly property bool noOsd: true

  // Outside ~/.config on purpose: writing into the plugins tree would trigger a
  // plugin rescan, which would rebuild this service.
  readonly property string stateDir: (Quickshell.env("XDG_STATE_HOME") || root.home + "/.local/state") + "/derfleischmann.screensaver-dim"
  readonly property string statePath: stateDir + "/brightness"
  readonly property string home: Quickshell.env("HOME")
  readonly property string togglesDir: (Quickshell.env("XDG_STATE_HOME") || root.home + "/.local/state") + "/omarchy/toggles"
  readonly property string screensaverDisabledPath: togglesDir + "/screensaver-off"

  // Number of screensaver layer surfaces up right now, one per output.
  property int screensaverSurfaces: 0

  // Tracks whether we're currently dimmed (have saved state)
  property bool isDimmed: false

  // Mirrors the screensaver-off toggle file's existence (see FileView below).
  property bool screensaverDisabled: false

  // Serializes dim/restore so a quick open-then-close cannot interleave the two
  // Process runs and restore a stale value over a fresh one.
  property bool busy: false

  // Reason of the running restore, so a startup restore can trigger the layer
  // count that recovers a screensaver which was already up when the shell
  // started.
  property string lastRestoreReason: ""

  // Bumped by every screensaver layer event. A startup count is discarded and
  // retried if an event lands while hyprctl is answering, because the snapshot
  // may predate that event.
  property int layerEventSerial: 0
  property int countedSerial: 0

  function log(message) {
    console.log("screensaver-dim:", message)
  }

  // The shell can start while a screensaver is already up, leaving 1% behind
  // with nothing left to close it. Put the recorded values back on startup,
  // then ask Hyprland whether a screensaver is still running and dim again if
  // it is.
  Component.onCompleted: {
    root.log("service started, state path " + root.statePath)
    // The stuck-state check runs first so a toggle-while-running situation is
    // logged; the restore itself stays unconditional (it is a no-op without a
    // state file, and it is the only recovery from a restart mid-screensaver).
    root.checkForStuckState()
    root.restoreBrightness("startup")
  }

  function eventParts(event, count) {
    return Model.eventParts(event, count)
  }

  function handleHyprlandEvent(event) {
    var name = String(event && event.name ? event.name : "")
    if (name !== "openlayer" && name !== "closelayer") return

    var parts = root.eventParts(event, 1)
    root.handleLayerEvent(String(parts[0] || ""), name === "openlayer")
  }

  function handleLayerEvent(namespace, opened) {
    if (!Model.isScreensaverLayer(namespace)) return

    root.layerEventSerial++
    var next = Model.layerCountAfter(root.screensaverSurfaces, namespace, opened)
    root.screensaverSurfaces = next
    root.log("screensaver layer " + (opened ? "opened" : "closed") + ", count " + next)

    // Only the 0 -> 1 edge dims, so a second screensaver output does not
    // overwrite the saved brightness with the already-dimmed value.
    if (opened && next === 1) {
      root.dimBrightness("screensaver-opened")
    } else if (!opened && next === 0) {
      root.restoreBrightness("screensaver-closed")
    }
  }

  function dimBrightness(reason) {
    if (root.busy) {
      root.log("skip dim (" + reason + "), busy")
      return
    }
    root.busy = true
    root.log("dimming to " + root.dimPercent + "% (" + reason + ")")
    dimProcess.command = ["bash", "-lc", Model.dimCommand(root.brightnessBin, root.statePath, root.dimPercent, root.noOsd)]
    dimProcess.running = true
  }

  function restoreBrightness(reason) {
    if (root.busy) {
      root.log("skip restore (" + reason + "), busy")
      return
    }
    root.busy = true
    root.lastRestoreReason = reason
    root.log("restoring saved brightness (" + reason + ")")
    restoreProcess.command = ["bash", "-lc", Model.restoreCommand(root.brightnessBin, root.statePath, root.noOsd)]
    restoreProcess.running = true
  }

  // Hyprland does not replay layer events, so a shell started mid-screensaver
  // needs one query to learn what is already on screen.
  function refreshScreensaverSurfaces(reason) {
    if (root.busy) {
      root.log("skip layer count (" + reason + "), busy")
      return
    }
    root.busy = true
    root.countedSerial = root.layerEventSerial
    root.log("counting screensaver layers (" + reason + ")")
    layerCountProcess.output = ""
    layerCountProcess.command = ["bash", "-lc", Model.layerCountCommand(root.hyprctlBin)]
    layerCountProcess.running = true
  }

  function isScreensaverDisabled() {
    // Toggle file exists (screensaver disabled) when it's created
    return root.screensaverDisabled
  }

  function checkForStuckState() {
    // If screensaver is disabled but we still have dimmed state or tracked
    // surfaces, this is a stuck state from toggling while screensaver was
    // running
    if (root.isScreensaverDisabled() && (root.isDimmed || root.screensaverSurfaces > 0)) {
      root.log("detected stuck state: screensaver disabled but still dimmed/tracked (surfaces=" + root.screensaverSurfaces + ", dimmed=" + root.isDimmed + ")")
      root.restoreBrightness("screensaver-disabled-while-running")
      root.screensaverSurfaces = 0
    }
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) { root.handleHyprlandEvent(event) }
  }

  Process {
    id: dimProcess
    stdout: StdioCollector {
      onStreamFinished: root.log("dim finished: " + this.text)
    }
    stderr: StdioCollector {
      onStreamFinished: root.log("dim stderr: " + this.text)
    }
    onExited: function(exitCode, exitStatus) {
      root.busy = false
      if (exitCode === 0) {
        root.isDimmed = true
      }
      root.log("dim exitCode=" + exitCode + " status=" + exitStatus)
    }
  }

  Process {
    id: restoreProcess
    stdout: StdioCollector {
      onStreamFinished: root.log("restore finished: " + this.text)
    }
    stderr: StdioCollector {
      onStreamFinished: root.log("restore stderr: " + this.text)
    }
    onExited: function(exitCode, exitStatus) {
      var reason = root.lastRestoreReason
      root.busy = false
      root.isDimmed = false
      root.log("restore exitCode=" + exitCode + " status=" + exitStatus + " (" + reason + ")")
      if (reason === "startup") root.refreshScreensaverSurfaces("startup-recovery")
    }
  }

  Process {
    id: layerCountProcess
    property string output: ""

    stdout: StdioCollector {
      onStreamFinished: layerCountProcess.output = String(this.text)
    }
    stderr: StdioCollector {
      onStreamFinished: root.log("layer count stderr: " + this.text)
    }
    onExited: function(exitCode, exitStatus) {
      root.busy = false
      var text = String(layerCountProcess.output).trim()
      var count = parseInt(text, 10)
      root.log("layer count exitCode=" + exitCode + " status=" + exitStatus + " output=" + text)

      if (exitCode !== 0 || isNaN(count) || count < 0) {
        root.log("keeping screensaver layer count " + root.screensaverSurfaces)
        return
      }

      // A layer opened or closed while hyprctl was answering. The snapshot may
      // predate it; the event already updated the count, so query again rather
      // than clobbering it with stale data.
      if (root.layerEventSerial !== root.countedSerial) {
        root.refreshScreensaverSurfaces("event-during-count")
        return
      }

      root.screensaverSurfaces = count
      if (count > 0 && !root.isDimmed) root.dimBrightness("startup-recovered")
    }
  }

  FileView {
    id: screensaverToggleFile
    path: root.screensaverDisabledPath
    watchChanges: true
    printErrors: false
    onLoaded: {
      root.screensaverDisabled = true
      root.checkForStuckState()
    }
    onFileChanged: reload()
    onLoadFailed: {
      root.screensaverDisabled = false
    }
  }

  Timer {
    interval: 5000
    running: true
    repeat: true
    onTriggered: root.checkForStuckState()
  }
}
