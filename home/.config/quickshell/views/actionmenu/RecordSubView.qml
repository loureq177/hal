import "../.."
import "../../widgets"
import "../../widgets/Input.js" as ListNav
import "."
import Quickshell
import QtQuick
import QtQuick.Layouts

// Screen recording setup and live mid-recording controls for computer audio, microphone, and webcam.
SubViewPage {
	id: root

	readonly property bool customMode: Prefs.values.recordMode === "custom"
	readonly property bool portalCapture: Modes.recording ? Modes.recordingPortal : customMode
	readonly property bool showCamDevice: !portalCapture && Modes.recordingCam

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
	property var cameras: []
	readonly property var camChoices: {
		var autoCam = cameras.find(c => c.ready) ?? cameras[0] ?? null;
		var list = [{
			device: "auto",
			label: autoCam ? "Auto (" + autoCam.name + ")" : "Auto",
			virtual: false,
			ready: !!(autoCam && autoCam.ready)
		}];
		for (var i = 0; i < cameras.length; i++) {
			var c = cameras[i];
			list.push({
				device: c.device,
				label: c.name + (c.virtual && !c.ready ? " · standby" : ""),
				virtual: !!c.virtual,
				ready: !!c.ready
			});
		}
		var cur = Prefs.values.recordCamDevice || "auto";
		if (cur !== "auto" && !list.some(x => x.device === cur))
			list.push({ device: cur, label: cur.replace(/^\/dev\//, "") + " · offline", virtual: false, ready: false });
		return list;
	}
	readonly property var activeCam: camChoices.find(c => c.device === (Prefs.values.recordCamDevice || "auto")) ?? camChoices[0]

	property int navRow: 0
	readonly property int modeOffset: Modes.recording ? 0 : 1
	readonly property int camDeviceRow: showCamDevice ? modeOffset + sources.length : -1
	readonly property int actionRow: modeOffset + sources.length + (showCamDevice ? 1 : 0)
	readonly property int rowCount: actionRow + 1

	function refreshCameras(): void {
		camLister.runJson(["python3", Quickshell.env("HOME") + "/.local/lib/dotfiles/webcam-overlay.py", "--list"], {
			onOk: list => { if (Array.isArray(list)) root.cameras = list; },
			onErr: () => { root.cameras = []; }
		});
	}

	function stepCamera(delta: int): void {
		if (camChoices.length <= 1) {
			refreshCameras();
			return;
		}
		var cur = Prefs.values.recordCamDevice || "auto";
		var idx = camChoices.findIndex(c => c.device === cur);
		var next = (((idx < 0 ? 0 : idx) + delta) % camChoices.length + camChoices.length) % camChoices.length;
		Modes.setRecordCamDevice(camChoices[next].device);
	}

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
		if (visible) {
			navRow = 0;
			refreshCameras();
		}
	}
	onShowCamDeviceChanged: {
		if (visible && showCamDevice)
			refreshCameras();
	}
	onRowCountChanged: {
		if (navRow >= rowCount)
			navRow = Math.max(0, rowCount - 1);
	}

	CommandRunner {
		id: camLister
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
		} else if (key === Qt.Key_D && root.showCamDevice) {
			event.isAutoRepeat || root.stepCamera(1);
		} else if (navRow === root.camDeviceRow && (key === Qt.Key_Left || key === Qt.Key_H)) {
			event.isAutoRepeat || root.stepCamera(-1);
		} else if (navRow === root.camDeviceRow && (key === Qt.Key_Right || key === Qt.Key_L)) {
			event.isAutoRepeat || root.stepCamera(1);
		} else if (key === Qt.Key_Space) {
			if (!event.isAutoRepeat) {
				if (!Modes.recording && navRow === 0)
					root.nextMode();
				else if (navRow === root.camDeviceRow)
					root.stepCamera(1);
				else if (navRow < modeOffset + sources.length)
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

	ActionRow {
		id: camRow

		visible: root.showCamDevice
		selected: root.navRow === root.camDeviceRow
		leftMargin: 24
		rightMargin: 8

		onSelectRequested: root.navRow = root.camDeviceRow
		onClicked: {
			root.navRow = root.camDeviceRow;
			root.stepCamera(1);
		}

		LineIcon {
			name: root.activeCam.virtual ? "smartphone" : "camera"
			size: 16
			color: root.activeCam.ready ? (Modes.recording ? Theme.critical : Theme.accentBlue) : Theme.textDim
		}

		StyledText {
			text: "Device"
			font.pixelSize: Theme.fontSizeSmall
			color: Theme.textDim
		}

		StyledText {
			Layout.fillWidth: true
			horizontalAlignment: Text.AlignRight
			text: root.activeCam.label
			font.pixelSize: Theme.fontSizeSmall
			color: root.activeCam.ready ? Theme.textMain : Theme.textDim
			elide: Text.ElideRight
		}

		HotkeyHint {
			visible: root.camChoices.length > 1
			key: "D"
			lit: camRow.selected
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
