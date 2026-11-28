import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.Pipewire
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Audio Presets: the active preset's name in the bar, and a panel that lists,
// applies and edits presets. A preset is an output plus, optionally, a
// microphone; switching to it moves both at once.
//
// Bar label: left click opens the panel, right click goes to the next
// connected preset, middle click to the previous one.
//
// Shortcuts are recorded in the panel and bound in Hyprland at runtime with
// `hyprctl eval`, so the user's Hyprland config is never edited. They are
// bound again after every Hyprland config reload, and dropped when the
// widget goes away.
//
// IPC:
//   omarchy-shell antomanc.audio-presets next | previous
//   omarchy-shell antomanc.audio-presets slot <1-based position>
//   omarchy-shell antomanc.audio-presets apply "<preset name>"
//   omarchy-shell antomanc.audio-presets create | edit <position>
//   omarchy-shell antomanc.audio-presets current | list | open | close | toggle
//
// Settings live in this widget's entry in shell.json and are written by the
// panel: `presets`, `shortcuts` ({ next, previous, panel }) and
// `replacedShortcuts` (combinations the user chose to take over from another
// bind). With no presets saved, every connected output stands in as one.
Panel {
  id: root
  moduleName: "antomanc.audio-presets"
  ipcTarget: "antomanc.audio-presets"
  manageIpc: false

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // ---- Devices and presets --------------------------------------------------

  // Latest snapshot from devices.sh; read again when the default output or
  // input moves, when the panel opens, and before every keyboard switch.
  property var devices: ({ sinks: [], sources: [], defaultSink: "", defaultSource: "" })
  property bool loaded: false

  readonly property var configuredPresets: Model.sanitizePresets(root.setting("presets", []))
  readonly property bool usingAutoPresets: configuredPresets.length === 0
  readonly property var presets: Model.effectivePresets(root.setting("presets", []), devices)
  readonly property int activeIndex: Model.activeIndex(presets, devices)
  readonly property var activePreset: activeIndex >= 0 ? presets[activeIndex] : null

  readonly property var globalShortcuts: {
    var g = root.setting("shortcuts", {}) || {}
    return {
      next: Model.normalizeShortcut(g.next),
      previous: Model.normalizeShortcut(g.previous),
      panel: Model.normalizeShortcut(g.panel)
    }
  }
  readonly property var replacedShortcuts: {
    var list = root.setting("replacedShortcuts", [])
    return Array.isArray(list) ? list.map(Model.normalizeShortcut).filter(function(s) { return s !== "" }) : []
  }

  readonly property string helperPath: {
    var url = String(Qt.resolvedUrl("devices.sh"))
    return decodeURIComponent(url.indexOf("file://") === 0 ? url.slice(7) : url)
  }

  property bool refreshAgain: false
  function refresh() {
    if (devicesProc.running) { refreshAgain = true; return }
    devicesProc.running = true
  }

  // An action waiting for a fresh device list: { kind: "step", step },
  // { kind: "slot", index } or { kind: "apply", name }.
  property var pending: null
  function request(action) {
    pending = action
    refresh()
  }

  function runPending() {
    var action = pending
    pending = null
    if (!action) return
    if (action.kind === "step") {
      var next = Model.nextIndex(presets, devices, activeIndex, action.step)
      if (next < 0) osd(strings.t("osd.nothingConnected"))
      else applyIndex(next)
    } else if (action.kind === "slot") {
      if (!(action.index >= 0 && action.index < presets.length)) osd(strings.t("osd.noSlot").arg(action.index + 1))
      else applyIndex(action.index)
    } else if (action.kind === "apply") {
      var i = Model.indexByName(presets, action.name)
      if (i < 0) osd(strings.t("osd.unknownPreset").arg(action.name))
      else applyIndex(i)
    }
  }

  function osd(message) {
    Quickshell.execDetached(["omarchy-osd", "-i", "volume-high", "-m", String(message)])
  }

  function applyIndex(i) {
    var preset = presets[i]
    var steps = Model.plan(preset, devices)
    if (!steps) {
      osd(strings.t("osd.notConnected").arg(preset ? preset.name : ""))
      return
    }
    if (steps.sink.name !== devices.defaultSink)
      Quickshell.execDetached(["omarchy-audio-output-set-default", String(steps.sink.index), steps.sink.name])
    if (steps.source && steps.source.name !== devices.defaultSource)
      Quickshell.execDetached(["omarchy-audio-input-set-default", String(steps.source.index), steps.source.name])
    // The open panel shows the switch itself; the OSD is for keyboard and
    // right-click switches, which have nothing else on screen.
    if (preset.input && !steps.source) osd(strings.t("osd.noInput").arg(preset.name))
    else if (!root.opened) osd(preset.name)
    settleTimer.restart()
  }

  // Writes the given keys into this widget's shell.json entry. A combination
  // the user had taken over from another bind and no longer uses is dropped
  // from `replacedShortcuts`, and Hyprland reloads its config so the bind it
  // displaced comes back.
  function writeSettings(patch) {
    var entry = { id: root.moduleName }
    for (var key in root.settings) if (key !== "id") entry[key] = root.settings[key]
    for (var k in patch) entry[k] = patch[k]

    var inUse = Model.desiredBindings(Model.sanitizePresets(entry.presets || []), entry.shortcuts || {}, bindLabels)
      .map(function(b) { return b.spec })
    var before = (entry.replacedShortcuts || []).map(Model.normalizeShortcut)
    var after = before.filter(function(s) { return s && inUse.indexOf(s) >= 0 })
    entry.replacedShortcuts = after
    var released = before.some(function(s) { return s && after.indexOf(s) < 0 })

    root.settings = entry
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, entry)
    if (released) Quickshell.execDetached(["hyprctl", "reload"])
  }

  // ---- Panel state ----------------------------------------------------------

  property string view: "list"           // "list" | "edit" | "shortcuts"
  property bool cursorActive: false
  property int cursorIndex: 0
  property int armedDelete: -1           // row waiting for a second delete press

  // The editor's working copy. editingIndex is the saved preset being edited,
  // or -1 for a new one (auto presets are always new).
  property var draft: ({ name: "", icon: "", output: "", input: "", shortcut: "", replaceShortcut: false })
  property int editingIndex: -1
  property string draftError: ""
  property bool editorDeleteArmed: false
  // Bumped on every openEditor so the fields reload even when the editor was
  // already on screen (a second IPC `edit`).
  property int editorGeneration: 0

  onOpenedChanged: {
    stopRecording()
    if (opened) {
      if (!pendingOpen) view = "list"
      armedDelete = -1
      cursorActive = false
      cursorIndex = Math.max(0, activeIndex)
      refresh()
    }
  }
  onViewChanged: stopRecording()

  // Opens the panel and then runs `then` once the device list is fresh, so an
  // editor opened from IPC starts from the devices connected right now.
  property var pendingOpen: null
  function openWith(then) {
    pendingOpen = then
    if (!opened) open()
    refresh()
  }

  function focusList() {
    Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
  }

  function moveCursor(dy) {
    if (presets.length === 0) return
    if (!cursorActive) { cursorActive = true; return }
    cursorIndex = Math.max(0, Math.min(presets.length - 1, cursorIndex + dy))
    armedDelete = -1
  }

  function startNew() {
    var seed = Model.presetFromCurrent(devices, configuredPresets)
    draft = {
      name: seed ? seed.name : "", icon: seed ? seed.icon : "",
      output: seed ? seed.output : "", input: seed ? seed.input : "",
      shortcut: "", replaceShortcut: false
    }
    editingIndex = -1
    openEditor()
  }

  function startEdit(i) {
    if (i < 0 || i >= presets.length) return
    var p = presets[i]
    if (usingAutoPresets) {
      var sink = Model.findDevice(devices.sinks, p.output)
      draft = { name: p.name, icon: Model.iconFor(p, devices), output: sink ? sink.description : p.output, input: "", shortcut: "", replaceShortcut: false }
      editingIndex = -1
    } else {
      draft = { name: p.name, icon: p.icon || Model.iconFor(p, devices), output: p.output, input: p.input || "", shortcut: p.shortcut || "", replaceShortcut: false }
      editingIndex = i
    }
    openEditor()
  }

  function openEditor() {
    draftError = ""
    editorDeleteArmed = false
    armedDelete = -1
    view = "edit"
    editorGeneration++
  }

  function backToList() {
    view = "list"
    focusList()
  }

  function setDraft(field, value) {
    var next = {}
    for (var k in draft) next[k] = draft[k]
    next[field] = value
    draft = next
    draftError = ""
  }

  function saveDraft() {
    stopRecording()
    var problem = Model.validateDraft(draft, configuredPresets, editingIndex)
    if (problem) { draftError = strings.t("error." + problem); return }
    var list = Model.upsertPreset(configuredPresets, editingIndex, draft)
    var savedAt = editingIndex >= 0 ? editingIndex : list.length - 1
    var replaced = replacedShortcuts.slice()
    if (draft.replaceShortcut && draft.shortcut && replaced.indexOf(draft.shortcut) < 0) replaced.push(draft.shortcut)
    writeSettings({ presets: list, replacedShortcuts: replaced })
    cursorIndex = savedAt
    cursorActive = true
    backToList()
  }

  function deleteIndex(i) {
    if (usingAutoPresets || i < 0 || i >= configuredPresets.length) return
    writeSettings({ presets: Model.removePreset(configuredPresets, i) })
    armedDelete = -1
    cursorIndex = Math.max(0, Math.min(cursorIndex, configuredPresets.length - 2))
  }

  function requestDelete(i) {
    if (usingAutoPresets) return
    if (armedDelete === i) deleteIndex(i)
    else armedDelete = i
  }

  function editorDelete() {
    if (editingIndex < 0) return
    if (!editorDeleteArmed) { editorDeleteArmed = true; return }
    deleteIndex(editingIndex)
    backToList()
  }

  function reorder(i, dir) {
    if (usingAutoPresets) return
    var to = i + (dir < 0 ? -1 : 1)
    if (to < 0 || to >= configuredPresets.length) return
    writeSettings({ presets: Model.movePreset(configuredPresets, i, dir) })
    cursorIndex = to
    cursorActive = true
    armedDelete = -1
  }

  // ---- Shortcuts: binding ---------------------------------------------------

  // Hyprland bind descriptions stay in English, like Omarchy's own, so the
  // plugin recognises its binds after a language switch.
  readonly property var bindLabels: ({
    next: "Next audio preset",
    previous: "Previous audio preset",
    panel: "Audio presets panel",
    preset: "Audio preset: %1"
  })

  // Only one bar's copy of the widget binds: the one whose IPC handler leads.
  readonly property bool leader: ipc.enabled
  property var boundSpecs: []            // what this widget has bound in Hyprland
  property var hyprBinds: []             // last `hyprctl binds -j`
  property var shortcutConflicts: ({})   // spec -> bind that keeps it from working
  property string appliedKey: ""
  property bool replacedBound: false

  function syncShortcuts() {
    if (!leader) return
    if (bindsProc.running) { bindsProc.again = true; return }
    bindsProc.forSync = true
    bindsProc.running = true
  }

  function applyShortcuts() {
    var wanted = Model.desiredBindings(configuredPresets, globalShortcuts, bindLabels)
    var key = JSON.stringify(wanted) + "|" + JSON.stringify(replacedShortcuts)
    // Binds a previous run of the shell made are ours to replace, not
    // conflicts: drop them along with this run's own.
    var mine = boundSpecs.slice()
    var stale = Model.ownBindSpecs(hyprBinds, bindLabels)
    for (var s = 0; s < stale.length; s++) if (mine.indexOf(stale[s]) < 0) mine.push(stale[s])
    var ok = []
    var takeOver = []
    var conflicts = {}
    for (var i = 0; i < wanted.length; i++) {
      var w = wanted[i]
      var other = Model.conflictFor(w.spec, hyprBinds, mine)
      if (other && replacedShortcuts.indexOf(w.spec) < 0) { conflicts[w.spec] = other; continue }
      if (other) takeOver.push(w.spec)
      ok.push(w)
    }
    shortcutConflicts = conflicts
    if (key === appliedKey && takeOver.length === 0 && stale.length === boundSpecs.length) return
    var script = Model.bindScript(mine.concat(takeOver), ok)
    if (script) Quickshell.execDetached(["hyprctl", "eval", script])
    boundSpecs = ok.map(function(b) { return b.spec })
    replacedBound = ok.some(function(b) { return replacedShortcuts.indexOf(b.spec) >= 0 })
    appliedKey = key
  }

  function unbindAll() {
    if (boundSpecs.length === 0) return
    Quickshell.execDetached(["hyprctl", "eval", Model.bindScript(boundSpecs, [])])
    // A combination taken over from another bind only comes back with the
    // config that defines it.
    if (replacedBound) Quickshell.execDetached(["hyprctl", "reload"])
    boundSpecs = []
    appliedKey = ""
  }

  onConfiguredPresetsChanged: syncTimer.restart()
  onGlobalShortcutsChanged: syncTimer.restart()
  onReplacedShortcutsChanged: syncTimer.restart()
  onLeaderChanged: if (leader) syncTimer.restart()
  Component.onDestruction: {
    stopRecording()
    if (leader) unbindAll()
  }

  Timer {
    id: syncTimer
    interval: 300
    onTriggered: root.syncShortcuts()
  }

  // A config reload drops every bind made at runtime, ours included.
  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (!event || String(event.name) !== "configreloaded") return
      root.boundSpecs = []
      root.appliedKey = ""
      syncTimer.restart()
    }
  }

  Process {
    id: bindsProc
    property bool forSync: false
    property bool again: false
    command: ["hyprctl", "binds", "-j"]
    stdout: StdioCollector {
      id: bindsOut
      onStreamFinished: {
        var parsed = []
        try { parsed = JSON.parse(bindsOut.text) } catch (e) { parsed = [] }
        root.hyprBinds = Array.isArray(parsed) ? parsed.slice(0, 2000) : []
      }
    }
    onExited: {
      if (forSync) { forSync = false; root.applyShortcuts() }
      if (again) { again = false; root.syncShortcuts() }
    }
  }

  // ---- Shortcuts: recording -------------------------------------------------
  //
  // While recording, Hyprland is switched to an empty submap so every key
  // reaches the panel, including combinations another bind already uses
  // (that is how the panel can say which one). Super+Escape, a 15 second
  // timeout, closing the panel and leaving the view all switch it back.

  property string recordingTarget: ""    // "draft" | "next" | "previous" | "panel"
  property string recordPreview: ""
  property string recordMessage: ""
  property string conflictSpec: ""
  property string conflictWith: ""

  readonly property string enterRecordLua:
    'hl.define_submap("audio-presets-record", function() '
    + 'hl.bind("SUPER + Escape", hl.dsp.submap("reset"), { description = "Leave audio preset shortcut recording" }) end) '
    + 'hl.dispatch(hl.dsp.submap("audio-presets-record"))'

  function startRecording(target) {
    recordingTarget = target
    recordPreview = ""
    recordMessage = ""
    conflictSpec = ""
    conflictWith = ""
    if (!bindsProc.running) bindsProc.running = true
    Quickshell.execDetached(["hyprctl", "eval", enterRecordLua])
    recordTimeout.restart()
  }

  function stopRecording() {
    if (recordingTarget === "") return
    recordingTarget = ""
    recordPreview = ""
    recordTimeout.stop()
    Quickshell.execDetached(["hyprctl", "eval", 'hl.dispatch(hl.dsp.submap("reset"))'])
  }

  Timer {
    id: recordTimeout
    interval: 15000
    onTriggered: root.stopRecording()
  }

  function shortcutOf(target) {
    return target === "draft" ? (draft.shortcut || "") : (globalShortcuts[target] || "")
  }

  // Which other shortcut of this plugin already uses `spec`, as a name.
  function internalOwner(spec, target) {
    var g = globalShortcuts
    var names = { next: strings.t("bind.next"), previous: strings.t("bind.previous"), panel: strings.t("bind.panel") }
    for (var k in names) if (k !== target && g[k] === spec) return names[k]
    for (var i = 0; i < configuredPresets.length; i++) {
      if (target === "draft" && i === editingIndex) continue
      if (configuredPresets[i].shortcut === spec) return configuredPresets[i].name
    }
    if (target !== "draft" && view === "edit" && draft.shortcut === spec) return draft.name
    return ""
  }

  function recordKey(event) {
    var mods = event.modifiers & (Qt.MetaModifier | Qt.ControlModifier | Qt.AltModifier | Qt.ShiftModifier)
    if (mods === 0 && event.key === Qt.Key_Escape) { stopRecording(); return }
    if (mods === 0 && (event.key === Qt.Key_Backspace || event.key === Qt.Key_Delete)) {
      assignShortcut(recordingTarget, "", false)
      stopRecording()
      return
    }
    recordTimeout.restart()
    var r = Model.shortcutFromEvent({ key: event.key, modifiers: mods, scanCode: event.nativeScanCode })
    if (r.pending) {
      recordPreview = Model.shortcutKeys(Model.shortcutFromEvent({ key: Qt.Key_F1, modifiers: mods, scanCode: 0 }).spec).slice(0, -1).join(" + ")
      return
    }
    recordPreview = ""
    conflictSpec = ""
    if (r.error) { recordMessage = strings.t("record." + r.error); return }
    var owner = internalOwner(r.spec, recordingTarget)
    if (owner) { recordMessage = strings.t("record.usedByPreset").arg(Model.shortcutLabel(r.spec)).arg(owner); return }
    var other = Model.conflictFor(r.spec, hyprBinds, boundSpecs)
    if (other) {
      conflictSpec = r.spec
      conflictWith = other
      recordMessage = strings.t("record.taken").arg(Model.shortcutLabel(r.spec)).arg(other)
      return
    }
    assignShortcut(recordingTarget, r.spec, false)
    stopRecording()
  }

  function takeOverConflict() {
    if (!conflictSpec) return
    assignShortcut(recordingTarget, conflictSpec, true)
    stopRecording()
  }

  // Draft shortcuts land with the preset when it is saved; the panel-wide
  // ones are saved at once.
  function assignShortcut(target, spec, replace) {
    recordMessage = ""
    if (target === "draft") {
      setDraft("shortcut", spec)
      setDraft("replaceShortcut", !!replace)
      return
    }
    var g = { next: globalShortcuts.next, previous: globalShortcuts.previous, panel: globalShortcuts.panel }
    g[target] = spec
    var replaced = replacedShortcuts.slice()
    if (replace && spec && replaced.indexOf(spec) < 0) replaced.push(spec)
    writeSettings({ shortcuts: g, replacedShortcuts: replaced })
  }

  // ---- Reactivity -----------------------------------------------------------

  readonly property string pwSink: Pipewire.defaultAudioSink ? String(Pipewire.defaultAudioSink.name || "") : ""
  readonly property string pwSource: Pipewire.defaultAudioSource ? String(Pipewire.defaultAudioSource.name || "") : ""
  onPwSinkChanged: settleTimer.restart()
  onPwSourceChanged: settleTimer.restart()

  Component.onCompleted: {
    refresh()
    syncTimer.restart()
  }

  // PipeWire reports a new default a moment before pactl agrees, and a switch
  // moves output and input together; one read after it settles covers both.
  Timer {
    id: settleTimer
    interval: 250
    onTriggered: root.refresh()
  }

  // Devices plugged in or out while the panel is up show without reopening.
  Timer {
    interval: 3000
    repeat: true
    running: root.opened
    onTriggered: root.refresh()
  }

  Process {
    id: devicesProc
    command: ["bash", root.helperPath]
    stdout: StdioCollector {
      id: devicesOut
      onStreamFinished: {
        root.devices = Model.parseDevices(devicesOut.text)
        root.loaded = true
      }
    }
    onExited: {
      if (root.refreshAgain) {
        root.refreshAgain = false
        root.refresh()
        return
      }
      Qt.callLater(root.runPending)
      if (root.pendingOpen) {
        var then = root.pendingOpen
        root.pendingOpen = null
        Qt.callLater(then)
      }
    }
  }

  ShellIpc {
    id: ipc
    target: "antomanc.audio-presets"

    function next(): void { root.request({ kind: "step", step: 1 }) }
    function previous(): void { root.request({ kind: "step", step: -1 }) }
    function slot(position: string): void { root.request({ kind: "slot", index: parseInt(position, 10) - 1 }) }
    function apply(name: string): void { root.request({ kind: "apply", name: name }) }
    function current(): string { return root.activePreset ? root.activePreset.name : "" }
    function list(): string { return root.presets.map(function(p) { return p.name }).join("\n") }
    function create(): void { root.openWith(function() { root.startNew() }) }
    function edit(position: string): void {
      var i = parseInt(position, 10) - 1
      root.openWith(function() { root.startEdit(i) })
    }
    function shortcuts(): void { root.openWith(function() { root.view = "shortcuts" }) }
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
  }

  // ---- Bar label ------------------------------------------------------------

  // The active preset's name, which no other widget shows and which says
  // which preset is in use at a glance. A vertical bar has no room for words,
  // and with no preset in use there is no name: both show the presets glyph,
  // which is deliberately not a speaker so it never reads as the volume widget.
  readonly property string presetIcon: root.activePreset ? Model.iconFor(root.activePreset, root.devices) : Model.GLYPH.presets
  readonly property bool showName: !!root.activePreset && !(root.bar && root.bar.vertical)

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.showName ? Model.barLabel(root.activePreset.name, 12) : Model.GLYPH.presets
    fontSize: root.showName ? Style.font.body : Style.bar.iconSize
    horizontalMargin: 8.75
    tooltipText: root.opened ? "" : (root.activePreset
      ? strings.t("tooltip.active").arg(root.activePreset.name)
      : strings.t("tooltip.none"))
    onPressed: function(b) {
      if (b === Qt.RightButton) root.request({ kind: "step", step: 1 })
      else if (b === Qt.MiddleButton) root.request({ kind: "step", step: -1 })
      else root.toggle()
    }
  }

  // ---- Panel ----------------------------------------------------------------

  readonly property color fg: bar ? bar.foreground : Commons.Color.foreground
  readonly property color muted: Qt.darker(fg, 1.4)
  readonly property color urgent: Commons.Color.urgent
  readonly property color accent: Commons.Color.accent
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property color hoverFill: Style.hoverFillFor(fg, Commons.Color.accent)
  readonly property color selectedFill: Style.selectedFillFor(fg, Commons.Color.accent)

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    content: PanelKeyCatcher {
      id: keys
      anchors.fill: parent
      implicitHeight: root.view === "edit" ? editor.implicitHeight
        : root.view === "shortcuts" ? shortcutsView.implicitHeight
        : list.implicitHeight
      blocked: root.view !== "list"
      reorderable: !root.usingAutoPresets

      onMoveRequested: function(dx, dy) { if (dy !== 0) root.moveCursor(dy) }
      onReorderRequested: function(dy) { root.reorder(root.cursorIndex, dy) }
      onActivateRequested: if (root.cursorActive) root.applyIndex(root.cursorIndex)
      onDeleteRequested: if (root.cursorActive) root.requestDelete(root.cursorIndex)
      onCloseRequested: {
        if (root.armedDelete >= 0) root.armedDelete = -1
        else root.close()
      }
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t, modifiers) {
        if (t >= "1" && t <= "9") {
          var i = parseInt(t, 10) - 1
          if (i < root.presets.length) { root.cursorIndex = i; root.cursorActive = true; root.applyIndex(i) }
        } else if (t === "e" && root.presets.length > 0) {
          root.startEdit(root.cursorActive ? root.cursorIndex : Math.max(0, root.activeIndex))
        } else if (t === "n") {
          root.startNew()
        } else if (t === "s") {
          root.view = "shortcuts"
        }
      }

      // ---------------- List view ----------------
      Column {
        id: list
        visible: root.view === "list"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(12)

        // Hero: the preset in use, and the way to the shortcuts.
        Item {
          width: parent.width
          implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight)

          Text {
            id: heroIcon
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            width: Style.space(34)
            horizontalAlignment: Text.AlignHCenter
            textFormat: Text.PlainText
            text: root.presetIcon
            color: root.fg
            font.family: root.fontFamily
            font.pixelSize: Style.font.display
          }

          Column {
            id: heroLabels
            anchors.left: heroIcon.right
            anchors.leftMargin: Style.space(12)
            anchors.right: shortcutsButton.left
            anchors.rightMargin: Style.space(8)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            Text {
              width: parent.width
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: root.activePreset ? root.activePreset.name : strings.t("hero.none")
              color: root.fg
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
            }
            Text {
              width: parent.width
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: strings.t("title").toUpperCase()
              color: root.muted
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
            }
          }

          PanelActionButton {
            id: shortcutsButton
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            iconText: String.fromCodePoint(0xf030c)
            tooltipText: strings.t("action.shortcuts")
            foreground: root.fg
            onClicked: root.view = "shortcuts"
          }
        }

        PanelSeparator { foreground: root.fg }

        Column {
          width: parent.width
          spacing: Style.space(4)

          PanelSectionHeader {
            foreground: root.fg
            fontFamily: root.fontFamily
            text: root.usingAutoPresets ? strings.t("section.outputs") : strings.t("section.presets")
          }

          Text {
            visible: root.usingAutoPresets && root.loaded
            width: parent.width
            wrapMode: Text.WordWrap
            textFormat: Text.PlainText
            text: strings.t("hint.auto")
            color: root.muted
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            bottomPadding: Style.space(4)
          }

          Text {
            visible: root.loaded && root.presets.length === 0
            width: parent.width
            wrapMode: Text.WordWrap
            textFormat: Text.PlainText
            text: strings.t("empty")
            color: root.muted
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }

          Repeater {
            model: root.opened ? root.presets : []
            delegate: PresetRow {}
          }
        }

        Button {
          text: strings.t("action.new")
          iconText: String.fromCodePoint(0xf0415)
          bordered: true
          foreground: root.fg
          onClicked: root.startNew()
        }

        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          textFormat: Text.PlainText
          text: root.usingAutoPresets ? strings.t("keys.auto") : strings.t("keys.list")
          color: root.muted
          opacity: 0.8
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      // ---------------- Editor view ----------------
      PresetEditor {
        id: editor
        visible: root.view === "edit"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
      }

      // ---------------- Shortcuts view ----------------
      Column {
        id: shortcutsView
        visible: root.view === "shortcuts"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(12)

        Keys.onEscapePressed: root.backToList()

        onVisibleChanged: if (visible) Qt.callLater(function() { shortcutsView.forceActiveFocus() })

        ViewHeader { title: strings.t("shortcuts.title") }

        PanelSeparator { foreground: root.fg }

        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          textFormat: Text.PlainText
          text: strings.t("shortcuts.intro")
          color: root.muted
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }

        ShortcutField { target: "next"; label: strings.t("bind.next") }
        ShortcutField { target: "previous"; label: strings.t("bind.previous") }
        ShortcutField { target: "panel"; label: strings.t("bind.panel") }

        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          textFormat: Text.PlainText
          text: strings.t("shortcuts.perPreset")
          color: root.muted
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
    }
  }

  // A back arrow and a title, at the top of the editor and shortcuts views.
  component ViewHeader: Item {
    id: header
    property string title: ""
    width: parent ? parent.width : 0
    implicitHeight: Math.max(backButton.implicitHeight, titleText.implicitHeight)

    PanelActionButton {
      id: backButton
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      iconText: String.fromCodePoint(0xf0141)
      tooltipText: strings.t("action.back")
      foreground: root.fg
      onClicked: root.backToList()
    }
    Text {
      id: titleText
      anchors.left: backButton.right
      anchors.leftMargin: Style.space(8)
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      elide: Text.ElideRight
      textFormat: Text.PlainText
      text: header.title
      color: root.fg
      font.family: root.fontFamily
      font.pixelSize: Style.font.title
      font.bold: true
    }
  }

  // Keycaps for a shortcut: Super + Ctrl + 1.
  component Keycaps: Row {
    id: caps
    property string spec: ""
    property bool dim: false
    spacing: Style.space(3)
    opacity: caps.dim ? 0.6 : 1
    Repeater {
      model: Model.shortcutKeys(caps.spec)
      delegate: Rectangle {
        required property string modelData
        width: capText.implicitWidth + Style.space(10)
        height: capText.implicitHeight + Style.space(4)
        radius: Math.max(2, Style.cornerRadius / 2)
        color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.08)
        border.width: 1
        border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.18)
        Text {
          id: capText
          anchors.centerIn: parent
          textFormat: Text.PlainText
          text: parent.modelData
          color: root.fg
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
    }
  }

  // One shortcut, recorded by pressing it. Click the box (or Record) and
  // press the combination; Esc cancels, Backspace clears.
  component ShortcutField: Column {
    id: sf
    required property string target
    property string label: ""
    readonly property string spec: root.shortcutOf(target)
    readonly property bool recording: root.recordingTarget === target
    readonly property string inactiveBecause: spec && !recording && target !== "draft" ? (root.shortcutConflicts[spec] || "") : ""

    width: parent ? parent.width : 0
    spacing: Style.spacing.labelGap

    PanelSectionHeader {
      visible: sf.label !== ""
      foreground: root.fg
      fontFamily: root.fontFamily
      text: sf.label
    }

    Item {
      width: parent.width
      implicitHeight: Style.spacing.controlHeight

      Rectangle {
        id: box
        anchors.left: parent.left
        anchors.right: fieldButtons.left
        anchors.rightMargin: Style.space(6)
        height: parent.height
        radius: Style.cornerRadius
        color: sf.recording ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.10)
          : boxMouse.containsMouse ? root.hoverFill : "transparent"
        border.width: 1
        border.color: sf.recording ? root.accent : Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.2)

        Keycaps {
          visible: !sf.recording && sf.spec !== ""
          anchors.left: parent.left
          anchors.leftMargin: Style.spacing.controlPaddingX
          anchors.verticalCenter: parent.verticalCenter
          spec: sf.spec
          dim: sf.inactiveBecause !== ""
        }
        Text {
          visible: sf.recording || sf.spec === ""
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: Style.spacing.controlPaddingX
          anchors.rightMargin: Style.spacing.controlPaddingX
          anchors.verticalCenter: parent.verticalCenter
          elide: Text.ElideRight
          textFormat: Text.PlainText
          text: sf.recording
            ? (root.recordPreview ? root.recordPreview + " + …" : strings.t("record.prompt"))
            : strings.t("record.none")
          color: sf.recording ? root.accent : root.muted
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
        }

        MouseArea {
          id: boxMouse
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onClicked: sf.recording ? root.stopRecording() : root.startRecording(sf.target)
        }

        // Takes the keys while recording; otherwise lets them through, so
        // Esc still leaves the view.
        Item {
          id: capture
          anchors.fill: parent
          Keys.onPressed: function(event) {
            if (!sf.recording) { event.accepted = false; return }
            root.recordKey(event)
            event.accepted = true
          }
        }
      }

      Row {
        id: fieldButtons
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(2)

        Button {
          text: sf.recording ? strings.t("action.cancel") : strings.t("action.record")
          foreground: root.fg
          bordered: true
          focusable: true
          onClicked: sf.recording ? root.stopRecording() : root.startRecording(sf.target)
          Keys.onReturnPressed: sf.recording ? root.stopRecording() : root.startRecording(sf.target)
        }
        PanelActionButton {
          visible: sf.spec !== "" && !sf.recording
          iconText: String.fromCodePoint(0xf09e7)
          tooltipText: strings.t("action.clearShortcut")
          foreground: root.muted
          hoverColor: root.urgent
          onClicked: root.assignShortcut(sf.target, "", false)
        }
      }
    }

    // Recording feedback: an error, or a combination in use with the choice
    // to take it over.
    Item {
      visible: sf.recording && root.recordMessage !== ""
      width: parent.width
      implicitHeight: Math.max(messageText.implicitHeight, takeOver.visible ? takeOver.implicitHeight : 0)

      Text {
        id: messageText
        anchors.left: parent.left
        anchors.right: takeOver.visible ? takeOver.left : parent.right
        anchors.rightMargin: Style.space(8)
        anchors.verticalCenter: parent.verticalCenter
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
        text: root.recordMessage
        color: root.conflictSpec ? root.fg : root.urgent
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }
      Button {
        id: takeOver
        visible: root.conflictSpec !== ""
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        text: strings.t("action.takeOver")
        foreground: root.urgent
        bordered: true
        onClicked: root.takeOverConflict()
      }
    }

    Text {
      visible: sf.inactiveBecause !== ""
      width: parent.width
      wrapMode: Text.WordWrap
      textFormat: Text.PlainText
      text: strings.t("record.inactive").arg(sf.inactiveBecause)
      color: root.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }

    onRecordingChanged: if (recording) Qt.callLater(function() { capture.forceActiveFocus() })
  }

  // One preset in the list: position, icon, name, what it selects, its
  // shortcut, and on the cursor its edit and reorder actions.
  component PresetRow: CursorSurface {
    id: row
    required property var modelData
    required property int index

    readonly property var sinkDevice: Model.findDevice(root.devices.sinks, modelData.output)
    readonly property bool available: !!sinkDevice && sinkDevice.available
    readonly property bool isActive: index === root.activeIndex
    readonly property bool armed: root.armedDelete === index
    readonly property string shortcut: modelData.shortcut || ""
    readonly property bool shortcutInactive: shortcut !== "" && !!root.shortcutConflicts[shortcut]

    width: parent ? parent.width : 0
    hasCursor: root.cursorActive && root.cursorIndex === index
    current: isActive
    foreground: root.fg
    fill: root.hoverFill
    currentFill: root.selectedFill
    implicitHeight: rowInner.implicitHeight + Style.spacing.xl

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: row.available ? Qt.PointingHandCursor : Qt.ArrowCursor
      onContainsMouseChanged: if (containsMouse) {
        root.cursorActive = true
        if (root.cursorIndex !== row.index) root.armedDelete = -1
        root.cursorIndex = row.index
      }
      onClicked: if (row.available) root.applyIndex(row.index)
    }

    Item {
      id: rowInner
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(6)
      anchors.rightMargin: Style.space(6)
      implicitHeight: Math.max(labels.implicitHeight, actions.implicitHeight)

      Text {
        id: slotLabel
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        width: Style.space(14)
        textFormat: Text.PlainText
        text: row.index < 9 ? Commons.I18n.formatNumber(row.index + 1) : ""
        color: root.muted
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }

      Text {
        id: glyph
        anchors.left: slotLabel.right
        anchors.verticalCenter: parent.verticalCenter
        width: Style.space(24)
        horizontalAlignment: Text.AlignHCenter
        textFormat: Text.PlainText
        text: Model.iconFor(row.modelData, root.devices)
        color: row.isActive ? root.accent : root.fg
        opacity: row.available ? 1 : 0.45
        font.family: root.fontFamily
        font.pixelSize: Style.font.title
      }

      Column {
        id: labels
        anchors.left: glyph.right
        anchors.leftMargin: Style.space(8)
        anchors.right: actions.left
        anchors.rightMargin: Style.space(6)
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(1)
        opacity: row.available || row.armed ? 1 : 0.55

        Text {
          width: parent.width
          elide: Text.ElideRight
          textFormat: Text.PlainText
          text: row.modelData.name
          color: root.fg
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: row.isActive
        }
        Text {
          readonly property string detail: row.armed
            ? strings.t("row.confirmDelete")
            : Model.summary(row.modelData, root.devices, strings.t("row.disconnected"))
          visible: detail !== row.modelData.name
          width: parent.width
          elide: Text.ElideRight
          textFormat: Text.PlainText
          text: detail
          color: row.armed ? root.urgent : root.muted
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      Row {
        id: actions
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(2)

        Keycaps {
          visible: row.shortcut !== "" && !row.hasCursor && !row.armed
          anchors.verticalCenter: parent.verticalCenter
          spec: row.shortcut
          dim: true
        }
        PanelActionButton {
          visible: row.hasCursor && !root.usingAutoPresets && !row.armed
          enabled: row.index > 0
          opacity: enabled ? 1 : 0.3
          iconText: String.fromCodePoint(0xf0143)
          tooltipText: strings.t("action.moveUp")
          foreground: root.fg
          fontSize: Style.font.body
          onClicked: root.reorder(row.index, -1)
        }
        PanelActionButton {
          visible: row.hasCursor && !root.usingAutoPresets && !row.armed
          enabled: row.index < root.presets.length - 1
          opacity: enabled ? 1 : 0.3
          iconText: String.fromCodePoint(0xf0140)
          tooltipText: strings.t("action.moveDown")
          foreground: root.fg
          fontSize: Style.font.body
          onClicked: root.reorder(row.index, 1)
        }
        PanelActionButton {
          visible: row.hasCursor && !row.armed
          iconText: root.usingAutoPresets ? String.fromCodePoint(0xf0818) : String.fromCodePoint(0xf03eb)
          tooltipText: root.usingAutoPresets ? strings.t("action.saveAs") : strings.t("action.edit")
          foreground: root.fg
          fontSize: Style.font.body
          onClicked: root.startEdit(row.index)
        }
        PanelActionButton {
          visible: row.armed
          iconText: String.fromCodePoint(0xf09e7)
          tooltipText: strings.t("action.delete")
          foreground: root.urgent
          hoverColor: root.urgent
          fontSize: Style.font.body
          onClicked: root.deleteIndex(row.index)
        }
        Text {
          visible: row.isActive && !row.hasCursor && !row.armed
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: String.fromCodePoint(0xf012c)
          color: root.accent
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          leftPadding: Style.space(4)
          rightPadding: Style.space(4)
        }
      }
    }
  }

  // The editor: name, icon, output, microphone, shortcut. Esc goes back to
  // the list, Enter in the name saves, Tab walks the fields.
  component PresetEditor: Column {
    id: ed
    spacing: Style.space(12)

    readonly property var outputOptions: Model.deviceOptions(root.devices.sinks, root.draft.output, undefined, strings.t("option.missing"))
    readonly property var inputOptions: Model.deviceOptions(root.devices.sources, root.draft.input, strings.t("option.keepInput"), strings.t("option.missing"))

    Keys.onEscapePressed: root.backToList()

    // Typing breaks a TextField's text binding, so each editor session loads
    // the name explicitly instead of binding it.
    function load() {
      nameField.text = root.draft.name
      Qt.callLater(function() { nameField.forceActiveFocus(); nameField.selectAll() })
    }
    Connections {
      target: root
      function onEditorGenerationChanged() { ed.load() }
    }

    ViewHeader { title: root.editingIndex >= 0 ? strings.t("editor.editTitle") : strings.t("editor.newTitle") }

    PanelSeparator { foreground: root.fg }

    Column {
      width: parent.width
      spacing: Style.spacing.labelGap

      PanelSectionHeader { foreground: root.fg; fontFamily: root.fontFamily; text: strings.t("field.name") }
      TextField {
        id: nameField
        width: parent.width
        placeholderText: strings.t("field.namePlaceholder")
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        foreground: root.fg
        maximumLength: 40
        onTextChanged: if (text !== root.draft.name) root.setDraft("name", text)
        onAccepted: root.saveDraft()
        Keys.onEscapePressed: root.backToList()
      }
    }

    Column {
      width: parent.width
      spacing: Style.spacing.labelGap

      PanelSectionHeader { foreground: root.fg; fontFamily: root.fontFamily; text: strings.t("field.icon") }
      Flow {
        width: parent.width
        spacing: Style.space(4)

        Repeater {
          model: Model.ICON_CHOICES
          delegate: Button {
            required property string modelData
            text: modelData
            fontSize: Style.font.title
            horizontalPadding: Style.space(8)
            foreground: root.fg
            selected: (root.draft.icon || "") === modelData
            bordered: selected
            focusable: true
            onClicked: root.setDraft("icon", modelData)
            Keys.onReturnPressed: root.setDraft("icon", modelData)
            Keys.onSpacePressed: root.setDraft("icon", modelData)
            Keys.onEscapePressed: root.backToList()
          }
        }
      }
    }

    Dropdown {
      id: outputDrop
      width: parent.width
      label: strings.t("field.output")
      options: ed.outputOptions
      foreground: root.fg
      fontFamily: root.fontFamily
      onChanged: function(v) { root.setDraft("output", v) }
      onPopupOpenChanged: if (!popupOpen) nameField.forceActiveFocus()

      // Picking an option assigns `value` directly, which would break a plain
      // binding the next time the editor loads another preset.
      Binding {
        target: outputDrop
        property: "value"
        value: Model.selectedOption(ed.outputOptions, root.devices.sinks, root.draft.output)
      }
    }

    Dropdown {
      id: inputDrop
      width: parent.width
      label: strings.t("field.input")
      options: ed.inputOptions
      foreground: root.fg
      fontFamily: root.fontFamily
      onChanged: function(v) { root.setDraft("input", v) }
      onPopupOpenChanged: if (!popupOpen) nameField.forceActiveFocus()

      Binding {
        target: inputDrop
        property: "value"
        value: Model.selectedOption(ed.inputOptions, root.devices.sources, root.draft.input)
      }
    }

    ShortcutField { target: "draft"; label: strings.t("field.shortcut") }

    Text {
      visible: root.draftError !== ""
      width: parent.width
      wrapMode: Text.WordWrap
      textFormat: Text.PlainText
      text: root.draftError
      color: root.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }

    Item {
      width: parent.width
      implicitHeight: saveButton.implicitHeight

      Button {
        visible: root.editingIndex >= 0
        anchors.left: parent.left
        text: root.editorDeleteArmed ? strings.t("action.confirmDelete") : strings.t("action.delete")
        iconText: String.fromCodePoint(0xf09e7)
        foreground: root.editorDeleteArmed ? root.urgent : root.muted
        bordered: root.editorDeleteArmed
        focusable: true
        onClicked: root.editorDelete()
        Keys.onReturnPressed: root.editorDelete()
        Keys.onEscapePressed: root.backToList()
      }

      Row {
        anchors.right: parent.right
        spacing: Style.space(6)

        Button {
          text: strings.t("action.cancel")
          foreground: root.fg
          focusable: true
          onClicked: root.backToList()
          Keys.onReturnPressed: root.backToList()
          Keys.onEscapePressed: root.backToList()
        }
        Button {
          id: saveButton
          text: strings.t("action.save")
          iconText: String.fromCodePoint(0xf012c)
          foreground: root.fg
          selected: true
          bordered: true
          focusable: true
          onClicked: root.saveDraft()
          Keys.onReturnPressed: root.saveDraft()
          Keys.onEscapePressed: root.backToList()
        }
      }
    }
  }
}
