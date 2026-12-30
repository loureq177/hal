import "../.."
import "../../widgets"
import Quickshell
import QtQuick
import QtQuick.Layouts

// Zero-switch 1-line Quick Capture ("Brain Dump"): type or Super+D dictate, Enter saves via
// ~/.config/hal/capture-hook (or ~/Inbox.md fallback) and closes straight back to work.
LauncherPane {
	id: pane

	property string sinkMode: "file"
	property string sinkLabel: "~/Inbox.md"
	property var recent: []
	property string submitError: ""

	icon: "pencil"
	placeholder: "Capture a thought… (Enter to save, Super+D to dictate)"
	error: submitError
	preferredHeight: body.implicitHeight

	function refreshStatus(): void {
		statusProc.run([Commands.localBin + "hal", "inbox", "status", "--json"]);
	}

	function opened(): void {
		submitError = "";
		refreshStatus();
	}

	function activate(): void {
		var text = query.trim();
		if (text === "")
			return;
		submitError = "";
		Panels.close("launcher");
		saveProc.run([Commands.localBin + "hal", "inbox", "add", text, "--json"]);
	}

	CommandRunner {
		id: statusProc
		mode: "replace"
		onFinished: (code, out) => {
			if (code !== 0)
				return;
			try {
				var parsed = JSON.parse(out);
				pane.sinkMode = parsed.mode || "file";
				pane.sinkLabel = parsed.targetLabel || "~/Inbox.md";
				pane.recent = Array.isArray(parsed.recent) ? parsed.recent.slice(0, 3) : [];
			} catch (e) {}
		}
	}

	CommandRunner {
		id: saveProc
		mode: "queue"
		onFinished: (code, out, errText) => {
			if (code === 0)
				return;
			var msg = (errText || out || "capture failed").trim().split("\n")[0];
			Quickshell.execDetached(["notify-send", "-a", "Quick Capture", "-u", "normal", "Quick Capture failed", msg]);
		}
	}

	ColumnLayout {
		id: body
		anchors.left: parent.left
		anchors.right: parent.right
		spacing: 6

		RowLayout {
			Layout.fillWidth: true
			Layout.leftMargin: 10
			Layout.rightMargin: 10
			Layout.topMargin: 2
			spacing: 8

			LineIcon {
				name: pane.sinkMode === "hook" ? "zap" : "pencil"
				size: 14
				color: pane.sinkMode === "hook" ? Theme.accentBlue : Theme.textDim
			}

			StyledText {
				Layout.fillWidth: true
				text: "Sends to " + pane.sinkLabel
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textDim
				elide: Text.ElideMiddle
			}

			StyledText {
				text: "Enter save · Esc cancel"
				font.pixelSize: Theme.fontSizeSmall
				color: Theme.textMuted
			}
		}

		Repeater {
			model: pane.recent

			delegate: RowLayout {
				required property var modelData
				Layout.fillWidth: true
				Layout.leftMargin: 10
				Layout.rightMargin: 10
				spacing: 8

				LineIcon {
					name: "check"
					size: 12
					color: Theme.accentGreen
				}

				StyledText {
					Layout.fillWidth: true
					text: String(modelData.text || "")
					font.pixelSize: Theme.fontSizeSmall
					color: Theme.textMuted
					elide: Text.ElideRight
				}

				StyledText {
					text: String(modelData.time || "").slice(11)
					tabular: true
					font.pixelSize: Theme.fontSizeSmall
					color: Theme.textMuted
				}
			}
		}
	}
}
