// Identity engine: keep Vivaldi web-apps and Steam surfaces as separate dock entities.
// Scoring weights must stay: 100000, 60000, 30000, 20000, 3000, 900, 500, 300, 150, 120, 300000, 2500.
//
// Fixtures (window → pinId / relevant):
//   vivaldi-stable browser          → vivaldi-stable          ≠ Photocrowd/YouTube/Gemini
//   Photocrowd / YouTube / Gemini   → that web-app pin        ≠ vivaldi-stable
//   Steam client                    → steam                   ≠ steam-friends / steam-app-*
//   Friends List / Friends & Chat   → steam-friends           ≠ steam
//   Steam Settings                  → steam-settings          ≠ steam
//   steam_app_<id> game             → steam-app-<id> or game  ≠ steam
//   Steam "Launching…"/untitled float → not relevant
//   Two windows of one desktop id   → one chip

function normalizedAddress(toplevel) {
  if (!toplevel) return ""
  var address = String(toplevel.address || "")
  if (!address && toplevel.lastIpcObject)
    address = String(toplevel.lastIpcObject.address || "")
  if (!address) return ""
  return address.indexOf("0x") === 0 ? address : "0x" + address
}

function identitySnapshot(ctx, toplevel) {
  var addr = normalizedAddress(toplevel)
  if (!addr) return null
  return ctx.snapshotByAddress[addr] || null
}

function windowIdentityCandidates(ctx, toplevel) {
  if (!toplevel) return []
  var ipc = toplevel.lastIpcObject || null
  var wayland = toplevel.wayland || null
  var snap = identitySnapshot(ctx, toplevel)
  var snapIpc = snap ? (snap.lastIpcObject || null) : null
  var candidates = [
    wayland && wayland.appId ? wayland.appId : "",
    ipc && ipc.class ? ipc.class : "",
    ipc && ipc.initialClass ? ipc.initialClass : "",
    snapIpc && snapIpc.class ? snapIpc.class : "",
    snapIpc && snapIpc.initialClass ? snapIpc.initialClass : ""
  ]
  var cleaned = []
  for (var i = 0; i < candidates.length; i++) {
    var value = String(candidates[i] || "").trim()
    if (value && cleaned.indexOf(value) === -1) cleaned.push(value)
  }
  return cleaned
}

function identityFingerprint(ctx, toplevel) {
  return windowIdentityCandidates(ctx, toplevel).join("|") + "\0" + String(toplevel && toplevel.title ? toplevel.title : "")
}

function cachedRecord(ctx, toplevel) {
  var addr = normalizedAddress(toplevel)
  var fp = identityFingerprint(ctx, toplevel)
  if (addr && ctx.identityCache) {
    var hit = ctx.identityCache[addr]
    if (hit && hit.generation === ctx.identityGeneration && hit.fp === fp) return hit
  }
  var rec = computeRecord(ctx, toplevel)
  rec.generation = ctx.identityGeneration
  rec.fp = fp
  if (addr && ctx.identityCache) ctx.identityCache[addr] = rec
  return rec
}

function isGenericRunnerClass(candidate) {
  var c = String(candidate || "").toLowerCase().trim()
  return c === "steam_proton" || c === "proton" || c === "wine" || c === "wine64" || c === "wine-preloader"
}

function procInfoFor(ctx, toplevel) {
  if (!ctx || !ctx.procInfoByPid) return null
  var addr = normalizedAddress(toplevel)
  var snap = addr && ctx.snapshotByAddress ? ctx.snapshotByAddress[addr] : null
  var pid = snap ? Number(snap.pid || 0) : 0
  if (!pid) return null
  return ctx.procInfoByPid[pid] || null
}

