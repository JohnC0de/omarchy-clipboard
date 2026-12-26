var filterKinds = ["pinned", "all", "text", "link", "image", "file", "color"]
var filterLabels = { all: "All", text: "Text", link: "Links", image: "Images", file: "Files", color: "Colors", pinned: "Pinned" }

// Allowlist of clipboard-meta fields surviving history load.
var metaStrings = ["kind", "title", "description", "site", "author", "host", "contentType", "image", "favicon", "ocr"]
var metaNumbers = ["width", "height", "bytes", "fetchedAt"]

function normalizeMeta(value) {
  if (!value || typeof value !== "object") return null
  var meta = {}
  var any = false
  for (var i = 0; i < metaStrings.length; i++) {
    var text = value[metaStrings[i]]
    if (typeof text === "string" && text) { meta[metaStrings[i]] = text; any = true }
  }
  for (var j = 0; j < metaNumbers.length; j++) {
    var number = Number(value[metaNumbers[j]])
    if (value[metaNumbers[j]] !== undefined && isFinite(number) && number > 0) { meta[metaNumbers[j]] = number; any = true }
  }
  if (value.failed === true) { meta.failed = true; any = true }
  return any ? meta : null
}

// Our additions to an entry. The upstream paste helpers read only type, text, path and mime.
function copyDetails(entry, value) {
  var copiedAt = Number(value.copiedAt)
  if (isFinite(copiedAt) && copiedAt > 0) entry.copiedAt = copiedAt
  var firstCopiedAt = Number(value.firstCopiedAt)
  if (isFinite(firstCopiedAt) && firstCopiedAt > 0) entry.firstCopiedAt = firstCopiedAt
  var copyCount = Math.floor(Number(value.copyCount))
  if (isFinite(copyCount) && copyCount > 1) entry.copyCount = copyCount
  if (typeof value.app === "string" && value.app) entry.app = value.app.slice(0, 128)
  if (value.pinned === true) {
    entry.pinned = true
    if (typeof value.pinName === "string" && value.pinName.trim()) entry.pinName = value.pinName.trim().slice(0, 60)
    var pinOrder = Number(value.pinOrder)
    if (isFinite(pinOrder) && pinOrder > 0) entry.pinOrder = pinOrder
  }
  var meta = normalizeMeta(value.meta)
  if (meta) entry.meta = meta
  return entry
}

function normalizeEntry(value) {
  if (typeof value === "string")
    return value.trim().length > 0 ? { type: "text", text: value } : null

  if (!value || typeof value !== "object") return null

  var type = String(value.type || value.kind || "")
  if (type === "text") {
    var text = String(value.text || "")
    return text.trim().length > 0 ? copyDetails({ type: "text", text: text }, value) : null
  }

  if (type === "image") {
    var path = String(value.path || "")
    if (!path) return null
    var entry = {
      type: "image",
      path: path,
      mime: String(value.mime || "image/png")
    }
    if (value.capturedAt !== undefined && value.capturedAt !== null)
      entry.capturedAt = String(value.capturedAt)
    return copyDetails(entry, value)
  }

  return null
}

// capture.sh names image files by sha256, so path is the content key.
function dedupKey(entry) {
  if (!entry) return ""
  if (entry.type === "image") return "image:" + String(entry.path || "")
  var text = String(entry.text || "")
  if (text.indexOf("\r") >= 0) text = text.replace(/\r\n?/g, "\n")
  return "text:" + text.trim()
}

function limitOf(limit, fallback) {
  var max = limit === undefined || limit === null ? fallback : Number(limit)
  if (isNaN(max)) max = fallback
  return Math.max(0, max)
}

function parseHistory(raw, limit) {
  var max = limitOf(limit, Infinity)
  var parsed
  try {
    parsed = JSON.parse(String(raw || "[]"))
  } catch (e) {
    return []
  }
  if (!Array.isArray(parsed)) return []

  var next = []
  var seen = new Set()
  for (var i = 0; i < parsed.length && next.length < max; i++) {
    var entry = normalizeEntry(parsed[i])
    if (!entry) continue
    var key = dedupKey(entry)
    if (seen.has(key)) continue
    seen.add(key)
    next.push(entry)
  }
  return next
}

function keySet(history) {
  var keys = new Set()
  var values = Array.isArray(history) ? history : []
  for (var i = 0; i < values.length; i++) keys.add(dedupKey(values[i]))
  return keys
}

