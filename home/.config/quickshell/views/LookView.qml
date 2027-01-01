pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import Quickshell.Widgets
import QtQuick
import QtQuick.Effects
import QtQuick.Layouts

// Frameless floating card ribbon at the bottom edge for live Theme and Wallpaper switching:
// cards float directly over the live wallpaper (no outer dock box), the picked card lifts out
// of the row, and the radial GLSL bloom erupts directly from that card across the full desktop.
OverlayPanel {
	id: root

	// "theme", "wallpaper", "accent" (accent_blue), or "accent2" (accent_purple)
	property string mode: "theme"
	property int currentIndex: 0
	property bool editingHex: false

	readonly property bool isAccent: mode === "accent" || mode === "accent2"
	readonly property string accentKey: mode === "accent2" ? "accent_purple" : "accent_blue"

	readonly property var themeEntry: Settings.entries.find(e => e.name === "theme.name") ?? null
	readonly property var wallpaperEntry: Settings.entries.find(e => e.id === "wallpaper") ?? null
	readonly property var accentEntry: Settings.entries.find(e => e.name === "colors." + root.accentKey) ?? null
	readonly property var activeEntry: isAccent ? accentEntry : mode === "theme" ? themeEntry : wallpaperEntry

	readonly property var items: {
		if (!root.open || !Array.isArray(root.activeEntry?.choices))
			return [];
		return root.activeEntry.choices.map(c => ({
			label: String(c.label),
			value: root.isAccent ? String(c.value).toLowerCase() : String(c.value),
			thumb: root.isAccent ? "" : (c.thumb ?? ""),
			wallpaperPath: root.isAccent ? "" : root.mode === "theme" ? (c.wallpaperPath ?? "") : String(c.value),
			colors: root.mode === "theme" ? (c.colors ?? null) : null
		}));
	}

	readonly property string committedValue: isAccent
		? (Theme.committedAccentKey === accentKey ? Theme.committedAccentValue : String(Theme.ui?.colors?.[accentKey] ?? "")).toLowerCase()
		: mode === "theme"
		? (Theme.committedTheme !== "" ? Theme.committedTheme : (Theme.ui?.theme?.name ?? ""))
		: (Theme.committedWallpaper !== "" ? Theme.committedWallpaper : Theme.wallpaperPath)

	readonly property var currentItem: items[currentIndex] ?? null
	readonly property bool isCurrentCommitted: !!currentItem && currentItem.value === committedValue

	// Card & strip geometry: large enough to read every option at a glance while keeping >82% of the wallpaper open.
	readonly property int cardW: root.fullWidth >= 2200 ? 196 : 172
	readonly property int cardH: Math.round(cardW * 9 / 16)
	readonly property int cardSpacing: 16
	readonly property int cardTopPad: 26
	readonly property int cardBottomPad: 38
	readonly property int stripH: cardTopPad + cardH + cardBottomPad
	readonly property int pillH: Theme.barHeight
	readonly property int pillBottomMargin: Theme.panelMargin + 6
	// Lift WhichKey above the card ribbon and micro-pill in theme/wallpaper modes.
	hintBottomOffset: root.isAccent ? 0 : pillBottomMargin + pillH + 4 + stripH + Theme.panelMargin

	panelName: "look"
	autoDismiss: false
	onBackdropPressed: cancelAndClose()

	anchors { top: false; bottom: true; left: false; right: false }
	surfaceWidth: root.isAccent
		? Math.min(root.fullWidth, accentCapsule.width + 80)
		: Math.min(root.fullWidth, Math.max(strip.width, microPill.width) + 64)
	surfaceHeight: root.isAccent
		? (58 + Theme.panelMargin + 12 + 64)
		: (root.stripH + root.pillH + root.pillBottomMargin + 40)

	readonly property string hintsTitle: ({ accent2: "Second accent", accent: "Accent", wallpaper: "Wallpaper" })[root.mode] ?? "Theme"
	readonly property var hints: root.editingHex ? [["↵", "Apply hex"], ["Esc", "Cancel"]]
		: [["←→ / HL", "Preview"]].concat(root.isAccent ? [["#", "Custom hex"]] : [], [["↵", "Apply"], ["Esc", "Cancel"]])

	Component.onDestruction: Theme.clearPreview()

	onShownChanged: {
		if (!shown) {
			previewTimer.stop();
			Theme.clearPreview();
			editingHex = false;
		}
	}

	onOpened: newMode => {
		var next = newMode === "wallpaper" || newMode === "accent" || newMode === "accent2" ? newMode : "theme";
		Settings.refreshUi(Object.keys(Settings.uiChoices).length === 0);
		if (next === "wallpaper" || Theme.wallpapers.length === 0)
			Theme.refreshWallpapers();
		root.editingHex = false;
		root.mode = next;
		Qt.callLater(() => {
			root.jumpToCommitted();
			if (!root.isAccent)
				root.originForIndex(root.currentIndex);
			root.focusStage();
		});
	}

	onKeyPressed: event => {
		if (root.editingHex)
			return;
		var key = event.key;
		if (key === Qt.Key_Escape || key === Qt.Key_Q) {
			if (!event.isAutoRepeat)
				root.cancelAndClose();
		} else if (key === Qt.Key_Return || key === Qt.Key_Enter) {
			if (!event.isAutoRepeat)
				root.confirmAndClose();
		} else if (root.isAccent && key === Qt.Key_NumberSign) {
			if (!event.isAutoRepeat)
				root.openHexInput();
		} else if (key === Qt.Key_Right || key === Qt.Key_L || key === Qt.Key_Down || key === Qt.Key_J) {
			root.step(1);
		} else if (key === Qt.Key_Left || key === Qt.Key_H || key === Qt.Key_Up || key === Qt.Key_K) {
			root.step(-1);
		} else {
			return;
		}
		event.accepted = true;
	}

	component NavButton: IconButton {
		property int buttonSize: 24
		implicitWidth: buttonSize
		implicitHeight: buttonSize
		hitPadding: buttonSize > 24 ? 4 : 2
		iconSize: buttonSize > 24 ? 16 : 14
		outlined: false
	}

	onItemsChanged: {
		if (items.length === 0) {
			currentIndex = 0;
			return;
		}
		if (currentIndex >= items.length)
			currentIndex = items.length - 1;
	}

	function setRevealOrigin(nx: real, ny: real): void {
		Theme.wallpaperRevealOrigin = Qt.point(
			Math.max(0.05, Math.min(0.95, nx)),
			Math.max(0.05, Math.min(0.95, ny))
		);
	}

	function originForIndex(idx: int): void {
		if (root.fullWidth <= 0 || root.fullHeight <= 0)
			return;
		var ox = (root.fullWidth - root.width) * 0.5;
		var oy = root.fullHeight - root.height;
		var del = strip.itemAtIndex(idx);
		if (del) {
			var pt = del.mapToItem(root.stage, del.width * 0.5, root.cardTopPad + root.cardH * 0.5);
			setRevealOrigin((ox + pt.x) / root.fullWidth, (oy + pt.y) / root.fullHeight);
		} else {
			setRevealOrigin(0.5, (oy + strip.y + root.cardTopPad + root.cardH * 0.5) / root.fullHeight);
		}
	}

	function selectIndex(idx: int, previewNow: bool): void {
		var n = root.items.length;
		if (n === 0)
			return;
		var next = ((idx % n) + n) % n;
		currentIndex = next;
		if (!root.isAccent) {
			stripScroll.reveal(next);
			originForIndex(next);
		}
		if (previewNow) {
			previewTimer.stop();
			applyLivePreview();
			commitCurrent(false);
		} else {
			previewTimer.restart();
		}
	}

	function step(delta: int): void {
		selectIndex(currentIndex + delta, false);
	}

	function jumpToCommitted(): void {
		var target = root.committedValue;
		var i = root.items.findIndex(it => it.value === target);
		currentIndex = i >= 0 ? i : 0;
		if (!root.isAccent)
			strip.positionViewAtIndex(currentIndex, ListView.Center);
	}

	function parseHex(raw: string): string {
		var m = raw.trim().match(/^#?([0-9a-f]{6})$/i);
		return m ? "#" + m[1].toLowerCase() : "";
	}

	function openHexInput(): void {
		editingHex = true;
		hexInput.text = root.currentItem?.value ?? root.committedValue;
		Qt.callLater(() => {
			hexInput.forceActiveFocus();
			hexInput.selectAll();
		});
	}

	function closeHexInput(): void {
		editingHex = false;
		focusStage();
		applyLivePreview();
	}

	function commitHex(): void {
		var hex = parseHex(hexInput.text);
		var entry = root.activeEntry;
		if (hex === "" || !entry)
			return;
		previewTimer.stop();
		Theme.commitAccentPreview(root.accentKey, hex);
		Settings.set(entry, hex);
		editingHex = false;
		var match = root.items.findIndex(i => i.value === hex);
		if (match >= 0)
			root.currentIndex = match;
		focusStage();
	}

	function applyLivePreview(): void {
		if (!root.shown)
			return;
		var item = root.currentItem;
		if (!item)
			return;
		if (root.isAccent) {
			if (item.value === String(Theme.ui?.colors?.[root.accentKey] ?? "").toLowerCase())
				Theme.clearPreview();
			else
				Theme.setAccentPreview(root.accentKey, item.value);
		} else if (root.mode === "theme") {
			if (item.value === (Theme.ui?.theme?.name ?? ""))
				Theme.clearPreview();
			else
				Theme.setPreview(item.colors ?? null, item.wallpaperPath ?? "", item.value);
		} else {
			if (item.value === Theme.wallpaperPath)
				Theme.clearPreview();
			else
				Theme.setPreview(null, item.value, "");
		}
	}

	function commitCurrent(closeIfSame: bool): void {
		previewTimer.stop();
		var item = root.currentItem;
		var entry = root.activeEntry;
		if (!item || !entry)
			return;
		// Pressing Enter (or clicking) again on the already-committed item closes cleanly.
		if (item.value === root.committedValue && Theme.previewColors === null && Theme.previewWallpaperPath === "") {
			if (closeIfSame)
				cancelAndClose();
			return;
		}
		if (root.isAccent)
			Theme.commitAccentPreview(root.accentKey, item.value);
		else if (root.mode === "theme")
			Theme.commitPreview(item.value, item.wallpaperPath ?? "");
		else
			Theme.commitPreview("", item.value);
		Settings.set(entry, item.value);
	}

	function confirmAndClose(): void {
		commitCurrent(false);
		cancelAndClose();
	}

	function cancelAndClose(): void {
		previewTimer.stop();
		Theme.clearPreview();
		if (!Panels.goBack())
			Panels.close("look");
	}

	Timer {
		id: previewTimer
		interval: 45
		onTriggered: root.applyLivePreview()
	}

	// Wheel anywhere on the open desktop flips cleanly through the ribbon or jewels.
	WheelSteps {
		enabled: root.isAccent || strip.contentWidth <= strip.width
		onStepped: delta => root.step(-delta)
	}

		// Frameless floating card ribbon: no enclosing dock box — the wallpaper breathes between cards.
		ListView {
			id: strip
			visible: !root.isAccent
			readonly property int maxW: Math.max(root.cardW + 32, root.fullWidth - Theme.panelMargin * 4)
			readonly property int naturalW: root.items.length > 0
				? root.items.length * root.cardW + (root.items.length - 1) * root.cardSpacing + 32
				: root.cardW + 32

			anchors.horizontalCenter: parent.horizontalCenter
			y: microPill.y - height - 4 + (1 - root.progress) * 26
			width: Math.min(maxW, naturalW)
			height: root.stripH
			orientation: ListView.Horizontal
			spacing: root.cardSpacing
			leftMargin: 16
			rightMargin: 16
			clip: contentWidth > width
			cacheBuffer: 0
			boundsBehavior: Flickable.StopAtBounds
			highlightRangeMode: ListView.ApplyRange
			preferredHighlightBegin: Math.min(120, width * 0.2)
			preferredHighlightEnd: Math.max(width - 120, width * 0.8)
			model: root.items
			currentIndex: root.currentIndex

			WheelScroll {
				id: stripScroll
				flickable: strip
				horizontal: true
			}

			delegate: Item {
				id: slot
				required property var modelData
				required property int index

				readonly property bool isCurrent: index === root.currentIndex
				readonly property bool isCommitted: modelData.value === root.committedValue
				readonly property bool isTheme: root.mode === "theme"
				readonly property var c: modelData.colors ?? null
				readonly property color cBgMain: c?.bg_main ?? Theme.bgMain
				readonly property color cBorder: c?.border ?? Theme.border
				readonly property color cBlue: c?.accent_blue ?? Theme.accentBlue
				readonly property color cPurple: c?.accent_purple ?? Theme.accentPurple
				readonly property color cGreen: c?.accent_green ?? Theme.accentGreen
				readonly property color cWarn: c?.warning ?? Theme.warning
				readonly property color cCrit: c?.critical ?? Theme.critical
				readonly property color cText: c?.text_main ?? Theme.textMain

				width: root.cardW
				height: root.stripH
				z: isCurrent ? 10 : hoverSel.hovered ? 5 : 1

				Item {
					id: cardWrap
					x: 0
					y: root.cardTopPad + (slot.isCurrent ? -10 : hoverSel.hovered ? -4 : 0)
					width: root.cardW
					height: root.cardH
					scale: slot.isCurrent ? 1.07 : hoverSel.hovered ? 1.025 : 1.0
					opacity: slot.isCurrent ? 1.0 : hoverSel.hovered ? 0.98 : 0.88

					Behavior on y {
						NumberAnimation { duration: Theme.animNormal; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
					}
					Behavior on scale {
						NumberAnimation { duration: Theme.animNormal; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
					}
					Behavior on opacity {
						NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
					}

					RectangularShadow {
						anchors.fill: parent
						radius: Theme.roundingElement
						offset.y: slot.isCurrent ? 14 : 6
						blur: slot.isCurrent ? 28 : 14
						color: Theme.alpha(Theme.shadow, slot.isCurrent ? 0.54 : 0.32)
					}

					ClippingRectangle {
						anchors.fill: parent
						radius: Theme.roundingElement
						color: slot.cBgMain

						Image {
							anchors.fill: parent
							source: slot.modelData.thumb ?? ""
							sourceSize: Qt.size(640, 360)
							fillMode: Image.PreserveAspectCrop
							asynchronous: true
							mipmap: true
						}

						// Theme card: paired wallpaper + airy mini frosted window + 5-color palette bar.
						Item {
							visible: slot.isTheme
							anchors.fill: parent

							Rectangle {
								anchors.fill: parent
								gradient: Gradient {
									GradientStop { position: 0.0; color: Theme.alpha(slot.cBgMain, 0.14) }
									GradientStop { position: 0.65; color: Theme.alpha(slot.cBgMain, 0.45) }
									GradientStop { position: 1.0; color: Theme.alpha(slot.cBgMain, 0.90) }
								}
							}

							// Compact miniature frosted window showing real bg_main, accent border, typography & syntax.
							Rectangle {
								anchors.horizontalCenter: parent.horizontalCenter
								y: 12
								width: Math.round(parent.width * 0.66)
								height: Math.round(parent.height * 0.52)
								radius: Theme.roundingSubtle
								color: Theme.alpha(slot.cBgMain, 0.90)
								border.color: slot.cBlue
								border.width: 1.5

								RowLayout {
									anchors.fill: parent
									anchors.margins: 8
									spacing: 8

									StyledText {
										text: "Aa"
										font.pixelSize: 16
										font.bold: true
										color: slot.cText
									}

									Column {
										Layout.fillWidth: true
										spacing: 4

										Row {
											spacing: 3
											Rectangle { width: 18; height: 4; radius: 2; color: slot.cPurple }
											Rectangle { width: 26; height: 4; radius: 2; color: slot.cBlue }
										}
										Row {
											spacing: 3
											Rectangle { width: 24; height: 4; radius: 2; color: slot.cGreen }
											Rectangle { width: 16; height: 4; radius: 2; color: Theme.alpha(slot.cText, 0.75) }
										}
										Row {
											spacing: 3
											Rectangle { width: 14; height: 4; radius: 2; color: slot.cWarn }
											Rectangle { width: 22; height: 4; radius: 2; color: slot.cBorder }
										}
									}
								}
							}

							// Bold 5-color palette bar along the bottom edge.
							RowLayout {
								anchors {
									left: parent.left
									right: parent.right
									bottom: parent.bottom
									leftMargin: 10
									rightMargin: 10
									bottomMargin: 8
								}
								height: 7
								spacing: 3

								Repeater {
									model: [slot.cBlue, slot.cPurple, slot.cGreen, slot.cWarn, slot.cCrit]
									delegate: Rectangle {
										required property color modelData
										Layout.fillWidth: true
										Layout.fillHeight: true
										radius: 3.5
										color: modelData
									}
								}
							}
						}

						// Quiet active check jewel in top-right corner when committed.
						Rectangle {
							visible: slot.isCommitted
							anchors {
								top: parent.top
								right: parent.right
								topMargin: 7
								rightMargin: 7
							}
							width: 20
							height: 20
							radius: 10
							color: Theme.alpha(slot.isTheme ? slot.cBgMain : Theme.bgMain, 0.86)
							border.color: slot.isTheme ? slot.cBlue : Theme.accentBlue
							border.width: 1.5

							LineIcon {
								anchors.centerIn: parent
								name: "check"
								size: 11
								color: slot.isTheme ? slot.cBlue : Theme.accentBlue
							}
						}
					}

					Rectangle {
						anchors.fill: parent
						radius: Theme.roundingElement
						color: "transparent"
						border.color: slot.isCommitted ? (slot.isTheme ? slot.cBlue : Theme.accentBlue)
							: slot.isCurrent ? Theme.alpha(Theme.textStrong, 0.78)
							: Theme.tileBorderHover
						border.width: slot.isCurrent || slot.isCommitted ? 2 : Math.max(1, Theme.hairline)
					}

					Press {
						id: cardPress
						target: cardWrap
						depth: 0.975
					}

					HoverSelect {
						id: hoverSel
						enabled: root.shown && !strip.dragging
						onSelected: root.selectIndex(slot.index, false)
					}

					MouseArea {
						anchors.fill: parent
						cursorShape: Qt.PointingHandCursor
						onPressed: cardPress.restart()
						onClicked: {
							if (slot.isCurrent && slot.isCommitted) {
								root.cancelAndClose();
							} else {
								root.selectIndex(slot.index, true);
							}
						}
					}
				}

				// Frameless Halo name right beneath each floating card (readable on any wallpaper).
				Halo {
					anchors.fill: cardLabel
					source: cardLabel
				}

				StyledText {
					id: cardLabel
					anchors.horizontalCenter: parent.horizontalCenter
					y: root.cardTopPad + root.cardH + 10
					width: root.cardW - 4
					horizontalAlignment: Text.AlignHCenter
					text: slot.modelData.label
					font.pixelSize: Theme.fontSizeSmall
					font.bold: slot.isCurrent || slot.isCommitted
					color: slot.isCommitted ? Theme.accentBlue
						: slot.isCurrent ? Theme.textStrong : Theme.textMain
					opacity: slot.isCurrent || slot.isCommitted ? 1 : 0.82
					elide: Text.ElideRight
				}
			}
		}

		// Whisper-thin Bar-height (30 px) floating micro-pill below the ribbon.
		Item {
			id: microPill
			visible: !root.isAccent
			anchors.horizontalCenter: parent.horizontalCenter
			y: parent.height - height - root.pillBottomMargin + (1 - root.progress) * 18
			width: pillRow.implicitWidth + 12
			height: root.pillH

			Squircle {
				anchors.fill: parent
				radius: Theme.roundingElement
				shadow: true
				shadowOffsetY: 6
				shadowBlur: 20
				shadowOpacity: 0.38
			}

			MouseArea {
				anchors.fill: parent
			}

			RowLayout {
				id: pillRow
				anchors.centerIn: parent
				spacing: 4

				NavButton {
					icon: "chevron-left"
					enabled: root.items.length > 1
					onClicked: root.step(-1)
				}

				Item {
					Layout.preferredWidth: statusRow.implicitWidth + 12
					Layout.preferredHeight: 24

					Rectangle {
						anchors.fill: parent
						radius: Theme.roundingSubtle
						color: statusArea.containsMouse ? Theme.hoverBg : "transparent"
					}

					Row {
						id: statusRow
						anchors.centerIn: parent
						spacing: 6

						LineIcon {
							anchors.verticalCenter: parent.verticalCenter
							name: root.mode === "theme" ? "palette" : "image"
							size: 13
							color: root.isCurrentCommitted ? Theme.accentBlue : Theme.textDim
						}

						StyledText {
							anchors.verticalCenter: parent.verticalCenter
							text: root.items.length === 0 ? "0 / 0"
								: (root.currentIndex + 1) + " / " + root.items.length
							tabular: true
							font.pixelSize: Theme.fontSizeTiny
							color: Theme.accentBlue
						}
					}

					MouseArea {
						id: statusArea
						anchors.fill: parent
						anchors.topMargin: -6
						anchors.bottomMargin: -6
						hoverEnabled: true
						cursorShape: Qt.PointingHandCursor
						onClicked: root.confirmAndClose()
					}
				}

				NavButton {
					icon: "chevron-right"
					enabled: root.items.length > 1
					onClicked: root.step(1)
				}

				NavButton {
					icon: Panels.returnTo ? "arrow-left" : "x"
					iconSize: 13
					onClicked: root.cancelAndClose()
				}
			}
		}

		// Compact bottom-center floating color-jewel capsule for live Accent / Second accent picking.
		Item {
			id: accentCapsule
			visible: root.isAccent
			anchors.horizontalCenter: parent.horizontalCenter
			y: parent.height - height - Theme.panelMargin - 12 + (1 - root.progress) * 20
			width: Math.min(root.fullWidth - Theme.panelMargin * 2, accentRow.implicitWidth + 20)
			height: 58
			scale: 0.94 + 0.06 * root.progress
			transformOrigin: Item.Bottom

			Squircle {
				anchors.fill: parent
				shadow: true
				shadowOffsetY: 10
				shadowBlur: 28
			}

			MouseArea {
				anchors.fill: parent
			}

			RowLayout {
				id: accentRow
				anchors.centerIn: parent
				spacing: 10

				NavButton {
					buttonSize: 32
					icon: "chevron-left"
					enabled: !root.editingHex && root.items.length > 1
					onClicked: root.step(-1)
				}

				// Clickable accent readout (commits on click).
				Item {
					Layout.preferredWidth: Math.max(150, accentTitleCol.implicitWidth + 10)
					Layout.preferredHeight: 38

					Rectangle {
						anchors.fill: parent
						radius: Theme.roundingSubtle
						color: accentTitleArea.containsMouse ? Theme.hoverBg : "transparent"
					}

					MouseArea {
						id: accentTitleArea
						anchors.fill: parent
						hoverEnabled: true
						cursorShape: Qt.PointingHandCursor
						onClicked: root.editingHex ? root.commitHex() : root.confirmAndClose()
					}

					ColumnLayout {
						id: accentTitleCol
						anchors.verticalCenter: parent.verticalCenter
						anchors.left: parent.left
						anchors.leftMargin: 5
						spacing: 1

						StyledText {
							text: (root.mode === "accent2" ? "Second accent" : "Accent")
								+ (root.currentItem ? " · " + root.currentItem.label : "")
							font.pixelSize: Theme.fontSizeSmall
							font.bold: true
							color: Theme.accentBlue
						}

						StyledText {
							text: root.currentItem?.value ?? ""
							tabular: true
							font.pixelSize: Theme.fontSizeTiny
							color: Theme.textDim
						}
					}
				}

				Rectangle {
					Layout.preferredWidth: 1
					Layout.preferredHeight: 26
					color: Theme.tileBorderHover
				}

				// Tactile color jewel rail.
				Row {
					visible: !root.editingHex
					spacing: 8

					Repeater {
						model: root.isAccent ? root.items : []

						delegate: Item {
							id: jewelSlot
							required property var modelData
							required property int index
							readonly property bool selected: index === root.currentIndex
							readonly property bool committed: modelData.value === root.committedValue

							width: 28
							height: 38

							Rectangle {
								anchors.horizontalCenter: parent.horizontalCenter
								y: jewelSlot.selected ? 1 : 4
								width: 26
								height: 26
								radius: 13
								color: jewelSlot.modelData.value
								border.color: jewelSlot.selected ? Theme.textStrong
									: jewelArea.containsMouse ? Theme.alpha(Theme.textMain, 0.55)
									: Theme.alpha(Theme.shadow, 0.45)
								border.width: jewelSlot.selected ? 2.5 : 1
								scale: jewelSlot.selected ? 1.14 : jewelArea.containsMouse ? 1.06 : 1.0

								Behavior on y {
									NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
								}
								Behavior on scale {
									NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
								}
							}

							Rectangle {
								visible: jewelSlot.committed
								anchors.horizontalCenter: parent.horizontalCenter
								anchors.bottom: parent.bottom
								anchors.bottomMargin: 1
								width: 4
								height: 4
								radius: 2
								color: Theme.textMain
							}

							HoverSelect {
								enabled: root.shown && root.isAccent && !root.editingHex
								onSelected: root.selectIndex(jewelSlot.index, false)
							}

							MouseArea {
								id: jewelArea
								anchors.fill: parent
								anchors.margins: -3
								hoverEnabled: true
								cursorShape: Qt.PointingHandCursor
								onClicked: {
									if (jewelSlot.selected && jewelSlot.committed) {
										root.cancelAndClose();
									} else {
										root.selectIndex(jewelSlot.index, true);
									}
								}
							}

							Tip {
								text: jewelSlot.modelData.label + (jewelSlot.committed ? " · Active" : "")
								visible: jewelArea.containsMouse
								x: Math.round((jewelSlot.width - width) / 2)
								y: -height - 10
							}
						}
					}
				}

				// Inline custom hex input (toggled via '#' or pencil button).
				RowLayout {
					visible: root.editingHex
					spacing: 8

					Rectangle {
						readonly property string validHex: root.parseHex(hexInput.text)
						Layout.preferredWidth: 20
						Layout.preferredHeight: 20
						radius: 10
						color: validHex !== "" ? validHex : Theme.raisedBg
						border.color: Theme.tileBorderHover
						border.width: 1
					}

					TextInput {
						id: hexInput
						Layout.preferredWidth: 108
						font.family: Theme.fontMono
						font.pixelSize: Theme.fontSize
						color: Theme.textMain
						selectionColor: Theme.accentBlue
						clip: true
						onTextEdited: {
							var hex = root.parseHex(text);
							if (hex !== "")
								Theme.setAccentPreview(root.accentKey, hex);
						}
						Keys.onPressed: event => {
							if (event.key === Qt.Key_Escape) {
								root.closeHexInput();
								event.accepted = true;
							} else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
								root.commitHex();
								event.accepted = true;
							}
						}
					}
				}

				NavButton {
					buttonSize: 32
					icon: "chevron-right"
					enabled: !root.editingHex && root.items.length > 1
					onClicked: root.step(1)
				}

				NavButton {
					id: hexBtn
					buttonSize: 32
					icon: root.editingHex ? "check" : "pencil"
					iconSize: 14
					iconColor: root.editingHex ? Theme.accentBlue : Theme.textDim
					onClicked: root.editingHex ? root.commitHex() : root.openHexInput()

					Tip {
						text: root.editingHex ? "Apply hex · Enter" : "Custom hex · #"
						visible: hexBtn.hovered && !hexBtn.wasClicked
						x: Math.round((hexBtn.width - width) / 2)
						y: -height - 10
					}
				}

				NavButton {
					buttonSize: 32
					icon: Panels.returnTo ? "arrow-left" : "x"
					iconSize: 15
					onClicked: root.cancelAndClose()
				}
			}
		}
}
