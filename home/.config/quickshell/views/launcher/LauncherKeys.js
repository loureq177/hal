.pragma library

// Dispatches launcher search-input keystrokes (vim/arrow nav, pane actions, escape/backspace).
// Returns "apps" or "close" when the panel itself should switch or close, or "" otherwise.
function handle(event, pane, scope, input) {
	if (pane.captureKey(event)) {
		event.accepted = true;
		return "";
	}
	var mods = event.modifiers;
	var ctrl = !!(mods & Qt.ControlModifier);
	var noCmdMods = !(mods & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier));
	var noMods = noCmdMods && !(mods & Qt.ShiftModifier);
	var editable = pane.editable;
	var held = event.isAutoRepeat;
	if (!editable && noCmdMods && event.key === Qt.Key_Slash && pane.searchable) {
		if (!held)
			pane.enterSearch();
		event.accepted = true;
		return "";
	}
	var vim = (ctrl || (!editable && noMods))
		? [Qt.Key_H, Qt.Key_J, Qt.Key_K, Qt.Key_L].indexOf(event.key) : -1;
	var key = vim < 0 ? event.key : [Qt.Key_Left, Qt.Key_Down, Qt.Key_Up, Qt.Key_Right][vim];
	var plainOrVim = vim >= 0 || noMods;
	var action = "";
	if (key === Qt.Key_Down || key === Qt.Key_Up)
		pane.step(key === Qt.Key_Down ? 1 : -1, held);
	else if (pane.grid && plainOrVim && (key === Qt.Key_Left || key === Qt.Key_Right))
		pane.stepColumn(key === Qt.Key_Right ? 1 : -1, held);
	else if (vim >= 0) {
		if (editable)
			input.cursorPosition = Math.max(0, Math.min(input.text.length, input.cursorPosition + (key === Qt.Key_Right ? 1 : -1)));
	} else if (key === Qt.Key_Tab || key === Qt.Key_Backtab)
		pane.tab((mods & Qt.ShiftModifier) || key === Qt.Key_Backtab ? -1 : 1, held);
	else if (key === Qt.Key_Backspace && input.text === "") {
		if (!held && !pane.back() && scope !== "apps")
			action = "apps";
	} else if (key === Qt.Key_Return || key === Qt.Key_Enter) {
		if (!held) pane.activate();
	} else if (key === Qt.Key_Escape) {
		if (!held && !pane.back())
			action = "close";
	} else if (ctrl && key === Qt.Key_R) {
		if (!held) pane.resetValue();
	} else if (ctrl && key === Qt.Key_E) {
		if (!held) pane.editValue();
	} else if (ctrl && key === Qt.Key_P) {
		if (!held) pane.copyPath();
	} else if (key === Qt.Key_Delete && input.cursorPosition === input.text.length) {
		if (!held) pane.removeValue();
	} else {
		if (key === Qt.Key_Left || key === Qt.Key_Right || key === Qt.Key_Home || key === Qt.Key_End)
			pane.rowFocused = false;
		return "";
	}
	event.accepted = true;
	return action;
}
