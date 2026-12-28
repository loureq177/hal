import "../.."
import "../../widgets"
import QtQuick
import QtQuick.Layouts

// Shell of the 2-column launcher panes (Settings, Shortcuts): a category rail, a divider, and a
// detail area with a quiet footer (what the row is on the left, key hints on the right).
// Children go in the detail area, above the footer.
Item {
	id: root

	property alias railView: rail
	property var items: []
	property string activeKey: ""
	property bool railVisible: true
	property bool railFocused: true
	property bool railDimmed: false
	property bool footerVisible: true
	property string footerDetail: ""
	property string footerHint: ""
	readonly property int footerHeight: Theme.controlHeightSmall + 10
	default property alias content: body.data

	signal picked(string key)

	RowLayout {
		anchors.fill: parent
		spacing: 0

		CategoryRail {
			id: rail
			visible: root.railVisible
			Layout.preferredWidth: 232
			Layout.fillHeight: true
			items: root.items
			activeKey: root.activeKey
			focused: root.railFocused
			dimmed: root.railDimmed
			onPicked: key => root.picked(key)
		}

		Rectangle {
			visible: root.railVisible
			Layout.preferredWidth: 1
			Layout.fillHeight: true
			Layout.leftMargin: 8
			Layout.rightMargin: 10
			color: Theme.tileBorder
		}

		Item {
			Layout.fillWidth: true
			Layout.fillHeight: true

			Item {
				id: body
				anchors.top: parent.top
				anchors.left: parent.left
				anchors.right: parent.right
				anchors.bottom: footerBar.top
				anchors.bottomMargin: root.footerVisible ? 4 : 0
			}

			Item {
				id: footerBar
				visible: root.footerVisible
				anchors.left: parent.left
				anchors.right: parent.right
				anchors.bottom: parent.bottom
				height: visible ? root.footerHeight : 0

				Rectangle {
					anchors.top: parent.top
					anchors.left: parent.left
					anchors.right: parent.right
					height: 1
					color: Theme.tileBorder
				}

				RowLayout {
					anchors.fill: parent
					anchors.topMargin: 4
					anchors.leftMargin: 6
					anchors.rightMargin: 6
					spacing: 12

					StyledText {
						Layout.fillWidth: true
						font.pixelSize: Theme.fontSizeTiny
						color: Theme.textDim
						elide: Text.ElideRight
						textFormat: Text.PlainText
						text: root.footerDetail
					}

					StyledText {
						visible: root.footerHint !== ""
						font.pixelSize: Theme.fontSizeTiny
						color: Theme.textMuted
						textFormat: Text.PlainText
						text: root.footerHint
					}
				}
			}
		}
	}
}
