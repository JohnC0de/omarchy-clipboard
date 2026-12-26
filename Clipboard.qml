import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ClipboardHistory.js" as ClipboardHistory

Item {
  id: root

  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property bool opened: false
  property string filterText: ""
  property string kindFilter: "all"
  property int selectedIndex: 0
  property bool cursorActive: false
  property bool clearConfirmOpen: false
  property var history: []
  property var historyKeys: new Set()
  property var searchCache: null
  property int savedLen: -1
  property int savedHash: 0
  property var activeEntry: null
  property int activeHistoryIndex: -1
  property double now: Date.now()

  // History indexes of every matching entry; displayModel holds the rows loaded so far.
  property var matches: []
  readonly property int pageSize: 80

  // Names of the pins show in the footer while Ctrl is down.
  property bool ctrlHeld: false
  readonly property var pins: root.opened ? ClipboardHistory.pinIndexes(root.history) : []

  // Pin being renamed, by dedup key. Typing replaces the name until editFresh clears.
  property string editKey: ""
  property int editHistoryIndex: -1
  property string editName: ""
  property bool editFresh: false

  // Marks picker-triggered copies so the watcher treats them as reuse, not new copies.
  property string reuseKey: ""
  property double reuseUntil: 0

  property var metaQueue: []
  property var metaTried: new Set()
  property string metaJobKey: ""

  property string home: Quickshell.env("HOME")
  property string historyPath: root.home + "/.local/state/omarchy/clipboard-history.json"
  property string imageDir: root.home + "/.local/state/omarchy/clipboard-images"
  property string cacheDir: (Quickshell.env("XDG_CACHE_HOME") || root.home + "/.cache") + "/omarchy-clipboard"
  property string metaBin: decodeURIComponent(String(Qt.resolvedUrl("clipboard-meta")).replace(/^file:\/\//, ""))
  property string captureScript: root.omarchyPath + "/shell/plugins/clipboard/capture.sh"
  // Reuses [menu] surface tokens so themes styling the menu also style clipboard.
  property color background: Commons.Color.menu.background
  property color foreground: Commons.Color.menu.text
  property color border: Commons.Color.menu.border
  property var borderSpec: Border.surfaceSpec("menu", "border", border, Math.max(1, Style.space(2)))
  property color scrim: Commons.Color.menu.scrim
  readonly property color selectedFill: root.mix(0.14)
  readonly property color line: root.mix(0.14)
  readonly property color soft: root.mix(0.76)
  readonly property color dim: root.mix(0.58)
  property color accent: Commons.Color.accent
  readonly property int cornerRadius: Style.cornerRadius
  property string fontFamily: Style.font.menuFamily
  readonly property int textSize: Style.font.subtitle
  readonly property int smallSize: Style.font.bodySmall
  readonly property int margin: Style.space(20)
  readonly property int gutter: Style.space(36)
  readonly property int cardWidth: Math.min(Style.space(1080), panel.width - Style.gapsOut * 2)
  readonly property int cardHeight: Math.min(Style.space(700), panel.height - Style.gapsOut * 2)
  property int historyLimit: 5000

  // Theme text over theme background, so every step stays legible in any theme.
  function mix(amount) {
    var a = root.background, b = root.foreground
    return Qt.rgba(a.r + (b.r - a.r) * amount, a.g + (b.g - a.g) * amount, a.b + (b.b - a.b) * amount, 1)
  }

  function open(payloadJson) {
    if (metaSaveTimer.running) {
      metaSaveTimer.stop()
      root.saveHistory()
    }
    root.opened = true
    root.filterText = ""
    root.kindFilter = "all"
    root.ctrlHeld = false
    root.editKey = ""
    root.showFromTop()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function close() {
    root.cancelClearHistory()
    root.searchCache = null
    root.editKey = ""
    root.opened = false
  }

  function toggle() {
    if (root.opened) root.close()
    else root.open("{}")
  }

  function normalizeEntry(value) {
    return ClipboardHistory.normalizeEntry(value)
  }

  function setHistory(next) {
    root.history = next
    root.searchCache = null
  }

  function textHash(text) {
    var h = 2166136261
    for (var i = 0; i < text.length; i++) {
      h ^= text.charCodeAt(i)
      h = Math.imul(h, 16777619)
    }
    return h | 0
  }

  function loadHistory(raw) {
    if (raw.length === root.savedLen && root.textHash(raw) === root.savedHash) return
    root.setHistory(ClipboardHistory.parseHistory(raw, root.historyLimit))
    root.historyKeys = ClipboardHistory.keySet(root.history)
    // Paste helpers index into the file directly; keep it synced with deduplicated history.
    var serialized = JSON.stringify(root.history) + "\n"
    if (serialized !== raw) root.writeHistory(serialized)
    if (root.opened) root.rebuildDisplay(root.activeHistoryIndex)
  }

  function writeHistory(text) {
    root.savedLen = text.length
    root.savedHash = root.textHash(text)
    historyFile.setText(text)
  }

  function saveHistory() {
    // A full save covers a pending metadata-only one.
    metaSaveTimer.stop()
    root.writeHistory(JSON.stringify(root.history) + "\n")
  }

  function deleteImages(entries) {
    var paths = ClipboardHistory.droppedImagePaths(entries, root.imageDir, root.cacheDir)
    if (paths.length > 0) Quickshell.execDetached(["rm", "-f", "--"].concat(paths))
  }

  function addClipboardEntry(entry) {
    var normalized = ClipboardHistory.normalizeEntry(entry)
    if (!normalized) return

    var key = ClipboardHistory.dedupKey(normalized)
    var reused = key === root.reuseKey && Date.now() < root.reuseUntil
    if (reused) root.reuseKey = ""
    normalized.copiedAt = Date.now()
    var toplevel = ToplevelManager.activeToplevel
    if (toplevel && toplevel.appId) normalized.app = String(toplevel.appId)

    var result = ClipboardHistory.addEntry(root.history, normalized, root.historyLimit, root.historyKeys, reused)
    root.setHistory(result.history)
    root.saveHistory()
    root.deleteImages(result.dropped)
    if (root.history.length > 0 && ClipboardHistory.dedupKey(root.history[0]) === key) {
      root.metaTried.delete(key)
      root.queueMeta(root.history[0], false)
    }
    if (root.opened) root.rebuildDisplay(root.activeHistoryIndex >= 0 ? root.activeHistoryIndex + 1 : -1)
  }

  function addClipboardJson(line) {
    root.addClipboardEntry(ClipboardHistory.parseEntryJson(line))
  }

  function queueMeta(entry, force) {
    if (!entry) return
    var key = ClipboardHistory.dedupKey(entry)
    if (!force && (entry.meta || root.metaTried.has(key))) return

    var kind = ClipboardHistory.entryKind(entry)
    var args
    if (kind === "image") {
      args = ["image", String(entry.path)]
    } else if (kind === "link") {
      var url = ClipboardHistory.linkUrl(entry)
      if (!force && !ClipboardHistory.autoFetchable(url)) return
      args = ["link", url, "--cache", root.cacheDir]
    } else {
      return
    }

    root.metaTried.add(key)
    var queue = root.metaQueue.filter(function(job) { return job.key !== key })
    if (force) queue.unshift({ key: key, args: args })
    else queue.push({ key: key, args: args })
    root.metaQueue = queue
    root.runNextMeta()
  }

  function runNextMeta() {
    if (metaProc.running || root.metaJobKey || root.metaQueue.length === 0) return
    var queue = root.metaQueue.slice()
    var job = queue.shift()
    root.metaQueue = queue
    root.metaJobKey = job.key
    metaProc.command = ["nice", "-n", "19", root.metaBin].concat(job.args)
    metaProc.running = true
  }

  function applyMeta(output) {
    var key = root.metaJobKey
    root.metaJobKey = ""
    var meta = null
    try { meta = JSON.parse(String(output || "").trim()) } catch (e) {}
    if (!meta || typeof meta !== "object") meta = { failed: true }
    meta.fetchedAt = Date.now()

    var index = ClipboardHistory.indexOfKey(root.history, key)
    if (index >= 0) {
      root.setHistory(ClipboardHistory.updateEntryAt(root.history, index, function(entry) {
        // Preserve existing good preview when a refresh fails.
        if (!(meta.failed && entry.meta && !entry.meta.failed)) entry.meta = ClipboardHistory.normalizeMeta(meta)
        return entry
      }))
      // Debounce metadata-only writes so a copy + preview doesn't rewrite the full history twice.
      metaSaveTimer.restart()
      if (root.opened) root.refreshRow(index)
    }
    Qt.callLater(root.runNextMeta)
  }

  function refreshActiveMeta() {
    if (!root.activeEntry) return
    root.metaTried.delete(ClipboardHistory.dedupKey(root.activeEntry))
    root.queueMeta(root.activeEntry, true)
  }

  function changeEntry(index, change) {
    root.setHistory(ClipboardHistory.updateEntryAt(root.history, index, function(entry) {
      change(entry)
      return ClipboardHistory.normalizeEntry(entry)
    }))
  }

  // Pinning moves to the Pinned tab and asks for a name; unpinning puts the entry back in time order.
  function togglePin() {
    var entry = root.activeEntry
    var index = root.activeHistoryIndex
    if (!entry) return
    if (entry.pinned) {
      root.changeEntry(index, function(copy) { delete copy.pinned; delete copy.pinName; delete copy.pinOrder })
      root.saveHistory()
      root.rebuildDisplay(-1)
      return
    }
    root.numberPins()
    var order = root.pins.length + 1
    root.changeEntry(index, function(copy) {
      copy.pinned = true
      copy.pinName = ClipboardHistory.defaultPinName(copy)
      copy.pinOrder = order
    })
    root.saveHistory()
    root.filterText = ""
    root.kindFilter = "pinned"
    root.rebuildDisplay(index)
    root.startRename()
  }

  function numberPins() {
    var order = root.pins
    for (var i = 0; i < order.length; i++) {
      if (root.history[order[i]].pinOrder === i + 1) continue
      root.changeEntry(order[i], function(copy) { copy.pinOrder = i + 1 })
    }
  }

  function movePin(delta) {
    var target = root.selectedIndex + delta
    if (root.kindFilter !== "pinned" || root.filterText || target < 0 || target >= root.matches.length) return
    var moved = root.activeHistoryIndex
    var other = root.matches[target]
    root.numberPins()
    var from = root.history[moved].pinOrder
    var to = root.history[other].pinOrder
    root.changeEntry(moved, function(copy) { copy.pinOrder = to })
    root.changeEntry(other, function(copy) { copy.pinOrder = from })
    root.saveHistory()
    root.rebuildDisplay(moved)
  }

  function startRename() {
    if (!root.activeEntry || !root.activeEntry.pinned) return
    root.editName = root.activeEntry.pinName || ClipboardHistory.defaultPinName(root.activeEntry)
    root.editFresh = true
    root.editHistoryIndex = root.activeHistoryIndex
    root.editKey = ClipboardHistory.dedupKey(root.activeEntry)
  }

  function handleRenameKey(event) {
    if (event.key === Qt.Key_Escape) {
      root.editKey = ""
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      var name = root.editName.trim()
      var index = root.editHistoryIndex
      root.editKey = ""
      if (!name || index < 0) return
      root.changeEntry(index, function(copy) { copy.pinName = name })
      root.saveHistory()
      root.refreshRow(index)
    } else if (Util.editsFilter(event, root.editName)) {
      root.editName = root.editFresh ? "" : Util.editedFilter(event, root.editName)
      root.editFresh = false
    } else if (event.text && event.text.length === 1 && event.text.charCodeAt(0) >= 32 && event.text.charCodeAt(0) !== 127) {
      root.editName = ((root.editFresh ? "" : root.editName) + event.text).slice(0, 60)
      root.editFresh = false
    }
  }

  function requestClearHistory() {
    if (root.history.length === 0) return
    clearConfirm.selectedIndex = 1
    root.clearConfirmOpen = true
  }

  function cancelClearHistory() {
    root.clearConfirmOpen = false
    root.disarmPointer()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function confirmClearHistory() {
    var kept = root.history.filter(function(entry) { return entry.pinned })
    root.deleteImages(root.history.filter(function(entry) { return !entry.pinned }))
    root.setHistory(kept.length > 0 ? kept : ClipboardHistory.clearHistory())
    root.historyKeys = ClipboardHistory.keySet(root.history)
    root.saveHistory()
    root.clearConfirmOpen = false
    root.showFromTop()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function removeSelected() {
    if (root.activeHistoryIndex < 0) return
    var result = ClipboardHistory.removeEntryAt(root.history, root.activeHistoryIndex, root.historyKeys)
    root.setHistory(result.history)
    root.saveHistory()
    root.deleteImages(result.dropped)
    root.disarmPointer()
    root.rebuildDisplay(-1)
  }

  function findMatches() {
    root.now = Date.now()
    if (!root.searchCache) root.searchCache = ClipboardHistory.searchIndex(root.history)
    root.matches = ClipboardHistory.matchIndexes(root.history, root.filterText, root.searchCache, root.kindFilter)
  }

  // Ctrl+V already pastes the newest copy, so the cursor starts on the one before it.
  function showFromTop() {
    root.findMatches()
    var newestFirst = root.kindFilter === "all" && !root.filterText && root.matches.length > 1 && root.matches[0] === 0
    root.cursorActive = true
    root.disarmPointer()
    root.selectedIndex = newestFirst ? 1 : 0
    root.reloadRows()
  }

  // keepHistoryIndex preserves cursor across pin/copy shifts.
  function rebuildDisplay(keepHistoryIndex) {
    root.findMatches()
    if (root.editKey) root.editHistoryIndex = ClipboardHistory.indexOfKey(root.history, root.editKey)
    var kept = keepHistoryIndex >= 0 ? root.matches.indexOf(keepHistoryIndex) : -1
    root.selectedIndex = Math.max(0, Math.min(kept >= 0 ? kept : root.selectedIndex, root.matches.length - 1))
    root.reloadRows()
  }

  function reloadRows() {
    displayModel.clear()
    root.updateActive()
    root.loadRows(root.pageSize)
    root.showSelected()
  }

  function rowAt(i) {
    if (!root.searchCache) root.searchCache = ClipboardHistory.searchIndex(root.history)
    var row = ClipboardHistory.rowFor(root.history, root.matches[i], i > 0 ? root.matches[i - 1] : -1, root.searchCache, root.filterText, root.kindFilter, root.now)
    row.image = row.image ? Util.fileUrl(row.image) : ""
    row.favicon = row.favicon ? Util.fileUrl(row.favicon) : ""
    return row
  }

  function loadRows(count) {
    var rows = []
    for (var i = displayModel.count; i < Math.min(count, root.matches.length); i++) rows.push(root.rowAt(i))
    if (rows.length > 0) displayModel.append(rows)
  }

  function refreshRow(historyIndex) {
    var i = root.matches.indexOf(historyIndex)
    if (i >= 0 && i < displayModel.count) displayModel.set(i, root.rowAt(i))
    root.updateActive()
  }

  function updateActive() {
    var valid = root.selectedIndex >= 0 && root.selectedIndex < root.matches.length
    root.activeHistoryIndex = valid ? root.matches[root.selectedIndex] : -1
    root.activeEntry = valid ? root.history[root.activeHistoryIndex] : null
    if (root.activeEntry && !root.activeEntry.meta) metaDelay.restart()
  }

  onSelectedIndexChanged: root.updateActive()

  function showSelected() {
    root.loadRows(root.selectedIndex + root.pageSize / 2)
    resultList.forceLayout()
    if (root.selectedIndex < 2) {
      resultList.positionViewAtBeginning()
      return
    }
    resultList.positionViewAtIndex(root.selectedIndex, ListView.Contain)
    // The day heading floats over the list; keep the row clear of it.
    var item = resultList.itemAtIndex(root.selectedIndex)
    if (item && item.y - resultList.headingHeight < resultList.contentY) resultList.contentY = Math.max(resultList.originY, item.y - resultList.headingHeight)
  }

  function select(delta) {
    root.selectAbsolute(root.cursorActive ? root.selectedIndex + delta : 0)
  }

  function selectAbsolute(index) {
    if (root.matches.length === 0) return
    root.disarmPointer()
    root.cursorActive = true
    root.selectedIndex = Math.max(0, Math.min(index, root.matches.length - 1))
    root.showSelected()
  }

  function jumpDay(delta) {
    function group(i) { return ClipboardHistory.groupOf(root.history[root.matches[i]], root.kindFilter, root.now) }
    var i = root.selectedIndex
    if (root.matches.length === 0) return
    if (delta > 0) {
      while (i < root.matches.length - 1 && group(i) === group(root.selectedIndex)) i++
    } else {
      if (i > 0) i--
      while (i > 0 && group(i - 1) === group(i)) i--
    }
    root.selectAbsolute(i)
    if (root.selectedIndex < 2) return
    resultList.positionViewAtIndex(root.selectedIndex, ListView.Beginning)
    var item = resultList.itemAtIndex(root.selectedIndex)
    if (item) resultList.contentY = Math.max(resultList.originY, item.y - resultList.headingHeight)
  }

  function setFilter(nextFilter) {
    root.filterText = nextFilter
    root.showFromTop()
  }

  function setKindFilter(kind) {
    root.kindFilter = kind
    root.editKey = ""
    root.showFromTop()
  }

  function cycleKindFilter(delta) {
    var kinds = ClipboardHistory.filterKinds
    var index = kinds.indexOf(root.kindFilter)
    root.setKindFilter(kinds[(index + delta + kinds.length) % kinds.length])
  }

  function disarmPointer() {
    pointerGate.reset()
  }

  function selectFromPointer(index, item, mouse) {
    if (!pointerGate.moved(item, mouse)) return
    root.cursorActive = true
    root.selectedIndex = index
  }

  function markReuse(entry) {
    root.reuseKey = ClipboardHistory.dedupKey(entry)
    root.reuseUntil = Date.now() + 3000
  }

  function paste(historyIndex, copyOnly) {
    var entry = root.history[historyIndex]
    if (!entry) return
    root.close()
    root.markReuse(entry)
    if (entry.type === "image")
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-file"].concat(copyOnly ? ["--copy-only"] : [], [entry.mime, entry.path]))
    else
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-text", copyOnly ? "--copy-only" : "--shift-insert", "--history-index", String(historyIndex)])
  }

  function openExternally(historyIndex) {
    if (historyIndex < 0) return
    root.close()
    Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-open", "--history-index", String(historyIndex)])
  }

  Component.onCompleted: initProc.running = true

  ListModel { id: displayModel }

  PointerMoveGate {
    id: pointerGate
    referenceItem: card
  }

  FileView {
    id: historyFile
    path: root.historyPath
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.loadHistory(text())
    onLoadFailed: root.loadHistory("[]")
    onFileChanged: reload()
  }

  // Lazy-fetch previews on cursor rest to avoid bulk-fetching 5000 entries.
  Timer {
    id: metaDelay
    interval: 300
    repeat: false
    onTriggered: root.queueMeta(root.activeEntry, false)
  }

  Timer {
    id: metaSaveTimer
    interval: 1000
    repeat: false
    onTriggered: root.saveHistory()
  }

  Process {
    id: metaProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyMeta(text)
    }
    onRunningChanged: if (!running) Qt.callLater(root.runNextMeta)
  }

  // Reap stale watchers; --pdeathsig TERM ensures kernel cleans up ours on shell exit.
  Process {
    id: initProc
    command: ["pkill", "-f", "wl-paste .*--watch .*/shell/plugins/clipboard/capture\\.sh"]
    onExited: {
      currentProc.running = true
      textWatchProc.running = true
      imageWatchProc.running = true
    }
  }

  Process {
    id: currentProc
    command: [root.captureScript]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.addClipboardJson(text)
    }
  }

  Process {
    id: textWatchProc
    command: ["setpriv", "--pdeathsig", "TERM", "wl-paste", "--type", "text", "--watch", root.captureScript, "text"]
    onExited: watchRestartTimer.restart()
    stdout: SplitParser {
      onRead: function(data) { root.addClipboardJson(data) }
    }
  }

  Process {
    id: imageWatchProc
    command: ["setpriv", "--pdeathsig", "TERM", "wl-paste", "--type", "image/png", "--watch", root.captureScript, "image/png"]
    onExited: watchRestartTimer.restart()
    stdout: SplitParser {
      onRead: function(data) { root.addClipboardJson(data) }
    }
  }

  // Auto-restart dead watchers so history capture never silently stops.
  Timer {
    id: watchRestartTimer
    interval: 1000
    repeat: false
    onTriggered: {
      if (!textWatchProc.running) textWatchProc.running = true
      if (!imageWatchProc.running) imageWatchProc.running = true
    }
  }

  OverlayWindow {
    id: panel
    shown: root.opened
    WlrLayershell.namespace: "omarchy-clipboard"

    Rectangle {
      anchors.fill: parent
      color: root.scrim
    }

    MouseArea {
      anchors.fill: parent
      onClicked: root.close()
    }

    BorderSurface {
      id: card
      width: root.cardWidth
      height: root.cardHeight
      radius: root.cornerRadius
      anchors.centerIn: parent
      color: root.background
      borderSpec: root.borderSpec

      MouseArea { anchors.fill: parent; onClicked: {} }

      Item {
        id: keyCatcher
        anchors.fill: parent
        z: root.clearConfirmOpen ? 20 : 0
        focus: true

        Keys.priority: Keys.BeforeItem
        Keys.onPressed: function(event) {
          if (root.clearConfirmOpen) {
            if (clearConfirm.handleKey(event)) event.accepted = true
            return
          }

          if (event.key === Qt.Key_Control) root.ctrlHeld = true
          if (root.editKey) {
            root.handleRenameKey(event)
            event.accepted = true
            return
          }

          var alt = event.modifiers & Qt.AltModifier
          var shift = event.modifiers & Qt.ShiftModifier
          var ctrl = (event.modifiers & Qt.ControlModifier) && !(event.modifiers & (Qt.AltModifier | Qt.MetaModifier))
          if (event.key === Qt.Key_Escape) {
            if (root.filterText) root.setFilter("")
            else if (root.kindFilter !== "all") root.setKindFilter("all")
            else root.close()
            event.accepted = true
          } else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Right) {
            root.cycleKindFilter(1)
            event.accepted = true
          } else if (event.key === Qt.Key_Backtab || event.key === Qt.Key_Left) {
            root.cycleKindFilter(-1)
            event.accepted = true
          } else if (ctrl && event.key === Qt.Key_P) {
            root.togglePin()
            event.accepted = true
          } else if (ctrl && event.key === Qt.Key_E) {
            root.startRename()
            event.accepted = true
          } else if (ctrl && event.key >= Qt.Key_1 && event.key <= Qt.Key_9) {
            var slot = event.key - Qt.Key_1
            if (slot < root.pins.length) root.paste(root.pins[slot], false)
            event.accepted = true
          } else if (ctrl && event.key === Qt.Key_R) {
            root.refreshActiveMeta()
            event.accepted = true
          } else if (Util.editsFilter(event, root.filterText)) {
            root.setFilter(Util.editedFilter(event, root.filterText))
            event.accepted = true
          } else if (event.key === Qt.Key_Delete) {
            if (event.modifiers & Qt.ShiftModifier) root.requestClearHistory()
            else root.removeSelected()
            event.accepted = true
          } else if (event.key === Qt.Key_Up) {
            if (alt) root.movePin(-1)
            else if (ctrl) root.jumpDay(-1)
            else if (shift) reader.scroll(-1)
            else root.select(-1)
            event.accepted = true
          } else if (event.key === Qt.Key_Down) {
            if (alt) root.movePin(1)
            else if (ctrl) root.jumpDay(1)
            else if (shift) reader.scroll(1)
            else root.select(1)
            event.accepted = true
          } else if (event.key === Qt.Key_PageUp) {
            root.select(-8)
            event.accepted = true
          } else if (event.key === Qt.Key_PageDown) {
            root.select(8)
            event.accepted = true
          } else if (event.key === Qt.Key_Home) {
            root.selectAbsolute(0)
            event.accepted = true
          } else if (event.key === Qt.Key_End) {
            root.selectAbsolute(root.matches.length - 1)
            event.accepted = true
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            if (alt) root.openExternally(root.activeHistoryIndex)
            else root.paste(root.activeHistoryIndex, !!shift)
            event.accepted = true
          } else if (event.text && event.text.length === 1 && event.text.charCodeAt(0) >= 32 && event.text.charCodeAt(0) !== 127) {
            root.setFilter(root.filterText + event.text)
            event.accepted = true
          }
        }

        Keys.onReleased: function(event) {
          if (event.key === Qt.Key_Control) root.ctrlHeld = false
        }

        ConfirmDialog {
          id: clearConfirm

          anchors.fill: parent
          opened: root.clearConfirmOpen
          z: 10
          message: "Delete clipboard history? Pinned entries stay."
          confirmText: "Delete"
          background: root.background
          foreground: root.foreground
          scrim: root.scrim
          selectedBackground: Commons.Color.menu.selectedBackground
          selectedText: Commons.Color.menu.selectedText
          fontFamily: root.fontFamily
          cornerRadius: root.cornerRadius
          onCanceled: root.cancelClearHistory()
          onConfirmed: root.confirmClearHistory()
        }
      }

      component Label: Text {
        textFormat: Text.PlainText
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: root.textSize
        elide: Text.ElideRight
      }

      component Caret: Rectangle {
        width: Style.space(2)
        height: Style.space(18)
        color: root.accent
      }

      Item {
        id: content
        anchors.fill: parent
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.bottomMargin: card.contentBottomInset
        anchors.leftMargin: card.contentLeftInset

        Item {
          id: searchLine
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: root.margin
          anchors.topMargin: Style.space(16)
          height: Style.space(26)

          Label {
            id: searchText
            anchors.verticalCenter: parent.verticalCenter
            width: Math.min(implicitWidth, parent.width - Style.space(4))
            text: root.filterText
            font.pixelSize: Style.font.heading
            elide: Text.ElideLeft
          }

          Caret {
            id: searchCaret
            anchors.left: searchText.right
            anchors.leftMargin: root.filterText ? Style.space(1) : 0
            anchors.verticalCenter: parent.verticalCenter
          }

          Label {
            anchors.left: searchCaret.right
            anchors.leftMargin: Style.space(8)
            anchors.verticalCenter: parent.verticalCenter
            visible: !root.filterText
            text: "Search clipboard"
            color: root.dim
            font.pixelSize: Style.font.heading
          }
        }

        Row {
          id: tabs
          anchors.left: parent.left
          anchors.leftMargin: root.margin
          anchors.top: searchLine.bottom
          anchors.topMargin: Style.space(6)
          height: Style.space(34)
          spacing: Style.space(22)

          Repeater {
            model: ClipboardHistory.filterKinds

            delegate: Item {
              id: tab
              required property string modelData
              readonly property bool current: root.kindFilter === modelData

              height: tabs.height
              width: tabLabel.implicitWidth

              Label {
                id: tabLabel
                anchors.verticalCenter: parent.verticalCenter
                text: ClipboardHistory.filterLabels[tab.modelData]
                color: tab.current ? root.foreground : tabMouse.containsMouse ? root.soft : root.dim
              }

              Rectangle {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                height: Style.space(2)
                visible: tab.current
                color: root.accent
              }

              MouseArea {
                id: tabMouse
                anchors.fill: parent
                anchors.leftMargin: -tabs.spacing / 2
                anchors.rightMargin: -tabs.spacing / 2
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.setKindFilter(tab.modelData)
              }
            }
          }
        }

        Rectangle {
          id: topLine
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: tabs.bottom
          height: 1
          color: root.line
        }

        ListView {
          id: resultList
          readonly property int headingHeight: root.kindFilter === "pinned" ? 0 : Style.space(32)

          anchors.left: parent.left
          anchors.top: topLine.bottom
          anchors.bottom: bottomLine.top
          width: Math.round(parent.width * 0.46)
          model: displayModel
          clip: true
          topMargin: root.kindFilter === "pinned" ? Style.space(8) : 0
          bottomMargin: Style.space(8)
          boundsBehavior: Flickable.StopAtBounds
          cacheBuffer: Math.max(0, height)
          onContentYChanged: if (contentY + height > originY + contentHeight - height) root.loadRows(displayModel.count + root.pageSize)

          section.property: "group"
          section.labelPositioning: ViewSection.InlineLabels | ViewSection.CurrentLabelAtStart
          section.delegate: Rectangle {
            required property string section
            z: 2
            width: ListView.view.width
            height: resultList.headingHeight
            visible: height > 0
            color: root.background

            Label {
              anchors.left: parent.left
              anchors.leftMargin: root.margin + root.gutter + Style.space(16)
              anchors.verticalCenter: parent.verticalCenter
              text: parent.section
              color: root.soft
              font.pixelSize: root.smallSize
            }
          }

          delegate: Rectangle {
            id: row
            required property int index
            required property string size
            required property string time
            required property string lead
            required property string title
            required property int hitAt
            required property string note
            required property string image
            required property real aspect
            required property string favicon
            required property string swatch
            required property bool pinned
            required property string pinName
            required property int historyIndex

            readonly property bool hasCursor: root.cursorActive && index === root.selectedIndex
            readonly property bool big: size === "big"
            readonly property bool slim: size === "slim"
            readonly property bool editing: root.editKey.length > 0 && historyIndex === root.editHistoryIndex
            readonly property int pad: big ? Style.space(11) : slim ? Style.space(5) : Style.space(8)
            readonly property bool hasVisual: !pinned && (image.length > 0 || swatch.length > 0 || favicon.length > 0)

            function escaped(text) {
              return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
            }

            function styledTitle() {
              if (hitAt >= 0) {
                var end = hitAt + root.filterText.trim().length
                return escaped(title.slice(0, hitAt)) + "<font color=\"" + root.accent + "\"><u>" + escaped(title.slice(hitAt, end)) + "</u></font>" + escaped(title.slice(end))
              }
              return lead ? "<font color=\"" + root.dim + "\">" + escaped(lead) + "</font>" + escaped(title) : escaped(title)
            }

            width: ListView.view.width
            height: Math.max(words.height, visual.height) + pad * 2
            color: hasCursor ? root.selectedFill : "transparent"

            Label {
              id: gutterLabel
              anchors.left: parent.left
              anchors.leftMargin: root.margin
              y: row.pad + (nameLine.visible ? nameLine.height : firstLine.height) / 2 - height / 2
              width: root.gutter
              horizontalAlignment: Text.AlignRight
              text: row.pinned ? String(root.pins.indexOf(row.historyIndex) + 1) : row.time
              color: row.pinned ? root.accent : root.dim
              font.pixelSize: row.pinned ? root.textSize : root.smallSize
            }

            FontMetrics {
              id: firstLine
              font: titleText.font
            }

            Column {
              id: words
              anchors.left: gutterLabel.right
              anchors.leftMargin: Style.space(16)
              anchors.right: visual.left
              anchors.rightMargin: row.hasVisual ? Style.space(16) : 0
              y: row.slim ? (row.height - height) / 2 : row.pad
              spacing: Style.space(2)

              Item {
                id: nameLine
                visible: row.pinned
                width: parent.width
                height: nameText.implicitHeight

                Rectangle {
                  anchors.fill: nameText
                  visible: row.editing && root.editFresh
                  color: root.accent
                }

                Label {
                  id: nameText
                  width: Math.min(implicitWidth, parent.width - Style.space(4))
                  text: row.editing ? root.editName : row.pinName
                  color: row.editing && root.editFresh ? root.background : root.foreground
                  font.pixelSize: Style.font.title
                  font.bold: true
                }

                Caret {
                  anchors.left: nameText.right
                  anchors.verticalCenter: parent.verticalCenter
                  visible: row.editing
                }
              }

              Label {
                id: titleText
                width: parent.width
                textFormat: Text.StyledText
                text: row.styledTitle()
                color: row.hasCursor || row.big ? root.foreground : root.soft
                wrapMode: row.slim ? Text.NoWrap : Text.WrapAtWordBoundaryOrAnywhere
                maximumLineCount: row.slim ? 1 : row.big ? 4 : 2
                lineHeight: row.slim ? 1 : 1.12
              }

              Label {
                width: parent.width
                visible: row.note.length > 0 && !row.slim && !row.pinned
                text: row.note
                color: root.dim
                font.pixelSize: root.smallSize
              }
            }

            Item {
              id: visual
              readonly property int boxWidth: row.big ? Style.space(176) : row.slim ? Style.space(32) : Style.space(72)
              readonly property int boxHeight: row.big ? Math.round(Math.max(Style.space(40), Math.min(Style.space(110), boxWidth / row.aspect))) : row.slim ? Style.space(20) : Style.space(40)

              anchors.right: parent.right
              anchors.rightMargin: Style.space(16)
              anchors.verticalCenter: row.slim ? parent.verticalCenter : undefined
              y: row.pad
              width: !row.hasVisual ? 0 : row.image ? boxWidth : row.favicon ? Style.space(18) : row.slim ? boxWidth : Style.space(40)
              height: !row.hasVisual ? 0 : row.image ? boxHeight : row.favicon ? Style.space(18) : row.slim ? boxHeight : Style.space(40)

              SizedImage {
                anchors.fill: parent
                visible: row.hasVisual && !row.swatch
                url: !row.hasVisual ? "" : row.image || row.favicon
                crop: row.image.length > 0
                horizontalAlignment: Image.AlignLeft
                verticalAlignment: Image.AlignTop
              }

              Rectangle {
                anchors.fill: parent
                visible: row.swatch.length > 0
                color: row.swatch || "transparent"
                border.width: 1
                border.color: Util.alpha(root.foreground, 0.2)
              }
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onPositionChanged: function(mouse) { if (!root.editKey) root.selectFromPointer(row.index, row, mouse) }
              onClicked: root.paste(row.historyIndex, false)
            }
          }
        }

        Rectangle {
          id: divider
          anchors.left: resultList.right
          anchors.top: topLine.bottom
          anchors.bottom: bottomLine.top
          width: 1
          color: root.line
        }

        Item {
          id: detail
          readonly property var entry: root.activeEntry
          readonly property var meta: entry && entry.meta ? entry.meta : ({})
          readonly property string kind: entry ? ClipboardHistory.entryKind(entry) : ""
          readonly property var paths: entry ? ClipboardHistory.filePaths(entry) : []
          readonly property string imagePath: !entry ? ""
            : kind === "image" ? String(entry.path || "")
            : kind === "link" ? String(meta.image || "")
            : paths.length === 1 && ClipboardHistory.isImagePath(paths[0]) ? paths[0]
            : ""
          readonly property bool waiting: kind === "link" && !entry.meta && root.metaQueue.length + (root.metaJobKey ? 1 : 0) > 0
          readonly property bool manualOnly: kind === "link" && !entry.meta && !ClipboardHistory.autoFetchable(ClipboardHistory.linkUrl(entry))
          readonly property int textLimit: 20000

          anchors.left: divider.right
          anchors.right: parent.right
          anchors.top: topLine.bottom
          anchors.bottom: bottomLine.top
          visible: entry !== null

          Flickable {
            id: reader
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: summaryLine.top
            anchors.leftMargin: Style.space(24)
            anchors.rightMargin: Style.space(24)
            contentHeight: readerColumn.height + Style.space(40)
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            function scroll(direction) {
              contentY = Math.max(0, Math.min(contentY + direction * Style.space(92), Math.max(0, contentHeight - height)))
            }

            Connections {
              target: root
              function onActiveHistoryIndexChanged() { reader.contentY = 0 }
            }

            Column {
              id: readerColumn
              y: Style.space(20)
              width: reader.width
              spacing: Style.space(14)

              Item {
                id: picture
                // Fit the whole image, unless that leaves it too narrow to read: then fill the width and scroll.
                readonly property bool measured: detail.kind === "image" && !!detail.meta.width && !!detail.meta.height
                readonly property real aspect: measured ? detail.meta.width / detail.meta.height : 16 / 9
                readonly property real room: reader.height - Style.space(40)
                readonly property real fullWidth: measured ? Math.min(reader.width, detail.meta.width) : reader.width
                readonly property bool tall: measured && room * aspect < fullWidth * 0.55

                width: parent.width
                height: detail.kind === "link" ? Math.min(room * 0.6, width / aspect)
                  : !measured ? room
                  : tall ? fullWidth / aspect
                  : Math.min(room, fullWidth / aspect)
                visible: detail.imagePath.length > 0

                SizedImage {
                  anchors.fill: parent
                  url: detail.imagePath ? Util.fileUrl(detail.imagePath) : ""
                  horizontalAlignment: Image.AlignLeft
                  verticalAlignment: Image.AlignTop
                }

                Rectangle {
                  visible: detail.meta.kind === "video"
                  anchors.centerIn: parent
                  width: Style.space(56)
                  height: width
                  radius: width / 2
                  color: Qt.rgba(0, 0, 0, 0.55)

                  Text {
                    anchors.centerIn: parent
                    anchors.horizontalCenterOffset: Style.space(2)
                    text: "\uf04b"
                    color: "#ffffff"
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.heading
                  }
                }
              }

              Rectangle {
                visible: detail.kind === "color"
                width: parent.width
                height: Style.space(200)
                color: visible ? ClipboardHistory.colorValue(detail.entry) : "transparent"
                border.width: 1
                border.color: Util.alpha(root.foreground, 0.2)
              }

              Label {
                width: parent.width
                visible: detail.kind === "link" && text.length > 0
                text: detail.meta.title || ""
                font.pixelSize: Style.font.heading
                font.bold: true
                wrapMode: Text.WrapAtWordBoundaryOrAnywhere
              }

              Label {
                width: parent.width
                visible: detail.kind === "link" && text.length > 0
                text: detail.meta.description || ""
                color: root.soft
                wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                lineHeight: 1.25
              }

              Label {
                width: parent.width
                visible: detail.kind !== "image" && !(detail.kind === "file" && picture.visible)
                text: detail.entry ? ClipboardHistory.fullText(detail.entry).slice(0, detail.textLimit) : ""
                color: detail.kind === "link" ? root.dim : root.foreground
                font.pixelSize: detail.kind === "link" ? root.textSize : Style.font.title
                wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                elide: Text.ElideNone
                lineHeight: 1.25
              }

              Label {
                width: parent.width
                visible: text.length > 0
                text: detail.meta.failed && detail.kind === "link" ? "No preview (Ctrl+R retries)"
                  : detail.waiting ? "Loading preview…"
                  : detail.manualOnly ? "One-time link: Ctrl+R loads its preview"
                  : detail.kind === "text" && detail.entry.text.length > detail.textLimit ? "Only the start is shown here. Pasting includes everything."
                  : ""
                color: root.dim
                font.pixelSize: root.smallSize
              }
            }
          }

          Label {
            id: summaryLine
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: Style.space(24)
            anchors.rightMargin: Style.space(24)
            height: Style.space(40)
            verticalAlignment: Text.AlignVCenter
            text: ClipboardHistory.summary(detail.entry, root.now)
            color: root.dim
            font.pixelSize: root.smallSize
          }
        }

        Label {
          anchors.centerIn: resultList
          width: resultList.width - root.margin * 2
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          visible: root.matches.length === 0
          text: root.filterText ? "No matches for “" + root.filterText + "”"
            : root.kindFilter === "pinned" ? "No pins yet. Press Ctrl+P on any entry."
            : root.history.length === 0 ? "Clipboard is empty"
            : "Nothing in " + ClipboardHistory.filterLabels[root.kindFilter]
          color: root.dim
        }

        Rectangle {
          id: bottomLine
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: footer.top
          height: 1
          color: root.line
        }

        Row {
          id: footer
          readonly property bool showPins: root.ctrlHeld && !root.editKey
          readonly property var hints: {
            if (root.editKey) return [["↵", "Save name"], ["Esc", "Cancel"]]
            if (root.kindFilter === "pinned") return [["↵", "Paste"], ["⇧↵", "Copy"], ["Ctrl+E", "Rename"], ["Alt+↑↓", "Reorder"], ["Ctrl+P", "Unpin"], ["→", "All"]]
            var list = [["↵", "Paste"], ["⇧↵", "Copy"], ["Hold Ctrl", "Pins"], ["Ctrl+↓", "Next day"], ["⇧↓", "Scroll preview"], ["Ctrl+P", root.activeEntry && root.activeEntry.pinned ? "Unpin" : "Pin"], ["Del", "Remove"]]
            if (detail.kind && detail.kind !== "text" && detail.kind !== "color") list.splice(2, 0, ["Alt+↵", "Open"])
            return list
          }

          anchors.left: parent.left
          anchors.leftMargin: root.margin
          anchors.right: parent.right
          anchors.rightMargin: root.margin
          anchors.bottom: parent.bottom
          height: Style.space(38)
          spacing: Style.space(20)
          clip: true

          Repeater {
            model: footer.showPins ? root.pins.slice(0, 9) : footer.hints

            delegate: Row {
              id: hint
              required property var modelData
              required property int index
              readonly property bool isPin: typeof modelData === "number"
              readonly property var pin: isPin ? root.history[modelData] : null

              height: footer.height
              spacing: Style.space(6)

              Label {
                anchors.verticalCenter: parent.verticalCenter
                text: hint.isPin ? String(hint.index + 1) : hint.modelData[0]
                color: hint.isPin ? root.accent : root.soft
                font.pixelSize: hint.isPin ? root.textSize : root.smallSize
              }

              Label {
                anchors.verticalCenter: parent.verticalCenter
                text: hint.isPin ? (hint.pin ? hint.pin.pinName || ClipboardHistory.defaultPinName(hint.pin) : "") : hint.modelData[1]
                color: hint.isPin ? root.foreground : root.dim
                font.pixelSize: hint.isPin ? root.textSize : root.smallSize

                MouseArea {
                  anchors.fill: parent
                  enabled: hint.isPin
                  cursorShape: hint.isPin ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: root.paste(hint.modelData, false)
                }
              }
            }
          }

          Label {
            anchors.verticalCenter: parent.verticalCenter
            visible: footer.showPins && root.pins.length === 0
            text: "No pins yet"
            color: root.dim
            font.pixelSize: root.smallSize
          }
        }
      }
    }
  }
}
