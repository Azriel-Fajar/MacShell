import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland

// Windows-style snap preview: hypr winctl.sh shows where a dragged window will land.
//   qs -c MacShell ipc call snap place X Y W H   (global layout coords, frame incl. title bar)
//   qs -c MacShell ipc call snap hide
Scope {
    id: root
    property bool active: false
    property rect box: Qt.rect(0, 0, 0, 0)

    IpcHandler {
        target: "snap"
        // box first: the geometry Behaviors are off while inactive, so a new preview doesn't fly in
        function place(x: int, y: int, w: int, h: int): void { root.box = Qt.rect(x, y, w, h); root.active = true; }
        function hide(): void { root.active = false; }
    }

    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: win
            required property var modelData
            screen: modelData
            readonly property real cx: root.box.x + root.box.width / 2
            readonly property real cy: root.box.y + root.box.height / 2
            readonly property bool here: cx >= modelData.x && cx < modelData.x + modelData.width
                                      && cy >= modelData.y && cy < modelData.y + modelData.height
            visible: here && (root.active || frame.opacity > 0)

            anchors { left: true; right: true; top: true; bottom: true }
            color: "transparent"
            exclusionMode: ExclusionMode.Ignore
            WlrLayershell.namespace: "snap-preview"
            WlrLayershell.layer: WlrLayer.Top
            mask: Region {}  // click-through

            Rectangle {
                id: frame
                x: root.box.x - win.modelData.x
                y: root.box.y - win.modelData.y
                width: root.box.width
                height: root.box.height
                radius: 12
                color: Qt.rgba(1, 1, 1, 0.12)
                border.color: Qt.rgba(1, 1, 1, 0.5)
                border.width: 2
                opacity: root.active ? 1 : 0

                Behavior on opacity { NumberAnimation { duration: 120 } }
                Behavior on x { enabled: root.active; NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
                Behavior on y { enabled: root.active; NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
                Behavior on width { enabled: root.active; NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
                Behavior on height { enabled: root.active; NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
            }
        }
    }
}
