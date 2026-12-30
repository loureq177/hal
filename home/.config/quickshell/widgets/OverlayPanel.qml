import ".."
import "Input.js" as Pointer
import Quickshell.Wayland
import QtQuick

// Fullscreen modal overlay window extending StandbyWindow: handles shown/progress fade,
// exclusive keyboard focus, pointer-hold on open, GPU boost, lock dismissal, and FocusScope stage.
StandbyWindow {
	id: root

	property string panelName: ""
	property string boostKey: panelName
	property bool shown: panelName !== "" && Panels.active === panelName
	property bool dimBackdrop: false
	property bool autoDismiss: true
	property bool closeOnLock: true
	property bool holdPointer: true
	property bool syncScreen: true
	property int openDuration: Theme.animNormal
	property int closeDuration: Theme.animFast
	property real progress: 0
	readonly property bool animating: fadeAnim.running
	readonly property alias stage: stageScope
	default property alias content: stageScope.data

	signal opened(string mode, var params)
	signal keyPressed(var event)

	open: (!closeOnLock || !Panels.locked) && (shown || progress > 0)
	backdropOpacity: dimBackdrop ? progress : 0
	backdropEnabled: panelName !== "" && shown
	onBackdropPressed: {
		if (autoDismiss && panelName !== "")
			Panels.close(panelName);
	}
	WlrLayershell.keyboardFocus: shown ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
	WlrLayershell.namespace: "quickshell"

	function focusStage(): void {
		stageScope.forceActiveFocus();
	}

	onAnimatingChanged: {
		if (boostKey !== "")
			System.boostGpu(boostKey, animating);
	}
	Component.onDestruction: {
		if (boostKey !== "")
			System.boostGpu(boostKey, false);
	}

	function startFade(): void {
		fadeAnim.stop();
		fadeAnim.to = shown ? 1 : 0;
		fadeAnim.duration = shown ? openDuration : closeDuration;
		fadeAnim.easing.type = shown ? Easing.BezierSpline : Easing.InCubic;
		fadeAnim.start();
	}

	onSurfaceReadyChanged: {
		if (surfaceReady && shown)
			startFade();
	}

	onShownChanged: {
		if (shown) {
			if (syncScreen)
				screen = Panels.screen;
			if (holdPointer)
				Pointer.hold(openDuration);
			if (!surfaceReady) {
				fadeAnim.stop();
				return;
			}
		}
		startFade();
	}

	NumberAnimation {
		id: fadeAnim
		target: root
		property: "progress"
		easing.bezierCurve: Theme.easeOutQuint
	}

	Connections {
		target: Panels
		function onLockedChanged() {
			if (root.closeOnLock && Panels.locked) {
				fadeAnim.stop();
				root.progress = 0;
			}
		}
		function onOpened(name, mode, params) {
			if (root.panelName !== "" && name === root.panelName)
				root.opened(mode, params);
		}
	}

	FocusScope {
		id: stageScope
		width: root.fullWidth
		height: root.fullHeight
		visible: root.open
		focus: true
		opacity: root.progress
		Keys.onPressed: event => root.keyPressed(event)
	}
}
