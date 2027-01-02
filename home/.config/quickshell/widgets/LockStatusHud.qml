pragma ComponentBehavior: Bound
import ".."
import "../LockHudModel.js" as LockHudModel
import QtQuick

// Bottom-right contextual lock-screen status HUD aligned with CornerClock's visual baseline.
// Renders nothing when idle on single-layout desktops and shows only active contextual chips
// (privacy-safe AI-agent counts, active sleep-blocking work, unread count, layout code, battery).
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
	property int agentsWorking: 0
	property int agentsNeedsYou: 0
	property int agentsDone: 0
	property string workingLabel: ""
	property string layoutCode: ""
	property string pendingPowerLabel: ""
	property bool pendingPowerDanger: false

	readonly property var batteryInfo: LockHudModel.formatBattery(
		batteryPresent, batteryPercent, batteryPlugged, batteryCharging, batteryCareHeld
	)
	readonly property var agentsInfo: LockHudModel.formatAgentsBadge(agentsWorking, agentsNeedsYou, agentsDone)
	readonly property string unreadText: LockHudModel.formatUnreadCount(unreadCount)
	readonly property bool hasPendingPower: pendingPowerLabel !== ""
	readonly property bool hasAgents: agentsInfo !== null
	readonly property bool hasWorking: !hasPendingPower && workingLabel !== ""
	readonly property bool hasUnread: unreadText !== ""
	readonly property bool hasLayout: layoutCode !== ""
	readonly property bool hasBattery: batteryInfo !== null
	readonly property bool hasAnyChip: hasAgents || hasWorking || hasUnread || hasLayout || hasBattery
	readonly property bool showCaps: capsLock && !inputOpen

	readonly property string agentsTone: agentsInfo ? agentsInfo.tone : "done"
	readonly property bool agentsTinted: agentsTone === "warning"
	readonly property bool agentsPulsing: agentsInfo ? agentsInfo.pulsing : false
	readonly property color agentsColor: agentsTone === "warning" ? Theme.warning
		: agentsTone === "working" ? Theme.textStrong
		: Theme.textMain
	readonly property color agentsIconColor: agentsTone === "warning" ? Theme.warning
		: agentsTone === "working" ? Theme.accentBlue
		: Theme.accentGreen

	readonly property string batteryTone: batteryInfo ? batteryInfo.tone : "normal"
	readonly property color batteryColor: batteryTone === "critical" ? Theme.critical
		: batteryTone === "warning" ? Theme.warning
		: Theme.textMain
	readonly property color batteryIconColor: batteryTone === "charging" ? Theme.accentGreen : batteryColor
	readonly property bool batteryTinted: batteryTone === "warning" || batteryTone === "critical"

	anchors.right: parent.right
	anchors.bottom: parent.bottom
	anchors.rightMargin: 60
	anchors.bottomMargin: 60
	spacing: 10

	visible: (hasAnyChip || showCaps || hasPendingPower) && opacity > 0.005
	opacity: uiFade * (1.0 - 0.18 * inputReveal)
	transform: Translate {
		y: Math.round((1 - root.uiFade) * (root.unlocking ? 18 : 24))
	}

	component HaloNotice: Item {
		id: notice

		property string text: ""
		property color color: Theme.warning

		anchors.right: parent.right
		width: noticeText.implicitWidth
		height: noticeText.implicitHeight
		opacity: 1.0 - 0.4 * root.inputReveal

		Halo {
			anchors.fill: noticeText
			source: noticeText
		}

		StyledText {
			id: noticeText
			text: notice.text
			font.family: Theme.fontMono
			font.pixelSize: Theme.fontSize
			color: notice.color
		}
	}

	component StatusChip: Item {
		id: chip

		property bool tinted: false
		property color toneColor: Theme.accentBlue
		property bool showDot: false
		property bool dotPulse: false
		property string icon: ""
		property color iconColor: Theme.textMain
		property string text: ""
		property color textColor: Theme.textMain
		property bool tabular: false
		property bool bold: false

		implicitWidth: innerRow.implicitWidth + 28
		implicitHeight: 38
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
			spacing: 8

			Rectangle {
				id: statusDot
				visible: chip.showDot
				anchors.verticalCenter: parent.verticalCenter
				width: 8
				height: 8
				radius: 4
				color: Theme.accentGreen
				opacity: 0.9

				SequentialAnimation on opacity {
					running: chip.visible && chip.showDot && chip.dotPulse
					loops: Animation.Infinite
					onRunningChanged: if (!running) statusDot.opacity = 0.9
					NumberAnimation { from: 0.95; to: 0.30; duration: 1050; easing.type: Easing.InOutSine }
					NumberAnimation { from: 0.30; to: 0.95; duration: 1050; easing.type: Easing.InOutSine }
				}
			}

			LineIcon {
				visible: chip.icon !== ""
				anchors.verticalCenter: parent.verticalCenter
				name: chip.icon
				size: 18
				color: chip.iconColor
			}

			StyledText {
				visible: chip.text !== ""
				anchors.verticalCenter: parent.verticalCenter
				text: chip.text
				mono: true
				tabular: chip.tabular
				font.bold: chip.bold
				font.pixelSize: Theme.fontSize
				color: chip.textColor
			}
		}
	}

	// Quiet pending deferred power notice (aligned above Caps Lock / status row).
	HaloNotice {
		visible: root.hasPendingPower
		text: root.pendingPowerLabel
		color: root.pendingPowerDanger ? Theme.critical : Theme.warning
	}

	// Quiet bottom-right Caps Lock notice at rest (above the status row so they never overlap).
	HaloNotice {
		visible: root.showCaps
		text: "Caps Lock"
	}

	Row {
		anchors.right: parent.right
		visible: root.hasAnyChip
		spacing: 10

		// Privacy-safe AI-agent status badge (counts only, never task titles or prompts).
		StatusChip {
			visible: root.hasAgents
			tinted: root.agentsTinted
			toneColor: Theme.warning
			showDot: root.agentsPulsing
			dotPulse: root.pulseActive
			icon: "bot"
			iconColor: root.agentsIconColor
			text: root.agentsInfo?.label ?? ""
			textColor: root.agentsColor
			tabular: true
		}

		// Active sleep-blocking task chip.
		StatusChip {
			visible: root.hasWorking
			showDot: true
			dotPulse: root.pulseActive
			text: root.workingLabel
		}

		// Privacy-safe unread notification badge (count only, never titles or bodies).
		StatusChip {
			visible: root.hasUnread
			icon: "bell"
			iconColor: Theme.accentBlue
			text: root.unreadText
			textColor: Theme.textStrong
			tabular: true
		}

		// Multi-layout keyboard code (invisible for single-layout configurations).
		StatusChip {
			visible: root.hasLayout
			icon: "keyboard"
			iconColor: Theme.textDim
			text: root.layoutCode
			bold: true
		}

		// Laptop battery status (hidden on desktops without a battery).
		StatusChip {
			visible: root.hasBattery
			tinted: root.batteryTinted
			toneColor: root.batteryColor
			icon: root.batteryInfo?.icon ?? ""
			iconColor: root.batteryIconColor
			text: root.batteryInfo?.label ?? ""
			textColor: root.batteryColor
			tabular: true
		}
	}
}
