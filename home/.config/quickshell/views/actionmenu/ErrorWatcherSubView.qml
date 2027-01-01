pragma ComponentBehavior: Bound
import "../.."
import "../../DebugLogModel.js" as DebugLog
import "../../widgets"
import "../../widgets/Input.js" as ListNav
import "."
import QtQuick
import QtQuick.Layouts

// Inline drawer subview for Error watcher: toggle daemon, inspect recent logged errors, clear or open log.
SubViewPage {
	id: root

	readonly property var items: Modes.debugEntries
	readonly property var localCounts: DebugLog.summarizeEntries(items)
	readonly property int errorCount: Modes.debugCount > 0 ? Modes.debugErrors : localCounts.errors
	readonly property int warnCount: Modes.debugCount > 0 ? Modes.debugWarnings : localCounts.warnings
	readonly property bool hasErrors: items.length > 0 || Modes.debugCount > 0

	title: "Error watcher"
	subtitle: DebugLog.formatSummary(Modes.debug, root.errorCount, root.warnCount)
	enabledState: Modes.debug
	tone: root.errorCount > 0 ? Theme.critical : Theme.warning
	toggleKey: "G"
	fillHeight: true
	minHeight: 260
	maxHeight: 580
	spacing: 10
	onToggleRequested: Modes.toggleDebug()

	function openLog(): void {
		Panels.close();
		Modes.openDebugLog();
	}

	function clearLog(): void {
		if (!root.hasErrors || Modes.debugClearing)
			return;
		errorList.currentIndex = 0;
		Modes.clearDebugLog();
	}

	onVisibleChanged: {
		Modes.setDebugLogWatching(visible);
		if (visible)
			errorList.currentIndex = 0;
	}
	Component.onDestruction: Modes.setDebugLogWatching(false)

	Keys.onPressed: event => {
		if (event.key === Qt.Key_G || event.key === Qt.Key_Space) {
			event.isAutoRepeat || Modes.toggleDebug();
		} else {
			var row = ListNav.step(event, root.items.length, errorList.currentIndex);
			if (row >= 0) {
				errorList.currentIndex = row;
			} else if (event.key === Qt.Key_C) {
				event.isAutoRepeat || root.clearLog();
			} else if (event.key === Qt.Key_O || event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
				event.isAutoRepeat || root.openLog();
			} else if (!root.handleBackKey(event)) {
				return;
			}
		}
		event.accepted = true;
	}

	Item {
		Layout.fillWidth: true
		Layout.fillHeight: true
		Layout.preferredHeight: root.items.length === 0 ? 150 : Math.min(380, Math.max(150, root.items.length * 74))

		ColumnLayout {
			anchors.centerIn: parent
			width: parent.width - 24
			visible: root.items.length === 0
			spacing: 6

			EmptyState {
				Layout.alignment: Qt.AlignHCenter
				icon: Modes.debugLoading ? "rotate-cw" : Modes.debugCount > 0 ? "triangle-alert" : Modes.debug ? "check" : "bug"
				text: Modes.debugLoading ? "Loading error log…"
					: Modes.debugCount > 0 ? "Open log to inspect entries"
					: Modes.debug ? "No errors logged" : "Error watcher is off"
			}

			StyledText {
				Layout.fillWidth: true
				horizontalAlignment: Text.AlignHCenter
				wrapMode: Text.Wrap
				text: Modes.debugLoading ? "Reading recent entries from errors.jsonl"
					: Modes.debugCount > 0 ? "Summary reports entries outside the recent tail"
					: Modes.debug
						? "Watching Quickshell, Hyprland, and session logs"
						: "Turn on to log shell and system runtime errors"
				font.pixelSize: Theme.fontSizeTiny
				color: Theme.textMuted
			}
		}

		SelectList {
			id: errorList
			anchors.fill: parent
			visible: root.items.length > 0
			model: root.items
			spacing: 6
			slidingHighlight: false

			delegate: ActionRow {
				id: entryRow

				required property var modelData
				required property int index
				readonly property bool isError: modelData.severity === "error"
				readonly property color sevColor: isError ? Theme.critical : Theme.warning
				readonly property bool hasLocation: modelData.location !== "" && modelData.location !== modelData.source

				width: errorList.rowWidth
				height: implicitHeight
				rowHeight: 0
				leftMargin: 10
				rightMargin: 10
				verticalPadding: 8
				filled: true
				interactive: false
				selected: ListView.isCurrentItem
				borderColor: isError ? Theme.tintBorder(Theme.critical) : Theme.tileBorder
				onSelectRequested: errorList.currentIndex = entryRow.index

				ColumnLayout {
					Layout.fillWidth: true
					spacing: 4

					RowLayout {
						Layout.fillWidth: true
						spacing: 6

						LineIcon {
							name: entryRow.isError ? "circle-x" : "triangle-alert"
							size: 13
							color: entryRow.sevColor
						}

						Rectangle {
							implicitWidth: srcLabel.implicitWidth + 10
							implicitHeight: srcLabel.implicitHeight + 4
							radius: Theme.roundingSubtle
							color: Theme.tint(entryRow.sevColor)

							StyledText {
								id: srcLabel
								anchors.centerIn: parent
								text: entryRow.modelData.source
								font.pixelSize: Theme.fontSizeTiny
								font.bold: true
								color: entryRow.sevColor
							}
						}

						StyledText {
							visible: entryRow.hasLocation
							Layout.fillWidth: true
							text: entryRow.modelData.location
							font.family: Theme.fontMono
							font.pixelSize: Theme.fontSizeTiny
							color: Theme.textDim
							elide: Text.ElideMiddle
						}

						Item {
							visible: !entryRow.hasLocation
							Layout.fillWidth: true
						}

						StyledText {
							visible: entryRow.modelData.count > 1
							text: "×" + entryRow.modelData.count
							tabular: true
							font.pixelSize: Theme.fontSizeTiny
							font.bold: true
							color: entryRow.sevColor
						}

						StyledText {
							visible: entryRow.modelData.timeLabel !== ""
							text: entryRow.modelData.timeLabel
							tabular: true
							font.pixelSize: Theme.fontSizeTiny
							color: Theme.textMuted
						}
					}

					StyledText {
						Layout.fillWidth: true
						text: entryRow.modelData.message
						font.pixelSize: Theme.fontSizeSmall
						color: Theme.textMain
						wrapMode: Text.Wrap
						maximumLineCount: 2
						elide: Text.ElideRight
					}
				}
			}
		}
	}

	Rectangle {
		Layout.fillWidth: true
		Layout.preferredHeight: 1
		color: Theme.border
	}

	RowLayout {
		Layout.fillWidth: true
		spacing: 8

		TextButton {
			Layout.fillWidth: true
			icon: "trash"
			text: "Clear"
			key: "C"
			danger: root.hasErrors
			enabled: root.hasErrors && !Modes.debugClearing
			opacity: enabled ? 1.0 : 0.45
			onClicked: root.clearLog()
		}

		TextButton {
			Layout.fillWidth: true
			icon: "terminal"
			text: "Open log"
			key: "O"
			subtle: true
			onClicked: root.openLog()
		}
	}
}
