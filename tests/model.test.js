// node tests/model.test.js — exercises Model.js without the shell.
const fs = require("fs"), path = require("path"), vm = require("vm"), assert = require("assert")
const src = fs.readFileSync(path.join(__dirname, "..", "Model.js"), "utf8").replace(/^\.pragma library\s*$/m, "")
const ctx = { module: { exports: {} } }
vm.runInNewContext(src, ctx)
const M = ctx.module.exports

const devices = M.parseDevices(JSON.stringify({
  sinks: [
    { index: 58, name: "alsa_output.hdmi-extra1", description: "Navi 48 HDMI/DP Audio Controller Digital Stereo (HDMI 2) [ITMF27T241QHD]", available: true },
    { index: 59, name: "alsa_output.hdmi", description: "Radeon Digital Stereo (HDMI) [VG248]", available: false },
    { index: 60, name: "alsa_output.usb-Apple_DWH5.analog-stereo", description: "USB-C to 3.5mm Headphone Jack Adapter Analog Stereo", available: true }
  ],
  sources: [{ index: 61, name: "alsa_input.usb-Apple_DWH5.mono-fallback", description: "USB-C to 3.5mm Headphone Jack Adapter Mono", available: true }],
  defaultSink: "alsa_output.hdmi-extra1",
  defaultSource: "alsa_input.usb-Apple_DWH5.mono-fallback"
}))

const presets = M.sanitizePresets([
  { name: "Cuffie", output: "usb-c", input: "USB-C" },
  { name: "VG248", output: "vg248" },
  { name: "Monitor", icon: "M", output: "ITMF27" },
  { name: "", output: "x" }, { name: "no output" }, null, "junk"
])
assert.strictEqual(presets.length, 3)

// active and cycling
assert.strictEqual(M.activeIndex(presets, devices), 2)
assert.strictEqual(M.nextIndex(presets, devices, 2, 1), 0)
assert.strictEqual(M.nextIndex(presets, devices, 0, 1), 2, "skips the unplugged VG248")
assert.strictEqual(M.nextIndex(presets, devices, 0, -1), 2)
assert.strictEqual(M.nextIndex(presets, devices, -1, 1), 0)
assert.strictEqual(M.nextIndex([], devices, -1, 1), -1)

// plan
const p = M.plan(presets[0], devices)
assert.strictEqual(p.sink.index, 60); assert.strictEqual(p.source.index, 61)
assert.strictEqual(M.plan(presets[1], devices), null)
assert.strictEqual(M.indexByName(presets, "cuffie"), 0)

// auto presets and names
const auto = M.effectivePresets([], devices)
assert.strictEqual(JSON.stringify(auto.map(a => a.name)), JSON.stringify(["ITMF27T241QHD", "USB-C to 3.5mm Headphone Jack Adapter"]))
const saved = M.presetFromCurrent(devices, [{ name: "ITMF27T241QHD" }])
assert.strictEqual(saved.name, "ITMF27T241QHD 2")
assert.strictEqual(saved.input, "USB-C to 3.5mm Headphone Jack Adapter Mono")

// untrusted input stays bounded and inert
assert.deepStrictEqual(JSON.parse(JSON.stringify(M.parseDevices("not json"))), { sinks: [], sources: [], defaultSink: "", defaultSource: "" })
const nasty = M.sanitizePresets([{ name: "<img src=x>\u0000" + "a".repeat(500), output: "o" }])[0]
assert.ok(nasty.name.length <= 160 && nasty.name.indexOf("\u0000") < 0)
assert.strictEqual(M.parseDevices(JSON.stringify({ sinks: [{ index: -1, name: "x" }, { index: 1.5, name: "y" }] })).sinks.length, 0)

