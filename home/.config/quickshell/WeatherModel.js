// Parses `nmcli -t -f BSSID,SIGNAL dev wifi list` into Ichnaea wifiAccessPoints
// sorted strongest first (deduplicated, capped at 20).
/**
 * @typedef {{
 *   temperature_2m: number,
 *   apparent_temperature: number,
 *   wind_speed_10m: number,
 *   relative_humidity_2m: number,
 *   weather_code: number,
 *   is_day: number
 * }} OpenMeteoCurrent
 *
 * @typedef {{
 *   time: string[],
 *   temperature_2m: number[],
 *   weather_code: number[],
 *   is_day: number[],
 *   precipitation_probability: number[]
 * }} OpenMeteoHourly
 *
 * @typedef {{
 *   time: string[],
 *   temperature_2m_max: number[],
 *   temperature_2m_min: number[],
 *   weather_code: number[]
 * }} OpenMeteoDaily
 */

/**
 * @param {string | null | undefined} raw
 * @returns {Array<{ macAddress: string, signalStrength: number }>}
 */
function parseWifiAps(raw) {
	/** @type {Record<string, number>} */
	var byMac = {};
	for (const line of String(raw || "").split("\n")) {
		if (!line)
			continue;
		var parts = line.replace(/\\:/g, "@").split(":");
		if (parts.length < 2)
			continue;
		var mac = parts[0].replace(/@/g, ":").trim().toLowerCase();
		if (!/^([0-9a-f]{2}:){5}[0-9a-f]{2}$/.test(mac))
			continue;
		var sig = parseInt(parts[1], 10);
		var dbm = isNaN(sig) ? -70 : Math.round(sig / 2 - 100);
		if (byMac[mac] === undefined || dbm > byMac[mac])
			byMac[mac] = dbm;
	}
	return Object.keys(byMac)
		.map(mac => ({ macAddress: mac, signalStrength: byMac[mac] }))
		.sort((a, b) => b.signalStrength - a.signalStrength || (a.macAddress < b.macAddress ? -1 : 1))
		.slice(0, 20);
}

// Extracts a city or town name from BigDataCloud or Nominatim reverse-geocoding JSON.
/**
 * @param {{
 *   city?: unknown,
 *   locality?: unknown,
 *   principalSubdivision?: unknown,
 *   address?: {
 *     city?: unknown,
 *     town?: unknown,
 *     village?: unknown,
 *     municipality?: unknown,
 *     county?: unknown
 *   } | null
 * } | null | undefined} data
 * @returns {string}
 */
function parseReverseCity(data) {
	if (!data || typeof data !== "object")
		return "";
	var addr = data.address && typeof data.address === "object" ? data.address : null;
	var raw = data.city || data.locality
		|| (addr ? (addr.city || addr.town || addr.village || addr.municipality || addr.county) : "")
		|| data.principalSubdivision || "";
	return typeof raw === "string" ? raw.trim() : "";
}

/**
 * @param {string} date
 * @returns {string}
 */
function dayName(date) {
	return ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"][new Date(date + "T12:00:00").getDay()];
}

// The line icon (widgets/LineIcons.js) of a WMO weather code; a clear sky or few
// clouds, and what is not listed, have a day and a night.
/** @type {Record<number, string>} */
var wmoIcons = {
	3: "cloud",
	45: "cloud-fog", 48: "cloud-fog",
	51: "cloud-drizzle", 53: "cloud-drizzle", 55: "cloud-drizzle",
	56: "cloud-hail", 57: "cloud-hail", 66: "cloud-hail", 67: "cloud-hail",
	61: "cloud-rain", 63: "cloud-rain", 65: "cloud-rain", 80: "cloud-rain", 81: "cloud-rain", 82: "cloud-rain",
	71: "cloud-snow", 73: "cloud-snow", 75: "cloud-snow", 77: "cloud-snow", 85: "cloud-snow", 86: "cloud-snow",
	95: "cloud-lightning", 96: "cloud-lightning", 99: "cloud-lightning"
};

/**
 * @param {number} code
 * @param {boolean} isDay
 * @returns {string}
 */
function iconForWmoCode(code, isDay) {
	if (code === 1 || code === 2)
		return isDay ? "cloud-sun" : "cloud-moon";
	return wmoIcons[code] ?? (isDay ? "sun" : "moon");
}

// Open-Meteo's answer as the shell shows it; what is missing from it throws, and
// Weather.qml says the forecast could not be read.
/**
 * @param {{ current: OpenMeteoCurrent }} report
 * @returns {{ tempNum: string, feelsLike: string, wind: string, humidity: string, icon: string }}
 */
function parseOpenMeteoCurrent(report) {
	var c = report.current;
	return {
		tempNum: String(Math.round(c.temperature_2m)),
		feelsLike: Math.round(c.apparent_temperature) + "°",
		wind: Math.round(c.wind_speed_10m) + " km/h",
		humidity: Math.round(c.relative_humidity_2m) + "%",
		icon: iconForWmoCode(c.weather_code, c.is_day === 1)
	};
}

