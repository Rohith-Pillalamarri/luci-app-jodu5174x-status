#!/usr/bin/ucode
// AOD311NK-data.uc -- data backend for the AOD311NK (Nokia 5G32-A) LuCI dashboard.
//
// In live mode (AOD311NK_LIVE=1, set by AOD311NK-data.sh) it reads UCI
// /etc/config/AOD311NK and queries the ODU WebUI over HTTPS. Session/cache
// state lives under /tmp/AOD311NK.
//
// In fixture mode (the default when AOD311NK_LIVE is unset) it stages entirely
// under /tmp/AOD311NK-dryrun on the router:
//   * reads dry-run settings from /tmp/AOD311NK-dryrun/etc/AOD311NK.conf
//   * keeps session/cache files under /tmp/AOD311NK-dryrun/state
//   * serves sample ODU WebUI responses from /tmp/AOD311NK-dryrun/fixtures/<scenario>
//     and validates the outgoing request shape in
//     /tmp/AOD311NK-dryrun/state/http_trace.log
//   * does not write to /etc, /usr or /www and never contacts the ODU
//
// Output shape consumed by status.js:
//   {"netstatus":{...},"datastatus":{...},"eth_link":"...","error":null}

'use strict';

let fs = require("fs");
let digest = require("digest");

let LIVE_MODE = getenv("AOD311NK_LIVE") == "1";
let FIXTURE_MODE = !LIVE_MODE;

let STAGE_DIR = getenv("AOD311NK_STAGE_DIR") || (LIVE_MODE ? "/tmp/AOD311NK" : "/tmp/AOD311NK-dryrun");
let CFG_FILE = getenv("AOD311NK_CFG_FILE") || getenv("AOD311NK_DRY_CFG") ||
	(FIXTURE_MODE ? (STAGE_DIR + "/etc/AOD311NK.conf") : "");
let CURL_BIN = getenv("AOD311NK_CURL_BIN") || "/usr/libexec/AOD311NK/curl";
let STATE_DIR = STAGE_DIR + "/state";
let TMP_DIR = STAGE_DIR + "/tmp";
let FIXTURE_DIR = getenv("AOD311NK_DRY_FIXTURES") || (STAGE_DIR + "/fixtures/connected");
let TRACE_FILE = STATE_DIR + "/http_trace.log";
let SESSION_FILE = STATE_DIR + "/session.json";

function ensure_dirs() {
	try { fs.mkdir(STAGE_DIR); } catch (e) {}
	try { fs.mkdir(STATE_DIR); } catch (e) {}
	try { fs.mkdir(TMP_DIR); } catch (e) {}
}

function read_file(path) {
	try { return fs.readfile(path); } catch (e) { return null; }
}

function sq(s) {
	let parts = split("" + s, "'");
	return "'" + join("'\\''", parts) + "'";
}

function url_escape(s) {
	s = join("-", split("" + s, "+"));
	s = join("_", split(s, "/"));
	s = join(".", split(s, "="));
	return s;
}

function sha256_hex(s) {
	return digest.sha256(s);
}

function sha256_b64(s) {
	return b64enc(hexdec(digest.sha256(s)));
}

function sha256url(s, nonce) {
	return url_escape(sha256_b64(s + ":" + nonce));
}

function random_b64(n) {
	let fd = fs.open("/dev/urandom", "r");
	let b = fd.read(n);
	fd.close();
	return b64enc(b);
}

function parse_form(body) {
	let out = {};
	let pairs = split("" + body, "&");
	for (let i = 0; i < length(pairs); i++) {
		let pair = pairs[i];
		let eq = index(pair, "=");
		if (eq >= 0)
			out[substr(pair, 0, eq)] = substr(pair, eq + 1);
		else if (pair != "")
			out[pair] = "";
	}
	return out;
}

// ---------------------------------------------------------------------------
// Configuration (dry-run file, never UCI /etc/config)
// ---------------------------------------------------------------------------

function uci_get(opt) {
	let p = fs.popen("uci -q get AOD311NK.main." + opt + " 2>/dev/null", "r");
	if (!p)
		return null;
	let raw = null;
	try { raw = p.read(4096); } catch (e) { raw = null; }
	try { p.close(); } catch (e) {}
	if (raw == null)
		return null;
	let parts = split("" + raw, "\n");
	return length(parts) > 0 ? parts[0] : "";
}

