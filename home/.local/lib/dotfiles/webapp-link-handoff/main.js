(() => {
	const origOpen = window.open;
	window.open = function (url, target, features) {
		if (url && !/\b(?:width|height|left|top|popup)\b/i.test(String(features || ""))) {
			try {
				const abs = new URL(String(url), location.href).href;
				if (/^https?:\/\//.test(abs)) { window.dispatchEvent(new CustomEvent("hal-webapp-open", { detail: abs })); return null; }
			} catch (_) {}
		}
		return origOpen.apply(this, arguments);
	};
})();
