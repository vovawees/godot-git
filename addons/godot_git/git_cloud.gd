@tool
extends RefCounted

## Облачный модуль: Git Smart HTTP(S), GitHub REST/GraphQL API (Issues, комментарии, метки,
## удаление, ETag/304 кэширование, защита от 429, Gists, OAuth Device Flow)
## и автообновление плагина с https://github.com/vovawees/godot-git.

const GitCoreScript = preload("res://addons/godot_git/git_core.gd")
const GitConfigScript = preload("res://addons/godot_git/git_config.gd")

const GITHUB_API := "https://api.github.com"
const GITHUB_WEB := "https://github.com"
const USER_AGENT_API := "GodotGitRU/1.0 (Godot-4.8)"
const USER_AGENT_GIT := "git/2.43.0 (GodotGitRU)"


# ==============================================================================
# ПОТОКОБЕЗОПАСНЫЙ HTTPCLIENT (TLS, РЕДИРЕКТЫ, ЗАЩИТА ОТ 429)
# ==============================================================================

func http_request(method: int, url: String, extra_headers: PackedStringArray = PackedStringArray(), body: PackedByteArray = PackedByteArray(), timeout_ms: int = 35000, redirects_left: int = 5, user_agent: String = USER_AGENT_API) -> Dictionary:
	var parsed := _parse_url(url)
	if not bool(parsed["ok"]):
		return parsed

	var host := str(parsed["host"])
	var port := int(parsed["port"])
	var path := str(parsed["path"])
	var is_https := bool(parsed["https"])

	var client := HTTPClient.new()
	var tls: TLSOptions = TLSOptions.client() if is_https else null
	var err := client.connect_to_host(host, port, tls)
	if err != OK:
		return {"ok": false, "status": 0, "error": "Не удалось подключиться к %s (%d)" % [host, err]}

	var t0 := Time.get_ticks_msec()
	while client.get_status() in [HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_RESOLVING]:
		client.poll()
		if Time.get_ticks_msec() - t0 > timeout_ms:
			return {"ok": false, "status": 0, "error": "Таймаут подключения к %s" % host}
		OS.delay_msec(4)

	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		return {"ok": false, "status": 0, "error": "Соединение разорвано (%s)" % host}

	var headers := PackedStringArray([
		"User-Agent: " + user_agent,
		"Accept-Encoding: identity",
		"Connection: close",
	])
	for h in extra_headers:
		headers.append(h)

	err = client.request_raw(method, path, headers, body)
	if err != OK:
		return {"ok": false, "status": 0, "error": "Ошибка HTTP-запроса (%d)" % err}

	while client.get_status() == HTTPClient.STATUS_REQUESTING:
		client.poll()
		if Time.get_ticks_msec() - t0 > timeout_ms:
			return {"ok": false, "status": 0, "error": "Таймаут ожидания ответа"}
		OS.delay_msec(2)

	var resp_code := client.get_response_code()
	var resp_headers := client.get_response_headers_as_dictionary()
	var resp_body := PackedByteArray()

	while client.get_status() == HTTPClient.STATUS_BODY:
		client.poll()
		var chunk := client.read_response_body_chunk()
		if not chunk.is_empty():
			resp_body.append_array(chunk)
		else:
			OS.delay_msec(1)
		if Time.get_ticks_msec() - t0 > timeout_ms * 4:
			return {"ok": false, "status": resp_code, "error": "Таймаут загрузки"}

	client.close()

	if resp_code in [301, 302, 303, 307, 308] and redirects_left > 0:
		var loc := ""
		for hk in resp_headers.keys():
			if str(hk).to_lower() == "location":
				loc = str(resp_headers[hk])
				break
		if not loc.is_empty():
			if loc.begins_with("/"):
				loc = "%s://%s%s" % ["https" if is_https else "http", host, loc]
			var next_headers := PackedStringArray()
			var drop_auth := loc.contains("objects.githubusercontent.com") or loc.contains("release-assets.githubusercontent.com") or loc.contains("s3.amazonaws.com")
			for h in extra_headers:
				if drop_auth and h.to_lower().begins_with("authorization:"):
					continue
				next_headers.append(h)
			var next_method := HTTPClient.METHOD_GET if resp_code in [301, 302, 303] else method
			var next_body := PackedByteArray() if next_method == HTTPClient.METHOD_GET else body
			return http_request(next_method, loc, next_headers, next_body, timeout_ms, redirects_left - 1, user_agent)

	var is_rate_limited := resp_code == 429
	if resp_code == 403:
		for hk2 in resp_headers.keys():
			if str(hk2).to_lower() == "x-ratelimit-remaining" and int(str(resp_headers[hk2])) <= 0:
				is_rate_limited = true
				break
	if is_rate_limited:
		var retry_sec := 60
		for hk3 in resp_headers.keys():
			var kl := str(hk3).to_lower()
			if kl == "retry-after":
				retry_sec = maxi(10, int(str(resp_headers[hk3])))
				break
			elif kl == "x-ratelimit-reset":
				var reset_ts := int(str(resp_headers[hk3]))
				var now_ts := int(Time.get_unix_time_from_system())
				if reset_ts > now_ts:
					retry_sec = clampi(reset_ts - now_ts + 2, 10, 600)
		return {
			"ok": false,
			"status": resp_code,
			"rate_limited": true,
			"retry_after": retry_sec,
			"headers": resp_headers,
			"body": resp_body,
			"error": "Лимит запросов GitHub (пауза %d сек)" % retry_sec,
		}

	return {"ok": resp_code >= 200 and resp_code < 300, "status": resp_code, "headers": resp_headers, "body": resp_body}