// reused: picker paste re-triggers clipboard watcher; keep source app and copyCount.
function mergeRepeat(entry, older, reused) {
  var first = older.firstCopiedAt || older.copiedAt
  if (first) entry.firstCopiedAt = first
  if (reused) {
    if (older.app) entry.app = older.app
    else delete entry.app
    if (older.copyCount) entry.copyCount = older.copyCount
  } else {
    entry.copyCount = (older.copyCount || 1) + 1
  }
  if (older.pinned) {
    entry.pinned = true
    if (older.pinName) entry.pinName = older.pinName
    if (older.pinOrder) entry.pinOrder = older.pinOrder
  }
  // Drop failed previews so a repeat copy retries.
  if (!entry.meta && older.meta && !older.meta.failed) entry.meta = older.meta
  return entry
}

// Keeps history and keys Set in sync; overflow drops oldest unpinned entries.
function addEntry(history, entry, limit, keys, reused) {
  var values = Array.isArray(history) ? history : []
  var normalized = normalizeEntry(entry)
  var max = limitOf(limit, 100)
  if (!normalized || max === 0) return { history: values, dropped: [] }

  var key = dedupKey(normalized)
  var dropped = []
  var next = [normalized]

  if (keys.has(key)) {
    for (var i = 0; i < values.length; i++) {
      if (dedupKey(values[i]) === key) {
        mergeRepeat(normalized, values[i], reused)
        // Keep shared image file and carried-over preview from cleanup.
        if (values[i].type !== "image" && values[i].meta !== normalized.meta) dropped.push(values[i])
        continue
      }
      next.push(values[i])
    }
    // Re-normalize key order so reload doesn't rewrite the file.
    next[0] = normalizeEntry(next[0])
  } else {
    next = next.concat(values)
    keys.add(key)
  }

  for (var j = next.length - 1; j >= 0 && next.length > max; j--) {
    if (next[j].pinned) continue
    var overflow = next.splice(j, 1)[0]
    keys.delete(dedupKey(overflow))
    dropped.push(overflow)
  }
  return { history: next, dropped: dropped }
}

function removeEntryAt(history, index, keys) {
  var values = Array.isArray(history) ? history : []
  var target = Number(index)
  if (isNaN(target) || target < 0 || target >= values.length) return { history: values.slice(), dropped: [] }

  var next = values.slice()
  var removed = next.splice(target, 1)
  keys.delete(dedupKey(removed[0]))
  return { history: next, dropped: removed }
}

// Shallow-copy entry: dropped twins may still reference the old object.
function updateEntryAt(history, index, change) {
  var values = Array.isArray(history) ? history : []
  if (index < 0 || index >= values.length) return values
  var copy = Object.assign({}, values[index])
  var next = values.slice()
  next[index] = change(copy) || copy
  return next
}

function indexOfKey(history, key) {
  for (var i = 0; i < history.length; i++) if (dedupKey(history[i]) === key) return i
  return -1
}

function clearHistory() {
  return []
}

function insideDir(path, dir) {
  var prefix = String(dir || "").replace(/\/$/, "") + "/"
  var name = path.substring(prefix.length)
  return prefix.length > 1 && path.indexOf(prefix) === 0 && name && name.indexOf("/") < 0 && name.indexOf("..") < 0
}

// Restrict deletion to direct children of imageDir/cacheDir; favicons are host-shared and kept.
function droppedImagePaths(dropped, imageDir, cacheDir) {
  var paths = []
  for (var i = 0; i < dropped.length; i++) {
    var entry = dropped[i]
    if (!entry) continue
    var path = entry.type === "image" ? String(entry.path || "") : ""
    if (path && insideDir(path, imageDir)) paths.push(path)
    var preview = entry.meta && entry.type !== "image" ? String(entry.meta.image || "") : ""
    if (preview && cacheDir && insideDir(preview, cacheDir)) paths.push(preview)
  }
  return paths
}

function parseEntryJson(line) {
  var raw = String(line || "").trim()
  if (!raw) return null
  try { return normalizeEntry(JSON.parse(raw)) } catch (e) { return null }
}

function decodeFileUri(uri) {
  var value = String(uri || "").trim()
  if (value.indexOf("file://") !== 0) return ""

  var path = value.substring(7)
  if (path.indexOf("localhost/") === 0) path = path.substring(9)
  if (path.charAt(0) !== "/") return ""

  try { return decodeURIComponent(path) } catch (e) { return path }
}

