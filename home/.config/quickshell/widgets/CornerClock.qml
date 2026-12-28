import ".."
import QtQuick

// Bottom-left monospace date & clock shared by LockScreen and Screensaver so both sit on the exact same pixel grid.
Item {
	id: root

	anchors.left: parent.left
	anchors.bottom: parent.bottom
	anchors.leftMargin: 60
	anchors.bottomMargin: 46
	width: clockCol.implicitWidth
	height: clockCol.implicitHeight

	Halo {
		anchors.fill: clockCol
		source: clockCol
		active: root.visible
	}

	Column {
		id: clockCol
		spacing: 2

		StyledText {
			text: Panels.now.toLocaleDateString(Qt.locale(), "dddd, d MMMM")
			font.family: Theme.fontMono
			font.pixelSize: Math.round(Theme.fontSize * 1.25)
			color: Theme.alpha(Theme.textMain, 0.82)
		}

		StyledText {
			text: Qt.formatTime(Panels.now, "HH:mm")
			font.family: Theme.fontMono
			font.pixelSize: 108
			font.bold: true
			tabular: true
			color: Theme.textStrong
		}
	}
}