static func _parse_url(url: String) -> Dictionary:
	var s := url.strip_edges()
	var https := true
	var port := 443
	if s.begins_with("https://"):
		s = s.substr(8)
	elif s.begins_with("http://"):
		https = false
		port = 80
		s = s.substr(7)
	else:
		return {"ok": false, "error": "URL должен начинаться с https:// или http://"}

	var slash := s.find("/")
	var host_port := s if slash < 0 else s.substr(0, slash)
	var path := "/" if slash < 0 else s.substr(slash)
	var colon := host_port.find(":")
	var host := host_port
	if colon >= 0:
		host = host_port.substr(0, colon)
		port = int(host_port.substr(colon + 1))
	return {"ok": true, "https": https, "host": host, "port": port, "path": path}


static func _git_auth_header(token: String) -> PackedStringArray:
	if token.strip_edges().is_empty():
		return PackedStringArray()
	return PackedStringArray(["Authorization: Basic " + Marshalls.utf8_to_base64("x-access-token:" + token.strip_edges())])


static func _github_headers(token: String) -> PackedStringArray:
	var h := PackedStringArray([
		"Accept: application/vnd.github+json",
		"X-GitHub-Api-Version: 2022-11-28",
		"Cache-Control: no-cache",
		"Pragma: no-cache",
	])
	if not token.strip_edges().is_empty():
		h.append("Authorization: Bearer " + token.strip_edges())
	return h


static func _json_from_resp(resp: Dictionary) -> Variant:
	var body_bytes: PackedByteArray = resp.get("body", PackedByteArray())
	var txt := body_bytes.get_string_from_utf8()
	if txt.is_empty():
		return {}
	var parsed: Variant = JSON.parse_string(txt)
	return {} if parsed == null else parsed


static func _json_dict(resp: Dictionary) -> Dictionary:
	var v: Variant = _json_from_resp(resp)
	return v as Dictionary if typeof(v) == TYPE_DICTIONARY else {}


static func _json_array(resp: Dictionary) -> Array:
	var v: Variant = _json_from_resp(resp)
	return v as Array if typeof(v) == TYPE_ARRAY else []


static func _api_error(resp: Dictionary) -> String:
	var j := _json_dict(resp)
	if j.has("message"):
		return "%s (HTTP %d)" % [str(j["message"]), int(resp.get("status", 0))]
	return str(resp.get("error", "Ошибка HTTP %d" % int(resp.get("status", 0))))


# ==============================================================================
# GIT SMART HTTP(S): PKT-LINE ЧЕРЕЗ ЧИСТЫЕ БАЙТЫ, FETCH, PUSH, ЛЁГКАЯ ПРОВЕРКА
# ==============================================================================

static func pkt_line_raw(payload: PackedByteArray) -> PackedByteArray:
	var out := ("%04x" % (payload.size() + 4)).to_ascii_buffer()
	out.append_array(payload)
	return out


static func pkt_line(text: String) -> PackedByteArray:
	return pkt_line_raw(text.to_utf8_buffer())


static func pkt_flush() -> PackedByteArray:
	return "0000".to_ascii_buffer()


static func parse_pkt_lines(data: PackedByteArray) -> Array[Dictionary]:
	var packets: Array[Dictionary] = []
	var p := 0
	while p + 4 <= data.size():
		var len_hex := data.slice(p, p + 4).get_string_from_ascii()
		if len_hex == "0000":
			packets.append({"flush": true, "data": PackedByteArray()})
			p += 4
			continue
		var pkt_len := ("0x" + len_hex).hex_to_int()
		if pkt_len < 4 or p + pkt_len > data.size():
			break
		packets.append({"flush": false, "data": data.slice(p + 4, p + pkt_len)})
		p += pkt_len
	return packets