// Layer 1: GIO_LAUNCHED_DESKTOP_FILE — ground truth for gtk-launch paths
// (menu + dock launches). gioId is the desktop id without ".desktop".
// Steam guard: Steam is single-instance, so every child (client
// steamwebhelper, native games like Tabletop Simulator.x86_64, Proton
// helpers) inherits the *first-launch* desktop file. When Steam was started
// via a game file (Exec=steam steam://rungameid/<id>), Store/Friends carry
// gioId="<Game>.desktop" and Tabletop carries AoE's gioId — trusting it
// collapses Store+Friends+Tabletop under one game chip. Steam game-GIO is
// therefore trusted only with a matching steam_app_<id> candidate (appid
// windows return before this layer anyway); steam-client GIO only for exact
// "steam" windows. Everything else falls through to exact/scoring/title
// layers, which resolve Tabletop/Steam/Proton correctly. Non-Steam GIO
// (Stremio, terminals, webapps) is untouched.
function rungameIdOfEntry(entry) {
  var m = String(entry && entry.execString || "").match(/rungameid[\s\/]+(\d+)/i)
  return m ? m[1] : ""
}

function isSteamGameEntry(entry) {
  return rungameIdOfEntry(entry) !== ""
}

function isSteamClientEntry(entry) {
  if (!entry) return false
  if (String(entry.id || "").toLowerCase() === "steam") return true
  var first = String(entry.execString || "").split(/\s+/).filter(function(t) { return t.length > 0 })[0] || ""
  var base = first.slice(first.lastIndexOf("/") + 1).toLowerCase()
  return base === "steam" && rungameIdOfEntry(entry) === ""
}

function isSteamClientCandidates(candidates) {
  for (var i = 0; i < (candidates || []).length; i++) {
    if (String(candidates[i] || "").toLowerCase() === "steam") return true
  }
  return false
}

function steamAppIdMatchesEntry(candidates, rungameid) {
  if (!rungameid) return false
  for (var i = 0; i < (candidates || []).length; i++) {
    var m = String(candidates[i] || "").trim().match(/^steam[_ -]?app[_ -]?(\d+)$/i)
    if (m && m[1] === rungameid) return true
  }
  return false
}

function gioEntry(ctx, info, candidates) {
  if (!info || !info.gioId) return null
  var desktop = ctx.desktop
  var direct = desktop.byId(info.gioId)
  if (direct) return checkSteamGio(direct, candidates)
  return checkSteamGio(heuristicEntryFor(ctx, info.gioId), candidates)
}

function checkSteamGio(entry, candidates) {
  if (!entry) return null
  if (isSteamGameEntry(entry)) {
    return steamAppIdMatchesEntry(candidates, rungameIdOfEntry(entry)) ? entry : null
  }
  if (isSteamClientEntry(entry)) {
    return isSteamClientCandidates(candidates) ? entry : null
  }
  return entry
}

// Layer 3: exact id / StartupWMClass match, no scoring. Catches Stremio
// ("Stremio" class vs "stremio" file) without fuzzy weights.
function exactEntry(ctx, candidates) {
  var desktop = ctx.desktop
  for (var i = 0; i < candidates.length; i++) {
    var c = String(candidates[i] || "").trim()
    if (!c) continue
    var direct = desktop.byId(c)
    if (direct) return direct
    var lower = desktop.byId(c.toLowerCase())
    if (lower) return lower
  }
  var index = ctx.entryIndex
  if (index) {
    for (var ci = 0; ci < candidates.length; ci++) {
      var norm = normalizedText(candidates[ci])
      if (!norm) continue
      for (var j = 0; j < index.length; j++) {
        if (index[j].startupClassText && index[j].startupClassText === norm) return index[j].entry
        if (index[j].idText === norm) return index[j].entry
      }
    }
  }
  return null
}

// Layer 2: terminal foreground child. Windows sharing one terminal class
// (org.omarchy.agent, ghostty, ...) resolve to the child's own entry, so
// opencode/gemini/plain-shell never collide. Generic: first child name with
// its own desktop entry wins; shell-only terminals fall through.
function terminalChildEntry(ctx, info, candidates) {
  var proc = ctx.proc || null
  if (!proc || !info) return null
  if (!proc.isTerminalLike(info, candidates)) return null
  var names = proc.terminalChildCandidates(info)
  for (var i = 0; i < names.length; i++) {
    var entry = exactEntry(ctx, [names[i]])
    if (entry) return { name: names[i], entry: entry }
    var viaToken = heuristicEntryFor(ctx, names[i])
    if (viaToken) return { name: names[i], entry: viaToken }
  }
  return null
}

