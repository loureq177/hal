import "../.."
import "../../widgets"
import "../../widgets/Input.js" as ListNav
import "."
import QtQuick
import QtQuick.Layouts

// Screen recording setup and live mid-recording controls for computer audio, microphone, and webcam.
SubViewPage {
	id: root

	readonly property bool customMode: Prefs.values.recordMode === "custom"
	readonly property bool portalCapture: Modes.recording ? Modes.recordingPortal : customMode

	title: "Record screen"
	subtitle: Modes.recording ? "Recording in progress"
		: customMode ? "Window, workspace or region" : "Current monitor"
	showToggle: false
	spacing: 6

	readonly property var modes: [
		{ key: "screen", label: "Screen", icon: "monitor", hotkey: "S" },
		{ key: "custom", label: "Custom", icon: "screen-share", hotkey: "C" }
	]
	readonly property var sources: [
		{ kind: "audio", text: "Computer audio", icon: "volume-2", hotkey: "A" },
		{ kind: "mic", text: "Microphone", icon: "mic", hotkey: "M" },
		{ kind: "cam", text: "Webcam", icon: "webcam", hotkey: "W" }
	]
	property int navRow: 0
	readonly property int modeOffset: Modes.recording ? 0 : 1
	readonly property int actionRow: modeOffset + sources.length
	readonly property int rowCount: actionRow + 1

	function setMode(mode: string): void {
		if (!Modes.recording)
			Prefs.set("recordMode", mode === "custom" ? "custom" : "screen");
	}

	function nextMode(): void {
		setMode(customMode ? "screen" : "custom");
	}

	function flip(kind: string): void {
		if (kind === "cam" && portalCapture)
			return;
		var cur = kind === "audio" ? Modes.recordingAudio : kind === "mic" ? Modes.recordingMic : Modes.recordingCam;
		Modes.setRecordSource(kind, !cur);
	}

	function triggerAction(): void {
		if (Modes.recording)
			Modes.stopRecording();
		else
			Modes.startRecording();
	}

	onVisibleChanged: {
		if (visible)
			navRow = 0;
	}
	onRowCountChanged: {
		if (navRow >= rowCount)
			navRow = Math.max(0, rowCount - 1);
	}

	Keys.onPressed: event => {
		var key = event.key;
		var row = ListNav.step(event, rowCount, navRow);
		if (row >= 0) {
			navRow = row;
		} else if ((key === Qt.Key_Tab || key === Qt.Key_Backtab) && !Modes.recording) {
			event.isAutoRepeat || root.nextMode();
		} else if (key === Qt.Key_S && !Modes.recording) {
			event.isAutoRepeat || root.setMode("screen");
		} else if (key === Qt.Key_C && !Modes.recording) {
			event.isAutoRepeat || root.setMode("custom");
		} else if (key === Qt.Key_A) {
			event.isAutoRepeat || root.flip("audio");
		} else if (key === Qt.Key_M) {
			event.isAutoRepeat || root.flip("mic");
		} else if (key === Qt.Key_W) {
			event.isAutoRepeat || root.flip("cam");
		} else if (key === Qt.Key_Space) {
			if (!event.isAutoRepeat) {
				if (!Modes.recording && navRow === 0)
					root.nextMode();
				else if (navRow < actionRow)
					root.flip(sources[navRow - modeOffset].kind);
				else
					root.triggerAction();
			}
		} else if (key === Qt.Key_Return || key === Qt.Key_Enter) {
			event.isAutoRepeat || root.triggerAction();
		} else if (ListNav.back(event)) {
			root.backRequested();
		} else {
			return;
		}
		event.accepted = true;
	}

	// Capture target: current monitor immediately, or Hyprland's portal picker (window, workspace, region).
	PillBar {
		visible: !Modes.recording
		Layout.fillWidth: true
		model: root.modes
		activeKey: root.customMode ? "custom" : "screen"
		rowSelected: !Modes.recording && root.navRow === 0
		filled: true
		useHoverSelect: true
		pillHeight: Theme.rowHeightDrawer
		pillRadius: Theme.roundingElement
		spacing: 6
		onRowHovered: root.navRow = 0
		onPicked: (idx, item) => {
			root.navRow = 0;
			root.setMode(item.key);
		}
	}

	Rectangle {
		visible: !Modes.recording
		Layout.fillWidth: true
		Layout.topMargin: 4
		Layout.bottomMargin: 4
		Layout.preferredHeight: 1
		color: Theme.border
	}

	Repeater {
		model: root.sources

		delegate: ActionRow {
			id: opt

			required property var modelData
			required property int index
			readonly property int rowIndex: root.modeOffset + index
			readonly property bool disabled: modelData.kind === "cam" && root.portalCapture
			readonly property bool on: modelData.kind === "audio" ? Modes.recordingAudio
				: modelData.kind === "mic" ? Modes.recordingMic : (!disabled && Modes.recordingCam)

			selected: root.navRow === rowIndex
			interactive: !disabled
			rightMargin: 4
			opacity: disabled ? 0.42 : 1.0

			Behavior on opacity { NumberAnimation { duration: Theme.animFast } }

			onSelectRequested: root.navRow = opt.rowIndex
			onClicked: {
				root.navRow = opt.rowIndex;
				root.flip(opt.modelData.kind);
			}

			LineIcon {
				name: opt.modelData.icon
				size: 18
				color: opt.on ? (Modes.recording ? Theme.critical : Theme.accentBlue) : Theme.textDim
			}

			StyledText {
				Layout.fillWidth: true
				text: opt.modelData.text
				color: opt.on ? Theme.textMain : Theme.textDim
				elide: Text.ElideRight
			}

			HotkeyHint {
				visible: !opt.disabled
				key: opt.modelData.hotkey
				lit: opt.selected
			}

			Toggle {
				on: opt.on
				tone: Modes.recording ? Theme.critical : Theme.accentBlue
				interactive: !opt.disabled
				onToggled: {
					root.navRow = opt.rowIndex;
					root.flip(opt.modelData.kind);
				}
			}
		}
	}

	Item {
		Layout.fillWidth: true
		Layout.topMargin: 6
		Layout.preferredHeight: Theme.rowHeightDrawer

		TextButton {
			anchors.fill: parent
			primary: !Modes.recording
			danger: Modes.recording
			icon: Modes.recording ? "circle-stop" : "video"
			text: Modes.recording ? "Stop recording" : "Start recording"
			key: "Enter"
			onClicked: root.triggerAction()

			ListHighlight {
				selected: root.navRow === root.actionRow
			}
			HoverSelect {
				onSelected: root.navRow = root.actionRow
			}
		}
	}
}
