pragma ComponentBehavior: Bound
import ".."
import QtQuick
import QtQuick.Layouts

// Data-driven horizontal segmented or tab pill bar: items carry { key, label } and optional { icon, hotkey }.
RowLayout {
	id: bar

	property var model: []
	property string activeKey: ""
	property int focusedIndex: -1
	property bool rowSelected: false
	property bool useHoverSelect: false
	property bool filled: false
	property bool outlined: false
	property bool interactive: true
	property int pillHeight: Theme.controlHeightSmall + 4
	property int pillRadius: Theme.roundingSubtle
	property int fontSize: Theme.fontSizeSmall

	signal picked(int index, var item)
	signal hovered(int index, var item)
	signal rowHovered()

	spacing: 4

	Repeater {
		model: bar.model

		delegate: Rectangle {
			id: pill

			required property var modelData
			required property int index
			readonly property bool active: bar.activeKey === (modelData.key ?? "")
			readonly property bool focused: bar.focusedIndex === index
			readonly property bool hasIcon: (modelData.icon ?? "") !== ""
			readonly property bool hasHotkey: (modelData.hotkey ?? "") !== ""
			readonly property bool lit: area.containsMouse && bar.interactive

			Layout.fillWidth: true
			Layout.minimumWidth: 0
			Layout.preferredHeight: bar.pillHeight
			radius: bar.pillRadius
			color: active ? Theme.tint(Theme.accentBlue)
				: (lit || focused) ? Theme.hoverBg
				: bar.filled ? Theme.raised : "transparent"
			border.color: focused ? Theme.accentBlue
				: active ? Theme.tintBorder(Theme.accentBlue)
				: (bar.filled || bar.outlined) ? Theme.tileBorder : "transparent"
			border.width: focused ? Theme.borderSize
				: (active || bar.filled || bar.outlined) ? Theme.hairline : 0

			Behavior on color { ColorAnimation { duration: Theme.animFast } }
			Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

			ListHighlight {
				visible: bar.rowSelected
				selected: bar.rowSelected && pill.active
			}

			HoverSelect {
				enabled: bar.useHoverSelect && bar.interactive
				onSelected: {
					bar.rowHovered();
					bar.hovered(pill.index, pill.modelData);
				}
			}

			Row {
				anchors.centerIn: parent
				spacing: 6

				LineIcon {
					visible: pill.hasIcon
					anchors.verticalCenter: parent.verticalCenter
					name: pill.modelData.icon ?? ""
					size: 16
					color: pill.active ? Theme.accentBlue : Theme.textDim
				}

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					width: Math.max(0, Math.min(implicitWidth, pill.width - 12 - (pill.hasIcon ? 22 : 0)))
					horizontalAlignment: Text.AlignHCenter
					text: pill.modelData.label ?? ""
					font.pixelSize: bar.fontSize
					font.bold: pill.active || pill.focused
					color: pill.active ? (pill.hasIcon ? Theme.textMain : Theme.accentBlue)
						: (pill.lit || pill.focused) ? Theme.textMain : Theme.textDim
					elide: Text.ElideRight
				}
			}

			HotkeyHint {
				visible: pill.hasHotkey
				anchors.right: parent.right
				anchors.verticalCenter: parent.verticalCenter
				anchors.rightMargin: 12
				key: pill.modelData.hotkey ?? ""
				lit: (bar.rowSelected && pill.active) || pill.lit
			}

			MouseArea {
				id: area
				anchors.fill: parent
				enabled: bar.interactive
				hoverEnabled: true
				cursorShape: Qt.PointingHandCursor
				onEntered: {
					if (!bar.useHoverSelect)
						bar.hovered(pill.index, pill.modelData);
				}
				onClicked: bar.picked(pill.index, pill.modelData)
			}
		}
	}
}
