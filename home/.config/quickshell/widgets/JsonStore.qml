import QtQuick
import Quickshell.Io

// Debounced JSON persistence helper over a single FileView.
QtObject {
	id: root

	property alias path: file.path
	property int saveDelayMs: 300
	property var _pending: null

	signal loaded(var data)

	function read(fallback): var {
		try {
			var parsed = JSON.parse(file.text());
			return parsed !== null && parsed !== undefined ? parsed : fallback;
		} catch (e) {
			return fallback;
		}
	}

	function write(data): void {
		saveTimer.stop();
		_pending = null;
		file.setText(JSON.stringify(data));
	}

	function schedule(dataOrFn): void {
		_pending = dataOrFn;
		saveTimer.restart();
	}

	property Timer _timer: Timer {
		id: saveTimer
		interval: root.saveDelayMs
		onTriggered: {
			var payload = typeof root._pending === "function" ? root._pending() : root._pending;
			root._pending = null;
			file.setText(JSON.stringify(payload));
		}
	}

	property FileView _file: FileView {
		id: file
		blockLoading: true
		printErrors: false
		onLoaded: root.loaded(root.read(undefined))
	}
}