func discover_refs(remote_url: String, service: String, token: String) -> Dictionary:
	var url := "%s/info/refs?service=%s" % [remote_url.trim_suffix("/"), service]
	var resp := http_request(HTTPClient.METHOD_GET, url, _git_auth_header(token), PackedByteArray(), 35000, 5, USER_AGENT_GIT)
	if not bool(resp["ok"]):
		var msg := "Нет доступа к репозиторию (проверьте права токена)" if int(resp.get("status", 0)) in [401, 403] else str(resp.get("error", "HTTP %d" % int(resp.get("status", 0))))
		return {
			"ok": false,
			"error": msg,
			"rate_limited": bool(resp.get("rate_limited", false)),
			"retry_after": int(resp.get("retry_after", 60)),
		}

	var refs := {}
	var caps := PackedStringArray()
	var head_symref := ""
	var seen_hdr := false
	for pkt in parse_pkt_lines(resp["body"] as PackedByteArray):
		if bool(pkt["flush"]):
			continue
		var pd: PackedByteArray = pkt["data"]
		var nul := pd.find(0)
		var head_bytes := pd if nul < 0 else pd.slice(0, nul)
		var line := head_bytes.get_string_from_utf8().strip_edges()
		if line.begins_with("# service="):
			seen_hdr = true
			continue
		if not seen_hdr and line.is_empty():
			continue
		if nul >= 0:
			caps = pd.slice(nul + 1).get_string_from_utf8().strip_edges().split(" ", false)
			for c in caps:
				if c.begins_with("symref=HEAD:"):
					head_symref = c.substr(12)
		var sp := line.find(" ")
		if sp == 40:
			var ref := line.substr(41).strip_edges()
			if not ref.ends_with("^{}"):
				refs[ref] = line.substr(0, 40)
	return {"ok": true, "refs": refs, "capabilities": caps, "head_symref": head_symref}


func check_remote_branch_oid(remote_url: String, token: String, branch: String) -> Dictionary:
	## Сверхлёгкая проверка (~400 байт) SHA-1 ветки на сервере. Не тратит квоту REST API.
	var disc := discover_refs(remote_url, "git-upload-pack", token)
	if not bool(disc["ok"]):
		return disc
	var refs: Dictionary = disc["refs"]
	return {"ok": true, "oid": str(refs.get("refs/heads/" + branch, "")), "refs": refs}


func fetch_remote(core: GitCoreScript, remote_url: String, token: String, branch: String = "", depth: int = 0) -> Dictionary:
	var disc := discover_refs(remote_url, "git-upload-pack", token)
	if not bool(disc["ok"]):
		return disc
	var refs: Dictionary = disc["refs"]
	if refs.is_empty():
		return {"ok": true, "empty_remote": true, "refs": {}}

	var want_refs: Array[String] = []
	if not branch.is_empty() and refs.has("refs/heads/" + branch):
		want_refs.append("refs/heads/" + branch)
	else:
		for r in refs.keys():
			if str(r).begins_with("refs/heads/"):
				want_refs.append(str(r))

	var wants := PackedStringArray()
	for r in want_refs:
		var oid := str(refs[r])
		if not core.object_exists(oid) and not wants.has(oid):
			wants.append(oid)

	if not wants.is_empty():
		var req := PackedByteArray()
		var caps := "multi_ack_detailed side-band-64k ofs-delta agent=git/2.43.0"
		for i in wants.size():
			req.append_array(pkt_line(("want %s %s\n" % [wants[i], caps]) if i == 0 else ("want %s\n" % wants[i])))
		if depth > 0:
			req.append_array(pkt_line("deepen %d\n" % depth))
		req.append_array(pkt_flush())

		var br: Dictionary = core.list_branches()
		var sent := {}
		var combined: Array = (br["local"] as Array) + (br["remote"] as Array)
		for item in combined:
			var hoid := str((item as Dictionary)["oid"])
			if hoid.length() == 40 and not sent.has(hoid) and core.object_exists(hoid):
				sent[hoid] = true
				req.append_array(pkt_line("have %s\n" % hoid))
				if sent.size() >= 32:
					break
		req.append_array(pkt_line("done\n"))

		var headers := _git_auth_header(token)
		headers.append("Content-Type: application/x-git-upload-pack-request")
		headers.append("Accept: application/x-git-upload-pack-result")
		var resp := http_request(HTTPClient.METHOD_POST, remote_url.trim_suffix("/") + "/git-upload-pack", headers, req, 60000, 5, USER_AGENT_GIT)
		if not bool(resp["ok"]):
			return {
				"ok": false,
				"error": "Ошибка загрузки (HTTP %d)" % int(resp.get("status", 0)),
				"rate_limited": bool(resp.get("rate_limited", false)),
				"retry_after": int(resp.get("retry_after", 60)),
			}

		var pack := PackedByteArray()
		var err_msg := ""
		for pkt in parse_pkt_lines(resp["body"] as PackedByteArray):
			if bool(pkt["flush"]):
				continue
			var d: PackedByteArray = pkt["data"]
			if d.is_empty():
				continue
			if d[0] == 1:
				pack.append_array(d.slice(1))
			elif d[0] == 3:
				err_msg += d.slice(1).get_string_from_utf8()
		if not err_msg.is_empty():
			return {"ok": false, "error": err_msg.strip_edges()}
		if not pack.is_empty():
			var unp: Dictionary = core.unpack_packfile(pack)
			if not bool(unp["ok"]):
				return unp

	for r in want_refs:
		core.update_ref("refs/remotes/origin/" + r.trim_prefix("refs/heads/"), str(refs[r]))
	return {"ok": true, "empty_remote": false, "refs": refs, "head_symref": disc["head_symref"]}


