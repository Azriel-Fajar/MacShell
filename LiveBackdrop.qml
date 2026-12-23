// Live wallpaper for the glass backdrops. scripts/livewall.sh writes the path of a small
// (480x300, 12 fps) copy of the live video to ~/.cache/livewall-glass while live mode is on,
// and empties the file in static mode. Empty = nothing is shown and no decoder runs.
import QtQuick
import QtMultimedia
import Quickshell
import Quickshell.Io

Item {
    id: lb
    property string src: ""

    FileView {
        path: Quickshell.env("HOME") + "/.cache/livewall-glass"
        watchChanges: true
        onFileChanged: reload()
        onLoaded: lb.src = text().trim()
        onLoadFailed: lb.src = ""
    }

    MediaPlayer {
        id: player
        source: lb.src !== "" ? "file://" + lb.src : ""
        loops: MediaPlayer.Infinite
        videoOutput: out
        onSourceChanged: if (source.toString() !== "") play(); else stop()
        onErrorOccurred: (e, s) => console.log("[livebackdrop] error:", e, s)
    }

    VideoOutput {
        id: out
        anchors.fill: parent
        fillMode: VideoOutput.PreserveAspectCrop
        visible: lb.src !== ""
    }
}
