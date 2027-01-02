pragma ComponentBehavior: Bound
import Quickshell
import Quickshell.Io
import QtQuick
import QtTest
import "widgets"
import "views"
import "views/actionmenu"
import "views/launcher"

// Data-driven 38-view geometry & keyboard oracle (QT_QPA_PLATFORM=offscreen).
// One Loader + one scene-graph walker audits all views/**/*.qml across 4 stress fixtures
// (empty, 60-char Unicode/PL overflow, 2 monitors x scales 1.0/1.25/1.5, light/dark).
ShellRoot {
	id: root
	settings.watchFiles: false

	readonly property string plLong: "Zażółć gęślą jaźń — bardzo długa etykieta systemowa 1234567890"
	readonly property var screens2: [
		{ name: "eDP-1", x: 0, y: 0, width: 1920, height: 1080, devicePixelRatio: 1.0 },
		{ name: "DP-2", x: 1920, y: 0, width: 2560, height: 1440, devicePixelRatio: 1.5 }
	]
	readonly property var viewRegistry: [
		{ path: "views/ActionsDrawer.qml", kind: "panel", panel: "actions" },
		{ path: "views/AgentsView.qml", kind: "panel", panel: "agents" },
		{ path: "views/Bar.qml", kind: "bar" },
		{ path: "views/BarCountdown.qml", kind: "item", w: 220, h: 28, props: (s) => ({ wanted: true, secondsLeft: 42, total: 60, overrideText: s ? root.plLong : "" }) },
		{ path: "views/LockScreen.qml", kind: "scope" },
		{ path: "views/LookView.qml", kind: "panel", panel: "look" },
		{ path: "views/NotificationCenter.qml", kind: "panel", panel: "notifications" },
		{ path: "views/NotificationToasts.qml", kind: "panel" },
		{ path: "views/Osd.qml", kind: "scope" },
		{ path: "views/PowerView.qml", kind: "panel", panel: "power" },
		{ path: "views/RecordOverlay.qml", kind: "panel" },
		{ path: "views/TrayMenu.qml", kind: "panel" },
		{ path: "views/WallpaperView.qml", kind: "scope" },
		{ path: "views/WeatherView.qml", kind: "panel", panel: "weather" },
		{ path: "views/WhichKey.qml", kind: "panel" },
		{ path: "views/actionmenu/ActionRow.qml", kind: "item", w: 320, h: 48 },
		{ path: "views/actionmenu/BluetoothSubView.qml", kind: "item", w: 360, h: 520, props: () => ({ panelOpen: true }) },
		{ path: "views/actionmenu/DeviceList.qml", kind: "item", w: 360, h: 480, props: (s) => ({ title: s ? root.plLong : "Devices", radioOn: true, emptyText: s ? root.plLong : "Empty" }) },
		{ path: "views/actionmenu/ErrorWatcherSubView.qml", kind: "item", w: 360, h: 520 },
		{ path: "views/actionmenu/FocusSubView.qml", kind: "item", w: 360, h: 520 },
		{ path: "views/actionmenu/FormCard.qml", kind: "item", w: 340, h: 200, props: (s) => ({ title: s ? root.plLong : "Form", acceptText: "OK", cancelText: "Cancel" }) },
		{ path: "views/actionmenu/FormField.qml", kind: "item", w: 320, h: 42, props: (s) => ({ text: s ? root.plLong : "", placeholder: s ? root.plLong : "Type..." }) },
		{ path: "views/actionmenu/NetworkSubView.qml", kind: "item", w: 360, h: 520, props: () => ({ panelOpen: true }) },
		{ path: "views/actionmenu/RecordSubView.qml", kind: "item", w: 360, h: 520 },
		{ path: "views/actionmenu/SliderRow.qml", kind: "item", w: 340, h: 56, props: (s) => ({ icon: "volume", label: s ? root.plLong : "Volume", ready: true, value: 0.6 }) },
		{ path: "views/actionmenu/SoundSubView.qml", kind: "item", w: 360, h: 520 },
		{ path: "views/actionmenu/SubViewPage.qml", kind: "item", w: 360, h: 480, props: (s) => ({ title: s ? root.plLong : "Page", subtitle: s ? root.plLong : "" }) },
		{ path: "views/launcher/AppsPane.qml", kind: "item", w: 560, h: 420, props: () => ({ active: true }) },
		{ path: "views/launcher/Arrangement.qml", kind: "item", w: 520, h: 320 },
		{ path: "views/launcher/CategoryRail.qml", kind: "item", w: 160, h: 360, props: (s) => ({ items: s ? [{ key: "a", label: root.plLong, icon: "apps" }, { key: "b", label: root.plLong, icon: "gear" }] : [], activeKey: "a" }) },
		{ path: "views/launcher/ClipboardPane.qml", kind: "item", w: 560, h: 420 },
		{ path: "views/launcher/EmojiPane.qml", kind: "item", w: 560, h: 420 },
		{ path: "views/launcher/KeysPane.qml", kind: "item", w: 560, h: 420 },
		{ path: "views/launcher/Launcher.qml", kind: "panel", panel: "launcher" },
		{ path: "views/launcher/LauncherPane.qml", kind: "item", w: 560, h: 420, props: (s) => ({ placeholder: s ? root.plLong : "Search..." }) },
		{ path: "views/launcher/RailLayout.qml", kind: "item", w: 560, h: 420, props: (s) => ({ items: s ? [{ key: "a", label: root.plLong, icon: "apps" }] : [], activeKey: "a", railVisible: true }) },
		{ path: "views/launcher/ResultList.qml", kind: "item", w: 520, h: 360, props: (s) => ({ items: s ? [{ id: "1", label: root.plLong, subtitle: root.plLong, icon: "apps" }, { id: "2", label: root.plLong, subtitle: root.plLong, icon: "gear" }] : [], emptyText: s ? root.plLong : "No results" }) },
		{ path: "views/launcher/SettingsPane.qml", kind: "item", w: 560, h: 420 }
	]

	Window {
		id: stage
		visible: true
		width: 1280
		height: 800
		TestCase { id: kbd; name: "OracleKbd"; when: false }
		Loader { id: viewLoader; width: 480; height: 640 }
	}

	function _isInteractive(it: Item): bool {
		var s = String(it);
		if (s.indexOf("QQuickMouseArea") >= 0)
			return (it as MouseArea).acceptedButtons !== Qt.NoButton;
		return s.indexOf("QQuickTextInput") >= 0 || s.indexOf("QQuickTextEdit") >= 0;
	}
	function _isText(it: Item): bool {
		return (String(it).indexOf("QQuickText(") >= 0 || String(it).indexOf("StyledText") >= 0) && it.hasOwnProperty("paintedWidth");
	}
	function _box(it: Item, origin: Item): var {
		var p = it.mapToItem(origin, 0, 0);
		return { x: p.x, y: p.y, w: it.width, h: it.height, it: it };
	}
	function _ancestor(a: Item, b: Item): bool {
		for (var p = b; p; p = p.parent)
			if (p === a) return true;
		return false;
	}

	function _walk(node: Item, origin: Item, clipBox: var, inHScroll: bool, inVScroll: bool, hits: var, errs: var, label: string): void {
		if (!node || !node.visible || node.opacity <= 0.01)
			return;
		var b = _box(node, origin);
		var tiny = b.w <= 0 || b.h <= 0;
		var isInt = _isInteractive(node) && node.enabled;
		if (isInt) {
			if (tiny)
				errs.push(label + ": 0x0 interactive " + node);
			else
				hits.push({ x: b.x, y: b.y, w: b.w, h: b.h, it: node, host: node.parent ?? node });
		}
		if (_isText(node) && String(node.text ?? "") !== "") {
			if (tiny)
				errs.push(label + ": 0x0 text '" + String(node.text).slice(0, 24) + "'");
			else if (node.elide === Text.ElideNone && node.wrapMode === Text.NoWrap && !node.clip && node.paintedWidth > b.w + 3)
				errs.push(label + ": un-elided text (" + Math.round(node.paintedWidth) + ">" + Math.round(b.w) + ") '" + String(node.text).slice(0, 24) + "'");
		}
		// Check visual overflow (use host item for MouseArea so intentional hitPadding margins don't false-positive).
		if (clipBox && !tiny && (_isText(node) || isInt)) {
			var vb = isInt && node.parent ? _box(node.parent, origin) : b;
			var tol = 4;
			var badX = !inHScroll && (vb.x < clipBox.x - tol || vb.x + vb.w > clipBox.x + clipBox.w + tol);
			var badY = !inVScroll && (vb.y < clipBox.y - tol || vb.y + vb.h > clipBox.y + clipBox.h + tol);
			if (vb.w > 1 && vb.h > 1 && (badX || badY))
				errs.push(label + ": overflow " + node + " [" + Math.round(vb.x) + "," + Math.round(vb.y) + " " + Math.round(vb.w) + "x" + Math.round(vb.h) + "] outside [" + Math.round(clipBox.x) + "," + Math.round(clipBox.y) + " " + Math.round(clipBox.w) + "x" + Math.round(clipBox.h) + "]");
		}
		var isFlick = node.hasOwnProperty("contentHeight") && node.hasOwnProperty("contentY");
		var nextH = inHScroll || (isFlick && node.contentWidth > node.width + 1);
		var nextV = inVScroll || (isFlick && node.contentHeight > node.height + 1);
		var nextClip = (node.clip && !tiny) ? b : clipBox;
		var kids = node.children ?? [];
		for (var i = 0; i < kids.length; i++)
			_walk(kids[i], origin, nextClip, nextH, nextV, hits, errs, label);
	}

	function _enclosesInRow(outer: var, inner: var): bool {
		return outer.host.parent && _ancestor(outer.host.parent, inner.host)
			&& outer.x <= inner.x + 2 && outer.y <= inner.y + 2
			&& outer.x + outer.w >= inner.x + inner.w - 2 && outer.y + outer.h >= inner.y + inner.h - 2;
	}

	function _checkOverlaps(hits: var, errs: var, label: string): void {
		for (var i = 0; i < hits.length; i++) {
			for (var j = i + 1; j < hits.length; j++) {
				var a = hits[i], b = hits[j];
				if (_ancestor(a.host, b.host) || _ancestor(b.host, a.host) || _enclosesInRow(a, b) || _enclosesInRow(b, a))
					continue;
				var ox = Math.min(a.x + a.w, b.x + b.w) - Math.max(a.x, b.x);
				var oy = Math.min(a.y + a.h, b.y + b.h) - Math.max(a.y, b.y);
				if (ox > 6 && oy > 6)
					errs.push(label + ": interactive overlap (" + Math.round(ox) + "x" + Math.round(oy) + ") " + a.host + " vs " + b.host);
			}
		}
	}

	function _auditOne(spec: var, fixture: string, scr: var, scale: real): var {
		var errs = [];
		var stress = fixture === "stress";
		Brightness.percent = stress ? 75 : -1;
		viewLoader.source = "";
		viewLoader.width = spec.w ?? Math.round(scr.width / scale);
		viewLoader.height = spec.h ?? Math.round(scr.height / scale);
		if (spec.panel)
			Panels.open(spec.panel);
		var props = spec.props ? spec.props(stress) : ({});
		var realScr = Quickshell.screens.length > 0 ? Quickshell.screens[0] : null;
		var mockScr = { name: scr.name, x: scr.x, y: scr.y, width: Math.round(scr.width / scale), height: Math.round(scr.height / scale), devicePixelRatio: scale };
		if (spec.kind === "bar") {
			props.modelData = realScr;
			props.width = mockScr.width;
		}
		viewLoader.setSource(spec.path, props);
		if (viewLoader.status !== Loader.Ready || !viewLoader.item) {
			errs.push(spec.path + " [" + fixture + "]: failed to load (status=" + viewLoader.status + ")");
			return errs;
		}
		var obj = viewLoader.item;
		if (obj.hasOwnProperty("screen") && spec.kind !== "bar")
			obj.screen = mockScr;
		if (spec.panel && obj.hasOwnProperty("progress"))
			obj.progress = 1;
		if (obj.hasOwnProperty("visible") && !(obj instanceof Item))
			obj.visible = true;
		if (obj.hasOwnProperty("width") && obj.width <= 1)
			obj.width = mockScr.width;
		if (obj.hasOwnProperty("height") && obj.height <= 1)
			obj.height = mockScr.height;
		var rootItem = (obj instanceof Item) ? obj : (obj.contentItem instanceof Item ? obj.contentItem : null);
		if (rootItem && !(obj instanceof Item))
			rootItem.parent = stage.contentItem;
		var label = spec.path + "[" + fixture + "@" + scr.name + ":" + scale + "]";
		if (rootItem) {
			kbd.wait(0);
			kbd.wait(16);
			kbd.wait(0);
			var hits = [];
			var rootBox = rootItem.width > 0 && rootItem.height > 0 ? { x: 0, y: 0, w: rootItem.width, h: rootItem.height } : null;
			_walk(rootItem, rootItem, rootBox, false, false, hits, errs, label);
			_checkOverlaps(hits, errs, label);
			if (rootItem.window) {
				rootItem.forceActiveFocus();
				OracleProbe.recording = true;
				var beforeSpawns = OracleProbe.spawns;
				var keys = [Qt.Key_J, Qt.Key_K, Qt.Key_H, Qt.Key_L, Qt.Key_Escape];
				for (var k = 0; k < keys.length; k++)
					kbd.keyClick(keys[k]);
				OracleProbe.recording = false;
				if (OracleProbe.spawns !== beforeSpawns)
					errs.push(label + ": keystroke spawned " + (OracleProbe.spawns - beforeSpawns) + " subprocess(es)");
			}
			// Regression (HAL-412): stepping Bar pill hover ink (`lit`) must never reload child SVG Image.source.
			if (spec.path === "views/Bar.qml") {
				var pills = [], svgImgs = [];
				(function collect(n) {
					if (!n)
						return;
					if (typeof n.ink === "function" && n.hasOwnProperty("lit"))
						pills.push(n);
					if (String(n).indexOf("QQuickImage") >= 0 && String(n.source ?? "").startsWith("data:image/svg+xml"))
						svgImgs.push({ img: n, src: String(n.source) });
					var kids = n.children ?? [];
					for (var ci = 0; ci < kids.length; ci++)
						collect(kids[ci]);
				})(rootItem);
				if (pills.length === 0 || svgImgs.length === 0) {
					errs.push(label + ": HAL-412 found no bar pills/SVG icons (" + pills.length + "/" + svgImgs.length + ")");
				} else {
					var levels = [0.25, 0.65, 1.0, 0.4, 0.0];
					for (var li = 0; li < levels.length; li++) {
						for (var pi = 0; pi < pills.length; pi++)
							pills[pi].lit = levels[li];
						for (var ii = 0; ii < svgImgs.length; ii++) {
							if (String(svgImgs[ii].img.source) !== svgImgs[ii].src) {
								errs.push(label + ": HAL-412 bar SVG Image.source changed on hover lit=" + levels[li]);
								li = levels.length;
								break;
							}
						}
					}
				}
			}
			// Regression (HAL-380): ActionsDrawer WhichKey hints stay stable while stepping j/k across rows.
			if (spec.path === "views/ActionsDrawer.qml" && obj.hasOwnProperty("navRow") && obj.hasOwnProperty("hints")) {
				obj.navRow = 0;
				var h0 = JSON.stringify(obj.hints);
				obj.navRow = 1;
				var h1 = JSON.stringify(obj.hints);
				obj.navRow = 2;
				var h2 = JSON.stringify(obj.hints);
				if (h0 !== h1 || h1 !== h2)
					errs.push(label + ": HAL-380 hints shifted across navRow (" + h0 + " vs " + h1 + " vs " + h2 + ")");
			}
			// Regression (HAL-366): WhichKey preserves per-category accent colors.
			if (spec.path === "views/WhichKey.qml" && typeof obj.groupAccent === "function") {
				if (obj.groupAccent("Windows") !== Theme.accentPurple || obj.groupAccent("Quick Apps") !== Theme.accentGreen || obj.groupAccent("Panels") !== Theme.warning)
					errs.push(label + ": HAL-366 WhichKey lost category accent colors");
			}
			// Regression (HAL-416): PowerView supports J/K/H navigation, single-key confirm arm, and Esc disarm-before-close.
			if (spec.path === "views/PowerView.qml" && rootItem.window && typeof obj.focusStage === "function") {
				Panels.locked = false;
				Panels.open("power");
				obj.focusStage();
				kbd.keyClick(Qt.Key_J);
				var pvJ = obj.currentIndex === 1;
				kbd.keyClick(Qt.Key_K);
				var pvK = obj.currentIndex === 0;
				kbd.keyClick(Qt.Key_H);
				var pvH = obj.currentIndex === obj.actions.length - 1;
				kbd.keyClick(Qt.Key_R);
				var pvArmed = Panels.active === "power" && obj.hints.some(h => h[1] === "Confirm") && obj.hints.some(h => h[1] === "Cancel");
				kbd.keyClick(Qt.Key_Escape);
				var pvDisarmed = Panels.active === "power" && obj.hints.some(h => h[1] === "Run") && obj.hints.some(h => h[1] === "Close");
				kbd.keyClick(Qt.Key_Escape);
				var pvClosed = Panels.active === "";
				if (!pvJ || !pvK || !pvH || !pvArmed || !pvDisarmed || !pvClosed)
					errs.push(label + ": HAL-416 PowerView keyboard nav/confirm failed (J=" + pvJ + " K=" + pvK + " H=" + pvH + " armed=" + pvArmed + " disarmed=" + pvDisarmed + " closed=" + pvClosed + ")");
			}
		}
		if (spec.panel)
			Panels.close();
		viewLoader.source = "";
		return errs;
	}

	IpcHandler {
		target: "viewOracle"
		function runBatch(fixture: string, monIdx: int, scale: real): string {
			var scr = root.screens2[monIdx % root.screens2.length];
			var allErrs = [];
			for (var i = 0; i < root.viewRegistry.length; i++) {
				var e = root._auditOne(root.viewRegistry[i], fixture, scr, scale);
				for (var j = 0; j < e.length; j++)
					allErrs.push(e[j]);
			}
			return JSON.stringify({ views: root.viewRegistry.length, themeBg: String(Theme.bgMain), errors: allErrs });
		}
	}
}
