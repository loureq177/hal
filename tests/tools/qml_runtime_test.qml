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
		PillBar { model: [{ key: "a", label: "A" }] }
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
			width: 240
			height: 120
			model: ["one", "two"]
		}
		NotificationCard {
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
			return JSON.stringify({
				ok: true,
				singletonCount: singletons.length,
				widgetCount: widgetStage.children.length,
				specialFsOn: specialFsOn,
				specialFsHidden: specialFsHidden,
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
