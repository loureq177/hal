pragma ComponentBehavior: Bound
import "../.."
import "../../widgets"
import "../../widgets/Input.js" as ListNav
import QtQuick
import QtQuick.Layouts

// Rows of the launcher's lists: { label, subtitle, icon, lineIcon, run } and maybe chord,
// changed (the chord in blue), editing (the subtitle in blue), desc (said beside the name of the
// picked row only), argument (what to type after it), accent,
// heading, confirm, setting, armId, usage (Prefs's usage key); run returning false keeps the launcher.
// A row of `tiles` (items too) shows them side by side: Left and Right pick among them.
SelectList {
	id: list

	property var items: []
	property string emptyText: ""
	property string emptyIcon: "search"
	// False hides the sliding highlight and active-row chrome (e.g. while a sibling category rail has focus).
	property bool focused: true
	// Stack label and description on two lines inside each row so descriptions never squeeze sliders.
	property bool stackedDesc: false
	// The row asking for a second press, by its armId, and what it says: no new list.
	property string armedId: ""
	property string armedText: ""
	// The row currently being edited inline (slider, text, shortcut bind): lights up unmistakably.
	property string editingId: ""
	signal editDismissed()
	readonly property int headingHeight: Theme.fontSizeTiny + 10
	property int tilesPerRow: 6
	// An app's tile: the icon, its name on up to tileLines lines under it, both in the middle.
	property int tileLines: 1
	readonly property int tileIcon: 48
	readonly property int tileGap: 8
	readonly property real tileLineHeight: tileLines > 1 ? 1.12 : 1
	readonly property int tileContent: tileIcon + tileGap + tileLines * Math.ceil(tileFont.height * tileLineHeight)
	property int tileHeight: tileContent + 28
	FontMetrics {
		id: tileFont
		font.family: Theme.fontFamily
		font.pixelSize: Theme.fontSizeSmall
	}
	// The tile picked in a row of tiles.
	property int tileIndex: 0
	readonly property int preferredHeight: items.length === 0 ? 120
		: items.reduce((h, it) => h + (it.tiles ? tileHeight : Theme.rowHeight), 0) + items.filter((it, i) => headingAt(i) !== "").length * headingHeight

	// The item picked: the row, or its tile.
	function picked(): var {
		var it = items[currentIndex];
		return it?.tiles ? it.tiles[Math.min(tileIndex, it.tiles.length - 1)] : it;
	}

	// Past a row's end on to the next row of tiles, as a grid reads.
	function stepTile(delta: int): void {
		var n = items[currentIndex]?.tiles?.length ?? 0;
		if (n === 0)
			return;
		var next = Math.min(tileIndex, n - 1) + delta;
		var row = currentIndex + (next < 0 ? -1 : 1);
		var tiles = next >= 0 && next < n ? null : items[row]?.tiles;
		if (!tiles) {
			tileIndex = Math.max(0, Math.min(n - 1, next));
			return;
		}
		tileIndex = next < 0 ? tiles.length - 1 : 0;
		currentIndex = row;
	}

	function headingAt(i: int): string {
		var h = items[i]?.heading ?? "";
		return h !== "" && (i === 0 || items[i - 1].heading !== h) ? h : "";
	}

	// The list is made again as a row changes: the row stays selected.
	function keepIndex(change: var): void {
		var index = currentIndex;
		change();
		Qt.callLater(() => currentIndex = Math.min(index, count - 1));
	}

	function reset(): void {
		// The rows stay as they change: scrolled away from the first, nothing else goes up.
		if (currentIndex === 0)
			positionViewAtBeginning();
		currentIndex = 0;
		tileIndex = 0;
		confirm.reset();
	}

	// At the top, at once: the launcher opens on the start of its list.
	function rewind(): void {
		positionViewAtBeginning();
		reset();
	}

	wrap: true
	slidingHighlight: focused && editingId === ""
	hoverLocked: editingId !== ""
	// Rows stay as the items change, only their count follows: making every row again
	// was most of a keypress.
	model: ListModel {
		id: slots
	}
	onItemsChanged: ListNav.syncSlots(slots, items.length)
	Component.onCompleted: itemsChanged()
	onActivated: index => {
		var item = items[index]?.tiles ? picked() : items[index];
		if (!item)
			return;
		if (editingId !== "") {
			if (item.armId !== editingId)
				editDismissed();
			return;
		}
		if (item.confirm && !confirm.ask(item.label, list.byPointer))
			return;
		Prefs.noteUsage(item.usage ?? "");
		if (item.run() !== false)
			Panels.close("launcher");
	}

	Confirm {
		id: confirm
	}

	EmptyState {
		visible: list.items.length === 0 && list.emptyText !== ""
		anchors.centerIn: parent
		icon: list.emptyIcon
		text: list.emptyText
	}

	component KeyCaps: Row {
		id: capsRoot
		property string chord: ""
		property bool highlighted: false
		readonly property var parts: chord.split(/( \/ |, )/).reduce((out, p) => out.concat(p === " / " || p === ", "
			? [{ text: p.trim(), cap: false }]
			: p.split(" + ").map(k => ({ text: k, cap: true }))), [])
		spacing: 4
		visible: chord !== ""

		Repeater {
			model: capsRoot.parts
			delegate: Item {
				required property var modelData
				width: modelData.cap ? Math.max(Theme.controlHeightSmall, capText.implicitWidth + 12) : sepText.implicitWidth
				height: Theme.controlHeightSmall

				Rectangle {
					visible: parent.modelData.cap
					anchors.fill: parent
					radius: Theme.roundingSubtle
					color: capsRoot.highlighted ? Theme.raisedBg : Theme.hoverBg
					border.color: Theme.tileBorder
					border.width: Theme.hairline
				}
				StyledText {
					id: capText
					visible: parent.modelData.cap
					anchors.centerIn: parent
					font.pixelSize: Theme.fontSizeTiny
					font.bold: true
					color: capsRoot.highlighted ? Theme.textMain : Theme.textDim
					text: parent.modelData.text
				}
				StyledText {
					id: sepText
					visible: !parent.modelData.cap
					anchors.centerIn: parent
					font.pixelSize: Theme.fontSizeTiny
					color: Theme.textMuted
					text: parent.modelData.text
				}
			}
		}
	}

	component StepArrow: Item {
		id: wrap
		property string glyph: ""
		property bool show: false
		property bool active: false
		property bool staticIndicator: false
		signal clicked()
		visible: show
		anchors.verticalCenter: parent.verticalCenter
		implicitWidth: arrowText.implicitWidth + 6
		implicitHeight: 24
		StyledText {
			id: arrowText
			anchors.centerIn: parent
			text: wrap.glyph
			color: arrowArea.containsMouse ? Theme.textMain : Theme.textDim
			opacity: wrap.active ? 1 : wrap.staticIndicator ? 0.75 : 0
		}
		MouseArea {
			id: arrowArea
			anchors.fill: parent
			enabled: wrap.active
			hoverEnabled: true
			cursorShape: Qt.PointingHandCursor
			onClicked: wrap.clicked()
		}
	}

	component SettingValue: Row {
		id: svRoot
		required property var setting
		property bool selected: false
		property bool editing: false
		property bool sliderInteractive: true
		property int maxDisplayWidth: 340
		signal stepRequested(int delta)
		signal valueSet(var value)

		readonly property string kind: setting?.kind ?? ""
		readonly property bool changed: !!setting?.changed
		readonly property bool choiceSlider: !!setting?.hasSlider && kind === "enum" && Array.isArray(setting?.choices) && setting.choices.length > 1
		readonly property bool steppable: kind === "enum" && !choiceSlider && !setting?.stepless
		readonly property color tint: editing || changed ? Theme.accentBlue : selected ? Theme.textMain : Theme.textDim
		readonly property real fraction: {
			if (!setting?.hasSlider)
				return -1;
			if (choiceSlider) {
				var idx = setting.choices.findIndex(c => c.value === setting.value);
				return idx >= 0 ? idx / (setting.choices.length - 1) : 0;
			}
			return Math.max(0, Math.min(1, (Number(setting.value) - setting.min) / (setting.max - setting.min)));
		}

		function scrub(t: real): void {
			if (!setting)
				return;
			if (choiceSlider) {
				var i = Math.round(t * (setting.choices.length - 1));
				svRoot.valueSet(setting.choices[i].value);
				return;
			}
			var raw = setting.min + t * (setting.max - setting.min);
			var step = setting.step || 1;
			var snapped = Math.round((raw - setting.min) / step) * step + setting.min;
			var clamped = Math.max(setting.min, Math.min(setting.max, snapped));
			svRoot.valueSet(kind === "int" ? Math.round(clamped) : Number(clamped.toFixed(4)));
		}

		spacing: 8

		Rectangle {
			visible: svRoot.kind === "bool" && svRoot.changed
			anchors.verticalCenter: parent.verticalCenter
			width: 6
			height: 6
			radius: 3
			color: Theme.accentBlue
		}
		Toggle {
			visible: svRoot.kind === "bool"
			anchors.verticalCenter: parent.verticalCenter
			on: !!svRoot.setting?.value
		}
		Rectangle {
			readonly property string swatch: svRoot.setting?.swatch ?? ""
			visible: swatch !== ""
			anchors.verticalCenter: parent.verticalCenter
			width: 14
			height: 14
			radius: width / 2
			color: swatch || "transparent"
			border.color: Theme.tileBorderHover
			border.width: 1
		}

		StepArrow { glyph: "‹"; show: svRoot.kind === "enum" && !svRoot.choiceSlider; active: svRoot.selected && svRoot.steppable; onClicked: svRoot.stepRequested(-1) }
		StyledText {
			visible: svRoot.kind !== "bool"
			anchors.verticalCenter: parent.verticalCenter
			width: Math.min(implicitWidth, svRoot.maxDisplayWidth)
			elide: Text.ElideRight
			textFormat: Text.PlainText
			text: svRoot.setting?.display ?? ""
			tabular: true
			font.pixelSize: Theme.fontSizeSmall
			font.bold: svRoot.editing
			color: svRoot.tint
		}
		StepArrow { id: nextWrap; glyph: "›"; show: svRoot.kind === "enum" && !svRoot.choiceSlider; active: svRoot.selected && svRoot.steppable; staticIndicator: !svRoot.steppable; onClicked: svRoot.stepRequested(1) }

		ScrubSlider {
			visible: svRoot.fraction >= 0
			anchors.verticalCenter: parent.verticalCenter
			width: 96
			height: 24
			fraction: svRoot.fraction
			trackHeight: 4
			hoverExpands: true
			expandOnHighlight: true
			highlighted: svRoot.editing
			showThumb: svRoot.editing
			thumbSize: 12
			interactive: svRoot.sliderInteractive
			hitPaddingY: 8
			accentColor: svRoot.editing || svRoot.changed || pressed || hovered ? Theme.accentBlue : Theme.textDim
			onScrubbed: f => svRoot.scrub(f)

			WheelSteps {
				enabled: svRoot.sliderInteractive
				onStepped: delta => svRoot.stepRequested(-delta)
			}
		}
		Item {
			visible: svRoot.kind !== "enum" || svRoot.choiceSlider
			width: nextWrap.implicitWidth
			height: 1
		}
	}

	delegate: ListRow {
		id: row

		// Blank for a row on its way out.
		readonly property var modelData: list.items[index] ?? ({ label: "" })
		readonly property string heading: list.headingAt(index)
		readonly property bool activeSelected: selected && list.focused
		readonly property bool isEditing: list.editingId !== "" && modelData.armId === list.editingId
		readonly property bool armed: modelData.confirm !== undefined && confirm.armed === modelData.label
		readonly property bool armedOutside: list.armedId !== "" && modelData.armId === list.armedId
		readonly property color tint: isEditing || modelData.accent ? Theme.accentBlue
			: armed || armedOutside ? Theme.warning
			: activeSelected ? Theme.textMain : Theme.textDim
		readonly property string rawDesc: activeSelected || modelData.alwaysDesc === true
			? (typeof modelData.desc === "function" ? modelData.desc() : (modelData.desc ?? ""))
			: ""
		readonly property string detailLine: armedOutside ? list.armedText
			: armed && confirm.byPointer ? "Click again to " + modelData.confirm
			: armed ? (modelData.chord ? Keybinds.prose(modelData.chord) + " or " : "") + "Enter again to " + modelData.confirm
			: rawDesc

		readonly property var tiles: modelData.tiles ?? null
		readonly property real tileWidth: width / list.tilesPerRow

		height: (tiles ? list.tileHeight : Theme.rowHeight) + topInset
		topInset: heading !== "" ? list.headingHeight : 0
		highlightPart: tiles && selected ? tileSpot : null

		// Where the picked tile is, for the highlight to light.
		Item {
			id: tileSpot
			x: Math.min(list.tileIndex, (row.tiles?.length ?? 1) - 1) * row.tileWidth + 3
			y: row.topInset + 2
			width: Math.max(0, row.tileWidth - 6)
			// Clear of the row below.
			height: list.tileHeight - 8
		}

		Row {
			visible: row.tiles !== null
			y: row.topInset

			Repeater {
				model: row.tiles ?? []

				delegate: Item {
					id: tile
					required property var modelData
					required property int index
					width: row.tileWidth
					height: list.tileHeight

					HoverSelect {
						onSelected: {
							list.currentIndex = row.index;
							list.tileIndex = tile.index;
						}
					}

					Press {
						id: tilePress
						target: tile
						depth: 0.94
					}

					MouseArea {
						anchors.fill: parent
						cursorShape: Qt.PointingHandCursor
						onPressed: tilePress.restart()
						onClicked: {
							list.currentIndex = row.index;
							list.tileIndex = tile.index;
							list.byPointer = true;
							list.activated(row.index);
						}
					}

					AppIcon {
						anchors.horizontalCenter: parent.horizontalCenter
						y: Math.round((list.tileHeight - 6 - list.tileContent) / 2)
						source: tile.modelData.icon ? Commands.iconSource(tile.modelData.icon) : ""
						lineIcon: tile.modelData.lineIcon ?? ""
						iconSize: list.tileIcon
						lineSize: 24
						color: Theme.textMain
					}

					StyledText {
						anchors.horizontalCenter: parent.horizontalCenter
						readonly property bool armed: list.armedId !== "" && tile.modelData.armId === list.armedId
						y: Math.round((list.tileHeight - 6 - list.tileContent) / 2) + list.tileIcon + list.tileGap
						width: parent.width - 12
						horizontalAlignment: Text.AlignHCenter
						font.pixelSize: Theme.fontSizeSmall
						color: armed ? Theme.warning : tile.modelData.subtitle ? Theme.accentBlue : Theme.textMain
						wrapMode: list.tileLines > 1 ? Text.Wrap : Text.NoWrap
						maximumLineCount: list.tileLines
						lineHeight: list.tileLineHeight
						elide: Text.ElideRight
						textFormat: Text.PlainText
						// The second press's warning in place of the name.
						text: armed ? list.armedText : tile.modelData.label + (tile.modelData.subtitle ? " · " + tile.modelData.subtitle : "")
					}
				}
			}
		}

		// The heading's name inside its divider: ── NAME ──────
		SectionDivider {
			visible: row.heading !== ""
			width: parent.width
			height: list.headingHeight
			title: row.heading
		}

		// Unmistakable active-edit highlight when this row is actively being edited.
		Rectangle {
			visible: row.isEditing && row.tiles === null
			anchors.fill: parent
			anchors.topMargin: row.topInset
			radius: Theme.roundingElement
			color: Theme.tint(Theme.accentBlue)
			border.color: Theme.accentBlue
			border.width: Math.max(2, Theme.borderSize)
		}

		RowLayout {
			visible: row.tiles === null
			anchors.fill: parent
			anchors.topMargin: row.topInset
			anchors.leftMargin: 12
			anchors.rightMargin: 12
			spacing: 12

			AppIcon {
				Layout.preferredWidth: Theme.rowIcon
				Layout.preferredHeight: Theme.rowIcon
				source: row.modelData.icon ? Commands.iconSource(row.modelData.icon) : ""
				lineIcon: row.modelData.lineIcon ?? ""
				iconSize: Theme.rowIcon
				lineSize: 22
				color: row.tint
			}

			ColumnLayout {
				visible: list.stackedDesc
				Layout.fillWidth: true
				Layout.minimumWidth: 0
				Layout.alignment: Qt.AlignVCenter
				spacing: 2

				RowLayout {
					Layout.fillWidth: true
					Layout.minimumWidth: 0
					spacing: 8

					StyledText {
						Layout.fillWidth: true
						Layout.minimumWidth: 0
						Layout.maximumWidth: (row.modelData.subtitle ?? "") === "" ? Infinity : Math.ceil(implicitWidth)
						font.bold: row.isEditing || (row.modelData.accent ?? false)
						color: row.isEditing ? Theme.textStrong : row.modelData.accent ? Theme.accentBlue : Theme.textMain
						elide: Text.ElideRight
						textFormat: Text.PlainText
						text: row.modelData.label ?? ""
					}

					StyledText {
						visible: (row.modelData.subtitle ?? "") !== ""
						Layout.fillWidth: true
						font.pixelSize: Theme.fontSizeTiny
						color: Theme.textMuted
						elide: Text.ElideRight
						textFormat: Text.PlainText
						text: row.modelData.subtitle ?? ""
					}
				}

				StyledText {
					visible: row.detailLine !== ""
					Layout.fillWidth: true
					font.pixelSize: Theme.fontSizeTiny
					color: row.armed || row.armedOutside ? Theme.warning : Theme.textDim
					elide: Text.ElideRight
					textFormat: Text.PlainText
					text: row.detailLine
				}
			}

			StyledText {
				visible: !list.stackedDesc
				Layout.fillWidth: (row.modelData.subtitle ?? "") === "" && row.rawDesc === ""
				Layout.minimumWidth: 0
				Layout.maximumWidth: row.width * 0.55
				font.bold: row.modelData.accent ?? false
				color: row.modelData.accent ? Theme.accentBlue : Theme.textMain
				elide: Text.ElideRight
				textFormat: Text.PlainText
				text: row.modelData.label ?? ""
			}

			// A field to fill, as the search field shows it once picked: something to type after the name.
			Rectangle {
				visible: !list.stackedDesc && (row.modelData.argument ?? "") !== ""
				Layout.preferredWidth: argumentLabel.implicitWidth + 16
				Layout.preferredHeight: 24
				radius: Theme.roundingSubtle
				color: Theme.alpha(Theme.accentBlue, row.activeSelected ? 0.14 : 0.08)
				border.color: Theme.alpha(Theme.accentBlue, 0.45)
				border.width: 1

				StyledText {
					id: argumentLabel
					anchors.centerIn: parent
					font.pixelSize: Theme.fontSizeSmall
					color: Theme.accentBlue
					text: row.modelData.argument ?? ""
				}
			}

			StyledText {
				visible: !list.stackedDesc
				Layout.fillWidth: true
				Layout.minimumWidth: 0
				font.pixelSize: Theme.fontSizeSmall
				color: row.armed || row.armedOutside ? Theme.warning : Theme.textDim
				elide: Text.ElideRight
				text: row.armed || row.armedOutside ? row.detailLine
					: [row.modelData.subtitle ?? "", row.rawDesc].filter(t => t !== "").join(" · ")
			}

			SettingValue {
				visible: row.modelData.setting !== undefined
				setting: row.modelData.setting ?? null
				selected: row.activeSelected
				editing: row.isEditing
				sliderInteractive: list.editingId === "" || row.isEditing
				maxDisplayWidth: list.stackedDesc ? Math.max(120, Math.round(row.width * 0.36)) : 340
				onStepRequested: delta => {
					if (list.editingId !== "" && !row.isEditing)
						return;
					var s = row.modelData.setting;
					if (!s?.stepBy)
						return;
					list.pickByPointer(row.index);
					list.keepIndex(() => s.stepBy(delta));
				}
				onValueSet: val => {
					if (list.editingId !== "" && !row.isEditing)
						return;
					var s = row.modelData.setting;
					if (!s?.setValue)
						return;
					list.pickByPointer(row.index);
					list.keepIndex(() => s.setValue(val));
				}
			}

			StyledText {
				visible: row.modelData.chevron === true
				text: "›"
				font.bold: true
				color: row.activeSelected ? Theme.textMain : Theme.textDim
			}

			KeyCaps {
				chord: row.modelData.chord ?? ""
				highlighted: row.activeSelected
			}
		}
	}
}
