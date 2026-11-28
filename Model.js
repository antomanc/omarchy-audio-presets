.pragma library

// Pure logic for Audio Presets: no QML, no processes, so it runs under node in
// tests/model.test.js as well as in the shell.
//
// A device is { index, name, description, available }. A preset is
// { name, icon, output, input }, where output and input are case-insensitive
// fragments of a device's name or description, so a preset keeps working when
// a USB or Bluetooth device comes back with a new id.

var MAX_PRESETS = 32
var MAX_DEVICES = 128
var MAX_TEXT = 160

var GLYPH = {
  presets: String.fromCodePoint(0xf066a),
  speaker: String.fromCodePoint(0xf04c3),
  headphones: String.fromCodePoint(0xf02cb),
  monitor: String.fromCodePoint(0xf0379),
  volume: String.fromCodePoint(0xf057e)
}

function clean(value) {
  if (value === undefined || value === null) return ""
  return String(value).replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, MAX_TEXT)
}

function norm(value) {
  return clean(value).toLowerCase()
}

function matches(device, pattern) {
  var p = norm(pattern)
  if (!p || !device) return false
  return norm(device.name).indexOf(p) >= 0 || norm(device.description).indexOf(p) >= 0
}

// Prefers a connected device, so a fragment that hits both a plugged-in and an
// unplugged port picks the one that can play.
function findDevice(list, pattern) {
  if (!Array.isArray(list) || !norm(pattern)) return null
  var fallback = null
  for (var i = 0; i < list.length; i++) {
    if (!matches(list[i], pattern)) continue
    if (list[i].available) return list[i]
    if (!fallback) fallback = list[i]
  }
  return fallback
}

function cleanDevices(raw) {
  var out = []
  if (!Array.isArray(raw)) return out
  for (var i = 0; i < raw.length && out.length < MAX_DEVICES; i++) {
    var d = raw[i]
    if (!d || typeof d !== "object") continue
    var index = Number(d.index)
    var name = clean(d.name)
    if (!name || !isFinite(index) || index < 0 || Math.floor(index) !== index) continue
    out.push({ index: index, name: name, description: clean(d.description) || name, available: d.available !== false })
  }
  return out
}

// Parses the helper's single JSON line. Anything malformed is an empty
// snapshot rather than an exception the widget would have to catch.
function parseDevices(text) {
  var empty = { sinks: [], sources: [], defaultSink: "", defaultSource: "" }
  var raw
  try { raw = JSON.parse(String(text || "")) } catch (e) { return empty }
  if (!raw || typeof raw !== "object") return empty
  return {
    sinks: cleanDevices(raw.sinks),
    sources: cleanDevices(raw.sources),
    defaultSink: clean(raw.defaultSink),
    defaultSource: clean(raw.defaultSource)
  }
}

function sanitizePresets(raw) {
  var out = []
  if (!Array.isArray(raw)) return out
  for (var i = 0; i < raw.length && out.length < MAX_PRESETS; i++) {
    var p = raw[i]
    if (!p || typeof p !== "object") continue
    var name = clean(p.name)
    var output = clean(p.output)
    if (!name || !output) continue
    out.push({ name: name, icon: clean(p.icon).slice(0, 8), output: output, input: clean(p.input), shortcut: normalizeShortcut(p.shortcut) })
  }
  return out
}

// The monitor's own name in brackets is what people call an HDMI output; for
// the rest the trailing "Analog Stereo" style suffix is noise.
function friendlyName(description) {
  var d = clean(description)
  var bracket = d.match(/\[([^\]]+)\]\s*$/)
  if (bracket) return bracket[1]
  return d.replace(/\s+(Analog|Digital)\s+(Stereo|Mono|Surround[^()]*)(\s*\([^)]*\))?$/i, "")
          .replace(/\s+(Mono|Stereo)$/i, "") || d
}

