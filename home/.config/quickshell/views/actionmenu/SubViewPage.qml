import "../.."
import "../../widgets"
import "../../widgets/Input.js" as ListNav
import QtQuick
import QtQuick.Layouts

// Shared shell for ActionsDrawer subviews: optional header with back button, title/subtitle,
// toggle switch, hairline divider, and a ColumnLayout body (scrolling automatically on compact screens).
FocusScope {
	id: page

	property string title: ""
	property string subtitle: ""
	property bool enabledState: false
	property bool isScanning: false
	property color tone: Theme.accentBlue
	property string toggleKey: ""
	property bool showHeader: true
	property bool showToggle: true
	property bool direct: false
	property int spacing: 12
	property bool fillHeight: false
	property int minHeight: 0
	property int maxHeight: 0
	default property alias body: bodyCol.data

	signal backRequested()
	signal toggleRequested()

	function handleBackKey(event): bool {
		if (!ListNav.back(event))
			return false;
		if (page.direct && (event.key === Qt.Key_Escape || event.key === Qt.Key_Q))
			return false;
		page.backRequested();
		return true;
	}

	function scrollToTop(): void {
		bodyFlick.contentY = 0;
	}

	function ensureVisible(item: Item): void {
		if (!item || bodyFlick.contentHeight <= bodyFlick.height)
			return;
		var top = item.mapToItem(bodyCol, 0, 0).y;
		var bottom = top + item.height;
		if (top < bodyFlick.contentY)
			bodyFlick.scroller.glideTo(top, Theme.animFast, false);
		else if (bottom > bodyFlick.contentY + bodyFlick.height)
			bodyFlick.scroller.glideTo(bottom - bodyFlick.height, Theme.animFast, false);
	}

	implicitHeight: {
		var head = page.showHeader ? headerRow.implicitHeight + headerRule.implicitHeight + 24 : 0;
		var h = head + bodyCol.implicitHeight;
		if (minHeight > 0)
			h = Math.max(minHeight, h);
		if (maxHeight > 0)
			h = Math.min(maxHeight, h);
		return h;
	}

	ColumnLayout {
		anchors.fill: parent
		spacing: 0

		RowLayout {
			id: headerRow
			visible: page.showHeader
			Layout.fillWidth: true
			Layout.preferredHeight: 40
			Layout.bottomMargin: 12
			spacing: 10

			IconButton {
				icon: "arrow-left"
				iconSize: 18
				hitPadding: 5
				onClicked: page.backRequested()
			}

			ColumnLayout {
				Layout.fillWidth: true
				Layout.minimumWidth: 0
				spacing: 0

				StyledText {
					Layout.fillWidth: true
					text: page.title
					font.pixelSize: Theme.fontSizeLarge
					font.bold: true
					elide: Text.ElideRight
				}

				StyledText {
					visible: page.subtitle !== ""
					Layout.fillWidth: true
					text: page.subtitle
					tabular: true
					font.pixelSize: Theme.fontSizeTiny
					color: page.isScanning ? Theme.accentBlue : Theme.textDim
					elide: Text.ElideRight
				}
			}

			HotkeyHint {
				visible: page.showToggle && page.toggleKey !== ""
				key: page.toggleKey
			}

			Toggle {
				visible: page.showToggle
				on: page.enabledState
				tone: page.tone
				interactive: true
				onToggled: page.toggleRequested()
			}
		}

		Rectangle {
			id: headerRule
			visible: page.showHeader
			Layout.fillWidth: true
			Layout.preferredHeight: 1
			Layout.bottomMargin: 12
			color: Theme.border
		}

		Scrollable {
			id: bodyFlick
			Layout.fillWidth: true
			Layout.fillHeight: true
			contentHeight: page.fillHeight ? height : bodyCol.implicitHeight
			interactive: !page.fillHeight && contentHeight > height + 1

			ColumnLayout {
				id: bodyCol
				width: bodyFlick.width
				height: page.fillHeight ? bodyFlick.height : implicitHeight
				spacing: page.spacing
			}
		}
	}
}
