.pragma library

// Pure logind sleep-inhibitor parsing and deferred power-action state machine.
// Keeps polling debounced (two consecutive clear probes) and race-free across
// cancel/re-queue transitions via a monotonically increasing generation token.

var POLL_INTERVAL_MS = 1000;
var CLEAR_POLLS_REQUIRED = 2;

/**
 * @typedef {{
 *   id: string,
 *   verb: string,
 *   pendingLabel: string,
 *   icon: string,
 *   danger: boolean
 * }} DeferActionMeta
 *
 * @typedef {{
 *   what: string,
 *   who: string,
 *   why: string,
 *   uid: number,
 *   pid: number,
 *   label: string
 * }} SleepBlocker
 *
 * @typedef {{
 *   pendingAction: string,
 *   generation: number,
 *   clearPolls: number,
 *   blockers: SleepBlocker[]
 * }} PowerState
 *
 * @typedef {{
 *   mode: "suspend" | "direct",
 *   lockFirst: boolean,
 *   command: string[]
 * } | {
 *   mode: "hyprshutdown",
 *   lockFirst: boolean,
 *   postCmd: string,
 *   label: string
 * }} ExecutionPlan
 */

/** @type {Record<string, DeferActionMeta>} */
var DEFER_ACTIONS = {
	suspend: {
		id: "suspend",
		verb: "suspend",
		pendingLabel: "Suspending when done",
		icon: "bed",
		danger: false
	},
	reboot: {
		id: "reboot",
		verb: "reboot",
		pendingLabel: "Rebooting when done",
		icon: "rotate-cw",
		danger: false
	},
	poweroff: {
		id: "poweroff",
		verb: "power off",
		pendingLabel: "Powering off when done",
		icon: "power",
		danger: true
	}
};

/**
 * @param {string | null | undefined} actionId
 * @returns {DeferActionMeta | null}
 */
function actionMeta(actionId) {
	var key = String(actionId || "");
	return DEFER_ACTIONS[key] || null;
}

/**
 * @param {string | null | undefined} actionId
 * @returns {boolean}
 */
function isDeferrable(actionId) {
	return actionMeta(actionId) !== null;
}

// Parses `busctl call org.freedesktop.login1 /org/freedesktop/login1
// org.freedesktop.login1.Manager ListInhibitors --json=short` into active
// `mode=block` inhibitors whose `what` scope includes `sleep`.
// Returns `{ ok: false, blockers: [] }` on malformed payloads so transient
// probe failures never count as blockers having cleared.
/**
 * @param {string | null | undefined} jsonText
 * @returns {{ ok: boolean, blockers: SleepBlocker[] }}
 */
function parseSleepBlockers(jsonText) {
	var parsed;
	try {
		parsed = JSON.parse(String(jsonText || ""));
	} catch (e) {
		return { ok: false, blockers: [] };
	}
	if (!parsed || !Array.isArray(parsed.data) || !Array.isArray(parsed.data[0]))
		return { ok: false, blockers: [] };

	var rows = parsed.data[0];
	/** @type {SleepBlocker[]} */
	var blockers = [];
	for (var i = 0; i < rows.length; i++) {
		var r = rows[i];
		if (!Array.isArray(r) || r.length < 4)
			continue;
		if (r[3] !== "block")
			continue;
		var scopes = String(r[0] || "").split(":");
		if (scopes.indexOf("sleep") < 0)
			continue;
		var who = String(r[1] || "").trim() || "Unknown";
		var why = String(r[2] || "").trim();
		blockers.push({
			what: String(r[0] || ""),
			who: who,
			why: why,
			uid: Number(r[4] || 0),
			pid: Number(r[5] || 0),
			label: why ? (who + ": " + why) : who
		});
	}
	return { ok: true, blockers: blockers };
}

/**
 * @param {ReadonlyArray<{ who?: string }> | null | undefined} blockers
 * @returns {string}
 */
function summarizeBlockers(blockers) {
	if (!Array.isArray(blockers) || blockers.length === 0)
		return "";
	/** @type {string[]} */
	var names = [];
	for (var i = 0; i < blockers.length; i++) {
		var who = String((blockers[i] && blockers[i].who) || "").trim();
		if (who !== "" && names.indexOf(who) < 0)
			names.push(who);
	}
	if (names.length === 0)
		return "";
	if (names.length === 1)
		return names[0];
	if (names.length === 2)
		return names[0] + " & " + names[1];
	return names[0] + ", " + names[1] + " & " + (names.length - 2) + " more";
}

