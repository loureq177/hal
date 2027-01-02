const handoff = (url) => chrome.runtime.sendNativeMessage("hal.link_handoff", { url }, () => { void chrome.runtime.lastError; });
chrome.runtime.onMessage.addListener((m) => { if (m && /^https?:\/\//.test(m.openUrl || "")) handoff(m.openUrl); });
chrome.tabs.onCreated.addListener(async (tab) => {
	const url = tab?.pendingUrl || tab?.url || "";
	if (!tab?.id || !/^https?:\/\//.test(url)) return;
	try { if ((await chrome.windows.get(tab.windowId)).type === "normal") handoff(url); } catch (_) {}
});
