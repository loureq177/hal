pragma Singleton
import Quickshell
import QtQuick
import "widgets"
import "WeatherModel.js" as WeatherModel

// Open-Meteo's forecast every 15 minutes, for the town set in the settings (Open-Meteo's
// geocoding finds it), or automatically via nearby Wi-Fi AP geolocation (BeaconDB)
// with IP geolocation (ipwho.is) as fallback when Wi-Fi is unavailable.
Singleton {
	id: root

	// parseOpenMeteoCurrent's fields; null until the first forecast arrives.
	property var current: null
	property var today: ({ high: "", low: "" })
	property var hourlyForecast: []
	property var forecastDays: []
	// Where the forecast is for.
	property string location: ""
	// Timestamp (ms) of the shown forecast; used to detect stale cached weather.
	property double updatedAt: 0
	// What went wrong on the last fetch (cleared once fresh data arrives).
	property string lastError: ""
	// Failed tries in a row while there is no forecast.
	property int retries: 0
	// The town set in the settings, once found: { city, name, latitude, longitude }.
	property var cityPlace: null
	// Cached Wi-Fi geolocation for the strongest visible BSSID: { bssid, name, latitude, longitude }.
	property var wifiPlace: null
	property bool refreshPending: false
	readonly property bool loading: fetcher.busy || wifiScanner.busy

	// Open-Meteo answered curl's own User-Agent with 403 (2026-11-20); a name of its own passes.
	readonly property var curl: ["curl", "-fsS", "-A", "weather-widget/1.0"]

	function show(report, loc, keepError, whenMs): void {
		if (loc !== undefined)
			location = loc;
		current = WeatherModel.parseOpenMeteoCurrent(report);
		hourlyForecast = WeatherModel.parseOpenMeteoHourly(report);
		forecastDays = WeatherModel.parseOpenMeteoDaily(report, Qt.formatDate(new Date(), "yyyy-MM-dd"));
		today = WeatherModel.parseTodayHighLow(report);
		updatedAt = whenMs > 0 ? whenMs : Date.now();
		if (!keepError)
			lastError = "";
		retries = 0;
	}

	function _consumePendingRefresh(): bool {
		if (!root.refreshPending)
			return false;
		root.refreshPending = false;
		Qt.callLater(root.refresh);
		return true;
	}

	// Single-flight JSON fetcher (GET or POST with JSON body) via CommandRunner.
	function fetchJson(url: string, timeoutSec: int, onOk, onErr, postBody): void {
		if (fetcher.busy || wifiScanner.busy) {
			refreshPending = true;
			return;
		}
		var args = root.curl.concat(["--max-time", String(timeoutSec)]);
		if (postBody !== undefined && postBody !== null)
			args = args.concat(["-X", "POST", "-H", "Content-Type: application/json", "-d", JSON.stringify(postBody)]);
		fetcher.runJson(args.concat([url]), {
			onOk: parsed => {
				if (!root._consumePendingRefresh() && onOk)
					Qt.callLater(() => onOk(parsed));
			},
			onErr: () => {
				if (!root._consumePendingRefresh() && onErr)
					Qt.callLater(() => onErr());
			}
		});
	}

	function _fetchFirst(urls: var, timeoutSec: int, extract, onOk, onFail, postBody): void {
		var step = i => {
			if (i >= urls.length) {
				onFail();
				return;
			}
			root.fetchJson(urls[i], timeoutSec, data => {
				var res = extract(data);
				if (res !== null && res !== undefined && res !== "")
					onOk(res);
				else
					step(i + 1);
			}, () => step(i + 1), postBody);
		};
		step(0);
	}

	function refresh(): void {
		if (fetcher.busy || wifiScanner.busy) {
			refreshPending = true;
			return;
		}
		var city = Prefs.values.weatherCity.trim();
		if (city !== "" && cityPlace?.city === city) {
			fetchForecast(cityPlace.latitude, cityPlace.longitude, cityPlace.name, false);
			return;
		}
		if (city !== "") {
			fetchJson("https://geocoding-api.open-meteo.com/v1/search?count=1&language=en&format=json&name=" + encodeURIComponent(city), 4,
				data => {
					if (city !== Prefs.values.weatherCity.trim()) {
						root.refresh();
						return;
					}
					var found = data?.results?.[0] ?? null;
					if (!found) {
						root.lastError = "No place called " + city;
						root.detectAuto(true);
						return;
					}
					root.cityPlace = { city: city, name: found.name, latitude: found.latitude, longitude: found.longitude };
					root.fetchForecast(found.latitude, found.longitude, found.name, false);
				},
				() => root.fail("Offline — couldn't find " + city));
			return;
		}
		detectAuto(false);
	}

	function detectAuto(keepError: bool): void {
		wifiScanner.run(["nmcli", "-t", "-f", "BSSID,SIGNAL", "dev", "wifi", "list"], {
			done: (code, out) => {
				if (root._consumePendingRefresh())
					return;
				var aps = code === 0 ? WeatherModel.parseWifiAps(out) : [];
				if (aps.length === 0) {
					Qt.callLater(() => root.fetchByIp(keepError));
					return;
				}
				if (root.wifiPlace && root.wifiPlace.bssid === aps[0].macAddress) {
					var p = root.wifiPlace;
					Qt.callLater(() => root.fetchForecast(p.latitude, p.longitude, p.name, keepError));
					return;
				}
				Qt.callLater(() => root.fetchByWifi(aps, keepError));
			}
		});
	}

	function fetchByWifi(aps: var, keepError: bool): void {
		var strongest = aps[0].macAddress;
		_fetchFirst(
			["https://api.beacondb.net/v1/geolocate"],
			4,
			found => {
				var loc = found?.location;
				return loc && typeof loc.lat === "number" && typeof loc.lng === "number" ? loc : null;
			},
			loc => root.reverseGeocode(loc.lat, loc.lng, strongest, keepError),
			() => root.fetchByIp(keepError),
			{ wifiAccessPoints: aps, fallbacks: { ipf: false } }
		);
	}

	function reverseGeocode(lat: real, lon: real, bssid: string, keepError: bool): void {
		var finish = name => {
			if (name !== "")
				root.wifiPlace = { bssid: bssid, name: name, latitude: lat, longitude: lon };
			root.fetchForecast(lat, lon, name, keepError);
		};
		_fetchFirst(
			[
				"https://api.bigdatacloud.net/data/reverse-geocode-client?localityLanguage=en&latitude=" + lat + "&longitude=" + lon,
				"https://nominatim.openstreetmap.org/reverse?format=jsonv2&zoom=10&accept-language=en&lat=" + lat + "&lon=" + lon
			],
			4,
			data => WeatherModel.parseReverseCity(data),
			finish,
			() => finish("")
		);
	}

	function fetchByIp(keepError: bool): void {
		fetchJson("https://ipwho.is/?fields=success,city,latitude,longitude", 4,
			found => {
				if (found?.success && typeof found.latitude === "number" && typeof found.longitude === "number")
					root.fetchForecast(found.latitude, found.longitude, found.city || "", keepError);
				else
					root.fail("Couldn't detect location");
			},
			() => root.fail("Offline — couldn't detect location"));
	}

	function fetchForecast(latitude: real, longitude: real, loc: string, keepError: bool): void {
		var url = "https://api.open-meteo.com/v1/forecast"
			+ "?latitude=" + latitude + "&longitude=" + longitude
			+ "&daily=weather_code,temperature_2m_max,temperature_2m_min"
			+ "&current=temperature_2m,apparent_temperature,relative_humidity_2m,wind_speed_10m,weather_code,is_day"
			+ "&hourly=temperature_2m,precipitation_probability,weather_code,is_day"
			+ "&forecast_hours=27&forecast_days=4&timezone=auto";
		fetchJson(url, 6,
			report => {
				try {
					if (!report || !report.current || !report.hourly || !report.daily)
						throw new Error("Unexpected forecast payload");
					var now = Date.now();
					root.show(report, loc, keepError, now);
					cacheStore.write({ time: now, location: root.location, report: report });
				} catch (e) {
					root.fail("Forecast unavailable");
				}
			},
			() => root.fail("Offline — couldn't fetch forecast"));
	}

	function fail(message: string): void {
		lastError = message;
		var stale = !current || (Date.now() - updatedAt > 30 * 60 * 1000);
		if (stale) {
			retryTimer.interval = Math.min(30000, 1000 * Math.pow(2, retries));
			retries++;
			retryTimer.restart();
		}
	}

	Component.onCompleted: {
		var kept = cacheStore.read(null);
		if (kept && Date.now() - kept.time < 2 * 3600 * 1000)
			show(kept.report, kept.location, false, kept.time);
		refresh();
	}

	JsonStore {
		id: cacheStore
		path: Prefs.cacheDir + "/quickshell/weather.json"
	}

	Connections {
		target: Prefs.values
		function onWeatherCityChanged() {
			root.retries = 0;
			root.refresh();
		}
	}

	CommandRunner {
		id: wifiScanner
		mode: "latest"
	}

	CommandRunner {
		id: fetcher
		mode: "latest"
	}

	Connections {
		target: System
		function onOnlineChanged() {
			if (System.online) {
				root.wifiPlace = null;
				root.retries = 0;
				root.refresh();
			}
		}
	}

	Timer {
		id: retryTimer
		onTriggered: root.refresh()
	}

	Timer {
		interval: 15 * 60 * 1000
		running: true
		repeat: true
		onTriggered: root.refresh()
	}
}
