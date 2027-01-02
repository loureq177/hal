pragma ComponentBehavior: Bound
import "../.."
import "../../widgets"
import "../../widgets/Input.js" as ListNav
import "."
import QtQuick
import QtQuick.Layouts

// How long Focus stays on, an optional goal, and what it changes besides.
SubViewPage {
	id: root

	title: "Focus"
	subtitle: !Modes.focus ? "" : [
		Modes.focusGoal,
		Modes.focusLeft > 0
			? Modes.timerText(Modes.focusLeft) + " left · until " + Modes.clockText(Modes.focusUntil)
			: Modes.focusUntil > 0 ? "Until " + Modes.clockText(Modes.focusUntil) : "Until turned off"
	].filter(s => s !== "").join(" · ")
	enabledState: Modes.focus
	tone: Theme.warning
	toggleKey: "F"
	spacing: 8
	onToggleRequested: Modes.focus = !Modes.focus

	readonly property double now: visible ? Panels.now.getTime() : 0
	readonly property var choices: [
		{ name: "Until turned off", minutes: 0 },
		{ name: "15 minutes", minutes: 15 },
		{ name: "25 minutes", minutes: 25 },
		{ name: "30 minutes", minutes: 30 },
		{ name: "1 hour", minutes: 60 },
		{ name: "2 hours", minutes: 120 },
		{ name: "Until morning", untilMorning: true }
	]
	readonly property var options: [
		{ key: "focusWallpaper", text: "Black wallpaper", hotkey: "W" },
		{ key: "focusDim", text: "Dim other windows", hotkey: "D" }
	]
	property int navRow: 0
	readonly property int rowCount: choices.length + options.length

	function morning(from: double): double {
		var [h, m] = (Modes.dayStart || "06:00").split(":").map(Number);
		var d = new Date(from);
		if (d.getHours() > h || (d.getHours() === h && d.getMinutes() >= m))
			d.setDate(d.getDate() + 1);
		d.setHours(h, m, 0, 0);
		return d.getTime();
	}

	function endOf(c): double {
		return c.untilMorning ? morning(now) : (c.minutes > 0 ? now + c.minutes * 60000 : 0);
	}

	function pick(c): void {
		var typed = goalInput.text.trim();
		Modes.focusFor(c.minutes ?? 0, c.untilMorning ? morning(Date.now()) : 0, typed !== "" ? typed : undefined);
	}

	function flip(key: string): void {
		Prefs.set(key, !Prefs.values[key]);
	}

	function activateRow(index: int): void {
		if (index < choices.length)
			pick(choices[index]);
		else if (index < rowCount)
			flip(options[index - choices.length].key);
	}

	onVisibleChanged: {
		if (visible) {
			navRow = 0;
			goalInput.text = Modes.focusGoal;
		}
	}

	Connections {
		target: Modes
		function onFocusGoalChanged() {
			if (!goalInput.activeFocus)
				goalInput.text = Modes.focusGoal;
		}
	}

	Keys.onPressed: event => {
		if (goalInput.activeFocus)
			return;
		var row = ListNav.step(event, rowCount, navRow);
		if (row >= 0) {
			navRow = row;
		} else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
			event.isAutoRepeat || root.activateRow(navRow);
		} else if (event.key === Qt.Key_Space) {
			if (!event.isAutoRepeat) {
				if (navRow >= choices.length)
					root.flip(options[navRow - choices.length].key);
				else
					Modes.focus = !Modes.focus;
			}
		} else if (event.key === Qt.Key_F) {
			event.isAutoRepeat || (Modes.focus = !Modes.focus);
		} else if (event.key === Qt.Key_W || event.key === Qt.Key_D) {
			event.isAutoRepeat || root.flip(event.key === Qt.Key_W ? "focusWallpaper" : "focusDim");
		} else if (!root.handleBackKey(event)) {
			return;
		}
		event.accepted = true;
	}

	// Inline optional Focus goal (Enter activates/updates, × clears).
	Rectangle {
		Layout.fillWidth: true
		implicitHeight: Theme.controlHeight + 6
		radius: Theme.roundingElement
		color: Modes.focus && Modes.focusGoal !== "" ? Theme.tint(Theme.warning) : Theme.raised
		border.color: goalInput.activeFocus ? Theme.warning : (Modes.focus && Modes.focusGoal !== "" ? Theme.tintBorder(Theme.warning) : Theme.tileBorder)
		border.width: Theme.hairline

		RowLayout {
			anchors.fill: parent
			anchors.leftMargin: 10
			anchors.rightMargin: 6
			spacing: 6

			LineIcon {
				name: "target"
				size: 14
				color: goalInput.activeFocus || (Modes.focus && Modes.focusGoal !== "") ? Theme.warning : Theme.textDim
			}

			TextInput {
				id: goalInput
				Layout.fillWidth: true
				Layout.alignment: Qt.AlignVCenter
				font.family: Theme.fontFamily
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textMain
				selectionColor: Theme.warning
				clip: true

				Keys.onPressed: event => {
					if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
						if (!event.isAutoRepeat) {
							Modes.setFocusGoal(goalInput.text);
							root.forceActiveFocus();
						}
						event.accepted = true;
					} else if (event.key === Qt.Key_Escape) {
						goalInput.text = Modes.focusGoal;
						root.forceActiveFocus();
						event.accepted = true;
					}
				}

				Text {
					anchors.fill: parent
					text: "Optional goal… (Enter to focus)"
					font: goalInput.font
					color: Theme.textDim
					verticalAlignment: Text.AlignVCenter
					elide: Text.ElideRight
					visible: goalInput.text === ""
				}
			}

			IconButton {
				visible: goalInput.text.trim() !== "" || Modes.focusGoal !== ""
				compact: true
				icon: "x"
				onClicked: {
					goalInput.text = "";
					Modes.focusGoal = "";
				}
			}
		}
	}

	Rectangle {
		Layout.fillWidth: true
		Layout.preferredHeight: 1
		color: Theme.border
	}

	Repeater {
		model: root.choices

		delegate: ActionRow {
			id: row

			required property var modelData
			required property int index
			readonly property double end: root.endOf(modelData)

			filled: true
			rowHeight: Theme.controlHeight + 8
			selected: root.navRow === index
			onSelectRequested: root.navRow = row.index
			onClicked: {
				root.navRow = row.index;
				root.pick(row.modelData);
			}

			StyledText {
				Layout.fillWidth: true
				text: row.modelData.name
				elide: Text.ElideRight
			}

			StyledText {
				visible: row.end > 0
				text: "Until " + Modes.clockText(row.end)
				tabular: true
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textDim
			}
		}
	}

	Rectangle {
		Layout.fillWidth: true
		Layout.preferredHeight: 1
		color: Theme.border
	}

	Repeater {
		model: root.options

		delegate: ActionRow {
			id: option

			required property var modelData
			required property int index
			readonly property int rowIndex: root.choices.length + index

			selected: root.navRow === rowIndex
			rowHeight: Theme.controlHeight + 8
			rightMargin: 4
			onSelectRequested: root.navRow = option.rowIndex
			onClicked: {
				root.navRow = option.rowIndex;
				root.flip(option.modelData.key);
			}

			StyledText {
				Layout.fillWidth: true
				text: option.modelData.text
				elide: Text.ElideRight
			}

			HotkeyHint {
				key: option.modelData.hotkey
				lit: option.selected || option.hovered
			}

			Toggle {
				on: Prefs.values[option.modelData.key]
				tone: Theme.warning
				interactive: true
				onToggled: {
					root.navRow = option.rowIndex;
					root.flip(option.modelData.key);
				}
			}
		}
	}
}
