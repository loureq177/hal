import Quickshell
import Quickshell.Io
import QtQuick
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

	// Offscreen widget mount verifying QML imports, Theme tokens, and property bindings.
	Item {
		id: widgetStage
		width: 480
		height: 360

		ListModel {
			id: sampleActions
			ListElement { identifier: "open"; text: "Open" }
		}

		StyledText { text: "Runtime smoke" }
		LineIcon { name: "terminal" }
		AppIcon { lineIcon: "terminal" }
		HotkeyHint { key: "K" }
		TextButton { text: "Apply"; icon: "check"; key: "A" }
		IconButton { icon: "x" }
		PillBar {
			id: samplePillBar
			width: 240
			model: [{ key: "a", label: "Auto" }, { key: "b", label: "Cloudflare" }]
		}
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
		SelectList {
			id: sampleSelectList
			width: 240
			height: 120
			model: ["one", "two"]
		}
		NotificationCard {
			id: sampleNotifCard
			width: 320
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
			width: 320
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

		function settingsStatus(): string {
			return JSON.stringify({
				ok: true,
				lastError: Settings.lastError,
				uiChoicesKeys: Object.keys(Settings.uiChoices || {}).length,
				uiValuesKeys: Object.keys(Settings.uiValues || {}).length,
				themeBgMain: String(Theme.bgMain),
			});
		}
	}
}
