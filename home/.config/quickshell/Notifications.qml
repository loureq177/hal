pragma Singleton
pragma ComponentBehavior: Bound
import Quickshell
import Quickshell.Hyprland
import Quickshell.Services.Notifications
import QtQuick
import "widgets"

// `history` for the center and `toasts` for popups, newest first; a row copies
// the notification, so it outlives the app closing it.
Singleton {
	id: root

	// Non-critical notifications suppressed while Modes.quiet; flushed when quiet ends if still alive.
	property var heldDuringQuiet: []
	// Emitted just before a toast is removed for overflow so the toast view can sink it away.
	signal toastOverflowed(int nid)

	// The center outlives a restart too: its rows kept in the state dir. A reload keeps the
	// live notifications (keepOnReload), which take over their saved rows in place; the rest
	// come back as text, under ids of their own (negative, the app's are gone), without actions.
	property bool restored: false
	// The saved id of a row -> the id it has until its notification comes back.
	property var restoredIds: ({})
	// Skip images that vanish with the sender (in-memory qsimage and Chromium scoped_dir temp icons).
	function persistableImage(raw): string {
		var img = String(raw || "");
		var check = img.startsWith("image://icon/") ? img.slice("image://icon/".length) : img;
		if (img.startsWith("image://qsimage/") || /^(?:file:\/\/)?\/tmp\/org\.chromium\.Chromium\.scoped_dir\./.test(check))
			return "";
		return img;
	}

	function _snapshotRow(r, extra): var {
		return Object.assign({
			nid: r.nid, appName: r.appName, rawApp: r.rawApp, desktopEntry: r.desktopEntry,
			summary: r.summary, body: r.body, urgency: r.urgency, appIcon: r.appIcon, time: r.time, image: r.image
		}, extra ?? ({}));
	}

	function _scheduleHistorySave(): void {
		historyStore.schedule(() => {
			var rows = [];
			for (var i = 0; i < root.history.count; i++) {
				var r = root.history.get(i);
				rows.push(root._snapshotRow(r, {
					appIcon: root.persistableImage(r.appIcon),
					image: root.persistableImage(r.image)
				}));
			}
			return rows;
		});
	}

	function restoreHistory(): void {
		if (root.restored)
			return;
		root.restored = true;
		var parsed = historyStore.read([]);
		var saved = Array.isArray(parsed) ? parsed : [];
		for (var i = 0; i < Math.min(saved.length, root.historyLimit); i++) {
			var r = saved[i];
			var row = root.row({ id: -(i + 1), appName: r.rawApp, desktopEntry: r.desktopEntry, summary: r.summary, body: r.body,
				urgency: r.urgency, image: root.persistableImage(r.image), appIcon: root.persistableImage(r.appIcon), actions: [], expireTimeout: 0 }, r.time);
			// Named as the app showed it when it was saved: no lookup of a name that may have changed.
			row.appName = r.appName;
			root.history.append(root.withoutAppTitle(row));
			if (r.nid > 0)
				root.restoredIds[r.nid] = -(i + 1);
		}
	}

	JsonStore {
		id: historyStore
		path: Prefs.stateDir + "/quickshell/notifications.json"
	}
	Component.onCompleted: root.restoreHistory()

	// Observe Modes.quiet / Modes.sharing: flush held notifications when quiet ends, clear toasts on share.
	Connections {
		target: Modes
		function onQuietChanged() {
			if (!Modes.quiet && Panels.active === "" && root.heldDuringQuiet.length > 0)
				root.flushHeld();
		}
		function onSharingChanged() {
			if (Modes.sharing)
				root.clearNonCriticalToasts();
		}
	}

	readonly property ListModel history: ListModel {}
	readonly property ListModel toasts: ListModel {}
	readonly property int historyLimit: 100
	readonly property int maxToasts: 3
	readonly property int toastTimeoutMs: 8000
	// Generic multi-tab browsers: never suppress background-tab alerts just because the browser is focused.
	readonly property var multiTabBrowsers: ["ardia", "chromium", "google-chrome", "firefox", "zen", "zen-browser", "brave", "brave-browser"]
	// Sentinel nid outside real (>0) and restored (-1..-historyLimit) ranges for transient Focus summaries.
	readonly property int summaryToastNid: -1000000

	// Milliseconds since the epoch: far past what an int holds.
	property double lastSoundAt: 0
	property var pendingUpdates: ({})
	// nid -> RetainableLock, see keepImage().
	property var imageLocks: ({})

	// Exact origin hostname for a web-app special (from apply-apps `host` or its URL in `exe`).
	function specialHost(sp): string {
		if (sp.host)
			return String(sp.host).toLowerCase();
		var m = /https?:\/\/([^\/\s'"]+)/i.exec(sp.exe || "");
		return m ? m[1].toLowerCase() : "";
	}

	// Human-readable app name: resolves reverse-DNS ids (com.mitchellh.ghostty -> Ghostty)
	// and groups browser web-app notifications under their special app by exact origin host
	// (web.whatsapp.com -> WhatsApp, without misrouting gemini.google.com to Google Calendar).
	function specialForBody(body: string): var {
		var first = (body || "").trim().split("\n")[0].trim().toLowerCase();
		if (!/^[a-z0-9.-]+\.[a-z]{2,}$/.test(first))
			return null;
		return Prefs.specials.find(sp => {
			var host = root.specialHost(sp);
			return host !== "" && (first === host || first.endsWith("." + host));
		}) ?? null;
	}

	function displayAppName(n, web): string {
		var sp = web !== undefined ? web : specialForBody(n.body);
		if (sp)
			return sp.app;
		var raw = (n.appName || n.desktopEntry || "").trim();
		if (raw === "")
			return "";
		var entry = (n.desktopEntry ? DesktopEntries.byId(n.desktopEntry) : null)
			?? DesktopEntries.byId(raw)
			?? (raw.includes(".") ? DesktopEntries.heuristicLookup(raw) : null);
		return entry?.name || raw;
	}

	function row(n, when: double): var {
		var now = Date.now();
		var web = root.specialForBody(n.body);
		var body = n.body || "";
		if (web) {
			var trimmed = body.trim();
			var nl = trimmed.indexOf("\n");
			body = nl < 0 ? "" : trimmed.slice(nl + 1).trim();
		}
		return root.withoutAppTitle({
			nid: n.id,
			appName: root.displayAppName(n, web),
			rawApp: n.appName || n.desktopEntry || "",
			desktopEntry: n.desktopEntry || "",
			summary: n.summary || "",
			body: body,
			urgency: n.urgency,
			image: n.image || "",
			appIcon: n.appIcon || "",
			actions: root.buttonActions(n.actions),
			time: when || now,
			// For a toast: when its timeout started (see the expiry timer).
			shownAt: now,
			timeout: root.toastTimeoutFor(n),
			// For a toast: under the pointer, which keeps it (see holdToast()).
			held: false
		});
	}

	// A title that only repeats the app's name (Ghostty's): the body's first line takes its place.
	function withoutAppTitle(r): var {
		if (r.appName === "" || r.summary.trim().toLowerCase() !== r.appName.toLowerCase() || r.body.trim() === "")
			return r;
		var lines = r.body.trim().split("\n");
		r.summary = lines[0].trim();
		r.body = lines.slice(1).join("\n").trim();
		return r;
	}

	// A toast under the pointer stays; when the pointer leaves, its timeout
	// starts over.
	function holdToast(nid, held): void {
		var i = root.indexIn(root.toasts, nid);
		if (i < 0)
			return;
		root.toasts.setProperty(i, "held", held);
		if (!held)
			root.toasts.setProperty(i, "shownAt", Date.now());
	}

	// The actions worth a button: "default" is a click on the card itself.
	function buttonActions(actions): var {
		var out = [];
		for (var i = 0; i < actions.length; i++) {
			var ident = (actions[i].identifier || "").trim();
			var label = (actions[i].text || "").trim();
			if (ident === "" || ident === "default" || ident === "settings")
				continue;
			if (label === "" || label.toLowerCase() === "action" || label.toLowerCase() === "activate")
				continue;
			out.push({ identifier: actions[i].identifier, text: label });
		}
		return out;
	}

	function toastTimeoutFor(n): int {
		if (n.urgency === NotificationUrgency.Critical || n.expireTimeout === 0)
			return 0;
		if (n.expireTimeout > 0)
			return n.expireTimeout < 100 ? Math.round(n.expireTimeout * 1000) : n.expireTimeout;
		return root.toastTimeoutMs;
	}

	function indexIn(model, nid): int {
		for (var i = 0; i < model.count; i++) {
			if (model.get(i).nid === nid)
				return i;
		}
		return -1;
	}

	function removeFrom(model, nid): void {
		var i = root.indexIn(model, nid);
		if (i >= 0)
			model.remove(i);
	}

	// The notification itself, while its app still has it open.
	function live(nid): var {
		return server.trackedNotifications.values.find(n => n.id === nid) ?? null;
	}

	// An image sent with a notification lives only as long as it does: a lock keeps it
	// while the center shows the row.
	function keepImage(n): void {
		if (root.imageLocks[n.id] || !n.image.startsWith("image://qsimage/"))
			return;
		root.imageLocks[n.id] = imageLock.createObject(root, { object: n });
	}

	function releaseImage(nid): void {
		root.imageLocks[nid]?.destroy();
		delete root.imageLocks[nid];
	}

	function playSound(): void {
		var now = Date.now();
		if (now - root.lastSoundAt < 250)
			return;
		root.lastSoundAt = now;
		Quickshell.execDetached(["pw-play", "/usr/share/sounds/freedesktop/stereo/message.oga"]);
	}

	// True when the user is actively looking at the app/special that sent `n`.
	function isSenderFocused(n, activeWin, visibleSpecial): bool {
		if (Panels.locked || Panels.active !== "")
			return false;
		var win = activeWin !== undefined ? activeWin : Hyprland.activeToplevel;
		var visibleSp = visibleSpecial !== undefined ? String(visibleSpecial || "") : Hypr.visibleSpecialOn(Hyprland.focusedMonitor);
		var web = root.specialForBody(n.body);
		var cls = String(win?.wayland?.appId || win?.lastIpcObject?.class || win?.class || "").trim().toLowerCase();
		if (web !== null) {
			if (visibleSp !== "" && visibleSp === web.name)
				return true;
			var title = String(win?.title || "").trim().toLowerCase();
			return (cls.startsWith("chrome-") || cls.startsWith("chromium-"))
				&& web.app !== "" && title.includes(web.app.toLowerCase());
		}
		var notifDisplay = root.displayAppName(n, null).trim().toLowerCase();
		if (visibleSp !== "") {
			var sp = Prefs.findSpecial(visibleSp);
			if (sp && String(sp.app || "").trim().toLowerCase() === notifDisplay && notifDisplay !== "")
				return true;
		}
		if (cls === "" || root.multiTabBrowsers.includes(cls))
			return false;
		var winEntry = DesktopEntries.byId(cls) ?? DesktopEntries.heuristicLookup(cls);
		var winName = String(winEntry?.name || "").trim().toLowerCase();
		var winId = String(winEntry?.id || "").trim().toLowerCase().replace(/\.desktop$/, "");
		var notifDesktop = String(n.desktopEntry || "").trim().toLowerCase().replace(/\.desktop$/, "");
		var notifRaw = String(n.appName || "").trim().toLowerCase();
		if (notifDesktop !== "" && (cls === notifDesktop || winId === notifDesktop))
			return true;
		if (notifDisplay !== "" && (cls === notifDisplay || winName === notifDisplay))
			return true;
		return notifRaw !== "" && (cls === notifRaw || winName === notifRaw);
	}

	// The toasts from `from` on sink away under the newer ones.
	function overflowToasts(from: int): void {
		for (var j = root.toasts.count - 1; j >= from; j--) {
			root.toastOverflowed(root.toasts.get(j).nid);
			root.toasts.remove(j);
		}
	}

	function unhold(nid): void {
		if (root.heldDuringQuiet.includes(nid))
			root.heldDuringQuiet = root.heldDuringQuiet.filter(id => id !== nid);
	}

	function flushHeld(): void {
		var ids = root.heldDuringQuiet;
		root.heldDuringQuiet = [];
		var alive = ids.filter(id => root.indexIn(root.history, id) >= 0);
		if (alive.length === 0)
			return;
		var apps = [];
		var play = false;
		for (var k = alive.length - 1; k >= 0; k--) {
			var id = alive[k];
			var n = root.live(id);
			if (!n || !n.hints["suppress-sound"])
				play = true;
			var hi = root.indexIn(root.history, id);
			var app = hi >= 0 ? (root.history.get(hi).appName || "").trim() : "";
			if (app !== "" && !apps.includes(app))
				apps.push(app);
		}
		var count = alive.length;
		var shownApps = apps.slice(0, 3);
		var extraApps = apps.length - shownApps.length;
		var body = shownApps.length > 0
			? "From " + shownApps.join(", ") + (extraApps > 0 ? " +" + extraApps + " more" : "") + " · click to open"
			: "Click to open Notification Center";
		var now = Date.now();
		root.removeFrom(root.toasts, root.summaryToastNid);
		root.toasts.insert(0, {
			nid: root.summaryToastNid,
			appName: "Focus",
			rawApp: "Focus",
			desktopEntry: "",
			summary: count === 1 ? "Focus ended · 1 notification waiting" : "Focus ended · " + count + " notifications waiting",
			body: body,
			urgency: NotificationUrgency.Normal,
			image: "",
			appIcon: "",
			actions: [],
			time: now,
			shownAt: now,
			timeout: root.toastTimeoutMs,
			held: false
		});
		root.overflowToasts(root.maxToasts);
		if (play)
			root.playSound();
	}

	function showToast(n): void {
		if (Modes.quiet && n.urgency !== NotificationUrgency.Critical) {
			if (!root.heldDuringQuiet.includes(n.id))
				root.heldDuringQuiet = root.heldDuringQuiet.concat([n.id]);
			return;
		}
		if (n.urgency !== NotificationUrgency.Critical && root.isSenderFocused(n))
			return;
		var i = root.indexIn(root.toasts, n.id);
		if (i >= 0) {
			var updated = root.row(n);
			// The pointer is still over it: no enter or leave comes to say so.
			updated.held = root.toasts.get(i).held;
			root.toasts.set(i, updated);
			root.toasts.move(i, 0, 1);
		} else {
			root.toasts.insert(0, root.row(n));
			root.overflowToasts(root.maxToasts);
		}
		// The sender plays its own (an alarm).
		if (!n.hints["suppress-sound"])
			root.playSound();
	}

	// A replaced notification (replaces_id) keeps its object and changes its
	// properties, several at once: collect them into one update.
	function queueUpdate(nid): void {
		root.pendingUpdates[nid] = true;
		Qt.callLater(root.flushUpdates);
	}

	function flushUpdates(): void {
		var pending = root.pendingUpdates;
		root.pendingUpdates = {};
		for (var key in pending) {
			var n = root.live(Number(key));
			if (!n)
				continue;
			root.keepImage(n);
			// New content: back to the top, as its toast.
			var i = root.indexIn(root.history, n.id);
			if (i >= 0) {
				root.history.set(i, root.row(n));
				root.history.move(i, 0, 1);
			} else {
				root.history.insert(0, root.row(n));
			}
			root.regroup();
			root._scheduleHistorySave();
			root.showToast(n);
		}
	}

	// The center keeps an app's notifications together, under the newest: the row at 0's
	// app gathers its others right after it.
	function regroup(): void {
		if (root.history.count < 2)
			return;
		var app = root.history.get(0).appName;
		var to = 1;
		for (var i = 1; i < root.history.count; i++) {
			if (root.history.get(i).appName !== app)
				continue;
			if (i !== to)
				root.history.move(i, to, 1);
			to++;
		}
	}

	// An app's icon by its special, desktop entry or name, else the icon it named; "" for none.
	function appIconFor(desktopEntry: string, appName: string, appIcon: string): string {
		var sp = appName !== "" ? Prefs.specials.find(s => s.app === appName) : null;
		if (sp?.appIcon) {
			var spPath = Commands.iconSource(sp.appIcon);
			if (spPath !== "")
				return spPath;
		}
		var entry = (desktopEntry !== "" ? DesktopEntries.byId(desktopEntry) : null) ?? (appName !== "" ? DesktopEntries.heuristicLookup(appName) : null);
		var name = entry?.icon || (appIcon !== "" && !appIcon.includes("/") && !appIcon.startsWith("image:") ? appIcon : "");
		return name !== "" ? Quickshell.iconPath(name, true) : "";
	}

	// Every notification of one app, as its group's X in the center.
	function dismissApp(appName: string): void {
		for (var i = root.history.count - 1; i >= 0; i--) {
			if (root.history.get(i).appName === appName)
				root.dismiss(root.history.get(i).nid);
		}
	}

	function dismiss(nid): void {
		if (nid === root.summaryToastNid) {
			root.removeFrom(root.toasts, nid);
			return;
		}
		root.live(nid)?.dismiss();
		root.unhold(nid);
		root.removeFrom(root.toasts, nid);
		root.removeFrom(root.history, nid);
		root.releaseImage(nid);
		root._scheduleHistorySave();
	}

	function clearHistoryActions(nid): void {
		var i = root.indexIn(root.history, nid);
		if (i < 0 || (root.history.get(i).actions?.count ?? 0) === 0)
			return;
		// Partial set() updates nested list roles and emits dataChanged; setProperty() corrupts them.
		root.history.set(i, { actions: [] });
	}

	function invoke(nid, identifier: string): void {
		var n = root.live(nid);
		var action = n?.actions.find(a => a.identifier === identifier);
		if (!action) {
			if (!n || root.buttonActions(n.actions).length === 0)
				root.clearHistoryActions(nid);
			return;
		}
		if (n.resident) {
			action.invoke();
			root.removeFrom(root.toasts, nid);
			return;
		}
		var run = () => {
			var liveNotif = root.live(nid);
			var liveAction = liveNotif?.actions.find(a => a.identifier === identifier);
			if (liveAction)
				liveAction.invoke();
			root.dismiss(nid);
		};
		if (Panels.active === "notifications")
			Commands.afterClose(run);
		else
			run();
	}

	// A click on the card: its default action, or else its app's window.
	function activate(nid): void {
		if (nid === root.summaryToastNid) {
			root.removeFrom(root.toasts, nid);
			Panels.open("notifications");
			return;
		}
		var i = root.indexIn(root.history, nid);
		var entry = i >= 0 ? root.history.get(i) : null;
		var isDefault = a => a.identifier === "default";
		var sp = entry ? Prefs.specials.find(s => s.app === entry.appName) : null;
		var key = entry ? (entry.desktopEntry || entry.rawApp || entry.appName) : "";
		var titleHint = entry ? entry.summary : "";
		// For a special web-app that closes its prior notification on each message (WhatsApp),
		// its newest open one leads to the same window. Never borrow another tab's action for a
		// multi-tab browser, which would focus the wrong tab.
		var n = root.live(nid) ?? (sp && entry ? server.trackedNotifications.values.filter(t =>
			root.displayAppName(t) === entry.appName && t.actions.some(isDefault)).pop() : null);
		var action = n?.actions.find(isDefault);
		var critical = root.live(nid)?.urgency === NotificationUrgency.Critical;
		var hadPanel = Panels.active !== "";
		var run = () => {
			if (action)
				action.invoke();
			// After the browser's own activation: arriving together, they left the special closed.
			if (sp) {
				specialAfterAction.name = sp.name;
				specialAfterAction.restart();
			} else if (!action && key !== "")
				Hypr.focusApp(key, titleHint);
			// A critical one (the timer's alarm) is seen once clicked: it closes.
			if (critical)
				root.dismiss(nid);
		};
		root.removeFrom(root.toasts, nid);
		if (hadPanel)
			Commands.afterClose(run);
		else
			run();
	}

	Timer {
		id: specialAfterAction
		property string name
		interval: 300
		onTriggered: Hypr.showSpecial(name)
	}

	function clear(): void {
		for (var n of server.trackedNotifications.values.slice())
			n.dismiss();
		root.heldDuringQuiet = [];
		root.toasts.clear();
		root.history.clear();
		for (var nid in root.imageLocks)
			root.releaseImage(nid);
		root._scheduleHistorySave();
	}

	// The newest toast, or once it has gone the newest in the center.
	function latestNid(): var {
		var latest = root.toasts.count > 0 ? root.toasts : root.history;
		return latest.count > 0 ? latest.get(0).nid : null;
	}

	// Only dismiss a currently visible toast; never silently delete unread Center history.
	function dismissLatest(): void {
		if (Panels.active !== "" || root.toasts.count === 0)
			return;
		root.dismiss(root.toasts.get(0).nid);
	}

	// As a click on it: to the conversation, to answer.
	function activateLatest(): void {
		var nid = root.latestNid();
		if (nid !== null)
			root.activate(nid);
	}

	function clearNonCriticalToasts(): void {
		for (var i = root.toasts.count - 1; i >= 0; i--) {
			if (root.toasts.get(i).urgency !== NotificationUrgency.Critical)
				root.toasts.remove(i);
		}
	}

	// Opening any panel hides non-critical toasts while preserving critical alerts (e.g. ringing alarms).
	Connections {
		target: Panels
		function onActiveChanged() {
			if (Panels.active === "notifications")
				root.heldDuringQuiet = [];
			if (Panels.active !== "")
				root.clearNonCriticalToasts();
			else if (!Modes.quiet && root.heldDuringQuiet.length > 0)
				root.flushHeld();
		}
	}

	Timer {
		interval: 500
		running: root.toasts.count > 0
		repeat: true
		onTriggered: {
			var now = Date.now();
			for (var i = root.toasts.count - 1; i >= 0; i--) {
				var t = root.toasts.get(i);
				if (t.timeout === 0 || t.held)
					continue;
				// Only the toast goes: the notification stays open in the
				// center, where its actions still have to work.
				if (now - t.shownAt >= t.timeout)
					root.toasts.remove(i);
			}
		}
	}

	Component {
		id: imageLock

		RetainableLock {
			locked: true
		}
	}

	NotificationServer {
		id: server
		keepOnReload: true
		bodySupported: true
		bodyMarkupSupported: false
		actionsSupported: true
		imageSupported: true
		persistenceSupported: false

		onNotification: n => {
			var appName = (n.appName || n.desktopEntry || "").trim();
			if (n.summary.trim() === "" && n.body.trim() === "" && appName === "" && !n.image)
				return;
			n.tracked = true;
			var id = n.id;
			root.keepImage(n);
			root.restoreHistory();
			var at = n.lastGeneration && root.restoredIds[id] ? root.indexIn(root.history, root.restoredIds[id]) : -1;
			if (at >= 0) {
				root.history.set(at, root.row(n, root.history.get(at).time));
				delete root.restoredIds[id];
			} else {
				root.removeFrom(root.history, id);
				root.history.insert(0, root.row(n));
				root.regroup();
			}
			root._scheduleHistorySave();
			while (root.history.count > root.historyLimit) {
				var old = root.history.get(root.historyLimit).nid;
				root.live(old)?.dismiss();
				root.history.remove(root.historyLimit);
				root.releaseImage(old);
			}
			// Kept over a reload: already seen, so no toast this time.
			if (!n.lastGeneration)
				root.showToast(n);
			var changed = () => root.queueUpdate(id);
			n.summaryChanged.connect(changed);
			n.bodyChanged.connect(changed);
			n.appNameChanged.connect(changed);
			n.appIconChanged.connect(changed);
			n.imageChanged.connect(changed);
			n.urgencyChanged.connect(changed);
			n.actionsChanged.connect(changed);
			n.closed.connect(() => {
				root.unhold(id);
				root.removeFrom(root.toasts, id);
				root.clearHistoryActions(id);
				var idx = root.indexIn(root.history, id);
				if (idx >= 0) {
					var row = root.history.get(idx);
					var img = root.persistableImage(row.image);
					var icon = root.persistableImage(row.appIcon);
					if (img !== row.image)
						root.history.setProperty(idx, "image", img);
					if (icon !== row.appIcon)
						root.history.setProperty(idx, "appIcon", icon);
				}
			});
		}
	}

	// What the keys press (binds.lua): no process for a press.
	Variants {
		model: ["notification-open", "notification-close"]

		GlobalShortcut {
			required property string modelData
			appid: "shell"
			name: modelData
			onPressed: modelData === "notification-open" ? root.activateLatest() : root.dismissLatest()
		}
	}
}