/**
 * @param {{ current?: OpenMeteoCurrent, hourly: OpenMeteoHourly }} report
 * @returns {Array<{ time: string, temp: number, icon: string, pop: number }>}
 */
function parseOpenMeteoHourly(report) {
	var h = report.hourly;
	var c = report.current;
	return h.time.map((time, i) => ({
		time: i === 0 ? "Now" : time.split("T")[1].slice(0, 5),
		temp: Math.round(i === 0 && c ? c.temperature_2m : h.temperature_2m[i]),
		icon: i === 0 && c ? iconForWmoCode(c.weather_code, c.is_day === 1) : iconForWmoCode(h.weather_code[i], h.is_day[i] === 1),
		pop: Math.round(h.precipitation_probability[i] || 0)
	}));
}

/**
 * @param {{ daily: OpenMeteoDaily }} report
 * @returns {{ high: string, low: string }}
 */
function parseTodayHighLow(report) {
	return {
		high: Math.round(report.daily.temperature_2m_max[0]) + "°",
		low: Math.round(report.daily.temperature_2m_min[0]) + "°"
	};
}

// The days after `today` (yyyy-MM-dd), three at most.
/**
 * @param {{ daily: OpenMeteoDaily }} report
 * @param {string} today
 * @returns {Array<{ date: string, dayName: string, maxTemp: string, minTemp: string, icon: string }>}
 */
function parseOpenMeteoDaily(report, today) {
	var d = report.daily;
	return d.time.map((date, i) => ({
		date: date,
		dayName: dayName(date),
		maxTemp: Math.round(d.temperature_2m_max[i]) + "°",
		minTemp: Math.round(d.temperature_2m_min[i]) + "°",
		icon: iconForWmoCode(d.weather_code[i], true)
	})).filter(day => day.date > today).slice(0, 3);
}

// Each hour's point on the chart: x mid-column, y from the warmest (top) to the
// coldest; under 3° of spread draws as 3°.
/**
 * @param {ReadonlyArray<{ temp: number }> | null | undefined} hours
 * @param {number} columnWidth
 * @param {number} top
 * @param {number} height
 * @returns {Array<{ x: number, y: number }>}
 */
function chartPoints(hours, columnWidth, top, height) {
	if (!hours || !hours.length) return [];
	var temps = hours.map(h => h.temp);
	var maxT = Math.max(...temps);
	var range = Math.max(3, maxT - Math.min(...temps));
	return hours.map((h, i) => ({ x: i * columnWidth + columnWidth / 2, y: top + (maxT - h.temp) / range * height }));
}

/**
 * @param {{ feelsLike: string, wind: string, humidity: string } | null | undefined} current
 * @returns {Array<{ label: string, value: string }>}
 */
function currentStats(current) {
	if (!current) return [];
	return [
		{ label: "FEELS LIKE", value: current.feelsLike },
		{ label: "WIND", value: current.wind },
		{ label: "HUMIDITY", value: current.humidity }
	];
}

// Paints the hourly temperature Bezier area fill, curve, and marker rings onto a 2D canvas context.
/**
 * @param {any} ctx
 * @param {ReadonlyArray<{ x: number, y: number }>} pts
 * @param {number} top
 * @param {number} bottom
 * @param {{ stroke: unknown, fillTop: unknown, fillBottom: unknown, dot: unknown }} colors
 */
function paintChart(ctx, pts, top, bottom, colors) {
	if (!ctx) return;
	ctx.reset();
	if (!pts || pts.length < 2) return;
	var trace = () => {
		for (var i = 0; i < pts.length - 1; i++) {
			var cx = (pts[i].x + pts[i + 1].x) / 2;
			ctx.bezierCurveTo(cx, pts[i].y, cx, pts[i + 1].y, pts[i + 1].x, pts[i + 1].y);
		}
	};
	ctx.beginPath();
	ctx.moveTo(pts[0].x, bottom);
	ctx.lineTo(pts[0].x, pts[0].y);
	trace();
	ctx.lineTo(pts[pts.length - 1].x, bottom);
	ctx.closePath();
	var grad = ctx.createLinearGradient(0, top, 0, bottom);
	grad.addColorStop(0, colors.fillTop);
	grad.addColorStop(1, colors.fillBottom);
	ctx.fillStyle = grad;
	ctx.fill();
	ctx.beginPath();
	ctx.moveTo(pts[0].x, pts[0].y);
	trace();
	ctx.strokeStyle = colors.stroke;
	ctx.lineWidth = 2.5;
	ctx.stroke();
	for (var p of pts) {
		ctx.beginPath(); ctx.arc(p.x, p.y, 4, 0, 2 * Math.PI); ctx.fillStyle = colors.stroke; ctx.fill();
		ctx.beginPath(); ctx.arc(p.x, p.y, 2, 0, 2 * Math.PI); ctx.fillStyle = colors.dot; ctx.fill();
	}
}
