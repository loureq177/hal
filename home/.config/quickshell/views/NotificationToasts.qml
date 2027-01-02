pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import Quickshell
import Quickshell.Wayland
import QtQuick

// The newest notifications, under the right end of the bar, while no panel
// is open: a panel that opens puts them away for good.
PanelWindow {
	id: win

	readonly property bool shown: Notifications.toasts.count > 0 && Panels.active === ""
	readonly property bool barBottom: Prefs.values.barPosition === "bottom"
	readonly property int offscreen: Theme.toastWidth + Theme.panelMargin + 32
	property int slide: offscreen
	// Above the screen's bottom as far as the cards are below the windows' top.
	readonly property int room: height - Theme.panelTop - Theme.panelMargin

	// Track overflowed toast nids locally so removal animation state never lives in Notifications.
	property var overflowIds: ({})
	Connections {
		target: Notifications
		function onToastOverflowed(nid) {
			win.overflowIds[nid] = true;
		}
	}

	// The oldest that would cross the bottom go at once; the newest stays.
	function fit(): void {
		var bottom = 0;
		for (var i = 0; i < Notifications.toasts.count; i++) {
			var card = stack.itemAtIndex(i);
			if (!card)
				return;
			bottom += (i > 0 ? stack.spacing : 0) + card.height;
			if (i > 0 && bottom > room) {
				Notifications.overflowToasts(i);
				return;
			}
		}
	}
	onRoomChanged: Qt.callLater(fit)

	visible: shown || slideAnim.running
	color: "transparent"
	exclusionMode: ExclusionMode.Ignore
	exclusiveZone: 0

	WlrLayershell.layer: WlrLayer.Overlay
	WlrLayershell.namespace: "quickshell"

	screen: Panels.screen

	Connections {
		target: Panels
		function onScreenChanged() {
			if (!win.shown || !Panels.hasScreen(win.screen))
				win.screen = Panels.screen;
		}
	}

	// Right-edge strip sized to toast width + slide/shadow headroom (never fullscreen blur).
	anchors {
		top: true
		bottom: true
		right: true
	}
	implicitWidth: Theme.toastWidth + Theme.panelMargin + 64

	mask: Region {
		item: win.shown ? stack : null
	}

	// Taken when they come in, kept while they leave.
	onShownChanged: {
		if (shown)
			screen = Panels.screen;
		else
			overflowIds = ({});
		if (shown)
			slideAnim.run(0, Theme.animNormal, "easeOutQuint", false);
		else if (Panels.active !== "") {
			// A panel opens, maybe a drawer into the same spot: leave at once.
			slideAnim.stop();
			win.slide = win.offscreen;
		} else
			slideAnim.run(win.offscreen, Theme.animNormal, "inCubic", false);
	}

	readonly property bool animating: slideAnim.running
	onAnimatingChanged: System.boostGpu("toasts", animating)
	Component.onDestruction: System.boostGpu("toasts", false)

	VsyncAnim {
		id: slideAnim
		host: stack
		target: win
		property: "slide"
	}

	// Nothing shows past the far edge, not for the frame before fit() takes it.
	Item {
		y: win.barBottom ? Theme.panelMargin : 0
		width: win.width
		height: win.barBottom ? win.room : Theme.panelTop + win.room
		clip: true

		ListView {
			id: stack
			x: win.width - width - Theme.panelMargin + win.slide
			y: win.barBottom ? parent.height - height : Theme.panelTop
			width: Theme.toastWidth
			height: contentHeight
			onCountChanged: Qt.callLater(win.fit)
			interactive: false
			cacheBuffer: 0
			spacing: 12
			model: Notifications.toasts

			delegate: NotificationCard {
				id: card
				required property int timeout
				required property double shownAt
				required property bool held
				// 0 to 1 as an overflowed card sinks away under the others.
				property real sink: 0

				width: stack.width
				isToast: true
				toastTimeout: timeout
				toastShownAt: shownAt
				toastHeld: held
				// A picture loads late: the card grows after it came.
				onHeightChanged: Qt.callLater(win.fit)
				onHoveredChanged: Notifications.holdToast(nid, hovered)
				onActivated: Notifications.activate(nid)
				onDismissed: Notifications.dismiss(nid)

				transform: [sinkScale, sinkDrop]
				readonly property Scale sinkScale: Scale {
					origin.x: card.width / 2
					origin.y: card.height
					xScale: 1 - 0.12 * card.sink
					yScale: 1 - 0.12 * card.sink
				}
				readonly property Translate sinkDrop: Translate {
					y: 24 * card.sink
				}

				// Not view transitions: an `add` one stops the view placing the card, a `remove` one
				// is skipped for the top card (the view's bounds move first). Hold the slide briefly
				// while a screenshot decodes so the card arrives already at full size.
				property bool entered: false
				function startEnter(): void {
					if (entered)
						return;
					entered = true;
					enterWait.stop();
					enter.start();
				}
				opacity: 0
				Component.onCompleted: {
					if (card.pictureLoading)
						enterWait.start();
					else
						startEnter();
				}
				onPictureLoadingChanged: {
					if (!pictureLoading)
						startEnter();
				}
				Timer {
					id: enterWait
					interval: 200
					onTriggered: card.startEnter()
				}
				readonly property bool animating: enter.running || slideAway.running || sinkAway.running
				onAnimatingChanged: System.boostGpu("toast " + card.nid, animating)
				Component.onDestruction: System.boostGpu("toast " + card.nid, false)

				ParallelAnimation {
					id: enter
					NumberAnimation { target: card; property: "opacity"; from: 0; to: 1; duration: Theme.animNormal; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
					NumberAnimation { target: card; property: "x"; from: 48; to: 0; duration: Theme.animNormal; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
				}

				// Kept in its place till it has gone: then the others close up.
				ListView.onRemove: {
					card.leaving = true;
					enterWait.stop();
					enter.stop();
					// Cut by the bottom: gone at once, not a cut card fading out.
					if (card.y + card.height > win.room)
						return;
					card.ListView.delayRemove = true;
					var sunk = !!win.overflowIds[card.nid];
					delete win.overflowIds[card.nid];
					(sunk ? sinkAway : slideAway).start();
				}
				ParallelAnimation {
					id: slideAway
					NumberAnimation { target: card; property: "opacity"; to: 0; duration: Theme.animFast; easing.type: Easing.OutQuad }
					NumberAnimation { target: card; property: "x"; to: 60; duration: Theme.animFast; easing.type: Easing.OutQuad }
					onFinished: card.ListView.delayRemove = false
				}
				ParallelAnimation {
					id: sinkAway
					NumberAnimation { target: card; property: "opacity"; to: 0; duration: Theme.animNormal; easing.type: Easing.OutCubic }
					NumberAnimation { target: card; property: "sink"; to: 1; duration: Theme.animNormal; easing.type: Easing.OutCubic }
					onFinished: card.ListView.delayRemove = false
				}
			}
		}
	}
}
