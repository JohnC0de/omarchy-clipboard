// Kinds the picker filters by, in tab order. "all" and "pinned" are views,
// the rest are what entryKind returns.
var filterKinds = ["all", "text", "link", "image", "file", "color", "pinned"]
var filterLabels = { all: "All", text: "Text", link: "Links", image: "Images", file: "Files", color: "Colors", pinned: "Pinned" }

// Preview fields `clipboard-meta` writes. Only these survive a load, as
// strings or numbers, so a malformed history file cannot inject anything else.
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

// History fields this plugin adds to an entry. The upstream paste helpers read
// only type, text, path and mime, so the extra fields never reach them.
function copyDetails(entry, value) {
  var copiedAt = Number(value.copiedAt)
  if (isFinite(copiedAt) && copiedAt > 0) entry.copiedAt = copiedAt
  var firstCopiedAt = Number(value.firstCopiedAt)
  if (isFinite(firstCopiedAt) && firstCopiedAt > 0) entry.firstCopiedAt = firstCopiedAt
  var copyCount = Math.floor(Number(value.copyCount))
  if (isFinite(copyCount) && copyCount > 1) entry.copyCount = copyCount
  if (typeof value.app === "string" && value.app) entry.app = value.app.slice(0, 128)
  if (value.pinned === true) entry.pinned = true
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

// Copies that differ only in surrounding whitespace or line endings are one
// entry. Images are already content-addressed: capture.sh names each file by
// its sha256, so the path is the content key.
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

// Normalizes, drops duplicates (the newest copy wins) and caps the list, so
// the in-memory history never holds two entries with the same dedupKey.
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

// A repeat copy keeps what the older twin learned: its first copy time, its
// count, its pin and its fetched preview. A paste from the picker (reused)
// also copies through the clipboard; it moves the entry to the top but is not
// a new copy, so it keeps the source app and the count.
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
  if (older.pinned) entry.pinned = true
  // A failed preview is not carried over, so a new copy tries again.
  if (!entry.meta && older.meta && !older.meta.failed) entry.meta = older.meta
  return entry
}

// history holds normalized, unique entries and keys is its keySet; both stay
// in sync. A new copy costs one Set lookup and one array copy. Only a repeat
// copy scans the history to drop its older twin. Overflow drops the oldest
// unpinned entries; pinned entries never leave by overflow. Returns the next
// history and the entries that left it, so their files can go.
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
        // The same image file stays referenced by the new entry, and so does
        // the preview the merge carried over: keep both.
        if (values[i].type !== "image" && values[i].meta !== normalized.meta) dropped.push(values[i])
        continue
      }
      next.push(values[i])
    }
    // The merge adds fields out of order; a reload would rewrite the file.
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

// Returns a history where the entry at index is replaced by change(copy).
// Entries are never mutated in place: a dropped twin may still share them.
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

// Files the dropped entries owned: captured images in imageDir and link
// previews in cacheDir. Favicons are shared by every entry of a host and stay.
// Only files directly inside those dirs are returned, so a malformed history
// entry can never point the cleanup elsewhere.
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

// A copied CSS color as a QML "#aarrggbb" string, or "" when the text is not
// one color. Accepts #rgb, #rgba, #rrggbb, #rrggbbaa, rgb(a)() and hsl(a)().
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

// One-time links (sign-in, password reset, invites, signed downloads) can be
// spent by a single GET, so the picker never fetches them on its own. The
// YouTube preview reads oEmbed, not the URL, and is always safe.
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

// The picker only ever searches and renders a prefix of an entry, so scan and
// render just that much. A single huge paste otherwise costs hundreds of
// megabytes of string work on every keystroke and stalls the whole shell.
// Pasting reads the full entry back from history by index, so nothing is lost.
var displayTextLimit = 8192