// editing
const J = x => JSON.stringify(x)
const outs = M.deviceOptions(devices.sinks, "vg248", undefined, "Not connected: %1")
assert.strictEqual(J(outs.map(o => o.label)), J(["ITMF27T241QHD", "USB-C to 3.5mm Headphone Jack Adapter", "Not connected: %1 vg248"]))
assert.strictEqual(M.selectedOption(outs, devices.sinks, "usb-c"), "USB-C to 3.5mm Headphone Jack Adapter Analog Stereo", "a fragment selects the device it matches")
assert.strictEqual(M.selectedOption(outs, devices.sinks, "vg248"), "vg248", "an unplugged pattern stays selected")
const ins = M.deviceOptions(devices.sources, "", "Don't change", "x")
assert.strictEqual(ins[0].value, ""); assert.strictEqual(ins.length, 2)

assert.strictEqual(M.validateDraft({ name: " ", output: "a" }, presets, -1), "nameMissing")
assert.strictEqual(M.validateDraft({ name: "x", output: "" }, presets, -1), "outputMissing")
assert.strictEqual(M.validateDraft({ name: "cuffie", output: "a" }, presets, -1), "nameTaken")
assert.strictEqual(M.validateDraft({ name: "cuffie", output: "a" }, presets, 0), "")

const added = M.upsertPreset(presets, -1, { name: "New", icon: "", output: "o", input: "" })
assert.strictEqual(J(added[3]), J({ name: "New", output: "o" }))
assert.strictEqual(M.upsertPreset(presets, 1, { name: "Renamed", output: "vg" })[1].name, "Renamed")
assert.strictEqual(J(M.movePreset(presets, 2, -1).map(p => p.name)), J(["Cuffie", "Monitor", "VG248"]))
assert.strictEqual(J(M.movePreset(presets, 0, -1).map(p => p.name)), J(["Cuffie", "VG248", "Monitor"]))
assert.strictEqual(J(M.removePreset(presets, 0).map(p => p.name)), J(["VG248", "Monitor"]))
assert.strictEqual(presets.length, 3, "edits never mutate the input")
const MIC = String.fromCodePoint(0xf036c)
assert.strictEqual(M.summary(presets[0], devices, "off"), "USB-C to 3.5mm Headphone Jack Adapter  " + MIC, "a headset shows one name")
assert.strictEqual(M.summary({ name: "x", output: "ITMF27", input: "usb" }, devices, "off"), "ITMF27T241QHD  ·  " + MIC + " USB-C to 3.5mm Headphone Jack Adapter")
assert.strictEqual(M.summary(presets[1], devices, "off"), "off")

// bar label
assert.strictEqual(M.barLabel("Cuffie", 12), "Cuffie")
assert.strictEqual(M.barLabel("USB-C to 3.5mm Headphone Jack Adapter", 12), "USB-C to…")
assert.strictEqual(M.barLabel("Supercalifragilistic", 12), "Supercalifr…")

// shortcuts
const META = 0x10000000, CTRL = 0x04000000, ALT = 0x08000000, SHIFT = 0x02000000
assert.strictEqual(M.shortcutFromEvent({ key: 0x31, modifiers: META | CTRL, scanCode: 10 }).spec, "SUPER + CTRL + code:10")
assert.strictEqual(M.shortcutFromEvent({ key: 0x21, modifiers: META | SHIFT, scanCode: 10 }).spec, "SUPER + SHIFT + code:10", "shifted digits bind by keycode")
assert.strictEqual(M.shortcutFromEvent({ key: 0x41, modifiers: META | ALT, scanCode: 38 }).spec, "SUPER + ALT + A")
assert.strictEqual(M.shortcutFromEvent({ key: 0x01000033, modifiers: 0, scanCode: 70 }).spec, "F4", "F-keys work alone")
assert.strictEqual(M.shortcutFromEvent({ key: 0x01000071, modifiers: SHIFT, scanCode: 121 }).spec, "SHIFT + XF86AudioMute")
assert.strictEqual(M.shortcutFromEvent({ key: 0x41, modifiers: SHIFT, scanCode: 38 }).error, "needsModifier")
assert.strictEqual(M.shortcutFromEvent({ key: 0x01000021, modifiers: CTRL, scanCode: 37 }).pending, true)
assert.strictEqual(M.shortcutFromEvent({ key: 0xe9, modifiers: META, scanCode: 200 }).error, "unsupportedKey")

