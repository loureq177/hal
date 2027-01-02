pragma ComponentBehavior: Bound
import ".."
import "../PowerModel.js" as Power
import "../widgets"
import QtQuick

// Frosted glass session deck (Lock, Suspend | Log out, Reboot, Power off) with
// single-letter keycaps (L/S/O/R/P) and inline second-press confirmation for destructive actions.
OverlayPanel {
	id: root

	property int currentIndex: 0
	// Reboot and Power off stay immediate by default; press W to toggle "When done" for deferrable actions.
	property bool deferWhenDone: false
	readonly property bool deferActive: Commands.sleepBlocked && deferWhenDone && Commands.pendingPowerAction === ""
	readonly property bool hasPendingPower: Commands.pendingPowerAction !== ""

	readonly property var keyMap: ({
		lock: "L",
		suspend: "S",
		logout: "O",
		reboot: "R",
		poweroff: "P"
	})

	readonly property var actions: Commands.all
		.filter(c => c.group === "session" && root.keyMap[c.id])
		.map(c => ({
			id: c.id,
			name: c.name,
			icon: c.icon,
			confirm: c.confirm ?? "",
			key: root.keyMap[c.id] ?? "",
			danger: c.id === "poweroff",
			deferrable: Power.isDeferrable(c.id),
			run: c.run
		}))

	panelName: "power"

	anchors { top: false; bottom: false; left: false; right: false }
	surfaceWidth: Math.min(root.fullWidth, tileRow.implicitWidth + 124)
	surfaceHeight: Math.min(root.fullHeight, 320)

	readonly property string hintsTitle: "Power"
	readonly property var hints: [["←→ / JK", "Select"], ["↵", confirm.armed !== "" ? "Confirm" : "Run"]].concat(
		Commands.sleepBlocked && !root.hasPendingPower ? [["W", "When done"]] : [],
		root.hasPendingPower ? [["X", "Cancel pending"]] : [],
		[["Esc", confirm.armed !== "" ? "Cancel" : "Close"]])

	onShownChanged: {
		if (shown) {
			currentIndex = 0;
			deferWhenDone = false;
			confirm.reset();
			Commands.refreshSleepBlockers();
			focusStage();
		} else {
			confirm.reset();
		}
	}

	function step(delta: int): void {
		var n = actions.length;
		if (n === 0)
			return;
		confirm.reset();
		currentIndex = ((currentIndex + delta) % n + n) % n;
	}

	function trigger(index: int, byPointer: bool): void {
		var item = actions[index];
		if (!item)
			return;
		currentIndex = index;
		if (item.confirm !== "" && !confirm.ask(item.id, byPointer))
			return;
		Panels.close("power");
		if (root.deferActive && item.deferrable) {
			Commands.queuePower(item.id, true);
			return;
		}
		if (root.hasPendingPower) {
			Commands.cancelPendingPower(false);
			if (item.id === "suspend") {
				Commands.suspendNow();
				return;
			}
		}
		item.run();
	}

	Confirm {
		id: confirm
	}

	onKeyPressed: event => {
		var key = event.key;
		if (key === Qt.Key_Escape || key === Qt.Key_Q) {
			if (!event.isAutoRepeat) {
				if (confirm.armed !== "")
					confirm.reset();
				else
					Panels.close("power");
			}
		} else if (key === Qt.Key_Right || key === Qt.Key_Down || key === Qt.Key_J || (key === Qt.Key_L && (event.modifiers & Qt.ControlModifier))) {
			root.step(1);
		} else if (key === Qt.Key_Tab || key === Qt.Key_Backtab) {
			root.step(key === Qt.Key_Backtab || (event.modifiers & Qt.ShiftModifier) ? -1 : 1);
		} else if (key === Qt.Key_Left || key === Qt.Key_Up || key === Qt.Key_K || key === Qt.Key_H) {
			root.step(-1);
		} else if (key === Qt.Key_Return || key === Qt.Key_Enter) {
			if (!event.isAutoRepeat)
				root.trigger(root.currentIndex, false);
		} else if (!event.isAutoRepeat && event.modifiers === Qt.NoModifier) {
			if (key === Qt.Key_W && Commands.sleepBlocked && !root.hasPendingPower) {
				confirm.reset();
				root.deferWhenDone = !root.deferWhenDone;
			} else if (key === Qt.Key_X && root.hasPendingPower) {
				Commands.cancelPendingPower(true);
			} else {
				var idx = root.actions.findIndex(a => a.key !== "" && key === a.key.charCodeAt(0));
				if (idx < 0)
					return;
				root.trigger(idx, false);
			}
		} else {
			return;
		}
		event.accepted = true;
	}

	// Unified frosted glass deck anchoring the 5 session tiles behind one GPU shadow.
	Squircle {
		id: deck
		anchors { fill: tileRow; margins: -14 }
		scale: tileRow.scale
		radius: Theme.roundingShown; color: Theme.surface; borderColor: Theme.selectionBorder; borderWidth: Theme.hairline
		shadow: true; shadowOffsetY: 14; shadowBlur: 32; shadowOpacity: 0.48
		MouseArea { anchors.fill: parent }
	}

	Row {
			id: tileRow
			anchors.horizontalCenter: parent.horizontalCenter
			y: 56 + Math.round((1 - root.progress) * 20)
			spacing: 10
			scale: 0.94 + 0.06 * root.progress

			Repeater {
				model: root.actions

				delegate: Item {
					id: slot
					required property var modelData
					required property int index

					readonly property bool selected: index === root.currentIndex
					readonly property bool armed: confirm.armed === modelData.id
					readonly property bool groupStart: modelData.id === "logout"
					readonly property int sepGap: groupStart ? 21 : 0
					readonly property bool deferredTile: (root.deferActive && modelData.deferrable)
						|| (Commands.sleepBlocked && !root.hasPendingPower && modelData.id === "suspend")
					readonly property color deferTone: root.deferActive ? Theme.accentBlue : Theme.warning
					readonly property color tone: armed ? (modelData.danger ? Theme.critical : Theme.warning)
						: modelData.danger && selected ? Theme.critical
						: Theme.accentBlue

					width: 132 + sepGap
					height: 128

					// Quiet hairline separating instant actions (Lock, Suspend) from confirm-gated ones.
					Rectangle {
						visible: slot.groupStart
						anchors.verticalCenter: parent.verticalCenter
						x: 5; width: 1; height: 82; radius: 0.5; color: Theme.tileBorderHover
					}

					Rectangle {
						id: tile
						x: slot.sepGap; width: 132; height: parent.height
						radius: Theme.roundingElement
						color: slot.armed ? Theme.tintHover(slot.tone) : slot.selected ? Theme.tint(slot.tone) : Theme.raised
						border.color: slot.armed ? slot.tone : slot.selected ? Theme.alpha(slot.tone, 0.58) : Theme.tileBorder
						border.width: slot.armed ? 2 : slot.selected ? 1.5 : Theme.hairline
						Behavior on color { ColorAnimation { duration: Theme.animFast } }
						Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

						// Centered icon badge, action label, and matching monospace keycap.
						Column {
							anchors.centerIn: parent
							width: parent.width - 16
							spacing: 8

							Rectangle {
								anchors.horizontalCenter: parent.horizontalCenter
								width: 46
								height: 46
								radius: Theme.roundingElement
								color: slot.armed ? slot.tone
									: slot.selected ? Theme.tint(slot.tone)
									: Theme.raisedBg
								border.color: slot.armed ? "transparent"
									: slot.selected ? Theme.tintBorder(slot.tone)
									: Theme.tileBorder
								border.width: Theme.hairline

								Behavior on color { ColorAnimation { duration: Theme.animFast } }

								LineIcon {
									anchors.centerIn: parent
									name: slot.modelData.icon
									size: 22
									color: slot.armed ? Theme.bgMain
										: slot.selected ? slot.tone
										: Theme.textMain
								}
							}

							StyledText {
								width: parent.width
								horizontalAlignment: Text.AlignHCenter
								elide: Text.ElideRight; textFormat: Text.PlainText
								text: slot.modelData.name
								font.bold: slot.selected || slot.armed
								color: slot.armed ? slot.tone
									: slot.selected ? Theme.textStrong
									: Theme.textMain
							}

							Rectangle {
								anchors.horizontalCenter: parent.horizontalCenter
								width: Math.max(22, keyLbl.implicitWidth + 12); height: Math.max(19, keyLbl.implicitHeight + 4)
								radius: Math.min(4, Theme.roundingSubtle)
								color: slot.armed ? slot.tone : slot.selected ? Theme.tint(slot.tone) : Theme.raisedBg
								border.color: slot.armed ? "transparent" : slot.selected ? Theme.tintBorder(slot.tone) : Theme.tileBorder
								border.width: slot.armed ? 0 : 1
								StyledText {
									id: keyLbl
									anchors.centerIn: parent
									text: slot.modelData.key; mono: true; textFormat: Text.PlainText
									font.pixelSize: Theme.fontSizeTiny; font.bold: true
									color: slot.armed ? Theme.bgMain : slot.selected ? slot.tone : Theme.textDim
								}
							}
						}

						Rectangle {
							visible: slot.deferredTile
							anchors { right: parent.right; top: parent.top; rightMargin: 8; topMargin: 8 }
							width: 20; height: 20; radius: Theme.roundingSubtle
							color: Theme.tint(slot.deferTone); border.color: Theme.tintBorder(slot.deferTone); border.width: Theme.hairline
							LineIcon { anchors.centerIn: parent; name: "hourglass"; size: 11; color: slot.deferTone }
						}

						Press {
							id: tilePress
							target: tile
							depth: 0.96
						}

						HoverSelect {
							id: hoverSel
							enabled: root.shown
							onSelected: {
								if (root.currentIndex !== slot.index) {
									confirm.reset();
									root.currentIndex = slot.index;
								}
							}
						}

						MouseArea {
							anchors.fill: parent
							cursorShape: Qt.PointingHandCursor
							onPressed: tilePress.restart()
							onClicked: root.trigger(slot.index, true)
						}
					}
				}
			}
		}

		// Unified frosted glass status / confirmation pill below the deck (zero stacked clutter).
		Column {
			id: statusCol
			anchors.horizontalCenter: parent.horizontalCenter
			y: tileRow.y + tileRow.height + 28
			spacing: 12

			Item {
				id: powerStatusWrap
				readonly property var armedItem: root.actions.find(a => a.id === confirm.armed) ?? null
				readonly property string confirmAction: !armedItem ? ""
					: armedItem.confirm + (root.deferActive && armedItem.deferrable ? " when done" : "")
				readonly property bool active: armedItem !== null || root.hasPendingPower || Commands.sleepBlocked
				readonly property color accent: armedItem ? (armedItem.danger ? Theme.critical : Theme.warning)
					: root.hasPendingPower ? ((Commands.pendingPowerMeta?.danger ?? false) ? Theme.critical : Theme.warning)
					: (root.deferActive ? Theme.accentBlue : Theme.warning)
				readonly property int maxWidth: Math.max(320, Math.min(root.fullWidth - 80, tileRow.implicitWidth + 28))

				anchors.horizontalCenter: parent.horizontalCenter
				width: Math.min(maxWidth, statusRow.implicitWidth + 24)
				height: active ? 42 : 0
				opacity: active ? 1 : 0
				visible: opacity > 0.01

				Behavior on opacity {
					NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
				}

				Squircle {
					anchors.fill: parent
					radius: Theme.roundingElement
					shadow: true
					shadowOffsetY: 8
					shadowBlur: 20
					shadowOpacity: powerStatusWrap.armedItem ? 0.42 : 0.36
					borderColor: powerStatusWrap.armedItem ? powerStatusWrap.accent : Theme.tintBorder(powerStatusWrap.accent)
					borderWidth: Theme.hairline > 0 ? Theme.hairline : 1
					Behavior on borderColor { ColorAnimation { duration: Theme.animFast } }
				}

				Row {
					id: statusRow
					anchors.centerIn: parent
					spacing: 10

					Rectangle {
						anchors.verticalCenter: parent.verticalCenter
						width: 24; height: 24; radius: Theme.roundingSubtle
						color: Theme.tint(powerStatusWrap.accent); border.color: Theme.tintBorder(powerStatusWrap.accent); border.width: Theme.hairline
						LineIcon {
							anchors.centerIn: parent; size: 13; color: powerStatusWrap.accent
							name: powerStatusWrap.armedItem ? powerStatusWrap.armedItem.icon
								: root.hasPendingPower ? (Commands.pendingPowerMeta?.icon ?? "hourglass") : "hourglass"
						}
					}

					StyledText {
						anchors.verticalCenter: parent.verticalCenter
						width: Math.min(implicitWidth, Math.max(120, powerStatusWrap.maxWidth - 190))
						elide: Text.ElideRight; textFormat: Text.PlainText
						text: powerStatusWrap.armedItem
							? (confirm.byPointer ? "Click again to " + powerStatusWrap.confirmAction
								: "Press Enter or " + powerStatusWrap.armedItem.key + " again to " + powerStatusWrap.confirmAction)
							: root.hasPendingPower
							? ((Commands.pendingPowerMeta?.pendingLabel ?? "Waiting")
								+ (Commands.sleepBlockerSummary !== "" ? " · " + Commands.sleepBlockerSummary : ""))
							: root.deferActive ? ("Waiting for " + Commands.sleepBlockerSummary)
							: (Commands.sleepBlockerSummary + " running")
						font.pixelSize: Theme.fontSizeSmall
						font.bold: true
						color: powerStatusWrap.armedItem ? powerStatusWrap.accent : Theme.textMain
					}

					TextButton {
						anchors.verticalCenter: parent.verticalCenter
						visible: powerStatusWrap.armedItem !== null || root.hasPendingPower
						text: "Cancel"
						key: powerStatusWrap.armedItem ? "Esc" : "X"
						subtle: true
						onClicked: powerStatusWrap.armedItem ? confirm.reset() : Commands.cancelPendingPower(true)
					}

					TextButton {
						anchors.verticalCenter: parent.verticalCenter
						visible: powerStatusWrap.armedItem === null && !root.hasPendingPower && Commands.sleepBlocked
						text: "When done"
						key: "W"
						primary: root.deferActive
						subtle: !root.deferActive
						onClicked: {
							confirm.reset();
							root.deferWhenDone = !root.deferWhenDone;
						}
					}
				}
			}
		}
}
