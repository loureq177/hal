import ".."
import "../LockHudModel.js" as LockHudModel
import QtQuick

// Bottom-right contextual lock-screen status HUD aligned with CornerClock's visual baseline.
// Renders nothing when idle on single-layout desktops and shows only active contextual chips
// (active sleep-blocking work, privacy-safe unread count, multi-layout code, laptop battery).
Column {
	id: root

	property real uiFade: 1
	property real inputReveal: 0
	property bool unlocking: false
	property bool pulseActive: false
	property bool capsLock: false
	property bool inputOpen: false

	property bool batteryPresent: false
	property int batteryPercent: 0
	property bool batteryPlugged: false
	property bool batteryCharging: false
	property bool batteryCareHeld: false

	property int unreadCount: 0
	property string workingLabel: ""
	property string layoutCode: ""
	property string pendingPowerLabel: ""
	property bool pendingPowerDanger: false

	readonly property var batteryInfo: LockHudModel.formatBattery(
		batteryPresent, batteryPercent, batteryPlugged, batteryCharging, batteryCareHeld
	)
	readonly property string unreadText: LockHudModel.formatUnreadCount(unreadCount)
	readonly property bool hasPendingPower: pendingPowerLabel !== ""
	readonly property bool hasWorking: !hasPendingPower && workingLabel !== ""
	readonly property bool hasUnread: unreadText !== ""
	readonly property bool hasLayout: layoutCode !== ""
	readonly property bool hasBattery: batteryInfo !== null
	readonly property bool hasAnyChip: hasWorking || hasUnread || hasLayout || hasBattery
	readonly property bool showCaps: capsLock && !inputOpen

	readonly property string batteryTone: batteryInfo ? batteryInfo.tone : "normal"
	readonly property color batteryColor: batteryTone === "critical" ? Theme.critical
		: batteryTone === "warning" ? Theme.warning
		: Theme.textMain
	readonly property color batteryIconColor: batteryTone === "charging" ? Theme.accentGreen : batteryColor
	readonly property bool batteryTinted: batteryTone === "warning" || batteryTone === "critical"

	anchors.right: parent.right
	anchors.bottom: parent.bottom
	anchors.rightMargin: 60
	anchors.bottomMargin: 56
	spacing: 10

	visible: (hasAnyChip || showCaps || hasPendingPower) && opacity > 0.005
	opacity: uiFade * (1.0 - 0.18 * inputReveal)
	transform: Translate {
		y: Math.round((1 - root.uiFade) * (root.unlocking ? 18 : 24))
	}

	component StatusChip: Item {
		id: chip

		property bool tinted: false
		property color toneColor: Theme.accentBlue
		default property alias content: innerRow.data

		implicitWidth: innerRow.implicitWidth + 22
		implicitHeight: 30
		width: implicitWidth
		height: implicitHeight

		Squircle {
			anchors.fill: parent
			radius: Theme.roundingElement
			color: chip.tinted
				? Qt.tint(Theme.alpha(Theme.bgMain, 0.80), Theme.tint(chip.toneColor))
				: Theme.alpha(Theme.bgMain, 0.76)
			borderColor: chip.tinted
				? Theme.tintBorder(chip.toneColor)
				: Theme.alpha(Theme.textMain, 0.12)
			borderWidth: 1
		}

		Row {
			id: innerRow
			anchors.centerIn: parent
			spacing: 6
		}
	}

	// Quiet pending deferred power notice (aligned above Caps Lock / status row).
	Item {
		anchors.right: parent.right
		width: pendingPowerText.implicitWidth
		height: pendingPowerText.implicitHeight
		visible: root.hasPendingPower
		opacity: 1.0 - 0.4 * root.inputReveal

		Halo {
			anchors.fill: pendingPowerText
			source: pendingPowerText
		}

		StyledText {
			id: pendingPowerText
			text: root.pendingPowerLabel
			font.family: Theme.fontMono
			font.pixelSize: Theme.fontSizeSmall
			color: root.pendingPowerDanger ? Theme.critical : Theme.warning
		}
	}

	// Quiet bottom-right Caps Lock notice at rest (above the status row so they never overlap).
	Item {
		anchors.right: parent.right
		width: capsLabel.implicitWidth
		height: capsLabel.implicitHeight
		visible: root.showCaps
		opacity: 1.0 - 0.4 * root.inputReveal

		Halo {
			anchors.fill: capsLabel
			source: capsLabel
		}

		StyledText {
			id: capsLabel
			text: "Caps Lock"
			font.family: Theme.fontMono
			font.pixelSize: Theme.fontSizeSmall
			color: Theme.warning
		}
	}

	Row {
		anchors.right: parent.right
		visible: root.hasAnyChip
		spacing: 8

		// Active sleep-blocking task / agent chip.
		StatusChip {
			visible: root.hasWorking

			Rectangle {
				id: workDot
				anchors.verticalCenter: parent.verticalCenter
				width: 6
				height: 6
				radius: 3
				color: Theme.accentGreen
				opacity: 0.9

				SequentialAnimation on opacity {
					running: root.pulseActive && root.hasWorking
					loops: Animation.Infinite
					NumberAnimation { from: 0.95; to: 0.30; duration: 1050; easing.type: Easing.InOutSine }
					NumberAnimation { from: 0.30; to: 0.95; duration: 1050; easing.type: Easing.InOutSine }
				}
			}

			StyledText {
				anchors.verticalCenter: parent.verticalCenter
				text: root.workingLabel
				mono: true
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textMain
			}
		}

		// Privacy-safe unread notification badge (count only, never titles or bodies).
		StatusChip {
			visible: root.hasUnread

			LineIcon {
				anchors.verticalCenter: parent.verticalCenter
				name: "bell"
				size: 14
				color: Theme.accentBlue
			}

			StyledText {
				anchors.verticalCenter: parent.verticalCenter
				text: root.unreadText
				mono: true
				tabular: true
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textStrong
			}
		}

		// Multi-layout keyboard code (invisible for single-layout configurations).
		StatusChip {
			visible: root.hasLayout

			LineIcon {
				anchors.verticalCenter: parent.verticalCenter
				name: "keyboard"
				size: 14
				color: Theme.textDim
			}

			StyledText {
				anchors.verticalCenter: parent.verticalCenter
				text: root.layoutCode
				mono: true
				font.bold: true
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textMain
			}
		}

		// Laptop battery status (hidden on desktops without a battery).
		StatusChip {
			visible: root.hasBattery
			tinted: root.batteryTinted
			toneColor: root.batteryColor

			LineIcon {
				anchors.verticalCenter: parent.verticalCenter
				name: root.batteryInfo ? root.batteryInfo.icon : ""
				size: 14
				color: root.batteryIconColor
			}

			StyledText {
				anchors.verticalCenter: parent.verticalCenter
				text: root.batteryInfo ? root.batteryInfo.label : ""
				mono: true
				tabular: true
				font.pixelSize: Theme.fontSizeSmall
				color: root.batteryColor
			}
		}
	}
}
