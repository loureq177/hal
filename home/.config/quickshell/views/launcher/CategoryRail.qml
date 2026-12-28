import "../.."
import "../../widgets"
import "../../widgets/Input.js" as ListNav
import QtQuick
import QtQuick.Layouts

// Fixed left category rail for 2-column launcher panes (Settings, Shortcuts):
// keyboard ↑/↓ switches categories live; pointer clicks switch without hover-hijacking.
Item {
	id: root

	// Items: [{ key, label, icon, badge?, dot?, accent?, separatorBefore? }]
	property var items: []
	property string activeKey: ""
	property bool focused: true
	property bool dimmed: false
	readonly property int rowHeight: Math.max(38, Theme.fontSize + 22)

	signal picked(string key)

	function syncIndex(): void {
		var idx = items.findIndex(it => it.key === activeKey);
		if (idx >= 0 && list.currentIndex !== idx)
			list.currentIndex = idx;
	}

	function step(delta: int, repeat: bool): void {
		if (items.length === 0)
			return;
		var cur = items.findIndex(it => it.key === activeKey);
		var next = ListNav.wrap(cur < 0 ? 0 : cur, delta, items.length, repeat);
		list.currentIndex = next;
		if (items[next])
			picked(items[next].key);
	}

	function rewind(): void {
		syncIndex();
		if (list.currentIndex === 0)
			list.positionViewAtBeginning();
	}

	onActiveKeyChanged: syncIndex()
	onItemsChanged: {
		if (slots.count > items.length)
			slots.remove(items.length, slots.count - items.length);
		else if (slots.count < items.length)
			slots.append(Array.from({ length: items.length - slots.count }, () => ({})));
		syncIndex();
	}
	Component.onCompleted: itemsChanged()

	opacity: dimmed ? (railHover.hovered ? 0.85 : 0.55) : 1.0
	Behavior on opacity {
		NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
	}

	HoverHandler {
		id: railHover
	}

	SelectList {
		id: list
		anchors.fill: parent
		wrap: true
		slidingHighlight: root.focused
		// Stable slots keep rail delegates alive when dots or badges update.
		model: ListModel {
			id: slots
		}

		delegate: Item {
			id: itemRow
			required property int index
			readonly property var item: root.items[index] ?? ({ key: "", label: "" })
			readonly property bool active: item.key !== "" && item.key === root.activeKey
			readonly property bool sep: !!item.separatorBefore && index > 0
			readonly property int topInset: sep ? 9 : 0
			readonly property Item highlightArea: hitArea

			width: list.rowWidth
			height: root.rowHeight + topInset

			Rectangle {
				visible: itemRow.sep
				anchors.left: parent.left
				anchors.right: parent.right
				anchors.leftMargin: 10
				anchors.rightMargin: 10
				y: 4
				height: 1
				color: Theme.tileBorder
			}

			Rectangle {
				id: hitArea
				anchors.fill: parent
				anchors.topMargin: itemRow.topInset
				radius: Theme.roundingElement
				// When the right pane has focus, keep a quiet tint on the active category.
				color: itemRow.active && !root.focused ? Theme.alpha(Theme.accentBlue, 0.10)
					: rowArea.containsMouse && !itemRow.active ? Theme.hoverBg
					: "transparent"

				Behavior on color {
					ColorAnimation { duration: Theme.animFast }
				}

				Rectangle {
					anchors.left: parent.left
					anchors.leftMargin: 3
					anchors.verticalCenter: parent.verticalCenter
					width: 3
					height: 16
					radius: 1.5
					color: Theme.accentBlue
					opacity: itemRow.active ? 1 : 0

					Behavior on opacity {
						NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
					}
				}

				Press {
					id: press
					target: hitArea
					depth: 0.985
				}

				MouseArea {
					id: rowArea
					anchors.fill: parent
					hoverEnabled: true
					cursorShape: Qt.PointingHandCursor
					onPressed: press.restart()
					onClicked: {
						if (itemRow.item.key !== "")
							root.picked(itemRow.item.key);
					}
				}

				RowLayout {
					anchors.fill: parent
					anchors.leftMargin: 14
					anchors.rightMargin: 10
					spacing: 10

					LineIcon {
						Layout.alignment: Qt.AlignVCenter
						name: itemRow.item.icon ?? ""
						size: 17
						color: itemRow.active || itemRow.item.accent ? Theme.accentBlue
							: rowArea.containsMouse ? Theme.textMain : Theme.textDim
					}

					StyledText {
						Layout.fillWidth: true
						Layout.alignment: Qt.AlignVCenter
						font.pixelSize: Theme.fontSizeSmall
						font.bold: itemRow.active
						color: itemRow.active ? Theme.textMain
							: rowArea.containsMouse ? Theme.textMain : Theme.textDim
						elide: Text.ElideRight
						textFormat: Text.PlainText
						text: itemRow.item.label ?? ""
					}

					Rectangle {
						visible: !!itemRow.item.dot && (itemRow.item.badge ?? "") === ""
						Layout.alignment: Qt.AlignVCenter
						Layout.preferredWidth: 6
						Layout.preferredHeight: 6
						radius: 3
						color: Theme.accentBlue
					}

					StyledText {
						visible: (itemRow.item.badge ?? "") !== ""
						Layout.alignment: Qt.AlignVCenter
						tabular: true
						font.pixelSize: Theme.fontSizeTiny
						font.bold: !!itemRow.item.accent
						color: itemRow.item.accent ? Theme.accentBlue : Theme.textMuted
						text: itemRow.item.badge ?? ""
					}
				}
			}
		}
	}
}