function guessIcon(device) {
  var text = norm(device ? device.name + " " + device.description : "")
  if (/headphone|headset|bluez|earbud|airpods/.test(text)) return GLYPH.headphones
  if (/hdmi|displayport|\bdp\b/.test(text)) return GLYPH.monitor
  return GLYPH.speaker
}

function iconFor(preset, devices) {
  if (preset && preset.icon) return preset.icon
  var dev = devices ? findDevice(devices.sinks, preset ? preset.output : "") : null
  return dev ? guessIcon(dev) : GLYPH.volume
}

// With nothing configured, every connected output is a preset of its own, so
// the widget is useful before the user has written a line of JSON.
function autoPresets(devices) {
  var out = []
  var sinks = devices ? devices.sinks : []
  for (var i = 0; i < sinks.length && out.length < MAX_PRESETS; i++) {
    if (!sinks[i].available) continue
    out.push({ name: friendlyName(sinks[i].description), icon: "", output: sinks[i].name, input: "", auto: true })
  }
  return out
}

function effectivePresets(configured, devices) {
  var list = sanitizePresets(configured)
  return list.length > 0 ? list : autoPresets(devices)
}

function isAvailable(preset, devices) {
  var dev = devices ? findDevice(devices.sinks, preset.output) : null
  return !!dev && dev.available
}

function deviceByName(list, name) {
  for (var i = 0; i < (list || []).length; i++)
    if (list[i].name === name) return list[i]
  return name ? { name: name, description: "" } : null
}

// The preset whose output (and input, when it names one) is what PipeWire is
// using now; failing that, the first whose output alone matches.
function activeIndex(presets, devices) {
  if (!devices || !presets || presets.length === 0) return -1
  var sink = deviceByName(devices.sinks, devices.defaultSink)
  var source = deviceByName(devices.sources, devices.defaultSource)
  if (!sink) return -1
  var outputOnly = -1
  for (var i = 0; i < presets.length; i++) {
    if (!matches(sink, presets[i].output)) continue
    if (!presets[i].input || matches(source, presets[i].input)) return i
    if (outputOnly < 0) outputOnly = i
  }
  return outputOnly
}

// Next preset in `step` direction whose output is connected, wrapping round.
function nextIndex(presets, devices, current, step) {
  var n = presets ? presets.length : 0
  if (n === 0) return -1
  var dir = step < 0 ? -1 : 1
  var start = current >= 0 && current < n ? current : (dir > 0 ? -1 : 0)
  for (var k = 1; k <= n; k++) {
    var i = ((start + dir * k) % n + n) % n
    if (isAvailable(presets[i], devices)) return i
  }
  return -1
}

function indexByName(presets, name) {
  var wanted = norm(name)
  if (!wanted) return -1
  for (var i = 0; i < (presets || []).length; i++)
    if (norm(presets[i].name) === wanted) return i
  return -1
}

// What applying a preset means in devices: the resolved sink, and the source
// when the preset names one. A missing output makes the whole plan null.
function plan(preset, devices) {
  if (!preset || !devices) return null
  var sink = findDevice(devices.sinks, preset.output)
  if (!sink || !sink.available) return null
  var source = preset.input ? findDevice(devices.sources, preset.input) : null
  return { sink: sink, source: source && source.available ? source : null }
}

// A preset for whatever is selected now, keyed on descriptions because those
// are what a person reads back when editing shell.json.
function presetFromCurrent(devices, existing) {
  if (!devices) return null
  var sink = deviceByName(devices.sinks, devices.defaultSink)
  if (!sink || !sink.description) return null
  var source = deviceByName(devices.sources, devices.defaultSource)
  var base = friendlyName(sink.description)
  var name = base
  for (var n = 2; indexByName(existing, name) >= 0; n++) name = base + " " + n
  return {
    name: name,
    icon: guessIcon(sink),
    output: sink.description,
    input: source && source.description ? source.description : ""
  }
}