function cappedEntry(entry) {
  if (!entry || entry.type !== "text" || entry.text.length <= displayTextLimit) return entry

  // Cut on a line break so a file:// URI never truncates into a bogus path.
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

// Lowercased search text and kind per entry, built once per history change
// instead of once per entry on every keystroke or tab switch.
function searchIndex(history) {
  var values = Array.isArray(history) ? history : []
  var text = new Array(values.length)
  var kinds = new Array(values.length)
  for (var i = 0; i < values.length; i++) {
    var entry = cappedEntry(values[i])
    text[i] = searchableText(entry).toLowerCase()
    kinds[i] = entryKind(entry)
  }
  return { text: text, kinds: kinds }
}

function matchesFilter(entry, kind, filter) {
  if (!filter || filter === "all") return true
  if (filter === "pinned") return entry.pinned === true
  return kind === filter
}

// "com.mitchellh.ghostty" -> "ghostty", "org.gnome.Nautilus" -> "Nautilus".
function appName(app) {
  var parts = String(app || "").split(".")
  return parts[parts.length - 1]
}

function hostOf(url) {
  var match = /^https?:\/\/([^/?#:]+)/i.exec(String(url || ""))
  return match ? match[1].replace(/^www\./, "") : ""
}

// The second line of a row: where the copy came from and when. The title
// already holds an image's size and an old screenshot's capture time.
function rowSubtitle(entry, kind, now) {
  var parts = []
  var meta = entry.meta || {}
  if (kind === "link") parts.push(meta.site || meta.host || hostOf(linkUrl(entry)))
  if (entry.app) parts.push(appName(entry.app))
  if (entry.copiedAt) parts.push(formatTime(entry.copiedAt, now))
  return parts.join(" · ")
}

function rowFor(entry, kind, index, now) {
  var paths = filePaths(entry)
  var isImage = entry.type === "image"
  var meta = entry.meta || {}
  var previewPath = isImage ? String(entry.path || "")
    : kind === "file" && paths.length === 1 && isImagePath(paths[0]) ? paths[0]
    : ""
  return {
    entryType: kind === "file" ? "file" : entry.type,
    kind: kind,
    fullText: isImage ? "" : fullText(entry),
    previewText: previewText(entry),
    subtitle: rowSubtitle(entry, kind, now),
    previewImage: previewPath,
    icon: kind === "link" ? String(meta.favicon || "") : "",
    swatch: kind === "color" ? colorValue(entry) : "",
    pinned: entry.pinned === true,
    path: isImage ? String(entry.path || "") : (paths.length === 1 ? paths[0] : ""),
    mime: isImage ? String(entry.mime || "image/png") : "text/plain",
    index: index
  }
}

// history holds normalized entries; search is its searchIndex. Pinned entries
// come first, then the rest, each in history order (newest first).
function displayRows(history, query, limit, search, filter, now) {
  var values = Array.isArray(history) ? history : []
  var needle = String(query || "").trim().toLowerCase()
  var max = limitOf(limit, 50)
  if (max === 0) return []

  var pinned = []
  var rest = []
  // Pinned entries can sit anywhere in the history, so the scan always runs
  // to the end; only rows that will show pay for rowFor.
  for (var i = 0; i < values.length; i++) {
    var entry = values[i]
    if (!entry.pinned && rest.length >= max) continue
    if (!matchesFilter(entry, search.kinds[i], filter)) continue
    if (needle && search.text[i].indexOf(needle) < 0) continue
    var row = rowFor(cappedEntry(entry), search.kinds[i], i, now)
    if (row.pinned) pinned.push(row)
    else rest.push(row)
  }
  return pinned.concat(rest).slice(0, max)
}

function pad2(value) {
  return value < 10 ? "0" + value : String(value)
}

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

var kindLabels = { text: "Text", link: "Link", image: "Image", file: "File", color: "Color" }

// Label and value rows for the information block under the preview, in the
// order Raycast shows them: what it is, where it came from, when.
function detailFields(entry, now) {
  if (!entry) return []
  var kind = entryKind(entry)
  var meta = entry.meta || {}
  var fields = [{ label: "Content type", value: meta.kind === "video" ? "Video" : kindLabels[kind] }]
  function add(label, value) { if (value) fields.push({ label: label, value: String(value) }) }

  if (entry.app) add("Source", appName(entry.app))
  if (kind === "link") {
    add("Title", meta.title)
    add(meta.kind === "video" ? "Channel" : "Author", meta.author)
    add("Site", meta.site || meta.host)
    add("URL", linkUrl(entry))
  } else if (kind === "image") {
    if (meta.width) add("Dimensions", meta.width + " × " + meta.height)
    add("Image size", formatBytes(meta.bytes))
    add("Format", String(entry.mime || "").replace("image/", "").toUpperCase())
  } else if (kind === "file") {
    var paths = filePaths(entry)
    add("Files", paths.length)
    if (paths.length === 1) add("Path", paths[0])
  } else {
    var text = String(entry.text || "")
    add("Characters", text.length)
    add("Words", (text.trim().match(/\S+/g) || []).length)
    if (text.indexOf("\n") >= 0) add("Lines", text.split("\n").length)
  }

  add("Times copied", entry.copyCount)
  var first = entry.firstCopiedAt
  if (first && first !== entry.copiedAt) add("First copied", formatTime(first, now))
  add(first ? "Last copied" : "Copied", entry.copiedAt ? formatTime(entry.copiedAt, now) : entry.capturedAt)
  if (entry.pinned) add("Pinned", "Yes")
  return fields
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
    displayRows: displayRows,
    detailFields: detailFields,
    formatTime: formatTime,
    filterKinds: filterKinds,
    filterLabels: filterLabels,
    appName: appName,
    rowSubtitle: rowSubtitle
  }
}