function terminalChildName(ctx, toplevel) {
  var proc = ctx.proc || null
  if (!proc) return ""
  var info = procInfoFor(ctx, toplevel)
  if (!info || !proc.isTerminalLike(info, windowIdentityCandidates(ctx, toplevel))) return ""
  var names = proc.terminalChildCandidates(info)
  return names.length > 0 ? names[0] : ""
}

// Recent dock/menu launch tiebreak (GIO covers gtk-launch; this covers
// wrapper launches with no GIO var). Only used when exact layers miss.
function launchEntry(ctx, candidates) {
  var hist = ctx.launchHistory
  if (!hist || hist.length === 0) return null
  var now = Date.now()
  for (var h = hist.length - 1; h >= 0; h--) {
    if (now - Number(hist[h].ts || 0) > 30000) continue
    var id = String(hist[h].id || "")
    if (!id) continue
    for (var i = 0; i < candidates.length; i++) {
      if (String(candidates[i] || "").toLowerCase() === id.toLowerCase()) {
        var e = exactEntry(ctx, [id]) || heuristicEntryFor(ctx, id)
        if (e) return e
      }
    }
  }
  return null
}

// Webapp URL exact: --app=<url> in the window's cmdline vs Exec= URL.
// Deterministic replacement for the old domain-score bonus path.
function urlEntry(ctx, info) {
  if (!info || !info.appUrl) return null
  var proc = ctx.proc || null
  var domain = proc ? proc.domainOf(info.appUrl) : ""
  if (!domain) return null
  var index = ctx.entryIndex
  if (!index) return null
  for (var j = 0; j < index.length; j++) {
    var execRaw = String(index[j].entry && index[j].entry.execString || "").toLowerCase()
    if (execRaw.indexOf(domain) === -1) continue
    var idLower = String(index[j].entry.id || "").toLowerCase()
    var scLower = String(index[j].entry.startupClass || "").toLowerCase()
    if (idLower.indexOf(domain.split(".")[0]) !== -1 || scLower.indexOf(domain.split(".")[0]) !== -1) {
      return index[j].entry
    }
  }
  return null
}

// Chromium CRX exact (COSMIC-style): 32-char [a-p] PWA id in app_id,
// matched against Exec --app-id= / StartupWMClass crx_ / Icon.
function crxEntry(ctx, candidates, info) {
  var proc = ctx.proc || null
  if (!proc) return null
  var crx = ""
  for (var i = 0; i < candidates.length && !crx; i++) {
    crx = proc.extractCrxId(candidates[i])
  }
  if (!crx && info) {
    crx = proc.extractCrxId(info.exeBase) || proc.extractCrxId(info.cmdBase)
  }
  if (!crx) return null
  var index = ctx.entryIndex
  if (!index) return null
  for (var j = 0; j < index.length; j++) {
    var e = index[j].entry
    var exec = String(e.execString || "")
    var wm = String(e.startupClass || "")
    var icon = String(e.icon || "")
    if (exec.indexOf("--app-id=" + crx) !== -1) return e
    if (wm.toLowerCase() === ("crx_" + crx).toLowerCase()) return e
    if (icon.toLowerCase().indexOf(crx) !== -1) return e
  }
  return null
}

