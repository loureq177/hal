pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import Quickshell
import Quickshell.Hyprland
import Quickshell.Services.Mpris
import Quickshell.Services.SystemTray
import Quickshell.Wayland
import Quickshell.Widgets
import QtQuick
import QtQuick.Layouts
import QtQuick.Shapes

PanelWindow {
	id: bar

	required property var modelData
	readonly property string screenName: modelData?.name ?? ""
	// Only the focused display's bar highlights open panels so a slower peer monitor's
	// pill ColorAnimation never blocks Qt's shared GUI thread during a panel animation.
	readonly property bool panelHere: screenName === (Panels.screen?.name ?? "")

	screen: modelData
	color: "transparent"
	// Overlay under fullscreen too: Hyprland fades a top layer in and out there, over the slide.
	// Mapped, its space stays reserved, so leaving fullscreen is one move.
	WlrLayershell.layer: WlrLayer.Overlay
	WlrLayershell.namespace: "quickshell"

	// Hold a single Wayland idle inhibitor across screens while audible playback or mic capture
	// runs; debounce release so brief silence gaps in non-MPRIS audio do not thrash the inhibitor.
	readonly property bool mediaInhibiting: (!Audio.muted && Audio.playing) || Audio.micInUse
	property bool idleInhibitHeld: mediaInhibiting
	onMediaInhibitingChanged: {
		if (mediaInhibiting) {
			idleInhibitRelease.stop();
			idleInhibitHeld = true;
		} else {
			idleInhibitRelease.restart();
		}
	}
	Timer {
		id: idleInhibitRelease
		interval: 5000
		onTriggered: bar.idleInhibitHeld = false
	}
	IdleInhibitor {
		window: bar
		enabled: Quickshell.screens[0] === bar.modelData && bar.idleInhibitHeld
	}

	// Quickshell's own id of the focused one is right, and at once.
	readonly property int activeWorkspaceId: Hyprland.monitorFor(modelData)?.activeWorkspace?.id ?? -1
	readonly property string visibleSpecial: Hypr.visibleSpecialOn(modelData)
	// Over a fullscreen window only while Panels.peekScreen brings it; it slides down from the edge.
	readonly property bool overFullscreen: Hypr.fullscreenOn(modelData)
	// A Quick App open over a fullscreen regular window shows the bar on a solid dark band.
	readonly property bool specialOverFullscreen: visibleSpecial !== "" && !overFullscreen && Hypr.regularFullscreenOn(modelData)
	readonly property bool peeking: overFullscreen && Panels.peekScreen === screenName
	// The bar slides up off the screen and back, as Hyprland moves the window (windows, easeOutQuint).
	property real shown: !overFullscreen || peeking ? 1 : 0
	Behavior on shown {
		NumberAnimation {
			duration: Theme.animNormal
			easing.type: Easing.BezierSpline
			easing.bezierCurve: Theme.easeOutQuint
			onRunningChanged: System.boostGpu("bar " + bar.screenName, running)
		}
	}
	Component.onDestruction: System.boostGpu("bar " + bar.screenName, false)
	// A window alone fills the screen below the bar (look.lua). The bar stays on the wallpaper;
	// in Focus it sits on a band joined to the window.
	readonly property bool lone: Theme.fillSingle && Hypr.loneOn(modelData) && Modes.focusWallpaper
	// The band stays solid while the bar slides: over the lone window, and back over a fullscreen one.
	property bool peekBand: false
	onPeekingChanged: {
		if (peeking) {
			peekBand = true;
			// A resting pointer gets no enter as the strip grows under it (StandbyWindow's rule).
			pointerFollows.restart();
		}
	}
	Timer {
		id: pointerFollows
		interval: 40
		onTriggered: Hypr.refreshPointer()
	}
	onShownChanged: {
		if (shown === 0)
			peekBand = false;
	}
	onSpecialOverFullscreenChanged: {
		if (!specialOverFullscreen && Hypr.fullscreenOn(modelData))
			peekBand = true;
	}
	onOverFullscreenChanged: {
		if (!overFullscreen && Panels.peekScreen === screenName)
			Panels.peekScreen = "";
		if (!overFullscreen)
			peekBand = false;
	}

	readonly property bool bottom: Prefs.values.barPosition === "bottom"

	anchors {
		top: !bar.bottom
		bottom: bar.bottom
		left: true
		right: true
	}

	// Only the strip takes input. Over a fullscreen or lone window the margin below too, for the
	// band, and the band's rounded corners into the lone window.
	readonly property int cornerExtent: Math.ceil(Theme.roundingShown)
	readonly property bool showLoneCorners: lone && !specialOverFullscreen
	implicitHeight: Theme.barMarginY * (overFullscreen || specialOverFullscreen || lone ? 2 : 1) + Theme.barHeight + (showLoneCorners ? cornerExtent : 0)
	mask: Region {
		item: strip

		Region {
			item: peekArea
		}

		Region {
			item: wheelZone
		}
	}
	exclusionMode: ExclusionMode.Normal
	exclusiveZone: Theme.barMarginY + Theme.barHeight - Theme.barGapTrim

	// Joined first so the list only changes when the set of specials does.
	readonly property string specialsKey: Hypr.specials
		.filter(n => n !== "sandbox" && Prefs.findSpecial(n)?.inBar !== false)
		.sort()
		.join("\n")

	// A click on a module puts the open panel away, unless it is the module's own
	// (`except`).
	function leavePanels(except: string): void {
		if (Panels.active !== "" && Panels.active !== except)
			Panels.close();
	}

	function playerFor(special: string): var {
		return Mpris.players.values.find(p => ((p?.desktopEntry ?? "") + " " + (p?.identity ?? "")).toLowerCase().includes(special)) ?? null;
	}

	Leaving {
		id: workspaceDots
		values: Hypr.workspaces.filter(w => w.monitor === bar.screenName).map(w => w.id)
	}

	Leaving {
		id: specialIcons
		values: bar.specialsKey !== "" ? bar.specialsKey.split("\n") : []
	}

	Confirm {
		id: specialCloseConfirm
	}

	function specialTitle(name: string): string {
		if (name === "sandbox")
			return "Agent sandbox";
		return Prefs.findSpecial(name)?.title ?? (name === "activity" ? "Activity Monitor" : name);
	}

	function requestCloseSpecial(name: string): void {
		if (specialCloseConfirm.ask(name, true))
			Hypr.closeSpecial(name);
	}

	Connections {
		target: Hypr
		function onSpecialsChanged() {
			if (specialCloseConfirm.armed !== "" && specialCloseConfirm.armed !== "sandbox" && !Hypr.specials.includes(specialCloseConfirm.armed))
				specialCloseConfirm.reset();
		}
	}

	Connections {
		target: Modes
		function onSandboxChanged() {
			if (specialCloseConfirm.armed === "sandbox" && !Modes.sandbox)
				specialCloseConfirm.reset();
		}
	}

	// The name of the special under the pointer, beside the row: said in the row, it would
	// push the next icon from under the pointer.
	readonly property bool specialCloseArmed: specialCloseConfirm.armed !== ""
	readonly property string shownSpecialHint: specialCloseArmed
		? ("Right-click again to close " + specialTitle(specialCloseConfirm.armed))
		: specialHint
	property string specialHint: ""
	property string lastSpecialHint: ""
	onShownSpecialHintChanged: {
		if (shownSpecialHint !== "")
			lastSpecialHint = shownSpecialHint;
	}

	// Colours: blue is on screen or wants attention, green running, dim off; readouts
	// are textMain, the workspaces textDim.

	// The bar has no background of its own, so hover is a tint rather than a solid fill.
	readonly property color hoverColor: Theme.raisedBg

	component Leaving: Item {
		id: leavingRoot
		property var values: []
		property var shown: []
		visible: false
		onValuesChanged: {
			var gone = shown.filter(v => !values.includes(v));
			shown = gone.concat(values).sort((a, b) => a < b ? -1 : a > b ? 1 : 0);
			prune.restart();
		}
		Timer {
			id: prune
			interval: Theme.animFast + 50
			onTriggered: leavingRoot.shown = leavingRoot.values
		}
	}

	component BatteryIcon: Image {
		id: batRoot
		property color color: Battery.color
		readonly property real ratio: Math.max(1, QsWindow.window?.devicePixelRatio ?? Screen.devicePixelRatio)
		// Plugged in and held at the conservation cap (not actively charging).
		readonly property bool careHeld: Battery.plugged && Modes.batteryCare && !Battery.charging
		// Balanced bolt and shield centered at (15.5, 8) inside the 29x13 body.
		readonly property string boltPath: "M17.1 0.7 L11.3 8.6 H15.1 L13.9 15.3 L19.7 7.4 H15.9 Z"
		readonly property string shieldPath: "M15.5 2.0 C17.3 3.2 19.3 3.7 20.4 3.9 V8.2 C20.4 11.4 18.2 13.3 15.5 14.3 C12.8 13.3 10.6 11.4 10.6 8.2 V3.9 C11.7 3.7 13.7 3.2 15.5 2.0 Z"
		visible: Battery.present
		width: 34
		height: 16
		fillMode: Image.PreserveAspectFit
		sourceSize: Qt.size(Math.ceil(width * ratio), Math.ceil(height * ratio))
		source: {
			var c = String(batRoot.color);
			var fillW = (24.2 * Math.max(0, Math.min(100, Battery.percent)) / 100).toFixed(2);
			var crit = Battery.critical
				? '<rect x="2.8" y="3.3" width="25.4" height="9.4" rx="1.6" fill="' + Theme.critical + '" fill-opacity="0.35"/>'
				: "";
			var fill = Battery.percent > 0
				? '<rect x="3.4" y="3.9" width="' + fillW + '" height="8.2" rx="1.3" fill="' + c + '"/>'
				: "";
			var body = crit
				+ '<rect x="1" y="1.5" width="29" height="13" rx="3.2" fill="none" stroke="' + c + '" stroke-width="1.5"/>'
				+ fill
				+ '<rect x="31.8" y="5.5" width="2.2" height="5" rx="1" fill="' + c + '"/>';
			var badgePath = batRoot.careHeld ? batRoot.shieldPath : batRoot.boltPath;
			var svg = Battery.plugged
				? '<defs><mask id="b" maskUnits="userSpaceOnUse" x="0" y="0" width="34" height="16">'
					+ '<rect width="34" height="16" fill="white"/>'
					+ '<path d="' + badgePath + '" fill="black" stroke="black" stroke-width="2.2" stroke-linejoin="round" stroke-linecap="round"/>'
					+ '</mask></defs>'
					+ '<g mask="url(#b)">' + body + '</g>'
					+ '<path d="' + badgePath + '" fill="' + c + '"/>'
				: body;
			return "data:image/svg+xml;utf8," + encodeURIComponent(
				'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 34 16">' + svg + '</svg>');
		}
	}

	component BarTip: PopupWindow {
		id: tipWin
		required property Item target
		property bool shown: false
		property string text: ""
		property bool up: false
		property real targetWidth: 0
		Binding on targetWidth { value: tipWin.target.width; when: tipWin.shown; restoreMode: Binding.RestoreNone }
		anchor.item: target
		anchor.rect.x: 0
		anchor.rect.y: bar.bottom ? -6 : target.height + 6
		anchor.rect.width: targetWidth
		anchor.rect.height: 1
		anchor.edges: bar.bottom ? Edges.Bottom : Edges.Top
		anchor.gravity: bar.bottom ? Edges.Top : Edges.Bottom
		color: "transparent"
		implicitWidth: tipCard.width
		implicitHeight: tipCard.height
		mask: Region {}
		visible: up || tipCard.opacity > 0
		onShownChanged: {
			if (shown)
				tipDelay.restart();
			else {
				tipDelay.stop();
				up = false;
			}
		}
		Timer { id: tipDelay; interval: 200; onTriggered: tipWin.up = true }
		Rectangle {
			id: tipCard
			width: tipLabel.implicitWidth + 20
			height: tipLabel.implicitHeight + 16
			color: Theme.surface
			border.color: Theme.border
			border.width: Theme.borderSize > 1 ? 1 : Theme.borderSize
			radius: Theme.roundingElement
			opacity: tipWin.up ? 1 : 0
			Behavior on opacity { NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic } }
			StyledText { id: tipLabel; anchors.centerIn: parent; text: tipWin.text; font.pixelSize: Theme.fontSizeSmall }
		}
	}

	component MonoIcon: IconImage {
		id: monoRoot
		property bool colored: false
		property color tint: Theme.textMain
		readonly property real ratio: Math.max(1, QsWindow.window?.devicePixelRatio ?? Screen.devicePixelRatio)
		anchors.verticalCenter: parent.verticalCenter
		implicitSize: 16
		backer.sourceSize: actualSize > 0
			? Qt.size(Math.ceil(actualSize * ratio), Math.ceil(actualSize * ratio))
			: Qt.size(0, 0)
		layer.enabled: !colored
		layer.samplerName: "source"
		layer.effect: ShaderEffect {
			property color tint: monoRoot.tint
			fragmentShader: Qt.resolvedUrl("../shaders/mono.frag.qsb")
		}
	}

	component RevealSlot: Item {
		id: revealRoot
		property bool shown: false
		property real gap: 0
		property real revealed: shown ? 1 : 0
		default property alias content: revealBox.data

		anchors.verticalCenter: parent.verticalCenter
		width: (revealBox.implicitWidth + gap) * revealed
		height: revealBox.implicitHeight
		visible: revealed > 0
		opacity: revealed
		clip: true

		Behavior on revealed {
			NumberAnimation { duration: Theme.animNormal; easing.type: Easing.OutCubic }
		}

		Item {
			id: revealBox
			implicitWidth: childrenRect.width
			implicitHeight: childrenRect.height
		}
	}

	component Pill: Rectangle {
		id: pill

		property string icon: ""
		property string value: ""
		property color textColor: Theme.textMain
		// Hover lifts the ink directly instead of routing the pill through an FBO shader;
		// the layer resampled glyphs at fractional display scales and broke subpixel AA.
		property real lit: hovered ? 1 : 0
		readonly property color liftTo: Qt.colorEqual(textColor, Theme.textDim) ? Theme.textMain : Theme.textStrong
		function ink(c) {
			var q = Qt.color(c);
			var t = Qt.color(liftTo);
			var k = lit * (Qt.colorEqual(textColor, Theme.textDim) ? 1 : 0.35);
			return Qt.rgba(q.r + (t.r - q.r) * k, q.g + (t.g - q.g) * k, q.b + (t.b - q.b) * k, q.a);
		}
		property bool isActive: false
		property color tone: Theme.accentBlue
		property string panel: ""
		property bool custom: false
		property bool interactive: true
		property bool shown: true
		property int inset: 7
		property bool edgeLeft: false
		property bool edgeRight: false
		// Optional hover hint shown beside the special icons.
		property string hoverHint: ""
		property string tipText: ""
		property bool tipEnabled: true
		readonly property bool hovered: pill.interactive && pillArea.containsMouse
		readonly property bool tipActive: pillArea.containsMouse && tipEnabled && tipText !== ""
		readonly property bool wanted: shown && (icon !== "" || value !== "" || custom)
		property real revealed: 0
		default property alias content: pillRow.data
		signal activated()
		signal rightClicked()
		signal released()

		onTipActiveChanged: {
			if (tipActive)
				bar.tipHovered = pill;
			else if (bar.tipHovered === pill)
				bar.tipHovered = null;
		}
		onHoveredChanged: {
			if (hoverHint === "")
				return;
			if (hovered)
				bar.specialHint = hoverHint;
			else if (bar.specialHint === hoverHint)
				bar.specialHint = "";
		}
		onHoverHintChanged: {
			if (hovered && hoverHint !== "")
				bar.specialHint = hoverHint;
		}
		Component.onDestruction: {
			if (bar.tipHovered === pill)
				bar.tipHovered = null;
			if (bar.lastTipTarget === pill)
				bar.lastTipTarget = system;
			if (hoverHint !== "" && bar.specialHint === hoverHint)
				bar.specialHint = "";
		}

		Layout.alignment: Qt.AlignVCenter
		implicitHeight: Theme.barHeight
		implicitWidth: (pillRow.implicitWidth + inset * 2) * revealed
		visible: revealed > 0
		opacity: revealed
		clip: revealed < 1
		color: isActive ? Theme.tint(tone) : (hovered ? bar.hoverColor : "transparent")
		radius: Theme.roundingElement

		Component.onCompleted: revealed = Qt.binding(() => wanted ? 1 : 0)

		Behavior on revealed { NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic } }
		Behavior on color { ColorAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic } }
		Behavior on lit { NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic } }

		Press {
			id: pillPress
			target: pillFace
		}

		Item {
			id: pillFace
			anchors.centerIn: parent
			width: pillRow.implicitWidth + 4
			height: pillRow.implicitHeight + 4

			Halo {
				anchors.fill: pillRow
				source: pillRow
			}

			Row {
				id: pillRow
				x: 2
				y: 2
				spacing: pill.custom ? 10 : 6

				LineIcon {
					anchors.verticalCenter: parent.verticalCenter
					name: pill.icon
					color: pill.ink(pill.textColor)
				}

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					visible: pill.value !== ""
					text: pill.value
					tabular: true
					font.pixelSize: Theme.fontSizeBar
					font.bold: true
					color: pill.ink(pill.textColor)
				}
			}
		}

		MouseArea {
			id: pillArea
			anchors {
				fill: parent
				topMargin: bar.bottom ? 0 : -Theme.barMarginY
				bottomMargin: bar.bottom ? -Theme.barMarginY : 0
				leftMargin: pill.edgeLeft ? -Theme.barMarginX : 0
				rightMargin: pill.edgeRight ? -Theme.barMarginX : 0
			}
			enabled: pill.interactive || (pill.tipEnabled && pill.tipText !== "")
			hoverEnabled: true
			cursorShape: pill.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor
			acceptedButtons: pill.interactive ? (Qt.LeftButton | Qt.RightButton) : Qt.NoButton
			onPressed: mouse => {
				pillPress.restart();
				if (pill.panel === "" || mouse.button !== Qt.LeftButton)
					bar.leavePanels(pill.panel);
				if (mouse.button === Qt.RightButton)
					pill.rightClicked();
				else
					pill.activated();
			}
			onClicked: mouse => {
				if (mouse.button === Qt.LeftButton)
					pill.released();
			}
		}
	}

	// The pointer gone from it for a moment, and no panel on screen, a closing one either: away again.
	HoverHandler {
		id: peekHover
	}

	Timer {
		interval: 200
		running: bar.peeking && !peekHover.hovered && Panels.active === "" && Panels.windowsShown === 0
		onTriggered: Panels.peekScreen = ""
	}

	// The whole height takes the pointer while it is back: the edge above the strip too.
	Item {
		id: peekArea
		width: parent.width
		height: bar.peeking ? parent.height : 0
	}

	// The wheel steps along the monitor's workspaces from the whole band, the screen's edge and
	// sides too: a pointer thrown at the top has nothing to stop on but the edge. Clicking any
	// empty area of the bar (including the top edge) closes panels first, or hides a special.
	Item {
		id: wheelZone
		y: bar.bottom ? parent.height - height : 0
		width: parent.width
		height: bar.overFullscreen && !bar.peeking ? 0 : Theme.barMarginY + Theme.barHeight

		MouseArea {
			anchors.fill: parent
			enabled: Panels.active !== "" || bar.visibleSpecial !== ""
			property bool hides: false
			onPressed: {
				hides = Panels.active === "";
				Panels.close();
			}
			onReleased: {
				if (hides && bar.visibleSpecial !== "")
					Hypr.toggleSpecial(bar.visibleSpecial, bar.screenName);
			}
		}

		WheelSteps {
			enabled: !bar.overFullscreen
			onStepped: delta => Hypr.stepWorkspace(delta > 0 ? "right" : "left", bar.screenName)
		}
	}

	TrayMenu {
		id: trayMenu
	}

	// One shared tooltip popup for bar modules and tray pills.
	property Pill tipHovered: null
	property Item lastTipTarget: system
	property string lastTipText: ""
	readonly property string activeTipText: tipHovered?.tipText ?? ""
	onTipHoveredChanged: {
		if (tipHovered)
			lastTipTarget = tipHovered;
	}
	onActiveTipTextChanged: {
		if (activeTipText !== "")
			lastTipText = activeTipText;
	}

	BarTip {
		target: bar.lastTipTarget
		shown: bar.tipHovered !== null
		text: bar.lastTipText
	}

	// The bar on a solid band, as much above it as below: joined to a lone window in Focus, over a
	// fullscreen one, or when a Quick App opens over a fullscreen window. Solid while it slides.
	property real bandFade: lone || specialOverFullscreen ? 1 : 0
	Behavior on bandFade {
		NumberAnimation { duration: Theme.animNormal; easing.type: Easing.OutCubic }
	}
	// Focus paints the wallpaper bgMain, which the windows share: a band of the deeper
	// bgDeep keeps the bar apart.
	property color bandColor: Modes.focusWallpaper ? Theme.bgDeep : Theme.bgMain
	Behavior on bandColor {
		ColorAnimation { duration: Theme.animNormal * 2; easing.type: Easing.InOutSine }
	}
	readonly property int bandHeight: Theme.barMarginY * 2 + Theme.barHeight

	// Slides off as far as the window grows, so its edge stays on the window's. Back at once on
	// leaving fullscreen: Hyprland moves the window before the shell hears of it.
	Item {
		width: parent.width
		height: bar.bandHeight + bar.cornerExtent
		y: (bar.overFullscreen || bar.specialOverFullscreen) ? (bar.bottom ? 1 : -1) * (1 - bar.shown) * bar.bandHeight : 0
		opacity: bar.peekBand || bar.specialOverFullscreen ? 1 : bar.bandFade
		visible: opacity > 0

		Rectangle {
			y: bar.bottom && bar.showLoneCorners ? bar.cornerExtent : 0
			width: parent.width
			height: bar.bandHeight
			color: bar.bandColor
		}

		// Concave squircle corners matching Hyprland's outer window border (roundingShown + power).
		Repeater {
			model: bar.showLoneCorners && !bar.peekBand && Theme.roundingShown > 0 ? 2 : 0

			Shape {
				id: corner
				required property int index
				readonly property real r: Theme.roundingShown
				readonly property real k: Theme.squircleHandle(r, Theme.ui.rounding.power ?? 2)
				readonly property bool leftSide: index === 0

				x: leftSide ? 0 : parent.width - width
				y: bar.bottom ? 0 : bar.bandHeight
				width: bar.cornerExtent
				height: bar.cornerExtent
				opacity: bar.shown
				preferredRendererType: Shape.CurveRenderer
				transform: Scale {
					yScale: bar.bottom ? -1 : 1
					origin.y: bar.cornerExtent / 2
				}

				ShapePath {
					fillColor: bar.bandColor
					strokeColor: "transparent"
					strokeWidth: 0
					startX: corner.leftSide ? 0 : corner.width
					startY: 0

					PathLine {
						x: corner.leftSide ? 0 : corner.width - corner.r
						y: corner.leftSide ? corner.r : 0
					}
					PathCubic {
						x: corner.leftSide ? corner.r : corner.width
						y: corner.leftSide ? 0 : corner.r
						control1X: corner.leftSide ? 0 : corner.width - corner.k
						control1Y: corner.leftSide ? corner.k : 0
						control2X: corner.leftSide ? corner.k : corner.width
						control2Y: corner.leftSide ? 0 : corner.k
					}
					PathLine {
						x: corner.leftSide ? 0 : corner.width
						y: 0
					}
				}
			}
		}
	}

	Item {
		id: strip
		x: Theme.barMarginX
		y: bar.bottom
			? parent.height - Theme.barHeight - Theme.barMarginY + (1 - bar.shown) * bar.bandHeight
			: Theme.barMarginY - (1 - bar.shown) * bar.bandHeight
		width: parent.width - Theme.barMarginX * 2
		height: Theme.barHeight

		RowLayout {
			anchors.left: parent.left
			anchors.verticalCenter: parent.verticalCenter
			spacing: 6

			Pill {
				id: launcherPill
				shown: Prefs.values.barLauncher
				edgeLeft: true
				icon: "search"
				textColor: isActive ? Theme.accentBlue : Theme.textMain
				isActive: bar.panelHere && Panels.active === "launcher"
				panel: "launcher"
				tipEnabled: shown && !isActive
				tipText: Keybinds.chordFor("Apps & Launcher: Launcher") ? "Launcher · " + Keybinds.prose(Keybinds.chordFor("Apps & Launcher: Launcher")) : "Launcher"
				onActivated: Panels.toggle("launcher", "apps")
			}

			Item {
				visible: Prefs.values.barWorkspaces
				Layout.alignment: Qt.AlignVCenter
				Layout.preferredWidth: wsRow.implicitWidth
				Layout.preferredHeight: Theme.barHeight

				Halo {
					anchors.fill: wsRow
					source: wsRow
				}

				Row {
					id: wsRow
					height: parent.height

					Repeater {
						model: ScriptModel {
							values: workspaceDots.shown
						}

						delegate: Item {
							id: wsButton
							required property int index
							required property int modelData
							readonly property bool active: bar.activeWorkspaceId === modelData
							readonly property bool wanted: workspaceDots.values.includes(modelData)
							property real revealed: 0

							height: Theme.barHeight
							width: (wsDot.width + 10) * revealed
							opacity: revealed

							Component.onCompleted: revealed = Qt.binding(() => wanted ? 1 : 0)

							Behavior on revealed {
								NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
							}

							Rectangle {
								id: wsDot
								anchors.centerIn: parent
								width: wsButton.active ? 26 : 8
								height: 8
								radius: 4
								color: wsButton.active ? Theme.accentBlue : (wsArea.containsMouse ? Theme.textMain : Theme.textDim)

								Behavior on width {
									NumberAnimation { duration: Theme.animNormal; easing.type: Easing.OutCubic }
								}
								Behavior on color {
									ColorAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
								}
							}

							Press {
								id: wsPress
								target: wsDot
							}

							MouseArea {
								id: wsArea
								anchors {
									fill: parent
									topMargin: bar.bottom ? 0 : -Theme.barMarginY
									bottomMargin: bar.bottom ? -Theme.barMarginY : 0
									leftMargin: !Prefs.values.barLauncher && wsButton.index === 0 ? -Theme.barMarginX : 0
								}
								hoverEnabled: true
								cursorShape: Qt.PointingHandCursor
								onPressed: wsPress.restart()
								onClicked: {
									bar.leavePanels("");
									Hypr.focusWorkspace(wsButton.modelData);
								}
							}
						}
					}
				}
			}

			// The activity special when open; the other open specials follow it,
			// side by side. Actions always shows the memory readout.
			Row {
				visible: Prefs.values.barSpecials || Modes.sandbox
				Layout.alignment: Qt.AlignVCenter

				Pill {
					readonly property bool armed: specialCloseConfirm.armed === "activity"
					shown: Prefs.values.barSpecials && Hypr.specials.includes("activity")
					edgeLeft: !Prefs.values.barLauncher && !Prefs.values.barWorkspaces
					interactive: Prefs.findSpecial("activity") !== null
					icon: "activity"
					tone: armed ? Theme.critical : Theme.accentBlue
					isActive: armed || bar.visibleSpecial === "activity"
					textColor: armed ? Theme.critical : isActive ? Theme.accentBlue : Theme.textDim
					onReleased: {
						specialCloseConfirm.reset();
						Hypr.toggleSpecial("activity", bar.screenName);
					}
					onRightClicked: bar.requestCloseSpecial("activity")
					hoverHint: Prefs.findSpecial("activity")?.title ?? "Activity Monitor"
				}

				// Open special workspaces: generic line icon or native .desktop icon tinted to the bar colour.
				Repeater {
					model: ScriptModel {
						values: Prefs.values.barSpecials ? specialIcons.shown : []
					}

					delegate: Pill {
						id: specialPill
						required property string modelData
						readonly property var special: Prefs.findSpecial(modelData)
						readonly property var player: special?.player ? bar.playerFor(special.player) : null
						readonly property bool armed: specialCloseConfirm.armed === modelData

						readonly property string themeIcon: icon === "" && special?.appIcon !== "" ? Quickshell.iconPath(special?.appIcon ?? "", true) : ""

						icon: special?.icon ?? ""
						custom: themeIcon !== ""
						shown: specialIcons.values.includes(modelData)
						value: icon === "" && themeIcon === "" ? modelData.charAt(0).toUpperCase() : ""
						tone: armed ? Theme.critical : Theme.accentBlue
						isActive: armed || modelData === bar.visibleSpecial
						textColor: armed ? Theme.critical : isActive ? Theme.accentBlue : (player?.isPlaying ? Theme.accentGreen : Theme.textDim)
						hoverHint: player?.trackTitle ? [player.trackArtist, player.trackTitle].filter(t => t).join(" – ") : special?.title ?? modelData
						onReleased: {
							specialCloseConfirm.reset();
							Hypr.toggleSpecial(modelData, bar.screenName);
						}
						onRightClicked: bar.requestCloseSpecial(modelData)

						MonoIcon {
							visible: specialPill.themeIcon !== ""
							source: specialPill.themeIcon
							tint: specialPill.ink(specialPill.textColor)
							colored: !specialPill.armed && (specialPill.hovered || specialPill.isActive)
						}
					}
				}

				Pill {
					id: sandboxPill
					readonly property bool armed: specialCloseConfirm.armed === "sandbox"
					shown: Modes.sandbox
					edgeLeft: !Prefs.values.barLauncher && !Prefs.values.barWorkspaces && (!Prefs.values.barSpecials || (!Hypr.specials.includes("activity") && specialIcons.shown.length === 0))
					icon: "bot"
					tone: armed ? Theme.critical : Theme.accentBlue
					isActive: armed || bar.visibleSpecial === "sandbox"
					textColor: armed ? Theme.critical : isActive ? Theme.accentBlue : Theme.accentPurple
					hoverHint: "Agent sandbox"
					onReleased: {
						specialCloseConfirm.reset();
						Hypr.toggleSpecial("sandbox", bar.screenName);
					}
					onRightClicked: bar.requestCloseSpecial("sandbox")
				}
			}

			Item {
				id: hintWrap
				Layout.alignment: Qt.AlignVCenter
				Layout.leftMargin: 2
				Layout.preferredWidth: Math.min(hintText.implicitWidth, 360)
				Layout.preferredHeight: hintText.implicitHeight
				visible: opacity > 0
				opacity: bar.shownSpecialHint !== "" ? 1 : 0
				transform: Translate {
					x: (hintWrap.opacity - 1) * 6
				}

				Behavior on opacity {
					NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
				}

				Halo {
					anchors.fill: hintText
					source: hintText
				}

				StyledText {
					id: hintText
					width: parent.width
					text: bar.lastSpecialHint
					font.pixelSize: Theme.fontSizeBar
					font.bold: true
					color: bar.specialCloseArmed ? Theme.critical : Theme.textMain
					elide: Text.ElideRight
				}
			}
		}

		Confirm {
			id: timerStopConfirm
		}

		// The timer's time left, as the OSD draws a level; the OSD or dictation takes its place.
		// Click twice (or right-click) to stop the timer.
		BarCountdown {
			wanted: Modes.timerLeft > 0 && Modes.dictation === "" && !Panels.osdShown
			barBottom: bar.bottom
			secondsLeft: Modes.timerLeft
			total: Modes.timerEnd - Modes.timerStart
			icon: "timer"
			tone: Theme.accentBlue
			armed: timerStopConfirm.armed !== ""
			overrideText: armed ? "Click again to stop" : ""
			onActivated: {
				if (timerStopConfirm.ask("timer", true))
					Commands.script("timer stop");
			}
			onRightClicked: Commands.script("timer stop")
		}

		// Focus that ends on its own counts down there too, while the timer & dictation are off.
		// When a "Now" goal is active, nowPill integrates the remaining Focus time cleanly.
		readonly property bool nowInCenter: Modes.nowText !== "" && Modes.timerLeft === 0 && Modes.dictation === ""
		readonly property bool focusInCenter: Modes.focusLeft > 0 && Modes.timerLeft === 0 && Modes.dictation === ""
		BarCountdown {
			wanted: strip.focusInCenter && !strip.nowInCenter && !Panels.osdShown
			barBottom: bar.bottom
			secondsLeft: Modes.focusLeft
			total: (Modes.focusUntil - Modes.focusFrom) / 1000
			icon: "bell-off"
			tone: Theme.warning
			onActivated: Panels.toggle("actions", "focus")
			onRightClicked: Modes.focus = false
		}

		// Calm visible "Now" goal anchor in the center of the bar.
		Pill {
			id: nowPill
			readonly property bool focusTimed: Modes.focusLeft > 0
			readonly property string focusShort: {
				if (Modes.focusLeft <= 60)
					return Modes.timerText(Modes.focusLeft);
				var min = Math.ceil(Modes.focusLeft / 60), h = Math.floor(min / 60);
				return h > 0 ? h + "h" + (min % 60 ? " " + min % 60 + "m" : "") : min + "m";
			}

			anchors.centerIn: parent
			shown: strip.nowInCenter && !Panels.osdShown
			custom: true
			inset: 10
			isActive: bar.panelHere && Panels.active === "actions" && Panels.mode === "focus"
			tone: Modes.focus ? Theme.warning : Theme.accentBlue
			panel: "actions"
			tipEnabled: shown && !isActive
			tipText: [
				Modes.nowText,
				Modes.nowNext.length > 0 ? "Next: " + Modes.nowNext[0] : "",
				Modes.nowDoneToday > 0 ? Modes.nowDoneToday + " done today" : "",
				"Click: focus & queue · Right-click: mark done"
			].filter(t => t !== "").join("\n")
			onActivated: Panels.toggle("actions", "focus")
			onRightClicked: Modes.doneNow(false)

			LineIcon {
				anchors.verticalCenter: parent.verticalCenter
				name: "target"
				size: 15
				color: nowPill.ink(Modes.focus ? Theme.warning : Theme.accentBlue)
			}

			StyledText {
				anchors.verticalCenter: parent.verticalCenter
				width: Math.min(implicitWidth, 320)
				text: Modes.nowText
				font.pixelSize: Theme.fontSizeBar
				font.bold: true
				color: nowPill.ink(Theme.textMain)
				elide: Text.ElideRight
			}

			StyledText {
				visible: nowPill.focusTimed
				anchors.verticalCenter: parent.verticalCenter
				text: "· " + nowPill.focusShort
				tabular: true
				font.pixelSize: Theme.fontSizeBar
				font.bold: Modes.focusLeft <= 60
				color: nowPill.ink(Modes.focusLeft <= 60 ? Theme.warning : Theme.textDim)
			}
		}

		// Centered dictation recording timeline: live voice waves enter from the right and
		// glide continuously leftward while recording; orbiting dots while transcribing.
		Pill {
			id: dictationPill
			readonly property bool listening: Modes.dictation === "recording"

			anchors.centerIn: parent
			shown: Modes.dictation !== ""
			custom: true
			inset: 14
			textColor: listening ? Theme.critical : Theme.textMain
			tone: listening ? Theme.critical : Theme.accentBlue
			isActive: true
			interactive: true
			tipEnabled: shown
			tipText: listening ? "Dictation · click to stop · right-click to cancel" : "Transcribing · right-click to cancel"
			onActivated: {
				if (listening)
					Commands.script("dictation stop");
			}
			onRightClicked: Commands.script("dictation cancel")

			Item {
				anchors.verticalCenter: parent.verticalCenter
				implicitWidth: listeningWave.visible ? listeningWave.implicitWidth : writing.implicitWidth
				implicitHeight: 16

				Item {
					id: listeningWave
					readonly property int visibleBars: 26
					readonly property real barW: 2.5
					readonly property real barGap: 2.5
					readonly property real pitch: barW + barGap
					property real scrollX: 0

					anchors.centerIn: parent
					implicitWidth: visibleBars * pitch - barGap
					width: implicitWidth
					height: 16
					visible: dictationPill.listening
					clip: true

					Connections {
						target: Modes
						function onDictationWaveTickChanged() {
							if (!dictationPill.listening || Modes.dictationWaveTick <= 0)
								return;
							waveScroll.stop();
							listeningWave.scrollX = 0;
							waveScroll.start();
						}
					}

					NumberAnimation {
						id: waveScroll
						target: listeningWave
						property: "scrollX"
						from: 0
						to: -listeningWave.pitch
						duration: 70
						easing.type: Easing.Linear
					}

					Row {
						x: listeningWave.scrollX
						anchors.verticalCenter: parent.verticalCenter
						height: 16
						spacing: listeningWave.barGap

						Repeater {
							model: listeningWave.visibleBars + 1

							Rectangle {
								required property int index
								readonly property real sampleVal: index < Modes.dictationWave.length
									? Modes.dictationWave[index]
									: 0
								readonly property real cx: index * listeningWave.pitch + listeningWave.scrollX + listeningWave.barW / 2
								readonly property real edgeAlpha: Math.min(1, Math.max(0, Math.min(cx / 12, (listeningWave.width - cx) / 6)))

								anchors.verticalCenter: parent ? parent.verticalCenter : undefined
								width: listeningWave.barW
								height: Math.max(3, Math.min(16, 3 + 13 * sampleVal))
								radius: width / 2
								opacity: edgeAlpha
								color: dictationPill.ink(dictationPill.textColor)
							}
						}
					}
				}

				// Writing it out: the dots slide onto a ring and orbit with a tail, blue to purple.
				Item {
					id: writing
					property real t: 0
					property real into: 0
					readonly property color start: Theme.critical
					readonly property color blue: Theme.accentBlue
					readonly property color purple: Theme.accentPurple

					function mix(a, b, k) {
						return Qt.rgba(a.r + (b.r - a.r) * k, a.g + (b.g - a.g) * k, a.b + (b.b - a.b) * k, 1);
					}

					anchors.fill: parent
					implicitWidth: 22
					visible: !dictationPill.listening && Modes.dictation !== ""

					NumberAnimation on into {
						running: writing.visible
						from: 0
						to: 1
						duration: 170
						easing.type: Easing.OutCubic
					}

					// 40.8 s: a whole number of turns (0.85 s) and of colour sweeps (2.4 s).
					NumberAnimation on t {
						running: writing.visible
						from: 0
						to: 40.8
						duration: 40800
						loops: Animation.Infinite
					}

					Repeater {
						model: 12

						Rectangle {
							required property int index
							readonly property int dot: index % 3
							readonly property int tail: Math.floor(index / 3)
							readonly property real e: writing.into
							readonly property real a: 2 * Math.PI * (writing.t / 0.85 - tail * 0.035 + dot / 3) - Math.PI / 2
							readonly property real sweep: 0.5 - 0.5 * Math.cos(2 * Math.PI * (dot / 3 + writing.t / 2.4))

							x: writing.width / 2 + (1 - e) * (dot - 1) * 7 + e * 5 * Math.cos(a) - width / 2
							y: writing.height / 2 + e * 5 * Math.sin(a) - height / 2
							z: -tail
							width: tail === 0 ? 3.6 : 3.2 - tail * 0.5
							height: width
							radius: width / 2
							visible: tail === 0 || e >= 0.6
							opacity: tail === 0 ? 1 : 0.45 - tail * 0.1
							color: dictationPill.ink(writing.mix(writing.start, writing.mix(writing.blue, writing.purple, sweep), e))
						}
					}
				}
			}
		}

		// What comes and goes stands first: the row grows to the left, so the rest stays put.
		// A hair apart: two tinted pills side by side stay two.
		RowLayout {
			anchors.right: parent.right
			anchors.verticalCenter: parent.verticalCenter
			spacing: 2

			// The tray apps that have something to show (Discord, Steam), in the bar's colour;
			// click as the app does, right-click for its menu.
			Repeater {
				model: ScriptModel {
					values: Prefs.values.barTray ? SystemTray.items.values.filter(i => i.status !== Status.Passive) : []
				}

				delegate: Pill {
					id: trayPill
					required property SystemTrayItem modelData

					custom: true
					tipEnabled: !trayMenu.visible
					tipText: modelData ? (modelData.tooltipTitle || modelData.title || modelData.id || "") : ""
					onActivated: modelData.onlyMenu ? showMenu() : modelData.activate()
					onRightClicked: modelData.hasMenu ? showMenu() : modelData.secondaryActivate()

					function showMenu(): void {
						trayMenu.open(trayPill, modelData.menu);
					}

					MonoIcon {
						source: trayPill.modelData ? trayPill.modelData.icon : ""
						colored: trayPill.hovered || trayPill.modelData?.status === Status.NeedsAttention
					}
				}
			}

			Pill {
				id: recPill
				shown: Modes.recording
				custom: true
				textColor: Theme.critical
				tone: Theme.critical
				isActive: true
				panel: "actions"
				tipEnabled: shown && !(Panels.active === "actions" && Panels.mode === "record")
				tipText: "Recording · click for controls · right-click to stop"
				onActivated: Panels.toggle("actions", "record")
				onRightClicked: Modes.stopRecording()

				Rectangle {
					id: recDot
					anchors.verticalCenter: parent.verticalCenter
					width: 7
					height: 7
					radius: 3.5
					color: recPill.ink(Theme.critical)

					SequentialAnimation on opacity {
						running: Modes.recording && bar.shown > 0
						loops: Animation.Infinite
						NumberAnimation { from: 1.0; to: 0.35; duration: 750; easing.type: Easing.InOutSine }
						NumberAnimation { from: 0.35; to: 1.0; duration: 750; easing.type: Easing.InOutSine }
					}
				}

				StyledText {
					anchors.verticalCenter: parent.verticalCenter
					text: "REC"
					font.pixelSize: Theme.fontSizeBar
					font.bold: true
					color: recPill.ink(Theme.critical)
				}
			}

			Pill {
				id: powerPill
				readonly property var meta: Commands.pendingPowerMeta
				shown: Commands.pendingPowerAction !== ""
				icon: meta?.icon ?? "hourglass"
				value: meta?.pendingLabel ?? ""
				isActive: true
				tone: (meta?.danger ?? false) ? Theme.critical : Theme.warning
				textColor: (meta?.danger ?? false) ? Theme.critical : Theme.warning
				tipEnabled: shown
				tipText: [(meta?.pendingLabel ?? "Scheduled power action"), Commands.sleepBlockerSummary !== "" ? "Waiting for " + Commands.sleepBlockerSummary : "Finishing up…", "Click to cancel"].join(" · ")
				onActivated: Commands.cancelPendingPower(true)
				onRightClicked: Commands.cancelPendingPower(true)
			}

			// A call: the microphone, red while it is on, a click mutes it for every app; the camera while active.
			Pill {
				id: callPill
				readonly property bool live: Audio.micInUse && !Audio.inputMuted
				shown: Audio.micInUse || Modes.camera
				custom: true
				isActive: live || Modes.camera
				tone: live ? Theme.critical : Theme.accentPurple
				interactive: Audio.micInUse
				tipEnabled: shown
				tipText: [Audio.micInUse ? (Audio.inputMuted ? "Mic muted · click to unmute" : "Mic active · click to mute") : "", Modes.camera ? "Camera active" : ""].filter(t => t !== "").join("\n")
				onActivated: Audio.toggleCallMute()

				LineIcon {
					anchors.verticalCenter: parent.verticalCenter
					visible: Audio.micInUse
					name: Audio.inputMuted ? "mic-off" : "mic"
					color: callPill.ink(callPill.live ? Theme.critical : Theme.textDim)
				}

				LineIcon {
					anchors.verticalCenter: parent.verticalCenter
					visible: Modes.camera
					name: "webcam"
					color: callPill.ink(Theme.accentPurple)
				}
			}

			Pill {
				id: sharePill
				shown: Modes.sharing
				icon: "screen-share"
				isActive: true
				tone: Theme.accentPurple
				textColor: Theme.accentPurple
				tipEnabled: shown
				tipText: "Screen shared · click to stop"
				onActivated: Modes.stopSharing()
				onRightClicked: Modes.stopSharing()
			}

			// Active non-system audio: mini source app icon(s) + wider 5-bar reactive green equalizer.
			// Left-click opens the unified Sound & Media menu; right-click plays/pauses (or mutes).
			Pill {
				id: audioPill
				readonly property bool soundOpen: bar.panelHere && Panels.active === "actions" && Panels.mode === "sound"
				readonly property int extraSources: Math.max(0, Audio.playingStreams.length - Audio.playingIcons.length)
				property real idlePhase: 0
				property real smoothLevel: Audio.outputLevel
				Behavior on smoothLevel {
					NumberAnimation { duration: 75; easing.type: Easing.OutCubic }
				}

				shown: Prefs.values.barAudio && Audio.playing
				custom: true
				inset: 8
				isActive: soundOpen
				tone: Theme.accentBlue
				textColor: soundOpen ? Theme.accentBlue : (Audio.muted ? Theme.textDim : Theme.accentGreen)
				panel: "actions"
				tipEnabled: shown && !soundOpen
				tipText: Audio.playingStreams.map(n => {
					var title = Audio.streamTitle(n);
					var sub = Audio.streamSubtitle(n);
					return sub !== "" ? title + " · " + sub : title;
				}).concat(Audio.muted ? ["Muted"] : []).join("\n")
				onActivated: Panels.toggle("actions", "sound")
				onRightClicked: Audio.togglePrimaryPlayback()

				NumberAnimation on idlePhase {
					running: audioPill.shown && !Audio.muted && !Audio.spectrumActive && bar.shown > 0
					from: 0
					to: Math.PI * 2
					duration: 1350
					loops: Animation.Infinite
				}

				Row {
					anchors.verticalCenter: parent.verticalCenter
					spacing: 6

					Row {
						anchors.verticalCenter: parent.verticalCenter
						spacing: 4

						Repeater {
							model: Audio.playingIcons

							delegate: AppIcon {
								required property var modelData
								anchors.verticalCenter: parent ? parent.verticalCenter : undefined
								source: modelData.icon
								lineIcon: "music"
								iconSize: 15
								lineSize: 14
								color: audioPill.ink(audioPill.textColor)
								hiDpi: true
							}
						}

						StyledText {
							anchors.verticalCenter: parent.verticalCenter
							visible: audioPill.extraSources > 0
							text: "+" + audioPill.extraSources
							tabular: true
							font.pixelSize: Theme.fontSizeTiny
							font.bold: true
							color: audioPill.ink(Theme.textDim)
						}
					}

					LineIcon {
						anchors.verticalCenter: parent.verticalCenter
						visible: Audio.muted
						name: "volume-x"
						size: 15
						color: audioPill.ink(audioPill.textColor)
					}

					// 9-band live frequency spectrum (bass -> treble on X, amplitude on Y).
					Row {
						anchors.verticalCenter: parent.verticalCenter
						height: 15
						visible: !Audio.muted
						spacing: 2.2

						Repeater {
							model: 9

							Rectangle {
								required property int index
								readonly property var bands: Audio.spectrum
								readonly property real bandVal: index < bands.length ? Number(bands[index]) || 0 : 0
								readonly property real breath: 0.5 + 0.5 * Math.sin(audioPill.idlePhase + index * 0.85)
								readonly property real level: Audio.spectrumActive
									? bandVal
									: Math.max(0.18 + breath * 0.36, audioPill.smoothLevel * (0.65 + 0.35 * breath))

								anchors.verticalCenter: parent ? parent.verticalCenter : undefined
								width: 2.6
								height: Math.max(3, Math.min(14, 3 + 11 * level))
								radius: 1.3
								color: audioPill.ink(audioPill.textColor)

								Behavior on height {
									enabled: Audio.spectrumActive
									NumberAnimation { duration: 60; easing.type: Easing.OutCubic }
								}

								Behavior on color {
									ColorAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
								}
							}
						}
					}
				}
			}

			Pill {
				id: weatherPill
				shown: Weather.current !== null && Prefs.values.weather
				icon: Weather.current?.icon ?? ""
				value: Weather.current ? Weather.current.tempNum + "°" : ""
				isActive: bar.panelHere && Panels.active === "weather"
				panel: "weather"
				tipEnabled: shown && !isActive
				tipText: [Weather.location, Weather.current?.feelsLike ? "Feels like " + Weather.current.feelsLike : ""].filter(t => t !== "").join(" · ") || "Weather"
				onActivated: Panels.toggle("weather")
			}

			Pill {
				id: agentsPill
				shown: Modes.agentsCount > 0
				icon: "bot"
				value: Modes.agentsLabel
				isActive: (bar.panelHere && Panels.active === "agents") || Modes.agentsNeedsYou > 0
				tone: Modes.agentsNeedsYou > 0 ? Theme.warning : Theme.accentBlue
				textColor: Modes.agentsNeedsYou > 0 ? Theme.warning : Modes.agentsWorking > 0 ? Theme.accentBlue : Theme.accentGreen
				panel: "agents"
				tipEnabled: shown && Panels.active !== "agents"
				tipText: Modes.agentItems.slice(0, 4).map(a => (a.name || a.id) + " · " + a.state + (a.summary ? " — " + a.summary : "")).join("\n")
				onActivated: {
					if (Panels.active !== "agents" && Modes.agentsNeedsYou === 1) {
						var waiting = Modes.agentItems.find(a => a.state === "needs-you");
						if (waiting && waiting.target) {
							Modes.jumpToAgent(waiting);
							return;
						}
					}
					Panels.toggle("agents");
				}
				onRightClicked: Panels.toggle("agents")
			}

			Pill {
				id: focusPill
				shown: Modes.focus && !strip.focusInCenter
				icon: "bell-off"
				isActive: bar.panelHere && Panels.active === "actions" && Panels.mode === "focus"
				tone: Theme.warning
				textColor: Theme.warning
				panel: "actions"
				tipEnabled: shown && !isActive
				tipText: (Modes.focusUntil > 0 ? "Focus until " + Modes.clockText(Modes.focusUntil) : "Focus")
					+ " · click: controls · right-click: turn off"
				onActivated: Panels.toggle("actions", "focus")
				onRightClicked: Modes.focus = false
			}

			Pill {
				id: awakePill
				shown: Modes.awake
				icon: "coffee"
				tipEnabled: shown
				tipText: "Keep awake · click to turn off"
				onActivated: Commands.run("awake")
			}

			Pill {
				id: debugPill
				shown: Modes.debug
				icon: "bug"
				value: Modes.debugCount > 0 ? String(Modes.debugCount) : ""
				isActive: bar.panelHere && Panels.active === "actions" && Panels.mode === "debug"
				tone: Modes.debugErrors > 0 ? Theme.critical : Theme.warning
				textColor: Modes.debugErrors > 0 ? Theme.critical : Modes.debugWarnings > 0 ? Theme.warning : Theme.textDim
				panel: "actions"
				tipEnabled: shown && !isActive
				tipText: "Error watcher · " + (Modes.debugCount === 0 ? "no errors" : Modes.debugErrors + " errors, " + Modes.debugWarnings + " warnings") + " · click: view · right-click: clear"
				onActivated: Panels.toggle("actions", "debug")
				onRightClicked: Modes.clearDebugLog()
			}

			Pill {
				id: btPill
				shown: Prefs.values.barBluetooth && System.btConnected.length > 0
				icon: System.btIcon
				isActive: bar.panelHere && Panels.active === "actions" && Panels.mode === "bluetooth"
				panel: "actions"
				tipEnabled: shown && Panels.active !== "actions"
				tipText: System.btConnected.map(d => {
					var pct = System.btBattery(d);
					return System.btName(d) + (pct >= 0 ? " · " + pct + "%" : "");
				}).join("\n")
				onActivated: Panels.toggle("actions", "bluetooth")
			}

			Pill {
				id: system
				readonly property bool actionsOpenHere: bar.panelHere && Panels.active === "actions"
					&& (Panels.mode === "" || Panels.mode === "main")
				readonly property bool showBatteryIcon: Battery.present && Prefs.values.batteryIcon
				readonly property bool showBatteryPercent: Battery.present && (Prefs.values.batteryPercent || actionsOpenHere)
				readonly property bool showBattery: showBatteryIcon || showBatteryPercent
				custom: true
				isActive: bar.panelHere && Panels.active === "actions" && Panels.mode !== "bluetooth"
					&& !(Modes.recording && Panels.mode === "record")
					&& !(audioPill.shown && Panels.mode === "sound")
					&& !(focusPill.shown && Panels.mode === "focus")
				panel: "actions"
				tipEnabled: Panels.active !== "actions"
				tipText: Battery.present
					? [Battery.summary, [Modes.awake ? "Keep awake" : "", Modes.batteryCare ? "Battery care" : ""].filter(t => t !== "").join(" · ")].filter(t => t !== "").join("\n")
					: [System.wiredUp && !System.wifiUp ? "Ethernet" : System.wifi ? System.wifiStatus : (System.online ? "Ethernet" : "Disconnected"), Modes.awake ? "Keep awake" : ""].filter(t => t !== "").join(" · ")
				onActivated: Panels.active === "actions" && (Panels.mode === "bluetooth" || (Modes.recording && Panels.mode === "record") || (audioPill.shown && Panels.mode === "sound") || (focusPill.shown && Panels.mode === "focus")) ? Panels.open("actions") : Panels.toggle("actions")

				// Only when down; online, only with no battery indicator to open Actions by.
				LineIcon {
					anchors.verticalCenter: parent.verticalCenter
					visible: !System.online || !system.showBattery
					name: System.netIcon
					color: system.ink(System.online ? Theme.textMain : Theme.textDim)
				}

				Row {
					id: batteryRow
					readonly property color tint: Battery.color
					anchors.verticalCenter: parent.verticalCenter
					visible: system.showBattery

					RevealSlot {
						shown: !system.showBatteryIcon && system.showBatteryPercent && Battery.plugged
						gap: 4

						LineIcon {
							readonly property bool careHeld: Modes.batteryCare && !Battery.charging
							name: careHeld ? "shield" : "zap"
							size: 14
							color: system.ink(batteryRow.tint)
						}
					}

					// Expands to the left of the battery icon, matching how the date expands left of the clock.
					RevealSlot {
						shown: system.showBatteryPercent
						gap: 6 * batteryIconWrap.revealed

						StyledText {
							text: Battery.percent + "%"
							tabular: true
							font.pixelSize: Theme.fontSizeBar
							font.bold: true
							color: system.ink(batteryRow.tint)
						}
					}

					RevealSlot {
						id: batteryIconWrap
						shown: system.showBatteryIcon

						BatteryIcon {
							color: system.ink(batteryRow.tint)
						}
					}
				}
			}

			// The date and the time, and the notifications behind a click, as on a Mac. A blue dot at
			// the time's corner while notifications wait; hidden in Focus so it never distracts.
			Pill {
				id: clock
				readonly property int count: Notifications.history.count
				readonly property bool notifOpenHere: bar.panelHere && Panels.active === "notifications"
				readonly property bool showDate: Prefs.values.clockDate !== "off" || notifOpenHere
				readonly property bool showWeekday: Prefs.values.clockDate === "full" || notifOpenHere
				property int seen: 0

				custom: true
				edgeRight: true
				// Room for the dot on the right, the same on the left: the text stays centred.
				inset: 14
				isActive: notifOpenHere
				panel: "notifications"
				onActivated: Panels.toggle("notifications")
				onCountChanged: {
					if (count > seen && !Modes.quiet)
						arrived.restart();
					seen = count;
				}
				Component.onCompleted: seen = count

				Row {
					anchors.verticalCenter: parent.verticalCenter
					spacing: 0

					RevealSlot {
						shown: clock.showWeekday
						gap: 5

						StyledText {
							text: Panels.now.toLocaleDateString(Qt.locale(), "ddd")
							font.bold: true
							font.pixelSize: Theme.fontSizeBar
							color: clock.ink(Theme.textMain)
						}
					}

					RevealSlot {
						shown: clock.showDate
						gap: 10

						StyledText {
							text: Panels.now.toLocaleDateString(Qt.locale(), "d MMM")
							font.bold: true
							font.pixelSize: Theme.fontSizeBar
							color: clock.ink(Theme.textMain)
						}
					}

					StyledText {
						id: time
						anchors.verticalCenter: parent.verticalCenter
						text: Qt.formatDateTime(Panels.now, Prefs.values.clockSeconds ? "hh:mm:ss" : "hh:mm")
						tabular: true
						font.bold: true
						font.pixelSize: Theme.fontSizeBar
						color: clock.ink(Theme.textMain)
					}
				}

				// In the pill's margin, out of the row, whose light is cut to what the row holds.
				Rectangle {
					id: mark
					readonly property bool kept: clock.count > 0

					parent: clock
					x: clock.width - clock.inset + 5
					y: (clock.height - time.implicitHeight) / 2 + 3
					width: 6
					height: 6
					radius: 3
					visible: kept && !Modes.quiet
					color: Theme.accentBlue

					// Pops once as one comes in.
					SequentialAnimation {
						id: arrived
						NumberAnimation { target: mark; property: "scale"; to: 1.8; duration: Theme.animFast; easing.type: Easing.OutCubic }
						NumberAnimation { target: mark; property: "scale"; to: 1; duration: Theme.animNormal; easing.type: Easing.InOutSine }
					}
				}
			}
		}
	}
}