function plainPresets(list) {
  var out = []
  for (var i = 0; i < (list || []).length; i++) {
    var p = { name: list[i].name, icon: list[i].icon, output: list[i].output }
    if (list[i].input) p.input = list[i].input
    if (normalizeShortcut(list[i].shortcut)) p.shortcut = normalizeShortcut(list[i].shortcut)
    if (!p.icon) delete p.icon
    out.push(p)
  }
  return out
}

// The bar label: the preset's name, cut to `max` characters on a word
// boundary when one is close, with an ellipsis.
function barLabel(name, max) {
  var n = clean(name)
  var limit = max > 1 ? max : 12
  if (n.length <= limit) return n
  var cut = n.slice(0, limit - 1)
  var space = cut.lastIndexOf(" ")
  if (space >= limit - 5) cut = cut.slice(0, space)
  return cut.replace(/[\s·,.-]+$/, "") + "…"
}

// ---- Editing ---------------------------------------------------------------

// The icons the editor offers, in the order it shows them.
var MIC = String.fromCodePoint(0xf036c)

var ICON_CHOICES = [0xf04c3, 0xf02cb, 0xf02ce, 0xf0379, 0xf0502, 0xf0322, 0xf0297, 0xf109c, 0xf010b]
  .map(function(c) { return String.fromCodePoint(c) })

// Dropdown options for one side of a preset. Each value is the device's
// description; the preset's own pattern stays selected (and listed as not
// connected) when nothing matches it now, so opening the editor while a
// device is unplugged never rewrites the preset behind the user's back.
function deviceOptions(list, pattern, noneLabel, missingLabel) {
  var out = []
  if (noneLabel !== undefined) out.push({ value: "", label: noneLabel })
  var seen = {}
  for (var i = 0; i < (list || []).length; i++) {
    var d = list[i]
    if (!d.available || seen[d.description]) continue
    seen[d.description] = true
    out.push({ value: d.description, label: friendlyName(d.description) })
  }
  var p = clean(pattern)
  if (p && !selectedOption(out, list, p)) out.push({ value: p, label: missingLabel.arg ? missingLabel.arg(p) : missingLabel + " " + p })
  return out
}

// Which option a stored pattern corresponds to: itself when listed, else the
// connected device it matches.
function selectedOption(options, list, pattern) {
  var p = clean(pattern)
  if (!p) return ""
  for (var i = 0; i < options.length; i++) if (options[i].value === p) return p
  var dev = findDevice(list, p)
  if (dev && dev.available) {
    for (var j = 0; j < options.length; j++) if (options[j].value === dev.description) return dev.description
  }
  return ""
}

function validateDraft(draft, presets, editingIndex) {
  var name = clean(draft ? draft.name : "")
  if (!name) return "nameMissing"
  if (!clean(draft.output)) return "outputMissing"
  var other = indexByName(presets, name)
  if (other >= 0 && other !== editingIndex) return "nameTaken"
  return ""
}

function copyList(list) {
  return plainPresets(sanitizePresets(list))
}

function upsertPreset(list, index, draft) {
  var out = copyList(list)
  var p = plainPresets(sanitizePresets([draft]))[0]
  if (!p) return out
  if (index >= 0 && index < out.length) out[index] = p
  else out.push(p)
  return out
}

function removePreset(list, index) {
  var out = copyList(list)
  if (index >= 0 && index < out.length) out.splice(index, 1)
  return out
}

function movePreset(list, index, dir) {
  var out = copyList(list)
  var to = index + (dir < 0 ? -1 : 1)
  if (index < 0 || index >= out.length || to < 0 || to >= out.length) return out
  var item = out.splice(index, 1)[0]
  out.splice(to, 0, item)
  return out
}

// A one-line summary of what a preset selects, for its row in the list.
// The microphone part reads "<output> · <mic glyph> <input>", or just the
// glyph when the input is the same device as the output (a headset).
function summary(preset, devices, disconnected) {
  var sink = devices ? findDevice(devices.sinks, preset.output) : null
  if (!sink || !sink.available) return disconnected
  var text = friendlyName(sink.description)
  if (preset.input) {
    var src = findDevice(devices.sources, preset.input)
    var mic = src && src.available ? friendlyName(src.description) : clean(preset.input)
    text += mic === text ? "  " + MIC : "  ·  " + MIC + " " + mic
  }
  return text
}

