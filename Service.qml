import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.SystemTray
import qs.Commons

import "Identity.js" as Identity
import "Windows.js" as Windows
import "Compositor.js" as Compositor
import "Dock.js" as Dock
import "Persistence.js" as Persistence
import "Process.js" as Proc

Item {
  id: root

  property var shell: null
  property var manifest: null
  property var pluginRegistry: null
  property var barWidgetRegistry: null

  readonly property string moduleName: "io.github.hogar1977.top-bar-dock"
  readonly property string shelfWorkspace: "special:omarchy-minimized"
  readonly property int toggleGraceMs: 1000
  readonly property string home: Quickshell.env("HOME")
  readonly property string stateHome: Quickshell.env("XDG_STATE_HOME") || (home + "/.local/state")
  readonly property string stateDir: stateHome + "/omarchy/top-bar-dock"
  readonly property string pinnedFilePath: stateDir + "/pinned.json"
  readonly property string legacyPinnedPath: home + "/.config/omarchy/plugins/io.github.hogar1977.top-bar-dock/pinned.json"
  readonly property int pinFileMaxBytes: 65536
  readonly property int snapshotMaxBytes: 1048576
  readonly property int procInfoMaxPids: 64
  // /proc/environ and cmdline are special files: cap each read and never
  // interpolate PIDs into the script body.
  readonly property string procInfoScript:
      'for pid in "$@"; do\n'
    + '  case "$pid" in ""|*[!0-9]*) continue ;; esac\n'
    + '  [ -d "/proc/$pid" ] || continue\n'
    + '  gio=$(timeout 1 head -c 8192 "/proc/$pid/environ" 2>/dev/null | tr "\\0" "\\n" | grep -E "^GIO_LAUNCHED_DESKTOP_FILE=" | head -n1 | cut -d= -f2-)\n'
    + '  gioid=$(basename "$gio" .desktop 2>/dev/null)\n'
    + '  exe=$(timeout 1 readlink "/proc/$pid/exe" 2>/dev/null); exeb=$(basename "$exe")\n'
    + '  cmd=$(timeout 1 head -c 512 "/proc/$pid/cmdline" 2>/dev/null | tr "\\0" " ")\n'
    + '  earg=$(printf "%s\\n" "$cmd" | sed -n "s/.* -e \\([^ ]*\\).*/\\1/p" | head -n1); eargb=$(basename "$earg")\n'
    + '  kids=$(timeout 1 ps --ppid "$pid" -o comm= 2>/dev/null | tr "\\n" "," | head -c 200)\n'
    + '  appurl=$(printf "%s\\n" "$cmd" | grep -o -- "--app=[^ ]*" | head -n1 | cut -d= -f2-)\n'
    + '  cmdb=${cmd%% *}; cmdbb=$(basename "$cmdb")\n'
    + '  echo "$pid|${gioid//|/ }|${exeb//|/ }|${eargb//|/ }|${kids//|/ }|${appurl//|/ }|${cmdbb//|/ }"\n'
    + 'done\n'

  readonly property var taskbarWindows: Hyprland.toplevels.values
  readonly property var activeWindow: Hyprland.activeToplevel
  readonly property var currentWorkspace: Hyprland.focusedWorkspace
  readonly property int currentWorkspaceId: currentWorkspace ? currentWorkspace.id : -1

  property var pinnedIds: []
  property var pinMeta: ({})
  property var entryIndex: []
  property var snapshotByAddress: ({})
  property var liveWindows: []
  property var pseudoByAddress: ({})
  property var identityCache: ({})
  property int identityGeneration: 0
  property int appVersion: 0
  property var dockCache: ({ sig: "__init__", entries: [] })
  readonly property var dockEntries: dockCache.entries
  property var dragOrder: null
  property var dragOriginal: null
  property string dragId: ""
  property int dragTarget: -1
  property int dragCurrent: -1
  property int dragGap: -1
  property real dragOriginX: 0
  property real dragOriginY: 0
  readonly property real dragDeadzone: 10
  property var lastToggleByAddress: ({})
  property var lastWorkspaceByAddress: ({})
  property bool refreshPending: false
  property bool migratedLegacy: false
  property bool persistReady: false
  property string pinReadKind: ""
  property string pendingPinWrite: ""
  property bool upgradingPins: false
  // Prototype: per-PID process facts for exact identity (GIO file, exe,
  // terminal -e arg, children, --app= URL). Filled by procInfoScan.
  property var procInfoByPid: ({})
  property var launchHistory: []
  property bool procInfoPending: false

  function identityCtx() {
    return {
      desktop: DesktopEntries,
      entryIndex: root.entryIndex,
      snapshotByAddress: root.snapshotByAddress,
      identityCache: root.identityCache,
      identityGeneration: root.identityGeneration,
      proc: Proc,
      procInfoByPid: root.procInfoByPid,
      launchHistory: root.launchHistory
    }
  }

  function recordLaunch(entryId) {
    var id = String(entryId || "").trim()
    if (!id) return
    var next = root.launchHistory.slice()
    next.push({ id: id, ts: Date.now() })
    while (next.length > 20) next.shift()
    root.launchHistory = next
  }

  function pruneLaunchHistory() {
    var now = Date.now()
    var next = []
    for (var i = 0; i < root.launchHistory.length; i++) {
      if (now - Number(root.launchHistory[i].ts || 0) <= 30000) next.push(root.launchHistory[i])
    }
    if (next.length !== root.launchHistory.length) root.launchHistory = next
  }

  function isMinimized(toplevel) {
    return Windows.isMinimized(toplevel, root.shelfWorkspace)
  }

  function isRelevantWindow(toplevel) {
    return Windows.isRelevantWindow(root.snapshotByAddress, root.shelfWorkspace, toplevel)
  }

  function isElsewhere(toplevel) {
    return Windows.isElsewhere(toplevel, root.shelfWorkspace, Hyprland.focusedWorkspace)
  }

  function isActiveToplevel(toplevel) {
    return Windows.isActiveToplevel(toplevel, root.activeWindow)
  }

  function normalizedAddress(toplevel) {
    return Windows.normalizedAddress(toplevel)
  }

  function windowTitle(toplevel, maxTitleLength) {
    return Windows.windowTitle(toplevel, maxTitleLength)
  }

  function verticalLabel(toplevel, maxTitleLength) {
    return Windows.verticalLabel(toplevel, maxTitleLength)
  }

  function desktopEntry(toplevel) {
    return Identity.desktopEntry(root.identityCtx(), toplevel)
  }

  function windowPinId(toplevel) {
    return Identity.windowPinId(root.identityCtx(), toplevel)
  }

  function entryForId(pinId) {
    return Identity.entryForId(root.identityCtx(), pinId)
  }

  function pinMatchesWindow(pinId, toplevel) {
    return Identity.pinMatchesWindow(root.identityCtx(), root.isRelevantWindow, pinId, toplevel)
  }

  // --- Tray bridge (prototype): read-only. Tray icons stay in omarchy.tray;
  // the dock only borrows the *menu* for matching desktop-id chips. Chip
  // icons always stay full-color desktop icons, never tray icons.
  readonly property var systemTrayItems: SystemTray.items.values

  function trayNorm(value) {
    return String(value || "").toLowerCase().trim()
  }

  function trayScoreFor(item, desktopId, desktopName) {
    var id = root.trayNorm(desktopId)
    var name = root.trayNorm(desktopName)
    var iid = root.trayNorm(item.id)
    var title = root.trayNorm(item.title)
    var tip = root.trayNorm(item.tooltipTitle)
    if (!id && !name) return 0
    if (id && (iid === id || title === id || tip === id)) return 3
    if (name && (iid === name || title === name || tip === name)) return 2
    if (id && id.length >= 3 && (iid.indexOf(id) !== -1 || title.indexOf(id) !== -1)) return 1
    if (name && name.length >= 4 && (iid.indexOf(name) !== -1 || title.indexOf(name) !== -1)) return 1
    return 0
  }

  function trayItemForDesktopId(desktopId, desktopName) {
    if (!desktopId && !desktopName) return null
    var items = root.systemTrayItems || []
    var best = null
    var bestScore = 0
    for (var i = 0; i < items.length; i++) {
      var s = root.trayScoreFor(items[i], desktopId, desktopName)
      if (s > bestScore) {
        bestScore = s
        best = items[i]
      }
    }
    return bestScore > 0 ? best : null
  }

  function trayItemForToplevel(toplevel) {
    var e = root.desktopEntry(toplevel)
    if (!e) {
      var pinId = root.windowPinId(toplevel)
      if (pinId) return root.trayItemForDesktopId(pinId, "")
      return null
    }
    return root.trayItemForDesktopId(e.id, e.name)
  }

  function trayItemForEntryObj(entryObj) {
    if (!entryObj) return null
    if (entryObj.toplevel) return root.trayItemForToplevel(entryObj.toplevel)
    var id = entryObj.entryId || entryObj.pinId || entryObj.appKey || ""
    var entry = entryObj.entry || (id ? root.entryForId(id) : null)
    return root.trayItemForDesktopId(entry ? entry.id : id, entry ? entry.name : "")
  }

  // Pinned chip shows minimized-style indicator when its app is alive in
  // the tray even with no Hyprland window (nordvpn/steam-background/...).
  function trayActiveFor(pinId) {
    if (!pinId) return false
    var entry = root.entryForId(pinId)
    var item = root.trayItemForDesktopId(entry ? entry.id : pinId, entry ? entry.name : "")
    return !!item
  }

  function prettyPinName(pinId) {
    var meta = root.pinMeta[pinId]
    if (meta && meta.label) return meta.label
    return Identity.prettyPinName(root.identityCtx(), pinId)
  }

  function iconFromEntry(entry) {
    var icon = String(entry && entry.icon ? entry.icon : "")
    var lib = root.shell && root.shell.appLibrary
    if (lib && typeof lib.iconSource === "function") return lib.iconSource(icon)
    if (icon.indexOf("file://") === 0 || icon.indexOf("image://") === 0) return icon
    if (icon.charAt(0) === "/") return Util.fileUrl(icon)
    return Quickshell.iconPath(icon || "application-x-executable", true)
  }

  function iconFromId(pinId, entry) {
    var steamMatch = String(pinId || "").match(/^steam-app-(\d+)$/)
    if (steamMatch) return Quickshell.iconPath("steam_icon_" + steamMatch[1], true)
    if (entry) {
      var found = iconFromEntry(entry)
      if (found) return found
    }
    var cleaned = String(pinId || "").replace(/[^A-Za-z0-9]/g, "").toLowerCase()
    if (cleaned.length >= 3) return Quickshell.iconPath(cleaned, true)
    return ""
  }

  function windowIcon(toplevel) {
    var entry = root.desktopEntry(toplevel)
    if (!entry) return ""
    return root.iconFromEntry(entry)
  }

  function previewCardTitle(entry) {
    return Dock.previewCardTitle(entry, root.prettyPinName(entry && entry.appKey ? entry.appKey : ""))
  }

  function dispatch(expr) {
    if (!expr) return
    Util.execDetached("hyprctl dispatch " + Util.shellQuote(expr))
  }

  function dispatchSteps(exprs) {
    var steps = []
    for (var i = 0; i < exprs.length; i++) {
      if (exprs[i]) steps.push("hyprctl dispatch " + Util.shellQuote(exprs[i]))
    }
    if (steps.length === 0) return
    if (steps.length === 1) {
      Util.execDetached(steps[0])
      return
    }
    Util.execDetached("(" + steps.join(" ; ") + ")")
  }

  function fallbackWorkspace() {
    var workspace = Hyprland.focusedWorkspace
    if (workspace && String(workspace.name).indexOf("special:") !== 0)
      return workspace.name
    var values = Hyprland.workspaces.values
    for (var i = 0; i < values.length; i++) {
      var n = String(values[i].name || "")
      if (n && n.indexOf("special:") !== 0) return n
    }
    return "1"
  }

  function focusWindow(toplevel) {
    root.dispatch(Compositor.windowFocusRequest(toplevel))
  }

  function closeWindow(toplevel) {
    root.dispatch(Compositor.windowCloseRequest(toplevel))
  }

  function restoreTiled(toplevel, destination) {
    var moveExpr = Compositor.moveRequest(toplevel, destination, false)
    if (!moveExpr) return
    var steps = [moveExpr, Compositor.windowFocusRequest(toplevel)]
    var floatOff = Compositor.windowFloatRequest(toplevel, "off")
    if (floatOff) steps.push(floatOff)
    var ipc = toplevel.lastIpcObject || null
    if (ipc && Number(ipc.fullscreen) === 1) {
      var unmax = Compositor.windowFullscreenRequest(toplevel, 1)
      if (unmax) steps.push(unmax)
    }
    root.dispatchSteps(steps)
  }

  function restore(toplevel) {
    var addr = root.normalizedAddress(toplevel)
    var ws = addr && root.lastWorkspaceByAddress[addr]
    root.restoreTiled(toplevel, ws || root.fallbackWorkspace())
  }

  function minimize(toplevel) {
    var addr = root.normalizedAddress(toplevel)
    var workspace = toplevel.workspace
    if (addr && workspace && workspace.name) {
      root.lastWorkspaceByAddress[addr] = workspace.name
    }
    root.dispatch(Compositor.moveRequest(toplevel, root.shelfWorkspace, false))
  }

  function maximizeWindow(toplevel) {
    var fsExpr = Compositor.windowFullscreenRequest(toplevel, 1)
    if (!fsExpr) return
    var steps = []
    if (root.isMinimized(toplevel)) {
      var moveExpr = Compositor.moveRequest(toplevel, root.fallbackWorkspace(), false)
      if (moveExpr) steps.push(moveExpr)
    }
    steps.push(Compositor.windowFocusRequest(toplevel))
    steps.push(fsExpr)
    root.dispatchSteps(steps)
  }

  function toggleWindow(toplevel) {
    var addr = root.normalizedAddress(toplevel)
    var now = Date.now()
    var since = root.lastToggleByAddress[addr]
    var recent = since && (now - since.ts) < root.toggleGraceMs
    if (recent && since.action === "minimize") {
      root.lastToggleByAddress[addr] = { action: "restore", ts: now }
      root.restore(toplevel)
      return
    }
    if (recent && since.action === "restore") {
      root.lastToggleByAddress[addr] = { action: "minimize", ts: now }
      root.minimize(toplevel)
      return
    }
    if (root.isMinimized(toplevel)) {
      root.lastToggleByAddress[addr] = { action: "restore", ts: now }
      root.restore(toplevel)
    } else if (root.isElsewhere(toplevel)) {
      root.lastToggleByAddress[addr] = { action: "focus", ts: now }
      root.focusWindow(toplevel)
    } else {
      root.lastToggleByAddress[addr] = { action: "minimize", ts: now }
      root.minimize(toplevel)
    }
  }

  function activateTile(toplevel) {
    if (!toplevel) return
    if (root.isMinimized(toplevel)) root.restore(toplevel)
    else root.focusWindow(toplevel)
  }

  function launchDesktop(entryId, name) {
    if (!entryId) return
    root.recordLaunch(entryId)
    var lib = root.shell && root.shell.appLibrary
    if (lib && typeof lib.launch === "function") {
      lib.launch(entryId, name)
      return
    }
    Util.execDetached("uwsm-app -- gtk-launch " + Util.shellQuote(entryId + ".desktop"))
  }

  function launchNewInstance(entry) {
    if (!entry) return
    // gtk-launch / AppLibrary.launch activate an existing D-Bus instance
    // (Nautilus just raises the current window). Run the stripped Exec=
    // line so this menu item actually starts another process.
    var exec = Compositor.launchExecCmd(entry.execString)
    if (exec) {
      Util.execArgv(["uwsm-app", "--", "sh", "-c", exec])
      return
    }
    root.launchDesktop(entry.id, entry.name)
  }

  function launchPinned(entryId) {
    if (!entryId) return
    root.recordLaunch(entryId)
    var steamArgv = Compositor.steamLaunchArgv(entryId)
    if (steamArgv) {
      Util.execArgv(steamArgv)
      return
    }
    var entry = root.entryForId(entryId)
    root.launchDesktop(entry ? entry.id : entryId, entry ? entry.name : "")
  }

  function isPinned(entryId) {
    return !!entryId && root.pinnedIds.indexOf(entryId) !== -1
  }

  function pinfileHelper() {
    var s = String(Qt.resolvedUrl("pinfile.py") || "")
    if (s.indexOf("file://") === 0)
      s = decodeURIComponent(s.substring(7))
    return s
  }

  function persistPins() {
    if (!root.persistReady) return
    var text = Persistence.serializePinned(root.pinnedIds, root.pinMeta)
    if (pinWriteProc.running) {
      root.pendingPinWrite = text
      return
    }
    root.pendingPinWrite = ""
    pinWriteProc.command = [
      "/usr/bin/timeout", "3", "/usr/bin/python3", root.pinfileHelper(),
      "write", root.pinnedFilePath, String(root.pinFileMaxBytes), text
    ]
    pinWriteProc.running = true
  }

  function startPinRead(path, kind) {
    if (!path || pinReadProc.running) return
    root.pinReadKind = kind
    pinReadProc.command = [
      "/usr/bin/timeout", "3", "/usr/bin/python3", root.pinfileHelper(),
      "read", path, String(root.pinFileMaxBytes)
    ]
    pinReadProc.running = true
  }

  function finishPinReadFailed() {
    if (root.pinReadKind === "xdg" && !root.migratedLegacy) {
      root.migratedLegacy = true
      Qt.callLater(function() { root.startPinRead(root.legacyPinnedPath, "legacy") })
      return
    }
    root.persistReady = true
    root.pinnedIds = []
    root.pinMeta = ({})
  }

  function applyParsedPins(parsed) {
    root.pinnedIds = parsed.ids
    root.pinMeta = parsed.meta
    root.refreshDock()
  }

  function writePinned(list) {
    var next = []
    for (var i = 0; i < (list ? list.length : 0) && next.length < 128; i++) {
      if (Persistence.acceptablePinId(list[i])) next.push(list[i])
    }
    root.pinnedIds = next
    root.persistPins()
    root.refreshDock()
  }

  function togglePin(entryId) {
    if (!entryId) return
    var next = root.isPinned(entryId)
      ? root.pinnedIds.filter(function(p) { return p !== entryId })
      : root.pinnedIds.concat([entryId])
    if (!root.isPinned(entryId) && !root.pinMeta[entryId]) {
      var meta = {}
      for (var k in root.pinMeta) meta[k] = root.pinMeta[k]
      meta[entryId] = { kind: Persistence.pinKindOf(entryId), label: root.prettyPinName(entryId) }
      root.pinMeta = meta
    }
    root.writePinned(next)
  }

  function commitDrag(targetIndex) {
    var source = root.dragOrder !== null ? root.dragOrder : root.pinnedIds
    var baseline = root.dragOriginal !== null ? root.dragOriginal : root.pinnedIds
    if (targetIndex === source.indexOf(root.dragId)) {
      root.resetDrag()
      return
    }
    var next = Dock.movePin(source, root.dragId, targetIndex)
    if (next.join(",") !== baseline.join(",")) root.writePinned(next)
    root.resetDrag()
  }

  function stepPin(entryId, delta) {
    var from = root.pinnedIds.indexOf(entryId)
    if (from === -1) return
    var to = from + delta
    if (to < 0 || to >= root.pinnedIds.length) return
    root.writePinned(Dock.movePin(root.pinnedIds, entryId, to))
  }

  function resetDrag() {
    root.dragOrder = null
    root.dragOriginal = null
    root.dragId = ""
    root.dragTarget = -1
    root.dragCurrent = -1
    root.dragGap = -1
    root.dragOriginX = 0
    root.dragOriginY = 0
    root.refreshDock()
  }

  function beginDrag(pinHost, originX, originY) {
    if (root.dragOrder !== null || !pinHost) return
    root.dragOrder = root.pinnedIds.slice()
    root.dragOriginal = root.pinnedIds.slice()
    root.dragId = pinHost
    var pinIndex = root.pinnedIds.indexOf(pinHost)
    root.dragTarget = pinIndex
    root.dragCurrent = pinIndex
    root.dragGap = -1
    root.dragOriginX = originX
    root.dragOriginY = originY
    root.refreshDock()
  }

  function updateDrag(target) {
    root.dragTarget = target
    root.dragGap = Dock.dropGapIndex(target, root.dragCurrent, root.pinnedIds.length)
  }

  function pinIndexAt(inX, inY, barSize, spacing, vertical) {
    return Dock.pinIndexAt(inX, inY, barSize, spacing, root.dockEntries.length, root.pinnedIds.length, vertical)
  }

  function dropOffset(gap, barSize, spacing, barPad) {
    return Dock.dropOffset(gap, barSize, spacing, barPad)
  }

  function moveMenuItems(entryId) {
    var idx = root.pinnedIds.indexOf(entryId)
    if (idx === -1) return []
    var items = []
    if (idx > 0)
      items.push({ label: "Move left", action: function() { root.stepPin(entryId, -1) } })
    if (idx < root.pinnedIds.length - 1)
      items.push({ label: "Move right", action: function() { root.stepPin(entryId, 1) } })
    return items
  }

  function menuItemsFor(entryObj) {
    if (!entryObj) return []
    if (entryObj.kind === "pinned") {
      var items = []
      items.push({ label: "Open", action: function(e) { root.launchPinned(e.entryId) } })
      items = items.concat(root.moveMenuItems(entryObj.entryId))
      items.push({ label: "Unpin from dock", action: function(e) { root.togglePin(e.entryId) } })
      return items
    }
    var toplevel = entryObj.toplevel
    var pinId = root.windowPinId(toplevel)
    var launchId = (function(t) {
      var e = root.desktopEntry(t)
      return e ? e.id : ""
    })(toplevel)
    var wins = (entryObj.windows && entryObj.windows.length > 1) ? entryObj.windows : null
    var items = []
    if (launchId)
      items.push({ label: "Open new instance", action: function(e) { root.launchNewInstance(e.toplevel ? root.desktopEntry(e.toplevel) : null) } })
    if (wins) {
      for (var wi = 0; wi < wins.length; wi++) {
        items.push({
          label: "Focus/Restore — " + root.windowTitle(wins[wi], 18),
          action: (function(w) { return function() { root.activateTile(w) } })(wins[wi])
        })
        items.push({
          label: "Close — " + root.windowTitle(wins[wi], 18), destructive: true,
          action: (function(w) { return function() { root.closeWindow(w) } })(wins[wi])
        })
      }
    }
    items = items.concat(root.moveMenuItems(entryObj.pinId || ""))
    if (wins) {
      items.push({
        label: root.isPinned(entryObj.appKey) ? "Unpin from dock" : "Pin to dock",
        action: function(e) { root.togglePin(e.appKey) }
      })
      items.push({
        label: "Close all instances", destructive: true,
        action: function(e) { for (var ci = 0; ci < e.windows.length; ci++) root.closeWindow(e.windows[ci]) }
      })
      return items
    }
    items.push(
      { label: "Maximize", action: function(e) { root.maximizeWindow(e.toplevel) } },
      { label: root.isMinimized(toplevel) ? "Restore" : "Minimize",
        action: function(e) { root.toggleWindow(e.toplevel) } }
    )
    if (pinId) {
      items.push({
        label: root.isPinned(pinId) ? "Unpin from dock" : "Pin to dock",
        action: function(e) { root.togglePin(pinId) }
      })
    }
    items.push({ label: "Close", destructive: true, action: function(e) { root.closeWindow(e.toplevel) } })
    return items
  }

  function rebuildEntryIndex() {
    root.entryIndex = Identity.rebuildEntryIndex(DesktopEntries)
    root.identityGeneration += 1
    root.identityCache = ({})
    root.appVersion += 1
    root.refreshDock()
  }

  function applyClients(clients) {
    root.snapshotByAddress = Windows.applySnapshot(clients)
    root.rebuildLiveWindows()
    root.scheduleProcInfo()
  }

  // --- procInfo scanner: one bash pass over live window PIDs. Cheap
  // (<20 pids, debounced) and race-safe: vanished PIDs just yield blanks.
  function procInfoScanArgv() {
    var pids = []
    var seen = {}
    for (var addr in root.snapshotByAddress) {
      var pid = Number(root.snapshotByAddress[addr].pid || 0)
      if (pid > 0 && pid === Math.floor(pid) && !seen[pid]) {
        seen[pid] = true
        pids.push(String(pid))
        if (pids.length >= root.procInfoMaxPids) break
      }
    }
    if (pids.length === 0) return null
    return [
      "/usr/bin/timeout", "3", "/usr/bin/bash", "--noprofile", "--norc", "-c",
      root.procInfoScript, "proc-info"
    ].concat(pids)
  }

  function scheduleProcInfo() {
    root.pruneLaunchHistory()
    procInfoDebounce.restart()
  }

  function runProcInfo() {
    if (procInfoScan.running) {
      root.procInfoPending = true
      return
    }
    var argv = root.procInfoScanArgv()
    if (!argv) return
    root.procInfoPending = false
    procInfoScan.command = argv
    procInfoScan.running = true
  }

  function applyProcInfoLine(line) {
    var info = Proc.parseProcLine(line)
    if (!info || !info.pid) return
    var next = {}
    for (var k in root.procInfoByPid) next[k] = root.procInfoByPid[k]
    next[info.pid] = info
    root.procInfoByPid = next
  }

  function rebuildLiveWindows() {
    var result = Windows.rebuildLiveWindows(
      root.snapshotByAddress, root.taskbarWindows, root.liveWindows, root.pseudoByAddress)
    if (!result.changed) {
      root.refreshDock()
      return
    }
    root.liveWindows = result.list
    Windows.pruneWindowMaps([
      root.pseudoByAddress,
      root.lastToggleByAddress,
      root.lastWorkspaceByAddress,
      root.identityCache
    ], root.liveWindows)
    root.appVersion += 1
    root.refreshDock()
  }

  function upgradeMatchedPins(entries) {
    var next = root.pinnedIds.slice()
    var meta = {}
    for (var k in root.pinMeta) meta[k] = root.pinMeta[k]
    var changed = false
    for (var i = 0; i < entries.length; i++) {
      var e = entries[i]
      if (e.kind !== "window" || !e.pinId || !e.toplevel) continue
      var resolved = root.windowPinId(e.toplevel)
      if (!Persistence.shouldUpgradePin(e.pinId, resolved)) continue
      var idx = next.indexOf(e.pinId)
      if (idx === -1) continue
      if (next.indexOf(resolved) !== -1) continue
      next[idx] = resolved
      meta[resolved] = {
        kind: Persistence.pinKindOf(resolved),
        label: meta[e.pinId] && meta[e.pinId].label ? meta[e.pinId].label : root.prettyPinName(e.pinId)
      }
      changed = true
    }
    if (!changed) return
    root.pinMeta = meta
    root.pinnedIds = next
    root.persistPins()
    if (!root.upgradingPins) {
      root.upgradingPins = true
      root.refreshDock()
      root.upgradingPins = false
    }
  }

  function refreshDock() {
    var next = Dock.buildEntries(root.liveWindows, root.pinnedIds, {
      dragOrder: root.dragOrder,
      isRelevantWindow: root.isRelevantWindow,
      pinMatchesWindow: root.pinMatchesWindow,
      desktopEntry: root.desktopEntry,
      entryForId: root.entryForId,
      windowPinId: root.windowPinId,
      normalizedAddress: root.normalizedAddress,
      trayActiveFor: root.trayActiveFor,
      trayItemForId: function(pinId) {
        var entry = pinId ? root.entryForId(pinId) : null
        return root.trayItemForDesktopId(entry ? entry.id : pinId, entry ? entry.name : "")
      },
      isPseudo: function(w) { return !!w && root.pseudoByAddress[root.normalizedAddress(w)] === w }
    })
    if (next.sig === root.dockCache.sig && root.dockCache.entries.length === next.entries.length)
      return
    root.dockCache = { sig: next.sig, entries: next.entries }
    if (root.persistReady && root.dragOrder === null && !root.upgradingPins)
      root.upgradeMatchedPins(next.entries)
  }

  // Window titles and classes are supplied by apps, so the cap goes on the
  // producer: StdioCollector has no limit and would buffer the whole response
  // first. pipefail turns a clipped response into a non-zero exit (hyprctl gets
  // SIGPIPE) so onExited drops it; the byte check there is a second line of
  // defence. The script body is a static literal; only the cap is
  // interpolated, from our own readonly property.
  function snapshotArgv() {
    var cap = Math.floor(root.snapshotMaxBytes) + 1
    if (!(cap > 0)) cap = 1
    return [
      "/usr/bin/timeout", "3", "/usr/bin/bash", "--noprofile", "--norc", "-c",
      "set -o pipefail; /usr/bin/hyprctl -j clients | /usr/bin/head -c " + cap,
      "hypr-snapshot"
    ]
  }

  function scheduleSnapshot() {
    snapshotDebounce.restart()
  }

  function runSnapshot() {
    if (snapshotProcess.running) {
      root.refreshPending = true
      return
    }
    root.refreshPending = false
    snapshotProcess.running = true
  }

  Connections {
    target: DesktopEntries.applications
    function onValuesChanged() { root.rebuildEntryIndex() }
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (!event || !event.name) return
      var name = String(event.name)
      if (name === "configreloaded" || name.indexOf("window") !== -1
          || name === "workspace" || name === "focusedmon" || name === "urgent"
          || name === "changefloatingmode" || name === "fullscreen") {
        root.scheduleSnapshot()
      }
    }
  }

  onTaskbarWindowsChanged: root.rebuildLiveWindows()

  Process {
    id: pinReadProc
    stdout: StdioCollector { id: pinReadOut; waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        root.finishPinReadFailed()
        return
      }
      var raw = String(pinReadOut.text || "")
      if (raw.length > root.pinFileMaxBytes)
        raw = raw.substring(0, root.pinFileMaxBytes)
      root.applyParsedPins(Persistence.parsePinned(raw))
      root.persistReady = true
      if (root.pinReadKind === "legacy") root.persistPins()
    }
  }

  Process {
    id: pinWriteProc
    onExited: {
      if (root.pendingPinWrite) {
        var text = root.pendingPinWrite
        root.pendingPinWrite = ""
        pinWriteProc.command = [
          "/usr/bin/timeout", "3", "/usr/bin/python3", root.pinfileHelper(),
          "write", root.pinnedFilePath, String(root.pinFileMaxBytes), text
        ]
        pinWriteProc.running = true
      }
    }
  }

  Process {
    id: snapshotProcess
    command: root.snapshotArgv()
    stdout: StdioCollector { id: snapshotOutput; waitForEnd: true }
    onRunningChanged: {
      if (running) {
        stallTimer.restart()
        return
      }
      stallTimer.stop()
      if (root.refreshPending) root.runSnapshot()
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) return
      var raw = String(snapshotOutput.text || "")
      if (raw.length > 0 && raw.length <= root.snapshotMaxBytes) {
        try {
          root.applyClients(JSON.parse(raw))
        } catch (err) {
        }
      }
    }
  }

  Timer {
    id: snapshotDebounce
    interval: 120
    onTriggered: root.runSnapshot()
  }

  Timer {
    id: stallTimer
    interval: 5000
    onTriggered: {
      snapshotProcess.running = false
      snapshotDebounce.restart()
    }
  }

  Timer {
    id: safetySnapshot
    interval: 20000
    repeat: true
    running: true
    onTriggered: root.scheduleSnapshot()
  }

  Process {
    id: procInfoScan
    stdout: SplitParser {
      id: procInfoOutput
      onRead: function(line) { root.applyProcInfoLine(line) }
    }
    onRunningChanged: {
      if (!running) {
        // Drop facts for vanished PIDs so stale GIO never wins.
        var alive = {}
        for (var addr in root.snapshotByAddress) {
          var pid = Number(root.snapshotByAddress[addr].pid || 0)
          if (pid > 0) alive[pid] = true
        }
        var next = {}
        var changed = false
        for (var k in root.procInfoByPid) {
          if (alive[k]) next[k] = root.procInfoByPid[k]
          else changed = true
        }
        if (changed) root.procInfoByPid = next
        root.identityGeneration += 1
        root.identityCache = ({})
        root.refreshDock()
        if (root.procInfoPending) root.runProcInfo()
      }
    }
  }

  Timer {
    id: procInfoDebounce
    interval: 800
    onTriggered: root.runProcInfo()
  }

  Connections {
    target: SystemTray.items
    function onValuesChanged() { root.refreshDock() }
  }

  Process {
    id: mkdirProc
    command: ["/usr/bin/mkdir", "-p", "-m", "700", root.stateDir]
    onExited: {
      root.startPinRead(root.pinnedFilePath, "xdg")
    }
  }

  Component.onCompleted: {
    mkdirProc.running = true
    root.rebuildEntryIndex()
    root.scheduleSnapshot()
  }
}