assert.ok(M.isValidShortcut("SUPER + CTRL + code:10"))
assert.ok(!M.isValidShortcut("SUPER + CTRL + code:99"))
assert.ok(!M.isValidShortcut('SUPER + A") os.execute("x'), "nothing Lua-shaped gets through")
assert.ok(!M.isValidShortcut("HYPER + A"))
assert.strictEqual(M.shortcutLabel("SUPER + CTRL + code:10"), "Super + Ctrl + 1")
assert.strictEqual(M.shortcutLabel("SHIFT + XF86AudioMute"), "Shift + Mute")

const binds = [
  { modmask: 68, key: "", keycode: 10, submap: "", description: "Bar panel 1" },
  { modmask: 68, key: "A", keycode: 0, submap: "", description: "Audio" },
  { modmask: 76, key: "", keycode: 10, submap: "", description: "Audio preset: Cuffie" },
  { modmask: 64, key: "Escape", keycode: 0, submap: "audio-presets-record", description: "x" }
]
assert.strictEqual(M.conflictFor("SUPER + CTRL + code:10", binds, []), "Bar panel 1")
assert.strictEqual(M.conflictFor("SUPER + CTRL + a", binds, []), "")
assert.strictEqual(M.conflictFor("SUPER + CTRL + A", binds, []), "Audio")
assert.strictEqual(M.conflictFor("SUPER + CTRL + ALT + code:10", binds, ["SUPER + CTRL + ALT + code:10"]), "", "own binds are not conflicts")
assert.strictEqual(M.conflictFor("SUPER + Escape", binds, []), "", "other submaps don't count")

const withKeys = M.sanitizePresets([{ name: "Cuffie", output: "usb", shortcut: "SUPER + CTRL + ALT + code:10" }, { name: "Bad", output: "x", shortcut: "rm -rf" }])
assert.strictEqual(withKeys[1].shortcut, "")
const wanted = M.desiredBindings(withKeys, { next: "SUPER + CTRL + ALT + A", panel: "SUPER + CTRL + ALT + A" },
  { next: "Next audio preset", previous: "Prev", panel: "Panel", preset: "Audio preset: %1" })
assert.strictEqual(J(wanted.map(w => w.spec)), J(["SUPER + CTRL + ALT + A", "SUPER + CTRL + ALT + code:10"]), "duplicates bind once")
assert.strictEqual(wanted[1].command, "omarchy-shell antomanc.audio-presets slot 1")
const lua = M.bindScript(["SUPER + F9", "junk"], [{ spec: "SUPER + F1", command: "omarchy-shell antomanc.audio-presets next", description: 'Say "hi" \\ there' }, { spec: "SUPER + F2", command: "rm -rf /", description: "x" }])
assert.strictEqual(lua, 'hl.unbind("SUPER + F9")\nhl.bind("SUPER + F1", hl.dsp.exec_cmd("omarchy-shell antomanc.audio-presets next"), { description = "Say \\"hi\\" \\\\ there" })')

// leftovers from a previous shell run
const labels = { next: "Next audio preset", previous: "Previous audio preset", panel: "Audio presets panel", preset: "Audio preset: %1" }
const left = [
  { modmask: 76, key: "", keycode: 10, submap: "", description: "Audio preset: Cuffie" },
  { modmask: 76, key: "A", keycode: 0, submap: "", description: "Next audio preset" },
  { modmask: 68, key: "A", keycode: 0, submap: "", description: "Audio" }
]
assert.strictEqual(J(M.ownBindSpecs(left, labels)), J(["SUPER + CTRL + ALT + code:10", "SUPER + CTRL + ALT + A"]))
assert.strictEqual(M.specFromBind({ modmask: 1, key: "XF86AudioMute", keycode: 0 }), "SHIFT + XF86AudioMute")

console.log("model tests passed")