func clone_or_attach_project(core: GitCoreScript, remote_url: String, token: String, branch: String, depth: int, overwrite_files: bool) -> Dictionary:
	if not core.is_git_repo():
		core.init_repo(branch if not branch.is_empty() else "main")
	var f := fetch_remote(core, remote_url, token, branch, depth)
	if not bool(f["ok"]):
		return f
	if bool(f.get("empty_remote", false)):
		return {"ok": true, "empty_remote": true}

	var refs: Dictionary = f["refs"]
	var target := branch
	if target.is_empty() or not refs.has("refs/heads/" + target):
		var sym := str(f.get("head_symref", "")).trim_prefix("refs/heads/")
		if not sym.is_empty() and refs.has("refs/heads/" + sym):
			target = sym
		else:
			for r in refs.keys():
				if str(r).begins_with("refs/heads/"):
					target = str(r).trim_prefix("refs/heads/")
					break

	var tip := str(refs.get("refs/heads/" + target, ""))
	if not tip.is_empty():
		core.update_ref("refs/heads/" + target, tip)
		core._write_text(core.git_dir().path_join("HEAD"), "ref: refs/heads/%s\n" % target)
		if overwrite_files:
			var co: Dictionary = core.checkout_oid(tip, false)
			if not bool(co["ok"]):
				return co
		else:
			core.build_index_from_working_tree_matching_oid(tip)
	return {"ok": true, "branch": target, "oid": tip}