// ---- Shortcuts -------------------------------------------------------------
//
// A shortcut is a Hyprland key spec such as "SUPER + CTRL + code:10". The
// panel records it from a key press, and the plugin binds it at runtime with
// `hyprctl eval`, so nothing is written to the user's Hyprland config.

var QT = {
  shift: 0x02000000, ctrl: 0x04000000, alt: 0x08000000, meta: 0x10000000,
  F1: 0x01000030, F35: 0x01000052
}

var MODIFIER_KEYS = [0x01000020, 0x01000021, 0x01000022, 0x01000023, 0x01000053, 0x01000054, 0x01001103, 0x01000024]

var NAMED_KEYS = {
  0x20: "space", 0x01000004: "Return", 0x01000005: "Return", 0x01000001: "Tab",
  0x01000003: "BackSpace", 0x01000007: "Delete", 0x01000006: "Insert",
  0x01000010: "Home", 0x01000011: "End", 0x01000016: "Prior", 0x01000017: "Next",
  0x01000012: "Left", 0x01000013: "Up", 0x01000014: "Right", 0x01000015: "Down",
  0x01000061: "Print", 0x01000000: "Escape"
}

var MEDIA_KEYS = {
  0x01000071: "XF86AudioMute", 0x01000072: "XF86AudioRaiseVolume", 0x01000070: "XF86AudioLowerVolume",
  0x01000080: "XF86AudioPlay", 0x01000085: "XF86AudioPlay", 0x01000083: "XF86AudioNext",
  0x01000082: "XF86AudioPrev", 0x01000081: "XF86AudioStop", 0x010000e2: "XF86AudioMicMute"
}

// Keys whose symbol changes with Shift or layout are bound by keycode, the way
// Omarchy binds its number row, and shown with their US label.
var CODE_LABELS = {
  10: "1", 11: "2", 12: "3", 13: "4", 14: "5", 15: "6", 16: "7", 17: "8", 18: "9", 19: "0",
  20: "-", 21: "=", 34: "[", 35: "]", 47: ";", 48: "'", 49: "`", 51: "\\", 59: ",", 60: ".", 61: "/"
}

var MOD_ORDER = ["SUPER", "CTRL", "ALT", "SHIFT"]
var MOD_BITS = { SHIFT: 1, CTRL: 4, ALT: 8, SUPER: 64 }
var MOD_LABELS = { SUPER: "Super", CTRL: "Ctrl", ALT: "Alt", SHIFT: "Shift" }

// Turns a Qt key event ({ key, modifiers, scanCode }) into a key spec.
// Returns { spec } for a usable combination, { pending: true } while only
// modifiers are down, or { error } naming why it can't be a shortcut.
function shortcutFromEvent(ev) {
  var key = Number(ev.key) || 0
  var mods = Number(ev.modifiers) || 0
  var scan = Number(ev.scanCode) || 0
  if (MODIFIER_KEYS.indexOf(key) >= 0) return { pending: true }

  var name = ""
  if (CODE_LABELS[scan] !== undefined) name = "code:" + scan
  else if (key >= 0x41 && key <= 0x5a) name = String.fromCharCode(key)
  else if (key >= QT.F1 && key <= QT.F35) name = "F" + (key - QT.F1 + 1)
  else if (MEDIA_KEYS[key]) name = MEDIA_KEYS[key]
  else if (NAMED_KEYS[key]) name = NAMED_KEYS[key]
  if (!name) return { error: "unsupportedKey" }

  var parts = []
  if (mods & QT.meta) parts.push("SUPER")
  if (mods & QT.ctrl) parts.push("CTRL")
  if (mods & QT.alt) parts.push("ALT")
  if (mods & QT.shift) parts.push("SHIFT")
  var standalone = /^F\d+$/.test(name) || name.indexOf("XF86") === 0
  var hasRealModifier = parts.some(function(p) { return p !== "SHIFT" })
  if (!standalone && !hasRealModifier) return { error: "needsModifier" }
  parts.push(name)
  return { spec: parts.join(" + ") }
}

