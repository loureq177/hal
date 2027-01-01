import QtQuick
import Quickshell.Io
import "CommandQueue.js" as Q

// Single-flight Process adapter supporting FIFO queuing ("queue"), latest/keyed coalescing
// ("latest"), cancel-and-replace ("replace"), one-shot stdin delivery, and declarative
// line-streaming daemons (`stream: true`, `active: ...`, `restartMs: ...`).
QtObject {
	id: root

	// "latest" | "queue" | "replace"
	property string mode: "latest"
	// Default argv used when run() is called without an explicit argv.
	property var command: []
	// Declarative long-running line-streaming mode (replaces raw Process + SplitParser).
	property bool stream: false
	property bool active: false
	property int restartMs: 0
	readonly property bool busy: _busy
	readonly property bool running: proc.running
	property bool _busy: false
	property bool _exiting: false

	signal finished(int code, string out, string err)
	signal settled(int code)
	signal lineRead(string line)
	signal activeRunningChanged(bool running)

	property var _state: Q.create(mode)
	onModeChanged: {
		if (_state)
			_state.mode = mode;
	}
	onActiveChanged: {
		if (!stream)
			return;
		_restartTimer.stop();
		if (active) {
			proc.command = command;
			proc.running = true;
		} else {
			proc.running = false;
		}
	}
	Component.onCompleted: {
		if (stream && active) {
			proc.command = command;
			proc.running = true;
		}
	}
	Component.onDestruction: {
		_restartTimer.stop();
		if (stream && proc.running)
			proc.running = false;
	}

	function run(argv, opts): void {
		var o = opts ?? ({});
		var res = Q.submit(_state, {
			argv: argv ?? command,
			stdin: o.stdin,
			key: o.key,
			done: o.done,
		});
		_busy = Q.isBusy(_state);
		if (res.action === "start")
			_exiting ? _schedule(res.entry) : _launch(res.entry);
		else if (res.action === "kill")
			_stopActive();
	}

	function runJson(argv, opts): void {
		var o = opts ?? ({});
		run(argv, {
			stdin: o.stdin,
			key: o.key,
			done: (code, out, err) => {
				if (code !== 0 || out.trim() === "") {
					if (o.onErr)
						o.onErr(code, err, out);
					return;
				}
				try {
					var parsed = JSON.parse(out);
					if (o.onOk)
						o.onOk(parsed, out);
				} catch (e) {
					if (o.onErr)
						o.onErr(code, String(e), out);
				}
			},
		});
	}

	function cancel(): void {
		_restartTimer.stop();
		if (stream) {
			proc.running = false;
			return;
		}
		var res = Q.cancel(_state);
		_busy = Q.isBusy(_state);
		if (res.action === "kill")
			_stopActive();
	}

	function _stopActive(): void {
		if (proc.running) {
			proc.running = false;
		} else {
			var next = Q.finish(_state, -1, 0);
			_busy = Q.isBusy(_state);
			if (next.action === "start")
				_schedule(next.entry);
		}
	}

	function _schedule(entry): void {
		Qt.callLater(() => {
			if (_state.active === entry)
				_launch(entry);
		});
	}

	function _launch(entry): void {
		proc.runGen = entry.gen;
		proc.payload = entry.stdin;
		proc.stdinEnabled = entry.stdin !== null;
		proc.command = entry.argv;
		proc.running = true;
	}

	property Timer _restartTimer: Timer {
		interval: root.restartMs > 0 ? root.restartMs : 1000
		onTriggered: {
			if (root.stream && root.active) {
				proc.command = root.command;
				proc.running = true;
			}
		}
	}

	property SplitParser _splitOut: SplitParser {
		onRead: line => root.lineRead(line)
	}

	property StdioCollector _collectOut: StdioCollector {}

	property Process _proc: Process {
		id: proc
		property int runGen: 0
		property var payload: null
		stdout: root.stream ? root._splitOut : root._collectOut
		stderr: StdioCollector { id: err }

		onRunningChanged: {
			if (root.stream)
				root.activeRunningChanged(proc.running);
		}

		onStarted: {
			if (payload !== null) {
				var text = payload;
				payload = null;
				write(text);
				stdinEnabled = false;
			}
		}

		onExited: code => {
			if (root.stream) {
				if (root.restartMs > 0 && root.active)
					root._restartTimer.start();
				return;
			}
			payload = null;
			stdinEnabled = false;
			var stdoutText = root._collectOut.text;
			var stderrText = err.text;
			var res = Q.finish(root._state, runGen, code);
			root._busy = Q.isBusy(root._state);
			if (!res.stale) {
				root._exiting = true;
				try {
					if (res.done)
						res.done(code, stdoutText, stderrText);
					root.finished(code, stdoutText, stderrText);
				} finally {
					root._exiting = false;
				}
			}
			if (res.action === "start")
				root._schedule(res.entry);
			else if (res.settled && !root._busy)
				root.settled(res.settledCode);
		}
	}
}
