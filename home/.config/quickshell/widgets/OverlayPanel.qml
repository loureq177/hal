import ".."
import "Input.js" as Pointer
import Quickshell.Wayland
import QtQuick

// Panel-sized modal overlay window extending StandbyWindow: handles shown/progress fade,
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
	// Bottom gap for WhichKey hints when this panel owns the bottom edge; 0 uses the bar margin.
	property int hintBottomOffset: 0
	readonly property bool animating: fadeAnim.running
	readonly property alias stage: stageScope
	default property alias content: stageScope.data

	signal opened(string mode, var params)
	signal keyPressed(var event)

	open: (!closeOnLock || !Panels.locked) && (shown || progress > 0)
	onBackdropPressed: {
		if (autoDismiss && panelName !== "")
			Panels.close(panelName);
	}
	WlrLayershell.keyboardFocus: shown ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
	WlrLayershell.namespace: fullscreenSurface ? "quickshell-noblur" : (dimBackdrop ? "quickshell-dim" : "quickshell-panel")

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

	onShownChanged: {
		if (shown) {
			if (syncScreen)
				screen = Panels.screen;
			if (holdPointer)
				Pointer.hold(openDuration);
		}
		fadeAnim.stop();
		fadeAnim.to = shown ? 1 : 0;
		fadeAnim.duration = shown ? openDuration : closeDuration;
		fadeAnim.easing.type = shown ? Easing.BezierSpline : Easing.InCubic;
		fadeAnim.start();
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
		function onDismissRequested() {
			if (root.shown)
				root.backdropPressed();
		}
	}

	FocusScope {
		id: stageScope
		anchors.fill: parent
		visible: root.open
		focus: true
		opacity: root.progress
		Keys.onPressed: event => root.keyPressed(event)
	}
}