function isValidShortcut(spec) {
  var s = clean(spec)
  if (!s || s.length > 64) return false
  var tokens = s.split(" + ")
  var key = tokens.pop()
  for (var i = 0; i < tokens.length; i++) if (MOD_ORDER.indexOf(tokens[i]) < 0) return false
  if (/^code:(\d+)$/.test(key)) return CODE_LABELS[Number(key.slice(5))] !== undefined
  return /^(?:[A-Z]|F\d{1,2}|XF86[A-Za-z]+|space|Return|Tab|BackSpace|Delete|Insert|Home|End|Prior|Next|Left|Up|Right|Down|Print|Escape)$/.test(key)
}

function normalizeShortcut(spec) {
  return isValidShortcut(spec) ? clean(spec) : ""
}

// Keycap labels for display: ["Super", "Ctrl", "1"].
function shortcutKeys(spec) {
  if (!isValidShortcut(spec)) return []
  return clean(spec).split(" + ").map(function(t) {
    if (MOD_LABELS[t]) return MOD_LABELS[t]
    var code = t.match(/^code:(\d+)$/)
    if (code) return CODE_LABELS[Number(code[1])]
    if (t === "Prior") return "PgUp"
    if (t === "Next") return "PgDn"
    if (t === "space") return "Space"
    if (t.indexOf("XF86Audio") === 0) return t.slice(9)
    return t
  })
}

function shortcutLabel(spec) {
  return shortcutKeys(spec).join(" + ")
}

// { modmask, key, keycode } the way `hyprctl binds -j` reports a bind.
function shortcutSignature(spec) {
  if (!isValidShortcut(spec)) return null
  var tokens = clean(spec).split(" + ")
  var key = tokens.pop()
  var mask = 0
  for (var i = 0; i < tokens.length; i++) mask |= MOD_BITS[tokens[i]]
  var code = key.match(/^code:(\d+)$/)
  return { modmask: mask, key: code ? "" : key, keycode: code ? Number(code[1]) : 0 }
}

function sameKey(a, b) {
  if (!a || !b || a.modmask !== b.modmask) return false
  if (a.keycode || b.keycode) return a.keycode === b.keycode
  return String(a.key).toLowerCase() === String(b.key).toLowerCase()
}

// The description of a bind in the global submap that already uses `spec`,
// skipping the plugin's own binds; "" when the combination is free.
function conflictFor(spec, hyprBinds, ownSpecs) {
  var sig = shortcutSignature(spec)
  if (!sig || !Array.isArray(hyprBinds)) return ""
  var own = (ownSpecs || []).map(shortcutSignature)
  for (var i = 0; i < hyprBinds.length; i++) {
    var b = hyprBinds[i]
    if (!b || (b.submap || "") !== "") continue
    var other = { modmask: Number(b.modmask) || 0, key: String(b.key || ""), keycode: Number(b.keycode) || 0 }
    if (!sameKey(sig, other)) continue
    if (own.some(function(o) { return sameKey(o, other) })) continue
    return clean(b.description) || shortcutLabel(spec)
  }
  return ""
}

// The shortcuts the settings ask for, in the order they should be bound:
// { spec, description, command } with every spec valid and none repeated.
function desiredBindings(presets, globals, labels) {
  var out = []
  var seen = {}
  function add(spec, description, command) {
    var s = normalizeShortcut(spec)
    if (!s || seen[s]) return
    seen[s] = true
    out.push({ spec: s, description: description, command: command })
  }
  var g = globals || {}
  var base = "omarchy-shell antomanc.audio-presets "
  add(g.next, labels.next, base + "next")
  add(g.previous, labels.previous, base + "previous")
  add(g.panel, labels.panel, base + "toggle")
  for (var i = 0; i < (presets || []).length; i++)
    add(presets[i].shortcut, labels.preset.replace("%1", presets[i].name), base + "slot " + (i + 1))
  return out
}

