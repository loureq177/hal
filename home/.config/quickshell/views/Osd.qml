pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import Quickshell
import Quickshell.Wayland
import QtQuick

// What just changed, a line in the middle of every bar. It opens from there and takes the
// center's place for the moment. Over a fullscreen window there is no bar: it comes on glass.
Scope {
	id: root

	property string kind: ""
	property int value: 0
	property bool muted: false
	property bool shown: false
	property string killName: ""
	property string blockedLabel: ""
	property string mediaAction: ""
	property string mediaLabel: ""

	signal bounced(int direction)

	readonly property string icon: kind === "brightness" ? "sun"
		: kind === "mic" ? (muted ? "mic-off" : "mic")
		: kind === "media" ? (mediaAction === "pause" ? "pause" : mediaAction === "next" ? "skip-forward" : mediaAction === "previous" ? "skip-back" : "play")
		: kind === "wallpaper" ? "image"
		: kind === "timer" ? "timer"
		: kind === "focus" ? (Modes.focus ? "bell-off" : "bell")
		: kind === "focus-blocked" ? "shield"
		: kind === "kill" ? "circle-x"
		: muted ? "volume-x" : Audio.icon
	readonly property bool amplified: kind === "volume" && !muted && value > 100
	readonly property bool dimState: muted || (kind === "media" && mediaAction === "pause")
	readonly property bool warnState: amplified || (kind === "focus" && Modes.focus) || kind === "focus-blocked"
		|| (kind === "timer" && Modes.timerLeft > 0 && Modes.timerLeft <= 60)
	readonly property color tone: dimState ? Theme.textDim
		: kind === "kill" ? Theme.critical
		: warnState ? Theme.warning
		: kind === "mic" ? Theme.accentGreen
		: Theme.accentBlue
	readonly property bool hasLevel: kind === "volume" || kind === "brightness" || kind === "timer"
	readonly property bool fixedNumeric: kind === "volume" || kind === "brightness"
	readonly property string labelText: fixedNumeric ? (muted ? "Muted" : value + "%")
		: kind === "media" ? (mediaLabel !== "" ? mediaLabel : mediaAction === "pause" ? "Paused" : mediaAction === "next" ? "Next" : mediaAction === "previous" ? "Previous" : "Playing")
		: kind === "timer" ? (Modes.timerName !== "" ? Modes.timerName + " · " : "") + Modes.timerText(Modes.timerLeft)
		: kind === "focus" ? (!Modes.focus ? "Focus off" : (Modes.focusGoal !== "" ? "Focus · " + Modes.focusGoal : "Focus") + (Modes.focusUntil > 0 ? " until " + Modes.clockText(Modes.focusUntil) : ""))
		: kind === "focus-blocked" ? "Blocked in Focus · " + blockedLabel
		: kind === "kill" ? (Keybinds.prose(Keybinds.chordFor("Windows: Kill window")) || "Press") + " again to kill " + killName + ", all its windows"
		: kind === "mic" ? (muted ? "Muted" : "On")
		: kind === "wallpaper" ? Theme.wallpaperName
		: ""

	// Actions has sliders for both, Sound shows Now Playing live, and LookView previews wallpapers live.
	function show(newKind, newValue, newMuted) {
		if ((newKind === "volume" || newKind === "brightness") && Panels.active === "actions")
			return;
		if (newKind === "media" && Panels.active === "actions" && Panels.mode === "sound")
			return;
		if (newKind === "wallpaper" && Panels.active === "look")
			return;
		kind = newKind;
		if (newValue !== undefined)
			value = newValue;
		muted = newMuted === true;
		shown = true;
		hideTimer.restart();
	}

	function syncBarOsd(): void {
		Panels.osdShown = shown && kind !== "timer";
	}
	onShownChanged: syncBarOsd()
	onKindChanged: syncBarOsd()
	Component.onDestruction: Panels.osdShown = false

	Timer {
		id: hideTimer
		interval: root.kind === "timer" ? 3000 : root.kind === "focus" || root.kind === "kill" ? 2500 : root.kind === "focus-blocked" ? 2000 : root.kind === "media" ? 1800 : 1200
		onTriggered: root.shown = false
	}

	// Pushed past 0 or 100: the line nudges that way and springs back.
	property double _lastBounceMs: 0
	function bounce(newKind, newValue, newMuted, direction): void {
		show(newKind, newValue, newMuted);
		const now = Date.now();
		if (!shown || now - _lastBounceMs < 90)
			return;
		_lastBounceMs = now;
		bounced(direction);
	}

	Variants {
		model: Quickshell.screens

		PanelWindow {
			id: win

			required property var modelData
			readonly property string screenName: modelData?.name ?? ""
			readonly property bool overFullscreen: Hypr.fullscreenOn(modelData)
			readonly property bool screenShown: root.shown && (root.kind !== "timer" || overFullscreen)
			property real revealed: 0
			// A fresh window's first frame comes late: the growth waits for it, or it starts a third grown.
			property bool drawn: false
			readonly property bool open: screenShown && drawn
			readonly property bool barBottom: Prefs.values.barPosition === "bottom"
			readonly property bool belowBar: !overFullscreen && Modes.dictation !== ""
			readonly property bool floatingCard: overFullscreen || belowBar
			readonly property int edgeY: belowBar ? Theme.panelTop : overFullscreen ? Theme.panelMargin : Theme.barMarginY
			readonly property int faceHeight: floatingCard ? Theme.barHeight + 10 : Theme.barHeight
			readonly property int padH: floatingCard ? Theme.paddingCard : 10

			screen: modelData
			visible: screenShown || revealed > 0
			onVisibleChanged: if (!visible) drawn = false
			// In as the drawers come in, out as the bar's pills go.
			onOpenChanged: reveal.run(open ? 1 : 0, Theme.animNormal, open ? "easeOutQuint" : "outCubic", false)
			color: "transparent"
			exclusionMode: ExclusionMode.Ignore
			exclusiveZone: 0
			// It only shows: clicks go through to what is under it.
			mask: Region {}
			WlrLayershell.layer: WlrLayer.Overlay
			WlrLayershell.namespace: "quickshell"
			anchors { top: !barBottom; bottom: barBottom; left: true; right: true }
			implicitHeight: edgeY + faceHeight + (floatingCard ? 28 : 0)

			readonly property bool animating: reveal.running || nudge.running
			onAnimatingChanged: System.boostGpu("osd " + win.screenName, animating)
			Component.onDestruction: System.boostGpu("osd " + win.screenName, false)

			VsyncAnim { id: reveal; host: face; target: win; property: "revealed" }

			Connections {
				target: face.Window.window
				enabled: win.visible && !win.drawn
				function onFrameSwapped() { win.drawn = true; }
			}

			Connections {
				target: root
				function onBounced(direction) {
					if (!win.screenShown)
						return;
					nudge.stop();
					nudgeOut.to = 8 * direction;
					nudge.start();
				}
			}

			SequentialAnimation {
				id: nudge
				NumberAnimation { id: nudgeOut; target: shift; property: "x"; duration: 55; easing.type: Easing.OutQuad }
				NumberAnimation { target: shift; property: "x"; to: 0; duration: 220; easing.type: Easing.OutBack; easing.overshoot: 3 }
			}

			Item {
				id: face
				anchors.horizontalCenter: parent.horizontalCenter
				y: win.barBottom ? parent.height - height - win.edgeY : win.edgeY
				transform: Translate { id: shift }
				width: (line.width + 2 * win.padH) * win.revealed
				height: win.faceHeight
				scale: win.floatingCard ? 0.94 + 0.06 * win.revealed : 1
				opacity: win.revealed
				readonly property color edgeTone: root.dimState ? Theme.tileBorderHover : Theme.tintBorder(root.tone)

				Squircle {
					anchors.fill: parent
					radius: Theme.roundingElement
					color: Theme.surface
					borderColor: face.edgeTone
					borderWidth: win.floatingCard ? Math.max(Theme.hairline, Theme.borderSize) : Theme.hairline
					shadow: win.floatingCard
					shadowOffsetY: 8
					shadowBlur: 24
					shadowOpacity: 0.48
					Behavior on borderColor { ColorAnimation { duration: Theme.animFast } }
				}

				Item {
					anchors.fill: parent
					clip: win.revealed < 1

					Row {
						id: line
						anchors.centerIn: parent
						height: parent.height
						spacing: win.floatingCard ? 12 : 9

						Rectangle {
							anchors.verticalCenter: parent.verticalCenter
							readonly property int box: win.floatingCard ? 26 : Math.max(20, Theme.barHeight - 8)
							width: box
							height: box
							radius: Theme.roundingSubtle
							color: root.dimState ? Theme.raisedBg : Theme.tint(root.tone)
							border.width: Theme.hairline
							border.color: face.edgeTone
							Behavior on color { ColorAnimation { duration: Theme.animFast } }
							Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

							LineIcon {
								anchors.centerIn: parent
								size: win.floatingCard ? 15 : 14
								name: root.icon
								color: root.tone
							}
						}

						Level {
							anchors.verticalCenter: parent.verticalCenter
							visible: root.hasLevel
							width: win.floatingCard ? 196 : 168
							height: win.floatingCard ? 7 : 6
							radius: height / 2
							value: root.kind === "timer" ? Modes.timerFraction : root.value / 100
							fill: root.tone
						}

						// Fixed width for numeric levels so 9% -> 10% -> "Muted" never shifts the bar.
						StyledText {
							anchors.verticalCenter: parent.verticalCenter
							readonly property int maxCap: Math.max(180, Math.round((win.modelData?.width ?? 1920) * 0.45))
							readonly property int cap: Math.min(maxCap, root.kind === "kill" ? 640 : root.kind === "focus-blocked" || root.kind === "focus" || root.kind === "timer" ? 360 : root.kind === "media" ? 320 : root.kind === "wallpaper" ? 300 : 0)
							width: root.fixedNumeric ? Math.round(54 * Theme.fontSizeBar / 15) : cap > 0 ? Math.min(implicitWidth, cap) : implicitWidth
							horizontalAlignment: root.fixedNumeric ? Text.AlignRight : Text.AlignLeft
							elide: root.kind === "kill" || root.kind === "focus-blocked" ? Text.ElideMiddle : cap > 0 ? Text.ElideRight : Text.ElideNone
							textFormat: Text.PlainText
							text: root.labelText
							tabular: root.hasLevel || root.kind === "focus"
							color: root.kind === "kill" ? Theme.critical : root.dimState ? Theme.textDim : root.warnState && root.fixedNumeric ? Theme.warning : Theme.textStrong
							font.bold: true
							font.pixelSize: Theme.fontSizeBar
						}
					}
				}
			}
		}
	}

	// Whatever changed the volume: keys, Actions, another mixer. A node
	// that is not ready yet is only filling in its values, not changing.
	Connections {
		target: Audio.sink?.audio ?? null
		function onVolumeChanged() { root.showVolume(); }
		function onMutedChanged() { root.showVolume(); }
	}

	Connections {
		target: Audio.source?.audio ?? null
		function onMutedChanged() {
			if (Audio.source?.ready && Audio.source?.audio)
				root.show("mic", undefined, Audio.source?.audio?.muted ?? false);
		}
	}

	function showVolume(): void {
		if (Audio.ready)
			root.show("volume", Audio.volume, Audio.muted);
	}

	Connections {
		target: Audio
		function onAtLimit(direction) {
			if (Audio.ready)
				root.bounce("volume", Audio.volume, Audio.muted, direction);
		}
		function onMediaTriggered(action, label) {
			root.mediaAction = action;
			root.mediaLabel = label;
			root.show("media");
		}
	}

	Connections {
		target: Theme
		function onWallpaperSwitched() { root.show("wallpaper"); }
	}

	Connections {
		target: Modes
		function onTimerMoment() { if (Quickshell.screens.some(s => Hypr.fullscreenOn(s))) root.show("timer"); }
		function onFocusChanged() { if (Panels.active !== "actions") root.show("focus"); }
		function onFocusUntilChanged() { if (Modes.focus && Panels.active !== "actions") root.show("focus"); }
		function onFocusBlocked(label) { root.blockedLabel = label; root.show("focus-blocked"); }
	}

	Connections {
		target: Hypr
		function onKillPrompt(appName) { root.killName = appName; root.show("kill"); }
		function onKillCleared() { if (root.kind === "kill") root.shown = false; }
	}

	Connections {
		target: Brightness
		function onAdjusted() { root.show("brightness", Brightness.percent); }
		function onAtLimit(direction) { root.bounce("brightness", Brightness.percent, false, direction); }
	}
}