function execBasenameEntry(ctx, candidates, info) {
  var proc = ctx.proc || null
  if (!proc) return null
  var names = []
  for (var i = 0; i < candidates.length; i++) {
    var n = proc.basenameOf(candidates[i])
    if (n && names.indexOf(n) === -1) names.push(n)
  }
  if (info) {
    if (info.exeBase) names.push(String(info.exeBase).toLowerCase())
    if (info.cmdBase) names.push(String(info.cmdBase).toLowerCase())
  }
  var index = ctx.entryIndex
  if (!index || names.length === 0) return null
  for (var j = 0; j < index.length; j++) {
    var exec = String(index[j].entry.execString || "")
    var first = exec.split(/\s+/).filter(function(t) { return t.length > 0 })[0] || ""
    var base = proc.basenameOf(first).replace(/\.[a-z0-9]+$/, "")
    if (!base) continue
    for (var k = 0; k < names.length; k++) {
      var cand = names[k].replace(/\.[a-z0-9]+$/, "")
      if (cand && cand === base) return index[j].entry
    }
  }
  return null
}

// Proton/Wine exact (COSMIC-style): steam_app_default or *.exe app_id only
// matches a same-titled entry (Game-gated for proton). No fuzzy scoring.
function protonWineEntry(ctx, candidates, toplevel) {
  var isProton = false
  var isWine = false
  for (var i = 0; i < candidates.length; i++) {
    var c = String(candidates[i] || "")
    if (c === "steam_app_default") isProton = true
    if (/\.exe$/i.test(c)) isWine = true
  }
  if (!isProton && !isWine) return null
  var title = String(toplevel && toplevel.title ? toplevel.title : "").trim()
  if (!title) return null
  var index = ctx.entryIndex
  if (!index) return null
  for (var j = 0; j < index.length; j++) {
    var e = index[j].entry
    if (String(e.name || "") !== title) continue
    if (isProton) {
      var cats = String(e.categories || "")
      if (cats.toLowerCase().indexOf("game") === -1) continue
    }
    return e
  }
  return null
}

function computeRecord(ctx, toplevel) {
  var candidates = windowIdentityCandidates(ctx, toplevel)
  var steamAppId = steamAppIdFromCandidates(candidates)
  var steamSurface = steamSurfaceId(toplevel)
  var info = procInfoFor(ctx, toplevel)
  var child = terminalChildEntry(ctx, info, candidates)
  var entry = computeDesktopEntry(ctx, toplevel, candidates, steamAppId, info, child)
  var pinId = ""
  if (steamAppId) {
    pinId = entry && entry.id ? entry.id : "steam-app-" + steamAppId
  } else if (entry && entry.id) {
    if (entry.id === "steam" && steamSurface) pinId = steamSurface
    else pinId = entry.id
  } else {
    var title = String(toplevel && toplevel.title ? toplevel.title : "").trim()
    var nonGeneric = candidates.filter(function(c) { return !isGenericRunnerClass(c) })
    if (nonGeneric.length > 0) {
      pinId = nonGeneric[0]
    } else if (title) {
      pinId = title
    } else {
      pinId = candidates.length > 0 ? candidates[0] : ""
    }
  }
  return {
    candidates: candidates,
    entry: entry,
    pinId: pinId,
    steamAppId: steamAppId,
    steamSurface: steamSurface,
    childName: child ? child.name : "",
    gioId: info ? (info.gioId || "") : ""
  }
}

function steamAppIdFromCandidates(candidates) {
  for (var i = 0; i < candidates.length; i++) {
    var m = String(candidates[i] || "").trim().match(/^steam[_ -]?app[_ -]?(\d+)$/i)
    if (m) return m[1]
  }
  return ""
}

function steamAppIdOf(ctx, toplevel) {
  return cachedRecord(ctx, toplevel).steamAppId
}

function steamSurfaceId(toplevel) {
  var title = String(toplevel && toplevel.title ? toplevel.title : "").toLowerCase()
  if (title.indexOf("friends list") === 0 || title.indexOf("friends & chat") === 0) {
    return "steam-friends"
  }
  if (title.indexOf("settings") !== -1) return "steam-settings"
  return ""
}

function entryForAppId(ctx, appid) {
  if (!appid) return null
  var index = ctx.entryIndex
  if (!index) return null
  for (var i = 0; i < index.length; i++) {
    if (index[i].execText && index[i].execText.indexOf("rungameid " + appid) !== -1) {
      return index[i].entry
    }
  }
  return null
}

