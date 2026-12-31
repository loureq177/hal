import QtQuick

// One of the launcher's lists. Set `view` to a SelectList/ResultList to inherit default
// navigation, activation, rewind, and preferredHeight.
Item {
	property var view: null
	property string query: ""
	property string icon: "search"
	property string placeholder: ""
	property int preferredHeight: view?.preferredHeight ?? 0
	property string hint: ""
	property bool canGoBack: false
	property bool editable: true
	property bool searchable: editable
	property bool searchMode: false
	property bool rowFocused: false
	property string error: ""
	property bool grid: false
	property var hints: []
	property string hintsTitle: ""

	signal queryRequested(string text)
	signal selectAllRequested()

	function step(delta: int, repeat: bool): void {
		view?.step(delta, repeat);
	}

	function stepColumn(delta: int, repeat: bool): void {
	}

	function tab(delta: int, repeat: bool): void {
		step(delta, repeat);
	}

	function activate(): void {
		view?.activate();
	}

	function back(): bool {
		return false;
	}

	function captureKey(event): bool {
		return false;
	}

	function enterSearch(): void {
		if (searchable)
			searchMode = true;
	}

	function syncSearchMode(params): void {
		searchMode = query !== "" || !!params?.query;
	}

	function leaveEmptySearch(): void {
		if (searchMode && query.trim() === "")
			searchMode = false;
	}

	function exitSearch(): bool {
		if (!searchMode && query === "")
			return false;
		searchMode = false;
		if (query !== "")
			queryRequested("");
		return true;
	}

	function home(): bool {
		return exitSearch();
	}

	function resetValue(): void {
	}

	function editValue(): void {
	}

	function copyPath(): void {
	}

	function removeValue(): void {
	}

	function opened(params): void {
		view?.rewind?.();
	}

	function closed(): void {
	}
}
