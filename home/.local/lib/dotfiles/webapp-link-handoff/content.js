const send = (url) => { if (/^https?:\/\//.test(url)) chrome.runtime.sendMessage({ openUrl: url }); };
const route = (url, ext = false) => { if (!ext && halShouldStayInApp(url, location.href)) location.assign(url); else send(url); };
window.addEventListener("hal-webapp-open", (e) => { if (typeof e.detail === "string") route(e.detail); });
const onClick = (ev) => {
	if (ev.defaultPrevented || (ev.type === "click" && ev.button !== 0) || (ev.type === "auxclick" && ev.button !== 1)) return;
	const a = (ev.composedPath?.() ?? []).find((n) => n?.tagName === "A" && n.href) || ev.target?.closest?.("a[href]");
	if (!a || a.hasAttribute("download") || !/^https?:\/\//.test(a.href)) return;
	const ext = ev.type === "auxclick" || ev.ctrlKey || ev.metaKey || ev.shiftKey;
	if (a.target !== "_blank" && !ext) return;
	ev.preventDefault(); ev.stopImmediatePropagation(); route(a.href, ext);
};
window.addEventListener("click", onClick, true);
window.addEventListener("auxclick", onClick, true);
