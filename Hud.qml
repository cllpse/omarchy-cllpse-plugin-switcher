import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Ui

// A macOS-style window switcher rendered as a horizontal strip.
//
// A panel-kind plugin that never takes the keyboard. Keys reach it as
// Hyprland global shortcuts, bound by hypr/window-switcher-bindings.lua --
// see "Input path" below:
//
//   SUPER + TAB          -> next
//   SUPER + SHIFT + TAB  -> prev
//   SUPER released       -> commit (the bindings' key poll dispatches it)
//
// The pointer is the plugin's own: while the strip is up it takes clicks,
// drags, hover and the wheel -- it is anything but click-through, and a click
// beside the card dismisses it -- and a one-pixel surface in each screen
// corner opens it with no key held.
//
// All of them land in open(payload), as {"action": "next" | "prev" | "commit"
// | "show"}. omarchy-shell calls open() too, on every summon, even while the
// panel is already mounted (keepLoaded).
Item {
  id: root

  // Injected by omarchy-shell's panel loader.
  property var shell: null
  property var manifest: null

  property bool opened: false
  property int index: 0
  property var wins: []
  // What a tile reads while its index is past the end of `wins` -- see the
  // strip's delegate. The shape of an entry, describing nothing.
  readonly property var noTile: ({ kind: "", address: "", title: "", cls: "", ws: "",
    wsId: -1, x: -1, y: -1, w: 0, h: 0, floating: false, fullscreen: false, pos: "" })
  // next/prev presses that land before the first window list has loaded, summed
  // (+1 next, -1 prev). Applied as the starting offset once the list is in, so
  // a quick double-tap during that ~10ms window isn't lost.
  property int pendingSteps: 0
  // Set when "commit" arrives while the first window list is still loading (a
  // very fast tap-and-release). Applied the moment the list is in.
  property bool pendingCommit: false
  // A first refresh is in flight and nothing is cached yet. Only ever true
  // before the first list lands -- after that the list is kept warm.
  property bool listPending: false

  // Whether the window list has ever actually landed, as opposed to merely
  // being non-empty.
  //
  // The cold-start guard used to read wins.length, on the reasoning that an
  // empty list meant Hyprland had not answered yet. Empty-workspace tiles broke
  // that: a fresh shell whose toplevels have not arrived still builds five
  // placeholders, which sailed past the `< 2` check, so the cold path never ran
  // and the strip opened showing five empty workspaces while six windows were
  // on screen. Counting entries cannot tell "nothing to show" from "nothing
  // loaded"; this flag can.
  property bool listLoaded: false

  // The refresh _openStepped asks for as the strip opens has yet to land.
  property bool openSettle: false

  // ── Drag a tile to another workspace ────────────────────────────────────────
  //
  // Ordinary press / move / release, which the surface only gets because the
  // "Move window" bind stands down while the strip is up -- see
  // hypr/window-switcher-bindings.lua. Hyprland resolves mouse binds
  // before handing a button to a layer surface, so for as long as SUPER +
  // mouse:272 was bound the HUD could be told a click HAPPENED (by the bind
  // dispatching into it) but never got the press itself, and a drag needs all
  // three events.
  //
  // What the pointer is carrying: an index into `wins`, which is stable for the
  // life of a drag because the list is frozen while the strip is open.
  property int dragIndex: -1
  // Past the drag threshold, i.e. this is a drag and no longer a click.
  property bool dragging: false
  // Pointer position in CARD coordinates, for the ghost to follow.
  property real dragX: 0
  property real dragY: 0
  // The workspace under the pointer, or -1 when the pointer has left the card.
  property int dropWsId: -1

  // WHERE in that workspace's group the window would land, as an insertion slot:
  // 0 before the group's first tile, m after its last, and every boundary
  // between. Counted as "tiles whose centre the pointer has passed", which is
  // the same rule any reorderable list uses and needs no special case at either
  // end.
  property int dropSlot: 0

  // Over a tiled window the drop is aimed at that tile instead: the window it
  // would split, and the side of it the dropped one takes. The tile is cut into
  // three bands -- the top third puts the window above it, the bottom third
  // below, and the middle beside it, on whichever half the pointer is over. The
  // side is kept as a dwindle direction ("u", "d", "l", "r"), so what is drawn
  // and what is dispatched are the same value. -1 / "" means the pointer is
  // offering a slot as above -- see _splitTileAt for what falls back to it.
  property int dropTile: -1
  property string dropSplit: ""
  readonly property bool dropSplitReady: root.dropReady && root.dropTile >= 0
    && root.dropTile < root.wins.length && root.dropSplit !== ""

  // The tile being split, while the drop that split it is in flight.
  //
  // Splitting a window on the visible workspace needs it focused for the
  // length of one eval chunk, and focus is handed back before the chunk ends,
  // but both changes still reach the focus history below as activewindow
  // events. Without this the window you came from would read as the split
  // target, and the next SUPER+TAB would alternate to it.
  property string splitFocusGuard: ""
  // The same window of time, for the pointer. A split off screen warps the
  // pointer into the target and back, and both warps reach this surface as
  // motion -- which, unheld, is hover, and would move the highlight off the
  // window that was just dropped. See _splitChunk.
  property bool splitSettling: false
  // Whether hover may move the highlight. Off at every key press, back on once
  // the pointer has travelled far enough, late enough. See _hoverAt.
  property bool hoverArmed: false
  // Where the pointer was last seen while hover was still off, in SCENE
  // coordinates, so a tile row that moves under a still pointer is not motion.
  property bool hoverAnchored: false
  property real hoverAnchorX: 0
  property real hoverAnchorY: 0
  // How far the pointer travels before hover counts: twice Qt's drag distance,
  // 16px here (8 at first, doubled on request). See _hoverAt.
  readonly property real hoverDistance: 2 * Qt.styleHints.startDragDistance

  // Whether letting go here would do anything at all: a live drag, over a
  // group. The workspace is deliberately NOT required to differ -- dropping a
  // tile on its own group is how you send a window to the front or the back of
  // where it already is. The drop-target highlight, the caret and the drop
  // itself all share this, so what is drawn and what happens cannot disagree.
  readonly property bool dropReady: root.dragging && root.dropWsId > 0
    && root.dragIndex >= 0 && root.dragIndex < root.wins.length

  // Whether the start/end offer means anything. A workspace has to hold a window
  // OTHER than the one in the hand before there is an order to join: dropping
  // onto an empty desktop, or back onto a group whose only window is the one
  // being dragged, has exactly one outcome however it is aimed. The caret is
  // hidden in that case rather than pointing at a choice that does not exist.
  readonly property bool dropArrangeReady: {
    if (!root.dropReady) return false
    for (var i = 0; i < root.wins.length; i++) {
      if (i === root.dragIndex) continue
      if (root.wins[i].wsId !== root.dropWsId) continue
      if (root.wins[i].kind === "window") return true
    }
    return false
  }

  // The window a drop just moved, so the highlight can follow it into its new
  // group -- releasing SUPER has to still focus the thing you were dragging,
  // wherever the re-sort put it. Only for the strip the drop was made in:
  // closing it clears this, and a strip opened while the drop is still
  // landing picks its own highlight and keeps it (see _rebuild).
  property string dropFollowAddr: ""

  // Placement, deferred.
  //
  // Where a window lands inside a workspace cannot be asked for in the same
  // breath as the workspace itself: `movetoworkspacesilent` puts it wherever
  // the layout decides, and only once that has happened does the strip know
  // how far from the requested end it actually came to rest. So the drop
  // records the intent here, and the first rebuild that sees the window on the
  // workspace it asked for works out the distance and closes it.
  property bool dropPlacePending: false
  // The window being placed. Not dropFollowAddr: the walk goes on after the
  // strip closes -- SUPER let go mid-drag drops and closes at once -- while
  // the highlight follow ends with the strip.
  property string dropPlaceAddr: ""
  property int dropPlaceWs: -1
  // Where in the group it should end up, 0-based, once it is there.
  property int dropPlaceIndex: -1
  // Where it was when the last step was sent, and how many have gone out. A
  // step that changes nothing means the layout cannot express what was asked --
  // a workspace mixing horizontal and vertical splits, most likely -- and the
  // walk stops rather than spinning.
  property int dropPlaceLastAt: -1
  property int dropPlaceSteps: 0

  // ── Drag a workspace to another place in the order ──────────────────────────
  //
  // Each group carries a handle under the card, centred on its run of tiles.
  // Carry one along the row and let go between two other groups, and that
  // workspace moves there: it takes the number of the place it lands in, and
  // every workspace in between shifts one along to make room, the way any list
  // reorders. The windows do not move at all -- the workspaces are renumbered,
  // see _wsOrderChunk -- so each keeps its tiling exactly as it was.
  //
  // A gesture of its own rather than a mode of the tile drag above. The handles
  // sit outside the ListView, so a press on one never reaches `tiles`, and only
  // one of the two can be in the hand at a time.
  //
  // The workspace in the hand, by id, or -1.
  property int wsDragId: -1
  property bool wsDragging: false
  // Pointer position in CARD coordinates, as dragX/dragY are.
  property real wsDragX: 0
  property real wsDragY: 0
  // Which boundary between groups the pointer is offering: 0 in front of the
  // first group, groups.length after the last, -1 off target. Counted the way
  // dropSlot is, as the group centres the pointer has passed.
  property int wsDropSlot: -1

  // The strip's workspace groups in order, as { wsId, first, last } tile
  // ranges. The list is sorted by workspace, so a group is one contiguous run
  // and ascending ids are the order on screen.
  readonly property var groups: root._groupsOf(root.wins)

  // Where the group in the hand sits in `groups`, or -1.
  readonly property int wsDragGroup: {
    if (!root.wsDragging) return -1
    for (var i = 0; i < root.groups.length; i++)
      if (root.groups[i].wsId === root.wsDragId) return i
    return -1
  }

  // A handle has been touched since the strip opened, so releasing SUPER
  // closes it without switching. Nothing a handle does may move focus or
  // change the workspace on screen (2026-10-23, the user's call): re-arranging
  // is organising, not navigating. Before this, a SUPER+TAB strip opened on the
  // window you came from, and releasing SUPER after a re-arrange went there.
  //
  // So the highlight moves to where you are on the press and stays there --
  // hover no longer moves it -- and the strip shows what the release will do,
  // which is nothing. A TAB or a click on a tile is a choice again and clears
  // this, and so does picking up a tile, whose drop the release follows.
  property bool stayPut: false

  // Where the pointer was last seen on the panel, in panel coordinates, once
  // it has been seen at all this open.
  property bool pointerSeen: false
  property real pointerX: 0
  property real pointerY: 0

  // The one workspace whose handle shows (2026-10-23, the user's call): the
  // group under the pointer while it is over the switcher -- see _wsUnder --
  // or the one in the hand while it is carried. None while a tile is carried,
  // since a handle cannot be used mid-drag, and the group highlight already
  // marks the workspace under it.
  //
  // A binding off the pointer's position rather than a value set on hover, so
  // it follows the strip moving under a still pointer -- a scroll, or the
  // re-sort after a drop -- with nothing else to notify.
  readonly property int handleWsId: root.wsDragging ? root.wsDragId
    : (root.dragging || !root.pointerSeen) ? -1
    : root._wsUnder(root.pointerX, root.pointerY)

  // Whether letting go would change the order. The boundaries either side of
  // the group in the hand put it back where it is, so they offer nothing, draw
  // no caret, and drop nothing.
  readonly property bool wsDropReady: root.wsDragGroup >= 0 && root.wsDropSlot >= 0
    && root.wsDropSlot !== root.wsDragGroup && root.wsDropSlot !== root.wsDragGroup + 1

  // ── Most-recently-used, for back-and-forth ──────────────────────────────────
  //
  // A single tap must return to the window you came from, and a second tap must
  // bring you back -- the alternation every Alt+Tab has. That needs the PREVIOUS
  // focus, which nothing on the compositor side keeps in a usable form here:
  // `activated` only ever says what is focused now, and `lastIpcObject`'s
  // focusHistoryID is a stale snapshot (measured: it sat at 2/1/0 across two
  // focus changes). So the history is kept here, updated from the live
  // `Hyprland.activeToplevel` and `Hyprland.focusedWorkspace`.
  //
  // It holds TILES, not windows: a window by its address, an empty workspace
  // by the "ws:N" its tile carries, so a blank desktop is somewhere you came
  // from exactly as a window is. It used to hold windows only, and could not
  // even see an empty workspace: Hyprland reports focusing one as an
  // `activewindowv2` with no address, which Quickshell drops on the failed
  // parse (connection.cpp, 2b4501a), so activeToplevel and every `activated`
  // go on naming the window you left. A tap from a blank desktop measured
  // from that window and went to the one before it. See _hereKey.
  //
  // A list rather than the last two, most recent first, because an entry can
  // stop being on the strip -- a window closed, an empty workspace that got
  // one, and the passing key a workspace switch records between its two
  // events (see _hereKey) -- and the tap then goes to the one before it
  // rather than to whatever sits next to you.
  //
  // Deliberately NOT used for ordering. The tiles stay sorted by workspace and
  // on-screen position; this only moves where the highlight STARTS.
  property var focusHistory: []
  readonly property int focusHistoryDepth: 8

  // "commit" (sent the instant SUPER is released) is the only thing that
  // switches focus. This timer is a last-resort safety net: if that never
  // arrives (e.g. the Lua key poll died), dismiss the strip WITHOUT switching
  // after this long with no next/prev activity, so a stuck HUD can't linger.
  readonly property int idleTimeoutMs: 30000

  // How many empty workspaces get a tile of their own, counted from the start
  // of each monitor's block (workspaceBases).
  //
  // Matched to what Omarchy's bar seeds: its workspaceIds() (Workspaces.qml)
  // starts from the first five of the monitor's own block and only grows past
  // that for workspaces that actually exist. Past the fifth, a workspace gets
  // a tile once it holds a window, so the two show the same set of blank
  // desktops without a second source of truth -- bar a workspace past the
  // fifth that is empty and on screen, which has a pip and no tile.
  readonly property int emptyWorkspaceSlots: 5

  // Where each plugged-in monitor's workspaces begin, less one: [0] for
  // 1-10, [0, 10] with a second monitor on 11-20.
  //
  // Omarchy 4.5 gives every monitor a block of ten of its own
  // (default/hypr/monitor-workspaces.lua) and keeps which block is whose in a
  // state file its bar reads too: a line per monitor ever seen,
  // `<block> TAB <connector> TAB <identity>`, the connector empty unless it is
  // plugged in now. Before 4.5 there is no file, no blocks, and this stays
  // [0], which is 1-5 as it always was.
  //
  // With blocks, a workspace is re-arranged only among its own monitor's
  // places. Renumbering moves no workspace between monitors, so one renumbered
  // into another monitor's block would stay on its own screen under the other
  // monitor's number -- see _wsSlotInBlock.
  property var workspaceBases: [0]
  property bool workspaceBlocks: false
  // Omarchy's SLOTS: how many workspaces a block holds.
  readonly property int workspaceBlockSize: 10

  FileView {
    path: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state"))
      + "/omarchy/monitor-workspaces"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root._applyWorkspaceBlocks(text(), true)
    onLoadFailed: root._applyWorkspaceBlocks("", false)
  }

  function _applyWorkspaceBlocks(text, present) {
    var bases = []
    var lines = String(text || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      var f = lines[i].split("\t")
      // Plugged in now, and a real output. Hyprland's FALLBACK stands in for
      // a few seconds while a modeset drops the link, and is handed a block
      // like any monitor.
      if (f.length < 3 || f[1] === "" || f[1] === "FALLBACK") continue
      var block = parseInt(f[0], 10)
      var base = block * root.workspaceBlockSize
      if (block >= 0 && bases.indexOf(base) === -1) bases.push(base)
    }
    if (bases.length === 0) bases = [0]
    bases.sort(function (x, y) { return x - y })
    var changed = !root._sameKeys(bases, root.workspaceBases) || root.workspaceBlocks !== present
    root.workspaceBases = bases
    root.workspaceBlocks = present
    if (changed) Qt.callLater(root._rebuild)
  }

  function _blockOf(wsId) {
    return Math.floor((wsId - 1) / root.workspaceBlockSize)
  }

  // Whether the strip dims the desktop behind the card. Off: the card sits
  // straight on the desktop, separated from it by its border alone.
  //
  // The scrim it switches is intact below -- the menu's own colour, its 60ms
  // fade-in -- and drawn exactly as it was the moment this is true. It is off by
  // choice, not removed, so turning it back on is this one line. One thing has
  // moved since it was last on: the compositor fades the whole strip in again,
  // so the scrim would fade with the card, and its own fade on top of that --
  // see the note on the scrim for what to change if that is not what you want.
  //
  // Hidden, not dropped: the click-away is the window's input region and the
  // MouseArea that fills it, neither of which is the scrim, so clicking beside
  // the card still dismisses the strip with this off.
  readonly property bool showScrim: false

  // Every timed animation the strip runs itself -- the scrim's fade-in and the
  // selection's fade -- shares this duration and curve, so they cannot drift
  // apart. The workspace handles take this duration on a curve of their own --
  // see their opacity.
  //
  // The curve is Hyprland's `default` bezier, cubic-bezier(0, 0.75, 0.15, 1),
  // the root of the compositor's animation tree (`hyprctl animations` lists
  // it). It covers about three quarters of the change in the first frame and
  // settles over the rest. BezierSpline takes both control points, then the
  // end point, (1, 1). The duration matches the compositor's
  // fadeLayersIn/fadeLayersOut, the fade that opens and closes the whole strip:
  // 10 frames at the TV's 165Hz, 60.6ms, which QML takes as a whole 60
  // (looknfeel-decoration.lua's animation block has the frame arithmetic).
  //
  // Both were 120ms (scrim) and 140ms (selection) on Easing.OutCubic, which is
  // Omarchy's own QML range for a fade (PopupCard.qml, KeyboardPanel.qml,
  // WidgetButton.qml). They then followed the desktop's 60ms instead of the
  // shell's 110-140ms, moved to 58 with it on 2026-10-11 (7 frames at 120Hz),
  // and to 60 on 2026-10-24, when the TV went to 165Hz.
  //
  // Not covered: the wheel's kinetic scroll. That is Flickable's flick(),
  // which decelerates at a constant rate (flickDeceleration on the list) and
  // takes no duration or curve.
  readonly property int animDuration: 60
  readonly property var animCurve: [0, 0.75, 0.15, 1, 1, 1]

  // ── Input path ──────────────────────────────────────────────────────────────
  //
  // The keybinds reach this plugin through Hyprland's global-shortcuts protocol
  // rather than by summoning it over IPC, because the IPC path costs a process
  // spawn per keypress. `omarchy-shell shell summon` is bash -> timeout -> `qs
  // ipc`, and `qs ipc` starts a whole Quickshell binary to deliver one message:
  // measured at 31-35ms per press on this machine, with spikes to 130-166ms.
  // That is the sluggishness -- it was paid on every single TAB.
  //
  // A GlobalShortcut is registered here and bound in
  // hypr/window-switcher-bindings.lua with hl.dsp.global(), so the
  // compositor delivers the key straight to this process over the Wayland
  // protocol. No fork, no exec, no Qt startup.
  //
  // `commit` is a shortcut too, for the same reason: hl.dsp.global is a
  // *dispatcher*, so the Lua key-release poll can dispatch it directly instead
  // of shelling out. The appid carries no dots or colons -- Hyprland parses the
  // binding as "<appid>:<name>".
  readonly property string shortcutAppid: "cllpse-switcher"

  GlobalShortcut {
    appid: root.shortcutAppid
    name: "next"
    description: "Window switcher: next"
    onPressed: root.open('{"action":"next"}')
  }

  GlobalShortcut {
    appid: root.shortcutAppid
    name: "prev"
    description: "Window switcher: previous"
    onPressed: root.open('{"action":"prev"}')
  }

  GlobalShortcut {
    appid: root.shortcutAppid
    name: "commit"
    description: "Window switcher: focus the highlighted window"
    onPressed: root.open('{"action":"commit"}')
  }

  // ── Pointer summon geometry ────────────────────────────────────────────────
  //
  // How big each corner trigger is, in logical pixels, and how much of the
  // HUD's own input region is cut away at each corner to leave room for one.
  //
  // One pixel SQUARE is enough because a corner is clamped in both axes at
  // once. Hyprland pins the cursor to the output, so a diagonal throw cannot
  // overshoot: measured on a 3072 x 1280 logical output, a warp to
  // (99999, 99999) lands at 3071, 1279 -- inside the bottom-right pixel --
  // however fast the pointer was travelling, and a warp to (-9999, -9999)
  // lands at 0, 0. A one-pixel target anywhere else on screen would be missed
  // by exactly the fast gesture people use.
  readonly property int cornerSize: 1

  // Whether the pointer summon should stand down.
  //
  // A window that has gone fullscreen is the one case where something real is
  // drawn under a corner -- ordinary windows never reach one, because
  // gaps_out plus border_size hold the nearest window corner off it: at 12, 12
  // on stock Omarchy (gaps_out 10, border_size 2), and at 27, 27 on the
  // configuration this plugin came from, which raises gaps_out to 24 and
  // border_size to 3 (measured 2026-11-13; it was 26 while the border was 2).
  // This comment used to give only that machine's value, which is not a
  // default. (Omarchy's no-gaps toggle zeroes both, and then a tiled window
  // does reach a corner; nothing here stands down for that.) Fullscreen is
  // also the one case where a switcher appearing because the pointer was
  // thrown into a corner is actively unwanted: a video, a game, a
  // presentation.
  //
  // Read as a function rather than bound as a property on purpose. A binding
  // would depend on hasFullscreen carrying a change notification; a direct read
  // at the moment of the crossing is current whether it does or not. It is the
  // live value either way -- measured across a fullscreen toggle, it was
  // already true by the time the matching `fullscreen>>1` raw event ran, while
  // ToplevelManager.activeToplevel.fullscreen still read false and only caught
  // up afterwards.
  function _cornerBlocked() {
    var ws = Hyprland.focusedWorkspace
    return !!(ws && ws.hasFullscreen)
  }

  // Must match manifest.json's `id`. The fallback is only reached if the panel
  // loader hands this plugin no manifest, and a WRONG id there fails silently:
  // shell.hide() is given a name the shell does not know, so its panel
  // bookkeeping never learns the HUD closed, while `visible: root.opened`
  // hides the window anyway and nothing looks broken.
  readonly property string pluginId: (manifest && manifest.id) || "cllpse.window-switcher"

  function open(payloadJson) {
    var action = "next"
    try {
      var p = JSON.parse(payloadJson || "{}")
      if (p && p.action) action = String(p.action)
    } catch (e) {}

    if (action === "commit") {
      // Only possible before the list is warm -- see the cold path below.
      if (!root.opened && root.listPending) { root.pendingCommit = true; return }
      root.commit()
      return
    }

    // "show" is the pointer summon (the corner surfaces below). It is a step
    // of ZERO rather than a fourth code path: _openStepped(0) takes the k <= 0
    // branch and lands on _activeIndex(), so the strip opens with the window
    // you are already in highlighted -- "here is your desktop, pick one" --
    // instead of pre-stepping to the MRU entry the way a TAB does. A TAB's step
    // IS the gesture; a pointer's is the click that follows, and pre-selecting
    // something you did not point at only to overwrite it the moment the
    // cursor reaches the tiles would be a highlight that means nothing.
    //
    // Routing it through open() rather than calling _openStepped() directly is
    // what gets it the COLD path for free: on the first summon after a shell
    // restart the list is not loaded yet, and zero queues in pendingSteps and
    // is applied by _rebuild() exactly like a real step.
    if (action !== "next" && action !== "prev" && action !== "show") return
    var step = (action === "prev") ? -1 : (action === "show") ? 0 : 1

    // The keyboard is choosing, so the pointer has to earn the highlight back.
    // A corner summon IS the pointer, so it starts out with it.
    if (action === "show") { hoverHold.stop(); root.hoverArmed = true }
    else root._hoverHold()

    if (!root.opened) {
      // Warm path: the list is already in memory, so opening is synchronous --
      // no process to spawn and nothing to wait for. The rebuild below only
      // does real work on the very first summon; after that _rebuild() finds
      // the list unchanged and leaves the model alone.
      //
      // It is also the only thing that notices a refresh which landed WITHOUT
      // firing valuesChanged -- the shape _rebuild()'s own comment describes --
      // so the list can turn out to be ready right here, with earlier presses
      // already queued behind it. Hence pendingSteps below rather than step
      // alone: a double-tap whose refresh landed between the two presses has to
      // arrive as two steps, the same as one whose refresh had not landed yet.
      if (!root.listLoaded) root._rebuild()
      if (root.listLoaded && root.wins.length >= 2) {
        root._openStepped(root.pendingSteps + step) // _openStepped clears the queue
        // Both latches belong to the cold path that is now over. A commit
        // queued by an earlier gesture is stale -- this press starts a new one
        // -- and leaving listPending set would strand it true for the session.
        root.pendingCommit = false
        root.listPending = false
        return
      }
      // Cold: nothing cached yet (first summon after a shell restart, or a
      // refresh still in flight). Remember the presses and let _rebuild()
      // apply them the moment the list lands, exactly as before.
      root.pendingSteps += step
      if (!root.listPending) {
        root.listPending = true
        root.pendingCommit = false
        Hyprland.refreshToplevels()
        // The rebuild has to be SCHEDULED, not waited for. refreshToplevels()
        // rewrites each lastIpcObject in place and leaves the values array
        // alone, so valuesChanged only fires when the refresh POPULATES a list
        // that was empty. The other cold shape -- values already present but
        // their lastIpcObject not yet filled, the case _rebuild()'s own comment
        // describes -- emits nothing at all, and without this timer nothing
        // ever calls _rebuild() again: listPending stays true, which blocks
        // every later press from refreshing, and the strip is dead until an
        // unrelated compositor event happens to fire refreshDebounce.
        // Same pairing refreshDebounce already uses below.
        rebuildAfterRefresh.restart()
      }
      return
    }

    var n = root.wins.length
    if (n === 0) { root.dismiss(); return }
    root.index = ((root.index + step) % n + n) % n
    // A TAB after a handle was used is choosing a window again.
    root.stayPut = false
    idleTimer.restart()
  }

  // Called by omarchy-shell when it hides the panel.
  // How many times close() has run -- see dismiss().
  property int closeCount: 0

  function close() {
    root.closeCount++
    root.opened = false
    root.stayPut = false
    root.pointerSeen = false
    root.dropFollowAddr = ""
    root.openSettle = false
    root._dragCancel()
    idleTimer.stop()
    root._rebuild() // unfreeze: catch anything that changed while it was up
  }

  function dismiss() {
    root.opened = false
    root.stayPut = false
    root.pointerSeen = false
    root.dropFollowAddr = ""
    root.openSettle = false
    root._dragCancel()
    root.pendingSteps = 0
    root.pendingCommit = false
    idleTimer.stop()
    var closes = root.closeCount
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide(root.pluginId)
    // The shell's hide() calls close() on the spot (shell.qml, invokeIfLoaded),
    // and close() rebuilds, so rebuilding here as well did it twice. Only a
    // hide that never reached close() -- no shell, or a plugin it does not
    // know -- leaves the rebuild to this.
    if (root.closeCount === closes)
      root._rebuild() // unfreeze: catch anything that changed while it was up
  }

  function commit() {
    // SUPER released mid-drag. Drop what is in the hand and stop there rather
    // than also focusing: the move is a hyprctl process and so is the focus,
    // and if the focus won that race Hyprland would send you to the workspace
    // the window is about to LEAVE. A drag is not a selection anyway.
    if (root.dragging) { root._dragDrop(); root.dismiss(); return }
    // Same for a workspace in the hand: the renumbering and a focus by number
    // would race just the same.
    if (root.wsDragging) { root._wsDragDrop(); root.dismiss(); return }
    // A handle was used: close, and switch nothing. See stayPut.
    if (root.stayPut) { root.dismiss(); return }
    idleTimer.stop()
    if (root.opened && root.index >= 0 && root.index < root.wins.length) {
      var sel = root.wins[root.index]
      if (sel.kind === "workspace") {
        // Same dispatch the bar's own widget uses (Workspaces.qml:33), so a
        // blank desktop is reached exactly as clicking its bar pip would.
        focusProc.command = ["hyprctl", "dispatch",
          "hl.dsp.focus({ workspace = \"" + sel.wsId + "\" })"]
        focusProc.running = true
      } else if (sel.address) {
        focusProc.command = ["hyprctl", "dispatch",
          "hl.dsp.focus({ window = \"address:" + sel.address + "\" })"]
        focusProc.running = true
      }
    }
    root.dismiss()
  }

  // Where a USER drops icons of their own: one directory, outside this
  // repository, so an `omarchy plugin update` cannot conflict with what they put
  // there.
  readonly property string userIconRoot:
    Quickshell.env("HOME") + "/.config/omarchy/cllpse.window-switcher/icons/"

  // An optional integration, NOT a dependency. omarchy-cllpse-macos, the
  // configuration this plugin was extracted from, syncs repainted drop-ins here
  // for the Omarchy menu, and reading them means its users get the same icon in
  // both places. On any other machine the directory does not exist, `find` says
  // so on stderr, and the index is simply built without it -- every tile keeps
  // its Nerd Font glyph, which is what a machine with no drop-ins has always
  // done.
  readonly property string dotfilesIconDir: Quickshell.env("HOME") + "/.icons/cllpse-flat/apps/"

  // ── Marks the plugin ships itself ───────────────────────────────────────────
  //
  // 104 app and CLI/agent marks (75 when this was first written) in ONE
  // directory, icons/, so tiles and terminal process icons both work on a
  // machine that has done nothing but install this plugin. Resolved LAST,
  // after the user's own drop-ins and after their installed icon themes, so
  // they can only ever fill a gap -- they never override a mark somebody
  // chose.
  //
  // Every one is drawn exactly as authored. There is no flat/colour split and
  // no recolouring anywhere in this file: an icon is the source of truth for
  // its own appearance, and the only thing ever changed in a file is its
  // viewBox, so that all of them fill their box alike. That is also why no
  // theme hook is needed, and why these can live in a plugin at all -- nothing
  // is baked per theme, so nothing goes stale. See AGENTS.md before adding one.
  //
  // A PATH, for find, FileView and python3, so it has to be decoded. Qt prints
  // the URL with spaces and non-ASCII decoded but "%" and "#" escaped (%25,
  // %23), so the bare substring sent all three looking for a directory that
  // does not exist on any machine whose path holds one -- measured on Qt 6
  // with a directory named "jørgen 100% #1". decodeURIComponent cannot fail on
  // what Qt prints (a literal "%" always comes out as %25); the catch is for a
  // URL from somewhere else.
  readonly property string pluginRoot: {
    var u = String(Qt.resolvedUrl("."))
    if (u.indexOf("file://") !== 0) return u
    try { return decodeURIComponent(u.substring(7)) } catch (e) { return u.substring(7) }
  }

  // A local path as a file: URL, for an Image source. Every segment
  // percent-encoded, because the URL parser takes "#" for the start of a
  // fragment and "%" for an escape: "file://" + a path holding either named
  // another file, and the tile kept its glyph with nothing logged to say why.
  // Plain names come out unchanged.
  function _fileUrl(path) {
    return "file://" + String(path).split("/").map(encodeURIComponent).join("/")
  }
  property var pluginIconIndex: ({})

  Process {
    id: pluginIconScan
    // One find rather than an `ls`, and one Process for the whole directory. A
    // missing directory is simply no output rather than an error.
    command: ["find", root.pluginRoot + "icons", "-name", "*.svg"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root._applyPluginIconIndex(text)
    }
  }

  function _applyPluginIconIndex(text) {
    var idx = {}
    var lines = String(text || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      var pth = lines[i].trim()
      if (pth.length === 0) continue
      var slash = pth.lastIndexOf("/")
      var file = slash >= 0 ? pth.substring(slash + 1) : pth
      var dot = file.lastIndexOf(".")
      if (dot <= 0) continue
      var name = file.substring(0, dot)
      if (idx[name] !== undefined) continue
      idx[name] = root._fileUrl(pth)
    }
    root.pluginIconIndex = idx
  }

  // Nerd Font codepoints, built from hex so the Private-Use-Area glyphs survive
  // any editor. These render in Style.font.menuFamily -- SFProText Nerd Font
  // Propo on this machine, via OMARCHY_MENU_FONT -- so every codepoint here is
  // verified against THAT face, not against the monospace one the terminal uses.
  //
  // Keyed on the window class, which is all a switcher has. A drop-in is named
  // for a desktop entry's `Icon=` instead,
  // and the two keyspaces genuinely differ: measured on this machine, 6 of the
  // 23 entries declaring StartupWMClass use a class that is not their icon
  // name, and Chromium's is the literal unsubstituted "@@startup_wm_class". So
  // they stay two keyspaces -- but where both cover an app they MUST agree on
  // the mark, or the same program wears one in the menu and a different one
  // under SUPER+TAB.
  //
  // Order is load-bearing in two places: "obsidian" must be tested before
  // "obs" (OBS Studio) because the former contains the latter, and the
  // specific libreoffice-* classes before the bare "libreoffice".
  // VS Code by its real classes: `code` (visual-studio-code-bin), `code-oss`,
  // `code-url-handler`, `code - insiders`, VSCodium and the Flatpak's
  // com.visualstudio.code. A bare "contains code" took any class with "code"
  // in it: T3 Code (com.t3tools.T3Code) read as "VS Code" with the
  // code-brackets glyph until 2026-10-16. Takes the lowercased class.
  function _isVsCode(c) {
    return /^code([-_ ]|$)/.test(c) || c.indexOf("vscod") !== -1 || c.indexOf("visualstudio") !== -1
  }

  // Whether any of the names after `cls` is a whole WORD of it: lowercased and
  // split on everything but letters and digits, so microsoft-edge is
  // microsoft + edge and app.zen_browser.zen is app + zen + browser + zen.
  //
  // For the browser names short enough to turn up inside other words. As
  // plain substrings, "zen" took zenity's dialogs for a browser and "edge"
  // took Ledger Live (class "Ledger Live") for Microsoft Edge: named "Edge",
  // drawn with the Chromium glyph, and its window titles sent to the favicon
  // lookup. The long names -- chromium, firefox, librewolf and the rest --
  // stay substrings, since nothing else contains them and a fork may glue
  // one into a longer class.
  function _hasWord(cls) {
    var words = String(cls || "").toLowerCase().split(/[^a-z0-9]+/)
    for (var i = 1; i < arguments.length; i++)
      if (words.indexOf(arguments[i]) !== -1) return true
    return false
  }

  function glyphFor(cls) {
    var c = String(cls || "").toLowerCase()
    function has() {
      for (var i = 0; i < arguments.length; i++)
        if (c.indexOf(arguments[i]) !== -1) return true
      return false
    }
    var g = 0xf108 // desktop (generic fallback)
    if (has("ghostty", "alacritty", "kitty", "foot", "wezterm", "xterm", "konsole", "terminal")) g = 0xe795
    else if (has("firefox", "librewolf", "floorp", "zen-browser", "zen_browser", "waterfox")) g = 0xf269
    // Helium is a Chromium fork and belongs in the family bucket. It had a
    // hand-placed raster once, dropped when the indexes went SVG-only, so it
    // shows this glyph now. A vector can be dropped in at any time to take it
    // back over.
    else if (has("chromium", "helium", "vivaldi")
             || root._hasWord(c, "chrome", "brave", "edge", "opera")) g = 0xf268
    else if (root._isVsCode(c) || has("cursor", "sublime", "jetbrains", "idea", "pycharm", "webstorm", "zed", "vim", "emacs")) g = 0xf121
    else if (has("steam")) g = 0xf1b6
    else if (has("obsidian")) g = 0xf082e                                  // notebook
    else if (has("obs")) g = 0xf03d                                        // video camera
    else if (has("spotify", "cliamp")) g = 0xf001                          // music
    else if (has("vlc", "mpv", "celluloid", "kdenlive")) g = 0xf008        // film
    else if (has("gimp", "inkscape", "krita", "pinta", "figma")) g = 0xf1fc // paint brush
    else if (has("imv", "eog", "loupe", "gwenview")) g = 0xf03e            // image
    else if (has("evince", "papers", "zathura", "okular")) g = 0xf1c1      // pdf
    else if (has("libreoffice-writer")) g = 0xf1c2
    else if (has("libreoffice-calc")) g = 0xf1c3
    else if (has("libreoffice-impress")) g = 0xf1c4
    else if (has("libreoffice-draw")) g = 0xf1fc
    else if (has("libreoffice-base")) g = 0xf1c0
    else if (has("libreoffice-math")) g = 0xf1ec
    else if (has("libreoffice")) g = 0xf0219                               // document
    else if (has("omacalc", "galculator")) g = 0xf1ec                      // calculator
    else if (has("xournal", "omawrite")) g = 0xf040                        // pencil
    else if (has("localsend")) g = 0xf1e0                                  // share
    else if (has("moonlight")) g = 0xf26c                                  // monitor
    else if (has("qv4l2", "qvidcap", "cheese")) g = 0xf030                 // camera
    else if (has("docker")) g = 0xf308
    else if (has("thunderbird")) g = 0xf0e0                                // envelope
    else if (has("discord", "slack", "telegram", "signal", "beeper")) g = 0xf086 // comments
    else if (has("nautilus", "thunar", "pcmanfm", "dolphin", "nemo", "files")) g = 0xf07b // folder
    // fromCodePoint, NOT fromCharCode: the latter is 16-bit and silently
    // truncates anything above U+FFFF, so the Material Design range this map
    // now uses (0xf0219 -> U+219, 0xf082e -> U+82E) would render as unrelated
    // glyphs with no error.
    return String.fromCodePoint(g)
  }

  // A hand-placed icon for this window's app, if one exists.
  //
  // Three sources, in order: the drop-in index (the user's own directory, plus
  // the optional dotfiles one above), whatever their installed icon themes
  // carry, and the marks this plugin ships. Only the first two can override
  // anything; ours fill gaps.
  //
  // The dotfiles root is why that index has two roots at all: omarchy-cllpse-
  // macos syncs repainted drop-ins there for the Omarchy menu, which cannot
  // render a glyph and would otherwise show the vendor's colour logo. Reading
  // them means that configuration shows one mark in both surfaces. Absent
  // everywhere else, and absent is fine.
  //
  // Keyed on the window class, because that is all a switcher has, while the
  // dropped file is named for the desktop entry's `Icon=`. Those agree for most
  // apps but not all (measured: 5 of the 24 entries declaring StartupWMClass use
  // a class that is not their icon name). This used to say a drop-in whose name
  // differs from the class is simply not found, which classIndex below has made
  // untrue: iconFor tries the class here, then follows the desktop entry that
  // names the class (StartupWMClass or file id) to its Icon= and tries THAT
  // here too, before anything else. So a drop-in named for the Icon= is found
  // either way; a second copy named for the class is needed only where no entry
  // names the class at all.
  //
  // Icon index: one directory listing at launch, cached for the session.
  //
  // Existence used to be probed per tile -- two Images per mark, .svg then
  // .png, whichever reported Image.Ready won. That cost two failed opens per
  // tile on every rebuild for any app without a drop-in (the journal filled
  // with "Cannot open" from it), and it made the delegate's STRUCTURE depend on
  // Image.status.
  //
  // That dependency is what aborted the shell, four times. QQuickImageBase::
  // itemChange reloads an Image on any device-pixel-ratio change --
  // unconditionally, qquickimagebase.cpp:426, under the comment "If the screen
  // DPI changed, reload image" -- and Qt delivers that change by recursing the
  // item tree from QQuickWindow::physicalDpiChanged. So on every HUD unmap,
  // status left Ready from inside the walk; anything bound to status that owned
  // a child item tore it down while the walk still held a pointer, and the walk
  // then called a virtual on freed memory. Nothing here could defer its way out
  // of it -- the reload is Qt's, not ours (tried in eaecd58, reverted in
  // 9975332 after three more crashes).
  //
  // Resolving paths up front removes the class of problem rather than the
  // instance: a tile knows whether it has an icon before anything loads, so the
  // layer and the effect key off a cached bool that no reload can disturb.
  property var iconIndex: ({})

  // Icon resolution, in one sentence: an svg override if there is one, the
  // launcher's coloured icon otherwise, a Nerd Font glyph when there is
  // neither.
  //
  // This was briefly behind a vendorIcons flag, which added a third state --
  // overrides and glyphs, no vendor art -- that the rule above does not have.
  // The flag is gone; the rule is the behaviour.

  // Vendor icons, indexed here rather than asked for.
  //
  // Omarchy already has this resolver -- AppLibrary.iconSource() -- but it is
  // gated: shell.qml:603 hands a plugin `appLibrary` only when its manifest
  // declares the "menu" kind, and this one is a "panel". Declaring "menu" to
  // get past that would also want an entryPoints.menu (PluginRegistry.qml:120)
  // and would register the switcher as a launcher entry, which it is not.
  //
  // So the sweep runs here: the same command AppLibrary:122-137 issues, parsed
  // on the same first-hit-wins rule, so the strip and the launcher resolve the
  // same file for a given name. No manifest games, nothing gated.
  property var vendorIndex: ({})

  Process {
    id: vendorScan
    command: ["bash", "-c",
      'dirs="$HOME/.icons $HOME/.local/share/icons"; '
      + 'IFS=":"; for d in ${XDG_DATA_DIRS:-/usr/local/share:/usr/share}; do dirs="$dirs $d/icons"; done; unset IFS; '
      // ONE walk of each base, for both directories and both formats at
      // once. It was two finds per format per base, so every base was walked
      // four times (224ms against 94 here, startup only). Each path is tagged
      // with the rank those loops gave it -- svg before png, then the base's
      // place in $dirs, then apps before devices, then find's own order --
      // and a stable sort on the tags restores exactly the order they emitted,
      // so first-hit-wins below keeps the same files: the two indexes were
      // compared byte for byte, on this machine and on a tree built to test
      // the ranks.
      //
      // The parens are QUOTED, "(" and ")". Escaped, a backslash inside a QML
      // string is eaten by the JS lexer, the parens reach bash bare, and it
      // exits on a syntax error with an empty stdout -- a silent miss, which is
      // how a grouped find failed here the first time.
      + '{ n=0; for base in $dirs; do n=$((n + 1)); '
      + '[ -d "$base" ] && find "$base" "(" -path "*/apps/*" -o -path "*/devices/*" ")"'
      + ' "(" -name "*.svg" -o -name "*.png" ")" 2>/dev/null'
      + " | awk -v b=$n '{ print ($0 ~ /[.]svg$/ ? 0 : 1), b, (index($0, \"/apps/\") ? 0 : 1), NR, $0 }'; "
      + 'done; '
      + 'find /usr/share/pixmaps -maxdepth 1 "(" -name "*.svg" -o -name "*.png" ")" 2>/dev/null'
      + " | awk -v b=$((n + 1)) '{ print ($0 ~ /[.]svg$/ ? 0 : 1), b, 0, NR, $0 }'; }"
      + ' | sort -s -n -k1,1 -k2,2 -k3,3 -k4,4 | cut -d" " -f5-'
      // Collapse to one line per NAME before any of it crosses into QML.
      //
      // The sweep walks ~34k files and hands back 9106 paths, of which
      // _applyVendorIndex keeps 1364 -- first hit wins, so 85% of what it
      // parsed was discarded the moment it arrived. Measured: 544KB and 9ms of
      // main-thread parse to build an index that 79KB and ~1ms produces.
      //
      // Semantics are unchanged, and that was verified rather than assumed:
      // awk keeps the FIRST path per name, walking the stream in the same order
      // the loops emit it, so the svg pass still outranks the png pass and
      // $HOME/.icons still outranks every installed theme. Both indexes were
      // built and compared key by key -- 1364 names each, identical mapping.
      //
      // `[.]` rather than an escaped dot, deliberately. A backslash in this
      // string is eaten by the JS lexer before bash ever sees it -- the same
      // trap the two plain finds above exist for -- and `sub(/.[^.]*$/...)`
      // would silently strip from the FIRST character rather than the last dot.
      + " | awk -F/ '{ f=$NF; sub(/[.][^.]*$/, \"\", f); if (!(f in seen)) { seen[f]=1; print } }'"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root._applyVendorIndex(text)
    }
  }

  function _applyVendorIndex(text) {
    var idx = {}
    var lines = String(text || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      var pth = lines[i].trim()
      if (pth.length === 0) continue
      var slash = pth.lastIndexOf("/")
      var file = slash >= 0 ? pth.substring(slash + 1) : pth
      var dot = file.lastIndexOf(".")
      var name = dot > 0 ? file.substring(0, dot) : file
      // First hit wins and the svg pass runs first, so a scalable icon outranks
      // a raster of the same name -- AppLibrary's rule, kept deliberately.
      if (name.length > 0 && idx[name] === undefined) idx[name] = root._fileUrl(pth)
    }
    root.vendorIndex = idx
  }

  // Web apps: window class -> host -> desktop entry -> Icon= / Name=.
  //
  // An Omarchy web app is a Chromium window, and Chromium names it
  // chrome-<host><path>-Profile_N, which no icon index can match -- so Slack
  // arrived here as a Chrome glyph labelled "Chrome". The launcher never has
  // the problem because it never sees a window class: it lists desktop entries
  // and reads Icon= and Name= straight off them.
  //
  // There is nothing to join on directly -- these entries carry no
  // StartupWMClass -- so the host is the key. Slack.desktop execs
  // https://app.slack.com/... and the window class begins chrome-app.slack.com__
  // The host is the stable part; the path after it is a workspace/channel id
  // that changes, and the -Profile_N suffix is per browser profile.
  readonly property var webAppIndex: {
    var idx = ({})
    var vals = (DesktopEntries.applications && DesktopEntries.applications.values) || []
    for (var i = 0; i < vals.length; i++) {
      var e = vals[i]
      if (!e) continue
      var icon = String(e.icon || "")
      var ex = String(e.execString || e.command || "")
      var m = ex.match(/https?:\/\/([^\/"'\s]+)/)
      if (!m) continue
      if (idx[m[1]] === undefined)
        idx[m[1]] = ({ icon: icon, name: String(e.name || "") })
    }
    return idx
  }

  // Window class -> desktop entry, for classes that are not icon names.
  //
  // Cursor is the case in point: Hyprland reports the class `cursor`, the entry
  // is cursor.desktop carrying StartupWMClass=Cursor and Icon=co.anysphere.cursor,
  // and the file on disk is /usr/share/pixmaps/co.anysphere.cursor.png. Nothing
  // joins `cursor` to that filename except the entry, which is exactly why the
  // launcher shows it and a class-keyed index cannot.
  //
  // Keyed on both StartupWMClass and the entry id, lowercased, because
  // Hyprland's class and the entry's declaration disagree on case as often as
  // not -- `cursor` against `Cursor` here.
  readonly property var classIndex: {
    var idx = ({})
    var vals = (DesktopEntries.applications && DesktopEntries.applications.values) || []
    for (var i = 0; i < vals.length; i++) {
      var e = vals[i]
      if (!e) continue
      var rec = ({ icon: String(e.icon || ""), name: String(e.name || "") })
      var keys = [String(e.startupClass || ""), String(e.id || "").replace(/\.desktop$/, "")]
      for (var k = 0; k < keys.length; k++) {
        var key = keys[k].toLowerCase()
        if (key.length > 0 && idx[key] === undefined) idx[key] = rec
      }
    }
    return idx
  }

  // An entry's Icon= run through the same indexes a class goes through, so a
  // drop-in still outranks the vendor file.
  function _iconFromEntry(hit) {
    if (!hit) return ""
    var name = String(hit.icon || "")
    if (name.length === 0) return ""
    var flat = root.iconIndex[name]
    if (flat !== undefined) return flat
    var v = root.vendorIndex[name]
    if (v !== undefined) return v
    var own = root.pluginIconIndex[name]
    return own === undefined ? "" : own
  }

  function _webAppEntry(cls) {
    var c = String(cls || "")
    if (c.indexOf("chrome-") !== 0) return null
    var rest = c.substring(7)
    var cut = rest.indexOf("__")
    var host = cut > 0 ? rest.substring(0, cut) : rest.replace(/-Profile_\d+$/, "")
    if (host.length === 0) return null
    var hit = root.webAppIndex[host]
    return hit === undefined ? null : hit
  }

  function iconFor(cls) {
    var c = String(cls || "").trim()
    if (c.length === 0) return ""
    // Drop-ins win outright -- they are the deliberate override, and keeping
    // them first means precedence does not depend on AppLibrary's internals.
    var u = root.iconIndex[c]
    if (u !== undefined) return u
    // Then the desktop entry -- by class for a normal app, by host for a web
    // app. Both end at the same place: the Icon= the launcher reads.
    var w = root._iconFromEntry(root.classIndex[c.toLowerCase()])
    if (w.length > 0) return w
    w = root._iconFromEntry(root._webAppEntry(c))
    if (w.length > 0) return w
    var v = root.vendorIndex[c]
    if (v !== undefined) return v
    // Last: what this plugin ships. A gap-filler, never an override.
    var own = root.pluginIconIndex[c]
    return own === undefined ? "" : own
  }

  // `ls` directly rather than through a shell: Process runs the argv as given,
  // so the directory needs no quoting. A missing directory writes to stderr and
  // leaves stdout empty, which lands as an empty index -- every tile a glyph,
  // which is exactly the behaviour on a machine with no drop-ins at all.
  //
  // Once per launch, so a mark added afterwards is not seen until the shell
  // restarts. That is the honest cost of not watching the directory, and it is
  // stated in AGENTS.md rather than worked around: adding an icon is a
  // rare, deliberate act, and a watcher on three directories to catch it would
  // be machinery for nothing.
  //
  // On omarchy-cllpse-macos, the configuration this plugin came from, the
  // restart is automatic: its app-icons.sh hook restarts the shell from an EXIT
  // trap when a synced file actually changed. That is that configuration's
  // doing, not this plugin's, and worth knowing only because it is why the
  // staleness never shows up there. Note it is the hook, not `omarchy
  // theme set` -- theme-set pushes the palette in over IPC and restarts the
  // terminal, hyprctl, btop, opencode and helix, never the shell (measured: the
  // quickshell pid is unchanged across one). The hook restarts it from an EXIT
  // trap when, and only when, a synced file actually changed.
  //
  // Get that wrong and the failure is quiet in the worst way: the drop-in is
  // correct on disk, this index predates it, and the tile just keeps its Nerd
  // Font glyph with nothing to say why.
  Process {
    id: iconScan
    // Both roots in one pass. A missing directory is an stderr line and nothing
    // else -- the other root is still walked, and StdioCollector only reads
    // stdout -- which is exactly the degradation wanted: a machine with neither
    // gets an empty index rather than an error, and every tile keeps its glyph.
    command: ["find", root.userIconRoot, root.dotfilesIconDir, "-name", "*.svg"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root._applyIconIndex(text)
    }
  }

  function _applyIconIndex(text) {
    var idx = {}
    var lines = String(text || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      var pth = lines[i].trim()
      if (pth.length === 0) continue
      var slash = pth.lastIndexOf("/")
      var f = slash >= 0 ? pth.substring(slash + 1) : pth
      var dot = f.lastIndexOf(".")
      if (dot <= 0) continue
      // .svg only, deliberately, so one ink convention holds everywhere -- see
      // iconSize in the delegate.
      // Ignoring a stray .png here means a leftover from an older generation
      // cannot quietly reintroduce the second convention; the app falls back to
      // its glyph until the file is regenerated, which is the honest result.
      if (f.substring(dot + 1).toLowerCase() !== "svg") continue
      // First hit wins, and the user's own root is walked first, so a mark they
      // placed outranks anything synced in beside it.
      var name = f.substring(0, dot)
      if (idx[name] !== undefined) continue
      idx[name] = root._fileUrl(pth)
    }
    root.iconIndex = idx
  }

  // ── What is RUNNING in a terminal ───────────────────────────────────────────
  //
  // The window title is the only signal there is, and it took measuring to be
  // sure of that. Ghostty runs --gtk-single-instance=true, so every one of its
  // windows reports the SAME pid -- measured here, four windows all pid 3242 --
  // and the compositor cannot say which process belongs to which window. No
  // process-tree walk recovers it either: the shells are all children of that
  // one pid, and nothing ties a child back to a surface.
  //
  // The title turns out to be the better signal anyway. Ghostty's shell
  // integration sets it to the command AS TYPED, so an alias arrives as itself
  // -- `diff`, not `hunk diff` -- an idle shell shows its cwd, and Claude Code
  // overwrites it with its own status line. windowtitle/windowtitlev2 are
  // already in refreshEvents, so a processIcon follows the foreground command live
  // with no new machinery at all.

  // Command name -> icon name, for the cases where the two differ.
  //
  // Not in this file: it lives in icon-aliases.json at the plugin root, so it
  // can be edited without touching QML. Two separate reasons a mapping is
  // needed -- a shell alias means the title carries what was TYPED rather than
  // what ran, and a drop-in is named for a desktop entry's `Icon=` rather than
  // for any command. Everything unlisted resolves by its own name, which is most
  // of the set. README.md documents the shipped entries; the file itself is
  // strict JSON and carries no prose, because JSON has nowhere to put any.
  //
  // Watched, so a saved edit applies without a restart. `text()` is stale inside
  // the change signal itself -- Omarchy's own Color.qml records the same trap --
  // so both paths route through reload() -> onLoaded and always parse fresh
  // content.
  property var iconAliases: ({})

  FileView {
    path: root.pluginRoot + "icon-aliases.json"
    watchChanges: true
    printErrors: false
    onLoaded: root._applyIconAliases(text())
    onFileChanged: reload()
    // Absent is not the same as unparseable, and they are handled differently
    // below: a missing file means no aliases at all, which is a real state a
    // user can choose by deleting it.
    onLoadFailed: root._applyIconAliases("")
  }

  function _applyIconAliases(text) {
    var raw = String(text || "")
    if (raw.trim().length === 0) { root.iconAliases = ({}); return }
    var parsed
    try {
      parsed = JSON.parse(raw)
    } catch (e) {
      // Keep whatever was last loaded. A typo mid-edit should not make every
      // processIcon vanish; the file is watched, so the next good save fixes it.
      // The comment hint is here because this file used to strip `//` lines and
      // no longer does: JSON has no comments, so that is the likeliest mistake.
      console.warn("window-switcher: icon-aliases.json did not parse (" + e
        + ") -- keeping the previous mappings. Note it is strict JSON:"
        + " no comments, no trailing commas.")
      return
    }
    if (!parsed || typeof parsed !== "object" || parsed.constructor === Array) {
      console.warn("window-switcher: icon-aliases.json is not an object -- ignored")
      return
    }
    var idx = ({})
    for (var k in parsed)
      if (typeof parsed[k] === "string" && parsed[k].length > 0) idx[k] = parsed[k]
    root.iconAliases = idx
  }

  // Claude Code announces itself by overwriting the title with
  // "<status marker> <what it is working on>". Measured on this machine across
  // sessions: U+25D0, U+25D1 and U+2733. The marker tracks session state and
  // only the states seen so far are known, so the rest of the family is
  // included rather than waiting to be surprised by one.
  readonly property string claudeMarkers:
    "\u2733\u2722\u273B\u273D\u2736\u2739\u25D0\u25D1\u25D2\u25D3\u23FA"

  function _isTerminal(cls) {
    var c = String(cls || "").toLowerCase()
    return c.indexOf("ghostty") !== -1 || c.indexOf("alacritty") !== -1
      || c.indexOf("kitty") !== -1 || c.indexOf("foot") !== -1
      || c.indexOf("wezterm") !== -1 || c.indexOf("xterm") !== -1
      || c.indexOf("konsole") !== -1 || c.indexOf("terminal") !== -1
  }

  // The icon for what this window is showing, or "" for none: the program
  // running in a terminal, or the favicon of the site in a browser.
  //
  // One slot for both because it is one question -- a terminal and a browser
  // are alike in being a window you keep, whose contents are what you are
  // actually looking for under SUPER+TAB, and neither one's own mark says
  // which of four you meant. The badge answers that and the rules are the
  // same: drawn exactly as it comes, and absent rather than guessed at.
  //
  // Resolved through the SAME indexes a window class goes through, in the same
  // order, so a terminal process icon and an app tile can never disagree about
  // what a given program looks like. A favicon has no such index -- it comes
  // from the browser's own cache, see faviconIndex below.
  //
  // Most of these are answered by the vendor sweep or by icons/ here, which is
  // where the CLI and agent marks live. Drawn exactly as the file is, like
  // every other icon.
  //
  // No glyph fallback: at processIcon size a Nerd Font glyph is a smudge, and "no icon
  // for this" is better read as no processIcon than as a mark nobody can identify.
  function processIconFor(cls, title) {
    // A browser is showing a site rather than running a program. Keyed on the
    // page title with the browser's own name stripped, which is exactly what
    // was handed to the helper, so the two cannot disagree about the key.
    //
    // A web app is deliberately not included: its class already carries the
    // host, so iconFor resolves the site's own desktop entry as the TILE icon
    // and a badge would repeat it.
    if (root._isBrowser(cls) && !root._webAppEntry(cls)) {
      var key = root._pageTitle(cls, title)
      var fav = key.length > 0 ? root.faviconIndex[key] : undefined
      // typeof, not `!== undefined`: a page really titled "constructor" or
      // "toString" reads the INHERITED Object.prototype member out of a plain
      // object, and a function stringified into Image.source is a mess with no
      // error behind it. Page titles are arbitrary web content, so this one is
      // reachable in a way the command-name indexes above are not.
      return (typeof fav === "string") ? fav : ""
    }
    if (!root._isTerminal(cls)) return ""
    var t = String(title || "").trim()
    if (t.length === 0) return ""
    // An idle shell is titled with its working directory, and a directory is
    // not a program.
    if (t.charAt(0) === "~" || t.charAt(0) === "/") return ""

    var name = ""
    if (root.claudeMarkers.indexOf(t.charAt(0)) !== -1) {
      name = "claude"
    } else if (t.charCodeAt(0) > 0x2000 && t.charAt(1) === " ") {
      // A marker this does not know yet, in the shape Claude Code uses. Loose
      // on purpose and the one guess in here: nothing else on this machine
      // titles itself with a leading symbol and a space. If something starts,
      // it will wear the wrong processIcon and this is the line to tighten.
      name = "claude"
    } else {
      name = t.split(/\s+/)[0].toLowerCase()
      // A path-qualified command still names itself in its last segment.
      var slash = name.lastIndexOf("/")
      if (slash >= 0) name = name.substring(slash + 1)
    }
    if (name.length === 0) return ""

    // Aliased AFTER the branches, not inside one of them. It was inside the
    // last one to begin with, which meant a claude session -- recognised by its
    // marker and never by a command name -- skipped the table entirely and went
    // looking for "claude". The file is claude-code.svg, so it found nothing
    // and the tile drew no processIcon while every other program carrying a process icon correctly.
    var aliased = root.iconAliases[name]
    if (aliased !== undefined) name = aliased

    var flat = root.iconIndex[name]
    if (flat !== undefined) return flat
    var v = root.vendorIndex[name]
    if (v !== undefined) return v
    var own = root.pluginIconIndex[name]
    return own === undefined ? "" : own
  }

  // ── What a BROWSER window is showing ────────────────────────────────────────
  //
  // Same slot as the terminal's process icon and the same reasoning, but the
  // signal underneath is weaker and it is worth being plain about why.
  //
  // A terminal's title IS the command: shell integration writes it, so the
  // window says what it is running. A browser's title is the PAGE's own title,
  // chosen by the page, and there is no URL anywhere on the Wayland toplevel --
  // not in the class, not in the title, not on the handle. So the only join
  // available is title -> the browser's History DB -> the URL it recorded ->
  // its Favicons DB. That is two SQLite databases, which QML cannot read, hence
  // favicons.py; everything about how it reads them is documented there.
  //
  // Measured before building it, over the 200 most recently visited pages in
  // this profile: every one resolved a favicon, 11 of them through an exact
  // page URL and 189 through another page on the same host. 145 resolved the
  // identical icon the true URL would have; the 55 that did not were one
  // session of raw images opened off a CDN, whose titles the origin site shares
  // -- and there the origin's mark is the more useful answer anyway. Not one
  // genuine mis-attribution in the sample. Re-measure before trusting that on a
  // different browsing history.
  //
  // What it cannot do, and each of these ends as no badge rather than a wrong
  // one: a page never visited before in a profile this can find (nothing to
  // join to), an incognito window (nothing is recorded), and a local file or a
  // chrome:// page (no favicon cached). Firefox used to be on this list, and is
  // not: favicons.py carries a row for it, reading the places.sqlite /
  // favicons.sqlite schema the way it reads Chromium's History / Favicons.

  // Both families. favicons.py carries a row per family rather than a code
  // path, so what is browser-specific here is only this list of classes and
  // the title suffixes below -- the lookup itself knows nothing about either.
  //
  // "chrome" also matches a web app's chrome-<host>__-Profile_N class; both
  // callers exclude those explicitly rather than tightening this, since the
  // class genuinely IS a browser -- it is only that a web app already wears the
  // site's own icon on the tile.
  //
  // brwsr is Chromium underneath (CEF), with its profile in
  // ~/.local/share/brwsr/Default, which the sweep reaches. Its window
  // title is the page's title alone, so it needs no entry in the suffixes below.
  function _isBrowser(cls) {
    var c = String(cls || "").toLowerCase()
    return c.indexOf("chromium") !== -1 || c.indexOf("vivaldi") !== -1
      || c.indexOf("helium") !== -1 || c.indexOf("brwsr") !== -1
      || c.indexOf("firefox") !== -1 || c.indexOf("librewolf") !== -1
      || c.indexOf("waterfox") !== -1 || c.indexOf("floorp") !== -1
      || root._hasWord(c, "chrome", "brave", "edge", "opera", "zen")
  }

  // Product names a browser appends to its window title, longest first.
  //
  // Order is load-bearing: " - Chrome" is a suffix of " - Google Chrome", so
  // testing the short one first would turn "Docs - Google Chrome" into
  // "Docs - Google" and the lookup would find nothing. Same for Edge, and for
  // "Mozilla Firefox" against "Mozilla Firefox Private Browsing".
  readonly property var browserTitleSuffixes: [
    "Mozilla Firefox Private Browsing", "Google Chrome", "Microsoft Edge",
    "Mozilla Firefox", "Zen Browser", "LibreWolf", "Waterfox", "Chromium",
    "Vivaldi", "Firefox", "Chrome", "Floorp", "Helium", "Brave", "Opera", "Zen"
  ]

  // Both separators a browser puts in front of that name. Chromium-family uses
  // a hyphen, Firefox-family an EM DASH -- written as an escape rather than
  // literally so it cannot be mangled by an editor or a diff tool, which is a
  // silent failure here: the suffix would simply never match and every Firefox
  // tile would look up a title that has a browser name glued to the end of it.
  readonly property var browserTitleSeparators: [" - ", " \u2014 "]

  // The page's own title: the window title with the browser's name taken off.
  //
  // This is the lookup key on both sides -- it is what goes to favicons.py and
  // what comes back keyed by -- so the two cannot drift. A fork not in the list
  // above keeps its suffix, matches no history row and simply gets no badge,
  // which is the same outcome as any other miss.
  function _pageTitle(cls, title) {
    var t = String(title || "").trim()
    if (t.length === 0) return ""
    for (var i = 0; i < root.browserTitleSuffixes.length; i++) {
      for (var j = 0; j < root.browserTitleSeparators.length; j++) {
        var suf = root.browserTitleSeparators[j] + root.browserTitleSuffixes[i]
        if (t.length > suf.length && t.substring(t.length - suf.length) === suf)
          return t.substring(0, t.length - suf.length).trim()
      }
    }
    return t
  }

  // Page title -> a data: URL holding the favicon PNG.
  //
  // data:, not a file. QML's Image takes one -- verified against a file:// URL
  // of the same bytes, both reaching Image.Ready at the same sourceSize -- so
  // the PNG never touches the disk and this plugin still writes nothing.
  //
  // Pruned to what is on screen on every refresh, so it is bounded by the
  // number of browser windows open rather than growing with everywhere you
  // have been this session.
  property var faviconIndex: ({})

  // The keys of the query in flight, in the order they were passed. favicons.py
  // answers by INDEX rather than by echoing the title back, so a tab or any
  // other separator inside a page title cannot break the parse.
  //
  // Only the keys with no answer yet, which is not the same set as what is on
  // screen -- hence faviconLive beside it. A title that already resolved cannot
  // have changed, because the title IS the key: a page that becomes something
  // else becomes a different key. So re-asking about it buys nothing, and at
  // scale it is the expensive half: `urls.title` carries no index in Chromium's
  // schema, so every lookup is a full table scan -- measured 0.02ms at this
  // profile's 730 rows, but 5.2ms at 100k and 25.5ms at 500k, per title.
  property var faviconKeys: []

  // Every browser page title on screen. The index is pruned to this, so it
  // stays bounded by the number of browser windows open rather than growing
  // with everywhere you have been this session.
  property var faviconLive: []

  // Browser profiles, swept once per session -- the fourth index scan in this
  // file, and for the same reason as the other three: it is a walk of the
  // filesystem whose answer does not change while the shell runs.
  //
  // Unlike the other three it is NOT started in Component.onCompleted, but on
  // first sight of a browser window; see _refreshFavicons.
  //
  // It has to be a sweep rather than a list of browsers, or every fork would
  // need a line here; favicons.py identifies a profile by the two database
  // files in it instead. That costs 10.5ms, which is why it is paid ONCE.
  // Leaving it in the per-query path was the version before this and it was
  // the second-largest cost in a run whose actual SQL is 0.43ms.
  //
  // A browser installed after the shell started is not found until a restart,
  // which is the same contract the icon index already has.
  property var faviconProfiles: []

  // Whether the sweep has RUN, which is not the same as whether it found
  // anything: a machine with no browser installed must sweep once and never
  // again, not once per title change.
  property bool faviconSwept: false

  // How many times each on-screen title has been ASKED about without an answer
  // coming back. The cap below is what makes the retry bounded rather than a
  // poll: a title that can never resolve -- an incognito window, a local file,
  // a chrome:// page -- costs three spawns spread over half a minute and then
  // stops, while one that was merely EARLY gets the second look it needs.
  //
  // Pruned alongside faviconIndex, so it stays bounded by what is on screen. A
  // window that navigates away and back starts over, which is right: that is a
  // fresh sighting, and the database it failed against has moved on since.
  property var faviconTries: ({})

  // Three attempts at 12s apart covers ~24s against the 10.07s Chromium takes
  // to commit a visit -- measured, and it is kCommitIntervalSeconds rather
  // than a figure worth re-deriving. Two would just about do for Chromium on
  // its own and leaves nothing for a profile that is mid-write on the retry.
  readonly property int faviconMaxTries: 3

  // Set by faviconRetry alone and cleared by the first _refreshFavicons that
  // reads it. It is what lets a retry through the unchanged-key-set guard
  // WITHOUT letting every window event through it -- which is the whole reason
  // that guard exists. See _refreshFavicons.
  property bool faviconRetryDue: false

  Process {
    id: faviconDiscover
    command: ["python3", "-S", root.pluginRoot + "favicons.py", "--discover"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root._applyFaviconProfiles(text)
    }
  }

  function _applyFaviconProfiles(text) {
    var out = []
    var lines = String(text || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      var tab = lines[i].indexOf("\t")
      if (tab <= 0) continue
      out.push("--profile")
      out.push(lines[i].substring(0, tab))
      out.push(lines[i].substring(tab + 1))
    }
    root.faviconProfiles = out
    root.faviconSwept = true
    if (out.length === 0) return
    // A refresh can have run and missed while this sweep was still in flight --
    // it would have spawned with no --profile, and the helper's own fallback
    // discovery is the slow path this exists to avoid. Clearing faviconLive is
    // what makes the retry actually happen: _refreshFavicons compares the
    // titles on screen against it and returns early when they match, so
    // restarting the timer alone would be a no-op. Anything already answered
    // is still skipped, since the retry only asks about what has no answer.
    root.faviconLive = []
    faviconDebounce.restart()
  }

  Process {
    id: faviconProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root._applyFavicons(text)
    }
  }

  // Everything still on SCREEN, and nothing else.
  //
  // Keyed on faviconLive rather than on what was last asked about: the query
  // only covers titles with no answer yet, so pruning to it would throw away
  // every icon already resolved. A title still on screen that momentarily
  // failed to resolve keeps the icon it had -- re-assigning a tile's Image
  // source is what makes it flash -- while a window that has navigated away
  // takes its entry with it.
  function _pruneFavicons() {
    var live = root.faviconLive
    var idx = ({})
    for (var k = 0; k < live.length; k++) {
      var prev = root.faviconIndex[live[k]]
      if (typeof prev === "string") idx[live[k]] = prev
    }
    return idx
  }

  // Same bound as _pruneFavicons and for the same reason: keyed on what is on
  // screen, never on everything that has ever been asked about. typeof rather
  // than a plain test, like every other lookup in here -- a page titled
  // "constructor" reads the inherited Object.prototype member otherwise.
  function _pruneFaviconTries() {
    var live = root.faviconLive
    var t = ({})
    for (var k = 0; k < live.length; k++) {
      var n = root.faviconTries[live[k]]
      if (typeof n === "number") t[live[k]] = n
    }
    return t
  }

  function _applyFavicons(text) {
    var keys = root.faviconKeys
    var idx = root._pruneFavicons()
    var lines = String(text || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      var tab = lines[i].indexOf("\t")
      if (tab <= 0) continue
      var tab2 = lines[i].indexOf("\t", tab + 1)
      if (tab2 <= tab) continue
      var n = parseInt(lines[i].substring(0, tab), 10)
      if (!(n >= 0 && n < keys.length)) continue
      // The media type is sniffed from the blob rather than assumed: Chromium
      // re-encodes every favicon to PNG, Firefox stores what the site served,
      // and a data: URL that lies about its type is refused by Qt silently.
      var mime = lines[i].substring(tab + 1, tab2)
      // Checked, not trusted, because this file and favicons.py can be
      // DIFFERENT VERSIONS at runtime: `omarchy plugin update` replaces the
      // script on disk while this QML stays in the running shell until a
      // restart, so a field the old parser does not expect ends up spliced
      // into the URL. Seen for real -- a 2-field parser reading 3-field output
      // produced `data:image/png;base64,image/png<TAB>iVBOR...` and Qt logged
      // one "Unsupported image format" per frame. Rejecting the line instead
      // keeps a version skew silent, which is what every other failure here is.
      if (!/^[a-z]+\/[a-z0-9.+-]+$/.test(mime)) continue
      idx[keys[n]] = "data:" + mime + ";base64," + lines[i].substring(tab2 + 1)
    }
    root.faviconIndex = idx
    root.faviconTries = root._pruneFaviconTries()
    root._armFaviconRetry()
  }

  // Arm the second look only while there is something left to look for: a title
  // on screen, with no answer, that has not yet spent its attempts. Once every
  // live title is either answered or spent this arms nothing, so the retry
  // terminates instead of turning into a poll.
  function _armFaviconRetry() {
    var live = root.faviconLive
    for (var k = 0; k < live.length; k++) {
      if (typeof root.faviconIndex[live[k]] === "string") continue
      var n = root.faviconTries[live[k]]
      if ((typeof n === "number" ? n : 0) < root.faviconMaxTries) {
        faviconRetry.restart()
        return
      }
    }
    faviconRetry.stop()
  }

  function _sameKeys(a, b) {
    if (!a || !b || a.length !== b.length) return false
    for (var i = 0; i < a.length; i++) if (a[i] !== b[i]) return false
    return true
  }

  // Every browser page title on screen, once each, in toplevel order: what a
  // lookup would ask about. Web apps are left out -- see processIconFor.
  function _faviconKeysNow() {
    var vs = Hyprland.toplevels.values
    var keys = []
    var seen = ({})
    for (var i = 0; i < vs.length; i++) {
      var o = vs[i].lastIpcObject
      if (!o || o.mapped !== true) continue
      var cls = o["class"] || o.initialClass || ""
      if (!root._isBrowser(cls) || root._webAppEntry(cls)) continue
      var k = root._pageTitle(cls, o.title)
      // `=== 1`, not a truthiness test, for the same reason refreshEvents uses
      // one: a page titled "constructor" or "toString" would otherwise match
      // the inherited member and be dropped from every query.
      if (k.length === 0 || seen[k] === 1) continue
      seen[k] = 1
      keys.push(k)
    }
    return keys
  }

  // The browser titles the debounce was last restarted for. See _rebuild.
  property var faviconSeen: []

  function _refreshFavicons() {
    // Re-arm rather than drop. The timer has already fired by the time this
    // runs, so returning outright would leave the badge missing until some
    // unrelated event happened to restart it -- which on a quiet desktop can
    // be a long time.
    if (faviconProc.running) { faviconDebounce.restart(); return }
    var keys = root._faviconKeysNow()
    // Nothing to ask about, and nothing to clear either: leaving the index
    // alone means closing the last browser window does not discard answers a
    // reopened one would want back.
    if (keys.length === 0) return

    // Find the browser profiles the first time a browser window is actually
    // on screen, rather than at launch. Two reasons, and the second is the
    // better one: a session with no browser open never pays the 28ms sweep,
    // and -- since that sweep is a walk of the hidden directories of $HOME --
    // a machine that never opens a browser never has its home directory
    // examined by this plugin at all.
    //
    // Returning here rather than querying without profiles is deliberate: the
    // helper would fall back to sweeping for itself, per query, which is the
    // 31ms path this exists to avoid. _applyFaviconProfiles clears faviconLive
    // and restarts the debounce, so the query runs one cycle later with the
    // profiles in hand.
    if (!root.faviconSwept) {
      if (!faviconDiscover.running) faviconDiscover.running = true
      return
    }
    // Nowhere to look. A sweep that found no profile -- a browser this sweep
    // does not reach, a flatpak one -- is the end of it for the session:
    // favicons.py handed no --profile sweeps $HOME again for itself, so asking
    // anyway cost a process and a walk of the home directory for every new
    // title, up to three times each, to find nothing. A profile that appears
    // later is found at the next shell start, the contract the icon index has.
    if (root.faviconProfiles.length === 0) return
    // Every title on screen is already the subject of the last query, and the
    // TITLE cannot have changed -- it IS the key, so a page that becomes
    // something else becomes a different key. This is what keeps ordinary
    // browsing free: windowtitle fires on every page load and this refresh
    // hangs off the same debounce, so without it each one would cost a process.
    //
    // What an unchanged title does NOT settle is whether the ANSWER is
    // unchanged, which is what this guard was read as saying for as long as it
    // stood alone. The answer comes out of a database the browser writes on its
    // own schedule -- ~10s behind the navigation -- so the first look at a page
    // you just opened misses and a look a few seconds later hits. faviconRetry
    // is that second look, and faviconRetryDue is how it gets past here. A
    // window event still cannot, which is the point.
    var retry = root.faviconRetryDue
    root.faviconRetryDue = false
    if (root._sameKeys(keys, root.faviconLive) && !retry) return
    root.faviconLive = keys

    // Ask only about what has no answer yet AND has attempts left. Anything
    // answered is already correct by construction -- see faviconKeys -- and
    // anything out of attempts is a page this cannot resolve at all, which is a
    // state to stop paying for rather than one to keep testing.
    var ask = []
    for (var n = 0; n < keys.length; n++) {
      if (typeof root.faviconIndex[keys[n]] === "string") continue
      var tried = root.faviconTries[keys[n]]
      if ((typeof tried === "number" ? tried : 0) >= root.faviconMaxTries) continue
      ask.push(keys[n])
    }
    if (ask.length === 0) {
      // Nothing worth a process: every title here is either answered or spent.
      // Prune to the new set -- a window closed, or navigated back to a page
      // seen earlier -- and let _armFaviconRetry decide whether to come back.
      root.faviconKeys = []
      root.faviconIndex = root._pruneFavicons()
      root.faviconTries = root._pruneFaviconTries()
      root._armFaviconRetry()
      return
    }
    // Counted at ASK time rather than at failure time, because a query that
    // never answers at all -- no python3, a helper that died on start -- has to
    // count too or it would retry for ever. Rebuilt from `keys` rather than
    // mutated, which prunes it to the live set in the same pass.
    var tries = ({})
    for (var t = 0; t < keys.length; t++) {
      var was = root.faviconTries[keys[t]]
      tries[keys[t]] = (typeof was === "number" ? was : 0)
    }
    for (var a = 0; a < ask.length; a++) tries[ask[a]] = tries[ask[a]] + 1
    root.faviconTries = tries
    root.faviconKeys = ask

    // python3 rather than the sqlite3 CLI, although the CLI starts in 1ms
    // against python's 8 and this build's base64() would remove the encoding
    // step: the CLI has no way to BIND a value, so every window title -- which
    // is a string a remote web page chose -- would have to be escaped into SQL
    // text by hand, in a shell whose `writefile()` is one quote away. Not a
    // trade worth 7ms.
    //
    // `-S` skips the `site` module, which halves interpreter startup here
    // (16ms -> 8ms) and costs nothing: everything favicons.py imports is
    // stdlib, so it never needed site-packages on sys.path.
    //
    // The titles go on stdin, NUL-separated, not on the command line, which
    // every user on the machine can read (/proc/<pid>/cmdline, `ps`). The
    // process is created as `running` is set, so the write lands in its
    // buffer, and turning stdin off closes the pipe once that is written,
    // which is the end of input the helper reads to.
    faviconProc.command = ["python3", "-S", root.pluginRoot + "favicons.py"]
      .concat(root.faviconProfiles).concat(["--stdin"])
    faviconProc.stdinEnabled = true
    faviconProc.running = true
    faviconProc.write(ask.join("\u0000"))
    faviconProc.stdinEnabled = false
  }

  // Friendly app name for the class, shown ahead of the window title as
  // "App Name (title)". Same class-matching idiom as glyphFor, so the two
  // stay in step.
  //
  // Three steps, most specific first: a web app is named by its own desktop
  // entry rather than by the browser hosting it; then the curated list below,
  // which exists only for names we deliberately disagree with the entry about;
  // then the entry's Name=, which is what the launcher shows. Title-casing the
  // raw class (last segment of a reverse-DNS style class, e.g.
  // "org.gnome.Nautilus") is the last resort, for a window whose class joins to
  // no entry at all, rather than leaving the tile unlabelled.
  function nameFor(cls) {
    // A web app is named by its desktop entry, not by the browser hosting it.
    // Without this the Slack tile reads "Chrome" -- correct for the class,
    // useless on screen, and identical to every other web app you have.
    var w = root._webAppEntry(cls)
    if (w && w.name.length > 0) return w.name
    var c = String(cls || "").toLowerCase()
    function has() {
      for (var i = 0; i < arguments.length; i++)
        if (c.indexOf(arguments[i]) !== -1) return true
      return false
    }
    if (has("ghostty")) return "Ghostty"
    else if (has("alacritty")) return "Alacritty"
    else if (has("kitty")) return "Kitty"
    else if (has("foot")) return "Foot"
    else if (has("wezterm")) return "WezTerm"
    else if (has("xterm")) return "XTerm"
    else if (has("konsole")) return "Konsole"
    else if (has("firefox")) return "Firefox"
    else if (has("librewolf")) return "LibreWolf"
    else if (has("floorp")) return "Floorp"
    else if (has("zen-browser", "zen_browser")) return "Zen"
    else if (has("waterfox")) return "Waterfox"
    else if (has("chromium")) return "Chromium"
    else if (root._hasWord(c, "chrome")) return "Chrome"
    else if (has("helium")) return "Helium"
    else if (has("vivaldi")) return "Vivaldi"
    else if (root._hasWord(c, "brave")) return "Brave"
    else if (root._hasWord(c, "edge")) return "Edge"
    else if (root._hasWord(c, "opera")) return "Opera"
    else if (has("cursor")) return "Cursor"
    else if (root._isVsCode(c)) return "VS Code"
    else if (has("sublime")) return "Sublime Text"
    else if (has("jetbrains", "idea")) return "IntelliJ IDEA"
    else if (has("pycharm")) return "PyCharm"
    else if (has("webstorm")) return "WebStorm"
    else if (has("zed")) return "Zed"
    else if (has("vim")) return "Vim"
    else if (has("emacs")) return "Emacs"
    else if (has("steam")) return "Steam"
    else if (has("spotify")) return "Spotify"
    else if (has("vlc")) return "VLC"
    else if (has("mpv")) return "mpv"
    else if (has("celluloid")) return "Celluloid"
    else if (has("gimp")) return "GIMP"
    else if (has("inkscape")) return "Inkscape"
    else if (has("krita")) return "Krita"
    else if (has("thunderbird")) return "Thunderbird"
    else if (has("discord")) return "Discord"
    else if (has("slack")) return "Slack"
    else if (has("telegram")) return "Telegram"
    else if (has("signal")) return "Signal"
    else if (has("beeper")) return "Beeper"
    else if (has("nautilus", "files")) return "Files"
    else if (has("thunar")) return "Thunar"
    else if (has("pcmanfm")) return "PCManFM"
    else if (has("dolphin")) return "Dolphin"
    else if (has("nemo")) return "Nemo"
    else if (has("obsidian")) return "Obsidian"
    else if (has("obs")) return "OBS Studio"
    else if (has("pinta")) return "Pinta"
    else if (has("imv")) return "Image Viewer"
    else if (has("kdenlive")) return "Kdenlive"
    else if (has("evince", "papers")) return "Document Viewer"
    else if (has("zathura")) return "Zathura"
    else if (has("okular")) return "Okular"
    else if (has("libreoffice-writer")) return "LibreOffice Writer"
    else if (has("libreoffice-calc")) return "LibreOffice Calc"
    else if (has("libreoffice-impress")) return "LibreOffice Impress"
    else if (has("libreoffice-draw")) return "LibreOffice Draw"
    else if (has("libreoffice-base")) return "LibreOffice Base"
    else if (has("libreoffice-math")) return "LibreOffice Math"
    else if (has("libreoffice")) return "LibreOffice"
    else if (has("localsend")) return "LocalSend"
    else if (has("moonlight")) return "Moonlight"
    else if (has("xournal")) return "Xournal++"
    else if (has("cliamp")) return "cliamp"
    else if (has("docker")) return "Docker"
    else if (has("qv4l2", "qvidcap")) return "Qt V4L2"
    else if (has("cheese")) return "Cheese"
    else if (has("omacalc")) return "Omacalc"
    else if (has("omawrite")) return "Omawrite"
    else if (has("omacut")) return "Omacut"

    // Nothing curated matched -- take the name off the desktop entry, which is
    // the same Name= the launcher reads, so the two surfaces agree by
    // construction instead of by a second list kept in step by hand.
    //
    // Figma Desktop is the case that exposed it: the launcher showed
    // "Figma Desktop" (its entry's Name=) while a hardcoded has("figma") here
    // answered "Figma". The chain above is now only for names we deliberately
    // disagree with the entry about -- "VS Code" over "Visual Studio Code",
    // "mpv" over mpv.desktop's "Media Player" -- and everything else resolves
    // itself, including apps that are not in it at all.
    //
    // The join is classIndex's, so it is only as good as the entry's
    // StartupWMClass. Upstream's Figma entry declares StartupWMClass=Figma
    // against a live class of `figma-desktop`, which matches nothing; the local
    // entry is corrected to the class Hyprland actually reports.
    var e = root.classIndex[c]
    if (e && String(e.name || "").length > 0) return String(e.name)

    var seg = String(cls || "").split(".").pop().replace(/[-_]+/g, " ").trim()
    if (!seg) return ""
    return seg.replace(/\w\S*/g, function (w) {
      return w.charAt(0).toUpperCase() + w.slice(1)
    })
  }

  // Window titles come from arbitrary apps and sometimes carry icon glyphs,
  // emoji or other symbols that don't exist in the menu font and render as
  // tofu boxes. Rather than a Unicode-range regex (whose \p{} property
  // escapes aren't reliably supported by every JS engine build), this is a
  // plain character whitelist checked by String.indexOf -- easy to read and
  // to extend with one more character.
  readonly property string titleWhitelist:
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789æøåÆØÅ" +
    " ,.-:()&'!?"

  function sanitizeTitle(s) {
    var str = String(s || "")
    // Hoisted: this is a QML property read, and it sat inside the loop -- one
    // lookup per character of every title on every rebuild.
    var allowed = root.titleWhitelist
    var out = ""
    for (var i = 0; i < str.length; i++) {
      var ch = str.charAt(i)
      if (allowed.indexOf(ch) !== -1) out += ch
    }
    return out.trim()
  }

  Process { id: focusProc }
  Process { id: moveProc }
  Process { id: placeProc }
  Process { id: splitProc }
  Process { id: wsOrderProc }


  // ── Window list ─────────────────────────────────────────────────────────────
  //
  // Kept warm from Hyprland's event socket rather than rebuilt by shelling out
  // to `hyprctl clients -j` on every summon. Two things made that worth doing:
  //
  //  - The old path spawned a process and parsed its JSON on every open. That
  //    turned out NOT to be the visible cost: end-to-end open latency measured
  //    the same (~40ms) before and after, because it is dominated by the
  //    `omarchy-shell shell summon` spawn in the keybind itself. One less
  //    process per keypress is still worth having, but it is not why this
  //    changed.
  //  - It then assigned `root.wins` unconditionally. Measured with a delegate
  //    lifecycle probe, a repeat open rebuilt a list that was byte-identical
  //    (`same=true`) and still reset the ListView, destroying and recreating
  //    cells. A recreated cell's icon Image starts out `Loading`, so the
  //    delegate falls back to its Nerd Font glyph for a frame or two before the
  //    icon pops in -- the flicker.
  //
  // What is live and what is not, measured against this Quickshell build:
  //
  //  - `Hyprland.rawEvent` is live -- openwindow/closewindow/movewindow/... all
  //    arrive on the event socket as they happen.
  //  - `toplevel.activated` is live, and tracks focus with no refresh at all.
  //  - `toplevel.lastIpcObject` is a SNAPSHOT, not live. Its `focusHistoryID`
  //    sat at 2/1/0 across two focus changes. So the ordering fields (`at`,
  //    `class`, `workspace`) need an explicit refreshToplevels(), and the
  //    focused window has to come from `activated`, never focusHistoryID.
  //  - `Hyprland.toplevels` is populated lazily. In a bare Quickshell instance
  //    it is EMPTY until something calls refreshToplevels(); inside the Omarchy
  //    shell it already held 3 entries by the time this plugin's onCompleted
  //    ran. Both are true, which is why the prime below does BOTH: refresh (for
  //    the empty case) and rebuild (for the already-populated case). Relying on
  //    a valuesChanged signal instead deadlocks the already-populated case --
  //    the signal has already been and gone, and the list stays empty forever.
  //    That was a real bug here, not a hypothetical.
  //
  // The refresh needs its rebuild SCHEDULED as well, the way every other
  // refresh here has one (see open()'s cold path). The plain _rebuild() runs
  // at once, before the refresh it follows can have landed, and when the
  // toplevels are there but their lastIpcObject is not yet filled in it finds
  // nothing; the refresh then fills them in without firing valuesChanged, so
  // nothing rebuilt again until the first open or an unrelated event.
  Component.onCompleted: {
    iconScan.running = true
    vendorScan.running = true
    pluginIconScan.running = true
    Hyprland.refreshToplevels()
    root._rebuild()
    rebuildAfterRefresh.restart()
  }

  // Events that can change the set of windows or their on-screen order. Focus
  // changes are deliberately absent: `activated` already tracks those live, and
  // refreshing on them would rebuild the list on every commit.
  //
  // A lookup object rather than an array: onRawEvent runs for EVERY event on
  // the compositor socket, and this stays one hash probe however many event
  // names get added below. The `=== 1` test (not a truthiness test) is what
  // keeps an event named after something on Object.prototype -- "constructor",
  // "toString" -- from matching the inherited member.
  readonly property var refreshEvents: ({
    openwindow: 1, closewindow: 1, movewindow: 1, movewindowv2: 1,
    windowtitle: 1, windowtitlev2: 1, changefloatingmode: 1, fullscreen: 1,
    monitoradded: 1, monitorremoved: 1, changeworkspaceid: 1
  })

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (event.name === "custom") { root._overlayEvent(String(event.data)); return }
      if (root.refreshEvents[event.name] !== 1) return
      if (event.name === "changeworkspaceid") workspaceResync.restart()
      refreshDebounce.restart()
    }
  }

  // Quickshell's own copy of the workspaces, brought back in line after a
  // workspace changes number.
  //
  // Hyprland reports a renumbering as `changeworkspaceid>>OLD,NEW`, and
  // Quickshell 0.3.1 has no handler for it (connection.cpp handles neither the
  // name nor the change), so on its own it goes on holding each workspace
  // object under its OLD id. Omarchy's bar reads exactly that state: its pips
  // are occupied by a workspace's `toplevels` and lit by `focusedWorkspace`, so
  // after a reorder it showed the old numbers occupied and the wrong one lit.
  //
  // Quickshell 0.3.2 has a handler (connection.cpp at 2b4501a, the build
  // Omarchy 4.5 ships): it re-keys the workspace object to the new id in
  // place, and a workspace not renamed takes the new id as its name. There
  // the refreshes below only confirm what the event already did, and Omarchy
  // 4.5's bar refreshes on the event itself as well. They stay for 0.3.1,
  // and everything below is about 0.3.1.
  //
  // Nothing here can rename an object -- a workspace's id is fixed once it is
  // created -- but the three refreshes together re-link everything to the
  // object for the right id. refreshToplevels() (refreshDebounce, 24ms after
  // the event) moves every window onto the object for its workspace's NAME,
  // creating any that are missing with no id yet; refreshWorkspaces() then
  // fills those ids in, and refreshMonitors() moves the monitor's active
  // workspace, which is what focusedWorkspace follows. Hence the order, and
  // this running well after the toplevel refresh has landed.
  //
  // What it cannot do is drop an object whose id stopped existing: both refresh
  // calls QML can reach run with canCreate false, which neither creates nor
  // removes, and only a destroy event or a config reload does. On 0.3.1 that
  // costs a dim bar pip for a workspace above 5 that a reorder emptied, until
  // the next reload or the next visit to it. Up to 5 the bar draws a pip
  // regardless. On 0.3.2 the object itself moves, so none is left behind.
  Timer {
    id: workspaceResync
    interval: 120
    repeat: false
    onTriggered: { Hyprland.refreshWorkspaces(); Hyprland.refreshMonitors() }
  }

  // ── One overlay at a time ───────────────────────────────────────────────────
  //
  // Opening announces itself on Hyprland's event socket, and any other overlay
  // that is open when the announcement arrives closes. The last one opened
  // wins. The supermenu (cllpse.supermenu) does the same, so SUPER+SPACE over
  // the strip cancels the strip, and SUPER+TAB or a corner over the supermenu
  // cancels the supermenu. Neither plugin names the other: each sends its own
  // id and closes on any id that is not its own, so a third overlay joins by
  // doing the same two things.
  //
  // The channel is Hyprland's own: hl.dsp.event(data) puts `custom>>data` on
  // socket2 for every client, and Hyprland.rawEvent already hands this process
  // every line of it (name "custom", data after the first `>>`). The event is
  //
  //   custom>>overlay-open>><plugin id>
  //
  // and `hyprctl dispatch 'hl.dsp.event("overlay-open>>x")'` closes the strip
  // from a shell, which is how this was tested.
  //
  // Cancel, not commit: dismiss() focuses nothing. SUPER released after
  // SUPER+SPACE took the strip away reaches commit() with `opened` false,
  // which focuses nothing either.
  //
  // Sent on every change of `opened` to true, the cold path included, so the
  // two cannot both be up. If both open inside one round trip, each sees the
  // other's announcement and both close. Neither stays open over the other.
  onOpenedChanged: {
    if (root.opened)
      Hyprland.dispatch('hl.dsp.event("overlay-open>>' + root.pluginId + '")')
  }

  function _overlayEvent(data) {
    if (!data.startsWith("overlay-open>>")) return
    if (data.slice("overlay-open>>".length) === root.pluginId) return
    if (root.opened) root.dismiss()
  }

  // A single window move emits several events in a burst; coalesce them into
  // one refresh rather than one IPC round-trip each.
  Timer {
    id: refreshDebounce
    interval: 24
    repeat: false
    onTriggered: { Hyprland.refreshToplevels(); rebuildAfterRefresh.restart() }
  }

  // refreshToplevels() rewrites each toplevel's lastIpcObject in place. The
  // values array itself is untouched, so valuesChanged does NOT fire and the
  // rebuild has to be scheduled by hand once the IPC round-trip has landed.
  Timer {
    id: rebuildAfterRefresh
    interval: 40
    repeat: false
    onTriggered: {
      // The refresh an open asked for is let through the freeze, once. See
      // _openStepped.
      var settle = root.openSettle
      root.openSettle = false
      root._rebuild(settle, true)
    }
  }

  // Favicons are looked up on the same signal the window list is, one step
  // slower. A page load changes the title two or three times before it settles
  // -- a bare host, then the real title -- and each one reaches this; 400ms is
  // long enough that only the settled title is ever asked about, and short
  // enough that the answer is waiting before the strip is next opened. Only a
  // change to the browser titles restarts it -- see _rebuild.
  //
  // Deliberately NOT hung off open(): a lookup there would land after the tiles
  // were already on screen and the icon would pop in. Keeping the index warm
  // instead means the common case -- a window whose page has not changed since
  // the last time -- draws its badge in the first frame.
  Timer {
    id: faviconDebounce
    interval: 400
    repeat: false
    onTriggered: root._refreshFavicons()
  }

  // The second look -- and the reason a badge appears at all on a page you have
  // only just opened.
  //
  // A browser does not write a visit to its history database when it happens.
  // Chromium batches and commits 10.07s later: measured against a throwaway
  // profile, navigation driven over DevTools, polling the DB exactly as
  // favicons.py opens it. The lookup above runs ~464ms after a title settles --
  // 24ms of refreshDebounce, 40ms of rebuildAfterRefresh, 400ms of the debounce
  // -- so the page in front of you is invisible to that query by construction,
  // every single time.
  //
  // On its own that would be a transient miss. What made it PERMANENT was the
  // unchanged-key-set guard in _refreshFavicons: the title on screen does not
  // change, so the key set does not change, so nothing ever asked again.
  // Measured on a real profile, 70% of navigations were to a URL with no prior
  // visit -- so most pages silently never got a badge for the life of that
  // window on them, which is exactly what this read as in use.
  //
  // 12s rather than 10.1: a retry landing ON the commit races it.
  Timer {
    id: faviconRetry
    interval: 12000
    repeat: false
    onTriggered: { root.faviconRetryDue = true; root._refreshFavicons() }
  }

  Connections {
    target: Hyprland.toplevels
    function onValuesChanged() { root._rebuild(false, true) }
  }

  // Focus history. Only shifts when where you are actually changes, so
  // re-focusing the same window does not lose the one before it -- otherwise
  // committing to where you already are would erase the thing you wanted to go
  // back to. The workspace is watched as well as the window because going to
  // an empty workspace changes only the workspace.
  Connections {
    target: Hyprland
    function onActiveToplevelChanged() { root._noteHere() }
    function onFocusedWorkspaceChanged() { root._noteHere() }
  }

  // The history key for where you are: the focused window's address, or
  // "ws:N" when the window Quickshell calls active is not on the focused
  // workspace -- which, given what it does with an empty workspace's focus
  // (see focusHistory), is how being on one reads here.
  //
  // By id, which is what the tiles go by, rather than by object: Quickshell
  // 0.3.1's workspace objects lag a re-arrange, see workspaceResync.
  //
  // A switch to a window on another workspace is two events, the workspace
  // first, and between them this reads "ws:" + the new workspace with the old
  // window still active. That workspace holds the window being switched to,
  // so it has no tile, and _mruIndex steps over it.
  function _hereKey() {
    var ws = Hyprland.focusedWorkspace
    var t = Hyprland.activeToplevel
    if (t && (!ws || !t.workspace || t.workspace.id === ws.id)) return root._addr(t.address)
    return ws ? "ws:" + ws.id : ""
  }

  function _noteHere() {
    // A re-arrange renumbers the workspaces under Quickshell, which catches up
    // in steps (see workspaceResync), and in between the window and the
    // workspace can disagree. _wsDragDrop carries the history across itself.
    if (wsOrderProc.running || workspaceResync.running) return
    var k = root._hereKey()
    if (k === "" || k === root.focusHistory[0]) return
    if (k === root.splitFocusGuard) return
    var h = [k]
    for (var i = 0; i < root.focusHistory.length && h.length < root.focusHistoryDepth; i++)
      if (root.focusHistory[i] !== k) h.push(root.focusHistory[i])
    root.focusHistory = h
  }

  // Hyprland's own addresses carry an 0x prefix in the IPC object but not on
  // the toplevel handle. Compared raw, nothing ever matches and every open
  // starts from index 0.
  function _addr(a) {
    var t = String(a || "")
    return t.indexOf("0x") === 0 ? t.substring(2) : t
  }

  // Where the tile for `a` (an _addr, or "ws:N") sits in the strip, or -1.
  function _indexOfAddr(a) {
    for (var i = 0; i < root.wins.length; i++)
      if (root._addr(root.wins[i].address) === a) return i
    return -1
  }

  // A drop is still landing: its move, its walk and the rebuilds behind them
  // are let through the freeze until dropUnfreeze runs out, so the strip can
  // still re-sort under the pointer. A drag that began now would be carrying
  // an index into a list about to change, so it waits until this is over --
  // a pressed tile is held by its address meanwhile -- and the drag starts
  // with the next movement after it. The same holds for the few dozen
  // milliseconds an open's own refresh takes to come back (openSettle).
  function _landing() {
    return dropUnfreeze.running || root.openSettle
  }

  function _rebuild(force, fromRefresh) {
    // Ahead of the freeze below, on purpose. The MODEL is frozen while the
    // strip is up, but faviconIndex is a root property the delegates bind
    // through rather than part of the model, so an answer that lands mid-open
    // reaches the tile without reshuffling anything.
    //
    // Only when the browser titles on screen have changed. Every rebuild used
    // to restart it, and a rebuild follows ANY window's title: a terminal whose
    // title ticks faster than the ~464ms the chain takes -- a Claude session's
    // status marker, a progress counter -- held every lookup off for as long
    // as it kept ticking.
    var browserTitles = root._faviconKeysNow()
    if (!root._sameKeys(browserTitles, root.faviconSeen)) {
      root.faviconSeen = browserTitles
      faviconDebounce.restart()
    }

    // Frozen while the strip is on screen: a macOS Cmd-Tab list does not
    // reshuffle under the hand holding it, and re-assigning the model mid-open
    // is exactly what made the icons flicker. The one refresh an open asks for
    // comes through as `force`, before a hand can be on anything -- see
    // _openStepped.
    //
    // A drop is the one thing that has to get through. It changed the list
    // ITSELF, deliberately, and freezing it out would leave the tile sitting in
    // the group it was just dragged out of. The exception is a WINDOW of time
    // rather than a single rebuild because the move is a hyprctl process: the
    // debounced refresh can beat it, see the list unchanged and stop there, and
    // the movewindow event that follows would then find the freeze back on.
    if (root.opened && !force && !dropUnfreeze.running) return

    var vs = Hyprland.toplevels.values
    var mapped = []
    for (var i = 0; i < vs.length; i++) {
      var o = vs[i].lastIpcObject
      if (!o || o.mapped !== true) continue
      if (!o.workspace || (o.workspace.id | 0) <= 0) continue // special / scratchpad
      // Agent terminals are deliberately NOT filtered, though they were once.
      // Omarchy launches them as `ghostty --class=org.omarchy.agent`, which at
      // the time only happened while working on this plugin -- hence the old
      // "this plugin's own dev window" skip. They are now simply how a Claude
      // session runs, so the filter hid the very window you were typing in and
      // made it unreachable with Cmd+Tab. Do not put it back without checking
      // that first.
      mapped.push(o)
    }

    // Loaded means a window actually SURVIVED the filters, not that Hyprland
    // has told us toplevels exist.
    //
    // vs.length > 0 was the earlier signal and it lied: right after a restart
    // the toplevel objects arrive before their lastIpcObject is filled in, so
    // every one of them fails the `!o` test above, mapped comes out empty, and
    // the flag said loaded while the strip held nothing but placeholders. Third
    // variant of the same bug -- the first counted wins.length, the second
    // trusted a returned refresh, this one trusted an unpopulated object.
    if (mapped.length > 0) root.listLoaded = true

    var out = []
    var occupied = ({})
    for (var j = 0; j < mapped.length; j++) {
      var m = mapped[j]
      var wid = (m.workspace && m.workspace.id) | 0
      occupied[wid] = true
      var t = (m.title && m.title !== "") ? m.title
        : (m.initialTitle && m.initialTitle !== "") ? m.initialTitle
        : ""   // no title -- the detail line renders an ellipsis for this
      out.push({
        kind: "window",
        address: m.address,
        title: t,
        cls: m["class"] || m.initialClass || "",
        ws: String((m.workspace && m.workspace.name) || "").trim(),
        wsId: wid,
        x: (m.at && m.at[0]) | 0,
        y: (m.at && m.at[1]) | 0,
        w: (m.size && m.size[0]) | 0,
        h: (m.size && m.size[1]) | 0,
        // Only a tiled window can be split -- see _splitTileAt.
        floating: m.floating === true,
        fullscreen: (m.fullscreen | 0) !== 0,
        pos: ""
      })
    }

    // A tile per empty workspace, so Cmd+Tab can reach a blank desktop the same
    // way it reaches a window -- previously the only route was the bar or a
    // workspace keybind.
    //
    // The synthetic "ws:N" address is what lets everything downstream stay as
    // it was: _sameWins still compares addresses and sees a real difference,
    // the focus history keys a blank desktop by it exactly as it keys a window
    // by its address, and commit() branches on kind. The history used to match
    // live window addresses only and never hit one of these, which is what
    // left a blank desktop out of SUPER+TAB's back-and-forth.
    var bases = root.workspaceBases
    for (var b = 0; b < bases.length; b++) {
      for (var w = bases[b] + 1; w <= bases[b] + root.emptyWorkspaceSlots; w++) {
        if (occupied[w]) continue
        out.push({
          kind: "workspace",
          address: "ws:" + w,
          title: "Empty",
          cls: "",
          ws: String(w),
          wsId: w,
          x: -1,
          y: -1,
          w: 0,
          h: 0,
          floating: false,
          fullscreen: false,
          pos: ""
        })
      }
    }

    // Order of appearance: workspace first (ascending id, matching the bar),
    // then left-to-right / top-to-bottom position within that workspace --
    // not MRU. The focused window is found separately, via `activated`. An
    // empty workspace carries x/y of -1, so it sorts to the head of its own id
    // -- which is the whole workspace, there being nothing else there.
    root._placePositions(out)

    out.sort(function (a, b) {
      if (a.wsId !== b.wsId) return a.wsId - b.wsId
      if (a.x !== b.x) return a.x - b.x
      return a.y - b.y
    })

    // A placement walk steps off THIS list, and the model is deliberately left
    // alone until the walk is over.
    //
    // Assigning it used to reset the ListView and take every delegate with it
    // -- measured on a nine-tile strip, one reorder was create 9 / destroy 9 --
    // so a three-place move blinked the whole strip three times while the user
    // watched it rearrange. The view now takes a count and rebinds instead (see
    // `list`), but each step would still show the window part way there. The
    // walk does not need the model to do its work, only a current list, which
    // is exactly what `out` is. So it steps off `out` and the strip updates
    // once, at the end, showing where the window came to rest.
    if (root.dropPlacePending) {
      root._placeStep(out)
      if (root.dropPlacePending) return
    }

    // The whole point: only touch the model when something actually changed.
    // An unchanged assignment re-runs every tile's bindings for nothing, and
    // one of another length resets the view.
    //
    // While the strip is up the highlight stays on the window it is on, not on
    // whatever slides into its place. The model only changes under an open
    // strip as it opens (see _openStepped) and while a drop lands, and a strip
    // opened in that time -- or the drop's own strip after the user has moved
    // the highlight on -- keeps its choice. A drop's follow, below, overrides
    // it in the drop's strip.
    if (!root._sameWins(out, root.wins)) {
      var held = root.opened && root.index >= 0 && root.index < root.wins.length
        ? root._addr(root.wins[root.index].address) : ""
      root.wins = out
      var at = held !== "" ? root._indexOfAddr(held) : -1
      if (at >= 0) root.index = at
    }

    // A drop moved a window; the sort has just put it somewhere else in the
    // strip. Carry the highlight with it, or releasing SUPER focuses whatever
    // slid into the index the dragged tile used to occupy.
    if (root.dropFollowAddr !== "") {
      var f = root._indexOfAddr(root.dropFollowAddr)
      if (f >= 0) root.index = f
    }

    if (!root.listPending) return

    // Only a rebuild the REFRESH scheduled owns the cold-start queue.
    //
    // open() also calls _rebuild() synchronously on every press while the list
    // is still cold, to catch a refresh that landed silently. That probe runs
    // BEFORE the press it was called for is added to pendingSteps, so letting
    // it fall through here cleared the presses already queued -- listPending is
    // true by then, so the guard above no longer stops it -- and a double-tap
    // inside the ~10ms window arrived as a single step, the exact loss
    // pendingSteps exists to prevent. Returning also leaves listPending set,
    // so the press it belongs to does not re-fire a refresh already in flight.
    //
    // open() applies the queue itself in the one case this skips: the probe
    // finding the list ready.
    if (!fromRefresh) return

    root.listPending = false
    // Deliberately NOT marking the list loaded here.
    //
    // It used to, on the reasoning that a returned refresh is authoritative
    // even when empty. It is not, right after a shell restart: refreshToplevels
    // can come back before Hyprland's toplevel list has reached us, so an empty
    // answer marked the list loaded, the placeholders sailed through the
    // length check, and the strip opened on five empty workspaces with six
    // windows on screen. Only actually SEEING a toplevel counts -- see the
    // vs.length check at the top of this function.
    //
    // The cost is a genuinely window-less session, where the strip then never
    // opens at all. That was the behaviour before empty workspaces existed, and
    // a session with no windows has nothing to switch between but blank
    // desktops.

    // Cold-start presses that landed before the list did.
    //
    // listLoaded is checked as well as the count, and that is the whole point:
    // out.length counts empty-workspace placeholders, so a refresh that came
    // back before Hyprland's toplevels reached us still clears the bar here and
    // opens the strip on five empty workspaces. The count cannot tell "nothing
    // to switch to" from "nothing arrived yet"; the flag can. Dropping the
    // queued presses in that case costs one keypress, which beats opening onto
    // a list that is wrong.
    if (!root.listLoaded || out.length < 2) { // nothing to switch to, or nothing yet
      root.pendingSteps = 0
      root.pendingCommit = false
      return
    }
    root._openStepped(root.pendingSteps)
    if (root.pendingCommit) { root.pendingCommit = false; root.commit() }
  }

  // Where each window sits on its own workspace, for the position dot on its
  // tile: "<vertical> <horizontal>", from top / middle / bottom / full and
  // left / center / right / full, or "" for nothing to show.
  //
  // Measured against the box the workspace's tiled windows cover between them,
  // not against the monitor, so gaps, the bar and reserved space drop out on
  // their own: a window touching that box's left edge and not its right is on
  // the left, whatever the numbers. One spanning both edges spans that axis --
  // "top full" is the top half, "full left" the left half -- and one touching
  // neither is in the middle, a column or row between two others.
  //
  // A window whose dot would land in the tile's centre gets nothing: one that
  // spans or sits in the middle of BOTH axes -- alone on its workspace, a
  // middle column running the full height, a middle row the full width. The
  // centre says nothing about where to aim, and it lands on the tile's mark
  // (2026-10-22, the user's call). Nor do floating and fullscreen windows,
  // which are not part of the tiling, or empty workspaces.
  function _placePositions(arr) {
    var area = ({})
    for (var i = 0; i < arr.length; i++) {
      var o = arr[i]
      if (o.kind !== "window" || o.floating || o.fullscreen || o.w <= 0 || o.h <= 0) continue
      var b = area[o.wsId]
      if (!b) { area[o.wsId] = { x0: o.x, y0: o.y, x1: o.x + o.w, y1: o.y + o.h }; continue }
      b.x0 = Math.min(b.x0, o.x)
      b.y0 = Math.min(b.y0, o.y)
      b.x1 = Math.max(b.x1, o.x + o.w)
      b.y1 = Math.max(b.y1, o.y + o.h)
    }
    // Windows that share an edge of the box sit on it exactly; anything off it
    // is a whole gap away. The slack only absorbs rounding.
    var tol = 4
    for (var k = 0; k < arr.length; k++) {
      var w = arr[k]
      var box = (w.kind === "window" && !w.floating && !w.fullscreen) ? area[w.wsId] : null
      if (!box) { w.pos = ""; continue }
      var l = w.x - box.x0 <= tol
      var r = box.x1 - (w.x + w.w) <= tol
      var t = w.y - box.y0 <= tol
      var bt = box.y1 - (w.y + w.h) <= tol
      var hz = l && r ? "full" : l ? "left" : r ? "right" : "center"
      var vt = t && bt ? "full" : t ? "top" : bt ? "bottom" : "middle"
      var centred = (hz === "full" || hz === "center") && (vt === "full" || vt === "middle")
      w.pos = centred ? "" : vt + " " + hz
    }
  }

  // A position as [x, y] fractions across the tile -- 0 at the left or top
  // edge, 1 at the right or bottom, a half for a window spanning that axis or
  // in the middle of it -- or null for no dot.
  function _posSpot(pos) {
    if (!pos) return null
    var p = String(pos).split(" ")
    return [p[1] === "left" ? 0 : p[1] === "right" ? 1 : 0.5,
            p[0] === "top" ? 0 : p[0] === "bottom" ? 1 : 0.5]
  }

  function _sameWins(a, b) {
    if (!a || !b || a.length !== b.length) return false
    for (var i = 0; i < a.length; i++) {
      if (a[i].address !== b[i].address) return false
      if (a[i].title !== b[i].title) return false
      if (a[i].cls !== b[i].cls) return false
      if (a[i].ws !== b[i].ws) return false
      // A renamed workspace keeps its name when it changes number, so a
      // reorder can move a window to another id with `ws` unchanged.
      if (a[i].wsId !== b[i].wsId) return false
      // A float toggle moves nothing in the strip, so without this the model
      // would keep the old flag and offer (or withhold) a split it should not.
      if (a[i].floating !== b[i].floating) return false
      // Nor does a split that leaves the order alone -- two windows side by
      // side, stacked instead -- and the position dots would go stale.
      if (a[i].pos !== b[i].pos) return false
    }
    return true
  }

  // Index the strip steps from: the tile for where you are (_hereIndex), else
  // the window Quickshell calls active, which is live, so this is read at open
  // time rather than baked into the cached list.
  //
  // Where you are has to come first. On an empty workspace `activated` is
  // still set on the window you left (see focusHistory), and reading that
  // opened the strip measuring from a window you were no longer on. It is
  // still the anchor for an empty workspace with no tile (past the fifth of
  // its block), there being nothing nearer.
  function _activeIndex() {
    var here = root._hereIndex()
    if (here >= 0) return here
    var vs = Hyprland.toplevels.values
    var addr = ""
    for (var i = 0; i < vs.length; i++) {
      if (vs[i].activated) { addr = root._addr(vs[i].address); break }
    }
    // Cold fallback. `activated` is only set once Quickshell has seen an
    // activewindow event, so on the very first summon after a shell restart
    // nothing reports it and every window looks unfocused -- which silently
    // opened the strip one step from index 0 instead of from the focused
    // window, and a tap then committed straight back to where it started.
    // focusHistoryID is a stale field in general, but it is accurate in the
    // snapshot we just refreshed, which is exactly this case.
    if (addr === "") {
      for (var k = 0; k < vs.length; k++) {
        var o = vs[k].lastIpcObject
        if (o && (o.focusHistoryID | 0) === 0) { addr = root._addr(o.address); break }
      }
    }
    if (addr === "") return 0
    for (var j = 0; j < root.wins.length; j++) {
      if (root._addr(root.wins[j].address) === addr) return j
    }
    return 0
  }

  // Where the most recent place you came from sits in the CURRENT positional
  // order: the newest history entry that has a tile and is not where you are,
  // or -1 if none does. An entry without a tile is skipped rather than ending
  // the search -- a closed window, an empty workspace that has since got one,
  // the passing key from a workspace switch (see _hereKey).
  //
  // Where you are is _hereIndex, not _activeIndex: on an empty workspace with
  // no tile the strip steps from the window you left, and that window is the
  // one to go back to, not one to skip.
  function _mruIndex() {
    var here = root._hereIndex()
    var h = root.focusHistory
    for (var k = 0; k < h.length; k++) {
      for (var i = 0; i < root.wins.length; i++) {
        if (root._addr(root.wins[i].address) !== h[k]) continue
        if (i !== here) return i
        break
      }
    }
    return -1
  }

  // Open the strip `step` places from whatever is focused right now.
  function _openStepped(step) {
    // Never inherit the last open's drag. Nothing should be able to leave one
    // hanging, but a stale dragIndex would dim a tile of the NEW list and let a
    // stray release drop a window somewhere nobody asked for.
    root._dragCancel()
    root.stayPut = false
    var n = root.wins.length
    if (n < 2) return
    // Anything the two signals missed: the last window on a workspace closing
    // changes neither the workspace nor, until a later event, the window.
    root._noteHere()
    var cur = root._activeIndex()
    var k = step | 0
    var idx

    if (k > 0) {
      // The first forward tap goes to the window or empty workspace you came
      // from, which is what makes SUPER+TAB alternate. Any further taps in the
      // same gesture then walk the positional order from there, so the
      // highlight moves along the strip the way it looks like it should rather
      // than hopping around a history the tiles do not show.
      var m = root._mruIndex()
      idx = m >= 0 ? m : (cur + 1) % n
      idx = (idx + (k - 1)) % n
    } else {
      // SHIFT+TAB stays purely positional: stepping backwards through a history
      // the strip does not display has no visible meaning.
      idx = ((cur + k) % n + n) % n
    }

    root.index = ((idx % n) + n) % n
    root.pendingSteps = 0
    // A glide left over from the last open would otherwise finish under this
    // one. positionViewAtIndex() would cancel it, but only runs when the index
    // actually changes.
    list.cancelFlick()
    root.opened = true
    idleTimer.restart()

    // Ask Hyprland for the windows once more. The list is kept warm from the
    // event socket, but a swap, a split toggle and a resize send nothing --
    // Hyprland 0.56.2 has neither a socket event nor a Lua one for any of the
    // three -- so the order and the position dots could be out of date by
    // exactly those since the last event. The answer is let through the
    // freeze once (rebuildAfterRefresh, as `force`), and changes the strip
    // only if something did move: a re-sort a few dozen milliseconds after it
    // appears, the highlight kept on its window. A request on the socket the
    // shell already holds, not a process.
    root.openSettle = true
    Hyprland.refreshToplevels()
    rebuildAfterRefresh.restart()
  }

  // --- Pointer hover ----------------------------------------------------------
  //
  // Real Qt hover events, via the MouseArea over the tile row.
  //
  // This used to poll: `hyprctl cursorpos -j` on a 40ms timer, because the
  // surface was click-through (an empty input region) and so received no Qt
  // pointer events at all. That is 25 process spawns a second, ~3-4ms each,
  // for the entire time the strip is on screen -- burning CPU and adding JSON
  // parsing exactly when the thing needs to feel smooth.
  //
  // Masking the surface to the card (mask: Region { item: card }) gave it a
  // real input region, so hover now arrives for free and the poll is gone.
  //
  // This went on to say onPositionChanged only fires when the pointer actually
  // moves, and dropped the old `hoverBase` distance threshold on the strength
  // of it. On Qt 6.11 that is wrong: QQuickMouseArea::hoverEnterEvent emits
  // positionChanged too, so the strip appearing under a pointer resting on the
  // tile row reports a position at once. A quick SUPER+TAB then committed the
  // tile under the cursor instead of the window you came from. _hoverAt puts
  // the threshold back, with a hold after each key press.

  // Whether a hover at scene point (sx, sy) may take the highlight. Two
  // conditions, each from a shipped switcher or menu with this problem:
  //  - Distance, as Qt's QMenu (QMenuPrivate::hasMouseMoved): the pointer has
  //    to travel more than hoverDistance (16px here, twice the
  //    Qt.styleHints.startDragDistance QMenu uses), manhattan, from where it
  //    was seen. That alone settles a resting pointer.
  //  - Time, as GNOME Shell's switcher (_disableHover, DISABLE_HOVER_TIMEOUT):
  //    nothing counts for 250ms after a key press, the opening one included --
  //    half GNOME's 500, which is still longer than a quick tap. A hand on the
  //    mouse can push it past 16px during one.
  // Motion inside the hold moves the anchor instead of adding up, so the 16px
  // have to be travelled after it -- a bump during the tap never arms hover
  // later on its own. Once armed it stays armed until the next key press.
  function _hoverAt(sx, sy) {
    if (root.hoverArmed) return true
    if (hoverHold.running || !root.hoverAnchored) {
      root.hoverAnchorX = sx
      root.hoverAnchorY = sy
      root.hoverAnchored = true
      return false
    }
    if (Math.abs(sx - root.hoverAnchorX) + Math.abs(sy - root.hoverAnchorY)
        <= root.hoverDistance) return false
    root.hoverArmed = true
    return true
  }

  function _hoverHold() {
    root.hoverArmed = false
    root.hoverAnchored = false
    hoverHold.restart()
  }

  Timer {
    id: hoverHold
    interval: 250
    repeat: false
  }

  // Which tile is at `lx`, measured from the START of the ListView's content
  // (contentX - originX, not contentX alone -- cell 0 begins at originX, which
  // is what the overflow scrims below also measure against).
  // -1 for "none" -- past the end, or in the gap between two cells. Shared by
  // the hover handler and the click handler so the two can never disagree about
  // what is under the cursor.
  // True where tile `i` opens a new workspace group, which is what earns it
  // the wider lead gap.
  function _groupStart(i) {
    return i > 0 && i < root.wins.length
      && root.wins[i].wsId !== root.wins[i - 1].wsId
  }

  // Left edge of tile `i` within the content. The uniform stride is still the
  // bulk of it; every group break before `i` adds one groupGap on top. Linear
  // rather than cached: the strip is a handful of tiles, and a cache would be
  // one more thing to invalidate when wins changes.
  function _cellX(i) {
    var x = i * (card.cellW + card.gap)
    for (var k = 1; k <= i && k < root.wins.length; k++)
      if (root.wins[k].wsId !== root.wins[k - 1].wsId) x += card.groupGap
    return x
  }

  // The compositor's output scale, which is NOT Screen.devicePixelRatio.
  //
  // Qt draws this surface at buffer scale 2 and Hyprland resamples it to the
  // output's 1.25, so a logical pixel is 1.25 physical ones. Qt only knows
  // about the 2. Anything that has to land on a whole SCREEN pixel needs the
  // 1.25, and Hyprland is the only thing that has it.
  readonly property real outputScale: {
    var m = Hyprland.focusedMonitor
    if (!m) return 1
    var s = Number(m.scale)
    if (!isFinite(s) || s <= 0) {
      var o = m.lastIpcObject
      s = o ? Number(o.scale) : 1
    }
    return (isFinite(s) && s > 0) ? s : 1
  }

  // Round a logical length to land on a whole physical pixel.
  //
  // Without this a 3px rule is 3.75 physical, and every rule resolves that
  // fraction differently depending on where it falls -- measured 4, 3 and 3
  // columns for three rules that are nominally identical. Snapping the width
  // AND the position puts them all on the same grid, so they come out the same
  // width as each other, which is what "breaking on scaling" actually looked
  // like. Perfect crispness is not on offer -- a buffer pixel is 0.625 screen
  // pixels, so nothing can be integral in both -- but consistency is.
  function _snapPx(v) {
    var s = root.outputScale
    if (!(s > 0)) return v
    return Math.round(v * s) / s
  }

  function _cellAt(lx) {
    if (lx < 0) return -1
    for (var i = 0; i < root.wins.length; i++) {
      var x = root._cellX(i)
      if (lx < x) return -1              // in a gap, before this tile starts
      if (lx <= x + card.cellW) return i
    }
    return -1
  }

  // --- Drag and drop ----------------------------------------------------------
  //
  // Press a tile, move past the drag threshold, release over another
  // workspace's group: the window is moved there, silently, and the strip stays
  // up with the highlight following it. Released anywhere else -- over its own
  // group, or off the card entirely -- nothing happens, which is what a drop on
  // no target normally means.
  //
  // Over a tiled window, on any workspace, the target is that window instead,
  // and the drop splits it -- above, beside or below, by the third of the tile
  // the pointer is in. See _splitTileAt and _splitChunk.
  //
  // A press that never travels far enough is still a click, and still focuses.

  // Which workspace the pointer is offering to drop on.
  //
  // Per GROUP, not per tile, because the thing being dropped on is a workspace
  // -- the strip already draws one as a run of tiles with a rule down the side.
  // Nearest tile centre, so the gap between two groups belongs to whichever is
  // closer and every x resolves to exactly one workspace: a drop can miss the
  // card, but it cannot fall between two groups and quietly do nothing.
  function _wsAt(lx) {
    var best = -1
    var bestD = -1
    for (var i = 0; i < root.wins.length; i++) {
      var d = Math.abs(lx - (root._cellX(i) + card.cellW / 2))
      if (bestD < 0 || d < bestD) { bestD = d; best = i }
    }
    return best < 0 ? -1 : root.wins[best].wsId
  }

  // [first, last] tile index of a workspace's group, or [-1, -1]. The list is
  // sorted by workspace, so a group is always one contiguous run -- which is
  // what lets the drop-target highlight be a single rectangle.
  // `arr` defaults to the model, but the placement walk passes the list a
  // rebuild has just computed and NOT yet assigned -- see _rebuild.
  function _groupRange(wsId, arr) {
    var w = arr || root.wins
    var first = -1
    var last = -1
    for (var i = 0; i < w.length; i++) {
      if (w[i].wsId !== wsId) continue
      if (first < 0) first = i
      last = i
    }
    return [first, last]
  }

  // The tile a drop at `lx` would split, or -1 to fall back to the slot walk.
  //
  // Any workspace, without switching to it -- the chunk takes a different road
  // to the same split on a workspace you are not looking at, see _splitChunk.
  //
  // The nearest tile centre, the same rule _wsAt uses, so the gap between two
  // tiles belongs to whichever is closer and there is no dead space. Never the
  // tile in the hand, nor a floating one, which has no split to join; both fall
  // back to the slot offer, which is what the strip did before this existed. So
  // does a workspace with a fullscreen window, and one not laid out by dwindle,
  // whose splits neither road can steer.
  function _splitTileAt(lx) {
    if (root.dropWsId <= 0) return -1
    var ws = root._workspaceObj(root.dropWsId)
    if (ws && ws.hasFullscreen) return -1
    // A snapshot, like every lastIpcObject, and missing until the first
    // refresh -- the chunk checks again live.
    var o = ws ? ws.lastIpcObject : null
    if (o && o.tiledLayout && o.tiledLayout !== "dwindle") return -1
    var r = root._groupRange(root.dropWsId)
    var best = -1
    var bestD = -1
    for (var i = r[0]; i >= 0 && i <= r[1]; i++) {
      var d = Math.abs(lx - (root._cellX(i) + card.cellW / 2))
      if (bestD < 0 || d < bestD) { bestD = d; best = i }
    }
    if (best < 0 || best === root.dragIndex) return -1
    var w = root.wins[best]
    if (w.kind !== "window" || !w.address || w.floating) return -1
    return best
  }

  // Hyprland's workspace object for an id, or null before it has been seen.
  function _workspaceObj(id) {
    var vs = Hyprland.workspaces.values
    for (var i = 0; i < vs.length; i++)
      if (vs[i].id === id) return vs[i]
    return null
  }

  function _dragStart(i) {
    root.dragIndex = i
    root.dragging = true
    // A tile's drop is followed by the release, handle or no handle before it.
    root.stayPut = false
    // The dragged tile is what the highlight means for the rest of the gesture:
    // it is the thing in the hand, and releasing SUPER has to focus it rather
    // than whatever the pointer happened to pass over on the way.
    root.index = i
  }

  // lx is in ListView CONTENT coordinates; cx/cy in card coordinates.
  function _dragTo(lx, cx, cy) {
    root.dragX = cx
    root.dragY = cy
    var inCard = cx >= 0 && cy >= 0 && cx <= card.width && cy <= card.height
    root.dropWsId = inCard ? root._wsAt(lx) : -1
    // Which boundary within the group the pointer is offering: one slot per gap
    // between its tiles, plus one at each end. Counting the tile centres the
    // pointer has passed gives all of them with no special case -- 0 when it is
    // left of everything, m when it is right of everything.
    if (root.dropWsId > 0) {
      var r = root._groupRange(root.dropWsId)
      var j = 0
      if (r[0] >= 0 && root.wins[r[0]].kind === "window") {
        for (var t = r[0]; t <= r[1]; t++)
          if (lx >= root._cellX(t) + card.cellW / 2) j++
      }
      root.dropSlot = j
    }
    // Which band of the tile under the pointer, in thirds of the row.
    var t = inCard ? root._splitTileAt(lx) : -1
    root.dropTile = t
    if (t < 0) {
      root.dropSplit = ""
    } else {
      var ly = cy - list.y
      root.dropSplit = ly < list.height / 3 ? "u"
        : ly > list.height * 2 / 3 ? "d"
        : lx < root._cellX(t) + card.cellW / 2 ? "l" : "r"
    }
    idleTimer.restart()
  }

  // Nothing in the hand, a window or a workspace.
  function _dragCancel() {
    root.dragIndex = -1
    root.dragging = false
    root.dropWsId = -1
    root.dropTile = -1
    root.dropSplit = ""
    root._wsDragCancel()
  }

  function _dragDrop() {
    if (!root.dropReady) { root._dragCancel(); return }
    var i = root.dragIndex
    var w = root.wins[i]
    var ws = root.dropWsId
    var slot = root.dropSlot
    var split = root.dropSplitReady ? root.dropSplit : ""
    var target = split !== "" ? root.wins[root.dropTile] : null
    root._dragCancel()
    if (w.kind !== "window" || !w.address) return

    if (split !== "") { root._splitDrop(w, target, split); return }

    // Slot -> where among the workspace's TILED windows it should end up: the
    // number of them, the dragged one aside, whose tiles lie before the slot.
    // Leaving the dragged one out is what takes care of a move to the right
    // within its own group, where taking it out shifts the boundary it was
    // aimed at down a place. Floating and fullscreen windows are left out
    // because the walk is over the tiling and they are not in it -- see
    // _walkable.
    var gr = root._groupRange(ws)
    var before = 0
    for (var t = gr[0]; t >= 0 && t <= gr[1] && t - gr[0] < slot; t++)
      if (t !== i && root._walkable(root.wins[t])) before++
    root.dropPlaceIndex = before

    root.dropPlacePending = true
    root.dropPlaceWs = ws
    root.dropPlaceLastAt = -1
    root.dropPlaceSteps = 0
    root.dropPlaceAddr = root._addr(w.address)
    root.dropFollowAddr = root.dropPlaceAddr
    dropUnfreeze.restart()

    if (ws === w.wsId) {
      // Already on the workspace it was dropped on: nothing to move BETWEEN
      // workspaces, so this is a pure re-arrange and the strip in front of us
      // is already the arrangement to measure against.
      root._placeStep(root.wins)
      return
    }

    // follow = false: this is organising, not navigating. The same dispatcher
    // SUPER + SHIFT + ALT + <n> uses (default/hypr/bindings/tiling.lua:24),
    // with `window` naming the tile that was dragged rather than whatever
    // happens to be focused -- the HUD never takes focus, so the active window
    // is emphatically not the one in the hand.
    moveProc.command = ["hyprctl", "dispatch",
      "hl.dsp.window.move({ workspace = \"" + ws + "\", window = \"address:"
        + w.address + "\", follow = false })"]
    moveProc.running = true

    // A nudge, not the mechanism: movewindow lands on the event socket and
    // restarts this anyway. It only matters if the compositor were to move the
    // window without saying so.
    refreshDebounce.restart()
  }

  // Split `target` with the window in the hand: above it, below it, or beside
  // it, as `dir` says. No walk follows -- the chunk puts the window exactly
  // where it was aimed or not at all -- so this only has to hold the list open
  // for the result and carry the highlight to it.
  function _splitDrop(w, target, dir) {
    root.dropPlacePending = false
    root.dropFollowAddr = root._addr(w.address)
    root.splitFocusGuard = root._addr(target.address)
    root.splitSettling = true
    splitGuardRelease.restart()
    dropUnfreeze.restart()
    splitProc.command = ["hyprctl", "eval", root._splitChunk(w.address, target.address, dir)]
    splitProc.running = true
    refreshDebounce.restart()
  }

  // The split, as one Lua chunk.
  //
  // Dwindle has no "open window A against window B" to dispatch. What it has is
  // the path a window takes INTO the tree (CDwindleAlgorithm::addTarget,
  // 0.56.2), which picks the window to split and then the axis and side. So
  // the chunk arranges for that path to pick B and the side asked for, and
  // sends A through it: floating A takes it out of the tree and tiling it again
  // puts it back in. That works whether A starts on B's workspace or another,
  // and takes a window that was floating to begin with into the split too.
  //
  // What the path picks depends on whether B's workspace is the one on screen,
  // so there are two roads, chosen live:
  //
  //  - ON SCREEN, it splits the FOCUSED window (use_active_for_splits), on the
  //    axis and side `preselect` named. So: focus B, preselect, tile A, and
  //    focus goes back to whatever had it. preselect is a layout message, and
  //    layout messages reach the focused monitor's active workspace and nothing
  //    else (CLayoutManager::layoutMsg) -- which is why this road cannot leave
  //    the screen.
  //  - OFF SCREEN, the focused window is not on that workspace, so it splits
  //    the window nearest the POINTER, and with dwindle:smart_split on, the
  //    pointer's place relative to that window's centre picks the side: the
  //    triangle it is in, top, bottom, left or right. So: smart_split on, the
  //    pointer to the middle of B's half on that side, tile A, and both go back
  //    as they were. Nothing is focused and no workspace changes. hl.config at
  //    runtime only sets the value and schedules a refresh.
  //
  // One chunk rather than a dispatch per step, because Hyprland runs it in a
  // single pass on its main thread: no frame is drawn with B focused, A
  // floating or the pointer moved, and no event-socket reader can act in
  // between. With cursor:no_warps on, focusing B never moves the pointer;
  // without it Hyprland warps it to B, and either way the tail puts it back.
  // The pointer warp DOES reach this surface as motion, hence splitSettling.
  //
  // Everything after the checks runs under pcall, and the tail runs either way:
  // a pending preselect would apply to the next window the user opens, a
  // smart_split left on would steer every split after it, and a step that
  // failed half way would leave A floating. Focus is only handed back to a
  // window still on the visible workspace -- focusing one anywhere else would
  // switch to it, and the window that had focus may be A, now gone elsewhere.
  //
  // The checks repeat _splitTileAt's against live state, plus what the strip
  // cannot see -- either window in a group, A fullscreen, and on screen a
  // special workspace shown over it (layout messages go to that instead). A
  // refusal still makes the plain move the slot walk would have started with,
  // so the window at least reaches the workspace it was dropped on.
  function _splitChunk(a, b, dir) {
    var A = '"address:' + a + '"'
    var B = '"address:' + b + '"'
    // Half-way into B's half on that side, as a fraction of B from its centre.
    var fx = dir === "l" ? -0.25 : dir === "r" ? 0.25 : 0
    var fy = dir === "u" ? -0.25 : dir === "d" ? 0.25 : 0
    return [
      'local a, b = hl.get_window(' + A + '), hl.get_window(' + B + ')',
      'local ws = hl.get_active_workspace()',
      'if not (a and b and ws and a.workspace and b.workspace) then return end',
      'local bw = b.workspace',
      'local here = bw.id == ws.id',
      'if b.floating or bw.has_fullscreen or a.fullscreen ~= 0 or bw.tiled_layout ~= "dwindle"',
      '    or a.group or b.group or (here and hl.get_active_special_workspace()) then',
      '  if a.workspace.id ~= bw.id then',
      '    hl.dispatch(hl.dsp.window.move({ workspace = tostring(bw.id), window = ' + A + ', follow = false }))',
      '  end',
      '  return',
      'end',
      'local prev = hl.get_active_window()',
      'local c0 = hl.get_cursor_pos()',
      'local smart = hl.get_config("dwindle.smart_split")',
      'if smart == nil then smart = false end',
      'local away = a.workspace.id ~= bw.id',
      'pcall(function ()',
      '  hl.dispatch(hl.dsp.window.float({ action = "enable", window = ' + A + ' }))',
      '  if away then',
      '    hl.dispatch(hl.dsp.window.move({ workspace = tostring(bw.id), window = ' + A + ', follow = false }))',
      '  end',
      '  if here then',
      '    hl.dispatch(hl.dsp.focus({ window = ' + B + ' }))',
      '    hl.dispatch(hl.dsp.layout("preselect ' + dir + '"))',
      '  else',
      '    hl.config({ dwindle = { smart_split = true } })',
      '    hl.dispatch(hl.dsp.cursor.move({ x = b.at.x + b.size.x * ' + (0.5 + fx) + ',',
      '      y = b.at.y + b.size.y * ' + (0.5 + fy) + ' }))',
      '  end',
      '  hl.dispatch(hl.dsp.window.float({ action = "disable", window = ' + A + ' }))',
      'end)',
      'if here then',
      '  pcall(hl.dispatch, hl.dsp.layout("preselect none"))',
      'else',
      '  pcall(hl.config, { dwindle = { smart_split = smart } })',
      'end',
      'pcall(hl.dispatch, hl.dsp.window.float({ action = "disable", window = ' + A + ' }))',
      'local now, aw = hl.get_active_window(), hl.get_active_workspace()',
      'if prev and now and aw and prev.workspace and now.address ~= prev.address',
      '    and prev.workspace.id == aw.id then',
      '  pcall(hl.dispatch, hl.dsp.focus({ window = "address:" .. prev.address }))',
      'end',
      'local c1 = hl.get_cursor_pos()',
      'if c0 and c1 and (c0.x ~= c1.x or c0.y ~= c1.y) then',
      '  pcall(hl.dispatch, hl.dsp.cursor.move({ x = c0.x, y = c0.y }))',
      'end'
    ].join("\n")
  }

  // Long enough for both activewindow events of a split's focus round trip,
  // and the motion from its pointer warp, to have arrived -- they are written
  // during the chunk, which runs in milliseconds -- and short enough that
  // nothing the user does is ignored for long.
  Timer {
    id: splitGuardRelease
    interval: 600
    repeat: false
    onTriggered: { root.splitFocusGuard = ""; root.splitSettling = false }
  }

  // Walk the dropped window to the slot it was dropped on, ONE STEP PER REBUILD,
  // reading the list the rebuild computed rather than the model itself.
  //
  // There is no "insert at index" to dispatch -- Hyprland moves a window one
  // neighbour at a time -- and the whole distance cannot be sent at once.
  // Measured on a three-window workspace: two `r` steps in a single
  // `hyprctl --batch` advanced the window ONE position, not two. A dwindle
  // workspace is a tree and every step reshapes it (the widths change, not just
  // the order), so the second dispatch in a batch is resolved against a layout
  // the first has already invalidated.
  //
  // Stepping on the rebuild fixes that by construction: each step is resolved
  // against the arrangement the strip is actually showing, because that is the
  // same arrangement the refresh just read back from the compositor. It is also
  // self-limiting -- a step that moves nothing ends the walk -- which is what
  // keeps a layout this cannot express from spinning. The cost is a round trip
  // per step, about 75ms, which no drag is going to notice.
  //
  // `window` is what makes any of it work: the dispatcher acts on the named
  // window, on a workspace nobody is looking at, leaving focus alone --
  // verified. `swapwindow` looks like the better primitive, being inherently
  // edge-safe, but it ignores `window` and acts on the active one.
  function _placeStep(arr) {
    if (!root.dropPlacePending) return
    var i = -1
    for (var k = 0; k < arr.length; k++) {
      if (root._addr(arr[k].address) === root.dropPlaceAddr) { i = k; break }
    }
    if (i < 0) return
    var w = arr[i]
    if (w.kind !== "window" || !w.address) { root.dropPlacePending = false; return }
    // Until the window is actually ON the workspace it was dropped on, this is
    // still looking at the arrangement it is leaving.
    if (w.wsId !== root.dropPlaceWs) return
    // Read once it has arrived, not at the drop: Omarchy 4.5 floats a window
    // carried onto a floating workspace and tiles one carried off it, just
    // after the move. A floating or fullscreen window is not in the tiling, so
    // there is nowhere to walk it, and a directional move is something else
    // for it -- Hyprland sends a floating window to the screen edge that way.
    // It stays where it landed.
    if (!root._walkable(w)) { root.dropPlacePending = false; return }

    // The walk is over the workspace's tiled windows alone. A floating one
    // between two tiles is in no position a step could pass, so counting it
    // left a walk that could never arrive, stepping until it gave up.
    var r = root._groupRange(w.wsId, arr)
    var tiled = []
    for (var t = r[0]; t >= 0 && t <= r[1]; t++)
      if (root._walkable(arr[t])) tiled.push(t)
    var at = tiled.indexOf(i)
    if (at < 0) { root.dropPlacePending = false; return }
    var want = Math.max(0, Math.min(tiled.length - 1, root.dropPlaceIndex))

    if (at === want) { root.dropPlacePending = false; return }   // arrived

    // Same position the last step was sent from: the refresh has not caught up
    // yet, so wait for one that has.
    //
    // This deliberately does NOT read as "the layout refused". A refusal emits
    // no movewindow at all and so arrives as SILENCE -- placeSettle below is
    // what ends the walk on it. Conflating the two cost a real bug: a stale
    // snapshot looked identical to a refusal, and a two-step walk gave up after
    // gaining one place. Measured, then confirmed by hand: the step the walk
    // had written off moved the window perfectly well when it was re-sent.
    //
    // Stepping again on a stale read is the other half of why this has to be
    // here: it would send a second step for one place of need, and overshoot.
    if (root.dropPlaceSteps > 0 && at === root.dropPlaceLastAt) return
    if (root.dropPlaceSteps >= 8) { root.dropPlacePending = false; return }
    root.dropPlaceLastAt = at
    root.dropPlaceSteps++
    placeSettle.restart()

    // Which axis the group is laid out on, re-read every step because a step
    // reshapes the tree. A workspace split top-and-bottom sorts by y in the
    // strip, so "earlier" there means the top and stepping it left would do
    // nothing at all. One row or one column is the whole of the
    // layout-awareness here; a workspace mixing the two is not something a
    // strip of tiles can express, and no attempt is made to.
    var first = arr[tiled[0]]
    var last = arr[tiled[tiled.length - 1]]
    var column = first.x === last.x && first.y !== last.y
    var forward = want > at
    var dir = column ? (forward ? "d" : "u") : (forward ? "r" : "l")

    placeProc.command = ["hyprctl", "dispatch",
      'hl.dsp.window.move({ direction = "' + dir + '", window = "address:'
        + w.address + '" })']
    placeProc.running = true

    // Hold the list open for the next step, and for the one after that.
    dropUnfreeze.restart()
    refreshDebounce.restart()
  }

  // Whether a window takes part in a workspace's tiling, which is what the
  // placement walk can move it through.
  function _walkable(o) {
    return !!o && o.kind === "window" && !o.floating && !o.fullscreen
  }

  // --- Workspace order --------------------------------------------------------

  // The groups of `arr`, in order. See root.groups.
  function _groupsOf(arr) {
    var out = []
    for (var i = 0; i < arr.length; i++) {
      if (i > 0 && arr[i].wsId === arr[i - 1].wsId) { out[out.length - 1].last = i; continue }
      out.push({ wsId: arr[i].wsId, first: i, last: i })
    }
    return out
  }

  // The middle of a group's run of tiles, in ListView content coordinates:
  // where its handle is centred, and the line a carried handle crosses to pass
  // that group.
  function _groupMid(g) {
    return (root._cellX(g.first) + root._cellX(g.last) + card.cellW) / 2
  }

  // Whether panel point (x, y) is over the switcher: the card, and the band
  // under it down to the bottom of the handle row. The gap between the two
  // counts, or a pointer on its way from the tiles to a handle would hide the
  // handle it is reaching for.
  function _overSwitcher(x, y) {
    return x >= card.x && x <= card.x + card.width
      && y >= card.y && y <= handles.y + handles.height
  }

  // The workspace under panel point (x, y), or -1 off the switcher. By x
  // alone, on _wsAt's nearest-tile rule, so the card, the gap and the handle
  // row all agree on it, and a gap between two groups belongs to the nearer.
  function _wsUnder(x, y) {
    if (!root._overSwitcher(x, y)) return -1
    return root._wsAt(x - card.x - list.x + list.contentX - list.originX)
  }

  // Every MouseArea the pointer can be over reports here, in panel
  // coordinates: the click-away, the tiles and the handles.
  function _notePointer(x, y) {
    root.pointerX = x
    root.pointerY = y
    root.pointerSeen = true
  }

  // A handle was pressed: from here the release switches nothing, and the
  // highlight shows that by sitting on where you are. See stayPut.
  function _stayPut() {
    root.stayPut = true
    var i = root._hereIndex()
    if (i >= 0) root.index = i
  }

  // The tile for where you are: the empty workspace on screen if you are on
  // one, else the focused window. -1 when neither is on the strip -- an empty
  // workspace past the fifth of its block among them, though `activated`
  // still names the window you left (see _hereKey).
  function _hereIndex() {
    var want = []
    var ws = Hyprland.focusedWorkspace
    if (ws) want.push("ws:" + ws.id)
    var key = root._hereKey()
    if (key !== "") want.push(key)
    for (var k = 0; k < want.length; k++)
      for (var i = 0; i < root.wins.length; i++)
        if (root._addr(root.wins[i].address) === want[k]) return i
    return -1
  }

  function _wsDragStart(wsId) {
    root._dragCancel()
    root.wsDragId = wsId
    root.wsDragging = true
  }

  // cx/cy in card coordinates.
  function _wsDragTo(cx, cy) {
    root.wsDragX = cx
    root.wsDragY = cy
    // On target across the card's width, from its top edge down to a handle's
    // height past the handle row, its reach included. The row is where a
    // handle is carried, and a pointer drifting a little below it should not
    // lose the drop.
    var bottom = handles.y + handles.height - card.y + card.handleH
    if (cx < 0 || cx > card.width || cy < 0 || cy > bottom) {
      root.wsDropSlot = -1
    } else {
      var lx = cx - list.x + list.contentX - list.originX
      var j = 0
      for (var k = 0; k < root.groups.length; k++)
        if (lx >= root._groupMid(root.groups[k])) j++
      root.wsDropSlot = root._wsSlotInBlock(j) ? j : -1
    }
    idleTimer.restart()
  }

  // Whether boundary j -- between group j - 1 and group j -- is a place for
  // the workspace in the hand: one beside a group of its own monitor's block,
  // which takes in either end of the block. Every boundary is, without blocks.
  // See workspaceBases.
  function _wsSlotInBlock(j) {
    var g = root.groups
    var from = root.wsDragGroup
    if (!root.workspaceBlocks || from < 0) return true
    var block = root._blockOf(g[from].wsId)
    return (j > 0 && root._blockOf(g[j - 1].wsId) === block)
      || (j < g.length && root._blockOf(g[j].wsId) === block)
  }

  function _wsDragCancel() {
    root.wsDragId = -1
    root.wsDragging = false
    root.wsDropSlot = -1
  }

  // Move the group in the hand to the boundary it was dropped on.
  //
  // The groups' ids, ascending, are the places; what moves between them is
  // the workspaces. Taking one out and putting it back at the boundary gives
  // the new order, and the workspace that ends up in place p takes the id
  // place p had. So the set of ids on the strip never changes, only which
  // workspace holds each -- which is also what makes an empty workspace one
  // more place like any other: drag one to the front and everything before it
  // shifts up a number.
  function _wsDragDrop() {
    var ready = root.wsDropReady
    var from = root.wsDragGroup
    var slot = root.wsDropSlot
    var g = root.groups
    root._wsDragCancel()
    if (!ready) return

    var ids = []
    for (var k = 0; k < g.length; k++) ids.push(g[k].wsId)
    var order = ids.slice()
    var held = order.splice(from, 1)[0]
    order.splice(slot > from ? slot - 1 : slot, 0, held)
    var moves = []
    var newId = ({})
    for (var p = 0; p < ids.length; p++) {
      newId[order[p]] = ids[p]
      if (order[p] !== ids[p]) moves.push([order[p], ids[p]])
    }
    if (moves.length === 0) return

    // Keep the highlight on what it was on. A window keeps its address; an
    // empty workspace's tile is addressed by its id, which is what changed.
    var sel = (root.index >= 0 && root.index < root.wins.length) ? root.wins[root.index] : null
    root.dropPlacePending = false
    root.dropFollowAddr = !sel ? ""
      : sel.kind === "workspace" ? "ws:" + newId[sel.wsId]
      : root._addr(sel.address)
    // The focus history the same way, or the empty workspace you came from
    // would be remembered by the number it just gave up.
    root.focusHistory = root.focusHistory.map(function (key) {
      var id = key.indexOf("ws:") === 0 ? key.substring(3) : ""
      return newId[id] !== undefined ? "ws:" + newId[id] : key
    })
    dropUnfreeze.restart()

    wsOrderProc.command = ["hyprctl", "eval", root._wsOrderChunk(moves)]
    wsOrderProc.running = true
    refreshDebounce.restart()
  }

  // The reorder, as one Lua chunk: `moves` is a list of [old id, new id].
  //
  // hl.dsp.workspace.change_id renumbers a workspace in place. It is the same
  // object afterwards -- its windows, its layout tree and its split ratios,
  // whether it is the one on screen -- under another id, with its name
  // following unless it was renamed (CWorkspace::changeID, 0.56.2). So the
  // workspace on screen stays on screen and only its number in the bar
  // changes, and none of the tiling has to be rebuilt the way moving every
  // window would have done.
  //
  // It refuses an id another workspace holds ("ID is taken"), and in a reorder
  // every target is taken by a workspace that is itself about to move. So every
  // workspace that moves goes to a free id far above any real one first, and
  // from there to its new one.
  //
  // Everything is checked before anything changes, and a refusal part way
  // undoes what was done, in reverse: the places already taken go back to
  // their temporary ids, then every one back to where it began. A workspace
  // left on 2000000003 would be a bar pip and a keybind target nobody can
  // reach. A place in `moves` with no workspace on it -- an empty one on the
  // strip, which Hyprland only has while it is on screen -- needs no
  // renumbering at all: nothing is there to move, and its id is simply free
  // once the others have moved.
  //
  // A workspace's LAYOUT then has to follow it, which the renumbering alone
  // does not do. Omarchy's layout toggle (omarchy-hyprland-workspace-layout-
  // toggle, SUPER+L) keeps a layout per workspace NUMBER, and a workspace that
  // changes number would take its new number's. The renumbering re-applies
  // rules by the new id (workspaceChangeIDUpdatesRules, hyprtester), and a
  // workspace whose layout changes is rebuilt from scratch
  // (CWorkspaceAlgoMatcher::updateWorkspaceLayouts skips one only when the
  // layout is the same), so a scrolling workspace moved onto a dwindle number
  // would lose its arrangement.
  //
  // Omarchy 4.5 made that layout a MODE -- dwindle, scrolling or floating --
  // held by its own tracker (default/hypr/workspace-modes.lua). Floating is not
  // a Hyprland layout: the tracker floats a floating workspace's windows itself
  // and remembers which ids float, so a rule alone cannot carry it, and a
  // floating workspace moved to a number the tracker takes for tiled would
  // have its windows tiled the next time anything was arranged there. Each
  // mode is saved as <id>.lua in ~/.local/state/omarchy/workspace-layouts,
  // holding `o.workspace_mode({ workspace = "<id>", mode = "<mode>" })`, and a
  // workspace with no file follows the default, which default.lua holds as
  // `o.workspace_mode({ default = "<mode>" })` or general:layout gives when it
  // is absent. Those files are read back here exactly as Omarchy's own
  // omarchy-hyprland-workspace-layout-current reads them.
  //
  // So each workspace's mode goes to its new id through o.workspace_mode
  // itself, the call the toggle makes: it sets the tiled layout as a rule
  // (floating keeps whatever tiled layout the id has), tells the tracker, and
  // brings the windows in line. Before 4.5 there is no o.workspace_mode and no
  // floating, and the layout is set as a plain rule where it differs, as it
  // always was. A live workspace keeps the tiled layout it has on screen; a
  // floating one keeps floating. The state files move to match, rewritten in
  // the format the installed toggle writes, so a reload keeps every mode too.
  // Rules and renumbering land in the same pass: Hyprland only schedules the
  // refresh that applies them. All files are read before any is written,
  // because the places are swapped among themselves, and the file of an id
  // nothing moves from is never touched.
  function _wsOrderChunk(moves) {
    var pairs = []
    for (var i = 0; i < moves.length; i++)
      pairs.push("{ " + (moves[i][0] | 0) + ", " + (moves[i][1] | 0) + " }")
    return [
      'local moves = { ' + pairs.join(", ") + ' }',
      'local base = 2000000000',
      'local function ws(id)',
      '  local w = hl.get_workspace(tostring(id))',
      '  if w and w.id == id then return w end',
      'end',
      'local function change(from, to)',
      '  local r = hl.dispatch(hl.dsp.workspace.change_id({ workspace = tostring(from), id = to }))',
      '  return r and r.ok',
      'end',
      'local olds, live = {}, {}',
      'for _, m in ipairs(moves) do olds[m[1]] = true end',
      'for _, m in ipairs(moves) do',
      '  if ws(base + m[1]) or (ws(m[2]) and not olds[m[2]]) then return end',
      '  local w = ws(m[1])',
      '  if w then',
      '    if w.special then return end',
      '    live[#live + 1] = { m[1], m[2], w.tiled_layout }',
      '  end',
      'end',
      'local modal = type(o) == "table" and type(o.workspace_mode) == "function"',
      'local dir = os.getenv("XDG_STATE_HOME")',
      'if dir == nil or dir == "" then dir = os.getenv("HOME") .. "/.local/state" end',
      'dir = dir .. "/omarchy/workspace-layouts/"',
      'local function slurp(name)',
      '  local f = io.open(dir .. name .. ".lua", "r")',
      '  if not f then return nil end',
      '  local s = f:read("a") or ""',
      '  f:close()',
      '  return s',
      'end',
      'local default = hl.get_config("general.layout")',
      'local d = slurp("default")',
      'default = d and d:match(\'default%s*=%s*"([a-z]+)"\') or default',
      'local saved, layout = {}, {}',
      'for _, m in ipairs(moves) do',
      '  local s = slurp(m[1])',
      '  if s then',
      '    saved[m[1]] = s:match(\'mode%s*=%s*"([a-z]+)"\')',
      '      or s:match(\'layout%s*=%s*"([a-z]+)"\') or default',
      '  end',
      '  layout[m[1]] = saved[m[1]] or default',
      'end',
      'for _, m in ipairs(live) do',
      '  if m[3] and layout[m[1]] ~= "floating" then layout[m[1]] = m[3] end',
      'end',
      'local parked, placed = {}, {}',
      'local ok = true',
      'for _, m in ipairs(live) do',
      '  if not change(m[1], base + m[1]) then ok = false break end',
      '  parked[#parked + 1] = m',
      'end',
      'if ok then',
      '  for _, m in ipairs(live) do',
      '    if not change(base + m[1], m[2]) then ok = false break end',
      '    placed[#placed + 1] = m',
      '  end',
      'end',
      'if not ok then',
      '  for i = #placed, 1, -1 do change(placed[i][2], base + placed[i][1]) end',
      '  for i = #parked, 1, -1 do change(base + parked[i][1], parked[i][1]) end',
      '  return',
      'end',
      'for _, m in ipairs(moves) do',
      '  local l = layout[m[1]]',
      '  if modal then',
      '    pcall(o.workspace_mode, { workspace = tostring(m[2]), mode = l })',
      '  elseif l ~= (saved[m[2]] or default) then',
      '    pcall(hl.workspace_rule, { workspace = tostring(m[2]), layout = l })',
      '  end',
      '  local path = dir .. m[2] .. ".lua"',
      '  if saved[m[1]] or l ~= default then',
      '    local f = io.open(path, "w")',
      '    if f then',
      '      if modal then',
      '        f:write(string.format(\'o.workspace_mode({ workspace = "%d", mode = "%s" })\\n\', m[2], l))',
      '      else',
      '        f:write(string.format(\'hl.workspace_rule({ workspace = "%d", layout = "%s" })\\n\', m[2], l))',
      '      end',
      '      f:close()',
      '    end',
      '  elseif saved[m[2]] then',
      '    os.remove(path)',
      '  end',
      'end'
    ].join("\n")
  }

  // Auto-scroll while dragging against an edge.
  //
  // The strip is wider than the card as soon as there are more windows than
  // fit, and the group you most want to drop on is then exactly the one off the
  // end -- without this the drag cannot reach it and the feature quietly fails
  // on the busy desktop it is most useful on. The ListView is
  // `interactive: false`, so contentX is ours to move; speed ramps with how far
  // into the edge zone the pointer is, the way a drag-scroll normally does.
  // A workspace carried by its handle scrolls the strip the same way.
  Timer {
    id: dragScroll
    interval: 16
    repeat: true
    running: root.dragging || root.wsDragging
    onTriggered: {
      var carryingWs = root.wsDragging
      // Pointer off the card entirely, or off the workspace drop's target.
      if ((carryingWs ? root.wsDropSlot : root.dropWsId) < 0) return
      if (list.contentWidth <= list.width) return
      var lx = (carryingWs ? root.wsDragX : root.dragX) - list.x  // VIEWPORT coordinates
      var edge = card.cellW / 2
      var step = 0
      if (lx < edge) step = -Math.round((edge - lx) / 4)
      else if (lx > list.width - edge) step = Math.round((lx - (list.width - edge)) / 4)
      if (step === 0) return
      var max = list.originX + list.contentWidth - list.width
      var next = Math.max(list.originX, Math.min(max, list.contentX + step))
      if (next === list.contentX) return
      list.contentX = next
      // The strip moved under a pointer that did not, so the offer changed --
      // the slot and the tile as well as the workspace, which is why this is
      // the whole hit-test again rather than _wsAt alone.
      if (carryingWs) root._wsDragTo(root.wsDragX, root.wsDragY)
      else root._dragTo(lx + list.contentX - list.originX, root.dragX, root.dragY)
    }
  }

  // Silence ends the walk.
  //
  // A step Hyprland declines emits no movewindow, so no refresh and no rebuild
  // follow it -- there is nothing to observe, only an absence. This is that
  // absence made concrete: restarted by every step, so it only ever fires when
  // one produced nothing. Generous against the measured ~64ms refresh chain,
  // because firing early would cut a walk short exactly the way the old
  // unchanged-reading test did.
  //
  // It forces the rebuild it ends on, because the model has been held back for
  // the length of the walk and a refused step leaves no event to flush it.
  Timer {
    id: placeSettle
    interval: 300
    repeat: false
    onTriggered: {
      root.dropPlacePending = false
      root._rebuild(true)
    }
  }

  // How long the list stays unfrozen after a drop -- long enough for the
  // hyprctl process, the toplevel refresh and the rebuild behind it to land.
  Timer {
    id: dropUnfreeze
    interval: 600
    repeat: false
    onTriggered: {
      root.dropFollowAddr = ""
      // A placement still pending here never saw its window reach the
      // workspace -- dropped onto one it could not move to, or the move
      // failed. Drop it rather than let it fire against some later drag, and
      // flush the model, which the walk has been holding back.
      var wasPending = root.dropPlacePending
      root.dropPlacePending = false
      if (wasPending) root._rebuild(true)
    }
  }

  Timer {
    id: idleTimer
    interval: root.idleTimeoutMs
    repeat: false
    onTriggered: root.dismiss() // safety only — never switches focus
  }

  PanelWindow {
    id: panel
    visible: root.opened
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "omarchy-window-switcher-hud"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore

    // Full-screen costs frames as well as input, and was kept anyway
    // (2026-12-07). Qt marks the whole surface changed on every frame it
    // draws, so each frame of the fade and each step of the highlight has
    // Hyprland repaint the whole output and re-run every blur on it,
    // including the blur of layers nobody can see: Omarchy 4.6's dock tucked
    // on auto-hide, or its idle notifications canvas. Measured at 165Hz with
    // the strip open and stepped every 250ms: 27-32% of frames late with both
    // of those blurred, 2.4% with neither, 0-1% with blur off.
    //
    // A surface only as tall as the card and its handle row would bound that
    // to the band (a second, never-drawn full-screen surface keeping the
    // click-away and the corner cut-outs below). It was left undone because
    // it would buy at most those last ~2 points: it splits input across two
    // surfaces, and the drag ghost either clips at the band's edge or redraws
    // the full-screen one while it moves. If the strip stutters, look for a
    // blurred layer under it first: `hyprctl layers`.
    //
    // Full-screen input EXCEPT the four pixels the corner triggers sit on.
    //
    // This was unmasked, and the reasoning for that still holds: a switcher is
    // modal for the moment it is up, so clicking beside it should dismiss it
    // rather than land on whatever happened to be behind. Eating those clicks
    // is only a hazard for a surface that is up when you are not looking at it,
    // and `visible: root.opened` means this one never is. It used to mask to
    // the card (mask: Region { item: card }) -- the idiom Omarchy uses for
    // notification toasts, which are passive and long-lived -- and that is what
    // was dropped.
    //
    // Those four cut-outs are what make the corner triggers need no re-arm
    // latch. Wayland delivers pointer events to exactly one surface, so if this
    // one covered a corner pixel it would take pointer focus off that corner's
    // surface the moment it mapped -- and hand it BACK on dismiss, as a fresh
    // `entered`, with the cursor never having moved. Every version of that is a
    // reopen loop or a latch that has to tell a real crossing from a remap.
    // Leaving the pixels alone means the corner keeps focus throughout, so no
    // second `entered` is ever generated and dismissing with the cursor still
    // parked in the corner simply stays dismissed. Each corner carries the
    // click-away for its own pixel so nothing is lost -- see their MouseArea.
    //
    // Subtracted rather than inset, because the cut-out has to be exactly the
    // hot area and nothing more: a 1px frame around the whole screen would also
    // clear the corners, but then every other pixel of that frame would be a
    // place where clicking beside the card did not dismiss it.
    mask: Region {
      item: hudInput
      Region {
        intersection: Intersection.Subtract
        x: 0; y: 0; width: root.cornerSize; height: root.cornerSize
      }
      Region {
        intersection: Intersection.Subtract
        x: panel.width - root.cornerSize; y: 0
        width: root.cornerSize; height: root.cornerSize
      }
      Region {
        intersection: Intersection.Subtract
        x: 0; y: panel.height - root.cornerSize
        width: root.cornerSize; height: root.cornerSize
      }
      Region {
        intersection: Intersection.Subtract
        x: panel.width - root.cornerSize; y: panel.height - root.cornerSize
        width: root.cornerSize; height: root.cornerSize
      }
    }

    Item {
      id: hudInput
      anchors.fill: parent
    }

    // Click-away. Sits before the card, so anything the tile handlers above it
    // take never reaches here; this only sees what they did not. A press inside
    // the card that missed a tile -- the padding, the gaps between groups -- is
    // ignored rather than treated as "outside", or clicking the card's own
    // margin would close the thing you are aiming at.
    //
    // This is a real press now, not a keybind reporting one. It used to be
    // unreachable with SUPER held, because SUPER + mouse:272 was bound and the
    // bind consumed the button before the surface ever saw it; the bind now
    // stands down for as long as the strip is up.
    MouseArea {
      id: clickAway
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton
      // For the hovered workspace's handle -- see root.handleWsId. This is the
      // surface the pointer is over everywhere the tiles and a shown handle
      // are not: the card's padding, the gap under it, the rest of the screen.
      // Over those two, their own MouseAreas take the hover and report the
      // position instead. Its coordinates are the panel's, since it fills it.
      hoverEnabled: true
      onPositionChanged: function (mouse) { root._notePointer(mouse.x, mouse.y) }

      function inCard(x, y) {
        var p = mapToItem(card, x, y)
        return p.x >= 0 && p.y >= 0 && p.x <= card.width && p.y <= card.height
      }

      onClicked: function (mouse) {
        if (clickAway.inCard(mouse.x, mouse.y)) return
        root.dismiss()   // close, never switch -- see dismiss() vs commit()
      }
    }

    // The SUPER+SPACE menu's own scrim, bound rather than reproduced. Drawn
    // only while root.showScrim is true, which it currently is not.
    //
    // This used to compose its own colour at 0.35 -- the value the theme's
    // inert [launcher] section intends -- on the theory that a switcher wants a
    // touch more separation from the desktop than a menu does. Measured against
    // the menu side by side (solving composited = a*background + (1-a)*backdrop)
    // that read 0.37 against the menu's 0.22, and the two surfaces visibly did
    // not match. Aligned deliberately: they are the same kind of overlay and
    // should dim the desktop identically.
    //
    // Binding the role instead of composing a literal is what makes light and
    // dark both correct without a second value here. Color.menu.scrim resolves
    // `scrim` / `scrim-alpha` from each theme's own shell.menu.toml against that
    // theme's palette -- "background" over #1E1E1E in dark, over #FFFFFF in
    // light -- so a theme switch, or a retune of the menu's scrim, carries the
    // switcher with it. Change it in shell.menu.toml, not here.
    //
    // Below the blur rule's ignore_alpha (0.6) -- 0.25 is further below it than
    // 0.35 was -- so the scrim would stay unblurred if that rule were on. It is
    // off: hypr/window-switcher-looknfeel.lua carries it commented out, since
    // blurring this full-screen layer halved its frame rate for nothing while
    // the card is opaque.
    Rectangle {
      anchors.fill: parent
      visible: root.showScrim
      color: Color.menu.scrim

      // The scrim's own fade-in, written for a surface the compositor does NOT
      // fade: the card lands at full opacity under the keypress and the dim
      // eases in behind it. Only QML can do that split -- a card and its scrim
      // are one layer surface, so a compositor fade takes both or neither.
      //
      // That is not the current arrangement. The scrim is off (showScrim), and
      // hypr/window-switcher-looknfeel.lua fades the whole strip in, as the menu
      // and the other keyboard-driven panels are. Turned on as things stand,
      // the scrim fades with the card and this ramp runs on top of that one, so
      // the dim lands a little behind the card. For the split instead, switch
      // that layer rule to no_anim = true, animation = "none"; this needs no
      // change either way.
      //
      // The history: it shipped as the split, moved to the whole-surface fade
      // for consistency with the panels, came back out because a card that
      // ramps in reads as slower than one that is simply there, and then had its
      // scrim switched off -- which left nothing to fade, so the whole-surface
      // fade came back.
      //
      // root.animDuration on root.animCurve: 60ms on Hyprland's `default`
      // curve. It was 120ms on OutCubic, Omarchy's own curve for a QML fade.
      //
      // There is no fade-out. `opened` going false unmaps the window in the same
      // frame, so the ramp back to 0 runs off screen. That is also what resets
      // it: the next open starts from nothing, or from wherever it had got to if
      // the strip was reopened inside those 60ms.
      opacity: root.opened ? 1 : 0
      Behavior on opacity {
        NumberAnimation {
          duration: root.animDuration
          easing.type: Easing.BezierSpline
          easing.bezierCurve: root.animCurve
        }
      }
    }

    // Card: same chrome as an Omarchy menu — theme menu background, the
    // themed menu border spec, panel padding, shared corner radius.
    BorderSurface {
      id: card
      x: Math.round((parent.width - width) / 2)
      y: Math.round((parent.height - height) / 2)

      // Tile width, as a named token rather than a bare number.
      //
      // The number was never raw pixels: Style.space(px) multiplies by
      // effectiveSpacingScale (spacingScale * fontScale), so it has always
      // tracked `omarchy display text size` and a theme's `[spacing] scale`.
      // What it lacked was a handle. spacingToken() gives it one -- a theme can
      // now set `switcher-cell-width` in its [spacing] section and win, exactly
      // as it can for xs/md/lg or dropdown-width, and the fallback below is
      // what applies otherwise.
      //
      // Note the asymmetry, which is spacingToken's own and not ours: an
      // override is taken RAW (rounded, unscaled), while the fallback goes
      // through space(). A theme setting this is stating a final width; the
      // default is stating a width at scale 1.
      //
      // 150 stepped down twice from the original 212 (212 -> 180 -> 150, about
      // -15% each time). Narrower tiles put more of the strip on screen and sit
      // closer to macOS's own Cmd-Tab proportions. Both text lines already
      // elide, so the only cost is fewer characters before the ellipsis -- no
      // layout gives way.
      readonly property int cellW: Style.spacingToken("switcher-cell-width", 150)
      readonly property int gap: Style.spacing.xs

      // Extra space inserted where the workspace changes, so the strip reads as
      // groups rather than one run. Tiles stay a uniform width; only the space
      // before a group's first tile grows, which is why _cellX below has to do
      // the arithmetic the ListView's own uniform `spacing` cannot.
      //
      // Sized so the space either side of a group's rule is the card's own
      // padding. The rule runs the card's full height and divides it the way
      // the border bounds it, so a tile sits as far from a rule as from the
      // border: the whole run between two groups is padding + stroke + padding,
      // and groupGap is that less the ordinary tile gap already in it.
      //
      // It was a flat 36 (39 at text size 13), from when the card's padding
      // was the menu's 20: ~19.5 a side, which matched. Taking the padding down
      // to 7 for a concentric highlight corner left the rules sitting in nearly
      // three times the margin the border had. Deriving it keeps the two in
      // step through any later change to either.
      //
      // `switcher-group-gap` still wins when a theme sets it, taken raw as
      // spacingToken takes any override; only the default is derived.
      readonly property int groupGap:
        Style.spacingOverrides["switcher-group-gap"] !== undefined
          ? Style.spacingToken("switcher-group-gap", 0)
          : Math.max(0, Math.round(card.padding * 2 + card.ruleStroke - card.gap))

      // The group rules' stroke. Lives here rather than on the rule, because
      // groupGap above is built around it. 3x the theme's hairline: it has
      // climbed 1 -> 1.5 -> 3, since at full card height a hairline reads as a
      // hesitation rather than a division.
      readonly property real ruleStroke: Math.max(1, Style.normalBorderWidth) * 3
      // Same shape as Menu.qml's baseRowHeight/detailRowHeight: a floor, raised
      // if the stacked contents need more. Keeps the cell honest when
      // `omarchy display text size` grows the font tokens.
      // Gap between the icon and the title, as one named token. The delegate's
      // Column has a single uniform `spacing` that also sets the title/subtitle
      // gap, and those two lines want to stay a pair -- so the Column keeps its
      // xs and the title tops the rest up with topPadding. Step this along
      // Style.spacing (xs 3 / sm 4 / md 6 / lg 8 / xl 10) to retune; rowH and
      // the padding both derive from it, so there is one place to change.
      // The running-program processIcon, as two knobs on the same ladder
      // (xxs 2 / xs 3 / sm 4 / md 6 / lg 8 / xl 10).
      //
      // Its size is stated as how much SMALLER than the icon it sits on it is,
      // rather than as a fraction of it, so that stepping it means the same
      // thing as stepping anything else here -- a bigger inset is a smaller
      // processIcon. It was a 3/4 ratio, which had no step to take.
      //
      // The two move together. What is actually being tuned is neither number
      // but the sliver of terminal icon left showing at the top left, which is
      // `processIconInset + processIconOffset` wide -- 8px here. Raise the offset with the
      // size and that sliver holds; raise it alone and more of the terminal
      // shows; lower it alone and the processIcon swallows the icon, which is what
      // full size did.
      readonly property int processIconInset: Style.spacing.xxs
      // Taken off inkDrawn, not iconDrawn: the box as it was before the marks
      // were padded, so a favicon keeps its size and a padded mark is drawn
      // markPadding around it (see the processIcon's Image).
      readonly property int processIconSize: Math.max(1, card.inkDrawn - card.processIconInset)
      readonly property int processIconOffset: Style.spacing.md
      readonly property int iconTitleGap: Style.spacing.lg
      readonly property int iconTitleTopUp: Math.max(0, card.iconTitleGap - Style.spacing.xs)

      // The floor is a named token for the same reason cellW is: it is what
      // actually decides tile height. The computed side sits well under it
      // (85 against 104 at the default base), so the floor wins outright and a
      // theme with no say over it has no say over the tile.
      //
      // Style.spacing.xs rather than Style.space(3): identical by default, but
      // space(3) hard-codes the number a theme can rename through the `xs` key.
      // The Column below spaces itself by xs, and these two terms are its two
      // gaps -- so they have to move together with it, not with a literal.
      readonly property int rowH: Math.max(
        Style.spacingToken("switcher-row-height", 104),
        card.iconSize + Style.font.title + Style.font.body
          + Style.spacing.xs * 2 + card.iconTitleTopUp + Style.spacing.rowPaddingX * 2)
      // In the menu the icon sits inline beside a label (Style.font.iconLarge);
      // here it's the primary element of a card, so it steps up the type scale
      // -- the way a macOS Cmd-Tab tile leads with its icon.
      //
      // `display` is that step -- 24 at the default base, 26 at the 13 in use
      // here. The ladder runs title 14, heading 16, display 24: the next token
      // down, heading, was the name line's own size until the names moved to
      // title (2026-10-11), and an icon at its label's size stops reading as
      // an icon-led tile.
      //
      // It was fontPx(1.667) -- 20 at the default base -- for a while, on the
      // grounds that a tile wanted something between heading and display. That
      // bought a size off the scale everything around it is on, for two costs:
      // a per-theme `display` override stopped reaching the icon, and the
      // multiplier only lands on a whole pixel where 1.667 happens to be exact
      // (20.0 at base 12, but 21.67 -> 22 at 13 and 23.33 -> 23 at 14). A
      // token is exact at every base size by construction.
      //
      // The tile does not grow with it -- rowH's floor above still wins (85
      // against 104 at the default base), and the mark has a 150-wide cell to
      // sit in.
      readonly property int iconSize: Style.font.display

      // What an ICON is drawn at, as opposed to the em box a glyph gets. The
      // two are not the same thing and never were.
      //
      // A Nerd Font glyph does not fill its em box. Measured off a screen
      // capture at this size, ink is 26px of a 29px box -- and the 26 holds
      // across glyphs of very different shapes: desktop 29x26, code 32x26,
      // chrome 26x26. Widths vary with the mark, HEIGHT does not. An
      // edge-to-edge SVG fills its box completely, so handed the same number it
      // renders about 11% larger than the glyph beside it.
      //
      // 0.9 closed that, measured rather than guessed: 26/29 = 0.897. The box
      // was round(iconSize * 0.9) until 2026-12-06.
      //
      // Since then the marks are padded: each canvas is 1.25x its ink, 12.5%
      // a side, so a mark's ink is 80% of the box it is drawn into. The box
      // grows by the same 1.25 to keep that ink where 0.9 put it: 0.9 * 1.25
      // = 1.125 of display. With spacing at scale 1, xs is base/4 and display
      // is base * 2, so display + xs is exactly display * 1.125 at every text
      // size before rounding (24 + 3 = 27 at base 12, 36 + 5 = 41 at 18), in
      // two tokens a theme can reach rather than a multiplier it cannot.
      //
      // Everything drawn into this box grows with it. A mark carrying no
      // padding draws 1.25x larger than before: brwsr (left
      // unpadded on purpose) and an installed theme's icon for a class with
      // no drop-in. The processIcon does not follow it: see inkDrawn.
      readonly property int iconDrawn: card.iconSize + Style.spacing.xs
      // The box as it was before the padding, which is where a padded mark's
      // ink ends inside iconDrawn. The processIcon is sized and anchored off
      // this, so it sits where it did and a favicon keeps its size.
      readonly property int inkDrawn: Math.round(card.iconSize * 0.9)
      // The marks' padding as a factor: canvas over ink. A property of the
      // files, not a theme value, so it is a number here.
      readonly property real markPadding: 1.25
      // Matches the menu's cursor-row border (Menu.qml selectedBorderSpec), so
      // the theme's [menu] selected-border / selected-border-alpha reach the
      // HUD instead of being silently dropped.
      readonly property var selectedBorderSpec:
        Border.surfaceSpec("menu", "selected-border", Color.menu.selectedBorder, 0)
      readonly property int stripW: root.wins.length > 0
        ? root._cellX(root.wins.length - 1) + cellW
        : 0
      // Overflow scrim width: the card's own left/right padding (so the
      // fade starts right at the card edge, not inset from it) plus
      // two-thirds of a cell -- enough that a cell sitting right at the edge
      // is fully inside the scrim's opaque run, not just brushed by its
      // fade tail.
      readonly property int scrimW: Math.min(
        card.contentLeftInset + card.cellW * 2 / 3, list.width / 2)

      // The corner for anything drawn at the tiles' inset -- the selection
      // fill, the drop target -- concentric with the card's own: the card's
      // radius less the distance in to the tiles, so the two curves run
      // parallel. The overflow scrims below do the same against their edge.
      readonly property int innerRadius: Math.max(0, card.radius - card.contentTopInset)

      // The workspace handles under the card -- see `handles`. A handle is
      // measured in one unit, the card's bottom inset (border plus padding,
      // the distance from the tiles down to the card's lower edge): a pill
      // handleUnits tall and twice that wide, a 12 unit and 42 x 21 at
      // base-size 18. It follows the text size and switcher-card-padding with
      // the card. handleUnits is the size to step, a quarter at a time.
      //
      // Found on request (2026-10-23): it was 44 x 22 through Style.space(),
      // 66 x 33 here and still too big, and before that 48 x 24 the same way,
      // 72 x 36 here. Then two units, 48 x 24; 1.5, 36 x 18; and back up a
      // step to 1.75.
      readonly property real handleUnit: card.contentBottomInset
      readonly property real handleUnits: 1.75
      readonly property int handleH: Math.round(card.handleUnit * card.handleUnits)
      readonly property int handleW: card.handleH * 2
      // How far below the card the handle floats: twice the card's padding,
      // the space the tiles keep from its edge, taken as the theme step
      // nearest that (2026-10-23, the user's call). That is xxl, and exactly:
      // 2 x 6 = 12 at scale 1, 2 x 9 = 18 at base-size 18. A theme that moves
      // switcher-card-padding off 6 moves this off twice it. It was one unit,
      // 12 here.
      readonly property int handleGap: Style.spacing.xxl
      // How far below the pill a handle still takes a press: the same unit
      // as the gap above it (2026-10-23, the user's call). The pill is a thin
      // target on its own, and the space under it is the side nothing else
      // wants -- above it is the gap to the tiles.
      readonly property int handleReach: card.handleGap

      color: Color.menu.background
      radius: Style.cornerRadius
      borderSpec: Border.surfaceSpec("menu", "border", Color.menu.border, Math.max(1, Style.space(2)))

      // The padding is what sets innerRadius. The tiles sit border + padding in
      // from the card's edge, and a concentric corner is the card's radius less
      // that, so the inset has to stay under the corner for the highlight to
      // keep any rounding at all.
      //
      // This was the menu's own panelPadding (18, 20 at this text size). That
      // put the tiles 22 in from an 18 corner, where concentric works out to 0
      // -- a square highlight in a rounded card -- so the highlight drew at the
      // card's full 18 instead, and read as too round for where it sat. 6 brings
      // the inset under the corner (2 border + 7 padding = 9 at this text size,
      // so a 9 corner) and draws the card in closer around the strip.
      //
      // A named token, like cellW above, with the same raw-override asymmetry.
      // A theme that sets it past the corner gets square highlights, not broken
      // ones: innerRadius floors at 0. The card's radius does not scale with
      // text size -- it is Hyprland's decoration:rounding -- so a larger text
      // size, which grows the padding, rounds the highlight less.
      padding: Style.spacingToken("switcher-card-padding", 6)

      width: Math.min(parent.width - Style.gapsOut * 2,
                      card.contentLeftInset + card.contentRightInset + stripW)
      height: card.contentTopInset + card.contentBottomInset + rowH

      // Drop target: the workspace group the pointer is offering to drop on.
      //
      // Declared before the ListView so it renders BENEATH the tiles -- a drop
      // target is a place things land on, and a translucent sheet over the
      // labels would only mute the group it is meant to be offering. Same
      // scroll-tracking, clipped-wrapper shape as the group rules further down,
      // for the same reason: the rectangle belongs to the content, not to the
      // viewport it is seen through.
      Item {
        id: dropTarget
        x: list.x
        y: list.y
        width: list.width
        height: list.height
        clip: true
        visible: root.dropReady

        readonly property var range: root.dropReady ? root._groupRange(root.dropWsId) : [-1, -1]

        BorderSurface {
          visible: dropTarget.range[0] >= 0
          // Out to the middle of the gap on each side, so the highlight covers
          // the whole run and not just the tiles in it.
          x: root._cellX(dropTarget.range[0]) - (list.contentX - list.originX) - card.gap / 2
          width: root._cellX(dropTarget.range[1]) - root._cellX(dropTarget.range[0])
            + card.cellW + card.gap
          height: parent.height
          radius: card.innerRadius
          // The cursor cell's own fill and border. There is no separate
          // drop-target role in the palette, and inventing a colour here would
          // be the one thing in this file that does not come from the theme --
          // "the place the selection is about to go" is close enough to "the
          // selection" to borrow its treatment.
          color: Color.menu.selectedBackground
          borderSpec: card.selectedBorderSpec
        }
      }

      ListView {
        id: list
        x: card.contentLeftInset
        y: card.contentTopInset
        width: Math.min(card.width - card.contentLeftInset - card.contentRightInset, card.stripW)
        height: card.rowH
        orientation: ListView.Horizontal
        spacing: card.gap
        interactive: false
        clip: true
        // For the wheel's kinetic scroll, which goes through flick() -- see
        // tiles.onWheel. flick() decelerates by flickDeceleration, the TOUCH
        // figure (1500 by default), where Flickable's own wheel path uses its
        // private wheelDeceleration, 15000. Set to the latter so the strip
        // glides exactly as far as the SUPER+SPACE supermenu's list does for the
        // same wheel input; at 1500 it coasts ten times as far.
        flickDeceleration: 15000
        // A flick that reaches an end stops there, as the supermenu's does,
        // rather than overshooting and springing back.
        boundsBehavior: Flickable.StopAtBounds
        // Retain every cell, even one sitting a fraction of a pixel outside the
        // viewport. Without this the rightmost delegate is culled and rebuilt on
        // each open (measured: destroy 2 / create 2, every time), and a rebuilt
        // cell's icon Image starts out `Loading` -- so it shows its fallback
        // glyph for a frame before the icon appears. Cheap: the strip is a
        // handful of cells, never a long list.
        cacheBuffer: Math.max(card.stripW, 1)
        // A COUNT, not root.wins itself. Handed the array, the view resets on
        // every new list -- and a new list follows any title change, by far
        // the commonest change there is -- destroying and rebuilding every
        // tile (create 9 / destroy 9 on a nine-tile strip; see _rebuild), in
        // the background, all session long. Handed the length, a list of the
        // same length rebinds each tile to its entry through slot.win, and a
        // tile whose entry did not change keeps everything it has, its icon
        // Images included. Only a window opening or closing resets it.
        model: root.wins.length
        currentIndex: root.index
        onCurrentIndexChanged: positionViewAtIndex(currentIndex, ListView.Contain)

        // Styled after an Omarchy menu row (Menu.qml's row delegate): a
        // BorderSurface at radius = cornerRadius. The label (Medium) and the
        // secondary line (at 0.52) are both in title, the supermenu's item
        // size (2026-10-11). The menu's selected fill and
        // selected-border spec are each tile's own `selectionFill`, which
        // fades in and out rather than switching, and the label keeps its
        // colour when selected, unlike a menu row.
        // Only the icon deliberately departs -- see card.iconSize.
        // Wrapped so a tile can carry the group gap in front of it: ListView's
        // own `spacing` is uniform, and this is the only place the extra space
        // can live without the tiles themselves changing width.
        delegate: Item {
          id: slot
          // This tile's entry in root.wins. Guarded: the list can be replaced
          // by a shorter one a moment before the view resets, and an index
          // past its end would otherwise fail every binding below.
          readonly property var win: index >= 0 && index < root.wins.length
            ? root.wins[index] : root.noTile
          readonly property bool groupStart: root._groupStart(index)
          width: card.cellW + (slot.groupStart ? card.groupGap : 0)
          height: list.height

          // Group separator: a hairline down the middle of the lead gap.
          //
          // Centred on the VISUAL gap rather than on the slot. The previous
          // tile ends one ListView `gap` behind this slot's origin, so the
          // empty run actually spans -gap..groupGap in slot coordinates and its
          // midpoint is (groupGap - gap) / 2, not groupGap / 2.
          //
          // Colour and weight both come from the theme rather than from here.
          // Color.muted is the palette's own muted role -- colour8, falling
          // back to foreground -- which is what a divider between groups wants:
          // secondary information, not the surface-edge treatment the border
          // role is tuned for.
          //
          BorderSurface {
            id: cell
            x: slot.groupStart ? card.groupGap : 0
            width: card.cellW
            height: list.height
            radius: card.innerRadius
            readonly property bool sel: index === root.index
            // Never filled itself: the selection is selectionFill, just below.
            color: "transparent"
            borderSpec: Border.none()
            // Lifted. The tile being dragged fades back to a hole in the strip
            // while the ghost under the cursor carries it, which is how a
            // dragged item normally reads -- and it keeps the two from looking
            // like two copies of the same window. A workspace carried by its
            // handle fades the same way, every tile of it.
            opacity: (root.dragging && index === root.dragIndex)
              || (root.wsDragging && slot.win.wsId === root.wsDragId) ? 0.3 : 1

            // The selection: the menu's selected fill and selected-border,
            // faded rather than switched. The tile losing the selection fades
            // out while the one gaining it fades in -- under the pointer and
            // under TAB alike, since both are a change of root.index.
            //
            // A child of the cell, declared before the content so it draws
            // beneath it, and so the cell's own drag dim above carries it
            // without a second opacity term here.
            //
            // root.animDuration on root.animCurve (60ms on Hyprland's
            // `default` curve), the same both ways. It was 140ms on OutCubic,
            // Omarchy's own opacity fade for a hovered widget
            // (WidgetButton.qml).
            //
            // A slide was tried first -- one surface beneath the list, moving
            // between tiles -- and dropped for this.
            //
            // Instant while the strip is closed. _openStepped() sets the index
            // before it sets `opened`, so an open shows the selected tile
            // already lit, rather than fading out the last open's tile and
            // fading this one in under a strip that is itself fading in. A
            // disabled Behavior also stops a fade still in flight.
            BorderSurface {
              id: selectionFill
              anchors.fill: parent
              // Concentric with the card's corner -- see card.innerRadius.
              radius: card.innerRadius
              color: Color.menu.selectedBackground
              borderSpec: card.selectedBorderSpec
              opacity: cell.sel ? 1 : 0

              Behavior on opacity {
                enabled: root.opened
                NumberAnimation {
                  duration: root.animDuration
                  easing.type: Easing.BezierSpline
                  easing.bezierCurve: root.animCurve
                }
              }
            }

            Column {
              anchors.centerIn: parent
              width: parent.width - Style.spacing.rowPaddingX * 2
              spacing: Style.spacing.xs

              // The mark. Almost always a Nerd Font glyph rendered as text --
              // crisp at this size, and it recolours for free on selection. The
              // exception is an app with a hand-placed icon in one of the
              // drop-in directories -- see iconFor() above.
              //
              // Drawn exactly as the file is. No recolouring, here or anywhere:
              // an icon is the source of truth for its own appearance, and
              // whoever placed it decided how it should look. The only thing
              // this plugin does to an icon is scale its viewBox to match the
              // others, and that happens in the FILE -- see AGENTS.md -- never
              // at draw time.
              //
              // Height tracks the fallback Text's implicitHeight, not iconSize,
              // so swapping a glyph for an image shifts no layout: line height
              // exceeds pixelSize, and rowH above is written against the old
              // stacking.
              Item {
                id: mark
                anchors.horizontalCenter: parent.horizontalCenter
                width: card.iconSize
                height: glyphText.implicitHeight
                // Resolved once from the cached index, never probed. hasIcon is
                // the only thing the layer, the effect and the glyph below key
                // off -- deliberately NOT Image.status, see iconFor() above.
                readonly property string iconUrl: root.iconFor(slot.win.cls)
                readonly property bool hasIcon: mark.iconUrl.length > 0
                readonly property bool isWorkspace: slot.win.kind === "workspace"

                // What is running inside this terminal, if anything an icon
                // index can name. Cached exactly as iconUrl is, and for exactly
                // the same reason: the processIcon owns an item tree, and item
                // structure keyed on Image.status is what aborted the shell
                // four times -- see iconFor() above. This comes from the index
                // and cannot move while Qt walks the tree.
                readonly property string processIconUrl:
                  root.processIconFor(slot.win.cls, slot.win.title)
                readonly property bool hasProcessIcon: mark.processIconUrl.length > 0
                // processIconFor's browser branch, the one that returns a
                // favicon: the only processIcon that carries no padding.
                readonly property bool processIconIsFavicon:
                  root._isBrowser(slot.win.cls) && !root._webAppEntry(slot.win.cls)

                // Match the INK, not the canvas -- but only where there IS
                // canvas, which is the half of this that was wrong.
                //
                // There is no per-asset ink-ratio compensation here any more,
                // and that is the point: every drop-in carries the same margin
                // (edge-to-edge until 2026-12-06, 12.5% a side since), so one
                // box, card.iconDrawn, fits them all and an icon sits beside a
                // glyph of the same pixelSize with nothing to reconcile.
                //
                // It used to scale the box by 256/200, which was right for a PNG
                // and wrong for an SVG. The sync this plugin was extracted
                // alongside trimmed each raster and re-padded it onto a 256x256
                // canvas at 200x200, so its ink really was 200/256 of the file,
                // while the SVG branch only recoloured and copied -- a simple-icons source arriving
                // edge-to-edge. Applying the raster ratio to both drew every SVG
                // 28% oversized, overflowing the mark and clipping top and
                // bottom, while the correctly-sized rasters beside them looked
                // small and off-centre. One cause, both complaints.
                //
                // Compensating per asset fixed it but kept two conventions alive.
                // Dropping the rasters leaves one, enforced end to end: the
                // generator takes only .svg, the index indexes only .svg, and an
                // app with no drop-in falls back to its Nerd Font glyph.

                // ONE decode size, shared by both Images below.
                //
                // Screen.devicePixelRatio, deliberately -- it is what Qt actually
                // rasterises this surface at. Measured on this machine:
                // Screen.devicePixelRatio and Window.window.devicePixelRatio both
                // report 2 while Hyprland's output scale is 1.25, i.e. Qt takes
                // the next integer buffer scale and the COMPOSITOR scales the
                // finished 2x surface down to 1.25x. That last step is not
                // something a per-Image sourceSize can or should pre-compensate
                // for: decoding at 1.25 would draw a 45px image into a region Qt
                // renders at 72px, which is upscaling. See CLAUDE.md.
                readonly property int decodePx: Math.ceil(card.iconDrawn * Screen.devicePixelRatio)

                Image {
                  anchors.centerIn: parent
                  width: card.iconDrawn
                  height: width
                  // The index already picked the extension, so there is one Image
                  // per mark and no probe. Empty for a class with no drop-in,
                  // which loads nothing at all.
                  source: mark.iconUrl
                  // sourceSize is REQUIRED here, and for a reason that differs by
                  // format. For a raster it selects the decode resolution, and
                  // leaving it unset simply uses the file's own (256px) -- fine.
                  // For a VECTOR it selects the rasterisation resolution, and
                  // leaving it unset makes Qt rasterise at the SVG's intrinsic
                  // size, which for these sources is 24x24 (simple-icons) or
                  // 16x16 (freedesktop symbolic). Those then get scaled UP to the
                  // drawn size, which is exactly as blurry as it sounds. Omarchy's
                  // own Menu.qml sets it for the same reason.
                  sourceSize.width: mark.decodePx
                  sourceSize.height: mark.decodePx
                  fillMode: Image.PreserveAspectFit
                  asynchronous: true
                  // Kept as a hidden layer so the effect can sample it as a
                  // texture -- but only on tiles that HAVE one, so a glyph-only
                  // tile costs no FBO and no extra render pass. Measured against
                  // a live window set: chromium and ghostty resolve, cursor, the
                  // omarchy agent and the screensaver do not, so roughly half the
                  // strip was paying for a layer it never sampled.
                  //
                  // Keyed on hasIcon, not on status. status is not stable
                  // across a DPR change -- Qt reloads the Image from inside the
                  // item-tree walk -- and structure destroyed mid-walk is what
                  // aborted the shell. hasIcon comes from the cached index and
                  // cannot move while the walk runs.
                  visible: mark.hasIcon
                }

                Text {
                  id: glyphText
                  anchors.centerIn: parent
                  // Covers a machine with no drop-in directory at all, an empty
                  // one, and a name mismatch alike: all three leave the class
                  // out of every index, so the tile stays a glyph.
                  visible: !mark.hasIcon && !mark.isWorkspace
                  text: root.glyphFor(slot.win.cls)
                  textFormat: Text.PlainText
                  font.family: Style.font.menuFamily
                  font.pixelSize: card.iconSize
                  color: cell.sel ? Color.menu.selectedText : Color.menu.text
                }

                // Empty-workspace mark: a DOTTED box, U+F0485.
                //
                // Picked by RENDERING candidates, not by name -- this font's
                // name-to-codepoint mapping does not match the Nerd Font
                // tables. nf-md-select (U+F0C08) draws a circled J here, and
                // U+2B1A DOTTED SQUARE is absent from the face entirely, which
                // matters because a missing glyph renders as NOTHING in this
                // font rather than tofu: an absent box and a blank slot look
                // identical, so name-guessing fails silently.
                //
                // F0489, which this was for a while, is the DASHED one: fewer,
                // longer segments, rounded corners. F0485 is dotted -- measured
                // by connected components at a 96px render, 16 separate 4x4
                // pieces of identical size evenly spaced around the perimeter.
                // Worth stating because the two are easy to confuse by eye at
                // tile size, and this file previously described F0485 as
                // "the same idea with square corners", which undersold it: it
                // is a different texture, not the same one squared off. Dotted
                // is the lighter, quieter mark, which is what an absence wants.
                //
                // Nothing else in the face competes. All 6895 glyphs in the
                // Material Design range were rendered and filtered to square-ish
                // hollow outlines (265), then ranked by how many disconnected
                // pieces of ink they contain: every other many-piece hit is a
                // dotted CIRCLE (F0D32, F0F22), or a dashed square carrying a
                // pin, a plus or an inner square (F0562, F055D, F1280, F0A6D).
                // F14FC is rounded but solid, so it reads as a container rather
                // than an absence.
                //
                // pixelSize is iconSize, the same as the app glyph below, so it
                // lands on the shared ink ratio with no extra arithmetic.
                // The processIcon: the running program's mark, a shade under the
                // size of the terminal's own and hanging past its bottom-right
                // corner. Both numbers are card.processIcon* knobs -- see there.
                //
                // Full size was tried and read as a replacement rather than an
                // overlay: at the same size, no offset small enough to look
                // deliberate leaves enough of the terminal icon to recognise,
                // and the tile stops saying "a terminal running this" and
                // starts saying "this". Three-quarters keeps the program
                // dominant -- it is the thing you are looking for -- while the
                // whole top-left of the terminal's mark stays clear.
                //
                // Behind a Loader so a tile that has no processIcon -- every app
                // window, every idle shell -- pays for no Image and no effect
                // at all. `active` keys off the cached bool above, never off a
                // load status.
                //
                // Positioned against the DRAWN icon box rather than against
                // `mark`, whose height is the glyph's line height and so taller
                // than the art it contains. Anchoring to the item would float
                // the processIcon below the corner it is meant to sit in.
                Loader {
                  id: processIcon
                  active: mark.hasProcessIcon
                  width: card.processIconSize
                  height: processIcon.width
                  // The icon box's bottom-right corner, then one step past it.
                  // The box is centred in `mark`, whose height is the glyph's
                  // line height rather than the art's -- hence the arithmetic
                  // instead of an anchor.
                  // inkDrawn, not iconDrawn: the corner of the ink, which for
                  // a padded mark sits inside the box it is drawn into.
                  x: (mark.width + card.inkDrawn) / 2 - processIcon.width + card.processIconOffset
                  y: (mark.height + card.inkDrawn) / 2 - processIcon.height + card.processIconOffset

                  sourceComponent: Item {
                    // Nothing behind it, and nothing done to it. Two
                    // separation layers were tried and both were worse than
                    // nothing: a filled plate is visible AS a plate the moment
                    // the theme stops matching the art -- it punched a dark
                    // square through the ghost on the first dark theme -- and a
                    // fitted shadow pools into a smudge on a sparse mark like
                    // Claude's. The icon hangs mostly outside the terminal's own
                    // at the current offset, so it needs less than either
                    // attempt assumed.
                    // The Loader's box is the ink. A favicon fills it; a
                    // padded mark from the icon set is drawn markPadding
                    // larger, centred, so its ink lands on the same box.
                    Image {
                      anchors.centerIn: parent
                      width: Math.round(processIcon.width
                        * (mark.processIconIsFavicon ? 1 : card.markPadding))
                      height: width
                      source: mark.processIconUrl
                      sourceSize.width: Math.ceil(width * Screen.devicePixelRatio)
                      sourceSize.height: Math.ceil(width * Screen.devicePixelRatio)
                      fillMode: Image.PreserveAspectFit
                      asynchronous: true
                    }
                  }
                }

                Text {
                  visible: mark.isWorkspace
                  anchors.centerIn: parent
                  text: String.fromCodePoint(0xF0485)
                  textFormat: Text.PlainText
                  font.family: Style.font.menuFamily
                  font.pixelSize: card.iconSize
                  // No selection tint, unlike every other mark in the tile. An
                  // empty workspace is a place rather than a thing you are
                  // looking at, and recolouring it made the strip twitch under
                  // a passing pointer.
                  color: Color.menu.text
                }
              }
              Text {
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                text: slot.win.kind === "workspace"
                  ? "Workspace " + slot.win.wsId
                  : (root.nameFor(slot.win.cls) || root.sanitizeTitle(slot.win.title))
                // Tops the Column's uniform xs up to card.iconTitleGap. Counted
                // into card.rowH too, or the taller stack is clipped by the
                // fixed cell height.
                topPadding: card.iconTitleTopUp
                textFormat: Text.PlainText
                elide: Text.ElideRight
                maximumLineCount: 1
                font.family: Style.font.menuFamily
                // The supermenu's item size (its itemTextSize, title), so a
                // name reads the same in both plugins (2026-10-11). It was
                // heading, the Omarchy launcher's label size, from when
                // SUPER+SPACE opened that launcher.
                font.pixelSize: Style.font.title
                font.weight: Font.Medium
                // Static: the selection does not recolour the name. It used to,
                // to selectedText, the way the launcher's row delegate does
                // (`row.hasCursor ? selectedText : foreground`, Menu.qml:1242).
                // With the fill animated, the colour switched the instant the
                // index changed while the fill was still fading in, so the name
                // went blue before the highlight had arrived. The fill alone now
                // marks the selection. The detail line below never changed
                // colour at all.
                color: Color.menu.text
              }
              // Detail line: just the title. The workspace is carried by the
              // gap in the strip, not by anything in here -- see card.groupGap.
              // A "1 - " prefix and, briefly, a filled number processIcon both lived
              // here first; each spent horizontal room in a 150px tile to repeat
              // what adjacency already says.
              Text {
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                // An ellipsis when there is no title to show.
                //
                // Covers two cases that look the same on screen: a window that
                // reports no title at all, and one whose title survives
                // sanitizeTitle as nothing -- an all-CJK title, say, since the
                // whitelist is Latin plus a few marks. Both used to read
                // "(untitled)", which spent a 150px line saying so.
                //
                // The character cannot come from the model: it is not in
                // titleWhitelist, so sanitizeTitle would strip it right back
                // out. It has to be applied after sanitising, here.
                text: slot.win.kind === "workspace"
                  ? "Empty"
                  : (root.sanitizeTitle(slot.win.title) || "…")
                textFormat: Text.PlainText
                elide: Text.ElideRight
                maximumLineCount: 1
                font.family: Style.font.menuFamily
                // A step under the name (2026-10-17), as every detail line
                // stacked under a name is in Omarchy (Menu.qml:1299 sets
                // bodySmall under heading). The supermenu sets its context at
                // the name's size because it shares the name's baseline; this
                // line has one of its own.
                //
                // It was title, the name's own size, set apart only by the
                // 0.52 opacity (2026-10-11). Before that it matched Omarchy's
                // launcher, back when SUPER+SPACE opened it: walked from title
                // through bodySmall to body, under a heading name.
                font.pixelSize: Style.font.body
                color: Color.menu.text
                opacity: 0.52
              }
            }

            // Where the window sits on its workspace: a dot at the matching
            // corner of the tile, or the middle of an edge for a window that
            // spans the other axis -- top-left, top, bottom-right and so on.
            // None for a window filling its workspace alone, a floating or
            // fullscreen one, or an empty workspace. See _placePositions.
            //
            // Only while a drag is over this tile's workspace, and only there:
            // it is the map you aim a split by, and the rest of the time it is
            // noise on every tile.
            //
            // The accent, which is macOS's blue in these themes (#007AFF): a
            // marker rather than the selection, and the one colour the theme
            // keeps for that. Inset by the card's own padding -- as far in from
            // the tile's edge as the tiles sit from the card's, which keeps it
            // inside the rounded corner. It was the tile's content padding,
            // twice that, until the user moved it closer to the edges
            // (2026-10-22). Declared after the content, so it draws over
            // anything that reaches that far.
            Rectangle {
              id: posDot
              readonly property var spot: root._posSpot(slot.win.pos)
              readonly property real inset: card.padding
              visible: posDot.spot !== null && root.dropReady
                && root.dropWsId === slot.win.wsId
              width: root._snapPx(card.ruleStroke * 2.5)
              height: posDot.width
              radius: posDot.width / 2
              x: posDot.spot
                ? root._snapPx(posDot.inset + posDot.spot[0] * (cell.width - posDot.inset * 2 - posDot.width))
                : 0
              y: posDot.spot
                ? root._snapPx(posDot.inset + posDot.spot[1] * (cell.height - posDot.inset * 2 - posDot.height))
                : 0
              color: Color.accent
            }
          }
        }
      }

      // Group rules, drawn OVER the card rather than inside the ListView.
      //
      // The list clips to its own height -- it has to, or a scrolled cell
      // spills past the viewport -- so a rule parented to a delegate can never
      // reach the card's top and bottom edges. Lifting it out is the only way
      // to span the container.
      //
      // x tracks the list's scroll so the rules stay welded to the gaps they
      // belong to, and the wrapper clips horizontally so none escapes the
      // viewport when the strip is wider than the card. The card's own border
      // draws at z 100000, above this, so a rule cannot bleed into the edge.
      Item {
        id: groupRules
        // The card's own border width, from the same spec the card draws with,
        // so the rules stop exactly where the stroke begins instead of running
        // under it. Top and bottom are read separately: the spec is a
        // {top,right,bottom,left} shape and a theme may set them apart.
        readonly property var edge: card.borderSpec.widths
        readonly property real edgeTop: groupRules.edge ? groupRules.edge.top : 0
        readonly property real edgeBottom: groupRules.edge ? groupRules.edge.bottom : 0
        // The other two edges, for the overflow scrims below. Same shape and
        // the same reason: a theme may set the four apart.
        readonly property real edgeLeft: groupRules.edge ? groupRules.edge.left : 0
        readonly property real edgeRight: groupRules.edge ? groupRules.edge.right : 0

        x: list.x
        y: groupRules.edgeTop
        width: list.width
        height: card.height - groupRules.edgeTop - groupRules.edgeBottom
        clip: true

        Repeater {
          model: root.wins.length

          delegate: Rectangle {
            id: groupRule
            // See card.ruleStroke, and card.groupGap for the space around it.
            readonly property real stroke: card.ruleStroke
            visible: root._groupStart(index)
            // Centred in the gap between the two tiles, and centred on its own
            // stroke within that.
            //
            // _cellX is the TILE's left edge, so the empty run in front of it
            // is gap + groupGap wide and its midpoint is half that back. This
            // read `+ (groupGap - gap) / 2` while the rule still lived inside
            // the delegate, where x was relative to the SLOT -- one groupGap
            // further left. Lifting it out onto the card without re-deriving
            // the offset put every rule 28px into the tile to its right.
            x: root._snapPx(root._cellX(index) - (list.contentX - list.originX)
              - (card.gap + card.groupGap) / 2 - groupRule.width / 2)
            width: root._snapPx(groupRule.stroke)
            height: parent.height
            // The hover/selection background -- the same fill a tile takes
            // when the cursor is on it.
            //
            // There is no dedicated hover role in the palette; the menu's
            // hovered row and its cursor row are one and the same
            // (menu.selected-background), so that is the honest source. It is
            // also exactly the step this rule wants: the theme sets it to
            // #F6F6F6 on light, with the note that #FFFFFF "has no brighter
            // tier -- white is the ceiling", i.e. the palette's own nearest
            // move off the surface colour.
            //
            // Which is the thing pure white and pure black both got wrong from
            // opposite directions: one vanished into the card, the other cut
            // through it like chrome. A hair off the surface reads as a seam.
            color: Color.menu.selectedBackground
          }
        }
      }


      // Insertion caret: WHICH END of the target group the window would land on.
      //
      // Drawn over the tiles, unlike the group highlight beneath them, because
      // it has to be legible against that highlight -- and it hugs the group's
      // outer edge rather than sitting mid-gap where the group rules are, so
      // the two read as different things at a glance: a rule divides, a caret
      // points at a slot.
      //
      // Sized to the ROW, not to the card, which is the other half of that
      // distinction. The group rules deliberately run the full card height --
      // they are the card's own divisions, and are drawn against `card.height`
      // inside their own wrapper for exactly that reason. This is a mark on the
      // tiles, so it takes the tiles' box: `list` geometry, the same the group
      // highlight and every cell already use.
      //
      // Clamped into the viewport, which is what covers the first and last
      // groups: their outer edge is the card's own padding, with no gap to sit
      // in, so without this the caret would be clipped away exactly where the
      // strip most needs to show it.
      Item {
        id: dropCaret
        x: list.x
        y: list.y
        width: list.width
        height: list.height
        clip: true
        visible: root.dropArrangeReady

        readonly property var range: root.dropArrangeReady ? root._groupRange(root.dropWsId) : [-1, -1]

        Rectangle {
          id: caret
          // Same weight as a group rule: this is a boundary too.
          readonly property real stroke: Math.max(1, Style.normalBorderWidth) * 3
          // A split above or below is marked by splitBar instead.
          visible: dropCaret.range[0] >= 0
            && (!root.dropSplitReady || root.dropSplit === "l" || root.dropSplit === "r")
          width: root._snapPx(caret.stroke)
          // Inset from the row by the card's own padding, top and bottom, so
          // the caret sits within the tiles rather than running their full
          // height. Read as topPadding/bottomPadding rather than as `padding`
          // doubled: BorderSurface carries the four separately and a theme may
          // set them apart, the same reason groupRules reads its border widths
          // per edge.
          y: card.topPadding
          height: Math.max(1, parent.height - card.topPadding - card.bottomPadding)
          // Fully rounded ends. Half the width is the only radius that reads as
          // finished on a bar this thin -- anything less leaves a visible flat,
          // and Style.cornerRadius (18 against a ~3px bar) would clamp to the
          // same pill anyway. Deliberately NOT the card's radius token: this is
          // a cap on a stroke, not a rounded box, so it follows the stroke.
          radius: caret.width / 2
          x: {
            var edge
            if (root.dropSplitReady) {
              // Beside the tile being split, on the side the window will take.
              // The same boundary arithmetic as a slot, at the edge of the
              // tile that gives up the room.
              var t = root.dropTile
              edge = root.dropSplit === "l"
                ? root._cellX(t) - card.gap / 2
                : root._cellX(t) + card.cellW + card.gap / 2
            } else {
              var r = dropCaret.range
              if (r[0] < 0) return -caret.width
              var m = r[1] - r[0] + 1
              var j = Math.max(0, Math.min(m, root.dropSlot))
              // The boundary in front of tile j, or past the last tile when j
              // is the whole group. Within a group the tiles are one `gap`
              // apart and nothing else, so half a gap back from a tile's left
              // edge IS the boundary -- the same arithmetic at both ends and in
              // between.
              edge = (j < m)
                ? root._cellX(r[0] + j) - card.gap / 2
                : root._cellX(r[1]) + card.cellW + card.gap / 2
            }
            var vx = edge - (list.contentX - list.originX) - caret.width / 2
            return root._snapPx(Math.max(0, Math.min(list.width - caret.width, vx)))
          }
          // The selection accent, not the group rules' surface step. This marks
          // an active target, and the group highlight underneath it already IS
          // selected-background -- a step off the surface would vanish into it.
          color: Color.menu.selectedText
        }

        // The caret turned on its side: a split above or below the tile under
        // the pointer, along the edge the window will take. It is the only mark
        // a split gets -- no fill behind it and no rules between the bands --
        // and its weight is the group rule's, the strip's main separator. It
        // lies on the tile's own edge rather than in a gap, since there is no
        // gap above or below a tile to sit in, and runs along the straight part
        // of that edge, short of the tile's rounded corners.
        Rectangle {
          id: splitBar
          readonly property real inset: card.innerRadius
          visible: root.dropSplitReady && (root.dropSplit === "u" || root.dropSplit === "d")
          x: root._snapPx((root.dropTile >= 0 ? root._cellX(root.dropTile) : 0)
            - (list.contentX - list.originX) + splitBar.inset)
          width: root._snapPx(Math.max(caret.width, card.cellW - splitBar.inset * 2))
          height: root._snapPx(card.ruleStroke)
          y: root.dropSplit === "d" ? parent.height - splitBar.height : 0
          radius: splitBar.height / 2
          color: Color.menu.selectedText
        }
      }

      // Where a carried workspace would land: the boundary between two groups,
      // or before the first or after the last.
      //
      // A group rule, lit. The tile caret above is sized to the row because it
      // marks a place among tiles; this marks a place among workspaces, which
      // the strip already draws as rules running the card's full height, so it
      // takes their box -- inside the card's border, as groupRules sits -- and
      // their stroke, and lies exactly over the rule at an interior boundary.
      // At either end there is no rule, and it is centred in the card's padding
      // instead.
      //
      // Wider than groupRules, which only spans the list: the two ends are in
      // the padding, outside it. Clamped into view like the tile caret, for a
      // boundary scrolled out of the viewport.
      Item {
        id: wsCaret
        x: groupRules.edgeLeft
        y: groupRules.y
        width: card.width - groupRules.edgeLeft - groupRules.edgeRight
        height: groupRules.height
        clip: true
        visible: root.wsDropReady

        Rectangle {
          width: root._snapPx(card.ruleStroke)
          height: parent.height
          radius: width / 2
          x: {
            var g = root.groups
            var j = root.wsDropSlot
            if (!root.wsDropReady || j < 0 || j > g.length) return -width
            var edge = j === 0 ? root._cellX(g[0].first) - card.leftPadding / 2
              : j === g.length ? root._cellX(g[j - 1].last) + card.cellW + card.rightPadding / 2
              : root._cellX(g[j].first) - (card.gap + card.groupGap) / 2
            var vx = list.x - wsCaret.x + edge - (list.contentX - list.originX) - width / 2
            return root._snapPx(Math.max(0, Math.min(wsCaret.width - width, vx)))
          }
          // The tile caret's colour: an active target, not a division.
          color: Color.menu.selectedText
        }
      }

      // Click a tile to focus that window; drag one onto another workspace's
      // group to move it there. Placed after the ListView so it sits above it;
      // the list is `interactive: false`, so nothing below competes for the
      // press. Geometry is copied from the list rather than anchored to it, so
      // `mouse.x` arrives already in list coordinates and the same _cellAt()
      // hit-test serves the press, the hover and the release alike.
      MouseArea {
        id: tiles
        x: list.x
        y: list.y
        width: list.width
        height: list.height
        acceptedButtons: Qt.LeftButton
        // A hand over the tiles, closing on one while it is being carried --
        // the pair every other draggable thing on the desktop uses.
        cursorShape: root.dragging ? Qt.ClosedHandCursor : Qt.PointingHandCursor
        // Moving the pointer over a cell makes it the highlight -- once it has
        // earned it, see _hoverAt; releasing SUPER then focuses it, same as
        // with the keyboard.
        hoverEnabled: true

        // The window tile under the press, by its address, if it is one that
        // can be dragged at all -- a workspace tile is a destination, never
        // cargo. "" means this press can only ever end up a click. An address
        // rather than an index, because a drop still landing can re-sort the
        // strip between the press and the drag -- see _landing.
        property string dragCandidate: ""
        property real pressX: 0
        property real pressY: 0

        // ListView content coordinates: the list scrolls, _cellAt does not.
        function lx(x) { return x + list.contentX - list.originX }

        onPressed: function (mouse) {
          // A press stops a glide, as it does on an interactive Flickable --
          // otherwise the strip carries on moving under a held button and the
          // tile released on is not the one pressed.
          list.cancelFlick()
          tiles.pressX = mouse.x
          tiles.pressY = mouse.y
          var i = root._cellAt(tiles.lx(mouse.x))
          tiles.dragCandidate =
            (i >= 0 && root.wins[i].kind === "window") ? root._addr(root.wins[i].address) : ""
        }

        onPositionChanged: function (mouse) {
          // For the hovered workspace's handle. The panel's coordinates are
          // the scene's: its content item sits at the origin.
          var sp = tiles.mapToItem(null, mouse.x, mouse.y)
          root._notePointer(sp.x, sp.y)
          if (!root.opened || root.wins.length < 2) return

          if (root.dragging) {
            root._dragTo(tiles.lx(mouse.x), mouse.x + list.x, mouse.y + list.y)
            return
          }

          if (tiles.dragCandidate !== "" && (mouse.buttons & Qt.LeftButton)) {
            // Qt's own threshold rather than a number of our own, so the strip
            // agrees with everything else on this desktop about where a click
            // stops being a click. 8px here.
            var dx = mouse.x - tiles.pressX
            var dy = mouse.y - tiles.pressY
            if (Math.sqrt(dx * dx + dy * dy) < Qt.styleHints.startDragDistance) return
            if (root._landing()) return
            var di = root._indexOfAddr(tiles.dragCandidate)
            if (di < 0) { tiles.dragCandidate = ""; return }
            root._dragStart(di)
            root._dragTo(tiles.lx(mouse.x), mouse.x + list.x, mouse.y + list.y)
            return
          }

          // Plain hover. Deliberately after the drag branches: the highlight
          // belongs to the tile in the hand for the whole of a drag, and must
          // not follow the pointer across the tiles it passes over. Nor after a
          // handle was used, where the highlight marks where you stay.
          if (root.splitSettling || root.stayPut) return
          var p = tiles.mapToItem(null, mouse.x, mouse.y)
          if (!root._hoverAt(p.x, p.y)) return
          var idx = root._cellAt(tiles.lx(mouse.x))
          if (idx < 0) return
          root.index = idx
        }

        // Released, not clicked, because a drag has to be able to end here
        // without also counting as a click on whatever it ended over -- a
        // MouseArea emits `clicked` on release however far the pointer
        // travelled in between.
        onReleased: function (mouse) {
          tiles.dragCandidate = ""
          if (root.dragging) { root._dragDrop(); return }
          var idx = root._cellAt(tiles.lx(mouse.x))
          if (idx < 0) return
          // A click is a choice, after a handle or not.
          root.stayPut = false
          root.index = idx
          root.commit()
        }

        // The grab can be taken away -- the surface unmapping under a held
        // button, for one. Nothing in the hand then, and nothing dropped.
        onCanceled: { tiles.dragCandidate = ""; root._dragCancel() }

        // Wheel scrolls the strip sideways when it overflows.
        //
        // The list is `interactive: false`, so contentX is ours to move and
        // nothing below competes for the event. With SUPER held it reaches the
        // surface at all only because hypr/window-switcher-bindings.lua
        // switches `SUPER + mouse_down` / `mouse_up` off while the strip is up
        // -- stock Omarchy binds those to "Scroll active workspace
        // forward/backward" (default/hypr/bindings/tiling.lua:80 in 4.5), and
        // Hyprland resolves a mouse bind before handing the event to a layer
        // surface, exactly as it does for the button. With those binds live
        // the wheel would change workspace out from under the strip instead of
        // scrolling it.
        //
        // A vertical wheel drives the horizontal axis, because a vertical wheel
        // is the only one most mice have. A real horizontal wheel or a
        // trackpad's sideways gesture arrives as angleDelta.x and is preferred
        // when it is non-zero.
        //
        // Kinetic, the way the supermenu's list scrolls. That list is an
        // interactive Flickable and the wheel goes through Flickable's own
        // wheelEvent, which does not move by the delta: it turns the delta and
        // the time since the last event into a velocity, averages the last three,
        // and flicks -- so a high-resolution wheel's stream of small events
        // glides instead of stepping. This used to move contentX by the raw
        // delta, an instant jump per event.
        //
        // Flickable's path cannot be used directly. It flicks horizontally only
        // on angleDelta.x (qquickflickable.cpp, wheelEvent, Qt 6.11.2), so a
        // vertical wheel over a horizontal list does nothing; and with
        // `interactive` true it would take the wheel before this could remap
        // it. So this reproduces its arithmetic and hands the result to the
        // public flick(), which runs the same deceleration timeline and does not
        // check `interactive`:
        //
        //  - At rest, the first event of a burst gets Qt's notional interval,
        //    120 / sqrt(2 * deceleration * notchDistance), so one detent on its
        //    own travels exactly notchDistance -- wheelScrollLines * 24, as
        //    Flickable's initialWheelFlickDistance is.
        //  - While moving, the real interval since the last event.
        //  - Velocity clamped to maximumFlickVelocity, averaged over the last
        //    three samples (QML_FLICK_SAMPLEBUFFER), restarted on a change of
        //    direction. flick() resets Flickable's own buffer on every call,
        //    which is why the samples are kept here. They are also dropped at
        //    rest, where Flickable keeps them; a burst starting cold should not
        //    inherit the speed of the last one.
        //
        // positionViewAtIndex() cancels a flick (it calls cancelFlick()) and so
        // does any direct write to contentX (it resets the timeline), so TAB
        // stepping and the drag auto-scroll still take over cleanly mid-glide.
        readonly property real wheelNotchDistance: Qt.styleHints.wheelScrollLines * 24
        property real wheelLastMs: 0
        property var wheelSamples: []

        onWheel: function (wheel) {
          if (list.contentWidth <= list.width) { wheel.accepted = false; return }
          var d = wheel.angleDelta.x !== 0 ? wheel.angleDelta.x : wheel.angleDelta.y
          if (d === 0) { wheel.accepted = false; return }
          wheel.accepted = true
          // Scrolling is activity: it should hold the strip open the same way
          // stepping or dragging does.
          idleTimer.restart()

          var now = Date.now()
          var elapsed = (now - tiles.wheelLastMs) / 1000
          tiles.wheelLastMs = now
          var samples = tiles.wheelSamples
          if (!list.moving) {
            elapsed = 120 / Math.sqrt(list.flickDeceleration * 2 * tiles.wheelNotchDistance)
            samples = []
          } else if (elapsed <= 0) {
            return // same millisecond as the last event: no interval to divide by
          }

          var vmax = list.maximumFlickVelocity
          var v = Math.max(-vmax, Math.min(vmax, d / elapsed))
          if (samples.length > 0 && (samples[samples.length - 1] < 0) !== (v < 0)) samples = []
          samples.push(v)
          if (samples.length > 3) samples.shift()
          tiles.wheelSamples = samples

          var sum = 0
          for (var i = 0; i < samples.length; i++) sum += samples[i]
          // Positive velocity moves content toward its start, as a positive
          // delta always has here (contentX - d).
          list.flick(sum / samples.length, 0)
        }
      }

      // Overflow scrims, same idiom as the SUPER+SPACE menu's scroll scrims
      // (Menu.qml) -- just rotated to this strip's horizontal axis instead of
      // the menu's vertical one. Strength tracks how much content is still
      // hidden past each edge rather than a fixed on/off, so it reads
      // correctly the instant the strip opens already scrolled (e.g.
      // currentIdx landed mid-list) with no animation to catch up.
      Rectangle {
        // Anchored to the CARD's inner edge, not the list's.
        //
        // scrimW already includes the card's padding -- that is what its own
        // definition is for, "so the fade starts right at the card edge, not
        // inset from it" -- so starting at list.x counted that padding twice:
        // the fade began one padding in and ended one padding short, leaving a
        // bare band of card background between the scrim and the border at each
        // end, with whatever the ListView clipped stranded in it. Measured at
        // this card size: card [0..3048], list [22..3026], scrimW 130, so the
        // right scrim stopped at 3026 and left 22px of flat background.
        //
        // INNER edge, though, not the card's outer one. Run it to x: 0 and the
        // scrim paints over the border and squares off the rounded corner --
        // the border is not above these, whatever the group rules' comment says
        // about z 100000. So it stops where the stroke begins, exactly as
        // groupRules does vertically, and carries the card's own radius so the
        // corner it now reaches into stays round. Rounding all four corners is
        // free: the two at the transparent end of the gradient cannot be seen.
        x: groupRules.edgeLeft
        radius: Math.max(0, Style.cornerRadius - groupRules.edgeLeft)
        // The rules run the CARD's height, not the row's, so a scrim sized to
        // the row leaves the top and bottom of a rule sticking out past the
        // fade -- a hairline hanging in space at the card edge with nothing
        // either side of it. Matched to groupRules exactly rather than to the
        // list, and these draw after it, so a rule under a scrim goes with it.
        y: groupRules.y
        height: groupRules.height
        width: card.scrimW
        visible: opacity > 0
        opacity: list.contentWidth > list.width
          ? Math.max(0, Math.min(1, (list.contentX - list.originX) / width))
          : 0
        gradient: Gradient {
          orientation: Gradient.Horizontal
          GradientStop { position: 0; color: Color.menu.background }
          GradientStop { position: 1; color: Util.alpha(Color.menu.background, 0) }
        }
      }

      Rectangle {
        x: card.width - groupRules.edgeRight - width
        radius: Math.max(0, Style.cornerRadius - groupRules.edgeRight)
        y: groupRules.y
        height: groupRules.height
        width: card.scrimW
        visible: opacity > 0
        opacity: list.contentWidth > list.width
          ? Math.max(0, Math.min(1, (list.originX + list.contentWidth - list.width - list.contentX) / width))
          : 0
        gradient: Gradient {
          orientation: Gradient.Horizontal
          GradientStop { position: 0; color: Util.alpha(Color.menu.background, 0) }
          GradientStop { position: 1; color: Color.menu.background }
        }
      }
    }

    // Workspace handles: one per group, floating a little below the card and
    // centred on the group's run of tiles. Press one and carry it along the row
    // to move that workspace -- see _wsDragDrop.
    //
    // Outside the card, so a handle takes no room from the tiles and the card
    // keeps its size and its place on screen. A plain pill of solid accent, no
    // border and nothing in it (2026-10-23, the user's call), the same at
    // rest, under the pointer and in the hand. The accent is macOS's blue in
    // these themes (#007AFF). It was the card's own chrome first, the menu's
    // background and border, with the selected fill while lit; then the accent
    // with a 3 x 2 grip of white dots, which went too.
    //
    // Clipped to the card's width and scrolled with the list, as the group
    // rules are: a handle belongs to its group, and goes past the card's edge
    // with it. None with a single group, which has nowhere to go.
    //
    // Only the hovered workspace's handle shows (2026-10-23, the user's call):
    // the group under the pointer while it is over the switcher -- the card,
    // the gap and the handle row, see _wsUnder -- and the one in the hand
    // while carried. See root.handleWsId. A SUPER+TAB is about windows, and a
    // row of blue under every group was noise; it was briefly the whole row,
    // shown while the pointer was over the switcher.
    Item {
      id: handles
      x: card.x
      y: card.y + card.height + card.handleGap
      width: card.width
      // Tall enough for each handle's reach under its pill. The clip takes
      // input with it -- Qt delivers nothing to a child outside a clipping
      // parent -- so a row only as tall as the pill would cut the reach off.
      height: card.handleH + card.handleReach
      clip: true
      visible: root.groups.length >= 2

      Repeater {
        model: root.groups

        delegate: BorderSurface {
          id: handle
          readonly property bool held: root.wsDragId === modelData.wsId
          width: card.handleW
          height: card.handleH
          // Centred on its group, or under the pointer while carried -- along
          // the row only, since the row is the order being changed.
          x: root._snapPx(handle.held
            ? Math.max(0, Math.min(handles.width - handle.width, root.wsDragX - handle.width / 2))
            : list.x + root._groupMid(modelData) - (list.contentX - list.originX) - handle.width / 2)
          radius: handle.height / 2
          color: Color.accent
          borderSpec: Border.none()

          // Faded in and out on the selection's root.animDuration, so moving
          // between groups crossfades their handles as moving between tiles
          // crossfades the highlight. Instant while the strip is closed, as
          // the selection is, so an open never starts with the last one's
          // fade-out. Not shown at 0, so a hidden handle takes no press: the
          // click-away under it does.
          //
          // On Easing.OutCubic -- Omarchy's own curve for a QML fade
          // (PopupCard.qml) -- not root.animCurve (2026-10-23, the user's
          // call). Hyprland's `default` puts the bulk of a change in the first
          // frame: at 120Hz a handle reached 73% opacity in one frame and 87%
          // in two, which read as no fade at all. The selection gets away with
          // it because it only steps the card's colour by a shade; a saturated
          // blue pill against the desktop does not. Doubling the duration was
          // tried first and changed nothing on screen -- 60% and 73% at 116ms,
          // and an offscreen qmltestrunner copy of this delegate jumped
          // 0 -> 77% on its first 60Hz tick -- so it was the curve. OutCubic
          // runs 37, 64, 82, 92, 98% by frame.
          opacity: root.handleWsId === modelData.wsId ? 1 : 0
          visible: handle.opacity > 0

          Behavior on opacity {
            enabled: root.opened
            NumberAnimation {
              duration: root.animDuration
              easing.type: Easing.OutCubic
            }
          }

          MouseArea {
            id: grip
            // The pill, and card.handleReach under it.
            width: parent.width
            height: parent.height + card.handleReach
            acceptedButtons: Qt.LeftButton
            hoverEnabled: true
            cursorShape: root.wsDragging ? Qt.ClosedHandCursor : Qt.OpenHandCursor

            // In card coordinates, not the handle's own: the handle moves
            // under the pointer once it is carried.
            property real pressX: 0
            property real pressY: 0

            onPressed: function (mouse) {
              list.cancelFlick()
              // Touching a handle at all, drag or not, gives up switching.
              root._stayPut()
              var p = grip.mapToItem(card, mouse.x, mouse.y)
              grip.pressX = p.x
              grip.pressY = p.y
            }

            onPositionChanged: function (mouse) {
              var sp = grip.mapToItem(null, mouse.x, mouse.y)
              root._notePointer(sp.x, sp.y)
              if (!root.opened || !(mouse.buttons & Qt.LeftButton)) return
              var p = grip.mapToItem(card, mouse.x, mouse.y)
              if (!root.wsDragging) {
                // The tiles' threshold, Qt's own.
                var dx = p.x - grip.pressX
                var dy = p.y - grip.pressY
                if (Math.sqrt(dx * dx + dy * dy) < Qt.styleHints.startDragDistance) return
                // Not while a drop lands: a re-arrange in flight renumbers
                // the groups, and the id taken here would name another one.
                if (root._landing()) return
                root._wsDragStart(modelData.wsId)
              }
              root._wsDragTo(p.x, p.y)
            }

            // A press that never became a drag does nothing: a handle is not a
            // button.
            onReleased: if (root.wsDragging) root._wsDragDrop()
            onCanceled: root._wsDragCancel()
          }
        }
      }
    }

    // The thing in the hand: a chip under the cursor carrying the window being
    // dragged. Sibling of the card rather than a child of it, so it can be over
    // the card's own border and outside its bounds -- a drag that leaves the
    // card has to stay visible, or letting go somewhere harmless looks like the
    // window was dropped into nothing.
    //
    // A reduced copy of the tile, not the tile itself. A ListView delegate
    // cannot leave its viewport, and taking the real item out of the model for
    // the length of a gesture is a much larger change than a drag ghost is
    // worth -- so the mark and the name are drawn again here, and the tile it
    // came from fades to a hole in the strip.
    BorderSurface {
      id: ghost

      // Guarded rather than read straight out of `wins`: this is bound while
      // the drag is being torn down too, and dragIndex is -1 by then.
      readonly property var win:
        (root.dragging && root.dragIndex >= 0 && root.dragIndex < root.wins.length)
          ? root.wins[root.dragIndex] : null

      visible: ghost.win !== null
      // Thinner over a split: the chip is centred on the pointer, and in the
      // top or bottom third of a 104px tile a 48px chip sits right over the
      // edge the split bar is drawn on.
      opacity: root.dropSplitReady ? 0.55 : 0.92

      Behavior on opacity {
        NumberAnimation {
          duration: root.animDuration
          easing.type: Easing.BezierSpline
          easing.bezierCurve: root.animCurve
        }
      }

      // The same radius a SUPER+SPACE menu row draws with -- bound to the same
      // token rather than copied as a number. `Menu.qml:1222` is
      // `root.cornerRadius` and `Menu.qml:98` defines that as
      // `Style.cornerRadius`, which is `decoration:rounding`, 18 here.
      //
      // The proportions line up as well as the number does: measured 48px tall
      // against a menu row's 54 (`baseRowHeight`, `Menu.qml:102`). So the chip,
      // the tiles and the card all round alike, and a change to the
      // compositor's rounding carries every one of them.
      radius: Style.cornerRadius
      color: Color.menu.selectedBackground
      borderSpec: card.selectedBorderSpec
      padding: Style.spacing.rowPaddingX

      width: ghost.contentLeftInset + ghost.contentRightInset + ghostRow.width
      height: ghost.contentTopInset + ghost.contentBottomInset + ghostRow.height
      // Centred on the pointer. dragX/dragY are card coordinates, which is what
      // the drag handler has to work in anyway -- the card is the only thing
      // either of them is measured against.
      x: card.x + root.dragX - ghost.width / 2
      y: card.y + root.dragY - ghost.height / 2

      Row {
        id: ghostRow
        x: ghost.contentLeftInset
        y: ghost.contentTopInset
        spacing: Style.spacing.sm

        // Same three-way mark as the tile -- drop-in svg recoloured, vendor
        // icon as-is, Nerd Font glyph otherwise -- and keyed the same way, off
        // the cached index rather than off Image.status. That is not a detail:
        // binding item structure to an Image's status is what aborted the shell
        // four times over, see iconFor() above.
        Item {
          id: ghostMark
          width: card.iconSize
          height: card.iconSize
          anchors.verticalCenter: parent.verticalCenter

          readonly property string url: ghost.win ? root.iconFor(ghost.win.cls) : ""

          Image {
            anchors.centerIn: parent
            width: card.iconDrawn
            height: width
            source: ghostMark.url
            sourceSize.width: Math.ceil(card.iconDrawn * Screen.devicePixelRatio)
            sourceSize.height: Math.ceil(card.iconDrawn * Screen.devicePixelRatio)
            fillMode: Image.PreserveAspectFit
            asynchronous: true
            visible: ghostMark.url.length > 0
          }

          Text {
            anchors.centerIn: parent
            visible: ghostMark.url.length === 0
            text: ghost.win ? root.glyphFor(ghost.win.cls) : ""
            textFormat: Text.PlainText
            font.family: Style.font.menuFamily
            font.pixelSize: card.iconSize
            color: Color.menu.selectedText
          }
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          // The name only. The title line the tile carries is the one thing
          // that would make this chip wide enough to hide the group it is being
          // dropped on.
          text: ghost.win
            ? (root.nameFor(ghost.win.cls) || root.sanitizeTitle(ghost.win.title))
            : ""
          textFormat: Text.PlainText
          font.family: Style.font.menuFamily
          // The tile's own name size.
          font.pixelSize: Style.font.title
          font.weight: Font.Medium
          // The tile's own name colour, which selection no longer changes.
          color: Color.menu.text
        }
      }
    }
  }

  // ── Pointer summon: the four screen corners ────────────────────────────────
  //
  // One one-pixel layer surface per corner of the output, mapped for the whole
  // session. Crossing into one opens the strip, with no key held: throw the
  // pointer into a corner, then click the window you want. There is no polling
  // anywhere in this -- the compositor sends one wl_pointer.enter when the
  // cursor crosses in, over the same event path every window already uses, and
  // nothing runs in between.
  //
  // This was the whole left EDGE first, and four pixels is that trigger with
  // the accidents taken out. An edge is crossed by every gesture that
  // overshoots something near it -- a window's left side, a scrollbar, a tab
  // strip -- so it opened the switcher over work aimed somewhere else. A corner
  // is a place the pointer only reaches on purpose, and it is no harder to hit,
  // because the clamp that makes one pixel catchable works in both axes there.
  //
  // What it costs, measured on an 8000Hz mouse while this was a full-height
  // edge. The numbers are an upper bound on four single pixels:
  //
  //  - Cursor PARKED on the trigger for 32s: ~0 motion events. A high polling
  //    rate is a rate of reports while the mouse MOVES; a still mouse sends
  //    nothing, so an idle pointer resting in a corner is free.
  //  - Cursor SLIDING along it: ~500 events/s, and under 10ms of client CPU
  //    across ~2500 of them -- under 4us each. Even at a full 8000/s that is a
  //    few percent of one core, and only while the pointer is physically on it.
  //
  // The cost that is real, and is the whole price of the feature: these
  // surfaces take pointer focus over one logical pixel each, so a click in the
  // very corner of the screen no longer reaches what is behind. With gaps_out
  // at 24 and a 3px border the nearest window corner is at 27, 27 (12, 12 on
  // stock Omarchy), so what is behind is the wallpaper -- and _cornerBlocked()
  // covers the one case, a fullscreen window, where it is not.
  //
  // exclusionMode is Ignore because an exclusive zone here would reserve the
  // pixel and shove every window on the output across. Verified while this was
  // an edge: with the surface mapped, windows stayed at x = 26, gaps_out plus
  // the 2px border of the day.
  //
  // Their own namespace, deliberately not the HUD's. The layer rules in
  // hypr/window-switcher-looknfeel.lua match ^omarchy-window-switcher-hud$
  // exactly, so the map fade (and blur, if enabled) apply to the card and skip
  // these -- which is what you want for four invisible pixels that are mapped
  // for the whole session.
  //
  // One delegate rather than four near-identical blocks: the only thing that
  // differs between corners is which pair of edges it anchors to.
  //
  // Bound to a real screen, one set per output, the same way Omarchy's own bar
  // is (Bar.qml: Variants over Quickshell.screens, screen: modelData). These
  // used to name no screen, which only works until the output goes away: a
  // modeset that drops the link -- a scale change on a TV behind a USB-C->HDMI
  // adapter does -- leaves Hyprland with nothing but its FALLBACK output for a
  // few seconds. Unbound surfaces were recreated there ("Layershell screen does
  // not correspond to a real screen. Letting the compositor pick."), died with
  // FALLBACK when the real output came back, and nothing ever mapped them
  // again, so the corners stayed dead until a shell restart. The HUD itself
  // does not need this: it is mapped per open, so it lands on whatever output
  // exists at the time. Bound here, Variants drops the delegate with the output
  // and builds a fresh one when the output returns.
  Variants {
    model: Quickshell.screens

    Scope {
      id: cornerOutput
      required property var modelData

      Variants {
        model: [
          { atLeft: true,  atTop: true  },
          { atLeft: false, atTop: true  },
          { atLeft: true,  atTop: false },
          { atLeft: false, atTop: false }
        ]

        PanelWindow {
          required property var modelData

          screen: cornerOutput.modelData
          anchors {
            left: modelData.atLeft
            right: !modelData.atLeft
            top: modelData.atTop
            bottom: !modelData.atTop
          }
          implicitWidth: root.cornerSize
          implicitHeight: root.cornerSize
          color: "transparent"
          WlrLayershell.namespace: "omarchy-window-switcher-corner"
          WlrLayershell.layer: WlrLayer.Top
          WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
          exclusionMode: ExclusionMode.Ignore

          // No mask, deliberately. The HUD needs one because it is full-screen
          // and must give four pixels back; here the surface IS the hot area,
          // so the default input region -- the whole surface -- is already
          // exactly right. An empty Region would be worse than none: that is
          // click-through, and receives nothing at all.

          // Mapped for the whole session rather than tied to `opened`, and that
          // is load-bearing. A surface that unmaps and remaps gets a fresh
          // `entered` the moment it comes back under a stationary cursor -- so
          // hiding these while the HUD is up would reopen the HUD the instant
          // it was dismissed, forever. Staying mapped, with the HUD's own input
          // region cut away from these four pixels, means `entered` fires once
          // per real crossing and never otherwise.
          MouseArea {
            id: cornerHot
            anchors.fill: parent
            hoverEnabled: true
            // The right button is taken only so it is never left unhandled --
            // a right-click here does nothing, as it does anywhere on the strip.
            //
            // Left unaccepted, a right press makes Qt synthesize a
            // QContextMenuEvent at the press position, and on a 1px surface
            // that position is (0,0). Qt 6.12's delivery agent reads a null
            // position as "opened from the keyboard" and maps the active focus
            // item to find one -- unchecked, and this surface never has keyboard
            // focus, so the item is null and the whole shell segfaults
            // (QQuickDeliveryAgentPrivate::contextMenuTargets ->
            // QQuickItem::mapToScene on nullptr; seen 2026-11-12 on a
            // right-click at the top-left pixel). Qt skips that synthesis when
            // a MouseArea holds the press, which is all this line is for.
            acceptedButtons: Qt.LeftButton | Qt.RightButton

            onEntered: {
              if (root.opened) return       // already up; the HUD owns the screen
              if (root._cornerBlocked()) return
              root.open('{"action":"show"}')
            }

            // Click-away for the one pixel the HUD's mask gives up here.
            // Without it the screen corners would be the only places where
            // clicking beside the card did not dismiss it.
            onClicked: function (mouse) {
              if (mouse.button !== Qt.LeftButton) return
              if (root.opened) root.dismiss()
            }
          }
        }
      }
    }
  }
}