function filePaths(entry) {
  if (!entry || entry.type !== "text") return []

  var lines = String(entry.text || "").split(/\r?\n/)
  var paths = []
  for (var i = 0; i < lines.length; i++) {
    var path = decodeFileUri(lines[i])
    if (path) paths.push(path)
  }
  return paths
}

function fileName(path) {
  var parts = String(path || "").split("/")
  return parts.length > 0 ? parts[parts.length - 1] : String(path || "")
}

function isImagePath(path) {
  return /\.(png|jpe?g|webp|gif|bmp|tiff?)$/i.test(String(path || ""))
}

function linkUrl(entry) {
  if (!entry || entry.type !== "text") return ""
  var text = String(entry.text || "").trim()
  return text.length < 4096 && /^https?:\/\/[^\s]+$/i.test(text) ? text : ""
}

function clampByte(value) {
  return Math.max(0, Math.min(255, Math.round(value)))
}

function hex2(value) {
  var text = clampByte(value).toString(16)
  return text.length === 1 ? "0" + text : text
}

function hslToRgb(h, s, l) {
  h = ((h % 360) + 360) % 360 / 360
  if (s === 0) return [l * 255, l * 255, l * 255]
  var q = l < 0.5 ? l * (1 + s) : l + s - l * s
  var p = 2 * l - q
  function channel(t) {
    if (t < 0) t += 1
    if (t > 1) t -= 1
    if (t < 1 / 6) return p + (q - p) * 6 * t
    if (t < 1 / 2) return q
    if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6
    return p
  }
  return [channel(h + 1 / 3) * 255, channel(h) * 255, channel(h - 1 / 3) * 255]
}

function colorValue(entry) {
  if (!entry || entry.type !== "text") return ""
  var text = String(entry.text || "").trim().toLowerCase()
  if (text.length > 64) return ""

  var hex = /^#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$/.exec(text)
  if (hex) {
    var digits = hex[1]
    if (digits.length <= 4) digits = digits.replace(/(.)/g, "$1$1")
    var alpha = digits.length === 8 ? digits.slice(6) : "ff"
    return "#" + alpha + digits.slice(0, 6)
  }

  var fn = /^(rgba?|hsla?)\(\s*([-\d.]+)(deg)?[\s,]+([-\d.]+)(%?)[\s,]+([-\d.]+)(%?)(?:[\s,/]+([\d.]+)(%?))?\s*\)$/.exec(text)
  if (!fn) return ""
  var a = fn[8] === undefined ? 1 : Number(fn[8]) / (fn[9] ? 100 : 1)
  var rgb
  if (fn[1].indexOf("rgb") === 0) {
    rgb = [Number(fn[2]), Number(fn[4]) * (fn[5] ? 2.55 : 1), Number(fn[6]) * (fn[7] ? 2.55 : 1)]
  } else {
    if (!fn[5] || !fn[7]) return ""
    rgb = hslToRgb(Number(fn[2]), Number(fn[4]) / 100, Number(fn[6]) / 100)
  }
  if (isNaN(a) || rgb.some(isNaN)) return ""
  return "#" + hex2(a * 255) + hex2(rgb[0]) + hex2(rgb[1]) + hex2(rgb[2])
}

function entryKind(entry) {
  if (!entry) return "text"
  if (entry.type === "image") return "image"
  if (filePaths(entry).length > 0) return "file"
  if (linkUrl(entry)) return "link"
  if (colorValue(entry)) return "color"
  return "text"
}

