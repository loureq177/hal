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

	// The drawers under the bar (Actions, Notifications, Weather) in one standby window.
	StandbyWindow {
		id: drawerWindow

		readonly property bool shown: Panels.drawers.includes(Panels.active)
		readonly property real level: Math.max(actions.progress, notifications.progress, weather.progress, agents.progress)

		open: !Panels.locked && (shown || level > 0)
		backdropOpacity: level
		backdropEnabled: shown
		onBackdropPressed: Panels.close()
		WlrLayershell.keyboardFocus: shown ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
		WlrLayershell.namespace: "quickshell"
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
		}

		Item {
			width: drawerWindow.fullWidth
			height: drawerWindow.fullHeight

			ActionsDrawer { id: actions; hostReady: drawerWindow.surfaceReady }
			NotificationCenter { id: notifications; hostReady: drawerWindow.surfaceReady }
			WeatherView { id: weather; hostReady: drawerWindow.surfaceReady }
			AgentsView { id: agents; hostReady: drawerWindow.surfaceReady }
		}
	}

	Launcher { id: launcher }

	LookView { id: look }

	PowerView { id: power }

	RecordOverlay { id: record }

	NotificationToasts {}

	Osd {}

	WhichKey {
		readonly property var activeSource: record.active ? record
			: Panels.active === "launcher" ? launcher
			: Panels.active === "actions" ? actions
			: Panels.active === "notifications" ? notifications
			: Panels.active === "weather" ? weather
			: Panels.active === "look" ? look
			: Panels.active === "power" ? power
			: null
		panelHints: activeSource ? activeSource.hints : []
		panelTitle: activeSource ? activeSource.hintsTitle : ""
	}

	LockScreen {}

	HalIpc {}

	// Stops with the main thread, and systemd then restarts the shell (WatchdogSec=30).
	Timer {
		interval: 12000
		running: Quickshell.env("HAL_SANDBOX") !== "1"
		repeat: true
		onTriggered: Quickshell.execDetached(["systemd-notify", "WATCHDOG=1"])
	}
}
