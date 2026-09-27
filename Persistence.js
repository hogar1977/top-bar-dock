// Pin file parse/serialize. Accepts v1 string arrays and v2 {id,kind,label} objects.

var MAX_PINS = 128
var MAX_ID_LEN = 256
var MAX_LABEL_LEN = 128

function acceptablePinId(id) {
  var s = String(id || "")
  if (!s || s.length > MAX_ID_LEN) return false
  if (s.indexOf("/") !== -1 || s.indexOf("\\") !== -1) return false
  if (s.indexOf("\0") !== -1 || s.indexOf("\n") !== -1 || s.indexOf("\r") !== -1) return false
  if (s.indexOf("..") !== -1) return false
  return true
}

function clippedLabel(label) {
  var s = String(label || "")
  if (s.indexOf("\0") !== -1 || s.indexOf("\n") !== -1 || s.indexOf("\r") !== -1) return ""
  if (s.length > MAX_LABEL_LEN) return s.substring(0, MAX_LABEL_LEN)
  return s
}

function parsePinned(content) {
  var ids = []
  var meta = {}
  try {
    var parsed = JSON.parse(String(content || "{}"))
    var raw = Array.isArray(parsed) ? parsed : parsed.pinned
    if (!Array.isArray(raw)) return { ids: ids, meta: meta }
    for (var i = 0; i < raw.length && ids.length < MAX_PINS; i++) {
      var item = raw[i]
      if (typeof item === "string" && acceptablePinId(item)) {
        ids.push(item)
        continue
      }
      if (item && typeof item === "object" && typeof item.id === "string" && acceptablePinId(item.id)) {
        ids.push(item.id)
        meta[item.id] = {
          kind: typeof item.kind === "string" ? item.kind.substring(0, 32) : "",
          label: clippedLabel(item.label)
        }
      }
    }
  } catch (e) {
    return { ids: [], meta: {} }
  }
  return { ids: ids, meta: meta }
}

function serializePinned(ids, meta) {
  var out = []
  var table = meta || {}
  for (var i = 0; i < (ids ? ids.length : 0) && out.length < MAX_PINS; i++) {
    var id = ids[i]
    if (!acceptablePinId(id)) continue
    var m = table[id]
    if (m && (m.kind || m.label)) {
      var obj = { id: id }
      if (m.kind) obj.kind = m.kind
      if (m.label) obj.label = m.label
      out.push(obj)
    } else {
      out.push(id)
    }
  }
  return JSON.stringify({ version: 2, pinned: out }, null, 2) + "\n"
}

function isGenericClientId(id) {
  var low = String(id || "").toLowerCase()
  return low === "steam" || low === "vivaldi-stable" || low === "com.usebottles.bottles"
}

function shouldUpgradePin(fromId, toId) {
  if (!fromId || !toId || fromId === toId) return false
  if (isGenericClientId(toId) && !isGenericClientId(fromId)) return false
  return true
}

function pinKindOf(id) {
  var value = String(id || "")
  if (value === "steam-friends" || value === "steam-settings") return "steam-surface"
  if (/^steam-app-\d+$/.test(value)) return "steam-app"
  return "desktop"
}