function read_cfg() {
	let cfg = {
		host: "10.100.200.1",
		username: "admin",
		password: "",
		enabled: "1"
	};

	// Live mode reads UCI /etc/config/AOD311NK. Fixture mode (and explicit
	// AOD311NK_CFG_FILE test overrides) reads the simple KEY=VALUE file.
	if (LIVE_MODE && (CFG_FILE == null || CFG_FILE == "")) {
		let host = uci_get("host");
		let user = uci_get("username");
		let pass = uci_get("password");
		let en = uci_get("enabled");
		if (host != null && host != "") cfg.host = host;
		if (user != null && user != "") cfg.username = user;
		if (pass != null) cfg.password = pass;
		if (en == "0") cfg.enabled = "0";
		return cfg;
	}

	let txt = read_file(CFG_FILE) || "";
	let lines = split(txt, "\n");
	for (let i = 0; i < length(lines); i++) {
		let line = trim(lines[i]);
		if (line == "" || substr(line, 0, 1) == "#")
			continue;
		let eq = index(line, "=");
		if (eq < 0)
			continue;
		let k = trim(substr(line, 0, eq));
		let v = trim(substr(line, eq + 1));
		if (k == "HOST" && v != "") cfg.host = v;
		else if (k == "USERNAME" && v != "") cfg.username = v;
		else if (k == "PASSWORD") cfg.password = v;
		else if (k == "ENABLED" && v != "") cfg.enabled = v;
	}
	return cfg;
}

// ---------------------------------------------------------------------------
// Session cache under /tmp/AOD311NK-dryrun/state
// ---------------------------------------------------------------------------

function load_session() {
	let s = null;
	let raw = read_file(SESSION_FILE);
	if (raw == null)
		return null;
	try { s = json(raw); } catch (e) { return null; }
	if (type(s) != "object" || s == null)
		return null;
	if (type(s.sid) != "string" || length(s.sid) == 0)
		return null;
	if (type(s.token) != "string" || length(s.token) == 0)
		return null;
	return s;
}

function save_session(s) {
	ensure_dirs();
	fs.writefile(SESSION_FILE, sprintf("%J", s));
}

function clear_session() {
	try { fs.unlink(SESSION_FILE); } catch (e) {}
}

// ---------------------------------------------------------------------------
// Fixture-mode HTTP simulation + request-shape validation
// ---------------------------------------------------------------------------

let mock_ready = false;
let mock_sid = null;
let mock_token = null;
let mock_username = "admin";

function mock_init() {
	if (mock_ready)
		return;
	mock_ready = true;
	let ok_raw = read_file(FIXTURE_DIR + "/login_ok.json");
	if (ok_raw != null) {
		try {
			let j = json(ok_raw);
			if (type(j) == "object" && j != null && int(j.result) == 0) {
				if (j.sid != null) mock_sid = "" + j.sid;
				if (j.token != null) mock_token = "" + j.token;
			}
		} catch (e) {}
	}
	let ex_raw = read_file(FIXTURE_DIR + "/login_expect.json");
	if (ex_raw != null) {
		try {
			let ex = json(ex_raw);
			if (type(ex) == "object" && ex != null && ex.username != null)
				mock_username = "" + ex.username;
		} catch (e) {}
	}
}

function trace_line(line) {
	ensure_dirs();
	let cur = read_file(TRACE_FILE) || "";
	fs.writefile(TRACE_FILE, cur + line + "\n");
}

function mock_fail(reason) {
	trace_line("CHECK_FAIL " + reason);
	return "";
}

function mock_read(name) {
	let raw = read_file(FIXTURE_DIR + "/" + name);
	if (raw == null) {
		trace_line("MISSING_FIXTURE " + name);
		return "";
	}
	return raw;
}

function valid_random_field(v) {
	// 16 random bytes -> base64 24 chars ending in "==" -> escaped to ".."
	if (type(v) != "string" || length(v) != 24)
		return false;
	if (substr(v, 22) != "..")
		return false;
	if (!match(v, /^[A-Za-z0-9._-]+$/))
		return false;
	let b64 = join("=", split(join("/", split(join("+", split(v, "-")), "_")), "."));
	try {
		let raw = b64dec(b64);
		return length(raw) == 16;
	} catch (e) {
		return false;
	}
}

