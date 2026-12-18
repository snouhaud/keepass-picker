// The picker. Summoned by a keystroke, dismissed before it inserts anything.
//
// NO SECRET EVER ENTERS QML. omarchy-shell is long-lived and unsandboxed, so
// anything placed in a QML property stays in its heap for the whole session.
// This file handles entry paths and nothing else — `ctl fill` and `ctl insert`
// tell the agent to type, and no value ever comes back across that boundary.
//
// Chrome follows the shipped overlays rather than inventing anything: the
// filter is plain Text driven by Keys.onPressed (a TextInput would be a second
// focus consumer, which is why the first version needed forceActiveFocus
// nudges), and header, rows, empty state and footer come from
// plugins/clipboard/Clipboard.qml and plugins/agents/Panel.qml.

import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import qs.Commons
// Qt 6.12 added a Color of its own to QtQuick, which hides the theme's.
import qs.Commons as Commons
import qs.Ui

Item {
  id: root

  property var shell: null
  property var manifest: null

  readonly property string ctlPath: String(Qt.resolvedUrl("bin/keepass-picker-ctl")).replace("file://", "")

  // What the client is started with, and NOTHING else the shell inherited. The
  // agent it may spawn is handed the master password; a session that carries
  // LD_PRELOAD, BASH_ENV or PYTHONPATH would otherwise carry them into it. The
  // agent scrubs its own environment too -- this keeps the loader-time
  // variables from ever reaching the interpreter. Mirrors KEEP_ENV in the agent.
  readonly property var ctlEnvironment: {
    var keep = ["HOME", "USER", "LOGNAME", "LANG", "LANGUAGE", "TZ",
                "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_DATA_HOME",
                "XDG_CACHE_HOME", "XDG_DATA_DIRS", "XDG_CONFIG_DIRS",
                "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP",
                "WAYLAND_DISPLAY", "DISPLAY", "XAUTHORITY", "DBUS_SESSION_BUS_ADDRESS",
                "HYPRLAND_INSTANCE_SIGNATURE", "XCURSOR_THEME", "XCURSOR_SIZE",
                "QT_QPA_PLATFORM", "QT_QPA_PLATFORMTHEME", "QT_STYLE_OVERRIDE",
                "QT_SCALE_FACTOR", "QT_AUTO_SCREEN_SCALE_FACTOR", "QT_ENABLE_HIGHDPI_SCALING",
                "QT_WAYLAND_DISABLE_WINDOWDECORATION", "QT_FONT_DPI",
                "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "LC_PAPER", "LC_TIME", "LC_NUMERIC"]
    var env = { "PATH": "/usr/bin" }
    for (var i = 0; i < keep.length; i++) {
      var value = Quickshell.env(keep[i])
      if (value !== null && value !== undefined) env[keep[i]] = String(value)
    }
    return env
  }

  function ctl(args) {
    return { command: [root.ctlPath].concat(args), clearEnvironment: true,
             environment: root.ctlEnvironment }
  }

  property bool opened: false
  property string filterText: ""
  property int selectedIndex: 0

  // "results" | "actions". Right opens what can be done with the entry under
  // the cursor, Left goes back -- the shape of Strongbox's quick search.
  property string view: "results"
  property int actionIndex: 0
  // The entry the actions are for, COPIED when the view opens. A search reply
  // that lands late rebuilds the list and moves the cursor; what an action
  // acts on must not move with it.
  property var actionRow: null
  // "unknown" | "yes" | "no". Whether the entry has a code, never the code.
  property string totpState: "unknown"
  // Names of its additional attributes, never their values.
  property var attributeNames: []

  // "unknown" | "no-database" | "missing-database" | "locked" | "unlocked" | "engine-missing"
  property string state: "unknown"
  property string notice: ""
  property bool busy: false

  // Summoning a locked picker used to show "Locked. Press Enter to unlock." —
  // a keystroke that carried no information, because there is nothing else you
  // could want from a locked vault. The prompt now comes up on its own.
  //
  // Once per open, though: cancelling pinentry returns here with the vault
  // still locked, and re-prompting on that would be an unclosable loop.
  property bool unlockOffered: false

  // Where you were, so that typing the username and coming back for the
  // password or the code does not mean finding the entry again. It holds what
  // the picker already showed -- a query, a path, names -- and it goes when the
  // vault locks, when you leave with Esc, or after rememberFor seconds.
  property var context: null
  // The context being restored, until the search it needs has answered.
  property var restoring: null
  property double rememberFor: 120
  // A restored query is drawn selected and the first thing you type replaces
  // it: remembering must not cost anyone starting a new search.
  property bool querySelected: false

  property int totalMatches: 0
  property int shownMatches: 0

  // The window a paste will land in, captured when the overlay opens. A
  // layer-shell surface does not become Hyprland's active window, so this
  // stays truthful while the picker has keyboard focus — verified.
  //
  // The ADDRESS ONLY. Nothing about the window steers what a key does. An
  // earlier version varied Enter by window class — fill in a browser, password
  // in a terminal — which made the primary key unpredictable and dragged the
  // class name into the UI to explain itself. A key that means one thing is
  // worth more than a key that guesses well.
  property string targetAddress: ""

  // The window a paste will land in, in words you recognise. DISPLAY ONLY: the
  // picker states it so a wrong window is caught before Enter rather than after.
  // It steers nothing. The title, not the class -- "foot" told you nothing the
  // first time it appeared in this UI.
  property string targetTitle: ""
  property string targetApp: ""

  // How long the vault has been open, captured when the picker opens. The
  // header says it so you know the vault is live before typing a character.
  property double unlockedFor: 0

  readonly property bool ready: root.state === "unlocked"

  property color foreground: Commons.Color.menu.text
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property color faint: Qt.darker(foreground, 2.4)

  // One step of contrast off the desktop. The theme sets menu.background to the
  // SAME value as the desktop background (#121212 on evergreen), so taking the
  // token straight left the card with no body -- it read as a hole rather than
  // a surface. Tinted toward the ink, so it lifts on a dark theme and settles
  // on a light one without either being special-cased.
  property color background: Qt.tint(Commons.Color.menu.background,
                                     Qt.rgba(Commons.Color.menu.text.r, Commons.Color.menu.text.g,
                                             Commons.Color.menu.text.b, 0.045))
  property color scrim: Commons.Color.menu.scrim

  // The ring is the theme ACCENT, the way the Tailscale panel rings itself.
  //
  // Passing Color.accent to Border.surfaceSpec did nothing: its third argument
  // is only a FALLBACK, used when the theme leaves the token unset. Evergreen
  // sets menu.border to hyprland.active-border-foreground, so the ring came out
  // grey. The width still comes from the theme; only the colour is forced.
  readonly property var themeBorder:
    Border.surfaceSpec("menu", "border", Commons.Color.accent, Math.max(1, Style.space(2)))
  property var borderSpec: ({ color: Commons.Color.accent,
                              widths: root.themeBorder.widths,
                              gradient: null })

  // The theme's own selection surface -- an 8% wash of the foreground on
  // evergreen. What must NOT be used is Color.menu.selectedText, which the
  // theme sets to the accent: that is what painted the selected row's title
  // orange and doubled a signal the accent bar already carries.
  readonly property color selectedBackground: Commons.Color.menu.selectedBackground
  // Kept for the empty state's glyph, which is the one place an accent-tinted
  // mark is the subject rather than the chrome.
  readonly property color selectedText: Commons.Color.menu.selectedText
  readonly property int cornerRadius: Style.cornerRadius
  property string fontFamily: Style.font.menuFamily
  property int contentMargin: Style.spacing.panelPadding
  property int contentSpacing: Style.spacing.md
  property int headerHeight: Style.font.heading + Style.spacing.xxl * 2
  // Two full-width lines per row: title, then username beneath it at the same
  // x. Both get the whole row, which is what long titles and long usernames
  // actually need; the alignment holds without a fixed username column.
  // Measured, not calculated.
  //
  // The previous version set lineHeight: 1.35 on both lines. A monospace face
  // already spaces its lines at roughly 1.3x, so that multiplied an existing
  // leading rather than replacing it: each single-line Text grew a box half
  // again as tall as its glyphs, the extra space landed between the two lines,
  // and the row came out with a 10px gap and a band shorter than its own
  // content. The line boxes now touch at their natural size, and the row is
  // exactly as tall as what it holds.
  property int rowHeight: titleMetrics.implicitHeight + userMetrics.implicitHeight
                          + Style.spacing.xs * 2
  // One column, so a title and its site are read in one glance.
  property int cardWidth: Math.min(Style.space(620), panel.width - Style.gapsOut * 2)
  // Two vertical rules for the whole card, and everything sits on one of them.
  //
  // markerInset -> the search magnifier and every row's bullet
  // textInset   -> the query, every title and every username
  //
  // The header used to set its own margins, so the magnifier and the bullets
  // were ten pixels apart in one direction and the placeholder and the titles
  // ten in the other. Both columns are now the same numbers in both places.
  readonly property int barWidth: Style.space(2)
  // The bar's own gutter. Flush on the band's left edge, then this, then the
  // marker: with only 4px between them the bar read as part of the glyph.
  readonly property int markerInset: root.barWidth + Style.spacing.xl
  readonly property int glyphColumn: Style.space(14)
  readonly property int glyphGap: Style.spacing.xl
  readonly property int textInset: root.markerInset + root.glyphColumn + root.glyphGap

  // Height follows the content. A fixed card left seven results floating in a
  // sea of empty space, which is the most visible flaw in the picker as
  // shipped. Clamped so a 60-row list still fits the screen and a one-row list
  // still looks like a card rather than a strip.
  // Measured off the two blocks that actually exist, so it cannot drift from
  // what the results area computes for itself -- which it no longer does. It
  // takes exactly what is between them.
  readonly property int chromeHeight: topBlock.height + bottomBlock.height
    + root.contentSpacing * 2
    + card.contentTopInset + card.contentBottomInset
  // Eight rows are one glance; past that, another keystroke beats a longer list.
  readonly property int visibleRows: 8
  readonly property int listHeight: root.view === "actions"
    ? actionsColumn.implicitHeight
    : root.view === "settings" ? settingsColumn.implicitHeight
    : Math.max(
    root.rowHeight * 3,
    Math.min(resultModel.count, root.visibleRows) * root.rowHeight)
  property int cardHeight: Math.min(
    Style.space(640),
    panel.height - Style.gapsOut * 2,
    Math.max(Style.space(150), root.chromeHeight + root.listHeight))

  // -- settings -------------------------------------------------------------
  //
  // The third view, reached with Ctrl+, or a right click on the bar icon. It
  // shows and changes the config file through the agent, which validates and
  // writes: QML never touches the file, and the agent refuses every key that
  // is not in its list (the database has its own picker; the fields the agent
  // may read, pinentry and the search roots are not here on purpose).
  //
  // Nothing in it is a secret. It needs no open vault.
  property var settingsValues: ({})
  property var settingsDefaults: ({})
  property string settingsDatabase: ""
  property bool settingsLoaded: false
  property int settingsIndex: 0
  // Editing a text setting. The typed text lives here until Enter sends it.
  property bool settingsEditing: false
  property string settingsEditText: ""
  // A change waits a moment before it is written, so holding → through a
  // list of presets writes once, at the end, rather than at every step.
  property string pendingKey: ""
  property var pendingValue: null

  function duration(seconds, zero) {
    var s = Number(seconds)
    if (s === 0 && zero) return zero
    if (s % 86400 === 0) return (s / 86400) + (s === 86400 ? " day" : " days")
    if (s % 3600 === 0) return (s / 3600) + " h"
    if (s >= 60 && s % 60 === 0) return (s / 60) + " min"
    return s + " s"
  }

  function seconds(value) {
    return Number(value).toFixed(2).replace(/0$/, "") + " s"
  }

  // In the order they are drawn. `presets` are what ← and → step through; a
  // value set by hand to something between them still steps to its neighbours.
  readonly property var settingsRows: {
    var v = root.settingsValues
    var db = root.settingsDatabase
    return [
      { key: "database", section: "VAULT", glyph: "󰆼", label: "Database", kind: "database",
        display: db ? db.split("/").pop() : "none selected" },
      { key: "idle_timeout", section: "", glyph: "󰌾", label: "Lock after inactivity", kind: "number",
        presets: [0, 60, 300, 600, 900, 1800, 3600, 7200, 14400, 28800, 86400],
        display: root.duration(v.idle_timeout, "never") },
      { key: "clipboard_clear", section: "CLIPBOARD", glyph: "󰅌", label: "Clear a copied field after", kind: "number",
        presets: [5, 10, 15, 20, 30, 45, 60, 90, 120],
        display: root.duration(v.clipboard_clear) },
      { key: "remember_for", section: "PICKER", glyph: "󰑐", label: "Reopen where you left off for", kind: "number",
        presets: [0, 30, 60, 120, 300, 600, 1800, 3600],
        display: root.duration(v.remember_for, "never") },
      { key: "frecency", section: "", glyph: "󰄨", label: "Most used first", kind: "bool",
        display: v.frecency ? "on" : "off" },
      { key: "max_results", section: "", glyph: "󰒺", label: "Results kept", kind: "number",
        presets: [20, 40, 60, 100, 200, 500, 1000],
        display: String(v.max_results) },
      { key: "custom_attributes", section: "", glyph: "󰓹", label: "Offer additional attributes", kind: "bool",
        display: v.custom_attributes ? "on" : "off" },
      { key: "search_notes", section: "", glyph: "󰠮", label: "Keep matches found only in notes", kind: "bool",
        display: v.search_notes ? "on" : "off" },
      { key: "paste_key", section: "TYPING", glyph: "󰌌", label: "Paste key", kind: "text",
        presets: ["shift+Insert", "ctrl+v", "ctrl+shift+v"],
        display: String(v.paste_key || "") },
      { key: "fill_sequence", section: "", glyph: "󰌑", label: "Ctrl+Enter types", kind: "text",
        presets: ["{USERNAME}{TAB}{PASSWORD}", "{USERNAME}{TAB}{PASSWORD}{ENTER}",
                  "{USERNAME}{ENTER}{PASSWORD}{ENTER}"],
        display: String(v.fill_sequence || "") },
      { key: "pre_type_delay", section: "", glyph: "󰔟", label: "Wait before typing", kind: "delay",
        display: root.seconds(v.pre_type_delay) },
      { key: "fill_step_delay", section: "", glyph: "󰔟", label: "Wait between fill steps", kind: "delay",
        display: root.seconds(v.fill_step_delay) }
    ]
  }

  readonly property var currentSetting:
    root.view === "settings" ? (root.settingsRows[root.settingsIndex] || null) : null

  function isDefault(key) {
    if (key === "database" || !root.settingsLoaded) return true
    return String(root.settingsValues[key]) === String(root.settingsDefaults[key])
  }

  function showSettings() {
    root.flushSetting()
    root.settingsEditing = false
    root.view = "settings"
    root.notice = ""
    settingsProc.running = false
    settingsProc.running = true
  }

  function leaveSettings() {
    root.flushSetting()
    root.settingsEditing = false
    root.notice = ""
    root.view = "results"
  }

  function applySettings(raw) {
    var reply = {}
    try { reply = JSON.parse(raw) } catch (e) { reply = {} }
    if (!reply.ok) {
      root.notice = reply.error ? String(reply.error) : "Could not read the settings"
      // Whatever was shown may no longer be true: ask again.
      if (root.settingsLoaded) settingsProc.running = true
      return
    }
    // A change still waiting to be written stays on screen as it is.
    var values = reply.values || {}
    if (root.pendingKey) values[root.pendingKey] = root.pendingValue
    root.settingsValues = values
    root.settingsDefaults = reply.defaults || {}
    root.settingsDatabase = String(reply.database || "")
    root.settingsLoaded = true
    if (values.remember_for !== undefined) root.rememberFor = Number(values.remember_for)
  }

  function moveSetting(delta) {
    root.flushSetting()
    var n = root.settingsRows.length
    root.settingsIndex = (root.settingsIndex + delta + n) % n
  }

  // Shown at once, written a moment later.
  function changeSetting(key, value) {
    if (root.pendingKey && root.pendingKey !== key) root.flushSetting()
    var next = {}
    for (var k in root.settingsValues) next[k] = root.settingsValues[k]
    next[key] = value
    root.settingsValues = next
    root.pendingKey = key
    root.pendingValue = value
    root.notice = ""
    setDebounce.restart()
  }

  function flushSetting() {
    setDebounce.stop()
    if (!root.pendingKey) return
    var key = root.pendingKey, value = root.pendingValue
    root.pendingKey = ""
    root.pendingValue = null
    // A Process cannot be queued: each write is one detached call, and the
    // reply that matters is the settings read that follows it.
    setProc.running = false
    setProc.command = [root.ctlPath, "set", key, String(value)]
    setProc.running = true
  }

  function stepPreset(list, current, dir) {
    if (dir > 0) {
      for (var i = 0; i < list.length; i++) if (list[i] > current) return list[i]
    } else {
      for (var j = list.length - 1; j >= 0; j--) if (list[j] < current) return list[j]
    }
    return current
  }

  // ← and →.
  function adjustSetting(dir) {
    var row = root.currentSetting
    if (!row || !root.settingsLoaded) return
    var value = root.settingsValues[row.key]
    if (row.kind === "bool") root.changeSetting(row.key, !value)
    else if (row.kind === "number") {
      var next = root.stepPreset(row.presets, Number(value), dir)
      if (next !== Number(value)) root.changeSetting(row.key, next)
    } else if (row.kind === "delay") {
      var d = Math.round((Number(value) + dir * 0.05) * 100) / 100
      d = Math.max(0, Math.min(2, d))
      if (d !== Number(value)) root.changeSetting(row.key, d)
    } else if (row.kind === "text") {
      var at = row.presets.indexOf(String(value))
      var n = row.presets.length
      var to = at < 0 ? (dir > 0 ? 0 : n - 1) : (at + dir + n) % n
      root.changeSetting(row.key, row.presets[to])
    }
  }

  // Enter.
  function activateSetting() {
    var row = root.currentSetting
    if (!row) return
    if (row.kind === "database") root.configure()
    else if (!root.settingsLoaded) return
    else if (row.kind === "bool") root.adjustSetting(1)
    else if (row.kind === "text") {
      root.settingsEditText = String(root.settingsValues[row.key] || "")
      root.settingsEditing = true
    }
  }

  function commitEdit() {
    var row = root.currentSetting
    root.settingsEditing = false
    if (!row || root.settingsEditText === String(root.settingsValues[row.key])) return
    root.changeSetting(row.key, root.settingsEditText)
    root.flushSetting()
  }

  function resetSetting() {
    var row = root.currentSetting
    if (!row || row.key === "database" || root.isDefault(row.key)) return
    root.changeSetting(row.key, root.settingsDefaults[row.key])
  }

  function settingsKey(event) {
    var k = event.key
    if (root.settingsEditing) {
      if (k === Qt.Key_Escape) root.settingsEditing = false
      else if (k === Qt.Key_Return || k === Qt.Key_Enter) root.commitEdit()
      else if (k === Qt.Key_Backspace) root.settingsEditText = root.settingsEditText.slice(0, -1)
      else if (event.text && event.text.length === 1 && root.settingsEditText.length < 64
               && event.text.charCodeAt(0) >= 32 && event.text.charCodeAt(0) !== 127)
        root.settingsEditText += event.text
      return
    }
    if (k === Qt.Key_Escape || k === Qt.Key_Left && root.currentSetting
        && root.currentSetting.kind === "database") root.leaveSettings()
    else if (k === Qt.Key_Down || k === Qt.Key_Tab) root.moveSetting(1)
    else if (k === Qt.Key_Up || k === Qt.Key_Backtab) root.moveSetting(-1)
    else if (k === Qt.Key_Right) root.adjustSetting(1)
    else if (k === Qt.Key_Left) root.adjustSetting(-1)
    else if (k === Qt.Key_Return || k === Qt.Key_Enter || k === Qt.Key_Space) root.activateSetting()
    else if (k === Qt.Key_Delete) root.resetSetting()
  }

  function open(payloadJson) {
    // FIRST, before the layer surface exists. A layer-shell surface does not
    // become Hyprland's active window, so asking afterwards has been correct
    // in practice -- but "correct in practice" is not a thing to rely on for
    // the one value that decides where a password lands.
    targetProc.running = false
    targetProc.running = true
    root.opened = true
    var kept = root.context
    var age = kept ? Date.now() - kept.at : -1
    root.restoring = kept && age >= 0 && age < root.rememberFor * 1000 ? kept : null
    root.context = null
    root.filterText = root.restoring ? root.restoring.filter : ""
    root.querySelected = root.filterText !== ""
    root.selectedIndex = 0
    root.view = "results"
    root.actionRow = null
    root.notice = ""
    root.unlockOffered = false
    root.totalMatches = 0
    root.shownMatches = 0
    resultModel.clear()
    root.settingsEditing = false
    var payload = {}
    try { payload = JSON.parse(payloadJson || "{}") } catch (e) { payload = {} }
    // The bar icon's right click. What was being restored is dropped: the
    // settings are what was asked for.
    if (payload && payload.view === "settings") {
      root.restoring = null
      root.filterText = ""
      root.querySelected = false
      root.showSettings()
    }
    root.refresh()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  // Called by the shell, for the key that opened the picker among others.
  function close() {
    root.remember()
    root.opened = false
  }

  function remember() {
    if (!root.opened || !root.ready || !root.subject) return
    var action = root.currentAction
    root.context = { at: Date.now(), filter: root.filterText,
                     entryPath: String(root.subject.entryPath), view: root.view,
                     action: action ? root.actionKey(action) : "",
                     totp: root.totpState, attributes: root.attributeNames }
  }

  function forget() {
    root.context = null
    root.restoring = null
    root.querySelected = false
  }

  // Runs once, on the reply to the restored query. An entry that is no longer
  // in it leaves you in the results, on the first row.
  function restore() {
    var kept = root.restoring
    root.restoring = null
    if (!kept || kept.filter !== root.filterText) return
    for (var i = 0; i < resultModel.count; i++) {
      if (resultModel.get(i).entryPath !== kept.entryPath) continue
      root.selectedIndex = i
      resultList.positionViewAtIndex(i, ListView.Contain)
      if (kept.view !== "actions") return
      root.showActions()
      // What was known of it, so the cursor can be put back at once rather
      // than jump when the agent has answered.
      root.totpState = kept.totp
      root.attributeNames = kept.attributes
      root.pointAt(kept.action)
      return
    }
  }

  function actionKey(action) { return action.field || action.id }

  function pointAt(key) {
    for (var i = 0; i < root.actions.length; i++)
      if (root.actionKey(root.actions[i]) === key && root.actions[i].on) {
        root.actionIndex = i
        return
      }
    root.actionIndex = 0
  }

  function dismiss() {
    root.flushSetting()
    root.settingsEditing = false
    root.remember()
    root.opened = false
    resultModel.clear()
    root.filterText = ""
    root.view = "results"
    root.actionRow = null
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide((root.manifest && root.manifest.id) || "mkelk.keepass-picker")
  }

  function toggle() {
    // While pinentry is up this surface is deliberately hidden. Summoning it
    // again would put it back in front of the prompt and steal the keyboard a
    // second time.
    if (root.busy) return
    if (root.opened) root.dismiss()
    else root.open("{}")
  }

  function refresh() {
    statusProc.running = false
    statusProc.running = true
  }

  function applyStatus(raw) {
    var reply = {}
    try { reply = JSON.parse(raw) } catch (e) { reply = {} }
    if (reply.state) root.state = String(reply.state)
    else if (reply.error) { root.state = "unknown"; root.notice = String(reply.error) }
    root.unlockedFor = Number(reply.unlocked_for || 0)
    if (reply.remember_for !== undefined) root.rememberFor = Number(reply.remember_for)
    if (root.state !== "unlocked") {
      if (root.restoring) root.filterText = ""
      root.forget()
    }
    // An unlocked vault with nothing typed should show your most-used, not a
    // blank list — that is what makes the common case need no typing at all.
    if (root.state === "unlocked") root.runSearch()
    else if (root.state === "locked" && root.opened && !root.busy && !root.unlockOffered
             && root.view !== "settings") {
      root.unlockOffered = true
      root.unlock()
    }
  }

  function applyTarget(raw) {
    var reply = {}
    try { reply = JSON.parse(raw) } catch (e) { reply = {} }
    var w = reply.window || {}
    root.targetAddress = w.address ? String(w.address) : ""
    root.targetTitle = String(w.title || "")
    root.targetApp = String(w.app || "")
  }

  function setFilter(next) {
    root.forget()
    root.view = "results"
    root.filterText = next
    root.selectedIndex = 0
    if (root.ready) searchDebounce.restart()
  }

  function runSearch() {
    if (!root.ready) { resultModel.clear(); return }
    searchProc.running = false
    searchProc.command = [root.ctlPath, "search", root.filterText]
    searchProc.running = true
  }

  function applyResults(raw) {
    var reply = {}
    try { reply = JSON.parse(raw) } catch (e) { reply = {} }

    if (reply.state && reply.state !== "unlocked") {
      root.state = String(reply.state)
      root.forget()
      root.view = "results"
      resultModel.clear()
      return
    }

    resultModel.clear()
    var entries = reply.entries || []
    for (var i = 0; i < entries.length; i++) {
      var row = entries[i]
      resultModel.append({
        entryPath: String(row.path),
        title: String(row.title),
        group: String(row.group),
        // Username and URL are shown because a title alone often cannot tell
        // two entries apart — a vault can hold three entries titled with the
        // same person's name that differ only by the phone number in their
        // username. Neither is a secret. NOTES ARE NEVER FETCHED OR SHOWN: they routinely hold PINs,
        // PUKs and recovery codes.
        username: String(row.username || ""),
        url: String(row.url || ""),
        // Which field the search actually hit, so a lookalike URL cannot pass
        // for the real entry.
        why: String(row.why || "title"),
        // Epoch seconds, or 0 for an entry you have not used yet.
        lastUsed: Number(row.last_used || 0)
      })
    }
    root.totalMatches = reply.total || resultModel.count
    root.shownMatches = resultModel.count
    root.selectedIndex = resultModel.count > 0 ? 0 : -1
    root.notice = ""
    root.restore()
  }

  // Vault titles carry leading spaces and dashes -- "  - Backup codes", " router".
  // Rendered verbatim they ragged the left edge of the list, which was the
  // single most visible flaw. Display only: the entry path is untouched.
  function cleanTitle(text) {
    var trimmed = String(text).replace(/^[\s\-\u2013\u2014·•]+/, "")
    return trimmed || String(text)
  }

  function escapeHtml(text) {
    return String(text).replace(/&/g, "&amp;")
                       .replace(/</g, "&lt;")
                       .replace(/>/g, "&gt;")
  }

  // Only the characters you actually typed go accent. Nothing else explained
  // why a short title with your term in the middle outranks a long one that
  // starts with it.
  //
  // Escaped on the way in: a title is vault content, and StyledText would
  // otherwise treat an angle bracket in it as markup.
  function highlight(text, term) {
    var plain = String(text)
    if (!term) return root.escapeHtml(plain)
    var at = plain.toLowerCase().indexOf(String(term).toLowerCase())
    if (at < 0) return root.escapeHtml(plain)
    return root.escapeHtml(plain.slice(0, at))
         + "<font color=\"" + root.keyColor + "\">"
         + root.escapeHtml(plain.slice(at, at + term.length))
         + "</font>"
         + root.escapeHtml(plain.slice(at + term.length))
  }

  // What can be done with an entry, in the order it is drawn. `keys` is the
  // shortcut that does the same from the results, so this list is also where
  // the shortcuts are learned.
  //
  // `on: false` dims a row and skips it. It is never removed: the rows below
  // would move, and a place you have learned is worth keeping.
  readonly property var actions: {
    var r = root.actionRow
    if (!r) return []
    var user = r.username !== ""
    var totp = root.totpState !== "no"
    var url = root.webUrl(r.url) !== ""
    var list = [
      { id: "type-password", section: "TYPE INTO " + root.targetLabel.toUpperCase(),
        glyph: "󰌆", label: "Password", keys: "Enter", on: true },
      { id: "type-username", section: "", glyph: "󰀄", label: "Username",
        keys: "Shift+Enter", on: user },
      { id: "type-both", section: "", glyph: "󰌌", label: "Username, Tab, password",
        keys: "Ctrl+Enter", on: user },
      { id: "type-totp", section: "", glyph: "󰔛", label: "TOTP code",
        keys: "Alt+Enter", on: totp },
      { id: "copy-username", section: "COPY", glyph: "󰀄", label: "Username",
        keys: "Ctrl+B", on: user },
      { id: "copy-password", section: "", glyph: "󰌆", label: "Password",
        keys: "Ctrl+C", on: true },
      { id: "copy-totp", section: "", glyph: "󰔛", label: "TOTP code",
        keys: "Ctrl+T", on: totp },
      { id: "open-url", section: "OPEN", glyph: "󰖟", label: "Website",
        keys: "Ctrl+U", on: url },
      { id: "open-copy", section: "", glyph: "󰖟", label: "Website, and copy the password",
        keys: "Ctrl+P", on: url }
    ]
    // Last, because they arrive a moment after the view opens: nothing above
    // them moves.
    return list.concat(root.attributeNames.map(function(name, i) {
      return { id: "attribute", field: "attr:" + name, glyph: "󰓹", label: name,
               section: i === 0 ? "ADDITIONAL ATTRIBUTES" : "",
               keys: "Enter / Ctrl+C", on: true }
    }))
  }

  readonly property var currentAction:
    root.view === "actions" ? (root.actions[root.actionIndex] || null) : null

  function showActions() {
    var r = root.currentRow
    if (!root.ready || !r) return
    root.actionRow = { entryPath: String(r.entryPath), title: String(r.title),
                       username: String(r.username), url: String(r.url),
                       lastUsed: Number(r.lastUsed) }
    root.actionIndex = 0
    root.totpState = "unknown"
    root.attributeNames = []
    root.view = "actions"
    detailsProc.running = false
    detailsProc.command = [root.ctlPath, "details", root.actionRow.entryPath]
    detailsProc.running = true
  }

  function applyDetails(raw) {
    var reply = {}
    try { reply = JSON.parse(raw) } catch (e) { reply = {} }
    // An answer about the entry before this one says nothing about this one.
    if (!reply.ok || !root.actionRow || reply.entry !== root.actionRow.entryPath) return
    root.totpState = reply.totp ? "yes" : "no"
    // By name, not by position: the list may differ from a remembered one.
    var key = root.currentAction ? root.actionKey(root.currentAction) : ""
    root.attributeNames = (reply.attributes || []).map(String)
    root.pointAt(key)
    if (root.actions[root.actionIndex] && !root.actions[root.actionIndex].on) root.selectAction(1)
  }

  function selectAction(delta) {
    var n = root.actions.length
    for (var step = 1; step <= n; step++) {
      var at = (root.actionIndex + delta * step + n * step) % n
      if (root.actions[at].on) { root.actionIndex = at; return }
    }
  }

  function run(action) {
    var id = action.id
    if (id === "attribute") root.deliver("insert", action.field)
    else if (id === "type-password") root.deliver("insert", "Password")
    else if (id === "type-username") root.deliver("insert", "UserName")
    else if (id === "type-both") root.deliver("fill")
    else if (id === "type-totp") root.deliver("insert", "TOTP")
    else if (id === "copy-username") root.copyField("UserName")
    else if (id === "copy-password") root.copyField("Password")
    else if (id === "copy-totp") root.copyField("TOTP")
    else if (id === "open-url") root.openUrl(false)
    else if (id === "open-copy") root.openUrl(true)
  }

  // "unlocked 4m", the way the shipped plugins state a live connection.
  function shortAge(seconds) {
    var mins = Math.floor(Number(seconds) / 60)
    if (mins < 1) return "unlocked just now"
    if (mins < 60) return "unlocked " + mins + "m"
    return "unlocked " + Math.floor(mins / 60) + "h"
  }

  // "chromium", "org.gnome.Nautilus" -> "Chromium", "Nautilus". The class is
  // never the whole label and never explains a key -- it only names the app
  // the picker is about to type into.
  //
  // A Chromium-family web app is the one case where the class DOES carry a
  // host: "chrome-mail.google.com__mail_u_0_-Profile_1". Taking the last
  // dotted segment of that gave "Com__mail_u_0_-Profile_1". The host is both
  // readable and exactly what the field wants to say, so it wins.
  function prettyApp(name) {
    var raw = String(name)
    var webApp = raw.match(/^[a-z]+-([a-z0-9][a-z0-9.-]*)__/i)
    if (webApp) return webApp[1]
    var bare = raw.split(".").pop()
    return bare ? bare.charAt(0).toUpperCase() + bare.slice(1) : ""
  }

  // The app, and only the app.
  //
  // The design asks for "Chromium — adwords.google.com". That cannot be built:
  // `hyprctl activewindow` returns a window's class and title and NOTHING
  // else -- there is no URL anywhere in it, and a browser's title is its page
  // name ("Omarchy password manager plugin"), not its host. Reading a real
  // host would take a browser extension or AT-SPI, and this plugin takes
  // neither.
  //
  // So the field says the one thing it can say truthfully and completely: the
  // app that will receive the keystrokes. That is also the distinction the
  // field exists for -- browser or terminal -- and it never truncates, which
  // the page title did.
  readonly property string targetLabel: {
    var app = root.prettyApp(root.targetApp)
    if (app) return app
    return root.targetTitle || "no window focused"
  }

  // The row under the cursor.
  readonly property var currentRow:
    (root.selectedIndex >= 0 && root.selectedIndex < resultModel.count)
      ? resultModel.get(root.selectedIndex) : null

  // What a key acts on: the entry whose actions are open, else the cursor's.
  readonly property var subject: root.view === "actions" ? root.actionRow : root.currentRow

  // "3 days ago". Coarse on purpose: it is settling which of three
  // identically named entries is the live one, and an exact timestamp is more
  // digits than that question needs.
  function relativeTime(epochSeconds) {
    if (!epochSeconds) return "never"
    var secs = Math.max(0, Date.now() / 1000 - epochSeconds)
    if (secs < 90) return "just now"
    var mins = Math.round(secs / 60)
    if (mins < 60) return mins + (mins === 1 ? " minute ago" : " minutes ago")
    var hours = Math.round(mins / 60)
    if (hours < 24) return hours + (hours === 1 ? " hour ago" : " hours ago")
    var days = Math.round(hours / 24)
    if (days < 31) return days + (days === 1 ? " day ago" : " days ago")
    var months = Math.round(days / 30)
    if (months < 18) return months + (months === 1 ? " month ago" : " months ago")
    return Math.round(days / 365) + " years ago"
  }

  // Only http and https. The URL comes out of the vault, and xdg-open will
  // cheerfully hand a file:// or a custom scheme to whatever claims it.
  function webUrl(raw) {
    var url = String(raw)
    if (!url) return ""
    if (/^https?:\/\//i.test(url)) return url
    if (/^[a-z][a-z0-9+.-]*:/i.test(url)) return ""   // some other scheme: no
    return "https://" + url
  }

  function openUrl(andCopy) {
    var row = root.subject
    var url = row ? root.webUrl(row.url) : ""
    if (!url) return
    if (andCopy) Quickshell.execDetached(root.ctl(["copy", String(row.entryPath), "Password"]))
    root.dismiss()
    // The absolute path: the shell's PATH has user-writable directories ahead
    // of /usr/bin, and this is the one program the plugin runs that the agent
    // does not resolve for it.
    Quickshell.execDetached({ command: ["/usr/bin/xdg-open", url],
                              clearEnvironment: true, environment: root.ctlEnvironment })
  }

  // The agent puts it on the clipboard and says so; the value never comes here.
  function copyField(field) {
    if (!root.ready || !root.subject) return
    var entryPath = String(root.subject.entryPath)
    root.dismiss()
    Quickshell.execDetached(root.ctl(["copy", entryPath, field]))
  }

  // Hosts are what you recognise; the scheme and path are noise at this size.
  function shortUrl(url) {
    var text = String(url).replace(/^[a-z]+:\/\//i, "").replace(/^www\./i, "")
    var slash = text.indexOf("/")
    if (slash > 0) text = text.substring(0, slash)
    return text
  }

  function select(delta) {
    if (resultModel.count === 0) return
    root.selectedIndex = (root.selectedIndex + delta + resultModel.count) % resultModel.count
    resultList.positionViewAtIndex(root.selectedIndex, ListView.Contain)
  }

  function move(delta) {
    root.querySelected = false
    if (root.view === "actions") root.selectAction(delta)
    else root.select(delta)
  }

  // Dismiss FIRST, then type. That order is what returns keyboard focus to the
  // window the credential is meant for. The captured address travels with the
  // request so the agent can refuse if focus moved in between.
  function deliver(mode, field) {
    if (!root.ready || !root.subject) return
    var entryPath = String(root.subject.entryPath)
    var target = root.targetAddress
    root.dismiss()
    if (mode === "fill")
      Quickshell.execDetached(root.ctl(["fill", entryPath, target]))
    else
      Quickshell.execDetached(root.ctl(["insert", entryPath, field || "Password", target]))
  }

  // Step aside for pinentry.
  //
  // This surface is layer-shell on the Overlay layer with EXCLUSIVE keyboard
  // focus, so a normal toplevel — which pinentry is — renders behind it and
  // receives no keystrokes. Left as it was, the unlock prompt was visible but
  // untypeable.
  //
  // omarchy.polkit and omarchy.lock avoid this by drawing their own password
  // field in QML. That is not open to us: the master password would then live
  // in the long-lived, unsandboxed shell heap, which is the one thing this
  // plugin is built to avoid. So the overlay hides itself instead, and comes
  // back when the agent is done.
  //
  // `opened = false` rather than dismiss(): it drops the layer surface and the
  // focus grab, but leaves the component loaded so unlockProc's callback still
  // has somewhere to land.
  function unlock() {
    root.busy = true
    root.opened = false
    unlockProc.running = false
    unlockProc.running = true
  }

  function reopenAfterUnlock() {
    root.busy = false
    root.opened = true
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function configure() {
    root.dismiss()
    Quickshell.execDetached([root.ctlPath, "configure"])
  }

  // Enter means "do the obvious next thing". Before the vault is open that is
  // choosing a database or unlocking; after it, it is the password — always,
  // in every window.
  function activate() {
    if (root.state === "no-database" || root.state === "missing-database") root.configure()
    else if (root.state === "locked") root.unlock()
    else if (root.ready) root.deliver("insert", "Password")
  }

  // Footer text is StyledText so the key names can carry the accent colour.
  // Without that the footer was caption-sized dim text sitting under a row of
  // caption-sized dim text, and read as one more entry rather than as chrome.
  readonly property string keyColor: Commons.Color.accent

  function key(name) {
    return "<font color=\"" + root.keyColor + "\">" + name + "</font>"
  }

  // The few keys that matter in this view. The rest are in the actions, each
  // beside what it does.
  readonly property var footerHints: {
    if (root.view === "settings") {
      var row = root.currentSetting
      if (root.settingsEditing)
        return [{ name: "Enter", what: "save" }, { name: "Esc", what: "cancel" }]
      var hints = []
      if (row && row.kind === "database") hints.push({ name: "Enter", what: "choose" })
      else if (row && row.kind === "bool") hints.push({ name: "Enter", what: "switch" })
      else if (row && row.kind === "text") hints.push({ name: "←→", what: "presets" },
                                                      { name: "Enter", what: "edit" })
      else hints.push({ name: "←→", what: "change" })
      if (row && !root.isDefault(row.key)) hints.push({ name: "Del", what: "default" })
      hints.push({ name: "Esc", what: "back" })
      return hints
    }
    if (!root.ready) return root.busy || root.state === "unknown" ? []
                          : [{ name: "Ctrl+,", what: "settings" }]
    if (root.currentAction && root.currentAction.field)
      return [{ name: "Enter",  what: "type it" },
              { name: "Ctrl+C", what: "copy it" },
              { name: "←",      what: "results" }]
    if (root.view === "actions")
      return [{ name: "Enter", what: "run" },
              { name: "←",     what: "results" },
              { name: "Esc",   what: "back" }]
    if (resultModel.count === 0) return []
    return [{ name: "Enter",      what: "password" },
            { name: "Ctrl+Enter", what: "both" },
            { name: "→",          what: "all actions" },
            { name: "Ctrl+L",     what: "lock" },
            { name: "Ctrl+,",     what: "settings" }]
  }

  // Never drawn. They exist so rowHeight is the height of a real title over a
  // real username in the real font, which is what lets the list be sized to a
  // whole number of rows.
  Text {
    id: titleMetrics
    visible: false
    text: "Ag"
    font.family: root.fontFamily
    font.pixelSize: Style.font.body
  }

  Text {
    id: userMetrics
    visible: false
    text: "Ag"
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
  }

  ListModel { id: resultModel }

  Timer {
    id: searchDebounce
    interval: 70
    onTriggered: root.runSearch()
  }

  Process {
    id: statusProc
    command: [root.ctlPath, "status"]
    clearEnvironment: true
    environment: root.ctlEnvironment
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applyStatus(text) }
  }

  Process {
    id: targetProc
    command: [root.ctlPath, "target"]
    clearEnvironment: true
    environment: root.ctlEnvironment
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applyTarget(text) }
  }

  Process {
    id: searchProc
    clearEnvironment: true
    environment: root.ctlEnvironment
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applyResults(text) }
  }

  Process {
    id: detailsProc
    clearEnvironment: true
    environment: root.ctlEnvironment
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applyDetails(text) }
  }

  Process {
    id: settingsProc
    command: [root.ctlPath, "settings"]
    clearEnvironment: true
    environment: root.ctlEnvironment
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applySettings(text) }
  }

  Process {
    id: setProc
    clearEnvironment: true
    environment: root.ctlEnvironment
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applySettings(text) }
  }

  Timer {
    id: setDebounce
    interval: 400
    onTriggered: root.flushSetting()
  }

  Process {
    id: lockProc
    command: [root.ctlPath, "lock"]
    clearEnvironment: true
    environment: root.ctlEnvironment
  }

  Process {
    id: unlockProc
    command: [root.ctlPath, "unlock"]
    clearEnvironment: true
    environment: root.ctlEnvironment
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var reply = {}
        try { reply = JSON.parse(text) } catch (e) { reply = {} }
        if (reply.ok) {
          root.state = "unlocked"
          root.notice = ""
          root.reopenAfterUnlock()
          root.runSearch()
        } else {
          // Cancelling pinentry lands here too, which is why this reopens
          // rather than staying invisible: a keystroke that appears to do
          // nothing is worse than an error you can read.
          root.notice = reply.error ? String(reply.error) : "Could not unlock"
          root.reopenAfterUnlock()
          root.refresh()
        }
      }
    }
  }

  PanelWindow {
    id: panel
    visible: root.opened
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "keepass-picker"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
    exclusionMode: ExclusionMode.Ignore

    Rectangle { anchors.fill: parent; color: root.scrim }
    MouseArea { anchors.fill: parent; onClicked: root.dismiss() }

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
        focus: true

        Keys.priority: Keys.BeforeItem
        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Comma && (event.modifiers & Qt.ControlModifier)
              && !root.busy) {
            if (root.view === "settings") root.leaveSettings()
            else root.showSettings()
            event.accepted = true
            return
          }
          if (root.view === "settings") {
            root.settingsKey(event)
            event.accepted = true
            return
          }
          if (event.key === Qt.Key_Escape) {
            if (root.view === "actions") root.view = "results"
            else if (root.filterText) root.setFilter("")
            else { root.dismiss(); root.forget() }   // leaving on purpose
            event.accepted = true
          } else if (event.key === Qt.Key_Down) {
            root.move(1); event.accepted = true
          } else if (event.key === Qt.Key_Up) {
            root.move(-1); event.accepted = true
          } else if (event.key === Qt.Key_Right) {
            if (root.view === "results") root.showActions()
            event.accepted = true
          } else if (event.key === Qt.Key_Left) {
            root.view = "results"; event.accepted = true
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            // Enter delivers; the modifier picks the field. One rule, and the
            // same rule in every window. Alone in the actions, it runs the
            // one under the cursor.
            if (event.modifiers & Qt.ControlModifier) root.deliver("fill")
            else if (event.modifiers & Qt.ShiftModifier) root.deliver("insert", "UserName")
            else if (event.modifiers & Qt.AltModifier) root.deliver("insert", "TOTP")
            else if (root.view === "actions") root.run(root.currentAction)
            else root.activate()
            event.accepted = true
          } else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
            // What a picker normally does with Tab. It used to paste the
            // username, which is an arbitrary meaning for a key that means
            // "next" everywhere else.
            root.move((event.modifiers & Qt.ShiftModifier) ? -1 : 1)
            event.accepted = true
          } else if (event.key === Qt.Key_U && (event.modifiers & Qt.ControlModifier)) {
            root.openUrl(false)
            event.accepted = true
          } else if (event.key === Qt.Key_P && (event.modifiers & Qt.ControlModifier)) {
            root.openUrl(true)
            event.accepted = true
          } else if (event.key === Qt.Key_B && (event.modifiers & Qt.ControlModifier)) {
            root.copyField("UserName")
            event.accepted = true
          } else if (event.key === Qt.Key_C && (event.modifiers & Qt.ControlModifier)) {
            // The password, unless the cursor is on an additional attribute:
            // those have no shortcut of their own, and the footer says so.
            root.copyField(root.currentAction && root.currentAction.field || "Password")
            event.accepted = true
          } else if (event.key === Qt.Key_T && (event.modifiers & Qt.ControlModifier)) {
            root.copyField("TOTP")
            event.accepted = true
          } else if (event.key === Qt.Key_L && (event.modifiers & Qt.ControlModifier)) {
            lockProc.running = true
            root.dismiss()
            root.forget()
            event.accepted = true
          } else if (event.key === Qt.Key_Backspace) {
            if (root.filterText) root.setFilter(root.querySelected ? "" : root.filterText.slice(0, -1))
            event.accepted = true
          } else if (event.text && event.text.length === 1
                     && event.text.charCodeAt(0) >= 32 && event.text.charCodeAt(0) !== 127) {
            root.setFilter((root.querySelected ? "" : root.filterText) + event.text)
            event.accepted = true
          }
        }

        // Three blocks, not one Column.
        //
        // A Column made the results area compute its own height by subtracting
        // everything above and below it, and that sum disagreed with the one
        // cardHeight used -- by about a row and a half, which is where the
        // empty band between the last row and the footer rule came from. The
        // header sits at the top, the footer at the bottom, and the list takes
        // exactly what is between them.
        Item {
          id: content
          anchors.fill: parent
          anchors.topMargin: card.contentTopInset
          anchors.rightMargin: card.contentRightInset
          anchors.bottomMargin: card.contentBottomInset
          anchors.leftMargin: card.contentLeftInset

        Column {
          id: topBlock
          anchors.top: parent.top
          anchors.left: parent.left
          anchors.right: parent.right
          spacing: root.contentSpacing

          // Header: the filter, or its placeholder. Plain Text, per the
          // shipped overlays — the key catcher above owns the keyboard.
          Rectangle {
            width: parent.width
            height: root.headerHeight
            color: "transparent"

            Text {
              id: searchGlyph
              anchors.left: parent.left
              anchors.leftMargin: root.markerInset
              anchors.verticalCenter: parent.verticalCenter
              width: root.glyphColumn
              horizontalAlignment: Text.AlignHCenter
              text: root.view === "settings" ? "󰒓" : "󰍉"
              color: root.foreground
              opacity: 0.45
              font.family: root.fontFamily
              font.pixelSize: Style.font.heading
            }

            Rectangle {
              visible: root.querySelected && root.view !== "settings"
              anchors.left: queryText.left
              anchors.verticalCenter: queryText.verticalCenter
              width: Math.min(queryText.contentWidth, queryText.width)
              height: queryText.contentHeight
              color: Commons.Color.accent
              opacity: 0.3
            }

            Text {
              id: queryText
              textFormat: Text.PlainText
              anchors.left: searchGlyph.right
              anchors.leftMargin: root.glyphGap
              anchors.right: countLabel.left
              anchors.rightMargin: Style.spacing.md
              anchors.verticalCenter: parent.verticalCenter
              text: root.view === "settings" ? "Settings"
                  : root.filterText || (root.ready ? "Search the vault…" : "KeePass")
              color: root.foreground
              opacity: root.filterText || root.view === "settings" ? 1 : 0.58
              font.family: root.fontFamily
              font.pixelSize: Style.font.heading
              // One line, always. A long placeholder in a narrow card would
              // otherwise take a second one and push the list down.
              maximumLineCount: 1
              elide: Text.ElideRight
            }

            // The vault is live, and for how long it has been.
            Text {
              id: countLabel
              textFormat: Text.PlainText
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              visible: root.ready && root.view !== "settings"
              text: root.shortAge(root.unlockedFor)
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
            }
          }

          // A rule under the search row, spanning both columns. Without it the
          // list started hard against the header with nothing to separate the
          // thing you type from the thing you are choosing.
          Item {
            id: headerRule
            width: parent.width
            height: Style.spacing.sm
            visible: root.ready || root.view === "settings"

            PanelSeparator {
              width: parent.width
              anchors.verticalCenter: parent.verticalCenter
              strength: 0.18
            }
          }

          // What the list is, and where Enter sends the password. Typing it
          // into the wrong window is the expensive mistake, so the window is
          // named beside the results rather than left to be remembered.
          Item {
            width: parent.width
            height: listLabel.implicitHeight
            visible: root.ready && root.view === "results" && resultModel.count > 0

            Text {
              id: listLabel
              textFormat: Text.PlainText
              anchors.left: parent.left
              anchors.leftMargin: root.markerInset
              text: {
                if (!root.filterText) return "MOST USED"
                var n = root.totalMatches
                if (root.shownMatches < n) return root.shownMatches + " OF " + n + " MATCHES"
                return n === 1 ? "1 MATCH" : n + " MATCHES"
              }
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.letterSpacing: Style.font.caption * 0.1
            }

            Text {
              textFormat: Text.PlainText
              anchors.left: listLabel.right
              anchors.leftMargin: Style.spacing.xl
              anchors.right: parent.right
              anchors.rightMargin: Style.spacing.sm
              horizontalAlignment: Text.AlignRight
              text: "types into " + root.targetLabel
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
            }
          }

          // One line for whatever the picker is waiting on.
          Text {
            id: statusLine
            width: parent.width
            visible: root.view === "settings" ? root.notice.length > 0
                                              : !root.ready || root.notice.length > 0
            wrapMode: Text.WordWrap
            textFormat: Text.PlainText
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            text: {
              if (root.busy) return "Waiting for the master password…"
              if (root.notice) return root.notice
              if (root.state === "engine-missing") return "KeePassXC is not installed."
              if (root.state === "no-database") return "No database selected. Press Enter to choose one."
              if (root.state === "missing-database") return "The selected database is gone. Press Enter to choose another."
              if (root.state === "locked") return "Locked. Press Enter to unlock."   // after a cancel
              if (root.state === "unknown") return "Checking the vault…"
              return ""
            }
          }
        }

          Item {
            id: resultsArea
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: topBlock.bottom
            anchors.topMargin: root.contentSpacing
            anchors.bottom: bottomBlock.top
            anchors.bottomMargin: root.contentSpacing
            visible: root.ready || root.view === "settings"

            ListView {
              id: resultList
              anchors.left: parent.left
              anchors.top: parent.top
              anchors.right: parent.right
              visible: root.view === "results"
              // A whole number of rows. Anchored to the bottom it showed six
              // rows and the top half of a seventh, and a row cut through its
              // own glyphs is worse than no row.
              height: Math.max(root.rowHeight,
                               Math.floor(parent.height / root.rowHeight) * root.rowHeight)
              model: resultModel
              clip: true
              // Rows touch: the selection band IS the row, so a gap between
              // them would be a gap the band could not cover.
              spacing: 0
              boundsBehavior: Flickable.StopAtBounds
              currentIndex: root.selectedIndex

              delegate: Rectangle {
                id: rowItem
                width: resultList.width
                height: root.rowHeight
                // Square. Omarchy declares no radius for a list selection --
                // Style.cornerRadius is the CARD's -- and a rounded row inside
                // a rounded card reads as a second card.
                radius: 0
                color: index === root.selectedIndex ? root.selectedBackground : "transparent"

                // The cursor row changes its GROUND, not its ink. Recolouring
                // the text as well made the selected row the loudest thing on
                // screen and left the accent nothing quieter to mark.
                readonly property bool current: index === root.selectedIndex
                readonly property color primary: root.foreground
                readonly property color secondary: root.dim

                // A 2px accent on the cursor row. The filled background alone
                // reads as a block of colour; an edge tells you where you are
                // even at a glance.
                // Full height, flush left. Inset with a gap above and below it
                // read as a decoration on the row; running the whole height it
                // reads as the row's edge, which is what it is.
                Rectangle {
                  anchors.left: parent.left
                  anchors.top: parent.top
                  anchors.bottom: parent.bottom
                  width: root.barWidth
                  color: Commons.Color.accent
                  visible: rowItem.current
                }

                // A list marker, not a pictogram.
                //
                // This was a key glyph. At 12px type a key outline is noisier
                // than the text it labels, every row carried the same one so it
                // said nothing, and an icon at the head of a row reads as
                // something you could click. A bullet reads as what it is.
                Item {
                  id: rowMarker
                  anchors.left: parent.left
                  // Inside the band, past the bar's gutter. The band is the
                  // row's background and everything the row draws sits within
                  // it -- bar, marker and both lines as one unit.
                  anchors.leftMargin: root.markerInset
                  // On the two-line block, not on the row. The same thing now
                  // that the row is as tall as its content, but the block is
                  // what the marker belongs to.
                  anchors.verticalCenter: rowText.verticalCenter
                  width: root.glyphColumn
                  height: root.glyphColumn

                  Rectangle {
                    anchors.centerIn: parent
                    width: Style.space(5)
                    height: width
                    rotation: 45
                    color: rowItem.current ? Commons.Color.accent : root.faint
                  }
                }

                // Which field the search hit, when it was not the title. A
                // glyph rather than a sentence, so it costs the title nothing.
                Text {
                  id: whyGlyph
                  anchors.right: siteText.left
                  anchors.rightMargin: siteText.text ? Style.spacing.md : 0
                  anchors.verticalCenter: parent.verticalCenter
                  visible: model.why !== "title" && model.why !== "path"
                  text: model.why === "url" ? "󰖟"
                      : model.why === "username" ? "󰀄"
                      : "󰠮"
                  color: root.faint
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }

                // The site, which is what tells two accounts with the same
                // title apart. Capped, so it never costs the title its line.
                Text {
                  id: siteText
                  textFormat: Text.PlainText
                  anchors.right: parent.right
                  anchors.rightMargin: Style.spacing.sm
                  anchors.verticalCenter: parent.verticalCenter
                  width: Math.min(implicitWidth, rowItem.width * 0.38)
                  text: root.shortUrl(model.url)
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }

                Item {
                  id: rowText
                  anchors.left: rowMarker.right
                  anchors.leftMargin: root.glyphGap
                  anchors.right: whyGlyph.visible ? whyGlyph.left : siteText.left
                  anchors.rightMargin: Style.spacing.xl
                  anchors.verticalCenter: parent.verticalCenter
                  height: titleText.implicitHeight + userText.implicitHeight

                  // Title on one line, username on the next, both starting at
                  // the same x. Each line gets the whole row, which is what
                  // long titles and long usernames actually need -- a fixed
                  // username column costs the title exactly the width the long
                  // ones are short of. The roles are positional: line one is
                  // always the title, line two always the username, so neither
                  // needs a header to say which is which.
                  Text {
                    id: titleText
                    // StyledText so the characters you typed can carry the
                    // accent. The title is escaped before it gets here.
                    textFormat: Text.StyledText
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    text: root.highlight(root.cleanTitle(model.title), root.filterText)
                    color: rowItem.primary
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    elide: Text.ElideRight
                  }

                  Text {
                    id: userText
                    textFormat: Text.PlainText
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: titleText.bottom
                    // Front-truncated when it is a real username: two accounts
                    // on the same host share a prefix and differ at the domain.
                    // Missing ones say so in words -- a lone em dash reads as a
                    // rendering fault rather than as an empty field.
                    text: model.username || "no username stored"
                    // body over caption, which is the pairing every shipped
                    // two-line Omarchy row uses. It looked like too small a
                    // step the first time only because lineHeight had inflated
                    // both boxes; at their natural size the colour carries it.
                    color: model.username ? rowItem.secondary : root.faint
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: model.username ? Text.ElideLeft : Text.ElideRight
                  }
                }

                MouseArea {
                  anchors.fill: parent
                  onClicked: {
                    root.selectedIndex = index
                    root.activate()
                  }
                }
              }
            }

            // The actions, for one entry. NO SECRET IS FETCHED OR DRAWN HERE,
            // and there is no reveal: that would need the value to cross into
            // QML, which is the one thing this plugin exists to avoid.
            Flickable {
              id: actionsView
              anchors.fill: parent
              visible: root.view === "actions"
              contentHeight: actionsColumn.implicitHeight
              clip: true
              boundsBehavior: Flickable.StopAtBounds

              // An entry with many attributes is taller than the card. The
              // first action shows the heading above it, title included.
              function follow() {
                var item = actionRepeater.itemAt(root.actionIndex)
                if (!item) return
                var top = root.actionIndex === 0 ? 0 : item.y
                if (top < contentY) contentY = top
                else if (item.y + item.height > contentY + height)
                  contentY = item.y + item.height - height
              }

              Connections {
                target: root
                function onActionIndexChanged() { actionsView.follow() }
                function onViewChanged() { actionsView.contentY = 0 }
              }

            Column {
              id: actionsColumn
              width: actionsView.width
              spacing: 0

              Text {
                textFormat: Text.PlainText
                x: root.markerInset
                width: parent.width - x - Style.spacing.sm
                text: root.actionRow ? root.cleanTitle(root.actionRow.title) : ""
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                elide: Text.ElideRight
              }

              Text {
                textFormat: Text.PlainText
                x: root.markerInset
                width: parent.width - x - Style.spacing.sm
                text: {
                  var r = root.actionRow
                  if (!r) return ""
                  var parts = [r.username || "no username stored"]
                  if (r.url) parts.push(root.shortUrl(r.url))
                  parts.push(r.lastUsed ? "used " + root.relativeTime(r.lastUsed) : "never used")
                  return parts.join("  ·  ")
                }
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
              }

              Repeater {
                id: actionRepeater
                model: root.actions

                Column {
                  id: actionItem
                  width: actionsColumn.width
                  readonly property bool current: index === root.actionIndex

                  Text {
                    textFormat: Text.PlainText
                    x: root.markerInset
                    width: parent.width - x
                    visible: modelData.section !== ""
                    topPadding: Style.spacing.xl
                    bottomPadding: Style.spacing.xs
                    text: modelData.section
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.letterSpacing: Style.font.caption * 0.1
                    elide: Text.ElideRight
                  }

                  Rectangle {
                    width: parent.width
                    height: actionLabel.implicitHeight + Style.spacing.sm * 2
                    color: actionItem.current ? root.selectedBackground : "transparent"

                    Rectangle {
                      width: root.barWidth
                      height: parent.height
                      color: Commons.Color.accent
                      visible: actionItem.current
                    }

                    Text {
                      id: actionGlyph
                      anchors.left: parent.left
                      anchors.leftMargin: root.markerInset
                      anchors.verticalCenter: parent.verticalCenter
                      width: root.glyphColumn
                      horizontalAlignment: Text.AlignHCenter
                      text: modelData.glyph
                      color: !modelData.on ? root.faint
                           : actionItem.current ? Commons.Color.accent : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                    }

                    Text {
                      id: actionLabel
                      textFormat: Text.PlainText
                      anchors.left: actionGlyph.right
                      anchors.leftMargin: root.glyphGap
                      anchors.right: actionKeys.left
                      anchors.rightMargin: Style.spacing.md
                      anchors.verticalCenter: parent.verticalCenter
                      text: modelData.label
                      color: modelData.on ? root.foreground : root.faint
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      elide: Text.ElideRight
                    }

                    Text {
                      id: actionKeys
                      textFormat: Text.PlainText
                      anchors.right: parent.right
                      anchors.rightMargin: Style.spacing.sm
                      anchors.verticalCenter: parent.verticalCenter
                      text: modelData.keys
                      color: modelData.on ? root.dim : root.faint
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }

                    MouseArea {
                      anchors.fill: parent
                      enabled: modelData.on
                      onClicked: root.run(modelData)
                    }
                  }
                }
              }
            }

            }

            // The settings: one row each, drawn like the actions, with the
            // value where an action has its key.
            Flickable {
              id: settingsView
              anchors.fill: parent
              visible: root.view === "settings"
              contentHeight: settingsColumn.implicitHeight
              clip: true
              boundsBehavior: Flickable.StopAtBounds

              function follow() {
                var item = settingsRepeater.itemAt(root.settingsIndex)
                if (!item) return
                var top = root.settingsIndex === 0 ? 0 : item.y
                if (top < contentY) contentY = top
                else if (item.y + item.height > contentY + height)
                  contentY = item.y + item.height - height
              }

              Connections {
                target: root
                function onSettingsIndexChanged() { settingsView.follow() }
              }

            Column {
              id: settingsColumn
              width: settingsView.width
              spacing: 0

              Repeater {
                id: settingsRepeater
                model: root.settingsRows

                Column {
                  id: settingItem
                  width: settingsColumn.width
                  readonly property bool current: index === root.settingsIndex
                  readonly property bool editing: current && root.settingsEditing
                  readonly property bool changed: !root.isDefault(modelData.key)

                  Text {
                    textFormat: Text.PlainText
                    x: root.markerInset
                    width: parent.width - x
                    visible: modelData.section !== ""
                    topPadding: index === 0 ? 0 : Style.spacing.xl
                    bottomPadding: Style.spacing.xs
                    text: modelData.section
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.letterSpacing: Style.font.caption * 0.1
                    elide: Text.ElideRight
                  }

                  Rectangle {
                    width: parent.width
                    height: settingLabel.implicitHeight + Style.spacing.sm * 2
                    color: settingItem.current ? root.selectedBackground : "transparent"

                    Rectangle {
                      width: root.barWidth
                      height: parent.height
                      color: Commons.Color.accent
                      visible: settingItem.current
                    }

                    Text {
                      id: settingGlyph
                      anchors.left: parent.left
                      anchors.leftMargin: root.markerInset
                      anchors.verticalCenter: parent.verticalCenter
                      width: root.glyphColumn
                      horizontalAlignment: Text.AlignHCenter
                      text: modelData.glyph
                      color: settingItem.current ? Commons.Color.accent : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                    }

                    Text {
                      id: settingLabel
                      textFormat: Text.PlainText
                      anchors.left: settingGlyph.right
                      anchors.leftMargin: root.glyphGap
                      anchors.right: settingValue.left
                      anchors.rightMargin: Style.spacing.md
                      anchors.verticalCenter: parent.verticalCenter
                      text: modelData.label
                      color: root.foreground
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      elide: Text.ElideRight
                    }

                    // The value. A value left at its default recedes; one you
                    // chose is drawn in full ink, so the changed ones stand out.
                    Text {
                      id: settingValue
                      textFormat: Text.PlainText
                      anchors.right: parent.right
                      anchors.rightMargin: Style.spacing.sm
                      anchors.verticalCenter: parent.verticalCenter
                      width: Math.min(implicitWidth, parent.width * 0.5)
                      horizontalAlignment: Text.AlignRight
                      text: settingItem.editing ? root.settingsEditText + "▏"
                          : root.settingsLoaded || modelData.kind === "database" ? modelData.display : "…"
                      color: settingItem.editing ? Commons.Color.accent
                           : settingItem.changed ? root.foreground : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      elide: settingItem.editing ? Text.ElideLeft : Text.ElideMiddle
                    }

                    MouseArea {
                      anchors.fill: parent
                      onClicked: {
                        if (root.settingsEditing) return
                        root.settingsIndex = index
                        root.activateSetting()
                      }
                    }
                  }
                }
              }
            }

            }

            // Empty state, per plugins/clipboard/Clipboard.qml.
            Column {
              anchors.centerIn: parent
              width: parent.width
              spacing: Style.space(8)
              visible: root.view === "results" && resultModel.count === 0

              Text {
                text: "󰌿"
                color: root.selectedText
                opacity: 0.8
                font.family: root.fontFamily
                font.pixelSize: Style.font.displayLarge
                horizontalAlignment: Text.AlignHCenter
                width: parent.width
              }

              Text {
                textFormat: Text.PlainText
                width: parent.width
                text: root.filterText
                  ? "No entry matches “" + root.filterText + "”"
                  : "Start typing to search the vault"
                color: root.foreground
                opacity: 0.7
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                horizontalAlignment: Text.AlignHCenter
              }
            }
          }

        Column {
          id: bottomBlock
          anchors.bottom: parent.bottom
          anchors.left: parent.left
          anchors.right: parent.right
          spacing: 0

          // A rule and real space between the results and the chrome. Without
          // them the footer butted straight against the last row in the same
          // size and colour, and read as one more entry.
          Item {
            id: footerRule
            width: parent.width
            // The rule is 1px; the height is the breathing room around it.
            // Column spacing alone (6px) left it cramped against both.
            height: footer.visible ? Style.spacing.xxl : 0
            visible: footer.visible

            PanelSeparator {
              width: parent.width
              anchors.verticalCenter: parent.verticalCenter
              strength: 0.18
            }
          }

          // What Enter will do, and where it will land. Stated before you
          // commit, because a fill into a terminal is a different act.
          //
          // A Row rather than one styled string: the gap between hints is the
          // thing that makes four labels read as one strip, and it has to be a
          // spacing token rather than however wide six non-breaking spaces
          // happen to render.
          Row {
            id: footer
            width: parent.width
            visible: root.footerHints.length > 0
            topPadding: Style.spacing.lg
            bottomPadding: Style.spacing.xs
            spacing: Style.spacing.huge

            Repeater {
              model: root.footerHints

              Row {
                spacing: Style.spacing.sm

                Text {
                  textFormat: Text.PlainText
                  text: modelData.name
                  color: Commons.Color.accent
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                }

                Text {
                  textFormat: Text.PlainText
                  text: modelData.what
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                }
              }
            }
          }
        }
        }
      }
    }
  }
}
