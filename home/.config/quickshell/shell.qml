import Quickshell
import Quickshell.Wayland
import QtQuick
import "views"
import "views/launcher"
import "widgets"

// Windows created later stack above earlier ones on the same layer.
ShellRoot {
	// In-process hot-reload destroys an active WlSessionLock without unlocking, stranding
	// Hyprland in a dead session lock; explicit reloads restart quickshell.service instead.
	settings.watchFiles: false

	WallpaperView {}

	Variants {
		model: Quickshell.screens
		Bar {}
	}

	// 1x1 unblurred compositor dim_around scrim: Hyprland fades it smoothly via fadeLayersIn/Out
	// below Overlay panels (order=1) and Bar (order=0), and lifts it while adjusting brightness.
	// Stagger map by 1 frame so EGL surface creation avoids panel 1x1 -> full resize on Frame 0.
	PanelWindow {
		id: scrimWindow

		readonly property bool active: !Panels.locked && !Brightness.adjusting
			&& Panels.active !== "" && Panels.active !== "look"
		property bool mapped: false
		onActiveChanged: { if (active) scrimDelay.restart(); else { scrimDelay.stop(); mapped = false; } }
		Timer { id: scrimDelay; interval: 16; onTriggered: scrimWindow.mapped = scrimWindow.active }

		visible: mapped
		screen: Panels.screen
		onVisibleChanged: {
			if (visible)
				screen = Panels.screen;
		}
		WlrLayershell.layer: Hypr.fullscreenOn(Panels.screen) ? WlrLayer.Overlay : WlrLayer.Top
		WlrLayershell.namespace: "quickshell-scrim"
		WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
		color: "transparent"
		exclusionMode: ExclusionMode.Ignore
		exclusiveZone: 0
		implicitWidth: 1
		implicitHeight: 1
		mask: Region {}
	}

	// The drawers under the bar (Actions, Notifications, Weather, Agents) in one right-edge window.
	StandbyWindow {
		id: drawerWindow

		readonly property bool shown: Panels.drawers.includes(Panels.active)
		readonly property real level: Math.max(actions.progress, notifications.progress, weather.progress, agents.progress)
		readonly property int activeCardWidth: (Panels.active === "weather" || weather.visible)
			? Math.min(576, fullWidth - 32) : Theme.drawerWidth

		open: !Panels.locked && (shown || level > 0)
		onBackdropPressed: Panels.close()
		WlrLayershell.keyboardFocus: shown ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
		WlrLayershell.namespace: "quickshell-panel"
		anchors { top: true; right: true; bottom: true; left: false }
		surfaceWidth: Math.min(fullWidth, activeCardWidth + Theme.panelMargin + 40)
		onShownChanged: {
			if (shown)
				screen = Panels.screen;
		}
		Connections {
			target: Panels
			function onOpened() {
				if (drawerWindow.shown)
					drawerWindow.screen = Panels.screen;
			}
			function onDismissRequested() {
				if (drawerWindow.shown)
					Panels.close();
			}
		}

		Item {
			anchors.fill: parent

			ActionsDrawer { id: actions }
			NotificationCenter { id: notifications }
			WeatherView { id: weather }
			AgentsView { id: agents }
		}
	}

	Launcher { id: launcher }

	LookView { id: look }

	PowerView { id: power }

	RecordOverlay { id: record }

	NotificationToasts {}

	Osd {}

	WhichKey {
		readonly property var panelSources: ({
			launcher: launcher, actions: actions, notifications: notifications,
			weather: weather, look: look, power: power
		})
		readonly property var activeSource: record.active ? record : (panelSources[Panels.active] ?? null)
		panelHints: activeSource ? activeSource.hints : []
		panelTitle: activeSource ? activeSource.hintsTitle : ""
		panelBottomOffset: activeSource ? activeSource.hintBottomOffset : 0
		// Fixed click-through envelope avoids mid-session Wayland resizeEvent stalls
		// (blockedForSync ~14ms x2) when WhichKey swaps between panels or dismisses.
		implicitWidth: Math.min(screen?.width ?? 800, 760)
		implicitHeight: Math.min(screen?.height ?? 640, 640)
	}

	LockScreen {}

	HalIpc {}

	// Stops with the main thread, and systemd then restarts the shell (WatchdogSec=45).
	Timer {
		interval: 10000
		running: Quickshell.env("HAL_SANDBOX") !== "1"
		repeat: true
		onTriggered: Quickshell.execDetached(["systemd-notify", "WATCHDOG=1"])
	}
}