function mock_request(method, path, body, content_type, cookie) {
	mock_init();

	// Browser-equivalent pre-login getRouterInfo GETs.
	if (method == "GET" && path == "main_web_app.cgi") {
		trace_line("CHECK_OK GET main_web_app.cgi (browser pre-login flow)");
		return "{\"gwmodel\":\"5G32-A\"}";
	}

	// --- nonce request -----------------------------------------------------
	if (method == "POST" && path == "login_web_app.cgi?nonce") {
		if (content_type != "application/x-www-form-urlencoded")
			return mock_fail("nonce content-type=" + content_type);
		if (body != ("userName=" + mock_username))
			return mock_fail("nonce body=" + body);
		trace_line("CHECK_OK POST login_web_app.cgi?nonce body=" + body);
		return mock_read("login_nonce.json");
	}

	// --- salt request ------------------------------------------------------
	if (method == "POST" && path == "login_web_app.cgi?salt") {
		if (content_type != "application/x-www-form-urlencoded")
			return mock_fail("salt content-type=" + content_type);
		let ex = null;
		let ex_raw = read_file(FIXTURE_DIR + "/login_expect.json");
		if (ex_raw != null) {
			try { ex = json(ex_raw); } catch (e) { ex = null; }
		}
		if (type(ex) == "object" && ex != null && ex.salt_body != null) {
			if (body != ex.salt_body)
				return mock_fail("salt body mismatch expected=" + ex.salt_body + " actual=" + body);
			trace_line("CHECK_OK POST login_web_app.cgi?salt body matches expected sha256url form");
		} else {
			trace_line("CHECK_OK POST login_web_app.cgi?salt (no expectation file)");
		}
		return mock_read("login_salt.json");
	}

	// --- login request -----------------------------------------------------
	if (method == "POST" && path == "login_web_app.cgi") {
		if (content_type != "application/x-www-form-urlencoded")
			return mock_fail("login content-type=" + content_type);
		let form = parse_form(body);
		let ex = null;
		let ex_raw = read_file(FIXTURE_DIR + "/login_expect.json");
		if (ex_raw != null) {
			try { ex = json(ex_raw); } catch (e) { ex = null; }
		}
		if (type(ex) == "object" && ex != null && type(ex.login) == "object") {
			let e = ex.login;
			let need = ["userhash", "RandomKeyhash", "response", "nonce"];
			for (let i = 0; i < length(need); i++) {
				let k = need[i];
				if (form[k] == null)
					return mock_fail("login missing field " + k);
				if (e[k] != null && form[k] != e[k])
					return mock_fail("login field " + k + " mismatch expected=" + e[k] + " actual=" + form[k]);
			}
			if (!valid_random_field(form.enckey))
				return mock_fail("login enckey invalid: " + form.enckey);
			if (!valid_random_field(form.enciv))
				return mock_fail("login enciv invalid: " + form.enciv);
			trace_line("CHECK_OK POST login_web_app.cgi static fields match; enckey/enciv random 16-byte b64url");
		} else {
			trace_line("CHECK_OK POST login_web_app.cgi (no expectation file)");
		}
		return mock_read("login_ok.json");
	}

	// Everything below requires the logged-in cookie and token.
	if (cookie == null || cookie == "")
		return mock_fail("missing Cookie sid on " + method + " " + path);
	if (mock_sid == null)
		return mock_fail("no expected sid fixture for " + path);
	if (cookie != mock_sid)
		return mock_fail("Cookie sid mismatch expected=" + mock_sid + " actual=" + cookie);

	// --- status / SIM / device GETs ---------------------------------------
	if (method == "GET" && path == "status_get_web_app.cgi") {
		trace_line("CHECK_OK GET status_get_web_app.cgi header='Cookie: sid=" + cookie + "'");
		return mock_read("status.json");
	}
	if (method == "GET" && path == "fastmile_statistics_status_web_app.cgi") {
		trace_line("CHECK_OK GET fastmile_statistics_status_web_app.cgi header='Cookie: sid=" + cookie + "'");
		return mock_read("sim.json");
	}
	if (method == "GET" && path == "device_status_web_app.cgi?getroot") {
		trace_line("CHECK_OK GET device_status_web_app.cgi?getroot header='Cookie: sid=" + cookie + "'");
		return mock_read("device.json");
	}

	// --- ubus JSON POSTs ---------------------------------------------------
	if (method == "POST" && path == "service_function_web_app.cgi") {
		if (content_type != "application/json")
			return mock_fail("ubus content-type=" + content_type);
		let req = null;
		try { req = json(body); } catch (e) {
			return mock_fail("ubus body is not JSON: " + body);
		}
		if (type(req) != "object" || req == null)
			return mock_fail("ubus body is not an object");
		if (int(req.version) != 1)
			return mock_fail("ubus version=" + req.version);
		if (req.csrf_token != mock_token)
			return mock_fail("ubus csrf_token mismatch expected=" + mock_token + " actual=" + req.csrf_token);
		if (req.interface != "Nokia.GenericService")
			return mock_fail("ubus interface=" + req.interface);
		if (req.service != "OAM")
			return mock_fail("ubus service=" + req.service);
		if (req.function == null || req.function == "")
			return mock_fail("ubus function missing");
		if (type(req.paralist) != "array")
			return mock_fail("ubus paralist not array");
		let compact_req = join("", split(sprintf("%J", req), "\n"));
		trace_line("CHECK_OK POST service_function_web_app.cgi Content-Type=application/json Cookie=sid=" + cookie + " csrf_token matches; function=" + req.function + " body=" + compact_req);
		if (req.function == "GetCAState")
			return mock_read("ubus_GetCAState.json");
		return mock_read("ubus_" + req.function + ".json");
	}

	return mock_fail("unexpected request " + method + " " + path);
}