func push_branch(core: GitCoreScript, remote_url: String, token: String, branch: String, force: bool = false) -> Dictionary:
	var local_ref := "refs/heads/" + branch
	var local_oid: String = core.resolve_ref(local_ref)
	if local_oid.is_empty():
		return {"ok": false, "error": "Локальная ветка '%s' пуста" % branch}

	var disc := discover_refs(remote_url, "git-receive-pack", token)
	if not bool(disc["ok"]):
		return disc
	var remote_refs: Dictionary = disc["refs"]
	var server_caps: PackedStringArray = disc.get("capabilities", PackedStringArray())
	var old_oid := str(remote_refs.get(local_ref, GitCoreScript.ZERO_OID))
	if old_oid == local_oid:
		return {"ok": true, "up_to_date": true}

	if old_oid != GitCoreScript.ZERO_OID and not force:
		if not core.object_exists(old_oid) or core.find_lca(local_oid, old_oid) != old_oid:
			return {"ok": false, "need_pull": true, "error": "На сервере есть новые коммиты — сначала нажмите Получить"}

	var known := PackedStringArray()
	if not force:
		for r in remote_refs.values():
			known.append(str(r))

	var obj_oids: PackedStringArray = core.collect_missing_objects(local_oid, known)
	var pack: PackedByteArray = core.build_packfile(obj_oids)

	var cap_list := "report-status"
	if server_caps.has("side-band-64k"):
		cap_list += " side-band-64k"
	cap_list += " agent=git/2.43.0\n"

	var cmd := PackedByteArray()
	cmd.append_array(("%s %s %s" % [old_oid, local_oid, local_ref]).to_utf8_buffer())
	cmd.append(0)
	cmd.append_array(cap_list.to_utf8_buffer())

	var req := PackedByteArray()
	req.append_array(pkt_line_raw(cmd))
	req.append_array(pkt_flush())
	req.append_array(pack)

	var headers := _git_auth_header(token)
	headers.append("Content-Type: application/x-git-receive-pack-request")
	headers.append("Accept: application/x-git-receive-pack-result")
	var resp := http_request(HTTPClient.METHOD_POST, remote_url.trim_suffix("/") + "/git-receive-pack", headers, req, 90000, 5, USER_AGENT_GIT)
	if not bool(resp["ok"]):
		var berr := (resp.get("body", PackedByteArray()) as PackedByteArray).get_string_from_utf8().strip_edges().substr(0, 200)
		var extra := (": " + berr) if not berr.is_empty() else ""
		return {"ok": false, "error": "Ошибка Push (HTTP %d)%s" % [int(resp.get("status", 0)), extra]}

	var report := ""
	for pkt in parse_pkt_lines(resp["body"] as PackedByteArray):
		if bool(pkt["flush"]):
			continue
		var d: PackedByteArray = pkt["data"]
		if d.is_empty():
			continue
		if d[0] == 1:
			for sub in parse_pkt_lines(d.slice(1)):
				if not bool(sub["flush"]):
					var sub_data: PackedByteArray = sub["data"]
					report += sub_data.get_string_from_utf8()
		elif d[0] == 3:
			return {"ok": false, "error": d.slice(1).get_string_from_utf8().strip_edges()}
		else:
			report += d.get_string_from_utf8()

	if report.contains("ng "):
		return {"ok": false, "error": "Сервер отклонил Push: " + report.strip_edges()}
	core.update_ref("refs/remotes/origin/" + branch, local_oid)
	return {"ok": true, "pushed_objects": obj_oids.size(), "oid": local_oid}


# ==============================================================================
# GITHUB REST + GRAPHQL API (AUTH, REPOS, ISSUES, COMMENTS, GISTS, SELF-UPDATE)
# ==============================================================================

func verify_github_token(token: String) -> Dictionary:
	var r := http_request(HTTPClient.METHOD_GET, GITHUB_API + "/user", _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var u := _json_dict(r)
	var email := str(u.get("email", "")) if u.get("email") != null else ""
	if email.is_empty():
		var er := http_request(HTTPClient.METHOD_GET, GITHUB_API + "/user/emails", _github_headers(token))
		if bool(er["ok"]):
			for item in _json_array(er):
				var ed: Dictionary = item
				if bool(ed.get("primary", false)):
					email = str(ed.get("email", ""))
					break
	return {
		"ok": true,
		"login": str(u.get("login", "")),
		"name": str(u.get("name", "")) if u.get("name") != null else str(u.get("login", "")),
		"email": email,
		"avatar_url": str(u.get("avatar_url", "")),
	}


func start_oauth_device_flow(client_id: String) -> Dictionary:
	var body := ("client_id=%s&scope=repo%%20gist" % client_id.uri_encode()).to_utf8_buffer()
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_WEB + "/login/device/code", PackedStringArray(["Accept: application/json", "Content-Type: application/x-www-form-urlencoded"]), body)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	if j.has("error"):
		return {"ok": false, "error": str(j.get("error_description", j["error"]))}
	return {"ok": true, "data": j}


func poll_oauth_device_flow(client_id: String, device_code: String) -> Dictionary:
	var body := ("client_id=%s&device_code=%s&grant_type=urn:ietf:params:oauth:grant-type:device_code" % [client_id.uri_encode(), device_code.uri_encode()]).to_utf8_buffer()
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_WEB + "/login/oauth/access_token", PackedStringArray(["Accept: application/json", "Content-Type: application/x-www-form-urlencoded"]), body)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	if j.has("access_token"):
		return {"ok": true, "done": true, "token": str(j["access_token"]), "refresh_token": str(j.get("refresh_token", ""))}
	var ec := str(j.get("error", ""))
	if ec == "authorization_pending" or ec == "slow_down":
		return {"ok": true, "done": false}
	return {"ok": false, "error": str(j.get("error_description", ec))}


