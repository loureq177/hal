pragma ComponentBehavior: Bound
import ".."
import "../widgets"
import "../widgets/Input.js" as ListNav
import Quickshell.Widgets
import QtQuick
import QtQuick.Layouts

// Notifications grouped by app (newest app first, newest card first in each):
// Enter activates, 1-9 invoke action buttons, X dismisses a card, the group's X dismisses its app,
// Tab toggles groups past maxPerApp (or expands a truncated card), Space expands a card, C clears all.
Drawer {
	id: win

	name: "notifications"
	// Down to the screen's bottom, as far above it as the toasts sit below the windows' top.
	tall: true

	readonly property int maxPerApp: 3
	readonly property int cardSpacing: 8
	readonly property int groupSpacing: 8
	readonly property int moreGap: 6
	readonly property int headerHeight: 30

	// Keep the drawer height steady while clearing so it slides shut without jumping to empty.
	property int closingHeight: 140
	property bool closeWhenCleared: false
	property bool suppressAnim: true
	property bool animateNewGroups: false
	property bool syncQueued: false
	property real targetContentHeight: 0
	property int selectedNid: 0
	property string selectedApp: ""
	readonly property bool clearArmed: clearConfirm.armed !== ""

	Confirm {
		id: clearConfirm
	}

	// Latest grouped nid snapshots (appName -> array of nids) and payload map (nid -> notification dict).
	property var groupSnapshots: ({})
	property var notifById: ({})

	readonly property bool showing: groupsModel.count > 0
	contentHeight: showing ? Math.max(1, targetContentHeight) : closeWhenCleared ? closingHeight : 140

	readonly property int selectedActionCount: notifById[selectedNid]?.actions?.length ?? 0
	readonly property string hintsTitle: "Notifications"
	readonly property var hints: !win.showing ? []
		: [["JK", "Select"], ["↵", "Open"]]
			.concat(selectedActionCount > 0 ? [[selectedActionCount === 1 ? "1" : "1–" + Math.min(9, selectedActionCount), "Action"]] : [])
			.concat([["X", "Dismiss"], ["Space", "Expand card"], ["Tab", "Expand group"], ["C", "Clear all"]])

	ListModel {
		id: groupsModel
	}

	function copyActions(src: var): var {
		var out = [];
		if (!src)
			return out;
		var len = src.count !== undefined ? src.count : (src.length || 0);
		for (var i = 0; i < len; i++) {
			var a = src.get ? src.get(i) : src[i];
			out.push({ identifier: a.identifier, text: a.text });
		}
		return out;
	}

	function groupAt(i: int): var {
		return groupRepeater.itemAt(i);
	}

	function pruneNotifCache(): void {
		var live = {};
		for (var g = 0; g < groupRepeater.count; g++) {
			var gd = groupAt(g);
			if (!gd)
				continue;
			for (var i = 0; i < gd.itemsModel.count; i++)
				live[gd.itemsModel.get(i).nid] = true;
		}
		var keys = Object.keys(notifById);
		if (keys.every(k => live[k]))
			return;
		var next = {};
		for (var k of keys) {
			if (live[k])
				next[k] = notifById[k];
		}
		notifById = next;
	}

	function findInModel(model: var, prop: string, val: var): int {
		for (var i = 0; i < model.count; i++) {
			if (model.get(i)[prop] === val)
				return i;
		}
		return -1;
	}

	function sumTargetHeight(repeater: var): real {
		var total = 0;
		for (var i = 0; i < repeater.count; i++) {
			var item = repeater.itemAt(i);
			if (item)
				total += item.targetHeight;
		}
		return total;
	}

	function reconcileLeaving(model: var, desiredKeys: var, keyProp: string, hooks: var): void {
		var want = {};
		for (var w = 0; w < desiredKeys.length; w++)
			want[desiredKeys[w]] = true;

		// 1. Mark missing items as leaving (top-to-bottom for stagger order) or queue immediate removal.
		var toRemove = [];
		for (var i = 0; i < model.count; i++) {
			var cur = model.get(i);
			if (!want[cur[keyProp]] && hooks.onRemove(i, cur))
				toRemove.push(i);
		}
		for (var r = toRemove.length - 1; r >= 0; r--)
			model.remove(toRemove[r]);

		// 2. Insert, reorder, and update live items while leaving items stay in place visually.
		var pos = 0;
		for (var k = 0; k < desiredKeys.length; k++) {
			var key = desiredKeys[k];
			while (pos < model.count && model.get(pos).leaving && !want[model.get(pos)[keyProp]])
				pos++;
			var found = findInModel(model, keyProp, key);
			if (found < 0) {
				model.insert(pos, hooks.makeRow(key, k, pos));
			} else {
				if (found !== pos)
					model.move(found, pos, 1);
				var existing = model.get(pos);
				if (existing.leaving)
					model.setProperty(pos, "leaving", false);
				if (hooks.onUpdate)
					hooks.onUpdate(pos, key, existing);
			}
			pos++;
		}
	}

	function visibleCards(): var {
		var out = [];
		for (var g = 0; g < groupRepeater.count; g++) {
			var gd = groupAt(g);
			if (!gd || gd.leaving)
				continue;
			var limit = gd.expanded ? gd.itemsModel.count : win.maxPerApp;
			var seen = 0;
			for (var i = 0; i < gd.itemsModel.count; i++) {
				var it = gd.itemsModel.get(i);
				if (it.leaving)
					continue;
				if (seen < limit)
					out.push({ nid: it.nid, appName: gd.appName, group: gd, slotIndex: i });
				seen++;
			}
		}
		return out;
	}

	function selectedEntry(): var {
		if (selectedNid === 0)
			return null;
		var e = visibleCards().find(x => x.nid === selectedNid);
		return e ? { group: e.group, slot: e.group.slotAt(e.slotIndex) } : null;
	}

	function neighborNid(matchFn): int {
		var vis = visibleCards();
		var prev = 0;
		var seen = false;
		for (var i = 0; i < vis.length; i++) {
			if (matchFn(vis[i]))
				seen = true;
			else if (seen)
				return vis[i].nid;
			else
				prev = vis[i].nid;
		}
		return seen ? prev : selectedNid;
	}

	function syncSelection(preferredNid: int): void {
		var vis = visibleCards();
		if (vis.length === 0) {
			selectedNid = 0;
			selectedApp = "";
			return;
		}
		var target = preferredNid !== 0 ? preferredNid : selectedNid;
		var chosen = vis.find(v => v.nid === target) ?? vis[0];
		selectedNid = chosen.nid;
		selectedApp = chosen.appName;
	}

	function revealSelected(): void {
		if (ListNav.picking || !win.visible)
			return;
		var found = selectedEntry();
		if (!found || !found.slot)
			return;
		var gd = found.group;
		var slot = found.slot;
		var slotTop = slot.mapToItem(flick.contentItem, 0, 0).y;
		var top = slot.liveIndex === 0 ? gd.y : slotTop;
		var bottom = slotTop + slot.targetHeight;
		var aim = flick.scroller.gliding ? flick.scroller.position() : flick.contentY;
		var viewH = flick.height;
		if (viewH <= 0)
			return;
		if (top < aim)
			flick.scroller.glideTo(top, Theme.animFast, false);
		else if (bottom > aim + viewH)
			flick.scroller.glideTo(bottom - viewH, Theme.animFast, false);
	}

	onSelectedNidChanged: {
		var found = selectedEntry();
		selectedApp = found ? found.group.appName : "";
		revealSelected();
	}

	function recalcTargetHeight(): void {
		targetContentHeight = sumTargetHeight(groupRepeater);
	}

	function queueSync(): void {
		if (syncQueued)
			return;
		syncQueued = true;
		Qt.callLater(() => win.syncAll(win.visible && !win.suppressAnim));
	}

	function purgeLeaving(): void {
		for (var g = groupsModel.count - 1; g >= 0; g--) {
			var gm = groupsModel.get(g);
			if (gm.leaving) {
				groupsModel.remove(g);
				continue;
			}
			var gd = groupAt(g);
			if (gd)
				gd.purgeLeavingCards();
		}
		refreshGroupFlags();
		recalcTargetHeight();
		pruneNotifCache();
	}

	function refreshGroupFlags(): void {
		var firstLiveSeen = false;
		var firstAnySeen = false;
		for (var g = 0; g < groupsModel.count; g++) {
			var gm = groupsModel.get(g);
			var isFirstLive = !gm.leaving && !firstLiveSeen;
			if (!gm.leaving)
				firstLiveSeen = true;
			var hasTopGap = firstAnySeen;
			firstAnySeen = true;
			if (gm.isFirstLive !== isFirstLive)
				groupsModel.setProperty(g, "isFirstLive", isFirstLive);
			if (gm.hasTopGap !== hasTopGap)
				groupsModel.setProperty(g, "hasTopGap", hasTopGap);
		}
	}

	function syncAll(animate: bool): void {
		syncQueued = false;
		var order = [];
		var byApp = {};
		var nextById = Object.assign({}, notifById);
		var n = Notifications.history.count;
		for (var i = 0; i < n; i++) {
			var r = Notifications.history.get(i);
			var app = r.appName;
			if (!byApp[app]) {
				byApp[app] = [];
				order.push(app);
			}
			byApp[app].push(r.nid);
			nextById[r.nid] = {
				nid: r.nid,
				appName: app,
				summary: r.summary,
				body: r.body,
				urgency: r.urgency,
				image: r.image,
				appIcon: r.appIcon,
				desktopEntry: r.desktopEntry,
				actions: copyActions(r.actions),
				time: r.time
			};
		}
		notifById = nextById;
		groupSnapshots = byApp;

		// Track global stagger order across all newly-leaving visible cards (for Clear all / Group X).
		var leaveCursor = { count: 0 };
		if (order.length > 0 && win.closeWhenCleared)
			win.closeWhenCleared = false;

		animateNewGroups = animate;
		try {
			reconcileLeaving(groupsModel, order, "appName", {
				onRemove: (g, gm) => {
					var gd = groupAt(g);
					if (!animate || !gd)
						return true;
					if (gm.leaving)
						return false;
					var headerDelay = Math.min(leaveCursor.count, 8) * 35;
					groupsModel.setProperty(g, "leaving", true);
					groupsModel.setProperty(g, "liveCount", 0);
					gd.syncItems([], true, leaveCursor);
					if (!gd.hasLeavingCards())
						return true;
					gd.startGroupLeave(headerDelay);
					return false;
				},
				makeRow: (appName, _k, pos) => {
					var nids = byApp[appName];
					var head = nextById[nids[0]];
					return {
						appName: appName,
						desktopEntry: head.desktopEntry,
						appIcon: head.appIcon,
						liveCount: nids.length,
						expanded: false,
						leaving: false,
						isFirstLive: false,
						hasTopGap: pos > 0
					};
				},
				onUpdate: (pos, appName, existing) => {
					var nids = byApp[appName];
					var head = nextById[nids[0]];
					if (existing.liveCount !== nids.length)
						groupsModel.setProperty(pos, "liveCount", nids.length);
					if (existing.desktopEntry !== head.desktopEntry)
						groupsModel.setProperty(pos, "desktopEntry", head.desktopEntry);
					if (existing.appIcon !== head.appIcon)
						groupsModel.setProperty(pos, "appIcon", head.appIcon);
					// Sync items before collapsing expanded so dismissed rows past maxPerApp still animate out.
					var liveGd = groupAt(pos);
					if (liveGd)
						liveGd.syncItems(nids, animate, leaveCursor);
					if (nids.length <= win.maxPerApp && existing.expanded)
						groupsModel.setProperty(pos, "expanded", false);
				}
			});
		} finally {
			animateNewGroups = false;
		}

		refreshGroupFlags();
		recalcTargetHeight();
		syncSelection(0);
		if (!animate)
			pruneNotifCache();

		if (win.closeWhenCleared && Notifications.history.count === 0 && groupsModel.count === 0)
			Panels.close("notifications");
	}

	function finishGroupLeave(appName: string): void {
		if (Notifications.history.count > 0 && win.closeWhenCleared)
			win.closeWhenCleared = false;
		if (win.closeWhenCleared && Notifications.history.count === 0) {
			// Hold all groups in place while Clear all staggers out so lower groups never jump up mid-fade.
			for (var i = 0; i < groupRepeater.count; i++) {
				var gd = groupAt(i);
				if (gd && !gd.collapseStarted)
					return;
			}
			Panels.close("notifications");
			return;
		}
		var idx = findInModel(groupsModel, "appName", appName);
		if (idx >= 0 && groupsModel.get(idx).leaving)
			groupsModel.remove(idx);
		refreshGroupFlags();
		recalcTargetHeight();
		pruneNotifCache();
		if (win.closeWhenCleared && Notifications.history.count === 0 && groupsModel.count === 0)
			Panels.close("notifications");
	}

	function toggleApp(appName: string): void {
		var idx = findInModel(groupsModel, "appName", appName);
		if (idx < 0)
			return;
		var gm = groupsModel.get(idx);
		if (gm.leaving || gm.liveCount <= win.maxPerApp)
			return;
		var nextExpanded = !gm.expanded;
		groupsModel.setProperty(idx, "expanded", nextExpanded);
		if (!nextExpanded && selectedApp === appName) {
			// If selection was on a card that just folded away, land on the last still-visible card of this group.
			var groupVis = visibleCards().filter(v => v.appName === appName);
			if (groupVis.length > 0 && !groupVis.some(v => v.nid === selectedNid))
				selectedNid = groupVis[groupVis.length - 1].nid;
		}
		recalcTargetHeight();
	}

	Connections {
		target: Notifications.history
		function onRowsInserted(): void { win.queueSync(); }
		function onRowsRemoved(): void { win.queueSync(); }
		function onRowsMoved(): void { win.queueSync(); }
		function onDataChanged(): void { win.queueSync(); }
		function onModelReset(): void { win.queueSync(); }
	}

	Component.onCompleted: {
		syncAll(false);
		suppressAnim = false;
	}

	onVisibleChanged: {
		if (!visible) {
			clearConfirm.reset();
			purgeLeaving();
		}
	}

	onOpened: {
		closeWhenCleared = false;
		clearConfirm.reset();
		suppressAnim = true;
		purgeLeaving();
		for (var g = 0; g < groupsModel.count; g++)
			groupsModel.setProperty(g, "expanded", false);
		syncAll(false);
		flick.scroller.stop();
		flick.contentY = 0;
		selectedNid = 0;
		syncSelection(0);
		suppressAnim = false;
		keyScope.forceActiveFocus();
	}

	function activate(nid: int): void {
		clearConfirm.reset();
		Notifications.activate(nid);
	}

	function invokeAction(nid: int, index: int): bool {
		var act = (notifById[nid]?.actions ?? [])[index];
		if (!act)
			return false;
		clearConfirm.reset();
		Notifications.invoke(nid, act.identifier);
		return true;
	}

	function _prepareDismiss(remaining: int, nextNid: int): void {
		clearConfirm.reset();
		if (remaining <= 0) {
			closingHeight = Math.max(140, flick.contentHeight);
			closeWhenCleared = true;
		}
		if (nextNid !== selectedNid)
			ListNav.pick(() => { selectedNid = nextNid; });
	}

	function dismissCard(nid: int): void {
		_prepareDismiss(Notifications.history.count - 1, nid === selectedNid ? neighborNid(v => v.nid === nid) : selectedNid);
		Notifications.dismiss(nid);
	}

	function dismissGroup(appName: string, groupCount: int): void {
		_prepareDismiss(Notifications.history.count - groupCount, appName === selectedApp ? neighborNid(v => v.appName === appName) : selectedNid);
		Notifications.dismissApp(appName);
	}

	function clearAll(byPointer: bool): void {
		if (!byPointer && !clearConfirm.ask("clear", false))
			return;
		clearConfirm.reset();
		closingHeight = Math.max(140, flick.contentHeight);
		closeWhenCleared = true;
		Notifications.clear();
	}

	FocusScope {
		id: keyScope
		anchors.fill: parent
		focus: true

		Keys.onPressed: event => {
			if (event.key === Qt.Key_Escape && win.clearArmed) {
				if (!event.isAutoRepeat)
					clearConfirm.reset();
				event.accepted = true;
				return;
			}
			var vis = win.visibleCards();
			if (vis.length === 0)
				return;

			var curIdx = Math.max(0, vis.findIndex(v => v.nid === win.selectedNid));
			var nextIdx = ListNav.step(event, vis.length, curIdx);
			if (nextIdx >= 0) {
				clearConfirm.reset();
				win.selectedNid = vis[nextIdx].nid;
				event.accepted = true;
				return;
			}
			if (event.isAutoRepeat)
				return;
			if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
				win.activate(vis[curIdx].nid);
				event.accepted = true;
			} else if (event.key >= Qt.Key_1 && event.key <= Qt.Key_9 && !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))) {
				if (win.invokeAction(vis[curIdx].nid, event.key - Qt.Key_1))
					event.accepted = true;
			} else if (event.key === Qt.Key_C) {
				win.clearAll(false);
				event.accepted = true;
			} else if (event.key === Qt.Key_X || event.key === Qt.Key_Delete) {
				win.dismissCard(vis[curIdx].nid);
				event.accepted = true;
			} else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
				var entry = vis[curIdx];
				if (entry.group.liveCount > win.maxPerApp) {
					win.toggleApp(entry.appName);
				} else {
					var selSlot = entry.group.slotAt(entry.slotIndex);
					if (selSlot?.expandable)
						selSlot.cardExpanded = !selSlot.cardExpanded;
				}
				event.accepted = true;
			} else if (event.key === Qt.Key_Space) {
				var found = win.selectedEntry();
				if (found?.slot?.expandable)
					found.slot.cardExpanded = !found.slot.cardExpanded;
				event.accepted = true;
			}
		}

		// Extend Scrollable 10px into Drawer's right padding gutter so ThinScrollBar never steals width from cards.
		Scrollable {
			id: flick
			visible: win.showing
			x: 0
			y: 0
			width: parent.width + 10
			height: parent.height
			contentWidth: parent.width
			contentHeight: groupsCol.height

			function clampScroll(): void {
				if (dragging || flicking)
					return;
				var maxY = Math.max(0, contentHeight - height);
				if (contentY > maxY) {
					scroller.stop();
					contentY = maxY;
				}
			}
			onContentHeightChanged: clampScroll()
			onHeightChanged: clampScroll()

			Column {
				id: groupsCol
				// Constant width (= Theme.toastWidth) regardless of scrollbar visibility so text never reflows.
				width: keyScope.width
				spacing: 0

				Repeater {
					id: groupRepeater
					model: groupsModel

					delegate: Item {
						id: groupDelegate

						required property int index
						required property string appName
						required property string desktopEntry
						required property string appIcon
						required property int liveCount
						required property bool expanded
						required property bool leaving
						required property bool isFirstLive
						required property bool hasTopGap

						property bool ready: false
						property bool collapsing: false
						property bool collapseStarted: false
						property real cardsTargetHeight: 0

						readonly property ListModel itemsModel: ListModel {}

						readonly property bool animEnabled: ready && win.visible && !win.suppressAnim
						readonly property bool moreShown: !leaving && liveCount > win.maxPerApp
						readonly property int hiddenCount: Math.max(0, liveCount - win.maxPerApp)
						readonly property real topGapHeight: hasTopGap ? win.groupSpacing : 0
						readonly property real moreTargetHeight: moreShown ? (win.moreGap + Theme.controlHeightSmall) : 0
						readonly property real fullTargetHeight: topGapHeight + win.headerHeight + cardsTargetHeight + moreTargetHeight
						readonly property real targetHeight: collapsing ? 0 : fullTargetHeight

						width: groupsCol.width
						height: collapsing ? 0 : groupContent.implicitHeight
						clip: collapsing || height < groupContent.implicitHeight - 0.5

						Behavior on height {
							enabled: groupDelegate.animEnabled && groupDelegate.collapsing
							NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
						}

						onTargetHeightChanged: win.recalcTargetHeight()
						Component.onDestruction: win.recalcTargetHeight()

						onLeavingChanged: {
							if (!leaving) {
								groupLeaveFade.stop();
								groupCollapseTimer.stop();
								collapsing = false;
								collapseStarted = false;
								groupHeader.opacity = 1;
								groupHeader.x = 0;
							}
						}

						function slotAt(i: int): var {
							return cardRepeater.itemAt(i);
						}

						function recalcCardsTarget(): void {
							cardsTargetHeight = win.sumTargetHeight(cardRepeater);
						}

						function hasLeavingCards(): bool {
							for (var i = 0; i < itemsModel.count; i++) {
								if (itemsModel.get(i).leaving)
									return true;
							}
							return false;
						}

						function purgeLeavingCards(): void {
							for (var i = itemsModel.count - 1; i >= 0; i--) {
								if (itemsModel.get(i).leaving)
									itemsModel.remove(i);
							}
							collapseStarted = false;
							recomputeLiveIndices();
							recalcCardsTarget();
						}

						function recomputeLiveIndices(): void {
							var idx = 0;
							for (var i = 0; i < itemsModel.count; i++) {
								var it = itemsModel.get(i);
								var nextIdx = it.leaving ? -1 : idx++;
								if (it.liveIndex !== nextIdx)
									itemsModel.setProperty(i, "liveIndex", nextIdx);
							}
						}

						function syncItems(nids: var, animate: bool, leaveCursor: var): void {
							win.reconcileLeaving(itemsModel, nids, "nid", {
								onRemove: (i, cur) => {
									if (cur.leaving)
										return false;
									var wasShown = cur.liveIndex >= 0 && (cur.liveIndex < win.maxPerApp || groupDelegate.expanded);
									if (!animate || !wasShown)
										return true;
									var delay = Math.min(leaveCursor.count, 8) * 35;
									leaveCursor.count++;
									itemsModel.setProperty(i, "liveIndex", -1);
									itemsModel.setProperty(i, "leaveDelay", delay);
									itemsModel.setProperty(i, "leaveDone", false);
									itemsModel.setProperty(i, "leaving", true);
									return false;
								},
								makeRow: (nid, k) => ({
									nid: nid,
									liveIndex: k,
									leaving: false,
									leaveDelay: 0,
									leaveDone: false,
									entering: animate && (k < win.maxPerApp || groupDelegate.expanded)
								})
							});
							recomputeLiveIndices();
							recalcCardsTarget();
						}

						function startGroupLeave(delay: int): void {
							groupLeaveFade.delay = delay;
							groupLeaveFade.start();
							checkGroupLeaveDone();
						}

						function checkGroupLeaveDone(): void {
							if (!groupDelegate.leaving || collapseStarted)
								return;
							for (var i = 0; i < itemsModel.count; i++) {
								if (!itemsModel.get(i).leaveDone)
									return;
							}
							collapseStarted = true;
							if (win.closeWhenCleared) {
								win.finishGroupLeave(groupDelegate.appName);
							} else {
								groupDelegate.collapsing = true;
								groupCollapseTimer.restart();
							}
						}

						function finishCardLeave(nid: int): void {
							var idx = win.findInModel(itemsModel, "nid", nid);
							if (groupDelegate.leaving) {
								if (idx >= 0)
									itemsModel.setProperty(idx, "leaveDone", true);
								checkGroupLeaveDone();
								return;
							}
							if (idx >= 0 && itemsModel.get(idx).leaving)
								itemsModel.remove(idx);
							recomputeLiveIndices();
							recalcCardsTarget();
							win.pruneNotifCache();
						}

						SequentialAnimation {
							id: groupLeaveFade
							property int delay: 0
							PauseAnimation { duration: groupLeaveFade.delay }
							ParallelAnimation {
								NumberAnimation { target: groupHeader; property: "opacity"; to: 0; duration: Theme.animFast; easing.type: Easing.OutQuad }
								NumberAnimation { target: groupHeader; property: "x"; to: 60; duration: Theme.animFast; easing.type: Easing.OutQuad }
							}
						}

						Timer {
							id: groupCollapseTimer
							interval: Theme.animFast
							onTriggered: win.finishGroupLeave(groupDelegate.appName)
						}

						Component.onCompleted: {
							var snap = win.groupSnapshots[groupDelegate.appName];
							if (snap && itemsModel.count === 0)
								syncItems(snap, win.animateNewGroups, { count: 0 });
							Qt.callLater(() => {
								groupDelegate.ready = true;
								groupDelegate.recalcCardsTarget();
							});
						}

						Column {
							id: groupContent
							width: parent.width
							spacing: 0

							Item {
								width: 1
								height: groupDelegate.topGapHeight

								Behavior on height {
									enabled: groupDelegate.animEnabled
									NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
								}
							}

							// Group header lives outside individual card delegates so dismissing card #0 never moves it.
							Item {
								id: groupHeader
								width: parent.width
								height: win.headerHeight

								RowLayout {
									anchors.fill: parent
									anchors.bottomMargin: 4
									anchors.rightMargin: Theme.notifPadH - 5
									spacing: 8

									IconImage {
										readonly property string path: Notifications.appIconFor(groupDelegate.desktopEntry, groupDelegate.appName, groupDelegate.appIcon)
										visible: path !== ""
										implicitSize: 16
										source: path
										asynchronous: true
									}

									StyledText {
										Layout.fillWidth: true
										text: (groupDelegate.appName || "Other").toUpperCase()
										font.pixelSize: Theme.fontSizeTiny
										font.bold: true
										font.letterSpacing: 1
										color: Theme.textDim
										elide: Text.ElideRight
									}

									TextButton {
										visible: groupDelegate.isFirstLive || (win.closeWhenCleared && groupDelegate.index === 0)
										Layout.rightMargin: 12
										implicitHeight: Theme.controlHeightSmall
										hitPadding: 6
										icon: win.clearArmed ? "triangle-alert" : "list-x"
										text: win.clearArmed ? "Press C again" : "Clear all"
										danger: win.clearArmed
										key: win.clearArmed ? "" : "C"
										onClicked: win.clearAll(true)
									}

									StyledText {
										visible: groupDelegate.liveCount > 1
										text: groupDelegate.liveCount
										tabular: true
										font.pixelSize: Theme.fontSizeTiny
										color: Theme.textMuted
									}

									IconButton {
										compact: true
										hitPadding: 6
										icon: "x"
										onClicked: win.dismissGroup(groupDelegate.appName, groupDelegate.liveCount)
									}
								}
							}

							Column {
								id: cardsCol
								width: parent.width
								spacing: 0

								Repeater {
									id: cardRepeater
									model: groupDelegate.itemsModel

									delegate: Item {
										id: slot

										required property int nid
										required property int liveIndex
										required property bool leaving
										required property int leaveDelay
										required property bool entering

										readonly property var payload: win.notifById[nid] ?? null
										readonly property bool expandable: card.expandable
										property alias cardExpanded: card.expanded

										property bool ready: false
										property bool enterStarted: false
										property bool collapsedAfterLeave: false
										property int lastLiveIndex: liveIndex >= 0 ? liveIndex : 0
										property int leavingTopGap: 0

										onLiveIndexChanged: {
											if (liveIndex >= 0)
												lastLiveIndex = liveIndex;
										}

										readonly property bool shown: leaving ? !collapsedAfterLeave : (liveIndex >= 0 && (liveIndex < win.maxPerApp || groupDelegate.expanded))
										readonly property int topGap: leaving ? leavingTopGap : (liveIndex > 0 ? win.cardSpacing : 0)
										readonly property real fullHeight: card.implicitHeight + topGap
										readonly property real targetHeight: shown ? fullHeight : 0

										width: cardsCol.width
										height: (entering && !enterStarted) ? 0 : targetHeight
										opacity: leaving ? 1 : (shown ? 1 : 0)
										clip: height < fullHeight - 0.5
										visible: height > 0.5 || shown

										Behavior on height {
											enabled: slot.ready && win.visible && !win.suppressAnim
											NumberAnimation {
												duration: slot.collapsedAfterLeave ? Theme.animFast : Theme.animNormal
												easing.type: slot.collapsedAfterLeave ? Easing.OutCubic : Easing.BezierSpline
												easing.bezierCurve: Theme.easeOutQuint
											}
										}

										Behavior on opacity {
											enabled: slot.ready && win.visible && !win.suppressAnim
											NumberAnimation {
												duration: Theme.animNormal
												easing.type: Easing.OutCubic
											}
										}

										onTargetHeightChanged: groupDelegate.recalcCardsTarget()
										Component.onDestruction: groupDelegate.recalcCardsTarget()

										onLeavingChanged: {
											if (!leaving) {
												leaveAnim.stop();
												collapsedAfterLeave = false;
												card.opacity = 1;
												card.x = 0;
												return;
											}
											leavingTopGap = lastLiveIndex > 0 ? win.cardSpacing : 0;
											enterAnim.stop();
											leaveAnim.start();
										}

										Component.onCompleted: {
											if (slot.entering && win.visible && !win.suppressAnim) {
												card.x = 40;
												card.opacity = 0;
												Qt.callLater(() => {
													slot.ready = true;
													slot.enterStarted = true;
													enterAnim.start();
													groupDelegate.recalcCardsTarget();
												});
											} else {
												Qt.callLater(() => {
													slot.ready = true;
													groupDelegate.recalcCardsTarget();
												});
											}
										}

										ParallelAnimation {
											id: enterAnim
											NumberAnimation { target: card; property: "opacity"; to: 1; duration: Theme.animNormal; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
											NumberAnimation { target: card; property: "x"; to: 0; duration: Theme.animNormal; easing.type: Easing.BezierSpline; easing.bezierCurve: Theme.easeOutQuint }
										}

										SequentialAnimation {
											id: leaveAnim
											PauseAnimation { duration: slot.leaveDelay }
											ParallelAnimation {
												NumberAnimation { target: card; property: "opacity"; to: 0; duration: Theme.animFast; easing.type: Easing.OutQuad }
												NumberAnimation { target: card; property: "x"; to: 60; duration: Theme.animFast; easing.type: Easing.OutQuad }
											}
											ScriptAction {
												script: {
													if (!groupDelegate.leaving && !win.closeWhenCleared)
														slot.collapsedAfterLeave = true;
												}
											}
											PauseAnimation { duration: (!groupDelegate.leaving && !win.closeWhenCleared) ? Theme.animFast : 0 }
											onFinished: groupDelegate.finishCardLeave(slot.nid)
										}

										NotificationCard {
											id: card
											width: slot.width
											// Rides smoothly upward/downward inside the clipped slot during accordion collapse/expand.
											y: slot.height - card.implicitHeight
											nid: slot.nid
											appName: slot.payload?.appName ?? ""
											summary: slot.payload?.summary ?? ""
											body: slot.payload?.body ?? ""
											urgency: slot.payload?.urgency ?? 1
											image: slot.payload?.image ?? ""
											appIcon: slot.payload?.appIcon ?? ""
											desktopEntry: slot.payload?.desktopEntry ?? ""
											actions: slot.payload?.actions ?? []
											time: slot.payload?.time ?? 0
											isSelected: win.selectedNid === slot.nid && !slot.leaving

											HoverSelect {
												enabled: !flick.dragging && !slot.leaving && slot.shown
												onSelected: win.selectedNid = slot.nid
											}
											onActivated: {
												win.selectedNid = slot.nid;
												win.activate(nid);
											}
											onDismissed: win.dismissCard(nid)
										}
									}
								}
							}

							Item {
								id: moreSlot
								width: parent.width
								height: groupDelegate.moreTargetHeight
								opacity: groupDelegate.moreShown ? 1 : 0
								clip: height < win.moreGap + Theme.controlHeightSmall - 0.5
								visible: height > 0.5 || opacity > 0.01

								Behavior on height {
									enabled: groupDelegate.animEnabled
									NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
								}
								Behavior on opacity {
									enabled: groupDelegate.animEnabled
									NumberAnimation { duration: Theme.animFast; easing.type: Easing.OutCubic }
								}

								TextButton {
									id: moreBtn
									anchors.horizontalCenter: parent.horizontalCenter
									y: win.moreGap
									implicitHeight: Theme.controlHeightSmall
									hitPadding: 6
									subtle: true
									outlined: false
									key: groupDelegate.appName === win.selectedApp ? "Tab" : ""
									text: groupDelegate.expanded ? "Show less" : ("Show " + groupDelegate.hiddenCount + " more")
									onClicked: win.toggleApp(groupDelegate.appName)
								}
							}
						}
					}
				}
			}
		}

		Item {
			visible: !win.showing && !win.closeWhenCleared
			anchors.fill: parent

			EmptyState {
				anchors.centerIn: parent
				icon: "bell"
				text: "No notifications"
			}
		}
	}
}