// ---------------------------------------------------------------------------
// HTTP layer: fixture mock in dry-run stage, curl in live mode
// ---------------------------------------------------------------------------

function http_request(base, method, path, body, content_type, cookie) {
	if (FIXTURE_MODE)
		return { rc: 0, status: 200, body: mock_request(method, path, body, content_type, cookie), err: "", headers: "" };

	ensure_dirs();
	let out = TMP_DIR + "/http.body";
	let err = TMP_DIR + "/http.err";
	let hdr = TMP_DIR + "/http.hdr";
	let st = TMP_DIR + "/http.status";
	let reqf = TMP_DIR + "/http.req";
	try { fs.unlink(out); } catch (e) {}
	try { fs.unlink(err); } catch (e) {}
	try { fs.unlink(hdr); } catch (e) {}
	try { fs.unlink(st); } catch (e) {}
	try { fs.unlink(reqf); } catch (e) {}

	let cmd = CURL_BIN + " --silent --show-error --insecure --connect-timeout 5 --max-time 15" +
		" --output " + sq(out) + " --dump-header " + sq(hdr) + " --write-out '%{http_code}'";
	cmd += " --request " + (method == "POST" ? "POST" : "GET");
	cmd += " --header " + sq("Accept: application/json, text/plain, */*");
	cmd += " --header " + sq("Referer: " + base + "/");
	cmd += " --header " + sq("Origin: " + base);
	cmd += " --header " + sq("User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36");
	if (cookie != null && cookie != "")
		cmd += " --header " + sq("Cookie: sid=" + cookie);
	if (method == "POST") {
		fs.writefile(reqf, body == null ? "" : body);
		cmd += " --header " + sq("Content-Type: " + (content_type || "application/x-www-form-urlencoded"));
		cmd += " --data-binary " + sq("@" + reqf);
	}
	cmd += " " + sq(base + "/" + path) + " >" + sq(st) + " 2>" + sq(err);

	let rc = system(cmd);
	let resp = read_file(out);
	let errtxt = read_file(err);
	let hdrtxt = read_file(hdr);
	let sttxt = read_file(st);
	let status = 0;
	if (sttxt != null) {
		let t = trim("" + sttxt);
		if (t != "" && match(t, /^[0-9]+$/))
			status = int(t);
	}
	return {
		rc: rc,
		status: status,
		body: resp == null ? "" : resp,
		err: errtxt == null ? "" : errtxt,
		headers: hdrtxt == null ? "" : hdrtxt
	};
}

// ---------------------------------------------------------------------------
// ODU login: exact FWA branch mirrored from odu_webui crypto_page/odu_main.js
// ---------------------------------------------------------------------------