function isOwnDescription(description, labels) {
  var d = clean(description)
  if (!d || !labels) return false
  if (d === labels.next || d === labels.previous || d === labels.panel) return true
  var cut = String(labels.preset).indexOf("%1")
  var prefix = cut >= 0 ? String(labels.preset).slice(0, cut) : String(labels.preset)
  return prefix.length > 0 && d.indexOf(prefix) === 0
}

// The key spec of a bind as `hyprctl binds -j` reports it.
function specFromBind(b) {
  if (!b) return ""
  var mask = Number(b.modmask) || 0
  var parts = MOD_ORDER.filter(function(m) { return mask & MOD_BITS[m] })
  var key = Number(b.keycode) ? "code:" + Number(b.keycode) : String(b.key || "")
  parts.push(key)
  return normalizeShortcut(parts.join(" + "))
}

// Binds in the global submap that this plugin made, recognised by their
// descriptions: what a previous run of the shell left behind.
function ownBindSpecs(hyprBinds, labels) {
  var out = []
  for (var i = 0; i < (hyprBinds || []).length; i++) {
    var b = hyprBinds[i]
    if (!b || (b.submap || "") !== "" || !isOwnDescription(b.description, labels)) continue
    var spec = specFromBind(b)
    if (spec && out.indexOf(spec) < 0) out.push(spec)
  }
  return out
}

function luaString(text) {
  return '"' + clean(text).replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"'
}

// One Lua chunk for `hyprctl eval` that drops the plugin's previous binds and
// adds the current ones. Specs and commands are validated or fixed text; the
// descriptions, which carry preset names, are escaped as Lua strings.
function bindScript(previousSpecs, bindings) {
  var lines = []
  for (var i = 0; i < (previousSpecs || []).length; i++) {
    var old = normalizeShortcut(previousSpecs[i])
    if (old) lines.push("hl.unbind(" + luaString(old) + ")")
  }
  for (var j = 0; j < (bindings || []).length; j++) {
    var b = bindings[j]
    if (!isValidShortcut(b.spec) || !/^omarchy-shell antomanc\.audio-presets (next|previous|toggle|slot \d{1,2})$/.test(b.command)) continue
    lines.push("hl.bind(" + luaString(b.spec) + ", hl.dsp.exec_cmd(" + luaString(b.command) + "), { description = " + luaString(b.description) + " })")
  }
  return lines.join("\n")
}

if (typeof module !== "undefined") module.exports = {
  shortcutFromEvent: shortcutFromEvent, isValidShortcut: isValidShortcut, shortcutKeys: shortcutKeys,
  shortcutLabel: shortcutLabel, shortcutSignature: shortcutSignature, conflictFor: conflictFor,
  desiredBindings: desiredBindings, bindScript: bindScript, normalizeShortcut: normalizeShortcut,
  ownBindSpecs: ownBindSpecs, specFromBind: specFromBind,
  ICON_CHOICES: ICON_CHOICES, deviceOptions: deviceOptions, selectedOption: selectedOption,
  validateDraft: validateDraft, upsertPreset: upsertPreset, removePreset: removePreset,
  movePreset: movePreset, summary: summary, barLabel: barLabel,
  matches: matches, findDevice: findDevice, parseDevices: parseDevices,
  sanitizePresets: sanitizePresets, friendlyName: friendlyName, guessIcon: guessIcon,
  iconFor: iconFor, autoPresets: autoPresets, effectivePresets: effectivePresets,
  isAvailable: isAvailable, activeIndex: activeIndex, nextIndex: nextIndex,
  indexByName: indexByName, plan: plan, presetFromCurrent: presetFromCurrent,
  plainPresets: plainPresets, GLYPH: GLYPH
}
