import "../.."
import "../../widgets"
import QtQuick
import QtQuick.Layouts
import Quickshell.Widgets

Rectangle {
	id: row

	property bool current: false
	property bool pill: false
	property string title: ""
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
	Layout.preferredHeight: row.pill ? 36 : (row.showMeter ? 52 : 48)
	radius: Theme.roundingElement
	color: row.pill ? Theme.raised : "transparent"
	clip: row.pill

	// Slim full-height filled track for ActionsDrawer's pill sliders.
	ClippingRectangle {
		visible: row.pill
		anchors.fill: parent
		radius: Theme.roundingElement
		color: "transparent"

		Rectangle {
			anchors.left: parent.left
			anchors.top: parent.top
			anchors.bottom: parent.bottom
			width: row.ready ? Math.round(parent.width * Math.max(0, Math.min(1, row.value / 100))) : 0
			radius: Theme.roundingElement
			color: Theme.alpha(row.tone, row.muted ? 0.10 : 0.24)

			Behavior on width {
				enabled: !pillDrag.pressed
				NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
			}
		}
	}

	ListHighlight { selected: row.current }
	HoverSelect { onSelected: row.selectRequested() }

	MouseArea {
		id: pillDrag
		anchors.fill: parent
		cursorShape: row.pill && row.ready ? Qt.SizeHorCursor : Qt.ArrowCursor
		function scrubAt(px: real): void {
			if (!row.pill || !row.ready || width <= 0)
				return;
			row.scrubbed(Math.max(0, Math.min(100, Math.round((px / width) * 100))));
		}
		onPressed: mouse => {
			row.selectRequested();
			if (row.pill)
				scrubAt(mouse.x);
		}
		onPositionChanged: mouse => {
			if (row.pill && pressed)
				scrubAt(mouse.x);
		}
	}

	RowLayout {
		visible: row.pill
		anchors.fill: parent
		anchors.leftMargin: 5
		anchors.rightMargin: 5
		spacing: 8
		z: 1

		IconButton {
			Layout.preferredWidth: 26
			Layout.preferredHeight: 26
			icon: row.icon
			iconSize: 16
			iconColor: row.muted ? Theme.critical : Theme.textMain
			outlined: false
			enabled: row.iconInteractive
			opacity: row.ready ? 1.0 : 0.4
			onClicked: row.iconClicked()
		}

		StyledText {
			Layout.fillWidth: true
			text: row.title
			font.pixelSize: Theme.fontSizeSmall
			font.bold: true
			color: row.ready ? Theme.textMain : Theme.textDim
			elide: Text.ElideRight
		}

		Rectangle {
			id: pillPageBtn
			Layout.preferredHeight: 26
			Layout.preferredWidth: pillPageRow.implicitWidth + 12
			radius: Theme.roundingSubtle
			color: pillPageArea.containsMouse ? Theme.alpha(Theme.textMain, 0.08) : "transparent"

			Row {
				id: pillPageRow
				anchors.centerIn: parent
				spacing: 5

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					text: row.label
					tabular: true
					font.pixelSize: Theme.fontSizeSmall
					color: pillPageArea.containsMouse || row.current ? Theme.textMain : Theme.textDim
				}

				HotkeyHint {
					anchors.verticalCenter: parent.verticalCenter
					key: row.key
					lit: row.current || pillPageArea.containsMouse
				}

				LineIcon {
					visible: row.pageName !== ""
					anchors.verticalCenter: parent.verticalCenter
					name: "chevron-right"
					size: 14
					color: pillPageArea.containsMouse || row.current ? Theme.textMain : Theme.textDim
				}
			}

			MouseArea {
				id: pillPageArea
				anchors.fill: parent
				enabled: row.pageName !== ""
				hoverEnabled: true
				cursorShape: Qt.PointingHandCursor
				onClicked: {
					row.selectRequested();
					row.pageRequested();
				}
			}

			Tip {
				text: row.pageName + " · O"
				visible: pillPageArea.containsMouse && row.pageName !== ""
				x: pillPageBtn.width - width
				y: pillPageBtn.height + 6
			}
		}
	}

	RowLayout {
		visible: !row.pill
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
