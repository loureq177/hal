import "../.."
import "../../widgets"
import QtQuick
import QtQuick.Layouts

// Shared selectable row for drawer subviews: hover fill, active tint, ListHighlight,
// HoverSelect, optional click MouseArea, and an inner RowLayout.
Rectangle {
	id: row

	property bool selected: false
	property bool active: false
	property bool filled: false
	property bool interactive: true
	property bool selectable: true
	property bool hoverHighlight: true
	property color tone: Theme.accentBlue
	property color borderColor: active ? Theme.tintBorder(tone) : filled ? Theme.tileBorder : "transparent"
	property int rowHeight: Theme.rowHeightDrawer
	property int leftMargin: 12
	property int rightMargin: 12
	property int verticalPadding: 4
	property alias spacing: contentRow.spacing
	readonly property bool hovered: interactive && area.containsMouse
	default property alias content: contentRow.data

	signal selectRequested()
	signal clicked()

	Layout.fillWidth: true
	Layout.preferredHeight: implicitHeight
	implicitHeight: rowHeight > 0 ? rowHeight : contentRow.implicitHeight + verticalPadding * 2
	radius: Theme.roundingElement
	color: active ? Theme.tint(tone)
		: hoverHighlight && hovered ? Theme.hoverBg
		: filled ? Theme.raised : "transparent"
	border.color: borderColor
	border.width: filled || active || borderColor.a > 0 ? Theme.hairline : 0

	Behavior on color { ColorAnimation { duration: Theme.animFast } }
	Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

	ListHighlight { selected: row.selected }

	HoverSelect {
		enabled: row.selectable
		onSelected: row.selectRequested()
	}

	MouseArea {
		id: area
		anchors.fill: parent
		enabled: row.interactive
		hoverEnabled: true
		cursorShape: row.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor
		onClicked: row.clicked()
	}

	RowLayout {
		id: contentRow
		anchors {
			fill: parent
			leftMargin: row.leftMargin
			rightMargin: row.rightMargin
			topMargin: row.rowHeight > 0 ? 0 : row.verticalPadding
			bottomMargin: row.rowHeight > 0 ? 0 : row.verticalPadding
		}
		spacing: 10
	}
}
