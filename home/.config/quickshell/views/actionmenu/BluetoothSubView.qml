import "../.."
import "."
import Quickshell.Bluetooth
import QtQuick

SubViewPage {
	id: root

	property bool panelOpen: false
	readonly property var btAdapter: System.btAdapter
	readonly property bool radioOn: System.btEnabled
	readonly property bool scanning: btAdapter?.discovering ?? false
	// Scan only while the Bluetooth subview is actually visible (never on Sound or other pages).
	readonly property bool looking: radioOn && visible
	// The device the name form is open for.
	property var renaming: null
	property bool pendingSawActive: false
	property string errorKey: ""
	property string errorKind: ""

	function formatFailure(kind: string, name: string): string {
		var label = (name || "").trim();
		if (kind === "pair")
			return label ? "Couldn't pair with " + label : "Pairing failed";
		if (kind === "disconnect")
			return label ? "Couldn't disconnect " + label : "Couldn't disconnect";
		return label ? "Couldn't connect to " + label : "Couldn't connect";
	}

	function shouldClearError(list: var, key: string, kind: string): bool {
		if (key === "")
			return false;
		var target = (list || []).find(i => i.key === key);
		if (!target)
			return true;
		return kind === "disconnect" ? !target.connected : target.connected;
	}

	function clearError(): void {
		failGrace.stop();
		errorKey = "";
		errorKind = "";
		devices.errorMessage = "";
	}

	// BlueZ briefly drops out of Connecting during A2DP/HFP profile handshakes; wait before surfacing failure.
	Timer {
		id: failGrace
		interval: 600
		property string key: ""
		property string kind: ""
		property string name: ""
		onTriggered: {
			if (root.shouldClearError(root.items, key, kind))
				return;
			if (kind === "pair" && root.btAdapter)
				root.btAdapter.pairable = false;
			root.pendingSawActive = false;
			devices.clearPending();
			root.errorKey = key;
			root.errorKind = kind;
			devices.errorMessage = root.formatFailure(kind, name);
		}
	}

	title: "Bluetooth"
	subtitle: radioOn && scanning ? "Scanning…" : ""
	enabledState: radioOn
	isScanning: scanning
	toggleKey: "B"
	fillHeight: true
	minHeight: 260
	maxHeight: 620
	onToggleRequested: System.toggleBt()

	// Paired devices first, connected on top, then nearby ones with a name of their own.
	// Populated while the drawer is open so switching to Bluetooth needs no delegate build.
	readonly property var items: {
		if (!visible && !panelOpen)
			return [];
		var paired = [];
		var nearby = [];
		for (const d of root.btAdapter?.devices?.values ?? []) {
			var isPaired = d.paired || d.connected;
			if (!isPaired && !d.deviceName)
				continue;
			var pct = System.btBattery(d);
			(isPaired ? paired : nearby).push({
				key: d.address,
				name: System.btName(d),
				device: d,
				icon: root.deviceIcon(d),
				connected: d.connected,
				saved: isPaired,
				state: d.state,
				pairing: d.pairing,
				detail: isPaired ? "" : "Ready to pair",
				dim: !isPaired,
				battery: pct >= 0 ? pct / 100 : -1
			});
		}
		paired.sort((a, b) => a.connected !== b.connected ? (a.connected ? -1 : 1) : a.name.localeCompare(b.name));
		nearby.sort((a, b) => a.name.localeCompare(b.name));
		return paired.concat(nearby);
	}

	// The action under way is over once the device is where it was headed, or fails back to Disconnected.
	onItemsChanged: {
		if (devices.errorMessage !== "" && shouldClearError(items, errorKey, errorKind))
			clearError();
		if (failGrace.running && shouldClearError(items, failGrace.key, failGrace.kind))
			failGrace.stop();
		if (devices.pendingKey === "")
			return;
		var target = items.find(i => i.key === devices.pendingKey);
		if (!target
			|| (devices.pendingKind === "pair" && target.saved)
			|| (devices.pendingKind === "connect" && target.connected)
			|| (devices.pendingKind === "disconnect" && !target.connected)) {
			if (devices.pendingKind === "pair" && btAdapter)
				btAdapter.pairable = false;
			pendingSawActive = false;
			clearError();
			devices.clearPending();
			return;
		}
		var active = target.pairing
			|| target.state === BluetoothDeviceState.Connecting
			|| target.state === BluetoothDeviceState.Disconnecting;
		if (active) {
			pendingSawActive = true;
			failGrace.stop();
		} else if (pendingSawActive && !failGrace.running) {
			failGrace.key = devices.pendingKey;
			failGrace.kind = devices.pendingKind;
			failGrace.name = target.name;
			failGrace.restart();
		}
	}

	readonly property var iconRules: [
		{ icon: "headphones", bluez: /head/, name: /airpods|px8|headphone|buds/ },
		{ icon: "speaker", bluez: /audio/, name: /charge|speaker|sound|jbl/ },
		{ icon: "mouse", bluez: /mouse/, name: /mouse/ },
		{ icon: "keyboard", bluez: /keyboard/, name: /keyboard/ },
		{ icon: "smartphone", bluez: /phone/, name: /phone/ },
		{ icon: "gamepad-2", bluez: /gamepad/, name: /controller/ }
	]

	function deviceIcon(d): string {
		var bluez = (d.icon || "").toLowerCase();
		var name = (d.name || d.deviceName || "").toLowerCase();
		return iconRules.find(r => r.bluez.test(bluez) || r.name.test(name))?.icon ?? "bluetooth";
	}

	function openRename(item): void {
		renaming = item;
		nameField.text = System.btName(item.device);
		nameField.selectAll();
		nameField.focusInput();
	}

	function closeRename(): void {
		renaming = null;
		devices.focusList();
	}

	// An empty one gives the device's own name back (BlueZ's alias).
	function saveRename(): void {
		renaming.device.name = nameField.text.trim();
		closeRename();
	}

	onLookingChanged: {
		if (btAdapter)
			btAdapter.discovering = looking;
	}
	onVisibleChanged: {
		if (visible) {
			clearError();
			devices.resetSelection();
		} else {
			if (renaming !== null)
				closeRename();
			if (btAdapter && devices.pendingKind !== "pair")
				btAdapter.pairable = false;
			clearError();
			devices.clearPending();
		}
	}
	Component.onDestruction: {
		if (btAdapter) {
			if (looking)
				btAdapter.discovering = false;
			btAdapter.pairable = false;
		}
	}

	DeviceList {
		id: devices
		title: root.title
		offIcon: "bluetooth-off"
		emptyText: "No devices in range"
		radioKey: Qt.Key_B
		radioOn: root.radioOn
		scanning: root.scanning
		items: root.items
		showError: root.renaming === null
		direct: root.direct
		extraAction: ({
			icon: "pencil",
			key: Qt.Key_R,
			canShow: item => item.saved,
			run: item => root.openRename(item),
		})
		onRadioToggled: System.toggleBt()
		onBackRequested: root.backRequested()
		onActivated: item => {
			root.pendingSawActive = false;
			if (item.saved) {
				startPending(item.key, "connect", "Connecting…");
				item.device.connect();
			} else {
				startPending(item.key, "pair", "Pairing… confirm on device");
				if (root.btAdapter)
					root.btAdapter.pairable = true;
				item.device.pair();
			}
		}
		onDisconnectRequested: item => {
			root.pendingSawActive = false;
			startPending(item.key, "disconnect", "Disconnecting…");
			item.device.disconnect();
		}
		onForgetConfirmed: item => item.device.forget()
	}

	FormCard {
		id: nameCard
		visible: root.renaming !== null
		title: "New name for “" + (root.renaming?.name ?? "") + "”"
		acceptText: "Save"
		onAccepted: root.saveRename()
		onCancelled: root.closeRename()

		FormField {
			id: nameField
			onAccepted: root.saveRename()
		}
	}
}
