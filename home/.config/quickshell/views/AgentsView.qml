pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import "../widgets/Input.js" as ListNav
import QtQuick
import QtQuick.Layouts

// Calm AI-Agent Attention Queue drawer: lists waiting, working, and finished agents across
// any provider (Claude, Codex, T3, OpenCode, scripts) with one-click jump and dismiss.
Drawer {
	id: root

	name: "agents"
	contentHeight: bodyCol.implicitHeight

	property int navRow: 0
	readonly property var items: Modes.agentItems || []

	onShownChanged: {
		if (shown)
			navRow = 0;
	}

	function stateColor(st: string): color {
		if (st === "needs-you")
			return Theme.warning;
		if (st === "working")
			return Theme.accentBlue;
		return Theme.accentGreen;
	}

	function stateLabel(st: string): string {
		if (st === "needs-you")
			return "Needs you";
		if (st === "working")
			return "Working";
		return "Done";
	}

	function activateRow(idx: int): void {
		var item = items[idx];
		if (!item)
			return;
		Panels.close("agents");
		Modes.jumpToAgent(item);
	}

	Keys.onPressed: event => {
		var row = ListNav.step(event, items.length, navRow);
		if (row >= 0) {
			navRow = row;
			event.accepted = true;
		} else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
			if (!event.isAutoRepeat && items.length > 0)
				activateRow(navRow);
			event.accepted = true;
		} else if ((event.key === Qt.Key_D || event.key === Qt.Key_Delete) && !event.isAutoRepeat) {
			var cur = items[navRow];
			if (cur)
				Modes.dismissAgent(cur.id);
			event.accepted = true;
		} else if (event.key === Qt.Key_C && !event.isAutoRepeat) {
			Modes.clearAgents(Modes.agentsDone > 0 ? "done" : "all");
			event.accepted = true;
		}
	}

	ColumnLayout {
		id: bodyCol
		anchors.left: parent.left
		anchors.right: parent.right
		spacing: 10

		RowLayout {
			Layout.fillWidth: true
			spacing: 8

			LineIcon {
				name: "bot"
				size: 16
				color: Modes.agentsNeedsYou > 0 ? Theme.warning : Theme.accentBlue
			}

			StyledText {
				Layout.fillWidth: true
				text: "Agents"
				font.pixelSize: Theme.fontSizeLarge
				font.bold: true
			}

			TextButton {
				visible: Modes.agentsDone > 0
				text: "Clear done"
				subtle: true
				key: "C"
				onClicked: Modes.clearAgents("done")
			}

			TextButton {
				visible: Modes.agentsDone === 0 && root.items.length > 0
				text: "Clear"
				subtle: true
				key: "C"
				onClicked: Modes.clearAgents("all")
			}
		}

		EmptyState {
			Layout.fillWidth: true
			visible: root.items.length === 0
			icon: "bot"
			text: "No active agents"
		}

		Repeater {
			model: root.items

			delegate: Rectangle {
				id: rowCard
				required property var modelData
				required property int index
				readonly property bool selected: root.navRow === index
				readonly property color tone: root.stateColor(String(modelData.state || ""))

				Layout.fillWidth: true
				Layout.preferredHeight: rowBody.implicitHeight + 16
				radius: Theme.roundingElement
				color: area.containsMouse ? Theme.hoverBg : (modelData.state === "needs-you" ? Theme.tint(Theme.warning) : Theme.raised)
				border.color: modelData.state === "needs-you" ? Theme.tintBorder(Theme.warning) : Theme.tileBorder
				border.width: Theme.hairline

				Behavior on color { ColorAnimation { duration: Theme.animFast } }

				ListHighlight { selected: rowCard.selected }
				HoverSelect { onSelected: root.navRow = rowCard.index }

				MouseArea {
					id: area
					anchors.fill: parent
					hoverEnabled: true
					cursorShape: Qt.PointingHandCursor
					onClicked: root.activateRow(rowCard.index)
				}

				RowLayout {
					id: rowBody
					anchors.left: parent.left
					anchors.right: parent.right
					anchors.verticalCenter: parent.verticalCenter
					anchors.leftMargin: 12
					anchors.rightMargin: 8
					spacing: 10

					Rectangle {
						Layout.preferredWidth: 8
						Layout.preferredHeight: 8
						radius: 4
						color: rowCard.tone
						Layout.alignment: Qt.AlignVCenter
					}

					ColumnLayout {
						Layout.fillWidth: true
						spacing: 2

						RowLayout {
							Layout.fillWidth: true
							spacing: 6

							StyledText {
								Layout.fillWidth: true
								text: String(rowCard.modelData.name || rowCard.modelData.id || "Agent")
								font.bold: true
								elide: Text.ElideRight
							}

							StyledText {
								text: root.stateLabel(String(rowCard.modelData.state || ""))
								font.pixelSize: Theme.fontSizeSmall
								color: rowCard.tone
							}
						}

						StyledText {
							Layout.fillWidth: true
							visible: String(rowCard.modelData.summary || "") !== ""
							text: String(rowCard.modelData.summary || "")
							font.pixelSize: Theme.fontSizeSmall
							color: Theme.textDim
							elide: Text.ElideRight
						}
					}

					IconButton {
						implicitWidth: 26
						implicitHeight: 26
						icon: "x"
						iconSize: 14
						outlined: false
						onClicked: Modes.dismissAgent(String(rowCard.modelData.id || ""))
					}
				}
			}
		}
	}
}
