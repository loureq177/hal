import "../.."
import "../../widgets"
import QtQuick
import QtQuick.Layouts

// One search field over the lists (LauncherPane): apps (with settings and files),
// clipboard, emoji, keys and settings; Backspace in the empty field goes back to the apps.
OverlayPanel {
	id: root

	property string scope: "apps"
	property bool normalMode: false
	readonly property bool defaultNormalScope: scope === "settings" || scope === "keys"
	readonly property var panes: ({ apps: apps, emoji: emoji, clipboard: clipboard, keys: keys, settings: settings })
	readonly property var pane: panes[scope]
	readonly property var lists: ["apps", "clipboard", "emoji", "keys", "settings"]

	function enterInsert(selectText: bool): void {
		root.normalMode = false;
		search.focusInput();
		if (selectText)
			search.selectAll();
	}

	function handleNormalKey(key: int, ctrl: bool, shift: bool, held: bool): bool {
		if (ctrl)
			return false;
		if (shift && (key === Qt.Key_H || key === Qt.Key_L)) {
			var tabOrder = root.lists;
			Panels.open("launcher", tabOrder[(tabOrder.indexOf(root.scope) + (key === Qt.Key_H ? -1 : 1) + tabOrder.length) % tabOrder.length]);
			return true;
		}
		if (!shift && (key === Qt.Key_I || key === Qt.Key_A || key === Qt.Key_Slash)) {
			if (key === Qt.Key_Slash && root.scope === "apps" && search.text === "")
				search.text = "/";
			root.enterInsert(false);
			input.cursorPosition = input.text.length;
			return true;
		}
		if (key === Qt.Key_Q) {
			if (!held) Panels.close("launcher");
			return true;
		}
		if (key === Qt.Key_R) {
			if (!held) root.pane.resetValue();
			return true;
		}
		if (key === Qt.Key_E) {
			if (!held) root.pane.editValue();
			return true;
		}
		if (key === Qt.Key_P) {
			if (!held) root.pane.copyPath();
			return true;
		}
		if (key === Qt.Key_D) {
			if (!held) root.pane.removeValue();
			return true;
		}
		return false;
	}

	panelName: "launcher"
	boostKey: "modal"
	dimBackdrop: true

	Component.onDestruction: System.boostGpu("modal-h", false)

	onShownChanged: {
		if (!shown)
			root.pane.closed();
	}
	onProgressChanged: {
		if (progress === 0)
			// The empty list is made off screen: making it while opening dropped frames.
			search.clear();
	}
	onOpened: (mode, params) => {
		var next = root.panes[mode] ? mode : "apps";
		if (next !== root.scope) {
			root.pane.closed();
			if (!root.animating)
				contentFade.restart();
		}
		root.scope = next;
		root.normalMode = (next === "settings" || next === "keys");
		search.clear();
		search.focusInput();
		root.pane.opened(params);
	}
	onKeyPressed: event => {
		if (event.key === Qt.Key_Escape) {
			Panels.close("launcher");
			event.accepted = true;
		}
	}

	component ScopeButton: IconButton {
		id: btn

		property var command: null
		readonly property string chord: command?.bind ? Keybinds.chordFor(command.bind) : ""

		implicitWidth: Theme.controlHeight
		implicitHeight: Theme.controlHeight
		icon: command?.icon ?? ""
		iconSize: 18
		outlined: false

		Tip {
			text: (btn.command?.name ?? "") + (btn.chord !== "" ? " · " + Keybinds.prose(btn.chord) : "")
			visible: btn.hovered && !btn.wasClicked
			x: Math.round((btn.width - width) / 2)
			y: btn.height + 6
		}
	}

	Connections {
		target: root.pane
		function onQueryRequested(text) {
			search.text = text;
			root.enterInsert(false);
		}
		function onSelectAllRequested() {
			root.enterInsert(true);
		}
	}

	NumberAnimation {
		id: contentFade
		target: content
		property: "opacity"
		from: 0
		to: 1
		duration: Theme.animFast
		easing.type: Easing.OutCubic
	}

	Item {
		id: cardRect
		readonly property int topMin: Prefs.values.barPosition === "bottom" ? Theme.panelMargin : Theme.panelTop
		readonly property int bottomReserve: Prefs.values.barPosition === "bottom" ? Theme.panelTop : Theme.panelMargin
		readonly property int chromeHeight: search.implicitHeight + column.spacing * 2 + Theme.paddingCard * 2 + 12
			+ (errorBanner.visible ? errorBanner.implicitHeight + column.spacing : 0)
		readonly property int maxListHeight: Math.min(Theme.listHeight, Math.max(Theme.rowHeight * 3, parent.height - topMin - bottomReserve - chromeHeight))
		readonly property int idealY: Math.round((parent.height - maxListHeight - chromeHeight) / 2)

		anchors.horizontalCenter: parent.horizontalCenter
		// The top stays put as the list grows, clamped clear of the bar and screen edges.
		y: Math.max(topMin, Math.min(idealY, parent.height - bottomReserve - height))
		transformOrigin: Item.Top
		scale: 0.82 + 0.18 * root.progress
		width: Math.min(Theme.windowWidth, parent.width - Theme.panelMargin * 2)
		height: column.implicitHeight + Theme.paddingCard * 2

		Squircle {
			anchors.fill: parent
			z: -1
			shadow: true
			shadowClipBottom: true
		}

		Behavior on height {
			enabled: root.shown && !root.animating
			NumberAnimation {
				duration: Theme.animFast
				easing.type: Easing.OutCubic
				onRunningChanged: System.boostGpu("modal-h", running)
			}
		}

		// Clicks on the card stay on it, not on the dim behind.
		MouseArea {
			anchors.fill: parent
		}

		Item {
			anchors.fill: parent
			clip: true

			ColumnLayout {
				id: column
				anchors.fill: parent
				anchors.margins: Theme.paddingCard
				spacing: 12

				// Search field: leading icon, keyboard-driven TextInput, trailing scope buttons.
				Rectangle {
					id: search
					property alias text: input.text
					readonly property bool editable: root.pane.editable
					readonly property bool leftRightNavigate: root.pane.grid
					readonly property string placeholder: root.pane.placeholder
					readonly property string hint: root.pane.hint

					function focusInput(): void {
						input.focus = true;
						input.forceActiveFocus();
					}
					function clear(): void { input.text = ""; }
					function selectAll(): void { input.selectAll(); }

					Layout.fillWidth: true
					color: "transparent"
					implicitHeight: Theme.fontSizeLarge + 30

					MouseArea {
						anchors.fill: parent
						cursorShape: search.editable ? Qt.IBeamCursor : Qt.ArrowCursor
						onClicked: root.enterInsert(false)
					}

					RowLayout {
						anchors.fill: parent
						anchors.leftMargin: 12
						anchors.rightMargin: 4
						spacing: 12

						IconButton {
							Layout.alignment: Qt.AlignVCenter
							implicitWidth: 28
							implicitHeight: 28
							icon: root.pane.canGoBack ? "arrow-left" : root.pane.icon
							iconSize: 20
							outlined: false
							enabled: root.pane.canGoBack
							onClicked: {
								root.pane.back();
								search.focusInput();
							}
						}

						TextInput {
							id: input
							Layout.fillWidth: true
							Layout.alignment: Qt.AlignVCenter
							font.family: Theme.fontFamily
							font.pixelSize: Theme.fontSizeLarge
							color: Theme.textMain
							selectionColor: Theme.accentBlue
							readOnly: !search.editable || root.normalMode
							cursorVisible: search.editable && !root.normalMode && activeFocus
							focus: true
							clip: true

							Keys.onPressed: event => {
								if (root.pane.captureKey(event)) {
									event.accepted = true;
									return;
								}
								var ctrl = event.modifiers & Qt.ControlModifier;
								var shift = event.modifiers & Qt.ShiftModifier;
								var held = event.isAutoRepeat;
								if (root.normalMode && root.handleNormalKey(event.key, ctrl, shift, held)) {
									event.accepted = true;
									return;
								}
								var vim = (ctrl || root.normalMode) ? [Qt.Key_H, Qt.Key_J, Qt.Key_K, Qt.Key_L].indexOf(event.key) : -1;
								var key = vim < 0 ? event.key : [Qt.Key_Left, Qt.Key_Down, Qt.Key_Up, Qt.Key_Right][vim];
								if (ctrl && shift && (vim === 0 || vim === 3)) {
									var order = root.lists;
									Panels.open("launcher", order[(order.indexOf(root.scope) + (vim === 0 ? -1 : 1) + order.length) % order.length]);
									event.accepted = true;
									return;
								}
								if (key === Qt.Key_Down)
									root.pane.step(1, held);
								else if (key === Qt.Key_Up)
									root.pane.step(-1, held);
								else if (search.leftRightNavigate && key === Qt.Key_Left)
									root.pane.stepColumn(-1, held);
								else if (search.leftRightNavigate && key === Qt.Key_Right)
									root.pane.stepColumn(1, held);
								else if (root.normalMode && key === Qt.Key_Left)
									root.pane.back();
								else if (vim >= 0 && !root.normalMode)
									input.cursorPosition = Math.max(0, Math.min(input.text.length, input.cursorPosition + (key === Qt.Key_Right ? 1 : -1)));
								else if (key === Qt.Key_Tab || key === Qt.Key_Backtab)
									root.pane.tab(shift || key === Qt.Key_Backtab ? -1 : 1, held);
								else if (key === Qt.Key_Backspace && (input.text === "" || root.normalMode)) {
									if (!root.pane.back() && root.scope !== "apps")
										Panels.open("launcher", "apps");
								} else if (key === Qt.Key_Return || key === Qt.Key_Enter || (root.normalMode && key === Qt.Key_Space)) {
									if (!held) root.pane.activate();
								} else if (key === Qt.Key_Escape) {
									if (!held) {
										if (!root.normalMode && (input.text !== "" || root.defaultNormalScope))
											root.normalMode = true;
										else if (!root.pane.back())
											Panels.close("launcher");
									}
								} else if (ctrl && key === Qt.Key_R) {
									if (!held) root.pane.resetValue();
								} else if (ctrl && key === Qt.Key_E) {
									if (!held) root.pane.editValue();
								} else if (ctrl && key === Qt.Key_P) {
									if (!held) root.pane.copyPath();
								} else if (key === Qt.Key_Delete && (root.normalMode || input.cursorPosition === input.text.length)) {
									if (!held) root.pane.removeValue();
								} else
									return;
								event.accepted = true;
							}

							Text {
								anchors.fill: parent
								text: search.placeholder
								font: input.font
								color: Theme.textDim
								verticalAlignment: Text.AlignVCenter
								elide: Text.ElideRight
								visible: input.text === ""
							}

							Text {
								x: input.contentWidth + (input.text.endsWith(" ") ? 0 : fontMetrics.advanceWidth(" "))
								width: Math.max(0, input.width - x)
								anchors.verticalCenter: parent.verticalCenter
								text: search.hint
								font: input.font
								color: Theme.textDim
								elide: Text.ElideRight
								visible: input.text !== "" && search.hint !== ""

								FontMetrics {
									id: fontMetrics
									font: input.font
								}
							}
						}

						Rectangle {
							visible: root.normalMode && search.editable
							Layout.alignment: Qt.AlignVCenter
							implicitWidth: modeLabel.implicitWidth + 14
							implicitHeight: Theme.controlHeightSmall
							radius: Theme.roundingSubtle
							color: Theme.tint(Theme.accentBlue)
							border.color: Theme.tintBorder(Theme.accentBlue)
							border.width: Theme.hairline

							StyledText {
								id: modeLabel
								anchors.centerIn: parent
								text: "NORMAL"
								font.family: Theme.fontMono
								font.pixelSize: Theme.fontSizeTiny
								font.bold: true
								color: Theme.accentBlue
							}

							MouseArea {
								anchors.fill: parent
								cursorShape: Qt.PointingHandCursor
								onClicked: root.enterInsert(false)
							}
						}

						Row {
							spacing: 6
							Layout.alignment: Qt.AlignVCenter

							Repeater {
								model: root.lists

								delegate: ScopeButton {
									required property string modelData
									readonly property bool open: root.scope === modelData

									command: modelData === "apps" ? ({ name: "Apps & search", icon: "search", bind: "Apps & Launcher: Launcher" }) : Commands.get(modelData)
									iconColor: open ? Theme.accentBlue : Theme.textDim
									onClicked: {
										if (!open)
											Panels.open("launcher", modelData);
										else if (!root.pane.home() && modelData !== "apps")
											Panels.open("launcher", "apps");
										search.focusInput();
									}
								}
							}

							ScopeButton {
								command: Commands.get("power")
								iconColor: Theme.textDim
								onClicked: Panels.open("power")
							}
						}
					}
				}

				Rectangle {
					Layout.fillWidth: true
					Layout.leftMargin: -Theme.paddingCard
					Layout.rightMargin: -Theme.paddingCard
					Layout.topMargin: -4
					Layout.preferredHeight: 1
					color: Theme.border
				}

				Item {
					id: content
					Layout.fillWidth: true
					Layout.fillHeight: true
					Layout.preferredHeight: Math.min(root.pane.preferredHeight, cardRect.maxListHeight)

					AppsPane {
						id: apps
						anchors.fill: parent
						visible: root.scope === "apps"
						query: visible ? search.text : ""
					}

					EmojiPane {
						id: emoji
						anchors.fill: parent
						visible: root.scope === "emoji"
						query: visible ? search.text : ""
					}

					ClipboardPane {
						id: clipboard
						anchors.fill: parent
						visible: root.scope === "clipboard"
						query: visible ? search.text : ""
					}

					KeysPane {
						id: keys
						anchors.fill: parent
						visible: root.scope === "keys"
						query: visible ? search.text : ""
					}

					SettingsPane {
						id: settings
						anchors.fill: parent
						visible: root.scope === "settings"
						query: visible ? search.text : ""
					}
				}

				ErrorBanner {
					id: errorBanner
					visible: message !== ""
					message: root.pane.error
				}
			}
		}
	}
}
