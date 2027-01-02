import QtQuick

// Per-window vsync-paced wall-clock animation driven by beforeSynchronizing so mixed-refresh
// displays (e.g. 165 Hz + 70 Hz) and hotplugs run at native Hz without Qt's primaryScreen timer.
QtObject {
	id: anim

	property Item host: null
	property var target: null
	property string property: ""
	property bool running: false

	property real _from: 0
	property real _to: 0
	property int _dur: 360
	property string _curve: "easeOutQuint"
	property double _startMs: 0
	property bool _armed: false
	readonly property var _win: host ? host.Window.window : null

	function _needsResize(w): bool { return !w || w.width <= 1 || w.height <= 1; }

	function run(targetVal: real, dur: int, easing: string, awaitResize: bool): void {
		stop();
		if (!target || property === "") return;
		_from = Number(target[property]) || 0;
		_to = targetVal; _dur = dur; _curve = easing;
		if (_dur <= 0 || Math.abs(_to - _from) < 1e-6) { target[property] = _to; return; }
		var w = _win;
		_armed = awaitResize && _needsResize(w);
		_startMs = Date.now();
		running = true;
		_fallback.restart();
		// Keep render thread idle during 1x1 -> full Wayland resize so expose doesn't stall behind a swap.
		if (w && !_armed) w.requestUpdate();
	}

	function stop(): void { running = false; _armed = false; _fallback.stop(); }

	function _onResized(): void {
		if (!running || !_armed || _needsResize(_win)) return;
		_armed = false; _startMs = Date.now(); _fallback.restart(); _win.requestUpdate();
	}

	function _ease(t: real): real {
		if (t <= 0) return 0;
		if (t >= 1) return 1;
		if (_curve === "inCubic") return t * t * t;
		if (_curve === "outCubic") return 1 - Math.pow(1 - t, 3);
		if (_curve === "linear") return t;
		return 1 - Math.pow(1 - t, 5);
	}

	function _step(fromFallback: bool): void {
		if (!running) return;
		var w = _win, now = Date.now();
		if (_armed) {
			if (!fromFallback && now - _startMs < 50 && _needsResize(w))
				return;
			_armed = false; _startMs = now;
			if (!fromFallback) { _fallback.restart(); if (w) w.requestUpdate(); return; }
		}
		if (now < _startMs) _startMs = now;
		var t = Math.min(1, (now - _startMs) / _dur);
		var prev = target && property !== "" ? Number(target[property]) : NaN;
		if (target && property !== "") target[property] = _from + (_to - _from) * _ease(t);
		if (t >= 1) stop();
		else {
			_fallback.restart();
			if (w && target && property !== "" && Number(target[property]) === prev) w.requestUpdate();
		}
	}

	property Connections _conn: Connections {
		target: anim._win
		enabled: anim.running
		function onBeforeSynchronizing(): void { anim._step(false); }
		function onWidthChanged(): void { anim._onResized(); }
		function onHeightChanged(): void { anim._onResized(); }
	}
	// Completes animations cleanly when offscreen or DPMS-off surfaces do not swap.
	property Timer _fallback: Timer { interval: 50; onTriggered: anim._step(true) }
}