/**
 * @returns {PowerState}
 */
function createState() {
	return {
		pendingAction: "",
		generation: 0,
		clearPolls: 0,
		blockers: []
	};
}

/**
 * @param {PowerState | null | undefined} state
 * @param {string} actionId
 * @param {SleepBlocker[] | null | undefined} [blockers]
 * @returns {{ ok: boolean, state: PowerState }}
 */
function queue(state, actionId, blockers) {
	var cur = state || createState();
	if (!isDeferrable(actionId))
		return { ok: false, state: cur };
	return {
		ok: true,
		state: {
			pendingAction: actionId,
			generation: cur.generation + 1,
			clearPolls: 0,
			blockers: Array.isArray(blockers) ? blockers.slice() : cur.blockers.slice()
		}
	};
}

/**
 * @param {PowerState | null | undefined} state
 * @returns {{ cancelled: string, state: PowerState }}
 */
function cancel(state) {
	var cur = state || createState();
	return {
		cancelled: cur.pendingAction,
		state: {
			pendingAction: "",
			generation: cur.generation + 1,
			clearPolls: 0,
			blockers: cur.blockers.slice()
		}
	};
}

// Applies a ListInhibitors poll result. Drops stale probes from older generations,
// requires CLEAR_POLLS_REQUIRED consecutive empty probes before firing, and clears
// pendingAction atomically when returning `fire` so an action can never fire twice.
/**
 * @param {PowerState | null | undefined} state
 * @param {number} probeGen
 * @param {boolean} ok
 * @param {SleepBlocker[] | null | undefined} blockers
 * @returns {{ stale: boolean, fire: string, state: PowerState }}
 */
function applyPoll(state, probeGen, ok, blockers) {
	var cur = state || createState();
	if (probeGen !== cur.generation)
		return { stale: true, fire: "", state: cur };

	var nextBlockers = ok && Array.isArray(blockers) ? blockers.slice() : cur.blockers.slice();
	if (cur.pendingAction === "") {
		return {
			stale: false,
			fire: "",
			state: {
				pendingAction: "",
				generation: cur.generation,
				clearPolls: 0,
				blockers: nextBlockers
			}
		};
	}

	if (!ok || nextBlockers.length > 0) {
		return {
			stale: false,
			fire: "",
			state: {
				pendingAction: cur.pendingAction,
				generation: cur.generation,
				clearPolls: 0,
				blockers: nextBlockers
			}
		};
	}

	var nextClear = cur.clearPolls + 1;
	if (nextClear < CLEAR_POLLS_REQUIRED) {
		return {
			stale: false,
			fire: "",
			state: {
				pendingAction: cur.pendingAction,
				generation: cur.generation,
				clearPolls: nextClear,
				blockers: nextBlockers
			}
		};
	}

	return {
		stale: false,
		fire: cur.pendingAction,
		state: {
			pendingAction: "",
			generation: cur.generation + 1,
			clearPolls: 0,
			blockers: []
		}
	};
}

// Resolves how to execute a power action given current lock state and whether
// sleep inhibitors are bypassed (`force`). Always locks before forced suspend
// so `-i` never skips hypridle's before_sleep_cmd, and executes systemctl
// directly when locked instead of hiding interactive hyprshutdown behind lock.
/**
 * @param {string} actionId
 * @param {boolean} locked
 * @param {boolean} force
 * @returns {ExecutionPlan | null}
 */
function executionPlan(actionId, locked, force) {
	var isLocked = !!locked;
	if (actionId === "suspend") {
		return {
			mode: "suspend",
			lockFirst: !isLocked,
			command: force
				? ["systemctl", "suspend", "-i", "--no-ask-password"]
				: ["systemctl", "suspend", "--no-ask-password"]
		};
	}
	if (actionId === "reboot") {
		if (isLocked)
			return { mode: "direct", lockFirst: false, command: ["systemctl", "reboot", "--no-wall"] };
		return { mode: "hyprshutdown", lockFirst: false, postCmd: "systemctl reboot --no-wall", label: "Rebooting…" };
	}
	if (actionId === "poweroff") {
		if (isLocked)
			return { mode: "direct", lockFirst: false, command: ["systemctl", "poweroff", "--no-wall"] };
		return { mode: "hyprshutdown", lockFirst: false, postCmd: "systemctl poweroff --no-wall", label: "Powering off…" };
	}
	return null;
}
