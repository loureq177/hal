import ".."
import "LineIcons.js" as LineIcons
import QtQuick
import Quickshell

Item {
	id: root

	property string name: ""
	property color color: Theme.textMain
	property int size: 16

	implicitWidth: size
	implicitHeight: size
	width: size
	height: size
	visible: name !== ""

	// The window's ratio follows a scale change; never shrink SVG rasterization below 1x.
	readonly property real ratio: Math.max(1, QsWindow.window?.devicePixelRatio ?? Screen.devicePixelRatio)

	// Rasterize once in white and tint on the GPU so hover/theme color transitions update a shader
	// uniform instead of reloading a data: URI asynchronously (which clears the texture and blinks).
	Image {
		id: glyph
		property bool loaded: false
		// A wider or taller box (a column of icons) centres the icon instead of stretching it.
		anchors.centerIn: parent
		width: Math.max(0, Math.min(root.width, root.height))
		height: width
		fillMode: Image.PreserveAspectFit
		retainWhileLoading: true
		sourceSize: Qt.size(Math.ceil(root.size * root.ratio), Math.ceil(root.size * root.ratio))
		source: LineIcons.uri(root.name)
		visible: false
		Component.onCompleted: loaded = status === Image.Ready
		onStatusChanged: {
			if (status === Image.Ready)
				loaded = true;
			else if (status === Image.Null || status === Image.Error)
				loaded = false;
		}
	}

	ShaderEffect {
		anchors.fill: glyph
		visible: glyph.loaded
		property var source: glyph
		property color tint: root.color
		fragmentShader: Qt.resolvedUrl("../shaders/mono.frag.qsb")
	}
}
