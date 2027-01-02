import Quickshell
import Quickshell.Io
import QtQuick

// Unified JSON IPC bridge (`qs ipc call hal <fn> [args...]`) for the `hal` CLI.
Scope {
	id: root

	function ok(data): string {
		return JSON.stringify({ ok: true, data: data });
	}

	function err(msg): string {
		return JSON.stringify({ ok: false, error: String(msg) });
	}

	function listOk(items, extra): string {
		return ok(Object.assign({ count: items.length }, extra ?? ({}), { items: items }));
	}

	function runOp(ops, key: string, unknownErr: string, snapFn): string {
		if (!Object.keys(ops).includes(key))
			return err(unknownErr);
		var res = ops[key]();
		return snapFn ? (res ? err(res) : ok(snapFn())) : res;
	}

	function parseBool(raw): var {
		var s = String(raw || "").trim().toLowerCase();
		if (s === "on" || s === "true" || s === "1" || s === "yes")
			return true;
		if (s === "off" || s === "false" || s === "0" || s === "no")
			return false;
		return null;
	}

	function applyToggle(raw, current: bool, toggleFn): void {
		var want = parseBool(raw);
		if (want === null || current !== want)
			toggleFn();
	}

	function listModelToArray(model, fn): var {
		if (!model)
			return [];
		if (Array.isArray(model))
			return model.filter(Boolean).map(fn);
		var out = [];
		if (typeof model.count === "number" && typeof model.get === "function") {
			for (var i = 0; i < model.count; i++)
				out.push(fn(model.get(i)));
		}
		return out;
	}

	function findByIdOrText(list, raw, idOf, textOf): var {
		var q = String(raw || "").trim().toLowerCase();
		if (q === "")
			return null;
		return (list || []).find(item => item && (
			String(idOf(item) ?? "").toLowerCase() === q
			|| String(textOf(item) ?? "").toLowerCase().includes(q)
		)) ?? null;
	}

	function parseDeltaOrAbs(raw, current: real, min, max): var {
		var s = String(raw || "").trim();
		var n = parseInt(s, 10);
		if (isNaN(n))
			return null;
		var delta = s.startsWith("+") || s.startsWith("-");
		var lo = min ?? 0;
		var hi = max ?? 100;
		return { value: Math.max(lo, Math.min(hi, delta ? current + n : n)), delta: delta, rawNum: n };
	}

	function requirePref(key: string): string {
		if (!key)
			return "pref key required";
		return key in Prefs.defaults ? "" : "unknown pref key: " + key;
	}

	property bool benchRunning: false
	property var _bench: ({ deltas: [], startMs: 0, firstMs: -1 })
	function _benchReset(mark: bool): void { _bench.deltas = []; _bench.startMs = mark ? Date.now() : 0; _bench.firstMs = -1; }
	function _panelBench(op: string): string {
		var act = String(op || "sample").toLowerCase();
		if (act === "start") { _benchReset(false); benchRunning = true; return ok({ running: true, windowsShown: Panels.windowsShown }); }
		if (act !== "sample" && act !== "stop") return err("unknown panel bench op: " + act);
		var snap = { running: act !== "stop", frames: _bench.deltas.length, deltas: _bench.deltas.slice(), firstFrameMs: _bench.firstMs, windowsShown: Panels.windowsShown };
		_benchReset(false); if (act === "stop") benchRunning = false;
		return ok(snap);
	}
	FrameAnimation {
		running: root.benchRunning
		onTriggered: {
			if (root._bench.startMs > 0 && root._bench.firstMs < 0) root._bench.firstMs = Math.round((Date.now() - root._bench.startMs) * 10) / 10;
			if (frameTime > 0.001) root._bench.deltas.push(Math.round(frameTime * 10000) / 10);
		}
	}

	function panelSnapshot(): var {
		return { active: Panels.active, mode: Panels.mode, locked: Panels.locked, windowsShown: Panels.windowsShown };
	}

	function powerSnapshot(): var {
		return {
			pending: Commands.pendingPowerAction,
			label: Commands.pendingPowerMeta?.pendingLabel ?? "",
			blockers: Commands.sleepBlockers,
			summary: Commands.sleepBlockerSummary
		};
	}

	function lookSnapshot(): var {
		return { theme: Theme.ui?.theme?.name ?? "", wallpaper: Theme.wallpaperPath, wallpaperName: Theme.wallpaperName };
	}

	function audioSnapshot(): var {
		var sinkId = Audio.sink?.id ?? -1;
		var sourceId = Audio.source?.id ?? -1;
		return {
			ready: Audio.ready,
			volume: Audio.volume,
			muted: Audio.muted,
			inputVolume: Audio.inputVolume,
			inputMuted: Audio.inputMuted,
			micInUse: Audio.micInUse,
			mutedForCall: Audio.mutedForCall,
			playing: Audio.playing,
			sinkId: sinkId,
			sourceId: sourceId,
			streams: (Audio.streams || []).filter(Boolean).map(n => ({
				id: n.id,
				title: Audio.streamTitle(n),
				subtitle: Audio.streamSubtitle(n),
				volume: Audio.streamVolume(n),
				muted: !!(n.audio && n.audio.muted),
				playing: Audio.isStreamPlaying(n)
			})),
			players: (Audio.mprisPlayers || []).filter(Boolean).map(p => ({
				dbusName: String(p.dbusName ?? ""),
				identity: String(p.identity ?? ""),
				title: String(p.trackTitle ?? ""),
				artist: String(p.trackArtist ?? ""),
				album: String(p.trackAlbum ?? ""),
				playing: !!p.isPlaying,
				position: Math.round(p.position || 0),
				length: Math.round(p.length || 0),
				canSeek: !!p.canSeek
			})),
			sinks: (Audio.devices(true) || []).map(d => ({ id: d.value, label: d.label, active: d.value === sinkId })),
			sources: (Audio.devices(false) || []).map(d => ({ id: d.value, label: d.label, active: d.value === sourceId }))
		};
	}

	function modesSnapshot(): var {
		return {
			focus: Modes.focus,
			focusLeft: Modes.focusLeft,
			focusUntil: Modes.focusUntil,
			focusGoal: Modes.focusGoal,
			quiet: Modes.quiet,
			focusDim: !!Prefs.values.focusDim,
			focusWallpaper: !!Prefs.values.focusWallpaper,
			focusBlockedApps: String(Prefs.values.focusBlockedApps || ""),
			focusBlockedSites: String(Prefs.values.focusBlockedSites || ""),
			nightLight: Modes.nightLight,
			nightLightKelvin: Modes.nightLightKelvin,
			nightLightStrength: Modes.nightLightStrength,
			nightStart: Modes.nightStart,
			dayStart: Modes.dayStart,
			awake: Modes.awake,
			batteryCare: Modes.batteryCare,
			batteryCareSupported: Modes.batteryCareSupported,
			timerActive: Modes.timerActive,
			timerLeft: Modes.timerLeft,
			timerName: Modes.timerName,
			recording: Modes.recording,
			recordingState: Modes.recordingState,
			dictation: Modes.dictation,
			inCall: Modes.inCall,
			debug: Modes.debug,
			debugErrors: Modes.debugErrors,
			debugWarnings: Modes.debugWarnings,
			sandbox: Modes.sandbox,
			agents: {
				working: Modes.agentsWorking,
				needsYou: Modes.agentsNeedsYou,
				done: Modes.agentsDone,
				total: Modes.agentsCount,
				label: Modes.agentsLabel
			}
		};
	}

	function netSnapshot(): var {
		return {
			online: System.online,
			wifiOn: System.wifiOn,
			wifiUp: System.wifiUp,
			wiredUp: System.wiredUp,
			wifiStatus: System.wifiStatus,
			wifiSignal: System.wifiSignal,
			btEnabled: System.btEnabled,
			btStatus: System.btStatus,
			btConnected: (System.btConnected || []).filter(Boolean).map(d => ({
				name: System.btName(d),
				address: String(d.address ?? ""),
				battery: System.btBattery(d)
			}))
		};
	}

	function prefsSnapshot(): var {
		var out = {};
		for (var k of Object.keys(Prefs.defaults || {}))
			out[k] = Prefs.values[k];
		return out;
	}

	IpcHandler {
		target: "hal"

		function state(): string {
			return root.ok({
				panel: root.panelSnapshot(),
				power: root.powerSnapshot(),
				modes: root.modesSnapshot(),
				audio: root.audioSnapshot(),
				brightness: { available: Brightness.percent >= 0, percent: Brightness.percent },
				battery: {
					present: Battery.present,
					percent: Battery.percent,
					status: Battery.status,
					charging: Battery.charging,
					onBattery: Battery.onBattery,
					critical: Battery.critical,
					low: Battery.low
				},
				system: { memoryPercent: System.memoryPercent, net: root.netSnapshot() },
				notifications: {
					count: Notifications.history.count,
					toastsCount: Notifications.toasts.count,
					heldCount: (Notifications.heldDuringQuiet || []).length
				},
				look: root.lookSnapshot(),
				hypr: { specials: Hypr.specials, activeSpecials: Hypr.activeSpecials },
				weather: { location: Weather.location, current: Weather.current, today: Weather.today }
			});
		}

		function panel(action: string, name: string, mode: string): string {
			var act = String(action || "status").toLowerCase();
			if (act === "status")
				return root.ok(root.panelSnapshot());
			if (act === "bench") return root._panelBench(name);
			if (act === "close") {
				if (root.benchRunning) root._benchReset(true);
				Panels.close(name || undefined);
				return root.ok({ active: Panels.active, mode: Panels.mode });
			}
			if (act === "back")
				return root.ok({ back: Panels.goBack(), active: Panels.active, mode: Panels.mode });
			if (act === "open" || act === "toggle") {
				if (!name)
					return root.err("panel name required");
				if (!Panels.validPanels.includes(name))
					return root.err("unknown panel: " + name + " (expected " + Panels.validPanels.join("|") + ")");
				if (root.benchRunning) root._benchReset(true);
				if (act === "open")
					Panels.open(name, mode || "");
				else
					Panels.toggle(name, mode || "");
				return root.ok({ active: Panels.active, mode: Panels.mode });
			}
			if (act === "lock") {
				Panels.lockScreen(false);
				return root.ok({ locked: true });
			}
			return root.err("unknown panel action: " + act);
		}

		function power(action: string, target: string, opts: string): string {
			var act = String(action || "status").toLowerCase();
			if (act === "status")
				return root.ok(root.powerSnapshot());
			if (act === "cancel")
				return root.ok({ cancelled: Commands.cancelPendingPower(true), pending: Commands.pendingPowerAction });
			if (act === "queue") {
				var targetAct = String(target || "").toLowerCase();
				var lockNow = String(opts || "").toLowerCase() !== "no-lock";
				if (!Commands.queuePower(targetAct, lockNow))
					return root.err("unknown deferrable power action: " + target + " (expected suspend|reboot|poweroff)");
				return root.ok({
					pending: Commands.pendingPowerAction,
					label: Commands.pendingPowerMeta?.pendingLabel ?? "",
					locked: Panels.locked
				});
			}
			return root.err("unknown power action: " + act);
		}

		function mode(domain: string, action: string, value: string): string {
			var dom = String(domain || "status").toLowerCase();
			var act = String(action || "status").toLowerCase();
			if (dom === "status")
				return root.ok(root.modesSnapshot());
			if (dom === "focus" || dom === "dnd") {
				var snap = () => ({ focus: Modes.focus, focusLeft: Modes.focusLeft, focusUntil: Modes.focusUntil, focusGoal: Modes.focusGoal, focusDim: !!Prefs.values.focusDim, focusWallpaper: !!Prefs.values.focusWallpaper, focusBlockedApps: String(Prefs.values.focusBlockedApps || ""), focusBlockedSites: String(Prefs.values.focusBlockedSites || "") });
				var setPref = () => {
					var bv = root.parseBool(value);
					if (bv === null)
						return "expected on/off for focus " + act;
					Prefs.set(act === "dim" ? "focusDim" : "focusWallpaper", bv);
				};
				return root.runOp({
					status: () => null,
					on: () => {
						var raw = String(value || "");
						var tab = raw.indexOf("\t");
						var minStr = tab >= 0 ? raw.slice(0, tab) : raw;
						var goalArg = tab >= 0 ? raw.slice(tab + 1).trim() : undefined;
						var m = parseInt(minStr || "0", 10);
						Modes.focusFor(isNaN(m) || m < 0 ? 0 : m, 0, goalArg);
					},
					off: () => { Modes.focus = false; },
					toggle: () => { if (Modes.focus) Modes.focus = false; else Modes.focusFor(0, 0); },
					goal: () => { Modes.setFocusGoal(value); },
					blocked: () => {
						if (value)
							Modes.notifyFocusBlocked(value);
					},
					dim: setPref, wallpaper: setPref
				}, act, "unknown focus action: " + act, snap);
			}
			if (dom === "nightlight") {
				var nsnap = () => ({ nightLight: Modes.nightLight, kelvin: Modes.nightLightKelvin, strength: Modes.nightLightStrength, nightStart: Modes.nightStart, dayStart: Modes.dayStart });
				var tog = () => { root.applyToggle(act, Modes.nightLight, () => Modes.toggleNightLight()); };
				return root.runOp({
					status: () => null, on: tog, off: tog, toggle: tog,
					kelvin: () => {
						var k = parseInt(value || "", 10);
						if (isNaN(k) || k < 2500 || k > 5500)
							return "kelvin must be 2500..5500";
						Modes.setNightLightKelvin(k);
					},
					schedule: () => {
						var parts = String(value || "").split(",");
						if (parts.length !== 2 || !Modes.setSchedule(parts[0].trim(), parts[1].trim()))
							return "schedule expects HH:MM,HH:MM (24-hour)";
					}
				}, act, "unknown nightlight action: " + act, nsnap);
			}
			if (dom === "record" || dom === "recording") {
				var rsnap = () => ({ recording: Modes.recording, state: Modes.recordingState });
				var src = () => {
					var rv = root.parseBool(value);
					if (rv === null)
						return "expected on/off for record " + act;
					Modes.setRecordSource(act, rv);
				};
				return root.runOp({
					status: () => null,
					start: () => { Modes.startRecording(); },
					stop: () => { Modes.stopRecording(); },
					audio: src, mic: src, cam: src
				}, act, "unknown record action: " + act, rsnap);
			}
			return root.err("unknown mode domain: " + dom);
		}

		function audio(action: string, target: string, value: string): string {
			var act = String(action || "status").toLowerCase();
			var arg = value || target;
			var volOp = () => {
				var raw = String(arg || "").trim();
				var parsed = root.parseDeltaOrAbs(raw, Audio.volume);
				if (!parsed)
					return root.err((raw.startsWith("+") || raw.startsWith("-") ? "invalid volume delta: " : "invalid volume: ") + raw);
				if (parsed.delta) Audio.step(parsed.rawNum); else Audio.setVolume(parsed.value);
				return root.ok({ volume: Audio.volume, muted: Audio.muted });
			};
			var micOp = () => {
				var mv = root.parseDeltaOrAbs(arg, Audio.inputVolume);
				if (!mv)
					return root.err("invalid mic volume");
				Audio.setInputVolume(mv.value);
				return root.ok({ inputVolume: Audio.inputVolume, inputMuted: Audio.inputMuted });
			};
			var streamOp = () => {
				if (String(target || "").trim() === "")
					return root.err("audio stream target required");
				var match = root.findByIdOrText(Audio.streams, target, n => n.id, n => Audio.streamTitle(n));
				if (!match)
					return root.err("audio stream not found: " + target);
				if (act === "stream-focus") {
					Audio.focusStream(match);
					return root.ok({ focused: match.id, title: Audio.streamTitle(match) });
				}
				if (act === "stream-volume") {
					var sv = root.parseDeltaOrAbs(value, Audio.streamVolume(match));
					if (!sv)
						return root.err("invalid stream volume");
					Audio.setStreamVolume(match, sv.value);
				} else {
					root.applyToggle(value, !!(match.audio && match.audio.muted), () => Audio.toggleStreamMute(match));
				}
				return root.ok({ id: match.id, title: Audio.streamTitle(match), volume: Audio.streamVolume(match), muted: !!(match.audio && match.audio.muted) });
			};
			var deviceOp = () => {
				if (String(target || "").trim() === "")
					return root.err(act + " device target required");
				var chosen = root.findByIdOrText(Audio.devices(act === "sink"), target, d => d.value, d => d.label);
				if (!chosen)
					return root.err(act + " device not found: " + target);
				Audio.choose(chosen.value);
				return root.ok({ selected: chosen.value, label: chosen.label });
			};
			return root.runOp({
				status: () => root.ok(root.audioSnapshot()),
				vol: volOp, volume: volOp,
				mute: () => { root.applyToggle(arg, Audio.muted, () => Audio.toggleMute()); return root.ok({ volume: Audio.volume, muted: Audio.muted }); },
				mic: micOp, "mic-volume": micOp,
				"mic-mute": () => { root.applyToggle(arg, Audio.inputMuted, () => Audio.toggleInputMute()); return root.ok({ inputVolume: Audio.inputVolume, inputMuted: Audio.inputMuted }); },
				"call-mute": () => {
					var cm = root.parseBool(arg);
					if (cm === null) Audio.toggleCallMute(); else Audio.setCallMute(cm);
					return root.ok({ mutedForCall: Audio.mutedForCall, inputMuted: Audio.inputMuted });
				},
				"stream-volume": streamOp, "stream-mute": streamOp, "stream-focus": streamOp,
				sink: deviceOp, source: deviceOp,
				media: () => {
					if (String(target || "status").trim().toLowerCase() === "status") {
						var snap = root.audioSnapshot();
						return root.ok({ playing: snap.playing, players: snap.players });
					}
					var res = Audio.mediaControl(target, value);
					return res.error ? root.err(res.error) : root.ok(res.data);
				}
			}, act, "unknown audio action: " + act);
		}

		function brightness(action: string, value: string): string {
			var act = String(action || "status").toLowerCase();
			if (act === "status")
				return root.ok({ available: Brightness.percent >= 0, percent: Brightness.percent });
			if (Brightness.percent < 0)
				return root.err("no backlight device available");
			if (act === "set" || act === "step") {
				var parsed = root.parseDeltaOrAbs(value, Brightness.percent);
				if (!parsed)
					return root.err(act === "set" ? "invalid brightness percent" : "invalid brightness step");
				if (act === "set") Brightness.setPercent(parsed.value); else Brightness.step(parsed.rawNum);
				return root.ok({ percent: Brightness.percent });
			}
			return root.err("unknown brightness action: " + act);
		}

		function notifications(action: string, target: string, arg: string): string {
			var act = String(action || "list").toLowerCase();
			var byId = () => {
				var nid = parseInt(target || "", 10);
				if (isNaN(nid) || (act === "invoke" && !arg))
					return root.err(act === "invoke" ? "notification id and action identifier required" : "notification id required");
				if (Notifications.indexIn(Notifications.history, nid) < 0)
					return root.err("notification not found: " + nid);
				if (act === "invoke") {
					var live = Notifications.live(nid);
					if (!live || !live.actions.some(a => a.identifier === arg))
						return root.err("notification action not found: " + nid + "/" + arg);
					Notifications.invoke(nid, arg);
					return root.ok({ invoked: nid, action: arg });
				}
				if (act === "dismiss") {
					Notifications.dismiss(nid);
					return root.ok({ dismissed: nid });
				}
				Notifications.activate(nid);
				return root.ok({ activated: nid });
			};
			return root.runOp({
				list: () => root.listOk(root.listModelToArray(Notifications.history, r => ({
					id: r.nid, app: String(r.appName ?? ""), summary: String(r.summary ?? ""),
					body: String(r.body ?? ""), urgency: r.urgency, time: r.time,
					actions: root.listModelToArray(r.actions, a => ({ id: String(a.identifier ?? ""), text: String(a.text ?? "") }))
				})), { toastsCount: Notifications.toasts.count }),
				clear: () => { Notifications.clear(); return root.ok({ count: Notifications.history.count }); },
				"dismiss-app": () => {
					if (!target)
						return root.err("app name required");
					Notifications.dismissApp(target);
					return root.ok({ dismissedApp: target });
				},
				dismiss: byId, activate: byId, invoke: byId
			}, act, "unknown notifications action: " + act);
		}

		function net(domain: string, action: string, target: string): string {
			var dom = String(domain || "status").toLowerCase();
			var act = String(action || "status").toLowerCase();
			if (dom === "status")
				return root.ok(root.netSnapshot());
			var toggleKey = act === "toggle" || root.parseBool(act) !== null ? "toggle" : act;
			if (dom === "wifi") {
				var wifiSnap = () => ({ wifiOn: System.wifiOn, wifiStatus: System.wifiStatus });
				return root.runOp({
					status: () => root.ok(wifiSnap()),
					toggle: () => { root.applyToggle(act, System.wifiOn, () => System.toggleWifi()); return root.ok(wifiSnap()); },
					list: () => root.ok({
						enabled: System.wifiOn, status: System.wifiStatus,
						networks: (System.wifi?.networks?.values ?? []).filter(Boolean).map(w => ({
							ssid: String(w.name ?? ""), connected: !!w.connected, known: !!w.known, signal: Math.round(System.signalPercent(w))
						}))
					})
				}, toggleKey, "unknown wifi action: " + act);
			}
			if (dom === "bt" || dom === "bluetooth") {
				var btSnap = () => ({ btEnabled: System.btEnabled, btStatus: System.btStatus });
				var devs = System.btAdapter?.devices?.values ?? [];
				var connOp = () => {
					if (String(target || "").trim() === "")
						return root.err("bluetooth device target required");
					var found = root.findByIdOrText(devs, target, d => d.address, d => System.btName(d));
					if (!found)
						return root.err("bluetooth device not found: " + target);
					if (act === "connect") found.connect(); else found.disconnect();
					return root.ok({ action: act, name: System.btName(found), address: String(found.address ?? "") });
				};
				return root.runOp({
					status: () => root.ok(btSnap()),
					toggle: () => { root.applyToggle(act, System.btEnabled, () => System.toggleBt()); return root.ok(btSnap()); },
					list: () => root.ok({
						enabled: System.btEnabled, status: System.btStatus,
						devices: devs.filter(Boolean).map(d => ({
							name: System.btName(d), address: String(d.address ?? ""),
							paired: !!d.paired, connected: !!d.connected, battery: System.btBattery(d)
						}))
					}),
					connect: connOp, disconnect: connOp
				}, toggleKey, "unknown bluetooth action: " + act);
			}
			return root.err("unknown net domain: " + dom);
		}

		function special(action: string, name: string, monitor: string): string {
			var act = String(action || "list").toLowerCase();
			if (act === "list")
				return root.ok({ open: Hypr.specials, active: Hypr.activeSpecials });
			if (!name)
				return root.err("special workspace name required");
			if (act === "show")
				Hypr.showSpecial(name);
			else if (act === "toggle")
				Hypr.toggleSpecial(name, monitor || "");
			else if (act === "close")
				Hypr.closeSpecial(name);
			else
				return root.err("unknown special action: " + act);
			return root.ok({ action: act, name: name });
		}

		function look(action: string, value: string): string {
			var act = String(action || "status").toLowerCase();
			if (act === "status")
				return root.ok(root.lookSnapshot());
			if (act === "wallpaper") {
				if (!value)
					return root.err("wallpaper path or stem required");
				Theme.setWallpaper(value);
				return root.ok({ wallpaper: value });
			}
			if (act === "preview-clear") {
				Theme.clearPreview();
				return root.ok({ cleared: true });
			}
			return root.err("unknown look action: " + act);
		}

		function prefs(action: string, key: string, value: string): string {
			var act = String(action || "list").toLowerCase();
			var appVisOp = () => {
				if (!key)
					return root.err("app id required");
				if (act === "hide-app") {
					Prefs.hideApp(key);
					return root.ok({ hidden: key });
				}
				Prefs.unhideApp(key);
				return root.ok({ unhidden: key });
			};
			var prefKeyOp = () => {
				var keyErr = root.requirePref(key);
				if (keyErr)
					return root.err(keyErr);
				if (act === "get")
					return root.ok({ key: key, value: Prefs.values[key], defaultValue: Prefs.defaults[key] });
				if (act === "reset") {
					Prefs.reset(key);
					return root.ok({ key: key, value: Prefs.values[key] });
				}
				var defVal = Prefs.defaults[key];
				var parsed;
				if (typeof defVal === "string") {
					parsed = String(value);
				} else {
					try {
						parsed = JSON.parse(value);
					} catch (e) {
						parsed = value;
					}
				}
				if (Array.isArray(defVal) ? !Array.isArray(parsed) : typeof parsed !== typeof defVal)
					return root.err("invalid type for pref " + key + " (expected " + (Array.isArray(defVal) ? "array" : typeof defVal) + ")");
				Prefs.set(key, parsed);
				return root.ok({ key: key, value: Prefs.values[key] });
			};
			return root.runOp({
				list: () => root.ok(root.prefsSnapshot()),
				"hidden-apps": () => root.ok({ hiddenApps: Prefs.hiddenApps }),
				"hide-app": appVisOp, "unhide-app": appVisOp,
				get: prefKeyOp, reset: prefKeyOp, set: prefKeyOp
			}, act, "unknown prefs action: " + act);
		}

		function weather(action: string): string {
			var act = String(action || "status").toLowerCase();
			if (act === "refresh")
				Weather.refresh();
			else if (act !== "status")
				return root.err("unknown weather action: " + act);
			return root.ok({
				location: Weather.location,
				current: Weather.current,
				today: Weather.today,
				hourly: Weather.hourlyForecast,
				days: Weather.forecastDays,
				lastError: Weather.lastError
			});
		}

		function keybinds(filter: string): string {
			var q = String(filter || "").trim().toLowerCase();
			return root.listOk((Keybinds.entries || []).filter(e =>
				e && (!q || (String(e.category || "") + " " + String(e.action || "") + " " + String(e.chord || "")).toLowerCase().includes(q))
			).map(e => ({
				category: String(e.category ?? ""),
				action: String(e.action ?? ""),
				chord: String(e.chord ?? "")
			})));
		}

		function apps(action: string, query: string): string {
			var act = String(action || "list").toLowerCase();
			var all = (DesktopEntries.applications.values ?? []).filter(Boolean);
			var hidden = Prefs.hiddenAppIds || [];
			if (act === "list") {
				var q = String(query || "").trim().toLowerCase();
				return root.listOk(all.map(e => ({
					id: String(e.id ?? ""),
					name: String(e.name ?? ""),
					comment: String(e.comment ?? ""),
					hidden: hidden.includes(String(e.id ?? ""))
				})).filter(e => !q || (e.id + " " + e.name + " " + e.comment).toLowerCase().includes(q))
					.sort((a, b) => a.name.localeCompare(b.name)));
			}
			if (act === "launch") {
				if (!query)
					return root.err("app id or name required");
				var needle = String(query).toLowerCase();
				var chosen = DesktopEntries.byId(query)
					?? all.find(c => String(c.id ?? "").toLowerCase() === needle || String(c.name ?? "").toLowerCase() === needle)
					?? all.find(c => String(c.id ?? "").toLowerCase().includes(needle) || String(c.name ?? "").toLowerCase().includes(needle));
				if (!chosen)
					return root.err("app not found: " + query);
				Hypr.exec(Commands.entryCommand(chosen));
				return root.ok({ launched: String(chosen.id ?? ""), name: String(chosen.name ?? "") });
			}
			return root.err("unknown apps action: " + act);
		}
	}
}