function idTokens(value) {
  return String(value || "").toLowerCase().split(/[^a-z0-9]+/)
    .filter(function(t) { return t.length > 0 })
}

function heuristicEntryFor(ctx, name) {
  name = String(name || "")
  var desktop = ctx.desktop
  var direct = desktop.heuristicLookup(name)
  if (direct) return direct
  var tokens = idTokens(name)
  for (var i = 0; i < tokens.length; i++) {
    if (tokens[i].length < 3) continue
    var check = desktop.heuristicLookup(tokens[i])
    if (check) return check
  }
  return null
}

function normalizedText(value) {
  return String(value || "").toLowerCase()
    .replace(/([a-z0-9])([A-Z])/g, "$1 $2")
    .replace(/[^a-z0-9]+/g, " ")
    .trim()
}

function isStopToken(token) {
  return /^(org|com|net|io|dev|app|www|https|http|desktop|default|co|uk|edu|gov|exe)$/.test(token)
}

function fieldTokens(value) {
  return normalizedText(value).split(" ")
    .filter(function(t) { return t.length > 0 })
}

function meaningfulTokens(value) {
  return fieldTokens(value).filter(function(t) { return !isStopToken(t) && t.length >= 3 })
}

function rebuildEntryIndex(desktop) {
  var apps = desktop.applications
  var values = apps ? apps.values : []
  var index = []
  for (var i = 0; i < values.length; i++) {
    var e = values[i]
    if (!e) continue
    index.push({
      entry: e,
      idText: normalizedText(e.id),
      startupClassText: normalizedText(e.startupClass),
      execText: normalizedText(e.execString),
      nameTokens: meaningfulTokens(e.name),
      idTokens: meaningfulTokens(e.id),
      genericTokens: meaningfulTokens(e.genericName),
      commentTokens: meaningfulTokens(e.comment),
      execTokens: meaningfulTokens(e.execString)
    })
  }
  return index
}

function rowScore(row, candidate) {
  var c = normalizedText(candidate)
  if (!c) return 0
  var cTokens = meaningfulTokens(c)
  var score = 0
  if (row.startupClassText && row.startupClassText === c) score += 100000
  else if (row.idText === c) score += 60000
  if (c.length >= 4 && row.startupClassText.indexOf(c) !== -1) score += 30000
  if (c.length >= 4 && row.execText.indexOf(c) !== -1) score += 20000
  var nameHits = row.nameTokens.filter(function(nt) { return cTokens.indexOf(nt) !== -1 })
  if (nameHits.length > 0 && nameHits.length === row.nameTokens.length) score += 3000
  for (var t = 0; t < cTokens.length; t++) {
    var tok = cTokens[t]
    if (row.nameTokens.indexOf(tok) !== -1) score += 900
    if (row.idTokens.indexOf(tok) !== -1) score += 500
    if (row.execTokens.indexOf(tok) !== -1) score += 300
    if (row.genericTokens.indexOf(tok) !== -1) score += 150
    if (row.commentTokens.indexOf(tok) !== -1) score += 120
  }
  return score
}

function scoredDesktopEntry(ctx, candidates) {
  var index = ctx.entryIndex
  if (!index || index.length === 0) return null
  var domains = []
  for (var d = 0; d < candidates.length; d++) {
    var dm = String(candidates[d] || "").trim()
      .match(/([a-z0-9]+\.(?:[a-z]{2,})(?:\.[a-z]{2,})?)/i)
    if (dm && domains.indexOf(dm[1].toLowerCase()) === -1) {
      domains.push(dm[1].toLowerCase())
    }
  }
  var best = null
  var bestScore = 0
  for (var i = 0; i < candidates.length; i++) {
    var c = String(candidates[i] || "").trim()
    if (!c) continue
    for (var j = 0; j < index.length; j++) {
      var score = rowScore(index[j], c)
      if (domains.length) {
        var execRaw = String(index[j].entry && index[j].entry.execString || "").toLowerCase()
        var hasUrl = execRaw.indexOf("://") !== -1
        for (var dd = 0; dd < domains.length; dd++) {
          if (hasUrl && execRaw.indexOf(domains[dd]) !== -1) {
            score += 300000
            break
          }
        }
      }
      if (score > bestScore) {
        bestScore = score
        best = index[j].entry
      }
    }
  }
  return bestScore >= 2500 ? best : null
}

