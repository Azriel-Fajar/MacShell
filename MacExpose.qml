import QtQuick
import QtQuick.Layouts
import QtQuick.Effects
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland

// macOS Mission Control style workspace & window spread for MacShell.
//   qs -c MacShell ipc call expose toggle
//   qs -c MacShell ipc call expose open
//   qs -c MacShell ipc call expose close
Scope {
    id: root
    required property var hub

    property bool active: false
    property real animProgress: 0.0
    property real launchProgress: 0.0
    property int launchingIndex: -1
    property int launchingWsIndex: -1
    readonly property bool keepLive: active || animProgress > 0.005 || launchingIndex >= 0 || launchingWsIndex >= 0

    property var windows: []
    property var workspaceGroups: []
    property var createdEmptyWorkspaces: []
    property int activeWorkspaceId: 1
    property int viewedWorkspaceId: 1
    property int selectedIndex: 0
    property string filterText: ""
    property string targetMonitor: ""
    property string previousFocusAddress: ""
    property var pendingAction: null

    // Drag-and-drop state (window card -> top Spaces Bar desktop thumbnail)
    property var draggingWin: null
    property real dragX: 0
    property real dragY: 0
    property int dragHoverWsId: -1

    readonly property string wallpaperSource: {
        var m = root.hub ? root.hub.wallpaperMap : null;
        if (!m) return "";
        var monKey = root.targetMonitor ? ("wallpaper.monitors." + root.targetMonitor) : "";
        var p = (monKey && m[monKey]) || m["wallpaper.default"] || m["wallpaper.last"] || "";
        if (!p) return "";
        return p.indexOf("://") >= 0 ? p : ("file://" + p);
    }

    Timer {
        id: wsAnimRestoreTimer
        interval: 220
        onTriggered: {
            Quickshell.execDetached(["hyprctl", "eval", "hl.animation({ leaf = 'workspaces', enabled = true, speed = 4.2, bezier = 'wsSlide', style = 'slide' })"]);
        }
    }

    Timer {
        id: focusTimer
        interval: 35
        onTriggered: {
            var act = root.pendingAction;
            root.pendingAction = null;
            if (!act) return;
            var restoreCmd = root.parked ? "f=$HOME/.config/hypr/scripts/winctl.sh; ws=$(hyprctl activeworkspace -j | jq .id); [ -x \"$f\" ] && [ -f \"${XDG_RUNTIME_DIR:-/tmp}/hypr-winctl/desk-$ws\" ] && \"$f\" desk up >/dev/null 2>&1; " : "";
            root.parked = false;
            var noSlide = "hl.animation({ leaf = 'workspaces', enabled = false }); ";
            if (act.type === "window") {
                var win = act.win;
                var addr = "0x" + win.address;
                if (win.isMinimized) {
                    Quickshell.execDetached(["sh", "-c",
                        restoreCmd + "hyprctl eval \"hl.dispatch(hl.dsp.window.move({ workspace = '$(hyprctl activeworkspace -j | jq .id)', window = 'address:"
                        + addr + "' })); hl.dispatch(hl.dsp.focus({ window = 'address:" + addr
                        + "' })); hl.dispatch(hl.dsp.window.alter_zorder({ mode = 'top' }))\""
                    ]);
                } else {
                    var crossWs = win.workspaceId > 0 && win.workspaceId !== root.activeWorkspaceId;
                    var wsPart = win.workspaceId > 0 ? ("hl.dispatch(hl.dsp.focus({ workspace = '" + win.workspaceId + "' })); ") : "";
                    var prefix = crossWs ? noSlide : "";
                    if (crossWs) wsAnimRestoreTimer.restart();
                    Quickshell.execDetached(["sh", "-c",
                        restoreCmd + "exec hyprctl eval \"" + prefix + wsPart + "hl.dispatch(hl.dsp.focus({ window = 'address:" + addr + "' })); hl.dispatch(hl.dsp.window.alter_zorder({ mode = 'top' }))\""
                    ]);
                }
            } else if (act.type === "workspace") {
                var sameWs = act.wsId === root.activeWorkspaceId;
                var wsPrefix = sameWs ? "" : noSlide;
                if (!sameWs) wsAnimRestoreTimer.restart();
                Quickshell.execDetached(["sh", "-c",
                    restoreCmd + "exec hyprctl eval \"" + wsPrefix + "hl.dispatch(hl.dsp.focus({ workspace = '" + act.wsId + "' }))\""
                ]);
            } else if (act.type === "empty") {
                wsAnimRestoreTimer.restart();
                Quickshell.execDetached(["sh", "-c",
                    restoreCmd + "exec hyprctl eval \"" + noSlide + "hl.dispatch(hl.dsp.focus({ workspace = 'empty' }))\""
                ]);
            }
        }
    }

    readonly property string runtimeFlagPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/hypr-winctl/expose"

    function setRuntimeFlag(on) {
        if (on) {
            Quickshell.execDetached(["sh", "-c", "mkdir -p \"$(dirname '" + runtimeFlagPath + "')\" && touch '" + runtimeFlagPath + "'"]);
        } else {
            Quickshell.execDetached(["rm", "-f", runtimeFlagPath]);
        }
    }

    // Park/unpark the workspace's windows instantly: Hyprland's own window fade/popin would
    // otherwise play underneath the Mission Control card and break the shrink/grow illusion.
    readonly property string animOff: "hyprctl eval \"hl.animation({ leaf = 'windows', enabled = false }); hl.animation({ leaf = 'windowsOut', enabled = false }); hl.animation({ leaf = 'fadeIn', enabled = false }); hl.animation({ leaf = 'fadeOut', enabled = false })\" >/dev/null 2>&1; "
    readonly property string animOn: "; sleep 0.3; hyprctl eval \"hl.animation({ leaf = 'windows', enabled = true, speed = 5, bezier = 'overshot', style = 'popin 80%' }); hl.animation({ leaf = 'windowsOut', enabled = true, speed = 4, bezier = 'glass', style = 'popin 80%' }); hl.animation({ leaf = 'fadeIn', enabled = true, speed = 4, bezier = 'glass' }); hl.animation({ leaf = 'fadeOut', enabled = true, speed = 4, bezier = 'glass' })\" >/dev/null 2>&1"

    NumberAnimation {
        id: openAnim
        target: root
        property: "animProgress"
        to: 1.0
        duration: 280
        easing.type: Easing.OutCubic
    }

    NumberAnimation {
        id: closeAnim
        target: root
        property: "animProgress"
        to: 0.0
        duration: 210
        easing.type: Easing.InOutCubic
        onFinished: {
            if (!root.active && root.launchingIndex < 0 && root.launchingWsIndex < 0) {
                var cmd = root.parked ? (animOff + "f=$HOME/.config/hypr/scripts/winctl.sh; ws=$(hyprctl activeworkspace -j | jq .id); [ -x \"$f\" ] && [ -f \"${XDG_RUNTIME_DIR:-/tmp}/hypr-winctl/desk-$ws\" ] && \"$f\" desk up >/dev/null 2>&1") : "true";
                root.parked = false;
                if (root.previousFocusAddress !== "") {
                    var addr = "0x" + root.previousFocusAddress;
                    cmd += "; hyprctl eval \"hl.dispatch(hl.dsp.focus({ window = 'address:" + addr + "' })); hl.dispatch(hl.dsp.window.alter_zorder({ mode = 'top' }))\" >/dev/null 2>&1";
                }
                Quickshell.execDetached(["sh", "-c", cmd + animOn]);
            }
        }
    }

    NumberAnimation {
        id: launchAnim
        target: root
        property: "launchProgress"
        from: 0.0
        to: 1.0
        duration: 260
        easing.type: Easing.OutQuart
        onFinished: {
            root.animProgress = 0.0;
            root.launchProgress = 0.0;
            root.launchingIndex = -1;
            root.launchingWsIndex = -1;
        }
    }

    IpcHandler {
        target: "expose"
        function toggle(): void {
            if (root.active) root.close();
            else root.open();
        }
        function open(): void { root.open(); }
        function close(): void { root.close(); }
    }

    property string originShot: ""
    property bool shotPending: false
    property bool parked: false          // the workspace's windows are currently parked by us (desk down done)
    property bool layerDone: false
    property int shotSeq: 0

    function open() {
        if (active) return;
        filterText = "";
        selectedIndex = 0;
        launchingIndex = -1;
        launchingWsIndex = -1;
        draggingWin = null;
        dragHoverWsId = -1;
        launchAnim.stop();
        launchProgress = 0.0;
        var fm = Hyprland.focusedMonitor;
        targetMonitor = fm ? fm.name : "";
        activeWorkspaceId = (Hyprland.focusedWorkspace ? Number(Hyprland.focusedWorkspace.id) : 1);
        viewedWorkspaceId = activeWorkspaceId;
        if (root.hub && root.hub.refreshWallpaper) root.hub.refreshWallpaper();
        Hyprland.refreshToplevels();
        Hyprland.refreshMonitors();
        Hyprland.refreshWorkspaces();
        refreshWindows();
        previousFocusAddress = "";
        for (var i = 0; i < windows.length; i++) {
            if (!windows[i].isMinimized && windows[i].workspaceId === activeWorkspaceId) {
                previousFocusAddress = windows[i].address;
                break;
            }
        }
        // Snapshot the focused window first: its live capture is not available until it is parked, and
        // the origin card must already show the window in the very first painted frame.
        originShot = "";
        var ow = null;
        for (var oi = 0; oi < windows.length; oi++) {
            if (windows[oi].address === previousFocusAddress) { ow = windows[oi]; break; }
        }
        if (ow) {
            var dir = Quickshell.env("XDG_RUNTIME_DIR") || "/tmp";
            var path = dir + "/macexpose-origin-" + (++shotSeq) + ".ppm";
            var geom = Math.round(ow.winX) + "," + Math.round(ow.winY) + " " + Math.round(ow.winW) + "x" + Math.round(ow.winH);
            shotPending = true;
            originShotProc.shotPath = path;
            originShotProc.command = ["sh", "-c", "rm -f \"$2\"/macexpose-origin-*.ppm; exec grim -t ppm -g \"$1\" \"$3\"", "sh", geom, dir, path];
            originShotProc.running = true;
        }
        finishOpen();
    }

    Process {
        id: originShotProc
        property string shotPath: ""
        onExited: (code, status) => {
            root.originShot = code === 0 ? ("file://" + shotPath) : "";
            root.shotPending = false;
            if (root.layerDone) root.beginOpen();
        }
    }

    // The panel needs a moment to be mapped by the compositor: start animating once it is.
    Process {
        id: layerWatch
        command: ["sh", "-c", "for i in $(seq 1 80); do hyprctl layers | grep -q macexpose && exit 0; sleep 0.01; done; exit 1"]
        onExited: { root.layerDone = true; if (!root.shotPending) root.beginOpen(); }
    }

    function finishOpen() {
        active = true;
        setRuntimeFlag(true);
        closeAnim.stop();
        openAnim.stop();
        animProgress = 0.0;
        openPending = true;
        layerDone = false;
        openFallback.restart();
        layerWatch.running = true;
    }

    property bool openPending: false
    function beginOpen() {
        if (!openPending || !active) return;
        openPending = false;
        openFallback.stop();
        parkTimer.restart();
        openAnim.from = 0.0;
        openAnim.restart();
    }
    Timer { id: openFallback; interval: 450; onTriggered: root.beginOpen() }

    Timer {
        id: parkTimer
        interval: 30
        onTriggered: {
            if (root.active) {
                root.parked = true;
                Quickshell.execDetached(["sh", "-c", animOff + "f=$HOME/.config/hypr/scripts/winctl.sh; [ -x \"$f\" ] && \"$f\" desk down" + animOn]);
            }
        }
    }

    function close() {
        if (!active) return;
        parkTimer.stop();
        openFallback.stop();
        openPending = false;
        active = false;
        filterText = "";
        draggingWin = null;
        dragHoverWsId = -1;
        setRuntimeFlag(false);
        openAnim.stop();
        if (launchingIndex >= 0 || launchingWsIndex >= 0) {
            launchAnim.restart();
        } else {
            closeAnim.from = animProgress;
            closeAnim.restart();
        }
    }

    function lookupApp(appId) {
        if (!appId) return null;
        var e = DesktopEntries.byId(appId);
        if (!e && DesktopEntries.heuristicLookup) e = DesktopEntries.heuristicLookup(appId);
        return e;
    }

    function iconSrc(appId) {
        var e = lookupApp(appId);
        var icon = e && e.icon ? e.icon : "";
        if (!icon) return Quickshell.iconPath("application-x-executable");
        if (icon.charAt(0) === "/") return "file://" + icon;
        return Quickshell.iconPath(icon, "application-x-executable");
    }

    function appDisplayName(appId, title) {
        var e = lookupApp(appId);
        if (e && e.name) return e.name;
        if (appId && appId.length > 0) return appId;
        return title || "Window";
    }

    function hash01(str, salt) {
        var h = 2166136261 ^ (salt || 0);
        for (var i = 0; i < str.length; i++) {
            h ^= str.charCodeAt(i);
            h = Math.imul(h, 16777619);
        }
        return ((h >>> 0) % 10000) / 10000.0;
    }

    function rebuildWorkspaceGroups(list) {
        var wsMap = {};
        var curWsId = activeWorkspaceId;

        for (var i = 0; i < list.length; i++) {
            var item = list[i];
            var gKey = item.isMinimized ? "minimized" : String(item.workspaceId);
            if (!wsMap[gKey]) {
                wsMap[gKey] = {
                    key: gKey,
                    workspaceId: item.isMinimized ? 0 : item.workspaceId,
                    label: item.isMinimized ? "Minimized" : ("Desktop " + item.workspaceId),
                    isMinimized: item.isMinimized,
                    isActive: !item.isMinimized && item.workspaceId === curWsId,
                    windows: []
                };
            }
            wsMap[gKey].windows.push(item);
        }

        // Always include the current active workspace
        if (!wsMap[String(curWsId)]) {
            wsMap[String(curWsId)] = {
                key: String(curWsId),
                workspaceId: curWsId,
                label: "Desktop " + curWsId,
                isMinimized: false,
                isActive: true,
                windows: []
            };
        }

        // Include any user-created empty desktops (+)
        for (var j = 0; j < createdEmptyWorkspaces.length; j++) {
            var eId = createdEmptyWorkspaces[j];
            if (!wsMap[String(eId)]) {
                wsMap[String(eId)] = {
                    key: String(eId),
                    workspaceId: eId,
                    label: "Desktop " + eId,
                    isMinimized: false,
                    isActive: eId === curWsId,
                    windows: []
                };
            }
        }

        var groups = [];
        for (var k in wsMap) groups.push(wsMap[k]);
        groups.sort(function(a, b) {
            if (a.isMinimized !== b.isMinimized) return a.isMinimized ? 1 : -1;
            return a.workspaceId - b.workspaceId;
        });
        workspaceGroups = groups;
    }

    function refreshWindows() {
        var ts = Hyprland.toplevels.values;
        var list = [];
        var curWsId = Hyprland.focusedWorkspace ? Number(Hyprland.focusedWorkspace.id) : activeWorkspaceId;
        activeWorkspaceId = curWsId;

        for (var i = 0; i < ts.length; i++) {
            var t = ts[i];
            var ipc = t.lastIpcObject;
            if (!ipc) continue;
            if (ipc.mapped === false) continue;
            var wsName = ipc.workspace ? String(ipc.workspace.name || "") : "";
            var wsId = ipc.workspace ? Number(ipc.workspace.id) : 0;
            if (wsName.indexOf("special:desk") === 0) {
                var parsedWs = parseInt(wsName.substring(12), 10);
                if (!isNaN(parsedWs) && parsedWs > 0) wsId = parsedWs;
                else continue;
            }

            var cls = String(ipc["class"] || ipc.initialClass || "");
            var ttl = String(ipc.title || t.title || cls || "Untitled");
            var addr = String(t.address || ipc.address || "").replace(/^0x/, "");
            if (!addr) continue;

            var ww = (ipc.size && ipc.size.length >= 2 && ipc.size[0] > 0) ? Number(ipc.size[0]) : 1280;
            var wh = (ipc.size && ipc.size.length >= 2 && ipc.size[1] > 0) ? Number(ipc.size[1]) : 800;
            var wx = (ipc.at && ipc.at.length >= 2) ? Number(ipc.at[0]) : 0;
            var wy = (ipc.at && ipc.at.length >= 2) ? Number(ipc.at[1]) : 0;

            list.push({
                address: addr,
                appClass: cls,
                appName: appDisplayName(cls, ttl),
                title: ttl,
                workspaceId: wsId,
                workspaceName: wsName,
                isMinimized: wsName === "special:minimized",
                focusHistoryID: Number(ipc.focusHistoryID !== undefined ? ipc.focusHistoryID : 999),
                winX: wx,
                winY: wy,
                winW: ww,
                winH: wh,
                jx: hash01(addr, 17),
                jy: hash01(addr, 53),
                jScale: 0.90 + hash01(addr, 97) * 0.18,
                icon: iconSrc(cls)
            });
        }

        list.sort(function(a, b) {
            return a.focusHistoryID - b.focusHistoryID;
        });
        windows = list;
        rebuildWorkspaceGroups(list);

        if (selectedIndex >= filteredWindows.length) {
            selectedIndex = Math.max(0, filteredWindows.length - 1);
        }
    }

    // Main spread shows all open applications across all workspaces (plus minimized)
    readonly property var filteredWindows: {
        var q = filterText.trim().toLowerCase();
        if (!q) return windows;
        var out = [];
        for (var i = 0; i < windows.length; i++) {
            var w = windows[i];
            if (w.appName.toLowerCase().indexOf(q) >= 0
                || w.title.toLowerCase().indexOf(q) >= 0
                || w.appClass.toLowerCase().indexOf(q) >= 0) {
                out.push(w);
            }
        }
        return out;
    }

    function addEmptyWorkspace() {
        var used = {};
        for (var i = 0; i < workspaceGroups.length; i++) {
            if (!workspaceGroups[i].isMinimized) used[workspaceGroups[i].workspaceId] = true;
        }
        var nextId = 1;
        while (used[nextId]) nextId++;
        var nextEmpty = createdEmptyWorkspaces.slice();
        nextEmpty.push(nextId);
        createdEmptyWorkspaces = nextEmpty;
        rebuildWorkspaceGroups(windows);
    }

    function deleteWorkspace(wsId) {
        var fallbackId = -1;
        for (var i = 0; i < workspaceGroups.length; i++) {
            var g = workspaceGroups[i];
            if (!g.isMinimized && g.workspaceId !== wsId) {
                fallbackId = g.workspaceId;
                break;
            }
        }
        if (fallbackId < 0) return;

        // Move any windows on wsId to fallbackId
        var nextList = [];
        for (var j = 0; j < windows.length; j++) {
            var w = windows[j];
            if (!w.isMinimized && w.workspaceId === wsId) {
                var targetSpec = (fallbackId === activeWorkspaceId)
                    ? ("special:desk" + activeWorkspaceId)
                    : String(fallbackId);
                Quickshell.execDetached(["hyprctl", "dispatch", "movetoworkspacesilent", targetSpec + ",address:0x" + w.address]);
                var copy = Object.assign({}, w);
                copy.workspaceId = fallbackId;
                nextList.push(copy);
            } else {
                nextList.push(w);
            }
        }
        windows = nextList;

        var nextEmpty = [];
        for (var k = 0; k < createdEmptyWorkspaces.length; k++) {
            if (createdEmptyWorkspaces[k] !== wsId) nextEmpty.push(createdEmptyWorkspaces[k]);
        }
        createdEmptyWorkspaces = nextEmpty;

        if (viewedWorkspaceId === wsId) viewedWorkspaceId = fallbackId;
        rebuildWorkspaceGroups(windows);
    }

    function moveWindowToWorkspace(win, targetWsId) {
        if (!win || targetWsId <= 0) return;
        if (!win.isMinimized && win.workspaceId === targetWsId) return;

        // If moving into the currently active workspace while Mission Control is open,
        // park it in special:desk<activeWorkspaceId> so the blurred wallpaper remains clean
        var targetSpec = (targetWsId === activeWorkspaceId)
            ? ("special:desk" + activeWorkspaceId)
            : String(targetWsId);

        Quickshell.execDetached(["hyprctl", "dispatch", "movetoworkspacesilent", targetSpec + ",address:0x" + win.address]);

        var nextList = [];
        for (var i = 0; i < windows.length; i++) {
            var w = windows[i];
            if (w.address === win.address) {
                var copy = Object.assign({}, w);
                copy.workspaceId = targetWsId;
                copy.isMinimized = false;
                nextList.push(copy);
            } else {
                nextList.push(w);
            }
        }
        windows = nextList;
        rebuildWorkspaceGroups(windows);
        if (selectedIndex >= filteredWindows.length) {
            selectedIndex = Math.max(0, filteredWindows.length - 1);
        }
    }

    function focusWindow(win, idx) {
        if (!win) return;
        launchingIndex = (idx !== undefined) ? idx : root.selectedIndex;
        launchingWsIndex = -1;
        pendingAction = { type: "window", win: win };
        close();
        focusTimer.interval = 35;
        focusTimer.restart();
    }

    function focusWorkspace(wsId, wsIdx) {
        if (wsId <= 0) {
            viewedWorkspaceId = 0;
            selectedIndex = 0;
            return;
        }
        launchingWsIndex = (wsIdx !== undefined) ? wsIdx : 0;
        launchingIndex = -1;
        pendingAction = { type: "workspace", wsId: wsId };
        close();
        focusTimer.interval = 35;
        focusTimer.restart();
    }

    function closeWindow(win) {
        if (!win) return;
        var addr = "address:0x" + win.address;
        Quickshell.execDetached(["hyprctl", "dispatch", "hl.dsp.window.close({ window = '" + addr + "' })"]);
        var next = [];
        for (var i = 0; i < windows.length; i++) {
            if (windows[i].address !== win.address) next.push(windows[i]);
        }
        windows = next;
        rebuildWorkspaceGroups(windows);
        if (selectedIndex >= filteredWindows.length) {
            selectedIndex = Math.max(0, filteredWindows.length - 1);
        }
    }

    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (!root.active) return;
            var n = event.name;
            // Ignore movewindow so parking windows to special:desk doesn't rebuild Repeater mid-animation
            if (n === "openwindow" || n === "closewindow" || n === "windowtitle") {
                syncTimer.restart();
            }
        }
    }
    Timer {
        id: syncTimer
        interval: 80
        onTriggered: {
            if (root.active) {
                Hyprland.refreshToplevels();
                root.refreshWindows();
            }
        }
    }

    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: panel
            required property var modelData
            screen: modelData

            readonly property bool isTarget: root.targetMonitor === ""
                ? (modelData === Quickshell.screens[0])
                : (modelData.name === root.targetMonitor)

            visible: isTarget && (root.active || root.animProgress > 0.005 || root.launchingIndex >= 0 || root.launchingWsIndex >= 0)

            anchors { left: true; right: true; top: true; bottom: true }
            color: "transparent"
            exclusionMode: ExclusionMode.Ignore
            WlrLayershell.namespace: "macexpose"
            WlrLayershell.layer: WlrLayer.Overlay
            WlrLayershell.keyboardFocus: (isTarget && root.active) ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

            // Organic macOS Mission Control packing for the viewed desktop's windows
            readonly property var layoutBoxes: {
                var list = root.filteredWindows;
                var n = list.length;
                if (n === 0 || gridArea.width <= 10 || gridArea.height <= 10) return [];

                var areaW = gridArea.width;
                var areaH = gridArea.height;
                var gap = 32;
                var labelReserve = 42;

                var base = [];
                for (var i = 0; i < n; i++) {
                    var w = list[i];
                    var ar = Math.max(0.45, Math.min(2.4, w.winW / Math.max(1, w.winH)));
                    var realDiag = Math.sqrt(w.winW * w.winW + w.winH * w.winH);
                    var normDiag = Math.max(520, Math.min(1350, realDiag)) * w.jScale;
                    var bw = normDiag * Math.sqrt(ar) * 0.45;
                    var bh = bw / ar;
                    base.push({ bw: bw, bh: bh, win: w, idx: i });
                }

                var packedOrder = base.slice();
                if (n > 2 && root.filterText === "") {
                    packedOrder.sort(function(a, b) {
                        return (a.win.jx + a.win.jy) - (b.win.jx + b.win.jy);
                    });
                }

                function tryPack(scale) {
                    var rows = [];
                    var curRow = [];
                    var curW = 0;
                    var curMaxH = 0;

                    for (var i = 0; i < packedOrder.length; i++) {
                        var item = packedOrder[i];
                        var iw = item.bw * scale;
                        var ih = item.bh * scale + labelReserve;
                        if (iw > areaW * 0.88) {
                            var clampS = (areaW * 0.88) / Math.max(1, item.bw);
                            iw = item.bw * clampS;
                            ih = item.bh * clampS + labelReserve;
                        }
                        var addW = curRow.length > 0 ? (gap + iw) : iw;
                        if (curRow.length > 0 && curW + addW > areaW) {
                            rows.push({ items: curRow, w: curW, h: curMaxH });
                            curRow = [{ item: item, w: iw, h: ih }];
                            curW = iw;
                            curMaxH = ih;
                        } else {
                            curRow.push({ item: item, w: iw, h: ih });
                            curW += addW;
                            if (ih > curMaxH) curMaxH = ih;
                        }
                    }
                    if (curRow.length > 0) rows.push({ items: curRow, w: curW, h: curMaxH });

                    var totalH = 0;
                    for (var r = 0; r < rows.length; r++) {
                        totalH += rows[r].h + (r > 0 ? gap : 0);
                    }
                    return { fits: totalH <= areaH, rows: rows, totalH: totalH };
                }

                var lo = 0.15, hi = 1.65, best = tryPack(lo);
                for (var iter = 0; iter < 18; iter++) {
                    var mid = (lo + hi) * 0.5;
                    var res = tryPack(mid);
                    if (res.fits) {
                        best = res;
                        lo = mid;
                    } else {
                        hi = mid;
                    }
                }

                var out = new Array(n);
                var ySlack = Math.max(0, areaH - best.totalH);
                var rowCount = best.rows.length;
                var extraRowGap = rowCount > 1 ? Math.min(48, ySlack / (rowCount + 1)) : 0;
                var usedTotalH = best.totalH + extraRowGap * Math.max(0, rowCount - 1);
                var curY = Math.max(0, (areaH - usedTotalH) * 0.5);

                for (var r = 0; r < rowCount; r++) {
                    var row = best.rows[r];
                    var xSlack = Math.max(0, areaW - row.w);
                    var extraGap = row.items.length > 1 ? Math.min(44, xSlack / (row.items.length + 1)) : 0;
                    var totalRowW = row.w + extraGap * Math.max(0, row.items.length - 1);
                    var curX = Math.max(0, (areaW - totalRowW) * 0.5);

                    var remX = Math.max(0, areaW - totalRowW);
                    if (remX > 12 && row.items.length > 0) {
                        var shiftFactor = (row.items[0].item.win.jx - 0.5) * 0.45;
                        curX = Math.max(0, Math.min(remX, curX + remX * shiftFactor));
                    }

                    for (var c = 0; c < row.items.length; c++) {
                        var entry = row.items[c];
                        var vSlack = Math.max(0, row.h - entry.h);
                        var yOff = vSlack * (0.15 + entry.item.win.jy * 0.70);
                        var xNudge = (c > 0 && extraGap > 8) ? (entry.item.win.jx - 0.5) * (extraGap * 0.35) : 0;

                        out[entry.item.idx] = {
                            x: curX + xNudge,
                            y: curY + yOff,
                            w: entry.w,
                            h: entry.h - labelReserve,
                            totalH: entry.h
                        };
                        curX += entry.w + gap + extraGap;
                    }
                    curY += row.h + gap + extraRowGap;
                }
                return out;
            }

            function moveSelection(dx, dy) {
                var n = root.filteredWindows.length;
                if (n === 0) return;
                if (dx !== 0) {
                    root.selectedIndex = (root.selectedIndex + dx + n) % n;
                    return;
                }
                var boxes = panel.layoutBoxes;
                if (!boxes || boxes.length !== n) {
                    root.selectedIndex = (root.selectedIndex + dy + n) % n;
                    return;
                }
                var cur = boxes[root.selectedIndex];
                if (!cur) return;
                var cx = cur.x + cur.w * 0.5;
                var cy = cur.y + cur.h * 0.5;
                var bestIdx = root.selectedIndex;
                var bestScore = 1e12;
                for (var i = 0; i < n; i++) {
                    if (i === root.selectedIndex) continue;
                    var b = boxes[i];
                    if (!b) continue;
                    var bx = b.x + b.w * 0.5;
                    var by = b.y + b.h * 0.5;
                    if (dy > 0 && by <= cy + 8) continue;
                    if (dy < 0 && by >= cy - 8) continue;
                    var dist = Math.abs(bx - cx) * 1.4 + Math.abs(by - cy);
                    if (dist < bestScore) {
                        bestScore = dist;
                        bestIdx = i;
                    }
                }
                root.selectedIndex = bestIdx;
            }

            function hitTestSpaceBar(px, py) {
                if (py > spacesBar.y + spacesBar.height + 16) return -1;
                for (var i = 0; i < spaceThumbRepeater.count; i++) {
                    var item = spaceThumbRepeater.itemAt(i);
                    if (!item || item.isMinimized) continue;
                    var pt = item.mapToItem(panel.contentItem, 0, 0);
                    if (px >= pt.x - 10 && px <= pt.x + item.width + 10
                        && py >= pt.y - 10 && py <= pt.y + item.height + 24) {
                        return item.workspaceId;
                    }
                }
                return -1;
            }

            Item {
                id: keyHandler
                anchors.fill: parent
                focus: panel.isTarget && root.active

                Keys.onPressed: function(event) {
                    if (!root.active) return;
                    if (event.key === Qt.Key_Escape) {
                        if (root.filterText.length > 0) root.filterText = "";
                        else root.close();
                        event.accepted = true;
                    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                        if (root.filteredWindows.length > 0) {
                            root.focusWindow(root.filteredWindows[root.selectedIndex], root.selectedIndex);
                        }
                        event.accepted = true;
                    } else if (event.key === Qt.Key_Left) {
                        panel.moveSelection(-1, 0);
                        event.accepted = true;
                    } else if (event.key === Qt.Key_Right || event.key === Qt.Key_Tab) {
                        panel.moveSelection(1, 0);
                        event.accepted = true;
                    } else if (event.key === Qt.Key_Backtab) {
                        panel.moveSelection(-1, 0);
                        event.accepted = true;
                    } else if (event.key === Qt.Key_Up) {
                        panel.moveSelection(0, -1);
                        event.accepted = true;
                    } else if (event.key === Qt.Key_Down) {
                        panel.moveSelection(0, 1);
                        event.accepted = true;
                    } else if (event.key === Qt.Key_Backspace) {
                        if (root.filterText.length > 0) {
                            root.filterText = root.filterText.slice(0, -1);
                            root.selectedIndex = 0;
                        }
                        event.accepted = true;
                    } else if (event.text && event.text.length === 1
                               && event.text.charCodeAt(0) >= 32
                               && !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))) {
                        root.filterText += event.text;
                        root.selectedIndex = 0;
                        event.accepted = true;
                    }
                }

                // Light translucent backdrop so Hyprland's layer blur keeps the current wallpaper visible & blurred
                Rectangle {
                    id: backdrop
                    anchors.fill: parent
                    color: Qt.rgba(0.02, 0.03, 0.05, 0.14)
                    opacity: (root.launchingIndex >= 0 || root.launchingWsIndex >= 0)
                        ? Math.max(0, 1.0 - Math.max(0, (root.launchProgress - 0.55) / 0.45))
                        : root.animProgress

                    MouseArea {
                        anchors.fill: parent
                        onClicked: root.close()
                    }
                }

                // ── TOP SPACES BAR (macOS Mission Control) ──
                Rectangle {
                    id: spacesBar
                    anchors.left: parent.left
                    anchors.right: parent.right
                    y: -height * (1.0 - root.animProgress)
                    height: 0
                    visible: false
                    color: Qt.rgba(0.05, 0.06, 0.09, 0.42)
                    opacity: (root.launchingIndex >= 0 || root.launchingWsIndex >= 0)
                        ? Math.max(0, 1.0 - root.launchProgress * 2.5)
                        : root.animProgress
                    z: 20

                    // Subtle bottom separator
                    Rectangle {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        height: 1
                        color: Qt.rgba(1, 1, 1, 0.14)
                    }

                    // Centered Desktop thumbnails row
                    Row {
                        id: spacesRow
                        anchors.centerIn: parent
                        anchors.verticalCenterOffset: 2
                        spacing: 18

                        Repeater {
                            id: spaceThumbRepeater
                            model: root.workspaceGroups

                            Item {
                                id: spaceThumb
                                required property var modelData
                                required property int index
                                readonly property int workspaceId: modelData.workspaceId
                                readonly property bool isMinimized: modelData.isMinimized
                                readonly property bool isViewed: (!isMinimized && workspaceId === root.viewedWorkspaceId) || (isMinimized && root.viewedWorkspaceId === 0)
                                readonly property bool isDragTarget: !isMinimized && root.dragHoverWsId === workspaceId
                                readonly property bool canDelete: !isMinimized && root.workspaceGroups.filter(function(g) { return !g.isMinimized; }).length > 1

                                width: 152
                                height: 108

                                property real thumbScale: isDragTarget ? 1.08 : (thumbMouse.containsMouse ? 1.04 : 1.0)
                                scale: thumbScale
                                Behavior on thumbScale { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }

                                // Desktop preview card (wallpaper + miniature windows)
                                Item {
                                    id: thumbFrame
                                    anchors.top: parent.top
                                    anchors.topMargin: 4
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    width: 148
                                    height: 82

                                    // Drop shadow
                                    Rectangle {
                                        anchors.fill: parent
                                        anchors.topMargin: 3
                                        radius: 8
                                        color: Qt.rgba(0, 0, 0, 0.45)
                                    }

                                    // Clipped desktop wallpaper + windows
                                    Rectangle {
                                        id: thumbSurface
                                        anchors.fill: parent
                                        radius: 7
                                        color: Qt.rgba(0.10, 0.13, 0.18, 0.90)
                                        clip: true

                                        Image {
                                            anchors.fill: parent
                                            source: root.wallpaperSource
                                            fillMode: Image.PreserveAspectCrop
                                            asynchronous: true
                                            visible: !spaceThumb.isMinimized && root.wallpaperSource !== ""
                                            layer.enabled: true
                                            layer.effect: MultiEffect {
                                                maskEnabled: true
                                                maskSource: thumbMask
                                            }
                                        }

                                        Item {
                                            id: thumbMask
                                            visible: false
                                            layer.enabled: true
                                            width: thumbSurface.width
                                            height: thumbSurface.height
                                            Rectangle { anchors.fill: parent; radius: 7; color: "black" }
                                        }

                                        // Miniature window previews inside desktop thumbnail
                                        GridLayout {
                                            anchors.fill: parent
                                            anchors.margins: 6
                                            columns: spaceThumb.modelData.windows.length <= 1 ? 1 : (spaceThumb.modelData.windows.length <= 4 ? 2 : 3)
                                            columnSpacing: 4
                                            rowSpacing: 4

                                            Repeater {
                                                model: spaceThumb.modelData.windows.slice(0, 6)

                                                Rectangle {
                                                    id: miniWin
                                                    required property var modelData
                                                    Layout.fillWidth: true
                                                    Layout.fillHeight: true
                                                    radius: 3
                                                    color: Qt.rgba(0.12, 0.14, 0.18, 0.65)
                                                    border.color: Qt.rgba(1, 1, 1, 0.22)
                                                    border.width: 0.5

                                                    readonly property var tlHandle: (root.keepLive && !root.hub.captureCut)
                                                        ? root.hub.tlFor(modelData.address)
                                                        : null

                                                    ScreencopyView {
                                                        anchors.fill: parent
                                                        anchors.margins: 1
                                                        captureSource: miniWin.tlHandle
                                                        live: root.keepLive && !openAnim.running && !root.hub.captureHold && !root.hub.captureQuiet
                                                        onCaptureSourceChanged: {
                                                            if (captureSource !== null && !live && typeof captureFrame === "function") captureFrame();
                                                        }
                                                        visible: captureSource !== null
                                                    }

                                                    Image {
                                                        anchors.centerIn: parent
                                                        width: 18
                                                        height: 18
                                                        source: modelData.icon
                                                        visible: miniWin.tlHandle === null
                                                        smooth: true
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    // Selection / active / drag-target ring
                                    Rectangle {
                                        anchors.fill: parent
                                        anchors.margins: -2
                                        radius: 9
                                        color: "transparent"
                                        border.color: spaceThumb.isDragTarget
                                            ? Qt.rgba(0.32, 0.68, 1.0, 1.0)
                                            : (spaceThumb.isViewed
                                                ? Qt.rgba(1, 1, 1, 0.95)
                                                : (thumbMouse.containsMouse ? Qt.rgba(1, 1, 1, 0.45) : Qt.rgba(1, 1, 1, 0.16)))
                                        border.width: spaceThumb.isDragTarget ? 3 : (spaceThumb.isViewed ? 2.5 : 1)
                                    }

                                    MouseArea {
                                        id: thumbMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: root.focusWorkspace(spaceThumb.workspaceId, spaceThumb.index)
                                    }

                                    // Top-left X button on hover to delete desktop space (macOS Mission Control)
                                    Rectangle {
                                        id: deleteWsBtn
                                        x: -7
                                        y: -7
                                        width: 20
                                        height: 20
                                        radius: 10
                                        visible: spaceThumb.canDelete && (thumbMouse.containsMouse || deleteWsMouse.containsMouse)
                                        color: deleteWsMouse.containsMouse ? Qt.rgba(0.92, 0.26, 0.26, 0.96) : Qt.rgba(0.18, 0.20, 0.24, 0.94)
                                        border.color: Qt.rgba(1, 1, 1, 0.75)
                                        border.width: 1
                                        z: 5

                                        Text {
                                            anchors.centerIn: parent
                                            text: "×"
                                            color: "white"
                                            font.pixelSize: 13
                                            font.weight: Font.Bold
                                        }

                                        MouseArea {
                                            id: deleteWsMouse
                                            anchors.fill: parent
                                            hoverEnabled: true
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: function(mouse) {
                                                mouse.accepted = true;
                                                root.deleteWorkspace(spaceThumb.workspaceId);
                                            }
                                        }
                                    }
                                }

                                // Desktop label underneath thumbnail
                                Text {
                                    anchors.top: thumbFrame.bottom
                                    anchors.topMargin: 5
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    text: spaceThumb.modelData.label
                                    color: spaceThumb.isViewed ? "white" : Qt.rgba(1, 1, 1, 0.78)
                                    font.pixelSize: 11
                                    font.weight: spaceThumb.isViewed ? Font.DemiBold : Font.Normal
                                }
                            }
                        }
                    }

                    // Far-right "+" button to add a new Desktop space (macOS Mission Control)
                    Rectangle {
                        id: addWsBtn
                        anchors.right: parent.right
                        anchors.rightMargin: 28
                        anchors.verticalCenter: parent.verticalCenter
                        anchors.verticalCenterOffset: -6
                        width: 44
                        height: 44
                        radius: 22
                        color: addWsMouse.containsMouse ? Qt.rgba(1, 1, 1, 0.22) : Qt.rgba(1, 1, 1, 0.10)
                        border.color: addWsMouse.containsMouse ? Qt.rgba(1, 1, 1, 0.45) : Qt.rgba(1, 1, 1, 0.20)
                        border.width: 1
                        Behavior on color { ColorAnimation { duration: 120 } }

                        Text {
                            anchors.centerIn: parent
                            text: "+"
                            color: "white"
                            font.pixelSize: 24
                            font.weight: Font.Light
                        }

                        MouseArea {
                            id: addWsMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: root.addEmptyWorkspace()
                        }
                    }
                }

                // Main stage below Spaces Bar
                Item {
                    id: stage
                    anchors.top: spacesBar.bottom
                    anchors.topMargin: 14
                    anchors.bottom: parent.bottom
                    anchors.bottomMargin: 24
                    anchors.left: parent.left
                    anchors.leftMargin: 44
                    anchors.right: parent.right
                    anchors.rightMargin: 44

                    opacity: 1.0

                    // Filter pill (only shown when user types to filter)
                    Rectangle {
                        id: filterBadge
                        anchors.top: parent.top
                        anchors.horizontalCenter: parent.horizontalCenter
                        height: 28
                        width: filterLabel.implicitWidth + 24
                        radius: 14
                        visible: root.filterText.length > 0
                        color: Qt.rgba(0.10, 0.12, 0.17, 0.72)
                        border.color: Qt.rgba(1, 1, 1, 0.25)
                        border.width: 1
                        z: 10

                        Text {
                            id: filterLabel
                            anchors.centerIn: parent
                            text: "Filter: \"" + root.filterText + "\" (" + root.filteredWindows.length + ")"
                            color: "white"
                            font.pixelSize: 12
                            font.weight: Font.Medium
                        }
                    }

                    // Empty state for current desktop
                    Text {
                        anchors.centerIn: parent
                        visible: root.filteredWindows.length === 0
                        opacity: Math.min(1.0, root.animProgress * 1.35)
                        text: root.filterText.length > 0
                              ? ("Tidak ada yang cocok dengan \"" + root.filterText + "\"")
                              : "Tidak ada aplikasi terbuka"
                        color: Qt.rgba(1, 1, 1, 0.78)
                        font.pixelSize: 17
                        font.weight: Font.Medium
                    }

                    // ── Organic Window Spread for the Viewed Desktop ──
                    Item {
                        id: gridArea
                        anchors.top: parent.top
                        anchors.topMargin: root.filterText.length > 0 ? 36 : 8
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: hintBar.top
                        anchors.bottomMargin: 12

                        Repeater {
                            model: root.filteredWindows

                            Item {
                                id: card
                                required property var modelData
                                required property int index

                                readonly property var box: (panel.layoutBoxes && panel.layoutBoxes[index])
                                    ? panel.layoutBoxes[index]
                                    : ({ x: gridArea.width * 0.5 - 120, y: gridArea.height * 0.5 - 80, w: 240, h: 160, totalH: 202 })

                                readonly property real stagger: Math.min(0.32, index * 0.028)
                                readonly property real t: {
                                    var span = Math.max(0.25, 1.0 - stagger);
                                    var raw = (root.animProgress - stagger * 0.45) / span;
                                    var c = Math.max(0, Math.min(1, raw));
                                    return c * c * (3 - 2 * c);
                                }

                                readonly property bool isLaunching: root.launchingIndex >= 0
                                readonly property bool isLaunchTarget: root.launchingIndex === index
                                readonly property real lp: isLaunchTarget ? root.launchProgress : 0.0
                                readonly property bool isDragging: root.draggingWin !== null && root.draggingWin.address === modelData.address

                                // The window that was focused when Mission Control opened shrinks from its
                                // real on-screen rect into its card (and grows back on close).
                                readonly property bool isOrigin: root.previousFocusAddress !== "" && modelData.address === root.previousFocusAddress
                                readonly property point gOff: {
                                    var dep = gridArea.x + gridArea.y + gridArea.width + gridArea.height + stage.x + stage.y + stage.width + stage.height;
                                    return gridArea.mapToItem(panel.contentItem, 0, 0);
                                }
                                readonly property real fsScale: scView.width > 0 ? Math.max(1, modelData.winW / scView.width) : 1
                                readonly property real fsX: (modelData.winX - panel.modelData.x + modelData.winW * 0.5) - gOff.x - box.w * 0.5
                                readonly property real fsY: (modelData.winY - panel.modelData.y + modelData.winH * 0.5) - gOff.y - box.totalH * 0.5 - fsScale * (box.h - box.totalH) * 0.5
                                // The origin card stays hidden until its live capture has content, so it never
                                // flashes as an empty tile over the real window.
                                readonly property bool ready: gridArea.width > 10 && !!(panel.layoutBoxes && panel.layoutBoxes[index])
                                    && !(isOrigin && root.shotPending)
                                readonly property real deco: isOrigin ? Math.max(0, (t - 0.6) / 0.4) : 1.0

                                readonly property real baseX: isOrigin ? (fsX + (box.x - fsX) * t) : box.x
                                readonly property real baseY: isOrigin ? (fsY + (box.y - fsY) * t) : box.y

                                readonly property real targetCenterX: (gridArea.width - box.w) * 0.5
                                readonly property real targetCenterY: (gridArea.height - box.totalH) * 0.5
                                readonly property real launchScale: Math.max(panel.width / Math.max(1, box.w), panel.height / Math.max(1, box.totalH))

                                x: isDragging
                                    ? (root.dragX - box.w * 0.5)
                                    : (isLaunchTarget ? (baseX + (targetCenterX - baseX) * lp) : baseX)
                                y: isDragging
                                    ? (root.dragY - box.h * 0.5)
                                    : (isLaunchTarget ? (baseY + (targetCenterY - baseY) * lp) : baseY)
                                width: box.w
                                height: box.totalH

                                readonly property bool isSelected: index === root.selectedIndex
                                readonly property bool isHovered: cardMouse.containsMouse
                                readonly property bool highlighted: isSelected || isHovered || isDragging

                                property real hoverScale: highlighted ? 1.04 : 1.0
                                property real dragScale: isDragging ? (root.dragHoverWsId > 0 ? 0.36 : 0.65) : 1.0
                                Behavior on dragScale { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }

                                scale: isDragging
                                    ? dragScale
                                    : (isLaunchTarget
                                        ? (1.0 + (launchScale - 1.0) * lp)
                                        : (isLaunching
                                            ? (1.0 - 0.08 * root.launchProgress)
                                            : (isOrigin
                                                ? ((fsScale + (1.0 - fsScale) * t) * (1.0 + (hoverScale - 1.0) * t))
                                                : ((0.9 + 0.1 * t) * hoverScale))))
                                Behavior on hoverScale { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }

                                rotation: (isLaunchTarget || isDragging || isOrigin) ? 0 : (((modelData.jx - 0.5) * 9.0) * (1.0 - t))
                                opacity: !ready ? 0 : isLaunchTarget
                                    ? (1.0 - Math.max(0, (lp - 0.85) / 0.15))
                                    : (isLaunching ? Math.max(0, 1.0 - root.launchProgress * 2.5) : (isOrigin ? 1.0 : Math.min(1.0, t * 1.4)))

                                z: isDragging ? 2000 : (isLaunchTarget ? 999 : (isOrigin ? 900 : (highlighted ? 100 : (100 - index))))

                                Item {
                                    id: previewWrap
                                    anchors.top: parent.top
                                    anchors.left: parent.left
                                    anchors.right: parent.right
                                    height: card.box.h

                                    readonly property var tlHandle: (root.keepLive && !root.hub.captureCut)
                                        ? root.hub.tlFor(card.modelData.address)
                                        : null

                                    // Drop shadow
                                    Rectangle {
                                        x: scView.x
                                        y: scView.y + 6
                                        width: scView.width
                                        height: scView.height
                                        radius: 10
                                        opacity: card.deco
                                        color: Qt.rgba(0, 0, 0, card.highlighted ? 0.55 : 0.36)
                                    }

                                    ScreencopyView {
                                        id: scView
                                        anchors.centerIn: parent
                                        captureSource: previewWrap.tlHandle
                                        live: root.keepLive && !openAnim.running && !root.hub.captureHold && !root.hub.captureQuiet
                                        onCaptureSourceChanged: {
                                            if (captureSource !== null && !live && typeof captureFrame === "function") captureFrame();
                                        }
                                        readonly property real ar: (implicitWidth > 0 && implicitHeight > 0)
                                            ? (implicitWidth / implicitHeight)
                                            : (card.modelData.winW / Math.max(1, card.modelData.winH))
                                        width: Math.min(previewWrap.width, previewWrap.height * ar)
                                        height: width / ar
                                        visible: captureSource !== null || (card.isOrigin && root.originShot !== "")

                                        // Snapshot of the window taken before it was parked (origin card only)
                                        Image {
                                            anchors.fill: parent
                                            source: card.isOrigin ? root.originShot : ""
                                            visible: card.isOrigin && root.originShot !== ""
                                                && (root.openPending || openAnim.running || scView.implicitWidth <= 0)
                                            smooth: true
                                        }

                                        layer.enabled: true
                                        layer.effect: MultiEffect {
                                            maskEnabled: true
                                            maskSource: previewMask
                                        }
                                    }

                                    Item {
                                        id: previewMask
                                        visible: false
                                        layer.enabled: true
                                        width: scView.width
                                        height: scView.height
                                        Rectangle { anchors.fill: parent; radius: 10 / Math.max(1, card.scale); color: "black" }
                                    }

                                    // Fallback icon tile if ScreencopyView isn't ready
                                    Rectangle {
                                        anchors.centerIn: parent
                                        width: scView.width
                                        height: scView.height
                                        radius: 10
                                        visible: (scView.captureSource === null || scView.implicitWidth === 0) && !(card.isOrigin && root.originShot !== "")
                                        color: Qt.rgba(0.14, 0.16, 0.22, 0.85)
                                        border.color: Qt.rgba(1, 1, 1, 0.15)
                                        border.width: 1

                                        Image {
                                            anchors.centerIn: parent
                                            width: Math.min(68, parent.height * 0.45)
                                            height: width
                                            source: card.modelData.icon
                                            smooth: true
                                        }
                                    }

                                    // Highlight border (macOS blue focus ring)
                                    Rectangle {
                                        x: scView.x - 3
                                        y: scView.y - 3
                                        width: scView.width + 6
                                        height: scView.height + 6
                                        radius: 12
                                        opacity: card.deco
                                        color: "transparent"
                                        border.color: card.highlighted ? Qt.rgba(0.32, 0.68, 1.0, 0.95) : Qt.rgba(1, 1, 1, 0.16)
                                        border.width: card.highlighted ? 3 : 1
                                        Behavior on border.color { ColorAnimation { duration: 120 } }
                                    }

                                    // Subtle Desktop/Workspace badge (top-left)
                                    Rectangle {
                                        x: scView.x + 8
                                        y: scView.y + 8
                                        height: 20
                                        width: wsBadgeText.implicitWidth + 12
                                        radius: 10
                                        visible: !card.isDragging
                                        opacity: card.deco
                                        color: card.modelData.isMinimized
                                            ? Qt.rgba(0.95, 0.65, 0.20, 0.88)
                                            : Qt.rgba(0.06, 0.08, 0.12, 0.70)
                                        border.color: Qt.rgba(1, 1, 1, 0.22)
                                        border.width: 1

                                        Text {
                                            id: wsBadgeText
                                            anchors.centerIn: parent
                                            text: card.modelData.isMinimized
                                                ? "Minimized"
                                                : ("Desktop " + card.modelData.workspaceId)
                                            color: "white"
                                            font.pixelSize: 10
                                            font.weight: Font.DemiBold
                                        }
                                    }

                                    // Hover close button (top-right)
                                    Rectangle {
                                        x: scView.x + scView.width - width - 8
                                        y: scView.y + 8
                                        width: 24
                                        height: 24
                                        radius: 12
                                        visible: !card.isDragging && (card.isHovered || closeMouse.containsMouse)
                                        color: closeMouse.containsMouse ? Qt.rgba(0.92, 0.26, 0.26, 0.95) : Qt.rgba(0.10, 0.12, 0.16, 0.85)
                                        border.color: Qt.rgba(1, 1, 1, 0.28)
                                        border.width: 1

                                        Text {
                                            anchors.centerIn: parent
                                            text: "×"
                                            color: "white"
                                            font.pixelSize: 15
                                            font.weight: Font.Bold
                                        }

                                        MouseArea {
                                            id: closeMouse
                                            anchors.fill: parent
                                            hoverEnabled: true
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: function(mouse) {
                                                mouse.accepted = true;
                                                root.closeWindow(card.modelData);
                                            }
                                        }
                                    }

                                    // macOS overlapping bottom-center App Icon badge
                                    Image {
                                        id: appBadgeIcon
                                        anchors.horizontalCenter: parent.horizontalCenter
                                        y: scView.y + scView.height - height * 0.55
                                        width: 38
                                        height: 38
                                        source: card.modelData.icon
                                        smooth: true
                                        visible: !card.isDragging
                                        opacity: card.deco
                                        z: 4
                                    }
                                }

                                // App name centered below the overlapping icon (macOS style)
                                Text {
                                    anchors.top: previewWrap.bottom
                                    anchors.topMargin: 16
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    width: Math.min(parent.width, implicitWidth + 8)
                                    horizontalAlignment: Text.AlignHCenter
                                    text: card.modelData.appName
                                    color: "white"
                                    font.pixelSize: 12
                                    font.weight: card.highlighted ? Font.DemiBold : Font.Medium
                                    elide: Text.ElideRight
                                    visible: !card.isDragging
                                    opacity: card.deco
                                }

                                MouseArea {
                                    id: cardMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: card.isDragging ? Qt.ClosedHandCursor : Qt.PointingHandCursor
                                    z: -1
                                    property real pressPx: 0
                                    property real pressPy: 0
                                    property bool moved: false

                                    onEntered: root.selectedIndex = card.index
                                    onPressed: function(mouse) {
                                        var pt = cardMouse.mapToItem(gridArea, mouse.x, mouse.y);
                                        pressPx = pt.x;
                                        pressPy = pt.y;
                                        moved = false;
                                    }
                                    onPositionChanged: function(mouse) {
                                        if (!(mouse.buttons & Qt.LeftButton)) return;
                                        var pt = cardMouse.mapToItem(gridArea, mouse.x, mouse.y);
                                        if (!moved && (Math.abs(pt.x - pressPx) > 8 || Math.abs(pt.y - pressPy) > 8)) {
                                            moved = true;
                                            root.draggingWin = card.modelData;
                                        }
                                        if (moved) {
                                            root.dragX = pt.x;
                                            root.dragY = pt.y;
                                            var pPt = cardMouse.mapToItem(panel.contentItem, mouse.x, mouse.y);
                                            root.dragHoverWsId = panel.hitTestSpaceBar(pPt.x, pPt.y);
                                        }
                                    }
                                    onReleased: function(mouse) {
                                        if (moved && root.draggingWin) {
                                            var targetWs = root.dragHoverWsId;
                                            var winToMove = root.draggingWin;
                                            root.draggingWin = null;
                                            root.dragHoverWsId = -1;
                                            moved = false;
                                            if (targetWs > 0) {
                                                root.moveWindowToWorkspace(winToMove, targetWs);
                                            }
                                        } else {
                                            moved = false;
                                            root.focusWindow(card.modelData, card.index);
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Bottom keyboard hint
                    Text {
                        id: hintBar
                        anchors.bottom: parent.bottom
                        anchors.horizontalCenter: parent.horizontalCenter
                        opacity: (root.launchingIndex >= 0 || root.launchingWsIndex >= 0)
                            ? Math.max(0, 1.0 - root.launchProgress * 2.5)
                            : 1.0
                        text: "Klik untuk fokus  •  Ketik untuk filter  •  Swipe down / Esc untuk tutup"
                        color: Qt.rgba(1, 1, 1, 0.65)
                        font.pixelSize: 11
                    }
                }
            }
        }
    }
}