function form_urlencode(s) {
	// Values used here (usernames) are simple; percent-encode a few reserved
	// characters without relying on non-standard helpers.
	let out = "";
	let str = "" + s;
	for (let i = 0; i < length(str); i++) {
		let c = substr(str, i, 1);
		if (match(c, /[A-Za-z0-9._~-]/))
			out += c;
		else
			out += sprintf("%%%02X", ord(c));
	}
	return out;
}

function odu_login(cfg, base) {
	if (cfg.password == null || cfg.password == "")
		return { ok: false, error: "password not configured" };

	// 1) nonce
	let r = http_request(base, "POST", "login_web_app.cgi?nonce",
		"userName=" + form_urlencode(cfg.username),
		"application/x-www-form-urlencoded", null);
	let nonce_resp = null;
	try { nonce_resp = json(r.body); } catch (e) { nonce_resp = null; }
	if (type(nonce_resp) != "object" || nonce_resp == null || nonce_resp.nonce == null)
		return { ok: false, error: "login nonce failed" };

	let nonce = "" + nonce_resp.nonce;
	let random_key = "" + nonce_resp.randomKey;
	let iterations = int(nonce_resp.iterations);
	if (!(iterations >= 0))
		iterations = 0;

	// 2) salt: userhash=sha256url(username, nonce), nonce=base64url_escape(nonce)
	let ne = sha256url(cfg.username, nonce);
	let salt_body = "userhash=" + ne + "&nonce=" + url_escape(nonce);
	r = http_request(base, "POST", "login_web_app.cgi?salt", salt_body,
		"application/x-www-form-urlencoded", null);
	let salt_resp = null;
	try { salt_resp = json(r.body); } catch (e) { salt_resp = null; }
	let alati = null;
	if (type(salt_resp) == "object" && salt_resp != null) {
		if (type(salt_resp.data) == "object" && salt_resp.data != null && salt_resp.data.alati != null)
			alati = "" + salt_resp.data.alati;
		else if (salt_resp.alati != null)
			alati = "" + salt_resp.alati;
	}
	if (alati == null)
		return { ok: false, error: "login salt failed" };

	// 3) password response
	let j;
	if (iterations >= 1)
		j = sha256_hex(alati + cfg.password);
	else
		j = alati + cfg.password;
	for (let g = 1; g < iterations; g++)
		j = sha256_hex(hexdec(j));

	let z = sha256_b64(cfg.username + ":" + lc(j));
	let response = sha256url(z, nonce);
	let random_key_hash = sha256url(random_key, nonce);
	let enckey = url_escape(random_b64(16));
	let enciv = url_escape(random_b64(16));

	let login_body = "userhash=" + ne +
		"&RandomKeyhash=" + random_key_hash +
		"&response=" + response +
		"&nonce=" + url_escape(nonce) +
		"&enckey=" + enckey +
		"&enciv=" + enciv;

	r = http_request(base, "POST", "login_web_app.cgi", login_body,
		"application/x-www-form-urlencoded", null);
	let login_resp = null;
	try { login_resp = json(r.body); } catch (e) { login_resp = null; }
	if (type(login_resp) != "object" || login_resp == null)
		return { ok: false, error: "login failed" };

	let res = int(login_resp.result);
	if (res == -2 || (login_resp.error_msg != null && index(lc("" + login_resp.error_msg), "locked") >= 0))
		return { ok: false, error: "login failed (account temporarily locked)" };

	if (res != 0 || login_resp.sid == null || login_resp.token == null ||
	    type(login_resp.sid) != "string" || length(login_resp.sid) == 0 ||
	    type(login_resp.token) != "string" || length(login_resp.token) == 0)
		return { ok: false, error: "login failed" };

	return { ok: true, session: { sid: login_resp.sid, token: login_resp.token } };
}

// ---------------------------------------------------------------------------
// Response fetch helpers
// ---------------------------------------------------------------------------

function fetch_status(cfg, base, session) {
	let r = http_request(base, "GET", "status_get_web_app.cgi", null, null, session.sid);
	let obj = null;
	try { obj = json(r.body); } catch (e) { obj = null; }
	if (type(obj) != "object" || obj == null)
		return null;
	if (obj.error != null)
		return null;
	if (type(obj.cell_5G_stats_cfg) != "array" && type(obj.connection_status) != "array")
		return null;
	return obj;
}

function fetch_optional_json(base, session, path) {
	let r = http_request(base, "GET", path, null, null, session.sid);
	try {
		let obj = json(r.body);
		if (type(obj) == "object" && obj != null && obj.error == null)
			return obj;
	} catch (e) {}
	return {};
}