function looksLikeWebappClass(candidate) {
  var c = String(candidate || "")
  if (c.indexOf("__") !== -1) return true
  return /\.webview$/i.test(c)
}

function computeDesktopEntry(ctx, toplevel, candidates, appid, info, child) {
  if (appid) {
    var appEntry = entryForAppId(ctx, appid)
    if (appEntry) return appEntry
    return null
  }
  var desktop = ctx.desktop
  // Layer 1: GIO ground truth (gtk-launch paths: menu + dock launches).
  var gio = gioEntry(ctx, info, candidates)
  if (gio) return gio
  // Layer 2: terminal foreground child (shared agent/terminal classes).
  if (child && child.entry) return child.entry
  // Layer 3: exact id / StartupWMClass (Stremio, case-insensitive).
  var exact = exactEntry(ctx, candidates)
  if (exact) return exact
  // Layer 4: recent dock launch tiebreak (wrapper launches without GIO).
  var launched = launchEntry(ctx, candidates)
  if (launched) return launched
  // Layer 5: webapp URL / Chromium CRX exact.
  var urlHit = urlEntry(ctx, info)
  if (urlHit) return urlHit
  var crxHit = crxEntry(ctx, candidates, info)
  if (crxHit) return crxHit
  // Layer 6: exec basename exact (vmware-style).
  var execHit = execBasenameEntry(ctx, candidates, info)
  if (execHit) return execHit
  // Layer 7: Proton (*default) / Wine (*.exe) title-exact, Game-gated.
  var pwHit = protonWineEntry(ctx, candidates, toplevel)
  if (pwHit) return pwHit
  // Layer 8 (fallback): previous fuzzy chain. Kept so nothing resolves
  // worse than before while procInfo is missing/stale.
  var filteredCandidates = candidates.filter(function(c) {
    return !looksLikeWebappClass(c) && !isGenericRunnerClass(c)
  })
  for (var i = 0; i < filteredCandidates.length; i++) {
    var direct = desktop.heuristicLookup(filteredCandidates[i])
    if (direct) return direct
  }
  var scored = scoredDesktopEntry(ctx, filteredCandidates)
  if (scored) return scored
  for (var h = 0; h < filteredCandidates.length; h++) {
    var viaToken = heuristicEntryFor(ctx, filteredCandidates[h])
    if (viaToken) return viaToken
  }
  var title = String(toplevel && toplevel.title ? toplevel.title : "").trim()
  if (title) {
    var directTitle = desktop.heuristicLookup(title)
    if (directTitle) return directTitle
    var scoredTitle = scoredDesktopEntry(ctx, [title])
    if (scoredTitle) return scoredTitle
    var viaTitleToken = heuristicEntryFor(ctx, title)
    if (viaTitleToken) return viaTitleToken
  }
  return null
}

function desktopEntry(ctx, toplevel) {
  return cachedRecord(ctx, toplevel).entry
}

function windowPinId(ctx, toplevel) {
  return cachedRecord(ctx, toplevel).pinId
}

function entryForId(ctx, pinId) {
  if (!pinId) return null
  var steamMatch = String(pinId).match(/^steam-app-(\d+)$/)
  if (steamMatch) return entryForAppId(ctx, steamMatch[1])
  var direct = ctx.desktop.byId(pinId)
  if (direct) return direct
  return heuristicEntryFor(ctx, pinId)
}

function fallbackPinId(ctx, toplevel) {
  var candidates = windowIdentityCandidates(ctx, toplevel)
  var nonGeneric = candidates.filter(function(c) { return !isGenericRunnerClass(c) })
  if (nonGeneric.length > 0) return nonGeneric[0]
  var title = String(toplevel && toplevel.title ? toplevel.title : "").trim()
  return title || (candidates.length > 0 ? candidates[0] : "")
}

