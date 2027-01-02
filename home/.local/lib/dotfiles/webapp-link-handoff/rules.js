const _HAL_AUTH_HOST = /^(?:accounts|myaccount|login|signin|sso|auth|oauth|id)\.|^(?:accounts\.google\.com|login\.microsoftonline\.com|login\.live\.com|appleid\.apple\.com|id\.atlassian\.com)$|\.(?:auth0|okta|oktapreview)\.com$/i;
const _HAL_AUTH_PATH = /(?:^|\/)(?:login|log-in|signin|sign-in|sign_in|oauth2?|authorize|sso|saml|oidc|accountchooser|servicelogin)(?:[/?#]|$)/i;
function halShouldStayInApp(targetUrl, currentUrl) {
	try {
		const u = new URL(targetUrl);
		if (!/^https?:$/.test(u.protocol)) return false;
		if (_HAL_AUTH_HOST.test(u.hostname) || _HAL_AUTH_PATH.test(u.pathname)) return true;
		return Boolean(currentUrl && new URL(currentUrl).hostname === "workspace.google.com" && /(?:^|\.)google\.com$/i.test(u.hostname));
	} catch (_) { return false; }
}