func list_user_repos(token: String, page: int = 1) -> Dictionary:
	var url := "%s/user/repos?affiliation=owner,collaborator,organization_member&sort=updated&per_page=100&page=%d" % [GITHUB_API, page]
	var r := http_request(HTTPClient.METHOD_GET, url, _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var repos: Array[Dictionary] = []
	for item in _json_array(r):
		var d: Dictionary = item
		repos.append({
			"full_name": str(d.get("full_name", "")),
			"name": str(d.get("name", "")),
			"private": bool(d.get("private", false)),
			"default_branch": str(d.get("default_branch", "main")),
			"clone_url": str(d.get("clone_url", "")),
			"description": str(d.get("description", "")) if d.get("description") != null else "",
		})
	return {"ok": true, "repos": repos}


func create_github_repo(token: String, repo_name: String, description: String, is_private: bool) -> Dictionary:
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var payload := JSON.stringify({"name": repo_name, "description": description, "private": is_private, "auto_init": false}).to_utf8_buffer()
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_API + "/user/repos", h, payload)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var item := _json_dict(r)
	return {
		"ok": true,
		"full_name": str(item.get("full_name", "")),
		"clone_url": str(item.get("clone_url", "")),
		"default_branch": str(item.get("default_branch", "main")),
	}


func inspect_repo_empty_or_boilerplate(token: String, full_name: String) -> Dictionary:
	var info_r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s" % [GITHUB_API, full_name], _github_headers(token))
	if not bool(info_r["ok"]):
		return {"ok": false, "error": _api_error(info_r)}
	var info := _json_dict(info_r)
	var def_br := str(info.get("default_branch", "main"))
	var cont_r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/contents" % [GITHUB_API, full_name], _github_headers(token))
	if int(cont_r.get("status", 0)) == 404:
		return {"ok": true, "empty": true, "boilerplate_only": true, "default_branch": def_br, "clone_url": str(info.get("clone_url", ""))}
	if not bool(cont_r["ok"]):
		return {"ok": false, "error": _api_error(cont_r)}
	var items := _json_array(cont_r)
	return {
		"ok": true,
		"empty": items.is_empty(),
		"boilerplate_only": GitConfigScript.is_boilerplate_only(items),
		"default_branch": def_br,
		"clone_url": str(info.get("clone_url", "")),
	}


static func parse_issue_dict(d: Dictionary) -> Dictionary:
	var usr: Dictionary = d.get("user", {}) if typeof(d.get("user")) == TYPE_DICTIONARY else {}
	var lbls := PackedStringArray()
	if typeof(d.get("labels")) == TYPE_ARRAY:
		for l in (d["labels"] as Array):
			if typeof(l) == TYPE_DICTIONARY:
				lbls.append(str((l as Dictionary).get("name", "")))
	return {
		"number": int(d.get("number", 0)),
		"node_id": str(d.get("node_id", "")),
		"title": str(d.get("title", "")),
		"body": str(d.get("body", "")) if d.get("body") != null else "",
		"state": str(d.get("state", "open")),
		"user": str(usr.get("login", "")),
		"comments": int(d.get("comments", 0)),
		"labels": lbls,
		"created_at": str(d.get("created_at", "")).substr(0, 10),
		"html_url": str(d.get("html_url", "")),
	}


func list_issues(token: String, full_name: String, state: String = "open") -> Dictionary:
	return list_issues_conditional(token, full_name, state, "")


func list_issues_conditional(token: String, full_name: String, state: String = "open", etag: String = "") -> Dictionary:
	var h := _github_headers(token)
	if not etag.is_empty():
		h.append("If-None-Match: " + etag)
	var r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/issues?state=%s&sort=updated&direction=desc&per_page=60" % [GITHUB_API, full_name, state], h)
	if int(r.get("status", 0)) == 304:
		return {"ok": true, "not_modified": true}
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r), "rate_limited": bool(r.get("rate_limited", false))}
	var new_etag := ""
	var rh: Dictionary = r.get("headers", {})
	for hk in rh.keys():
		if str(hk).to_lower() == "etag":
			new_etag = str(rh[hk])
			break
	var out: Array[Dictionary] = []
	for it in _json_array(r):
		var d: Dictionary = it
		if not d.has("pull_request"):
			out.append(parse_issue_dict(d))
	return {"ok": true, "not_modified": false, "etag": new_etag, "issues": out}


func create_issue(token: String, full_name: String, title: String, body_txt: String, labels: PackedStringArray = PackedStringArray()) -> Dictionary:
	var payload := {"title": title, "body": body_txt}
	if not labels.is_empty():
		payload["labels"] = Array(labels)
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var r := http_request(HTTPClient.METHOD_POST, "%s/repos/%s/issues" % [GITHUB_API, full_name], h, JSON.stringify(payload).to_utf8_buffer())
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	return {"ok": true, "issue": parse_issue_dict(_json_dict(r))}