function pinMatchesWindow(ctx, isRelevant, pinId, toplevel) {
  if (!pinId || !toplevel || !isRelevant(toplevel)) return false
  var low = String(pinId).toLowerCase()
  if (low.indexOf("steam-app-") === 0) {
    var appMatch = low.match(/^steam-app-(\d+)$/)
    var winId = windowPinId(ctx, toplevel)
    if (low === winId) return true
    if (appMatch) {
      var appEntry = entryForAppId(ctx, appMatch[1])
      if (appEntry && appEntry.id && appEntry.id === winId) return true
    }
    return false
  }
  if (low.indexOf("steam-") === 0) return low === windowPinId(ctx, toplevel)
  // Terminal-child gate: a window running a resolved foreground child only
  // ever matches that child's pin — never the shared terminal/agent class.
  // This generalizes the old opencode collision fix to every TUI tool.
  var rec = cachedRecord(ctx, toplevel)
  if (rec && rec.childName && rec.entry && rec.entry.id) {
    return rec.entry.id.toLowerCase() === low
  }
  var entry = rec ? rec.entry : desktopEntry(ctx, toplevel)
  if (entry && entry.id && entry.id.toLowerCase() === low) return true
  if (entry && entry.name && entry.name.toLowerCase() === low) return true
  var winPin = windowPinId(ctx, toplevel)
  if (winPin && winPin.toLowerCase() === low) return true
  var candidates = windowIdentityCandidates(ctx, toplevel)
  for (var i = 0; i < candidates.length; i++) {
    if (!isGenericRunnerClass(candidates[i]) && candidates[i].toLowerCase() === low) return true
  }
  var isBottlesAppPin = low.indexOf("com.usebottles.bottles.app_") === 0
  if (isBottlesAppPin) return false
  var pinTokens = meaningfulTokens(pinId)
  if (pinTokens.length) {
    var shared = {}
    for (var wc = 0; wc < candidates.length; wc++) {
      if (isGenericRunnerClass(candidates[wc])) continue
      var winTokens = meaningfulTokens(candidates[wc])
      for (var wt = 0; wt < winTokens.length; wt++) {
        if (pinTokens.indexOf(winTokens[wt]) !== -1) shared[winTokens[wt]] = true
      }
    }
    var titleTokens = meaningfulTokens(String(toplevel.title || ""))
    for (var tl = 0; tl < titleTokens.length; tl++) {
      if (pinTokens.indexOf(titleTokens[tl]) !== -1) shared[titleTokens[tl]] = true
    }
    var sharedCount = 0
    for (var sk in shared) sharedCount++
    if (sharedCount >= 2) return true
  }
  return false
}

function prettyPinName(ctx, pinId) {
  var value = String(pinId || "")
  if (value === "steam") return "Steam"
  if (value === "steam-friends") return "Steam Friends"
  if (value === "steam-settings") return "Steam Settings"
  var steamMatch = value.match(/^steam-app-(\d+)$/)
  if (steamMatch) {
    var appEntry = entryForAppId(ctx, steamMatch[1])
    return appEntry && appEntry.name ? appEntry.name : "Steam App " + steamMatch[1]
  }
  value = value.replace(/__.*$/, "")
  var tokens = value.split(/[^A-Za-z0-9]+/).filter(function(t) { return t.length > 0 })
  if (tokens.length === 0) return value || ""
  var useful = tokens.filter(function(t) {
    return !/^(org|com|net|io|app|www|default)$/i.test(t)
  })
  var pick = useful.length > 0 ? useful[useful.length - 1] : tokens[tokens.length - 1]
  return pick.charAt(0).toUpperCase() + pick.slice(1)
}

function bumpIdentityGeneration(ctx) {
  ctx.identityGeneration = (ctx.identityGeneration || 0) + 1
  ctx.identityCache = {}
}
