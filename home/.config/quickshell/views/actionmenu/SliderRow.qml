import "../.."
import "../../widgets"
import QtQuick
import QtQuick.Layouts

Rectangle {
	id: row

	property bool current: false
	property string icon: ""
	property string label: ""
	property bool ready: false
	property bool muted: false
	property real value: 0
	property bool showMeter: false
	property real level: 0
	property real displayLevel: 0
	property color tone: Theme.accentBlue
	property color levelTone: Theme.accentGreen

	onLevelChanged: {
		var target = muted ? 0 : Math.max(0, Math.min(1, level));
		meterAnim.stop();
		meterAnim.duration = target > displayLevel ? 70 : 240;
		meterAnim.to = target;
		meterAnim.start();
	}
	onMutedChanged: {
		if (muted) {
			meterAnim.stop();
			displayLevel = 0;
		}
	}

	NumberAnimation {
		id: meterAnim
		target: row
		property: "displayLevel"
		easing.type: Easing.OutCubic
	}
	property bool iconInteractive: false
	property int wheelStep: 5
	property string pageName: ""
	property string key: ""

	signal selectRequested()
	signal iconClicked()
	signal scrubbed(real v)
	signal pageRequested()

	Layout.fillWidth: true
	Layout.preferredHeight: row.showMeter ? 52 : 48
	radius: Theme.roundingElement
	color: "transparent"

	ListHighlight { selected: row.current }
	HoverSelect { onSelected: row.selectRequested() }

	MouseArea {
		anchors.fill: parent
		onClicked: row.selectRequested()
	}

	RowLayout {
		anchors.fill: parent
		anchors.leftMargin: 4
		anchors.rightMargin: 8
		spacing: 10
		z: 1

		IconButton {
			Layout.preferredWidth: 40
			Layout.preferredHeight: 40
			icon: row.icon
			iconSize: 22
			iconColor: row.muted ? Theme.textDim : row.tone
			outlined: row.iconInteractive
			enabled: row.iconInteractive
			opacity: row.ready ? 1.0 : 0.4
			onClicked: row.iconClicked()
		}

		ScrubSlider {
			id: sliderHit
			Layout.fillWidth: true
			Layout.preferredHeight: row.showMeter ? 52 : 48
			Layout.alignment: Qt.AlignVCenter
			enabled: row.ready
			opacity: row.ready ? 1.0 : 0.4
			fraction: Math.max(0, Math.min(100, row.value)) / 100
			accentColor: row.muted ? Theme.textDim : row.tone
			trackHeight: 14
			thumbSize: 18
			bordered: true
			highlighted: row.current
			trackOffsetY: row.showMeter ? -4 : 0
			onScrubStarted: row.selectRequested()
			onScrubbed: f => row.scrubbed(f * 100)

			Rectangle {
				visible: row.showMeter
				anchors.left: sliderHit.trackItem.left
				anchors.right: sliderHit.trackItem.right
				anchors.top: sliderHit.trackItem.bottom
				anchors.topMargin: 5
				height: 4
				radius: 2
				color: Theme.track
				clip: true

				Rectangle {
					anchors.left: parent.left
					anchors.top: parent.top
					anchors.bottom: parent.bottom
					width: parent.width * row.displayLevel
					radius: parent.radius
					color: row.muted ? "transparent" : (row.displayLevel > 0.88 ? Theme.warning : row.levelTone)
				}
			}
		}

		StyledText {
			Layout.preferredWidth: Math.round(56 * Theme.fontSizeSmall / 14)
			horizontalAlignment: Text.AlignRight
			elide: Text.ElideRight
			text: row.label
			tabular: true
			font.pixelSize: Theme.fontSizeSmall
			font.bold: true
		}

		HotkeyHint {
			key: row.key
			lit: row.current
		}

		// Kept empty on a row without a page so slider tracks stay aligned.
		IconButton {
			id: pageButton
			Layout.preferredWidth: 24
			Layout.preferredHeight: 40
			hitPadding: 8
			icon: "chevron-right"
			iconSize: 16
			iconColor: hovered || row.current ? Theme.textMain : Theme.textDim
			outlined: false
			enabled: row.pageName !== ""
			opacity: enabled ? 1 : 0
			onClicked: row.pageRequested()

			Tip {
				text: row.pageName + " · O"
				visible: pageButton.hovered
				x: pageButton.width - width
				y: pageButton.height + 6
			}
		}
	}

	WheelSteps {
		z: 1
		onStepped: delta => {
			if (row.ready)
				row.scrubbed(Math.max(0, Math.min(100, Math.round(row.value) - row.wheelStep * delta)));
		}
	}
}
