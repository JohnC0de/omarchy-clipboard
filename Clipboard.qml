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
  // dedupKey of every history entry, kept in sync with history.
  property var historyKeys: new Set()
  // searchIndex of history (search text and kind per entry); null until the
  // picker needs it after a change.
  property var searchCache: null
  // Last text this plugin wrote, so the watcher skips reparsing its own save.
  property var savedText: ""
  // The entry under the cursor and its history index, for the detail pane.
  property var activeEntry: null
  property int activeHistoryIndex: -1
  property double now: Date.now()

  // A paste from the picker copies through the clipboard too. The watcher
  // sees that copy; reuseKey marks it as a reuse, not a new copy.
  property string reuseKey: ""
  property double reuseUntil: 0

  // Preview metadata jobs (the bundled `clipboard-meta`), one at a time.
  property var metaQueue: []
  property var metaTried: new Set()
  property string metaJobKey: ""

  property string home: Quickshell.env("HOME")
  property string historyPath: root.home + "/.local/state/omarchy/clipboard-history.json"
  property string imageDir: root.home + "/.local/state/omarchy/clipboard-images"
  property string cacheDir: (Quickshell.env("XDG_CACHE_HOME") || root.home + "/.cache") + "/omarchy-clipboard"
  property string metaBin: decodeURIComponent(String(Qt.resolvedUrl("clipboard-meta")).replace(/^file:\/\//, ""))
  property string captureScript: root.omarchyPath + "/shell/plugins/clipboard/capture.sh"
  // Shares the [menu] surface tokens — themes that style the menu also
  // style the clipboard. Selected-row colors composed in the
  // singleton so consumers drop them straight into Rectangle bindings.
  property color background: Commons.Color.menu.background
  property color foreground: Commons.Color.menu.text
  property color border: Commons.Color.menu.border
  property var borderSpec: Border.surfaceSpec("menu", "border", border, Math.max(1, Style.space(2)))
  property color scrim: Commons.Color.menu.scrim
  property color selectedBackground: Commons.Color.menu.selectedBackground
  property color selectedText: Commons.Color.menu.selectedText
  property color accent: Commons.Color.accent
  readonly property int cornerRadius: Style.cornerRadius
  property string fontFamily: Style.font.menuFamily
  property int contentMargin: Style.spacing.panelPadding
  property int headerHeight: Math.max(Style.space(34), Style.font.title + Style.spacing.controlPaddingY * 2)
  property int tabHeight: Math.max(Style.space(26), Style.font.caption + Style.spacing.controlPaddingY * 2)
  property int footerHeight: Style.font.caption + Style.space(6)
  property int contentSpacing: Style.spacing.md
  property int cardWidth: Math.min(Style.space(1000), panel.width - Style.gapsOut * 2)
  property int cardHeight: Math.min(Style.space(640), panel.height - Style.gapsOut * 2)
  property int rowHeight: Math.max(Style.space(50), Style.font.body + Style.font.caption + Style.spacing.rowPaddingX * 2)
  property int historyLimit: 5000

  readonly property var kindIcons: ({ text: "", link: "", image: "", file: "", color: "" })

  function open(payloadJson) {
    root.opened = true
    root.now = Date.now()
    root.filterText = ""
    root.kindFilter = "all"
    root.selectedIndex = 0
    root.cursorActive = true
    root.disarmPointer()
    root.rebuildDisplay(-1)
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function close() {
    root.cancelClearHistory()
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

  function loadHistory(raw) {
    if (raw === root.savedText) return
    root.setHistory(ClipboardHistory.parseHistory(raw, root.historyLimit))
    root.historyKeys = ClipboardHistory.keySet(root.history)
    // The paste helpers read entries from the file by index, so the file must
    // hold exactly the deduplicated list that the picker shows.
    if (JSON.stringify(root.history) + "\n" !== raw) root.saveHistory()
    if (root.opened) root.rebuildDisplay(root.activeHistoryIndex)
  }

  function saveHistory() {
    root.savedText = JSON.stringify(root.history) + "\n"
    historyFile.setText(root.savedText)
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
    // A new copy of an entry without a preview tries again.
    if (root.history.length > 0 && ClipboardHistory.dedupKey(root.history[0]) === key) {
      root.metaTried.delete(key)
      root.queueMeta(root.history[0], false)
    }
    if (root.opened) root.rebuildDisplay(root.activeHistoryIndex >= 0 ? root.activeHistoryIndex + 1 : -1)
  }

  function addClipboardJson(line) {
    root.addClipboardEntry(ClipboardHistory.parseEntryJson(line))
  }

  // Images get size and OCR text; links get title, description, thumbnail and
  // favicon. Only one-time-looking links wait for an explicit Ctrl+R (force).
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
        // A failed refresh keeps the preview that was already there.
        if (!(meta.failed && entry.meta && !entry.meta.failed)) entry.meta = ClipboardHistory.normalizeMeta(meta)
        return entry
      }))
      root.saveHistory()
      if (root.opened) root.rebuildDisplay(root.activeHistoryIndex)
    }
    Qt.callLater(root.runNextMeta)
  }

  function refreshActiveMeta() {
    if (!root.activeEntry) return
    root.metaTried.delete(ClipboardHistory.dedupKey(root.activeEntry))
    root.queueMeta(root.activeEntry, true)
  }

  function togglePin(index) {
    if (index < 0 || index >= displayModel.count) return
    var historyIndex = displayModel.get(index).historyIndex
    root.setHistory(ClipboardHistory.updateEntryAt(root.history, historyIndex, function(entry) {
      if (entry.pinned) delete entry.pinned
      else entry.pinned = true
      return entry
    }))
    root.saveHistory()
    root.rebuildDisplay(historyIndex)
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

  // Clear keeps pinned entries, as Raycast does.
  function confirmClearHistory() {
    var kept = root.history.filter(function(entry) { return entry.pinned })
    root.deleteImages(root.history.filter(function(entry) { return !entry.pinned }))
    root.setHistory(kept.length > 0 ? kept : ClipboardHistory.clearHistory())
    root.historyKeys = ClipboardHistory.keySet(root.history)
    root.saveHistory()
    root.selectedIndex = 0
    root.cursorActive = false
    root.disarmPointer()
    root.clearConfirmOpen = false
    root.rebuildDisplay(-1)
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function removeDisplayIndex(index) {
    if (index < 0 || index >= displayModel.count) return

    var row = displayModel.get(index)
    var result = ClipboardHistory.removeEntryAt(root.history, row.historyIndex, root.historyKeys)
    root.setHistory(result.history)
    root.saveHistory()
    root.deleteImages(result.dropped)

    if (displayModel.count <= 1) {
      root.selectedIndex = 0
      root.cursorActive = false
    } else if (root.selectedIndex >= displayModel.count - 1) {
      root.selectedIndex = displayModel.count - 2
    }

    root.disarmPointer()
    root.rebuildDisplay(-1)
  }

  // keepHistoryIndex, when it is still listed, keeps the cursor on that entry
  // across a rebuild (a pin moves it, a new copy shifts every index by one).
  function rebuildDisplay(keepHistoryIndex) {
    if (!root.searchCache) root.searchCache = ClipboardHistory.searchIndex(root.history)
    var rows = ClipboardHistory.displayRows(root.history, root.filterText, 50, root.searchCache, root.kindFilter, root.now)

    displayModel.clear()
    for (var i = 0; i < rows.length; i++) {
      var row = rows[i]
      if (keepHistoryIndex >= 0 && row.index === keepHistoryIndex) root.selectedIndex = i
      displayModel.append({
        entryType: row.entryType,
        kind: row.kind,
        fullText: row.fullText,
        previewText: row.previewText,
        subtitle: row.subtitle,
        previewImage: row.previewImage ? Util.fileUrl(row.previewImage) : "",
        icon: row.icon ? Util.fileUrl(row.icon) : "",
        swatch: row.swatch,
        pinned: row.pinned,
        path: row.path,
        mime: row.mime,
        historyIndex: row.index
      })
    }

    if (displayModel.count === 0) selectedIndex = 0
    else if (selectedIndex >= displayModel.count) selectedIndex = displayModel.count - 1
    else if (selectedIndex < 0) selectedIndex = 0
    root.updateActive()

    Qt.callLater(function() {
      if (displayModel.count > 0) resultList.positionViewAtIndex(root.selectedIndex, ListView.Contain)
    })
  }

  function updateActive() {
    var valid = displayModel.count > 0 && root.selectedIndex >= 0 && root.selectedIndex < displayModel.count
    root.activeHistoryIndex = valid ? displayModel.get(root.selectedIndex).historyIndex : -1
    root.activeEntry = valid ? root.history[root.activeHistoryIndex] : null
    if (root.activeEntry && !root.activeEntry.meta) metaDelay.restart()
  }

  onSelectedIndexChanged: root.updateActive()

  function select(delta) {
    if (displayModel.count === 0) return
    root.disarmPointer()
    if (!cursorActive) {
      cursorActive = true
      selectedIndex = delta < 0 ? displayModel.count - 1 : 0
    } else {
      selectedIndex = (selectedIndex + delta + displayModel.count) % displayModel.count
    }
    resultList.positionViewAtIndex(selectedIndex, ListView.Contain)
  }

  function selectAbsolute(index) {
    if (displayModel.count === 0) return
    root.disarmPointer()
    root.cursorActive = true
    root.selectedIndex = Math.max(0, Math.min(index, displayModel.count - 1))
    resultList.positionViewAtIndex(root.selectedIndex, ListView.Contain)
  }

  function setFilter(nextFilter) {
    root.filterText = nextFilter
    root.selectedIndex = 0
    root.cursorActive = true
    root.disarmPointer()
    root.rebuildDisplay(-1)
  }

  function setKindFilter(kind) {
    root.kindFilter = kind
    root.selectedIndex = 0
    root.cursorActive = true
    root.disarmPointer()
    root.rebuildDisplay(-1)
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

  function activateIndex(index) {
    if (index < 0 || index >= displayModel.count) return
    var row = displayModel.get(index)
    root.applySelected(row)
  }

  function copyIndex(index) {
    if (index < 0 || index >= displayModel.count) return
    var row = displayModel.get(index)
    root.copySelected(row)
  }

  function openIndex(index) {
    if (index < 0 || index >= displayModel.count) return
    var row = displayModel.get(index)
    root.openSelected(row)
  }

  function markReuse(row) {
    var entry = root.history[row.historyIndex]
    root.reuseKey = entry ? ClipboardHistory.dedupKey(entry) : ""
    root.reuseUntil = Date.now() + 3000
  }

  function applySelected(row) {
    if (!row) return
    root.opened = false
    root.markReuse(row)
    if (row.entryType === "image") {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-file", row.mime, row.path])
    } else if (row.fullText) {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-text", "--shift-insert", "--history-index", String(row.historyIndex)])
    }
  }

  function copySelected(row) {
    if (!row) return
    root.opened = false
    root.markReuse(row)
    if (row.entryType === "image") {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-file", "--copy-only", row.mime, row.path])
    } else if (row.fullText) {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-text", "--copy-only", "--history-index", String(row.historyIndex)])
    }
  }

  function openSelected(row) {
    if (!row) return
    root.opened = false
    Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-open", "--history-index", String(row.historyIndex)])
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

  // Old entries get their preview when the cursor rests on them, not all at
  // once: a fresh history of 5000 entries would otherwise fetch for minutes.
  Timer {
    id: metaDelay
    interval: 300
    repeat: false
    onTriggered: root.queueMeta(root.activeEntry, false)
  }

  Process {
    id: metaProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyMeta(text)
    }
    onRunningChanged: if (!running) Qt.callLater(root.runNextMeta)
  }

  // Reap watchers left behind by a previous shell instance, then start our
  // own. The pdeathsig on the watchers makes the kernel kill them whenever
  // the shell exits, however it exits, so no further lifecycle management.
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

  // A watcher that dies takes clipboard history with it, silently: copying still
  // works, the picker still opens, and the old entries are all still there, so
  // nothing recorded until the next shell reload. Bring it back instead.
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
      padding: root.contentMargin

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

          var ctrl = (event.modifiers & Qt.ControlModifier) && !(event.modifiers & (Qt.AltModifier | Qt.MetaModifier))
          if (event.key === Qt.Key_Escape) {
            if (root.filterText) root.setFilter("")
            else if (root.kindFilter !== "all") root.setKindFilter("all")
            else root.close()
            event.accepted = true
          } else if (event.key === Qt.Key_Tab) {
            root.cycleKindFilter(1)
            event.accepted = true
          } else if (event.key === Qt.Key_Backtab) {
            root.cycleKindFilter(-1)
            event.accepted = true
          } else if (ctrl && event.key === Qt.Key_P) {
            root.togglePin(root.selectedIndex)
            event.accepted = true
          } else if (ctrl && event.key === Qt.Key_R) {
            root.refreshActiveMeta()
            event.accepted = true
          } else if (Util.editsFilter(event, root.filterText)) {
            root.setFilter(Util.editedFilter(event, root.filterText))
            event.accepted = true
          } else if (event.key === Qt.Key_Delete) {
            if (event.modifiers & Qt.ShiftModifier) root.requestClearHistory()
            else root.removeDisplayIndex(root.selectedIndex)
            event.accepted = true
          } else if (event.key === Qt.Key_Up) {
            root.select(-1)
            event.accepted = true
          } else if (event.key === Qt.Key_Down) {
            root.select(1)
            event.accepted = true
          } else if (event.key === Qt.Key_PageUp) {
            root.select(-6)
            event.accepted = true
          } else if (event.key === Qt.Key_PageDown) {
            root.select(6)
            event.accepted = true
          } else if (event.key === Qt.Key_Home) {
            root.selectAbsolute(0)
            event.accepted = true
          } else if (event.key === Qt.Key_End) {
            root.selectAbsolute(displayModel.count - 1)
            event.accepted = true
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            if (root.cursorActive && (event.modifiers & Qt.AltModifier)) root.openIndex(root.selectedIndex)
            else if (root.cursorActive && (event.modifiers & Qt.ShiftModifier)) root.copyIndex(root.selectedIndex)
            else if (root.cursorActive) root.activateIndex(root.selectedIndex)
            else if (displayModel.count > 0) root.cursorActive = true
            event.accepted = true
          } else if (event.text && event.text.length === 1 && event.text.charCodeAt(0) >= 32 && event.text.charCodeAt(0) !== 127) {
            root.setFilter(root.filterText + event.text)
            event.accepted = true
          }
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
          selectedBackground: root.selectedBackground
          selectedText: root.selectedText
          fontFamily: root.fontFamily
          cornerRadius: root.cornerRadius
          onCanceled: root.cancelClearHistory()
          onConfirmed: root.confirmClearHistory()
        }
      }

      Column {
        anchors.fill: parent
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.bottomMargin: card.contentBottomInset
        anchors.leftMargin: card.contentLeftInset
        spacing: root.contentSpacing

        Item {
          width: parent.width
          height: root.headerHeight

          Text {
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: root.filterText || "Search clipboard…"
            color: root.foreground
            opacity: root.filterText ? 1 : 0.58
            font.family: root.fontFamily
            font.pixelSize: Style.font.heading
            elide: Text.ElideRight
          }
        }

        Row {
          id: tabs
          width: parent.width
          height: root.tabHeight
          spacing: Style.space(6)

          Repeater {
            model: ClipboardHistory.filterKinds

            delegate: Rectangle {
              id: tab
              required property string modelData
              readonly property bool current: root.kindFilter === modelData

              height: tabs.height
              width: tabLabel.implicitWidth + Style.space(20)
              radius: height / 2
              color: current ? root.selectedBackground : Util.alpha(root.foreground, tabMouse.containsMouse ? 0.08 : 0.04)

              Text {
                id: tabLabel
                textFormat: Text.PlainText
                anchors.centerIn: parent
                text: ClipboardHistory.filterLabels[tab.modelData]
                color: tab.current ? root.selectedText : root.foreground
                opacity: tab.current ? 1 : 0.72
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              MouseArea {
                id: tabMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.setKindFilter(tab.modelData)
              }
            }
          }
        }

        Item {
          width: parent.width
          height: parent.height - root.headerHeight - root.tabHeight - root.footerHeight - root.contentSpacing * 3

          Row {
            anchors.fill: parent
            spacing: 0

            Item {
              width: Math.round(parent.width * 0.46)
              height: parent.height
              clip: true

              ListView {
                id: resultList
                anchors.fill: parent
                anchors.rightMargin: root.contentMargin
                model: displayModel
                clip: true
                spacing: Style.space(4)
                boundsBehavior: Flickable.StopAtBounds

                delegate: Rectangle {
                  id: row
                  required property int index
                  required property string entryType
                  required property string kind
                  required property string previewText
                  required property string subtitle
                  required property string previewImage
                  required property string icon
                  required property string swatch
                  required property bool pinned

                  readonly property bool hasCursor: root.cursorActive && index === root.selectedIndex
                  readonly property color textColor: hasCursor ? root.selectedText : root.foreground

                  width: ListView.view.width
                  height: root.rowHeight
                  radius: root.cornerRadius
                  color: hasCursor ? root.selectedBackground : "transparent"

                  Item {
                    id: leading
                    anchors.left: parent.left
                    anchors.leftMargin: Style.space(10)
                    anchors.verticalCenter: parent.verticalCenter
                    width: row.height - Style.space(16)
                    height: width

                    SizedImage {
                      anchors.fill: parent
                      visible: row.previewImage.length > 0
                      url: row.previewImage
                      crop: true
                      asynchronous: true
                      smooth: true
                    }

                    Rectangle {
                      anchors.fill: parent
                      anchors.margins: Style.space(4)
                      visible: row.swatch.length > 0
                      radius: Style.space(4)
                      color: row.swatch || "transparent"
                      border.width: 1
                      border.color: Util.alpha(root.foreground, 0.25)
                    }

                    SizedImage {
                      anchors.fill: parent
                      anchors.margins: Style.space(6)
                      visible: row.icon.length > 0
                      url: row.icon
                      asynchronous: true
                      smooth: true
                    }

                    Text {
                      anchors.centerIn: parent
                      visible: !row.previewImage && !row.swatch && !row.icon
                      text: root.kindIcons[row.kind] || root.kindIcons.text
                      color: row.textColor
                      opacity: 0.6
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.title
                    }
                  }

                  Column {
                    anchors.left: leading.right
                    anchors.leftMargin: Style.space(10)
                    anchors.right: pinGlyph.left
                    anchors.rightMargin: Style.space(6)
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Style.space(2)

                    Text {
                      textFormat: Text.PlainText
                      width: parent.width
                      text: row.previewText
                      color: row.textColor
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      elide: Text.ElideRight
                      wrapMode: Text.NoWrap
                    }

                    Text {
                      textFormat: Text.PlainText
                      width: parent.width
                      visible: row.subtitle.length > 0
                      text: row.subtitle
                      color: row.textColor
                      opacity: 0.55
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      elide: Text.ElideRight
                      wrapMode: Text.NoWrap
                    }
                  }

                  Text {
                    id: pinGlyph
                    anchors.right: parent.right
                    anchors.rightMargin: Style.space(10)
                    anchors.verticalCenter: parent.verticalCenter
                    width: row.pinned ? implicitWidth : 0
                    visible: row.pinned
                    text: ""
                    color: row.hasCursor ? root.selectedText : root.accent
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }

                  MouseArea {
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onPositionChanged: function(mouse) {
                      root.selectFromPointer(row.index, row, mouse)
                    }
                    onClicked: {
                      root.cursorActive = true
                      root.selectedIndex = row.index
                      root.activateIndex(row.index)
                    }
                  }
                }
              }
            }

            Item {
              id: detail
              width: parent.width - Math.round(parent.width * 0.46)
              height: parent.height
              clip: true

              readonly property var entry: root.activeEntry
              readonly property var meta: entry && entry.meta ? entry.meta : ({})
              readonly property string kind: entry ? ClipboardHistory.entryKind(entry) : ""
              readonly property var fields: entry ? ClipboardHistory.detailFields(entry, root.now) : []
              readonly property string imagePath: !entry ? ""
                : kind === "image" ? String(entry.path || "")
                : kind === "link" && meta.image ? String(meta.image)
                : kind === "file" && ClipboardHistory.filePaths(entry).length === 1 && /\.(png|jpe?g|webp|gif|bmp|tiff?)$/i.test(ClipboardHistory.filePaths(entry)[0]) ? ClipboardHistory.filePaths(entry)[0]
                : ""
              readonly property bool waiting: kind === "link" && !entry.meta && root.metaQueue.length + (root.metaJobKey ? 1 : 0) > 0
              readonly property bool manualOnly: kind === "link" && !entry.meta && !ClipboardHistory.autoFetchable(ClipboardHistory.linkUrl(entry))

              Rectangle {
                anchors.left: parent.left
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                width: Style.normalBorderWidth
                color: Util.alpha(root.border, 0.28)
              }

              Item {
                id: previewArea
                anchors.left: parent.left
                anchors.leftMargin: root.contentMargin
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.bottom: infoBlock.top
                anchors.bottomMargin: root.contentSpacing
                visible: detail.entry !== null
                clip: true

                // Images, link cards and video thumbnails.
                SizedImage {
                  id: previewImage
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  height: detail.kind === "link" ? Math.min(parent.height * 0.62, width * 9 / 16) : parent.height
                  visible: detail.imagePath.length > 0
                  url: detail.imagePath ? Util.fileUrl(detail.imagePath) : ""
                  verticalAlignment: Image.AlignTop
                  asynchronous: true
                  smooth: true
                }

                Rectangle {
                  visible: detail.meta.kind === "video" && previewImage.visible
                  anchors.horizontalCenter: previewImage.horizontalCenter
                  anchors.verticalCenter: previewImage.verticalCenter
                  width: Style.space(56)
                  height: width
                  radius: width / 2
                  color: Qt.rgba(0, 0, 0, 0.55)

                  Text {
                    anchors.centerIn: parent
                    anchors.horizontalCenterOffset: Style.space(2)
                    text: ""
                    color: "#ffffff"
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.heading
                  }
                }

                Column {
                  visible: detail.kind === "link"
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: previewImage.visible ? previewImage.bottom : parent.top
                  anchors.topMargin: previewImage.visible ? root.contentSpacing : 0
                  spacing: Style.space(6)

                  Text {
                    textFormat: Text.PlainText
                    width: parent.width
                    text: detail.meta.title || ClipboardHistory.linkUrl(detail.entry)
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.title
                    font.bold: true
                    wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                    maximumLineCount: 3
                    elide: Text.ElideRight
                  }

                  Text {
                    textFormat: Text.PlainText
                    width: parent.width
                    visible: text.length > 0
                    text: detail.meta.description || ""
                    color: root.foreground
                    opacity: 0.72
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    wrapMode: Text.WordWrap
                    maximumLineCount: 4
                    elide: Text.ElideRight
                  }

                  Text {
                    textFormat: Text.PlainText
                    width: parent.width
                    visible: text.length > 0
                    text: detail.meta.failed ? "No preview (Ctrl+R retries)"
                      : detail.waiting ? "Loading preview…"
                      : detail.manualOnly ? "One-time link: Ctrl+R loads its preview"
                      : ""
                    color: root.foreground
                    opacity: 0.5
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }
                }

                // Colors: a large swatch with the value under it.
                Rectangle {
                  visible: detail.kind === "color"
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  height: parent.height * 0.6
                  radius: root.cornerRadius
                  color: detail.kind === "color" ? ClipboardHistory.colorValue(detail.entry) : "transparent"
                  border.width: 1
                  border.color: Util.alpha(root.foreground, 0.2)
                }

                Text {
                  textFormat: Text.PlainText
                  visible: detail.kind === "text" || detail.kind === "color" || (detail.kind === "file" && !previewImage.visible)
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.topMargin: detail.kind === "color" ? parent.height * 0.6 + root.contentSpacing : 0
                  anchors.bottom: parent.bottom
                  text: detail.entry ? ClipboardHistory.fullText(detail.entry).slice(0, 8192) : ""
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: detail.kind === "color" ? Style.font.heading : Style.font.body
                  wrapMode: Text.WrapAnywhere
                  elide: Text.ElideRight
                  verticalAlignment: Text.AlignTop
                }
              }

              Column {
                id: infoBlock
                visible: detail.entry !== null
                anchors.left: parent.left
                anchors.leftMargin: root.contentMargin
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                spacing: Style.space(5)

                Rectangle {
                  width: parent.width
                  height: Style.normalBorderWidth
                  color: Util.alpha(root.border, 0.28)
                }

                Text {
                  textFormat: Text.PlainText
                  text: "Information"
                  color: root.foreground
                  opacity: 0.55
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }

                Repeater {
                  model: detail.fields

                  delegate: Item {
                    required property var modelData
                    width: infoBlock.width
                    height: fieldValue.implicitHeight

                    Text {
                      textFormat: Text.PlainText
                      anchors.left: parent.left
                      text: modelData.label
                      color: root.foreground
                      opacity: 0.55
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }

                    Text {
                      id: fieldValue
                      textFormat: Text.PlainText
                      anchors.right: parent.right
                      width: parent.width * 0.68
                      horizontalAlignment: Text.AlignRight
                      text: modelData.value
                      color: root.foreground
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      elide: Text.ElideMiddle
                      wrapMode: Text.NoWrap
                    }
                  }
                }
              }
            }
          }

          Column {
            anchors.centerIn: parent
            spacing: Style.space(8)
            visible: displayModel.count === 0

            Text {
              text: "󰅌"
              color: root.selectedText
              opacity: 0.8
              font.family: root.fontFamily
              font.pixelSize: Style.font.displayLarge
              horizontalAlignment: Text.AlignHCenter
              width: parent.width
            }

            Text {
              textFormat: Text.PlainText
              text: root.history.length === 0 ? "Clipboard is empty"
                : root.filterText ? "No matches for “" + root.filterText + "”"
                : "Nothing in " + ClipboardHistory.filterLabels[root.kindFilter]
              color: root.foreground
              opacity: 0.7
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              horizontalAlignment: Text.AlignHCenter
              width: parent.width
            }
          }
        }

        Text {
          textFormat: Text.PlainText
          width: parent.width
          height: root.footerHeight
          verticalAlignment: Text.AlignVCenter
          text: "↵ Paste   ⇧↵ Copy   ⌥↵ Open   Tab Filter   Ctrl+P Pin   Ctrl+R Refresh preview   Del Remove"
          color: root.foreground
          opacity: 0.45
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }
    }
  }
}