// Skip auto-GET on one-time auth/reset links; YouTube uses oEmbed (safe).
function autoFetchable(url) {
  var text = String(url || "")
  if (/^https?:\/\/(www\.|m\.|music\.)?(youtube\.com|youtu\.be)\//i.test(text)) return true
  if (/[?&#](token|code|key|sig|signature|auth|otp|magic|session|secret|password|access_token|id_token|ticket|nonce)=/i.test(text)) return false
  return !/\/(reset|verify|confirm|magic|invite|activate|unsubscribe|login|signin|sign-in|auth|oauth|callback)\b/i.test(text)
}

function fileEntryText(entry) {
  var paths = filePaths(entry)
  if (paths.length === 0) return ""
  if (paths.length === 1) return fileName(paths[0])
  return paths.length + " files"
}

function imagePreviewText(entry) {
  if (entry && entry.meta && entry.meta.width) return "Image (" + entry.meta.width + "×" + entry.meta.height + ")"
  var timestamp = String(entry && entry.capturedAt || "")
  if (!timestamp) return "Image"

  var label = String(entry && entry.mime || "") === "image/png" ? "Screenshot" : "Image"
  return label + " from " + timestamp
}

function previewText(entry) {
  if (!entry) return ""
  if (entry.type === "image") return imagePreviewText(entry)
  var fileText = fileEntryText(entry)
  if (fileText) return fileText
  if (entry.meta && entry.meta.title && linkUrl(entry)) return entry.meta.title
  return String(entry.text || "").replace(/\s+/g, " ")
}

function fullText(entry) {
  if (!entry) return ""
  var paths = filePaths(entry)
  if (paths.length > 0) return paths.join("\n")
  return String(entry.text || "")
}

// Cap search/render prefix to avoid stalling shell on huge pastes; paste reads full entry.
var displayTextLimit = 8192

function cappedEntry(entry) {
  if (!entry || entry.type !== "text" || entry.text.length <= displayTextLimit) return entry

  // Cut at newline so file:// URIs aren't truncated mid-path.
  var cut = entry.text.lastIndexOf("\n", displayTextLimit)
  var capped = Object.assign({}, entry)
  capped.text = entry.text.slice(0, cut > 0 ? cut : displayTextLimit)
  return capped
}

function searchableText(entry) {
  if (!entry) return ""
  var parts = [entryKind(entry), entry.app || ""]
  if (entry.type === "image") parts.push("image screenshot", entry.mime || "", entry.capturedAt || "")
  else parts.push(entry.text || "", fileEntryText(entry))
  var meta = entry.meta
  if (meta) parts.push(meta.title || "", meta.description || "", meta.site || "", meta.author || "", meta.host || "", meta.ocr || "")
  return parts.join(" ")
}

function searchIndex(history) {
  var values = Array.isArray(history) ? history : []
  var text = new Array(values.length)
  var kinds = new Array(values.length)
  for (var i = 0; i < values.length; i++) {
    var entry = cappedEntry(values[i])
    text[i] = searchableText(entry).toLowerCase()
    kinds[i] = entryKind(entry)
  }
  return { text: text, kinds: kinds, splits: sharedOpenings(values, kinds) }
}

function flat(text) {
  return String(text || "").replace(/\s+/g, " ").trim()
}

// Where a text starts like another one, the position at which it parts from its closest twin.
function sharedOpenings(values, kinds) {
  var groups = new Map()
  for (var i = 0; i < values.length; i++) {
    if (kinds[i] !== "text" || values[i].pinned) continue
    var head = flat(values[i].text.slice(0, 600))
    if (head.length < 24) continue
    var key = head.slice(0, 24)
    if (!groups.has(key)) groups.set(key, [])
    groups.get(key).push({ index: i, head: head })
  }
  var splits = {}
  groups.forEach(function(group) {
    if (group.length < 2) return
    group.sort(function(a, b) { return a.head < b.head ? -1 : a.head > b.head ? 1 : 0 })
    for (var j = 1; j < group.length; j++) {
      var a = group[j - 1], b = group[j], at = 0
      if (a.head === b.head) continue
      while (at < a.head.length && a.head[at] === b.head[at]) at++
      at = b.head.lastIndexOf(" ", at) + 1
      splits[a.index] = Math.max(splits[a.index] || 0, at)
      splits[b.index] = Math.max(splits[b.index] || 0, at)
    }
  })
  return splits
}

function matchesFilter(entry, kind, filter) {
  if (!filter || filter === "all") return true
  if (filter === "pinned") return entry.pinned === true
  return kind === filter
}

function appName(app) {
  var parts = String(app || "").split(".")
  return parts[parts.length - 1]
}

function hostOf(url) {
  var match = /^https?:\/\/([^/?#:]+)/i.exec(String(url || ""))
  return match ? match[1].replace(/^www\./, "") : ""
}

var realWord = /^["'(\[“‘]?[A-Za-zÀ-ÿ]{2,}[A-Za-zÀ-ÿ'’-]*[.,:;!?)\]"'”’]*$/

// OCR of a screenshot often opens with misread icons; start at the first run of real words.
function ocrTitle(ocr) {
  var words = flat(ocr).split(" ")
  for (var need = 4; need >= 2; need--) {
    for (var i = 0; i + need <= words.length; i++) {
      if (!realWord.test(words[i])) continue
      var hits = 0
      for (var j = i; j < Math.min(words.length, i + need + 1); j++) if (realWord.test(words[j])) hits++
      if (hits < need) continue
      return words.slice(i, i + 60).filter(function(word) { return /[A-Za-zÀ-ÿ0-9]/.test(word) }).join(" ")
    }
  }
  return ""
}

function titleOf(entry, kind) {
  if (kind === "image") return ocrTitle(entry.meta && entry.meta.ocr) || imagePreviewText(entry)
  return flat(previewText(entry))
}

function defaultPinName(entry) {
  return titleOf(cappedEntry(entry), entryKind(entry)).split(" ").slice(0, 3).join(" ").slice(0, 24)
}

function pinIndexes(history) {
  var pins = []
  for (var i = 0; i < history.length; i++) if (history[i].pinned) pins.push(i)
  return pins.sort(function(a, b) { return (history[a].pinOrder || 1e9) - (history[b].pinOrder || 1e9) || a - b })
}

// Pins live in their own tab; elsewhere they only appear, first, when a search matches them.
function matchIndexes(history, query, search, filter) {
  var needle = String(query || "").trim().toLowerCase()
  function matches(i) {
    if (!matchesFilter(history[i], search.kinds[i], filter)) return false
    return !needle || search.text[i].indexOf(needle) >= 0 || (history[i].pinName || "").toLowerCase().indexOf(needle) >= 0
  }
  var found = filter === "pinned" || needle ? pinIndexes(history).filter(matches) : []
  if (filter === "pinned") return found
  for (var i = 0; i < history.length; i++) if (!history[i].pinned && matches(i)) found.push(i)
  return found
}

var recentMs = 10 * 60000

function dayStart(ms) {
  var date = new Date(ms)
  return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime()
}

function groupOf(entry, filter, now) {
  if (entry.pinned) return filter === "pinned" ? "" : "Pinned"
  var at = entry.copiedAt || 0
  if (!at) return "Undated"
  if (now - at < recentMs) return "Last 10 minutes"
  var today = dayStart(now)
  if (at >= today) return "Earlier today"
  if (at >= dayStart(today - 1)) return "Yesterday"
  var date = new Date(at)
  var label = dayNames[date.getDay()] + ", " + monthNames[date.getMonth()] + " " + date.getDate()
  return date.getFullYear() === new Date(now).getFullYear() ? label : label + ", " + date.getFullYear()
}

function rowTime(entry, now) {
  if (!entry.copiedAt) return ""
  var minutes = Math.floor((now - entry.copiedAt) / 60000)
  if (minutes < 1) return "now"
  if (minutes < 60) return minutes + "m"
  var date = new Date(entry.copiedAt)
  return pad2(date.getHours()) + ":" + pad2(date.getMinutes())
}

// size: "big" for the last few minutes, "slim" for older entries, "mid" while searching, "pin" for pins.
function rowFor(history, index, previous, search, query, filter, now) {
  var entry = cappedEntry(history[index])
  var kind = search.kinds[index]
  var meta = entry.meta || {}
  var needle = String(query || "").trim().toLowerCase()
  var paths = filePaths(entry)
  var isImage = entry.type === "image"
  var group = groupOf(entry, filter, now)
  var size = entry.pinned ? "pin" : needle ? "mid" : group === "Last 10 minutes" ? "big" : "slim"

  var title = titleOf(entry, kind)
  var lead = ""
  var hitAt = -1
  if (needle) {
    hitAt = title.toLowerCase().indexOf(needle)
    if (hitAt < 0) {
      // Matched deeper than the title: show the passage that matched.
      var body = flat(isImage ? meta.ocr : kind === "link" ? (meta.description || "") + " " + entry.text : entry.text)
      hitAt = body.toLowerCase().indexOf(needle)
      if (hitAt >= 0) title = body
    }
    if (hitAt > 60) {
      var from = title.lastIndexOf(" ", hitAt - 24) + 1
      title = "… " + title.slice(from)
      hitAt = hitAt - from + 2
    }
  } else if (!entry.pinned && search.splits[index]) {
    var split = search.splits[index]
    lead = title.slice(0, split)
    title = title.slice(split)
    // Leave the part that differs on screen: one line for slim rows, more for big ones.
    var room = size === "slim" ? Math.max(12, 46 - Math.min(30, title.length)) : 64
    if (lead.length > room) lead = lead.slice(0, room - 2).trim() + "… "
  }

  var time = entry.pinned ? "" : rowTime(entry, now)
  if (time && previous >= 0 && !history[previous].pinned && groupOf(history[previous], filter, now) === group && rowTime(history[previous], now) === time) time = ""

  return {
    kind: kind,
    group: group,
    size: size,
    time: time,
    lead: lead,
    title: title.slice(0, 400),
    hitAt: hitAt < 400 ? hitAt : -1,
    note: kind === "link" ? String(meta.site || meta.host || hostOf(linkUrl(entry))) : "",
    image: isImage ? String(entry.path || "") : kind === "file" && paths.length === 1 && isImagePath(paths[0]) ? paths[0] : "",
    aspect: meta.width && meta.height ? meta.width / meta.height : 1.6,
    favicon: kind === "link" ? String(meta.favicon || "") : "",
    swatch: kind === "color" ? colorValue(entry) : "",
    pinned: entry.pinned === true,
    pinName: entry.pinned ? entry.pinName || defaultPinName(entry) : "",
    historyIndex: index
  }
}

function pad2(value) {
  return value < 10 ? "0" + value : String(value)
}

var dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
var monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

function formatTime(ms, now) {
  if (!ms) return ""
  var date = new Date(ms)
  var today = new Date(now)
  var clock = pad2(date.getHours()) + ":" + pad2(date.getMinutes())
  var dayStart = new Date(today.getFullYear(), today.getMonth(), today.getDate()).getTime()
  if (ms >= dayStart) return "Today " + clock
  if (ms >= dayStart - 86400000) return "Yesterday " + clock
  var day = monthNames[date.getMonth()] + " " + date.getDate()
  if (date.getFullYear() !== today.getFullYear()) day += ", " + date.getFullYear()
  return day + ", " + clock
}

function formatBytes(bytes) {
  if (!bytes) return ""
  if (bytes < 1024) return bytes + " B"
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KB"
  return (bytes / 1024 / 1024).toFixed(1) + " MB"
}

// One line under the preview: where it came from, when, and how big it is.
function summary(entry, now) {
  if (!entry) return ""
  var kind = entryKind(entry)
  var meta = entry.meta || {}
  var parts = []
  if (entry.app) parts.push(appName(entry.app))
  if (entry.copiedAt) parts.push(formatTime(entry.copiedAt, now))
  if (kind === "image") {
    if (meta.width) parts.push(meta.width + " × " + meta.height)
    if (meta.bytes) parts.push(formatBytes(meta.bytes))
  } else if (kind === "file") {
    var paths = filePaths(entry)
    parts.push(paths.length === 1 ? paths[0] : paths.length + " files")
  } else if (kind === "link") {
    if (meta.author) parts.push(meta.author)
  } else if (kind === "text") {
    var words = (entry.text.match(/\S+/g) || []).length
    parts.push(words + (words === 1 ? " word" : " words"))
  }
  if (entry.copyCount) parts.push("copied " + entry.copyCount + " times")
  return parts.join(" · ")
}

if (typeof module !== "undefined") {
  module.exports = {
    normalizeEntry: normalizeEntry,
    normalizeMeta: normalizeMeta,
    dedupKey: dedupKey,
    parseHistory: parseHistory,
    keySet: keySet,
    addEntry: addEntry,
    removeEntryAt: removeEntryAt,
    updateEntryAt: updateEntryAt,
    indexOfKey: indexOfKey,
    clearHistory: clearHistory,
    droppedImagePaths: droppedImagePaths,
    parseEntryJson: parseEntryJson,
    searchIndex: searchIndex,
    searchableText: searchableText,
    previewText: previewText,
    imagePreviewText: imagePreviewText,
    filePaths: filePaths,
    fileEntryText: fileEntryText,
    fullText: fullText,
    linkUrl: linkUrl,
    colorValue: colorValue,
    entryKind: entryKind,
    autoFetchable: autoFetchable,
    ocrTitle: ocrTitle,
    defaultPinName: defaultPinName,
    pinIndexes: pinIndexes,
    matchIndexes: matchIndexes,
    groupOf: groupOf,
    rowFor: rowFor,
    summary: summary,
    formatTime: formatTime,
    filterKinds: filterKinds,
    filterLabels: filterLabels,
    appName: appName
  }
}
