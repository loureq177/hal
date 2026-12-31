import ".."
import Quickshell
import Quickshell.Wayland
import QtQuick

// Panel-sized Wayland layer window (unmapped while closed so compositor dim_around clears
// immediately and blurred surfaces stay small enough for full refresh rate on multi-GPU displays).
// Fullscreen mode is reserved for non-blurred overlays (RecordOverlay).
PanelWindow {
	id: root

	// What it holds is on screen, or on its way in or out.
	property bool open: false
	property bool fullscreenSurface: false
	property bool unmapWhenClosed: !fullscreenSurface
	// Full monitor logical dimensions for card sizing and clamping.
	readonly property int fullWidth: screen?.width ?? 0
	readonly property int fullHeight: screen?.height ?? 0
	property int surfaceWidth: fullWidth
	property int surfaceHeight: fullHeight

	// Panels.screen, where it waits: its own `screen` would loop, as mapping sets that.
	readonly property bool covered: Hypr.fullscreenOn(Panels.screen)
	property bool away: covered
	onCoveredChanged: {
		if (covered)
			away = true;
		else
			comeBack.restart();
	}
	visible: unmapWhenClosed ? open : (open || !away)
	// Under the bar, so it stays what the pointer is on; over a fullscreen window the bar is gone.
	WlrLayershell.layer: covered ? WlrLayer.Overlay : WlrLayer.Top
	color: "transparent"
	exclusionMode: ExclusionMode.Ignore
	exclusiveZone: 0
	implicitWidth: open ? Math.max(1, surfaceWidth) : 1
	implicitHeight: open ? Math.max(1, surfaceHeight) : 1
	mask: open && WlrLayershell.keyboardFocus !== WlrKeyboardFocus.None ? null : clickThrough

	screen: Panels.screen

	anchors {
		top: fullscreenSurface
		left: fullscreenSurface
		bottom: fullscreenSurface && root.open
		right: fullscreenSurface && root.open
	}

	Region {
		id: clickThrough
	}

	onOpenChanged: {
		Panels.windowsShown += open ? 1 : -1;
		if (!open)
			screen = Panels.screen;
		pointerFollows.interval = open ? Theme.animNormal : 40;
		pointerFollows.restart();
	}

	Timer {
		id: comeBack
		interval: Theme.animNormal + 100
		onTriggered: root.away = root.covered
	}

	// A resting pointer stays with the surface it was on, though another now lies under it:
	// the next click would go nowhere. Every panel grows and shrinks here, so all are covered.
	Timer {
		id: pointerFollows
		interval: 40
		onTriggered: Hypr.refreshPointer()
	}

	Component.onDestruction: {
		if (open)
			Panels.windowsShown -= 1;
	}

	signal backdropPressed()

	MouseArea {
		anchors.fill: parent
		z: -1
		enabled: root.open && root.WlrLayershell.keyboardFocus !== WlrKeyboardFocus.None
		onPressed: root.backdropPressed()
	}

	Connections {
		target: Panels
		function onScreenChanged() {
			if (!root.open || !Panels.hasScreen(root.screen))
				root.screen = Panels.screen;
		}
	}
}
