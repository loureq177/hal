import QtQuick
import QtQuick.Controls

// Standard scrollable container with wheel/touchpad physics and auto-hiding thin scrollbar.
Flickable {
	id: root

	property alias scroller: wheel
	readonly property alias scrollBarVisible: vbar.visible

	contentWidth: width
	clip: true
	boundsBehavior: Flickable.StopAtBounds

	ScrollBar.vertical: ThinScrollBar {
		id: vbar
	}

	WheelScroll {
		id: wheel
		flickable: root
		visible: root.interactive
		enabled: root.interactive
	}
}