function ubus_call(base, session, fn) {
	let req = {
		version: 1,
		csrf_token: session.token,
		id: 1,
		interface: "Nokia.GenericService",
		service: "OAM",
		function: fn,
		paralist: []
	};
	let body = sprintf("%J", req);
	let r = http_request(base, "POST", "service_function_web_app.cgi", body, "application/json", session.sid);
	try {
		let obj = json(r.body);
		if (type(obj) == "object" && obj != null && int(obj.result) == 0)
			return obj;
	} catch (e) {}
	return {};
}

// ---------------------------------------------------------------------------
// Link status (same semantics as jodu5174x-data.sh eth_link_status)
// ---------------------------------------------------------------------------

function sysread(path) {
	let v = read_file(path);
	return v == null ? "" : trim(v);
}

function eth_link_status(host) {
	let line = "";
	let p = fs.popen("ip route get " + sq(host) + " 2>/dev/null | head -n1", "r");
	if (p) {
		try { line = p.read(4096) || ""; } catch (e) { line = ""; }
		try { p.close(); } catch (e) {}
	}
	let iface = "";
	let toks = split(trim(line), " ");
	for (let i = 0; i < length(toks); i++) {
		if (toks[i] == "dev" && i + 1 < length(toks)) {
			iface = toks[i + 1];
			break;
		}
	}
	if (iface == "")
		return "unknown";

	let carrier = sysread("/sys/class/net/" + iface + "/carrier");
	if (carrier == "1") {
		let speed = sysread("/sys/class/net/" + iface + "/speed");
		let duplex = sysread("/sys/class/net/" + iface + "/duplex");
		let duplex_label = duplex == "full" ? "Full" : (duplex == "half" ? "Half" : "");
		if (speed != "" && match(speed, /^[0-9]+$/) && int(speed) > 0) {
			if (duplex_label != "")
				return speed + " Mbps (" + duplex_label + ")";
			return speed + " Mbps";
		}
		return "up";
	}
	if (carrier == "0")
		return "down";
	return "unknown";
}

// ---------------------------------------------------------------------------
// Mapping ODU WebUI responses -> dashboard netstatus/datastatus shape
// ---------------------------------------------------------------------------

function is_obj(v) {
	return type(v) == "object" && v != null;
}

function is_arr(v) {
	return type(v) == "array";
}

function first_obj(arr) {
	if (is_arr(arr) && length(arr) > 0 && is_obj(arr[0]))
		return arr[0];
	return null;
}

function num_val(v) {
	if (v == null)
		return null;
	if (type(v) == "int" || type(v) == "double")
		return v;
	if (type(v) == "string") {
		let t = trim(v);
		if (t == "" || !match(t, /^-?[0-9]+$/))
			return null;
		return int(t);
	}
	return null;
}

// Signal counters use -32768 as the "not available / disconnected" sentinel.
function signal_val(v) {
	let n = num_val(v);
	if (n == null)
		return null;
	if (n == -32768)
		return null;
	return int(n);
}

function nonempty(v) {
	if (v == null)
		return null;
	if (type(v) == "string") {
		let s = trim(v);
		return s == "" ? null : s;
	}
	return v;
}

function set_if(obj, key, val) {
	if (val != null)
		obj[key] = val;
}

function norm_band(band, rat) {
	let s = nonempty(band);
	if (s == null)
		return null;
	s = "" + s;
	if (match(s, /^[0-9]+$/))
		return (rat == "lte" ? "B" : "n") + s;
	return s;
}

function fmt_uptime(v) {
	let s = num_val(v);
	if (s == null || s < 0)
		return null;
	s = int(s);
	let d = int(s / 86400);
	let h = int((s % 86400) / 3600);
	let m = int((s % 3600) / 60);
	let sec = s % 60;
	let parts = [];
	if (d > 0) parts[length(parts)] = d + "d";
	if (h > 0) parts[length(parts)] = h + "h";
	if (m > 0) parts[length(parts)] = m + "m";
	if (sec > 0 || length(parts) == 0) parts[length(parts)] = sec + "s";
	return join(" ", parts);
}