func update_issue(token: String, full_name: String, number: int, fields: Dictionary) -> Dictionary:
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var r := http_request(HTTPClient.METHOD_PATCH, "%s/repos/%s/issues/%d" % [GITHUB_API, full_name, number], h, JSON.stringify(fields).to_utf8_buffer())
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	return {"ok": true, "issue": parse_issue_dict(_json_dict(r))}


func delete_issue_graphql(token: String, node_id: String) -> Dictionary:
	if node_id.is_empty():
		return {"ok": false, "error": "Отсутствует node_id задачи"}
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var gql := {"query": "mutation($id: ID!) { deleteIssue(input: {issueId: $id}) { clientMutationId } }", "variables": {"id": node_id}}
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_API + "/graphql", h, JSON.stringify(gql).to_utf8_buffer())
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	if j.has("errors"):
		var errs: Array = j["errors"] as Array if typeof(j["errors"]) == TYPE_ARRAY else []
		var msg := str((errs[0] as Dictionary).get("message", "Ошибка GraphQL")) if not errs.is_empty() else "Нет прав на удаление"
		return {"ok": false, "error": msg}
	return {"ok": true}


func list_issue_comments(token: String, full_name: String, number: int) -> Dictionary:
	return list_issue_comments_conditional(token, full_name, number, "")


func list_issue_comments_conditional(token: String, full_name: String, number: int, etag: String = "") -> Dictionary:
	var h := _github_headers(token)
	if not etag.is_empty():
		h.append("If-None-Match: " + etag)
	var r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/issues/%d/comments?per_page=100" % [GITHUB_API, full_name, number], h)
	if int(r.get("status", 0)) == 304:
		return {"ok": true, "not_modified": true}
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var new_etag := ""
	var rh: Dictionary = r.get("headers", {})
	for hk in rh.keys():
		if str(hk).to_lower() == "etag":
			new_etag = str(rh[hk])
			break
	var out: Array[Dictionary] = []
	for item in _json_array(r):
		var c: Dictionary = item
		var u: Dictionary = c.get("user", {}) if typeof(c.get("user")) == TYPE_DICTIONARY else {}
		out.append({
			"id": int(c.get("id", 0)),
			"user": str(u.get("login", "")),
			"body": str(c.get("body", "")),
			"created_at": str(c.get("created_at", "")).substr(0, 16).replace("T", " "),
		})
	return {"ok": true, "not_modified": false, "etag": new_etag, "comments": out}


func add_issue_comment(token: String, full_name: String, number: int, body_txt: String) -> Dictionary:
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var r := http_request(HTTPClient.METHOD_POST, "%s/repos/%s/issues/%d/comments" % [GITHUB_API, full_name, number], h, JSON.stringify({"body": body_txt}).to_utf8_buffer())
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var c := _json_dict(r)
	var u: Dictionary = c.get("user", {}) if typeof(c.get("user")) == TYPE_DICTIONARY else {}
	return {
		"ok": true,
		"comment": {
			"id": int(c.get("id", 0)),
			"user": str(u.get("login", "")),
			"body": str(c.get("body", "")),
			"created_at": str(c.get("created_at", "")).substr(0, 16).replace("T", " "),
		},
	}


func update_issue_comment(token: String, full_name: String, comment_id: int, body_txt: String) -> Dictionary:
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var r := http_request(HTTPClient.METHOD_PATCH, "%s/repos/%s/issues/comments/%d" % [GITHUB_API, full_name, comment_id], h, JSON.stringify({"body": body_txt}).to_utf8_buffer())
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var c := _json_dict(r)
	return {"ok": true, "body": str(c.get("body", body_txt))}


