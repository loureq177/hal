import ".."
import Quickshell
import Quickshell.Wayland
import QtQuick

// Panel-sized Wayland layer window kept mapped at 1x1 while closed so opening only resizes
// the surface (avoiding QRhi/Wayland teardown stalls) while keeping blurred surfaces small.
// Compositor dim_around lives on shell.qml's separate scrimWindow.
PanelWindow {
	id: root

	// What it holds is on screen, or on its way in or out.
	property bool open: false
	// Deferred 1x1 shrink runs on an idle render thread instead of behind the final swap.
	property bool sized: open
	property bool fullscreenSurface: false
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
	visible: open || !away
	// Overlay with order=1 (look.lua): stays below Bar/OSD/Toasts (order=0) and above scrim (Top / order=2).
	WlrLayershell.layer: WlrLayer.Overlay
	color: "transparent"
	exclusionMode: ExclusionMode.Ignore
	exclusiveZone: 0
	implicitWidth: sized ? Math.max(1, surfaceWidth) : 1
	implicitHeight: sized ? Math.max(1, surfaceHeight) : 1
	mask: open && WlrLayershell.keyboardFocus !== WlrKeyboardFocus.None ? null : clickThrough

	screen: Panels.screen

	anchors {
		top: fullscreenSurface
		left: fullscreenSurface
		bottom: fullscreenSurface && root.sized
		right: fullscreenSurface && root.sized
	}

	Region {
		id: clickThrough
	}

	onOpenChanged: {
		Panels.windowsShown += open ? 1 : -1;
		if (open) { shrinkDelay.stop(); sized = true; } else { shrinkDelay.restart(); screen = Panels.screen; }
		pointerFollows.interval = open ? Theme.animNormal : 40;
		pointerFollows.restart();
	}

	Timer { id: shrinkDelay; interval: 24; onTriggered: if (!root.open) root.sized = false }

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