function fmt_bytes(v) {
	let n = num_val(v);
	if (n == null || n < 0)
		return null;
	let units = ["B", "KB", "MB", "GB", "TB"];
	let i = 0;
	let f = n;
	while (f >= 1024 && i < 4) {
		f = f / 1024.0;
		i++;
	}
	if (i == 0)
		return int(n) + " B";
	return sprintf("%.2f %s", f, units[i]);
}

function rank_to_mimo(v) {
	let r = signal_val(v);
	if (r == null || r <= 0)
		return null;
	return r + "x" + r;
}

function map_status(status, sim, dev, ca) {
	let n = {};

	// --- primary cell (5G preferred, else LTE) -----------------------------
	let cell5 = first_obj(status.cell_5G_stats_cfg);
	let stat5 = cell5 && is_obj(cell5.stat) ? cell5.stat : null;
	let cell4 = first_obj(status.cell_LTE_stats_cfg);
	let stat4 = cell4 && is_obj(cell4.stat) ? cell4.stat : null;

	let rsrp5 = stat5 ? signal_val(stat5.RSRPCurrent) : null;
	let rsrp4 = stat4 ? signal_val(stat4.RSRPCurrent) : null;
	let use5 = rsrp5 != null;
	let use4 = !use5 && rsrp4 != null;
	let primary = use5 ? stat5 : (use4 ? stat4 : null);
	let rat = use5 ? "nr" : "lte";

	// --- SIM / registration -------------------------------------------------
	let simcfg = first_obj(sim.sim_cfg);
	let netcfg = first_obj(sim.network_cfg);
	let sim_status = simcfg ? nonempty(simcfg.Status) : null;
	let sim_ok = false;
	if (sim_status != null) {
		// ODU's SIM Status uses "Valid" for a usable SIM; avoid substring
		// matching so values like "Not Ready" or "Invalid" stay negative.
		let ls = lc("" + sim_status);
		if (ls == "valid" || ls == "ready" || ls == "active" ||
		    ls == "normal" || ls == "registered" || ls == "available" ||
		    ls == "valid sim")
			sim_ok = true;
	}

	// ODU's own dashboard decides cellular connectivity from a valid RSRP
	// (anything other than the -32768 "not available" sentinel).
	let connected = use5 || use4;

	if (sim_ok)
		n.sim_card_state = connected ? "Attached" : "Registered";
	else if (sim_status != null && lc("" + sim_status) != "n/a")
		n.sim_card_state = "" + sim_status;
	else if (simcfg == null && connected)
		n.sim_card_state = "Attached";
	else
		n.sim_card_state = "No SIM";

	n.rrc_state = connected ? "Connected" : (sim_ok ? "Idle" : "Disconnected");
	n.operation_mode = use5 ? "5G" : (use4 ? "4G" : "No Service");

	// --- firmware/device identity + uptime ---------------------------------
	let devinfo = first_obj(dev.device_info);
	if (devinfo == null)
		devinfo = first_obj(dev.device_cfg);
	// ODU firmware returns device_status_web_app.cgi?getroot as a flat object;
	// accept that shape as well as the older nested device_info array.
	if (devinfo == null && is_obj(dev) &&
	    (dev.ModelName != null || dev.SoftwareVersion != null ||
	     dev.SerialNumber != null || dev.UpTime != null))
		devinfo = dev;
	let model = devinfo ? nonempty(devinfo.ModelName) : null;
	let swver = devinfo ? nonempty(devinfo.SoftwareVersion) : null;
	if (model == null)
		model = "5G32-A";
	n.softversion = "" + model + "_REL_" + (swver == null ? "unknown" : "" + swver);
	if (devinfo != null) {
		let up = fmt_uptime(devinfo.UpTime);
		if (up != null)
			n.connection_time = up;
	}

	// --- primary radio parameters ------------------------------------------
	if (primary != null) {
		set_if(n, "band", norm_band(primary.Band, rat));
		set_if(n, "band_width", nonempty(primary.Bandwidth));
		if (use5)
			set_if(n, "arfcn", nonempty(primary.Downlink_NR_ARFCN));
		else
			set_if(n, "arfcn", nonempty(primary.DownlinkEarfcn));
		set_if(n, "pcid", nonempty(primary.PhysicalCellID));
		set_if(n, "mimo", rank_to_mimo(primary.RankIndicator));

		// Current ODU status schema does not expose modulation/BLER fields;
		// pass them through if a firmware response ever includes them.
		let mod = nonempty(primary.Modulation);
		if (mod == null) mod = nonempty(primary.ModulationDL);
		if (mod == null) mod = nonempty(primary.DLModulation);
		set_if(n, "modulation", mod);
		let bler = num_val(primary.BLER);
		if (bler == null) bler = num_val(primary.BLERDL);
		if (bler == null) bler = num_val(primary.DownlinkBLER);
		if (bler != null) n.bler_dl = bler;

		set_if(n, "rsrp", signal_val(primary.RSRPCurrent));
		set_if(n, "rsrq", signal_val(primary.RSRQCurrent));
		set_if(n, "sinr", signal_val(primary.SNRCurrent));
	}

	// --- secondary cell (CA) ------------------------------------------------
	let ca_res = is_obj(ca.FunctionResult) ? ca.FunctionResult : null;
	let scc = null;
	if (ca_res != null) {
		scc = first_obj(ca_res.NRDLCA);
		if (scc == null)
			scc = first_obj(ca_res.NRULCA);
	}
	if (scc != null) {
		let sec_arfcn = nonempty(scc.ScellChannel);
		let sec_pcid = nonempty(scc.PhysicalCellID);
		if (sec_arfcn != null) {
			n.arfcn_sec = sec_arfcn;
			set_if(n, "band_sec", norm_band(scc.ScellBand, "nr"));
			set_if(n, "pcid_sec", sec_pcid);
			let sec_bw = nonempty(scc.ScellBandwidth);
			if (sec_bw == null) sec_bw = nonempty(scc.Bandwidth);
			set_if(n, "band_width_sec", sec_bw);
			let sec_mod = nonempty(scc.Modulation);
			if (sec_mod == null) sec_mod = nonempty(scc.ModulationDL);
			set_if(n, "modulation_sec", sec_mod);
			set_if(n, "mimo_sec", rank_to_mimo(scc.RankIndicator));
			let sbler = num_val(scc.BLER);
			if (sbler == null) sbler = num_val(scc.BLERDL);
			if (sbler != null) n.bler_dl_sec = sbler;
			set_if(n, "rsrp_sec", signal_val(scc.RSRPCurrent));
			set_if(n, "rsrq_sec", signal_val(scc.RSRQCurrent));
		}
	}

	// --- data usage (session counters) -------------------------------------
	let ds = {};
	let cs = first_obj(status.cellular_stats);
	if (cs != null) {
		let down = fmt_bytes(cs.BytesReceived);
		let up = fmt_bytes(cs.BytesSent);
		if (down != null) ds.downData = down;
		if (up != null) ds.upData = up;
	}

	return { netstatus: n, datastatus: ds };
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

function fail_json(host, msg) {
	let out = {
		netstatus: null,
		datastatus: null,
		eth_link: eth_link_status(host),
		error: msg
	};
	printf("%s\n", sprintf("%J", out));
	exit(0);
}

function main() {
	ensure_dirs();
	let cfg = read_cfg();
	let host = cfg.host || "10.100.200.1";
	let base = "https://" + host;

	if (cfg.enabled != "1")
		fail_json(host, "disabled");
	if (cfg.password == null || cfg.password == "")
		fail_json(host, "password not configured");

	let session = load_session();
	let fresh = false;
	if (session == null) {
		let lr = odu_login(cfg, base);
		if (!lr.ok)
			fail_json(host, lr.error);
		session = lr.session;
		save_session(session);
		fresh = true;
	}

	let status = fetch_status(cfg, base, session);
	if (status == null && !fresh) {
		clear_session();
		let lr = odu_login(cfg, base);
		if (!lr.ok)
			fail_json(host, lr.error);
		session = lr.session;
		save_session(session);
		fresh = true;
		status = fetch_status(cfg, base, session);
	}
	if (status == null)
		fail_json(host, "invalid response from ODU");

	let sim = fetch_optional_json(base, session, "fastmile_statistics_status_web_app.cgi");
	let dev = fetch_optional_json(base, session, "device_status_web_app.cgi?getroot");
	let ca = ubus_call(base, session, "GetCAState");

	let mapped = map_status(status, sim, dev, ca);
	let out = {
		netstatus: mapped.netstatus,
		datastatus: mapped.datastatus,
		eth_link: eth_link_status(host),
		error: null
	};
	printf("%s\n", sprintf("%J", out));
}

main();
