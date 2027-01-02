import Quickshell
import Quickshell.Io
import QtQuick
import QtTest
import "AudioModel.js" as AudioModel
import "widgets"
import "views"
import "views/actionmenu"
import "views/launcher"

// Headless QML runtime harness executed under QT_QPA_PLATFORM=offscreen by tests/qml_runtime.bats.
// Boots all 14 singletons, HalIpc, and core widgets without a Wayland compositor so CI catches
// runtime TypeErrors, undefined assignments, FileView races, IPC breakage, and teardown warnings.
ShellRoot {
	id: root

	settings.watchFiles: false

	HalIpc {}

	CommandRunner {
		id: reentrantRunner
		property int runs: 0
		property int settledCount: 0
		onSettled: settledCount++
	}

	// Offscreen window hosting interactive widgets so QtTest sends real wheel, click, and key events.
	Window {
		id: behaviorWindow
		visible: true
		width: 480
		height: 600

		TestCase {
			id: uiEvents
			name: "HalBehavioral"
			when: false
		}

		Flickable {
			id: wheelFlick
			x: 0
			y: 0
			width: 300
			height: 200
			contentWidth: 300
			contentHeight: 1200
			interactive: true

			WheelScroll {
				id: sampleWheelScroll
				flickable: wheelFlick
			}

			Column {
				width: 300
				Item {
					width: 300
					height: 80
					WheelSteps {
						id: innerWheelSteps
						property int hits: 0
						z: 1
						onStepped: hits++
					}
				}
				Item {
					width: 300
					height: 1120
					MouseArea {
						anchors.fill: parent
						hoverEnabled: true
					}
				}
			}
		}

		PillBar {
			id: samplePillBar
			x: 0
			y: 210
			width: 240
			model: [{ key: "a", label: "Auto" }, { key: "b", label: "Cloudflare" }]
			property string pickedKey: ""
			onPicked: (_idx, item) => pickedKey = item.key
		}

		SelectList {
			id: sampleSelectList
			x: 0
			y: 260
			width: 240
			height: 120
			model: ["one", "two", "three"]
			delegate: Item {
				width: sampleSelectList.rowWidth
				height: Math.max(24, wrapSample.implicitHeight)
				Text {
					id: wrapSample
					required property string modelData
					width: parent.width
					wrapMode: Text.Wrap
					text: modelData
				}
			}
			property int lastActivated: -1
			onActivated: idx => lastActivated = idx
		}

		NotificationCard {
			id: sampleNotifCard
			x: 0
			y: 390
			width: 220
			nid: 1
			appName: "TestApp"
			summary: "Summary"
			body: "Body line"
			image: ""
			appIcon: ""
			desktopEntry: ""
			actions: sampleActions
			time: 1700000000000
			urgency: 1
		}

		NotificationCard {
			id: sampleArrayNotifCard
			x: 240
			y: 390
			width: 220
			nid: 2
			appName: "TestApp"
			summary: "Array actions"
			body: "Body line"
			image: ""
			appIcon: ""
			desktopEntry: ""
			actions: [{ identifier: "copy", text: "Copy" }]
			time: 1700000000000
			urgency: 1
		}

		// Regression guard (HAL-358): long connected SSID + Disconnect/QR/trash must elide inside row width.
		DeviceList {
			id: sampleDeviceList
			x: 0
			y: 440
			width: Theme.drawerWidth - Theme.paddingCard * 2
			height: 120
			title: "Wi-Fi"
			radioOn: true
			extraAction: ({ icon: "qr-code", key: Qt.Key_S, canShow: item => item.share === true, run: () => {} })
			items: [
				{
					key: "long", name: "Orange_Swiatlowod_C0C0_Extra_Long_SSID",
					icon: "wifi", iconBase: "wifi", connected: true, saved: true,
					detail: "Saved", level: "69%", dim: false, share: true, secured: true, battery: -1
				},
				{
					key: "short", name: "Home",
					icon: "wifi", iconBase: "wifi", connected: false, saved: false,
					detail: "", level: "", dim: false, share: false, secured: true, battery: -1
				}
			]
		}
	}

	ListModel {
		id: sampleActions
		ListElement { identifier: "open"; text: "Open" }
	}

	// Offscreen widget mount verifying QML imports, Theme tokens, and property bindings.
	Item {
		id: widgetStage
		width: 480
		height: 360

		StyledText { text: "Runtime smoke" }
		LineIcon { id: sampleLineIcon; name: "terminal" }
		AppIcon { lineIcon: "terminal" }
		HotkeyHint { key: "K" }
		TextButton { text: "Apply"; icon: "check"; key: "A" }
		IconButton { icon: "x" }
		ScrubSlider { width: 80; height: 20; fraction: 0.5 }
		Toggle { on: true }
		SectionDivider { title: "General" }
		EmptyState { icon: "bell-off"; text: "Quiet" }
		ErrorBanner { message: "Sample error" }
		ListHighlight { selected: true }
		Level { value: 0.5 }
		Item {
			id: sampleVsyncTarget
			property real progress: 0
			VsyncAnim {
				id: sampleVsyncAnim
				host: sampleVsyncTarget
				target: sampleVsyncTarget
				property: "progress"
			}
		}
		CornerClock {}
		LockStatusHud {
			id: sampleLockStatusHud
			pulseActive: true
			agentsWorking: Modes.agentsWorking
			agentsNeedsYou: Modes.agentsNeedsYou
			agentsDone: Modes.agentsDone
		}
		Confirm { armed: "test" }
		BluetoothSubView {
			id: sampleBtSubView
			visible: false
			width: 360
			height: 480
		}
		SoundSubView {
			id: sampleSoundSubView
			visible: false
			width: 360
			height: 480
		}
		SettingsPane {
			id: sampleSettingsPane
			visible: false
			width: 820
			height: 460
		}
		KeysPane {
			id: sampleKeysPane
			visible: false
			width: 820
			height: 460
		}
		ClipboardPane {
			id: sampleClipboardPane
			visible: false
			width: 820
			height: 460
		}
		AppsPane {
			id: sampleAppsPane
			visible: false
			width: 820
			height: 460
		}
		NotificationCenter {
			id: sampleNotifCenter
			width: 480
			height: 600
		}
	}

	IpcHandler {
		target: "test"

		function probe(): string {
			var singletons = [
				Theme, Prefs, Panels, Hypr, Audio, Battery, Brightness,
				Modes, Notifications, Settings, Commands, Keybinds, System, Weather
			];
			// Regression check (HAL-277 / HAL-360): fullscreenOn follows the visible special workspace,
			// while regularFullscreenOn tracks the underlying fullscreen workspace for Quick App bar bands.
			var scr = Quickshell.screens[0] ?? null;
			var monName = scr?.name ?? "";
			var origActive = Hypr.activeSpecials;
			var origFs = Hypr.specialFullscreen;
			var origWs = Hypr.workspaces;
			Hypr.activeSpecials = { [monName]: "special:terminal" };
			Hypr.specialFullscreen = { "terminal": true };
			var specialFsOn = Hypr.fullscreenOn(scr);
			Hypr.activeSpecials = { [monName]: "" };
			var specialFsHidden = Hypr.fullscreenOn(scr);
			var fakeMon = { name: "DP-1", lastIpcObject: null, activeWorkspace: { id: 42 } };
			Hypr.workspaces = [{ id: 42, monitor: "DP-1", hasFullscreen: true, tiled: 1 }];
			Hypr.activeSpecials = { "DP-1": "special:files" };
			Hypr.specialFullscreen = {};
			var specialOverRegularFs = !Hypr.fullscreenOn(fakeMon) && Hypr.regularFullscreenOn(fakeMon);
			Hypr.activeSpecials = origActive;
			Hypr.specialFullscreen = origFs;
			Hypr.workspaces = origWs;
			// Regression checks (HAL-285): night-light midnight slot anchor + accel_profile has no invalid "".
			var beforeMid = Modes._nightSlot(new Date(2026, 11, 28, 23, 30, 0));
			var afterMid = Modes._nightSlot(new Date(2026, 11, 29, 0, 15, 0));
			var accelChoices = Settings.curated["input:accel_profile"]?.choices ?? [];
			var pillLabelWidths = [];
			for (var i = 0; i < samplePillBar.children.length; i++) {
				var pill = samplePillBar.children[i];
				if (!pill?.children)
					continue;
				for (var j = 0; j < pill.children.length; j++) {
					var row = pill.children[j];
					if (row?.spacing === 6 && row.children) {
						for (var k = 0; k < row.children.length; k++)
							if (row.children[k]?.text !== undefined)
								pillLabelWidths.push(row.children[k].width);
					}
				}
			}
			var wheelChild = null;
			for (var c = 0; c < sampleSelectList.children.length; c++) {
				if (sampleSelectList.children[c]?.notchStep !== undefined)
					wheelChild = sampleSelectList.children[c];
			}
			var wheelScrollStacked = wheelChild !== null
				&& wheelChild.z >= 0
				&& sampleSelectList.contentItem.z > wheelChild.z;
			// Regression check (HAL-312): Focus-end flushHeld collapses held alerts into 1 summary toast.
			var flushRow = (id, app) => ({
				nid: id, appName: app, rawApp: app, desktopEntry: "", summary: "Msg " + id, body: "",
				urgency: 1, image: "", appIcon: "", actions: [], time: 1700000000000, shownAt: 0, timeout: 8000, held: false
			});
			Notifications.history.insert(0, flushRow(901, "Mail"));
			Notifications.history.insert(0, flushRow(902, "WhatsApp"));
			Notifications.history.insert(0, flushRow(903, "WhatsApp"));
			Notifications.heldDuringQuiet = [901, 902, 903];
			Notifications.flushHeld();
			var focusSummaryOk = Notifications.toasts.count === 1
				&& Notifications.toasts.get(0).nid === Notifications.summaryToastNid
				&& Notifications.toasts.get(0).summary.includes("3 notifications waiting")
				&& Notifications.toasts.get(0).body.includes("WhatsApp");
			Notifications.dismiss(Notifications.summaryToastNid);
			var focusSummaryDismissOk = Notifications.toasts.count === 0 && Notifications.indexIn(Notifications.history, 903) >= 0;
			Notifications.dismiss(901);
			Notifications.dismiss(902);
			Notifications.dismiss(903);
			// Regression check (HAL-314): clearNonCriticalToasts keeps Critical toasts pinned.
			var toastRow = (id, urg) => ({
				nid: id, appName: "Timer", rawApp: "Timer", desktopEntry: "", summary: "Alarm", body: "",
				urgency: urg, image: "", appIcon: "", actions: [], time: 1700000000000, shownAt: 0, timeout: 0, held: false
			});
			Notifications.toasts.insert(0, toastRow(951, 1));
			Notifications.toasts.insert(0, toastRow(952, 2));
			Notifications.clearNonCriticalToasts();
			var criticalKept = Notifications.toasts.count === 1 && Notifications.toasts.get(0).nid === 952;
			Notifications.toasts.clear();
			// Regression check (HAL-336): dismissLatest only dismisses visible toasts, never unread history.
			Notifications.history.insert(0, flushRow(961, "Mail"));
			Notifications.dismissLatest();
			var dismissNoToastKeptHistory = Notifications.indexIn(Notifications.history, 961) >= 0;
			Notifications.toasts.insert(0, toastRow(961, 2));
			Panels.open("notifications");
			Notifications.dismissLatest();
			var dismissPanelOpenKeptToast = Notifications.toasts.count === 1 && Notifications.indexIn(Notifications.history, 961) >= 0;
			Panels.close();
			Notifications.dismissLatest();
			var dismissVisibleToastRemoved = Notifications.toasts.count === 0 && Notifications.indexIn(Notifications.history, 961) < 0;
			// Regression check (HAL-336): Panels.screensaverAllowed honors screensaverEnabled.
			Prefs.set("screensaverEnabled", false);
			var screensaverDisabledOk = !Panels.screensaverAllowed;
			Prefs.reset("screensaverEnabled");
			// Regression check (HAL-313): focused native app is suppressed while multi-tab browser alerts stay allowed.
			var focusedNativeSuppressed = Notifications.isSenderFocused(
				{ appName: "Ghostty", desktopEntry: "com.mitchellh.ghostty", body: "" },
				{ class: "com.mitchellh.ghostty", title: "zsh" },
				""
			);
			var focusedBrowserAllowed = !Notifications.isSenderFocused(
				{ appName: "Chromium", desktopEntry: "chromium", body: "" },
				{ class: "chromium", title: "GitHub" },
				""
			) && !Notifications.isSenderFocused(
				{ appName: "Firefox", desktopEntry: "firefox", body: "" },
				{ class: "org.mozilla.firefox", title: "Docs" },
				""
			);
			// Regression check (HAL-414): clicking a browser tab notification follows Hyprland
			// urgent/title events to the exact window across browsers and ignores unrelated apps.
			Notifications._armActivation({ desktopEntry: "ardia", rawApp: "Ardia", appName: "Ardia", summary: "Gemini" }, true, "0xaaaa");
			var notifIgnoreOther = Notifications._resolveActivationEvent("urgent", "9999", { class: "discord" }, "0xaaaa") === null
				&& Notifications.pendingActivation !== null;
			var notifUrgentHit = Notifications._resolveActivationEvent("urgent", "bbbb", { class: "ardia" }, "0xaaaa");
			Notifications._armActivation({ desktopEntry: "ardia", rawApp: "Ardia", appName: "Ardia", summary: "Gemini" }, true, "0xaaaa");
			var notifPwaHit = Notifications._resolveActivationEvent("urgent", "c1c1", { class: "chrome-gemini.google.com__-Default" }, "0xaaaa");
			Notifications._armActivation({ desktopEntry: "firefox.desktop", rawApp: "Firefox", appName: "Firefox", summary: "Tab" }, true, "0xaaaa");
			var notifFfKey = Notifications.pendingActivation?.key === "firefox";
			var notifFfHit = Notifications._resolveActivationEvent("urgent", "cccc", { class: "org.mozilla.firefox" }, "0xaaaa");
			Notifications._armActivation({ desktopEntry: "ardia", rawApp: "Ardia", appName: "Ardia", summary: "Gemini" }, true, "0xbbbb");
			var notifInPlace = Notifications._resolveActivationEvent("windowtitlev2", "bbbb,Gemini Tab", { class: "ardia" }, "0xbbbb");
			var notifInPlaceStopped = notifInPlace?.kind === "inPlace" && Notifications.pendingActivation?.allowFallback === false;
			Notifications._armActivation({ desktopEntry: "ardia", rawApp: "Ardia", appName: "Ardia", summary: "Gemini" }, true, "0xaaaa");
			var notifBgTitle = Notifications._resolveActivationEvent("windowtitlev2", "dddd,Gemini Tab", { class: "ardia" }, "0xaaaa");
			var notifBgTitleSaved = notifBgTitle?.kind === "title" && Notifications.pendingActivation?.titleAddr === "0xdddd";
			var notifNativeDone = Notifications._resolveActivationEvent("activewindowv2", "dddd", { class: "ardia" }, "0xdddd")?.kind === "active"
				&& Notifications.pendingActivation === null;
			var notifActivationOk = notifIgnoreOther
				&& notifUrgentHit?.kind === "focus" && notifUrgentHit?.addr === "0xbbbb"
				&& notifPwaHit?.kind === "focus" && notifPwaHit?.addr === "0xc1c1"
				&& notifFfKey && notifFfHit?.kind === "focus" && notifFfHit?.addr === "0xcccc"
				&& notifInPlaceStopped && notifBgTitleSaved && notifNativeDone;
			// Regression check (HAL-322 / HAL-323 / HAL-350): WhichKey defaults on, Super+/ always toggles KeysPane, hold resets on close.
			var whichKeyDefault = Prefs.values.shortcutHints === true;
			Panels.open("actions");
			Panels.toggle("launcher", "keys");
			var keysOpenedOverPanel = Panels.active === "launcher" && Panels.mode === "keys";
			Panels.whichKeyHeld = true;
			Panels.whichKeyMods = 5;
			Panels.toggle("launcher", "keys");
			var whichKeyReset = Panels.active === "" && !Panels.whichKeyHeld && Panels.whichKeyMods === 0;
			// Regression check (HAL-335): autoPauseMedia defaults off; SUPER+S -> SUPER+A switches to Actions main before closing.
			var autoPauseDefaultOff = Prefs.values.autoPauseMedia === false;
			Panels.toggle("actions", "sound");
			var soundOpened = Panels.active === "actions" && Panels.mode === "sound";
			Panels.toggle("actions");
			var switchedToMain = Panels.active === "actions" && Panels.mode === "";
			Panels.toggle("actions");
			var closedFromMain = Panels.active === "";
			var btErrOk = sampleBtSubView.formatFailure("connect", "JBL") === "Couldn't connect to JBL"
				&& sampleBtSubView.formatFailure("disconnect", "JBL") === "Couldn't disconnect JBL"
				&& sampleBtSubView.formatFailure("pair", "AirPods") === "Couldn't pair with AirPods"
				&& sampleBtSubView.shouldClearError([{ key: "AA", connected: true }], "AA", "connect") === true
				&& sampleBtSubView.shouldClearError([{ key: "AA", connected: false }], "AA", "connect") === false
				&& sampleBtSubView.shouldClearError([{ key: "AA", connected: false }], "AA", "disconnect") === true
				&& sampleBtSubView.shouldClearError([{ key: "AA", connected: true }], "AA", "disconnect") === false;
			// Regression check (HAL-409): Sound pane app/player order stays fixed across play/pause & recency.
			var origPlayerLast = Audio.playerLastActive;
			var origPlayerSeq = Audio.playerSeq;
			sampleSoundSubView.visible = true;
			sampleSoundSubView.selectPlayer("org.mpris.MediaPlayer2.spotify");
			var soundSelectOk = sampleSoundSubView.selectedDbusName === "org.mpris.MediaPlayer2.spotify"
				&& (Audio.playerLastActive["org.mpris.MediaPlayer2.spotify"] ?? 0) > origPlayerSeq
				&& Audio.primaryMprisPlayer === null;
			sampleSoundSubView.visible = false;
			sampleSoundSubView.selectedDbusName = "";
			Audio.playerLastActive = origPlayerLast;
			Audio.playerSeq = origPlayerSeq;
			var stA = AudioModel.sortStreams([
				{ id: 42, name: "sp", properties: { "application.name": "Spotify" } },
				{ id: 90, name: "br", properties: { "application.name": "Ardia" } },
				{ id: 12, name: "br", properties: { "application.name": "Ardia" } },
			]).map(n => n.id);
			var pSp = { dbusName: "org.mpris.MediaPlayer2.spotify", identity: "Spotify", isPlaying: true };
			var pBr = { dbusName: "org.mpris.MediaPlayer2.chromium.instance1", identity: "Ardia", isPlaying: false };
			var plOrder = AudioModel.sortPlayers([pSp, pBr]).map(p => p.dbusName);
			var plPrimary = AudioModel.primaryMprisPlayer([pBr, pSp], { "org.mpris.MediaPlayer2.chromium.instance1": 9 });
			var soundOrderStable = soundSelectOk
				&& stA.join(",") === "12,90,42"
				&& plOrder.join(",") === pBr.dbusName + "," + pSp.dbusName
				&& plPrimary?.dbusName === pSp.dbusName;
			var launcherShellEntries = Keybinds.shellEntries.filter(e => e.category === "Apps & Launcher" || e.category === "System").length;
			// Regression check (HAL-411): VsyncAnim easing, zero-duration snap, stop, and AppsPane defaultRows stability.
			sampleVsyncTarget.progress = 0;
			sampleVsyncAnim.run(1, 0, "easeOutQuint", false);
			var easeMid = sampleVsyncAnim._ease(0.5);
			var snapOk = sampleVsyncTarget.progress === 1 && !sampleVsyncAnim.running;
			sampleVsyncAnim.run(0, 200, "inCubic", false);
			var easeInMid = sampleVsyncAnim._ease(0.5);
			var startedOk = sampleVsyncAnim.running;
			sampleVsyncAnim.stop();
			sampleAppsPane.visible = true;
			var rowsBefore = sampleAppsPane.rows;
			sampleAppsPane.visible = false;
			sampleAppsPane.visible = true;
			var appsRowsCached = rowsBefore === sampleAppsPane.defaultRows && sampleAppsPane.rows === rowsBefore;
			sampleAppsPane.visible = false;
			var vsyncAnimOk = Math.abs(easeMid - 0.96875) < 1e-6 && Math.abs(easeInMid - 0.125) < 1e-6
				&& snapOk && startedOk && !sampleVsyncAnim.running && appsRowsCached;
			// Regression check (HAL-424): NotificationCenter suppresses inner card/drawer height animations while sliding open.
			var ncClosedAnimOff = !sampleNotifCenter.liveAnim;
			Panels.open("notifications");
			var ncOpeningAnimOff = sampleNotifCenter.shown && !sampleNotifCenter.settled && !sampleNotifCenter.liveAnim;
			Panels.close("notifications");
			var notifOpenAnimSuppressed = ncClosedAnimOff && ncOpeningAnimOff && !sampleNotifCenter.liveAnim;
			return JSON.stringify({
				ok: true,
				singletonCount: singletons.length,
				widgetCount: widgetStage.children.length,
				vsyncAnimOk: vsyncAnimOk,
				notifOpenAnimSuppressed: notifOpenAnimSuppressed,
				specialFsOn: specialFsOn,
				specialFsHidden: specialFsHidden,
				specialOverRegularFs: specialOverRegularFs,
				nightSlotSameAcrossMidnight: beforeMid.inNight && afterMid.inNight && beforeMid.key === afterMid.key,
				accelHasEmpty: accelChoices.some(c => c[0] === ""),
				pillLabelWidths: pillLabelWidths,
				wheelScrollStacked: wheelScrollStacked,
				focusSummaryOk: focusSummaryOk,
				focusSummaryDismissOk: focusSummaryDismissOk,
				criticalKept: criticalKept,
				dismissNoToastKeptHistory: dismissNoToastKeptHistory,
				dismissPanelOpenKeptToast: dismissPanelOpenKeptToast,
				dismissVisibleToastRemoved: dismissVisibleToastRemoved,
				screensaverDisabledOk: screensaverDisabledOk,
				focusedNativeSuppressed: focusedNativeSuppressed,
				focusedBrowserAllowed: focusedBrowserAllowed,
				notifActivationOk: notifActivationOk,
				whichKeyDefault: whichKeyDefault,
				keysOpenedOverPanel: keysOpenedOverPanel,
				whichKeyReset: whichKeyReset,
				autoPauseDefaultOff: autoPauseDefaultOff,
				actionsToggleSwitchOk: soundOpened && switchedToMain && closedFromMain,
				btErrOk: btErrOk,
				soundOrderStable: soundOrderStable,
				launcherShellEntries: launcherShellEntries,
				notifActionsModel: sampleNotifCard.actionList.length,
				notifActionsArray: sampleArrayNotifCard.actionList.length,
				themeBgMain: String(Theme.bgMain),
				themeTextMain: String(Theme.textMain),
				specialsCount: Prefs.specials.length,
				btStatus: System.btStatus,
				wifiStatus: System.wifiStatus,
				commandsLibexec: Commands.libexec,
				settingsError: Settings.lastError,
				uiChoicesKeys: Object.keys(Settings.uiChoices || {}).length,
			});
		}

		function refreshSettings(): string {
			Settings.refresh();
			return JSON.stringify({ ok: true });
		}

		function lockHudStatus(): string {
			return JSON.stringify({
				hasAgents: sampleLockStatusHud.hasAgents,
				agentsTinted: sampleLockStatusHud.agentsTinted,
				agentsPulsing: sampleLockStatusHud.agentsPulsing,
				agentsTone: sampleLockStatusHud.agentsTone,
				agentsLabel: sampleLockStatusHud.agentsInfo?.label ?? "",
				visible: sampleLockStatusHud.visible,
				modesWorking: Modes.agentsWorking,
				modesNeedsYou: Modes.agentsNeedsYou,
				modesDone: Modes.agentsDone,
			});
		}

		function testReentrantRunner(): string {
			reentrantRunner.runs = 0;
			reentrantRunner.settledCount = 0;
			reentrantRunner.run(["true"], {
				done: () => {
					reentrantRunner.runs++;
					reentrantRunner.run(["true"], { done: () => { reentrantRunner.runs++; } });
				},
			});
			return JSON.stringify({ ok: true });
		}

		function reentrantRunnerStatus(): string {
			return JSON.stringify({
				runs: reentrantRunner.runs,
				settledCount: reentrantRunner.settledCount,
				busy: reentrantRunner.busy,
			});
		}

		function runBehavioral(): string {
			// 1. Real wheel over nested WheelSteps must hit WheelSteps without scrolling Flickable.
			innerWheelSteps.hits = 0;
			wheelFlick.contentY = 0;
			sampleWheelScroll.byPointer = false;
			uiEvents.mouseWheel(wheelFlick, 150, 40, 0, -120);
			var sliderHits = innerWheelSteps.hits;
			var sliderStoleScroll = sampleWheelScroll.byPointer;

			// 2. Real wheel over a normal row must hit WheelScroll and start scrolling Flickable.
			uiEvents.mouseWheel(wheelFlick, 150, 150, 0, -120);
			var rowInnerHits = innerWheelSteps.hits;
			var rowHitWheelScroll = sampleWheelScroll.byPointer;

			// 3. Real pointer click on second iconless PillBar item emits picked("b").
			samplePillBar.pickedKey = "";
			uiEvents.mouseClick(samplePillBar, 180, samplePillBar.height / 2);

			// 4. Real keyboard navigation (Down, K, J, Return) on SelectList.
			behaviorWindow.requestActivate();
			sampleSelectList.currentIndex = 0;
			sampleSelectList.lastActivated = -1;
			sampleSelectList.forceActiveFocus();
			uiEvents.keyClick(Qt.Key_Down);
			var idxDown = sampleSelectList.currentIndex;
			uiEvents.keyClick(Qt.Key_K);
			var idxK = sampleSelectList.currentIndex;
			uiEvents.keyClick(Qt.Key_J);
			uiEvents.keyClick(Qt.Key_Return);
			var activatedIdx = sampleSelectList.lastActivated;

			// 5. Regression check (HAL-317): crossing overflow threshold with wrapping rows bound
			// to SelectList.rowWidth must toggle ThinScrollBar without triggering a visible binding loop.
			var longModel = [];
			for (var n = 0; n < 20; n++)
				longModel.push("Overflow row " + n + " with enough text to wrap at 230px width");
			sampleSelectList.model = longModel;
			sampleSelectList.forceLayout();
			sampleSelectList.model = ["one", "two", "three"];
			sampleSelectList.forceLayout();

			// 6. Regression check (HAL-358): DeviceList long connected row elides SSID so trailing icons never overflow.
			function findItems(node, pred, out) {
				if (!node)
					return;
				if (pred(node))
					out.push(node);
				for (var i = 0; i < (node.children?.length ?? 0); i++)
					findItems(node.children[i], pred, out);
			}
			var devViews = [];
			findItems(sampleDeviceList, n => n.rowWidth !== undefined, devViews);
			if (devViews[0])
				devViews[0].forceLayout();
			var texts = [];
			findItems(sampleDeviceList, n => typeof n.text === "string" && n.truncated !== undefined, texts);
			var longText = texts.find(t => t.text === "Orange_Swiatlowod_C0C0_Extra_Long_SSID");
			var shortText = texts.find(t => t.text === "Home");
			var leafItems = [];
			findItems(sampleDeviceList, n => n.visible && (n.children?.length ?? 0) === 0 && n.width > 0, leafItems);
			var devRowFits = leafItems.length > 0 && leafItems.every(n => n.mapToItem(sampleDeviceList, n.width, 0).x <= sampleDeviceList.width + 1);
			var devLongTruncated = !!(longText && longText.truncated);
			var devShortNotTruncated = !!(shortText && !shortText.truncated && shortText.width > 0);

			// 7. Regression check (HAL-412): tinting LineIcon across hover colors updates ShaderEffect
			// uniform without changing Image.source or dropping Image.status out of Ready.
			var lineImg = null, lineEff = null;
			for (var li = 0; li < sampleLineIcon.children.length; li++) {
				var ch = sampleLineIcon.children[li];
				if (ch.hasOwnProperty("source") && ch.hasOwnProperty("status") && ch.hasOwnProperty("retainWhileLoading"))
					lineImg = ch;
				else if (ch.hasOwnProperty("tint") && ch.hasOwnProperty("fragmentShader"))
					lineEff = ch;
			}
			var lineIconTintStable = false;
			if (lineImg && lineEff) {
				for (var tw = 0; tw < 20 && lineImg.status !== Image.Ready; tw++)
					uiEvents.wait(10);
				var origSrc = String(lineImg.source);
				var steps = [Theme.textDim, Theme.textMain, Theme.textStrong, Qt.rgba(0.6, 0.7, 0.9, 0.5)];
				lineIconTintStable = origSrc.startsWith("data:image/svg+xml") && lineImg.status === Image.Ready;
				for (var si = 0; si < steps.length && lineIconTintStable; si++) {
					sampleLineIcon.color = steps[si];
					if (String(lineImg.source) !== origSrc || lineImg.status !== Image.Ready || !Qt.colorEqual(lineEff.tint, steps[si]))
						lineIconTintStable = false;
				}
			}

			return JSON.stringify({
				sliderHits: sliderHits,
				sliderStoleScroll: sliderStoleScroll,
				rowInnerHits: rowInnerHits,
				rowHitWheelScroll: rowHitWheelScroll,
				pickedKey: samplePillBar.pickedKey,
				idxDown: idxDown,
				idxK: idxK,
				activatedIndex: activatedIdx,
				devRowFits: devRowFits,
				devLongTruncated: devLongTruncated,
				devShortNotTruncated: devShortNotTruncated,
				lineIconTintStable: lineIconTintStable,
			});
		}

		function wheelScrollPosition(): string {
			return JSON.stringify({ contentY: Math.round(wheelFlick.contentY) });
		}

		function settingsStatus(): string {
			var quickRows = Settings.quickAppEntries.filter(e => e.kind === "shortcut" && !e.readOnly);
			// Regression check (HAL-356): pruned Appearance/Desktop bloat, multi-monitor tabs, and unified inline sliders.
			var appearanceIds = Settings.pageEntries("appearance").map(e => e.id);
			var desktopIds = Settings.pageEntries("desktop").map(e => e.id);
			var advancedIds = Settings.pageEntries("advanced").map(e => e.id);
			var prunedOk = !appearanceIds.includes("ui:colors.accent_blue")
				&& !appearanceIds.includes("ui:colors.accent_purple")
				&& !appearanceIds.includes("ui:theme.gtk")
				&& !appearanceIds.includes("ui:theme.icon")
				&& !appearanceIds.includes("ui:font.ui")
				&& !desktopIds.includes("debug:mode")
				&& advancedIds.includes("ui:colors.accent_blue")
				&& advancedIds.includes("debug:mode");
			var origMons = Settings.allMonitors;
			Settings.allMonitors = [
				{ name: "eDP-1", make: "BOE", model: "Panel", description: "Laptop", width: 1920, height: 1080, refreshRate: 60, x: 0, y: 0, scale: 1, transform: 0, disabled: false, availableModes: ["1920x1080@60.00Hz"] },
				{ name: "DP-1", make: "LG", model: "UltraFine", description: "Desk", width: 3840, height: 2160, refreshRate: 60, x: 1920, y: 0, scale: 1.5, transform: 0, disabled: false, availableModes: ["3840x2160@60.00Hz"] }
			];
			sampleSettingsPane.visible = true;
			sampleSettingsPane.section = "displays";
			sampleSettingsPane.query = "";
			sampleSettingsPane.mode = "browse";
			sampleSettingsPane.selectedMonitor = "";
			var multiTabsVisible = sampleSettingsPane.showMonitorTabs && Settings.monitorTabs.length === 2;
			var scaleEntry = Settings.displayEntries.find(e => e.id === "display:eDP-1:scale");
			var hasBothScales = Settings.displayEntries.filter(e => e.label === "Scale").length === 2;
			sampleSettingsPane.enter(scaleEntry);
			var sliderInlineOk = sampleSettingsPane.mode === "type" && sampleSettingsPane.editing?.id === "display:eDP-1:scale";
			sampleSettingsPane.leave();
			sampleSettingsPane.cycleMonitor(1);
			var cycledToDp1 = sampleSettingsPane.activeMonitorName === "DP-1";
			Settings.allMonitors = [Settings.allMonitors[0]];
			var singleTabsHidden = !sampleSettingsPane.showMonitorTabs
				&& !Settings.displayEntries.some(e => e.id === "display:eDP-1:enabled");
			// Regression check (HAL-365): browse-first (/ to search, bare HJKL) on Settings/Keys/Clipboard; Apps stays type-to-search.
			sampleSettingsPane.visible = true;
			sampleSettingsPane.query = "";
			sampleSettingsPane.opened({});
			var settingsBrowseInit = !sampleSettingsPane.editable && sampleSettingsPane.searchable && sampleSettingsPane.grid
				&& sampleSettingsPane.hints.some(h => h[0] === "/" && h[1] === "Search");
			sampleSettingsPane.enterSearch();
			var settingsSearchOn = sampleSettingsPane.searchMode && sampleSettingsPane.editable && !sampleSettingsPane.grid
				&& sampleSettingsPane.hints.some(h => h[0] === "Esc" && h[1] === "Browse");
			var settingsEscExitsSearch = sampleSettingsPane.back() && !sampleSettingsPane.searchMode && !sampleSettingsPane.editable;
			var settingsSecondEscCloses = !sampleSettingsPane.back();
			var sliderStepCaptured = false;
			if (scaleEntry) {
				sampleSettingsPane.enter(scaleEntry);
				sliderStepCaptured = sampleSettingsPane.captureKey({ key: Qt.Key_L, modifiers: 0, text: "l", isAutoRepeat: false })
					&& sampleSettingsPane.hints.some(h => h[0] === "HJKL");
				sampleSettingsPane.leave();
			}
			var shellFont = Settings.entries.find(e => e.id === "ui:font.family");
			var monoFont = Settings.entries.find(e => e.id === "ui:font.mono");
			var appFont = Settings.entries.find(e => e.id === "ui:font.ui");
			var fontChooseOk = false;
			if (shellFont) {
				sampleSettingsPane.enter(shellFont);
				fontChooseOk = sampleSettingsPane.mode === "choose" && sampleSettingsPane.editing?.id === "ui:font.family";
				sampleSettingsPane.leave();
			}
			var fontPickersOk = Settings.uiChoicesLoaded
				&& shellFont?.kind === "enum" && (shellFont?.choices?.length ?? 0) > 0
				&& monoFont?.kind === "enum" && (monoFont?.choices?.length ?? 0) > 0
				&& appFont?.kind === "enum" && (appFont?.choices?.length ?? 0) > 0
				&& fontChooseOk;
			sampleSettingsPane.visible = false;

			sampleKeysPane.visible = true;
			sampleKeysPane.query = "";
			sampleKeysPane.opened({});
			var keysBrowseInit = !sampleKeysPane.editable && sampleKeysPane.searchable;
			sampleKeysPane.enterSearch();
			var keysSearchToggle = sampleKeysPane.editable && sampleKeysPane.back() && !sampleKeysPane.editable && !sampleKeysPane.back();
			sampleKeysPane.visible = false;

			sampleClipboardPane.visible = true;
			sampleClipboardPane.loaded = true;
			sampleClipboardPane.entries = [
				{ id: "1", preview: "hello world" },
				{ id: "8033", preview: "[[ binary data 12 KiB png 100x100 ]]" }
			];
			sampleClipboardPane.snippets = { "1": { text: "hello world", lines: 1, chars: 11 }, "8033": { image: false } };
			sampleClipboardPane.searchMode = false;
			sampleClipboardPane.expanded = false;
			var clipImgGuardOk = sampleClipboardPane.imageInfo("[[ binary data 12 KiB png 100x100 ]]") !== null
				&& sampleClipboardPane.imageInfo("copied: binary data 12 KiB png 100x100") === null;
			var clipBrowseInit = !sampleClipboardPane.editable && sampleClipboardPane.searchable && sampleClipboardPane.grid;
			sampleClipboardPane.stepColumn(1, false);
			var clipExpandToggle = sampleClipboardPane.expanded && !sampleClipboardPane.searchable;
			sampleClipboardPane.stepColumn(-1, false);
			var clipCollapseOk = !sampleClipboardPane.expanded && sampleClipboardPane.searchable;
			sampleClipboardPane.enterSearch();
			var clipSearchToggle = sampleClipboardPane.editable && !sampleClipboardPane.grid && sampleClipboardPane.back() && !sampleClipboardPane.editable;
			var thumbDirBefore = sampleClipboardPane.thumbDir;
			sampleClipboardPane.closed();
			var clipEpochBumped = sampleClipboardPane.thumbDir !== thumbDirBefore && !sampleClipboardPane.decodedImageOk;
			sampleClipboardPane.entries = [];
			sampleClipboardPane.visible = false;

			var appsTypeToSearch = sampleAppsPane.editable && sampleAppsPane.searchable;

			Settings.allMonitors = origMons;
			return JSON.stringify({
				ok: true,
				lastError: Settings.lastError,
				uiChoicesKeys: Object.keys(Settings.uiChoices || {}).length,
				uiValuesKeys: Object.keys(Settings.uiValues || {}).length,
				themeBgMain: String(Theme.bgMain),
				appsPageLabel: Settings.page("apps")?.label ?? "",
				quickAppsPageLabel: Settings.page("quickapps")?.label ?? "",
				quickRowCount: quickRows.length,
				quickRowHintsOk: quickRows.every(e => e.desc.includes("Enter rebind") && e.desc.includes("Del×2 remove") && !e.desc.includes("←→")),
				prunedOk: prunedOk,
				multiTabsVisible: multiTabsVisible && hasBothScales,
				sliderInlineOk: sliderInlineOk,
				cycledToDp1: cycledToDp1,
				singleTabsHidden: singleTabsHidden,
				browseNavOk: settingsBrowseInit && settingsSearchOn && settingsEscExitsSearch && settingsSecondEscCloses
					&& sliderStepCaptured && keysBrowseInit && keysSearchToggle
					&& clipImgGuardOk && clipEpochBumped && clipBrowseInit && clipExpandToggle && clipCollapseOk && clipSearchToggle && appsTypeToSearch,
				fontPickersOk: fontPickersOk,
			});
		}
	}
}
