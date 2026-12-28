import ".."
import Quickshell
import Quickshell.Widgets
import QtQuick

// App icon image with automatic LineIcon fallback (or forced LineIcon when preferLineIcon is true).
Item {
	id: root

	property string source: ""
	property string lineIcon: ""
	property int iconSize: 24
	property int lineSize: iconSize
	property color color: Theme.textMain
	property bool preferLineIcon: false
	property bool hiDpi: false

	readonly property bool showImage: source !== "" && !preferLineIcon
	readonly property real ratio: hiDpi ? Math.max(1, QsWindow.window?.devicePixelRatio ?? Screen.devicePixelRatio) : 1

	implicitWidth: iconSize
	implicitHeight: iconSize

	IconImage {
		id: img
		anchors.centerIn: parent
		visible: root.showImage
		implicitSize: root.iconSize
		source: root.showImage ? root.source : ""
		asynchronous: true
	}

	Binding {
		target: img.backer
		property: "sourceSize"
		when: root.hiDpi
		value: img.actualSize > 0
			? Qt.size(Math.ceil(img.actualSize * root.ratio), Math.ceil(img.actualSize * root.ratio))
			: Qt.size(0, 0)
	}

	LineIcon {
		anchors.centerIn: parent
		visible: !root.showImage && root.lineIcon !== ""
		name: root.showImage ? "" : root.lineIcon
		size: root.lineSize
		color: root.color
	}
}
