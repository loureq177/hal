importScripts("rules.js");
const handoff = (url) => chrome.runtime.sendNativeMessage("hal.link_handoff", { url }, () => { void chrome.runtime.lastError; });
const handledTabs = new Set();
chrome.runtime.onMessage.addListener((m) => { if (m && /^https?:\/\//.test(m.openUrl || "")) handoff(m.openUrl); });
chrome.tabs.onRemoved.addListener((id) => { handledTabs.delete(id); });
const intercept = async (tab, explicitUrl) => {
	const url = explicitUrl || tab?.pendingUrl || tab?.url || "";
	if (!tab?.id || handledTabs.has(tab.id) || !/^https?:\/\//.test(url)) return;
	try {
		if ((await chrome.windows.get(tab.windowId)).type !== "normal") return;
		handledTabs.add(tab.id);
		let stay = halShouldStayInApp(url, "");
		if (tab.openerTabId) {
			try { const op = await chrome.tabs.get(tab.openerTabId); stay = stay || halShouldStayInApp(url, op?.url || ""); if (stay) await chrome.tabs.update(tab.openerTabId, { url }); } catch (_) {}
		}
		if (!stay) handoff(url);
		try { await chrome.tabs.remove(tab.id); } catch (_) { try { await chrome.windows.remove(tab.windowId); } catch (_) {} }
	} catch (_) {}
};
chrome.tabs.onCreated.addListener((tab) => { void intercept(tab); });
chrome.tabs.onUpdated.addListener((_id, info, tab) => { if (info.url) void intercept(tab, info.url); });
