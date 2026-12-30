import Quickshell
import Quickshell.Io
import QtQuick
import QtTest
import "widgets"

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
		height: 520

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
		LineIcon { name: "terminal" }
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
		CornerClock {}
		LockStatusHud {}
		Confirm { armed: "test" }
	}

	IpcHandler {
		target: "test"

		function probe(): string {
			var singletons = [
				Theme, Prefs, Panels, Hypr, Audio, Battery, Brightness,
				Modes, Notifications, Settings, Commands, Keybinds, System, Weather
			];
			// Regression check (HAL-277): fullscreenOn follows the visible special workspace.
			var scr = Quickshell.screens[0] ?? null;
			var monName = scr?.name ?? "";
			var origActive = Hypr.activeSpecials;
			var origFs = Hypr.specialFullscreen;
			Hypr.activeSpecials = { [monName]: "special:terminal" };
			Hypr.specialFullscreen = { "terminal": true };
			var specialFsOn = Hypr.fullscreenOn(scr);
			Hypr.activeSpecials = { [monName]: "" };
			var specialFsHidden = Hypr.fullscreenOn(scr);
			Hypr.activeSpecials = origActive;
			Hypr.specialFullscreen = origFs;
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
			);
			// Regression check (HAL-322 / HAL-323): WhichKey toggle + modifier reset and deduplicated shellEntries.
			var whichKeyDefault = Prefs.values.shortcutHints === true;
			Panels.open("launcher", "settings");
			Panels.toggleWhichKey();
			var whichKeyHidden = Panels.whichKeyOverride === -1;
			Panels.toggleWhichKey();
			var whichKeyPinned = Panels.whichKeyOverride === 1;
			Panels.whichKeyHeld = true;
			Panels.whichKeyMods = 5;
			Panels.close();
			var whichKeyReset = Panels.whichKeyOverride === 0 && !Panels.whichKeyHeld && Panels.whichKeyMods === 0;
			// Regression check (HAL-335): autoPauseMedia defaults off; SUPER+S -> SUPER+A switches to Actions main before closing.
			var autoPauseDefaultOff = Prefs.values.autoPauseMedia === false;
			Panels.toggle("actions", "sound");
			var soundOpened = Panels.active === "actions" && Panels.mode === "sound";
			Panels.toggle("actions");
			var switchedToMain = Panels.active === "actions" && Panels.mode === "";
			Panels.toggle("actions");
			var closedFromMain = Panels.active === "";
			var launcherShellEntries = Keybinds.shellEntries.filter(e => e.category === "Apps & Launcher").length;
			return JSON.stringify({
				ok: true,
				singletonCount: singletons.length,
				widgetCount: widgetStage.children.length,
				specialFsOn: specialFsOn,
				specialFsHidden: specialFsHidden,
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
				whichKeyDefault: whichKeyDefault,
				whichKeyHidden: whichKeyHidden,
				whichKeyPinned: whichKeyPinned,
				whichKeyReset: whichKeyReset,
				autoPauseDefaultOff: autoPauseDefaultOff,
				actionsToggleSwitchOk: soundOpened && switchedToMain && closedFromMain,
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

			return JSON.stringify({
				sliderHits: sliderHits,
				sliderStoleScroll: sliderStoleScroll,
				rowInnerHits: rowInnerHits,
				rowHitWheelScroll: rowHitWheelScroll,
				pickedKey: samplePillBar.pickedKey,
				idxDown: idxDown,
				idxK: idxK,
				activatedIndex: activatedIdx,
			});
		}

		function wheelScrollPosition(): string {
			return JSON.stringify({ contentY: Math.round(wheelFlick.contentY) });
		}

		function settingsStatus(): string {
			var quickRows = Settings.quickAppEntries.filter(e => e.kind === "shortcut" && !e.readOnly);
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
			});
		}
	}
}