func delete_issue_comment(token: String, full_name: String, comment_id: int) -> Dictionary:
	var r := http_request(HTTPClient.METHOD_DELETE, "%s/repos/%s/issues/comments/%d" % [GITHUB_API, full_name, comment_id], _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	return {"ok": true}


func list_repo_labels(token: String, full_name: String) -> Dictionary:
	var r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/labels?per_page=50" % [GITHUB_API, full_name], _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var names := PackedStringArray()
	for it in _json_array(r):
		var nm := str((it as Dictionary).get("name", ""))
		if not nm.is_empty():
			names.append(nm)
	return {"ok": true, "labels": names}


func list_gists(token: String) -> Dictionary:
	var r := http_request(HTTPClient.METHOD_GET, GITHUB_API + "/gists?per_page=40", _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var out: Array[Dictionary] = []
	for g in _json_array(r):
		var gd: Dictionary = g
		var fd: Dictionary = gd.get("files", {}) if typeof(gd.get("files")) == TYPE_DICTIONARY else {}
		out.append({
			"id": str(gd.get("id", "")),
			"description": str(gd.get("description", "")) if gd.get("description") != null else "",
			"public": bool(gd.get("public", false)),
			"files": PackedStringArray(fd.keys()),
			"html_url": str(gd.get("html_url", "")),
		})
	return {"ok": true, "gists": out}


func create_gist(token: String, filename: String, content: String, description: String, is_public: bool) -> Dictionary:
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var payload := JSON.stringify({"description": description, "public": is_public, "files": {filename: {"content": content}}}).to_utf8_buffer()
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_API + "/gists", h, payload)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	return {
		"ok": true,
		"id": str(j.get("id", "")),
		"html_url": str(j.get("html_url", "")),
		"gist": {
			"id": str(j.get("id", "")),
			"description": description,
			"public": is_public,
			"files": PackedStringArray([filename]),
			"html_url": str(j.get("html_url", "")),
		},
	}


func check_plugin_update(token: String, current_version: String, update_repo: String) -> Dictionary:
	var h := _github_headers(token)
	var rel_r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/releases/latest" % [GITHUB_API, update_repo], h)
	if bool(rel_r["ok"]):
		var rel := _json_dict(rel_r)
		var tag := str(rel.get("tag_name", "")).trim_prefix("v")
		if not tag.is_empty():
			return {"ok": true, "has_update": _is_newer_version(tag, current_version), "latest_version": tag, "zip_url": str(rel.get("zipball_url", ""))}

	for cfg_path in ["addons/godot_git/plugin.cfg", "plugin.cfg"]:
		var cr := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/contents/%s" % [GITHUB_API, update_repo, cfg_path], h)
		if bool(cr["ok"]):
			var raw_b64 := str(_json_dict(cr).get("content", "")).replace("\n", "")
			var txt := Marshalls.base64_to_raw(raw_b64).get_string_from_utf8()
			var cfg := ConfigFile.new()
			if cfg.parse(txt) == OK:
				var rv := str(cfg.get_value("plugin", "version", current_version)).trim_prefix("v")
				var info_r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s" % [GITHUB_API, update_repo], h)
				var def_br := str(_json_dict(info_r).get("default_branch", "main")) if bool(info_r["ok"]) else "main"
				return {"ok": true, "has_update": _is_newer_version(rv, current_version), "latest_version": rv, "zip_url": "%s/repos/%s/zipball/%s" % [GITHUB_API, update_repo, def_br]}
	return {"ok": false, "error": "Не удалось проверить обновления в %s" % update_repo}


func download_and_install_update(token: String, zip_url: String, target_addon_dir: String) -> Dictionary:
	var r := http_request(HTTPClient.METHOD_GET, zip_url, _github_headers(token), PackedByteArray(), 60000)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var tmp_zip := ProjectSettings.globalize_path("user://godot_git_update.zip")
	var tf := FileAccess.open(tmp_zip, FileAccess.WRITE)
	if tf == null:
		return {"ok": false, "error": "Не удалось записать временный ZIP"}
	tf.store_buffer(r["body"] as PackedByteArray)
	tf.close()

	var zr := ZIPReader.new()
	if zr.open(tmp_zip) != OK:
		return {"ok": false, "error": "Не удалось открыть архив"}
	var updated := 0
	for ep in zr.get_files():
		if ep.ends_with("/"):
			continue
		var rel := ""
		var idx := ep.find("/addons/godot_git/")
		if idx >= 0:
			rel = ep.substr(idx + 18)
		else:
			var sl := ep.find("/")
			if sl >= 0:
				rel = ep.substr(sl + 1)
		if rel.is_empty() or rel.begins_with("."):
			continue
		if rel.ends_with(".gd") or rel == "plugin.cfg":
			var dst := target_addon_dir.path_join(rel)
			DirAccess.make_dir_recursive_absolute(dst.get_base_dir())
			var wf := FileAccess.open(dst, FileAccess.WRITE)
			if wf != null:
				wf.store_buffer(zr.read_file(ep))
				wf.close()
				updated += 1
	zr.close()
	DirAccess.remove_absolute(tmp_zip)
	return {"ok": updated > 0, "updated_files": updated, "error": "" if updated > 0 else "Файлы плагина не найдены"}


static func _is_newer_version(rv: String, lv: String) -> bool:
	var a := rv.split(".")
	var b := lv.split(".")
	for i in maxi(a.size(), b.size()):
		var va := int(a[i]) if i < a.size() else 0
		var vb := int(b[i]) if i < b.size() else 0
		if va != vb:
			return va > vb
	return false
