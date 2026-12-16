@tool
extends RefCounted

## Облачный модуль: Git Smart HTTP(S) (clone/fetch/push, pkt-line, side-band-64k, depth=1),
## GitHub REST API (OAuth Device Flow, PAT, приватные репо, Issues, Gists, ZIP-восстановление),
## и автообновление плагина из https://github.com/vovawees/godot-git.

const GitCoreScript = preload("res://addons/godot_git/git_core.gd")
const GitConfigScript = preload("res://addons/godot_git/git_config.gd")

const GITHUB_API := "https://api.github.com"
const GITHUB_WEB := "https://github.com"
const USER_AGENT_API := "GodotGitRU/1.0 (Godot-4.8)"
const USER_AGENT_GIT := "git/2.43.0 (GodotGitRU)"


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
		return {"ok": false, "status": 0, "error": "Не удалось подключиться к %s (код %d)" % [host, err]}

	var t0 := Time.get_ticks_msec()
	while client.get_status() in [HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_RESOLVING]:
		client.poll()
		if Time.get_ticks_msec() - t0 > timeout_ms:
			return {"ok": false, "status": 0, "error": "Таймаут подключения к %s" % host}
		OS.delay_msec(8)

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
		return {"ok": false, "status": 0, "error": "Ошибка отправки HTTP-запроса (%d)" % err}

	while client.get_status() == HTTPClient.STATUS_REQUESTING:
		client.poll()
		if Time.get_ticks_msec() - t0 > timeout_ms:
			return {"ok": false, "status": 0, "error": "Таймаут ожидания ответа от сервера"}
		OS.delay_msec(6)

	var resp_code := client.get_response_code()
	var resp_headers := client.get_response_headers_as_dictionary()
	var resp_body := PackedByteArray()

	while client.get_status() == HTTPClient.STATUS_BODY:
		client.poll()
		var chunk := client.read_response_body_chunk()
		if not chunk.is_empty():
			resp_body.append_array(chunk)
		else:
			OS.delay_msec(3)
		if Time.get_ticks_msec() - t0 > timeout_ms * 4:
			return {"ok": false, "status": resp_code, "error": "Таймаут загрузки данных"}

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
	var basic := Marshalls.utf8_to_base64("x-access-token:" + token.strip_edges())
	return PackedStringArray(["Authorization: Basic " + basic])


static func _github_headers(token: String) -> PackedStringArray:
	var h := PackedStringArray([
		"Accept: application/vnd.github+json",
		"X-GitHub-Api-Version: 2022-11-28",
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
# GIT SMART HTTP(S): PKT-LINE (ЧЕРЕЗ ЧИСТЫЕ БАЙТЫ), SIDE-BAND-64K, FETCH, PUSH
# ==============================================================================

static func pkt_line_raw(payload: PackedByteArray) -> PackedByteArray:
	var hdr := ("%04x" % (payload.size() + 4)).to_ascii_buffer()
	var out := PackedByteArray()
	out.append_array(hdr)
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
	var base := remote_url.trim_suffix("/")
	var url := "%s/info/refs?service=%s" % [base, service]
	var resp := http_request(HTTPClient.METHOD_GET, url, _git_auth_header(token), PackedByteArray(), 35000, 5, USER_AGENT_GIT)
	if not bool(resp["ok"]):
		var msg := "Ошибка доступа к репозиторию (HTTP %d)" % int(resp.get("status", 0))
		if int(resp.get("status", 0)) in [401, 403]:
			msg = "Нет доступа к репозиторию — проверьте права токена"
		return {"ok": false, "error": str(resp.get("error", msg)), "status": int(resp.get("status", 0))}

	var pkts := parse_pkt_lines(resp["body"] as PackedByteArray)
	var refs := {}
	var caps := PackedStringArray()
	var head_symref := ""
	var seen_service_hdr := false

	for pkt in pkts:
		if bool(pkt["flush"]):
			continue
		var pkt_data: PackedByteArray = pkt["data"]
		var nul_pos := pkt_data.find(0)
		var head_bytes := pkt_data if nul_pos < 0 else pkt_data.slice(0, nul_pos)
		var line := head_bytes.get_string_from_utf8().strip_edges()

		if line.begins_with("# service="):
			seen_service_hdr = true
			continue
		if not seen_service_hdr and line.is_empty():
			continue

		if nul_pos >= 0:
			var cap_str := pkt_data.slice(nul_pos + 1).get_string_from_utf8().strip_edges()
			caps = cap_str.split(" ", false)
			for c in caps:
				if c.begins_with("symref=HEAD:"):
					head_symref = c.substr(12)

		var sp := line.find(" ")
		if sp == 40:
			var oid := line.substr(0, 40)
			var ref := line.substr(41).strip_edges()
			if not ref.ends_with("^{}"):
				refs[ref] = oid

	return {"ok": true, "refs": refs, "capabilities": caps, "head_symref": head_symref}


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
			var rs := str(r)
			if rs.begins_with("refs/heads/"):
				want_refs.append(rs)

	var wants := PackedStringArray()
	for r in want_refs:
		var oid := str(refs[r])
		if not core.object_exists(oid) and not wants.has(oid):
			wants.append(oid)

	if not wants.is_empty():
		var req := PackedByteArray()
		var caps := "multi_ack_detailed side-band-64k ofs-delta agent=git/2.43.0"
		for i in wants.size():
			if i == 0:
				req.append_array(pkt_line("want %s %s\n" % [wants[i], caps]))
			else:
				req.append_array(pkt_line("want %s\n" % wants[i]))
		if depth > 0:
			req.append_array(pkt_line("deepen %d\n" % depth))
		req.append_array(pkt_flush())

		var br: Dictionary = core.list_branches()
		var sent_haves := {}
		var combined_branches: Array = (br["local"] as Array) + (br["remote"] as Array)
		for item in combined_branches:
			var bdict: Dictionary = item
			var hoid := str(bdict["oid"])
			if hoid.length() == 40 and not sent_haves.has(hoid) and core.object_exists(hoid):
				sent_haves[hoid] = true
				req.append_array(pkt_line("have %s\n" % hoid))
				if sent_haves.size() >= 32:
					break
		req.append_array(pkt_line("done\n"))

		var headers := _git_auth_header(token)
		headers.append("Content-Type: application/x-git-upload-pack-request")
		headers.append("Accept: application/x-git-upload-pack-result")
		var post_url := remote_url.trim_suffix("/") + "/git-upload-pack"
		var resp := http_request(HTTPClient.METHOD_POST, post_url, headers, req, 60000, 5, USER_AGENT_GIT)
		if not bool(resp["ok"]):
			var body_err := (resp.get("body", PackedByteArray()) as PackedByteArray).get_string_from_utf8().strip_edges().substr(0, 180)
			return {"ok": false, "error": "Ошибка скачивания объектов (HTTP %d) %s" % [int(resp.get("status", 0)), body_err]}

		var pack_bytes := PackedByteArray()
		var err_msg := ""
		for pkt in parse_pkt_lines(resp["body"] as PackedByteArray):
			if bool(pkt["flush"]):
				continue
			var d: PackedByteArray = pkt["data"]
			if d.is_empty():
				continue
			var band := d[0]
			if band == 1:
				pack_bytes.append_array(d.slice(1))
			elif band == 3:
				err_msg += d.slice(1).get_string_from_utf8()

		if not err_msg.is_empty():
			return {"ok": false, "error": err_msg.strip_edges()}
		if not pack_bytes.is_empty():
			var unp: Dictionary = core.unpack_packfile(pack_bytes)
			if not bool(unp["ok"]):
				return unp

	for r in want_refs:
		var short := r.trim_prefix("refs/heads/")
		core.update_ref("refs/remotes/origin/" + short, str(refs[r]))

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
	var target_branch := branch
	if target_branch.is_empty() or not refs.has("refs/heads/" + target_branch):
		var sym := str(f.get("head_symref", "")).trim_prefix("refs/heads/")
		if not sym.is_empty() and refs.has("refs/heads/" + sym):
			target_branch = sym
		else:
			for r in refs.keys():
				var rs := str(r)
				if rs.begins_with("refs/heads/"):
					target_branch = rs.trim_prefix("refs/heads/")
					break

	var tip_oid := str(refs.get("refs/heads/" + target_branch, ""))
	if not tip_oid.is_empty():
		core.update_ref("refs/heads/" + target_branch, tip_oid)
		core._write_text(core.git_dir().path_join("HEAD"), "ref: refs/heads/%s\n" % target_branch)
		if overwrite_files:
			var co: Dictionary = core.checkout_oid(tip_oid, false)
			if not bool(co["ok"]):
				return co
		else:
			core.build_index_from_working_tree_matching_oid(tip_oid)
	return {"ok": true, "branch": target_branch, "oid": tip_oid}


func push_branch(core: GitCoreScript, remote_url: String, token: String, branch: String, force: bool = false) -> Dictionary:
	var local_ref := "refs/heads/" + branch
	var local_oid: String = core.resolve_ref(local_ref)
	if local_oid.is_empty():
		return {"ok": false, "error": "Локальная ветка '%s' не найдена или пуста" % branch}

	var disc := discover_refs(remote_url, "git-receive-pack", token)
	if not bool(disc["ok"]):
		return disc
	var remote_refs: Dictionary = disc["refs"]
	var server_caps: PackedStringArray = disc.get("capabilities", PackedStringArray())
	var old_oid := str(remote_refs.get(local_ref, GitCoreScript.ZERO_OID))

	if old_oid == local_oid:
		return {"ok": true, "up_to_date": true}

	if old_oid != GitCoreScript.ZERO_OID and not force:
		if not core.object_exists(old_oid):
			return {"ok": false, "need_pull": true, "error": "На сервере есть новые коммиты — сначала нажмите Pull"}
		if core.find_lca(local_oid, old_oid) != old_oid:
			return {"ok": false, "need_pull": true, "error": "История разошлась с сервером — выполните Pull или Force Push"}

	var known_tips := PackedStringArray()
	if not force:
		for r in remote_refs.values():
			known_tips.append(str(r))

	var obj_oids: PackedStringArray = core.collect_missing_objects(local_oid, known_tips)
	var pack_bytes: PackedByteArray = core.build_packfile(obj_oids)

	# Строим команду strictly через PackedByteArray + байт 0x00 (без \u0000 в String!)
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
	req.append_array(pack_bytes)

	var headers := _git_auth_header(token)
	headers.append("Content-Type: application/x-git-receive-pack-request")
	headers.append("Accept: application/x-git-receive-pack-result")
	var post_url := remote_url.trim_suffix("/") + "/git-receive-pack"
	var resp := http_request(HTTPClient.METHOD_POST, post_url, headers, req, 90000, 5, USER_AGENT_GIT)
	if not bool(resp["ok"]):
		var body_err := (resp.get("body", PackedByteArray()) as PackedByteArray).get_string_from_utf8().strip_edges().substr(0, 220)
		var extra := (": " + body_err) if not body_err.is_empty() else ""
		return {"ok": false, "error": "Ошибка отправки Push (HTTP %d)%s" % [int(resp.get("status", 0)), extra]}

	var report_txt := ""
	for pkt in parse_pkt_lines(resp["body"] as PackedByteArray):
		if bool(pkt["flush"]):
			continue
		var d: PackedByteArray = pkt["data"]
		if d.is_empty():
			continue
		var band := d[0]
		if band == 1:
			for sub in parse_pkt_lines(d.slice(1)):
				if not bool(sub["flush"]):
					var sub_data: PackedByteArray = sub["data"]
					report_txt += sub_data.get_string_from_utf8()
		elif band == 3:
			return {"ok": false, "error": d.slice(1).get_string_from_utf8().strip_edges()}
		else:
			report_txt += d.get_string_from_utf8()

	if report_txt.contains("unpack ok") and report_txt.contains("ok " + local_ref):
		core.update_ref("refs/remotes/origin/" + branch, local_oid)
		return {"ok": true, "pushed_objects": obj_oids.size(), "oid": local_oid}

	if report_txt.contains("ng "):
		return {"ok": false, "error": "Сервер отклонил Push: " + report_txt.strip_edges()}
	core.update_ref("refs/remotes/origin/" + branch, local_oid)
	return {"ok": true, "pushed_objects": obj_oids.size(), "oid": local_oid}


# ==============================================================================
# GITHUB REST API + OAUTH DEVICE FLOW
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
	var h := PackedStringArray(["Accept: application/json", "Content-Type: application/x-www-form-urlencoded"])
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_WEB + "/login/device/code", h, body)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	if j.has("error"):
		return {"ok": false, "error": str(j.get("error_description", j["error"]))}
	return {"ok": true, "data": j}


func poll_oauth_device_flow(client_id: String, device_code: String) -> Dictionary:
	var body := ("client_id=%s&device_code=%s&grant_type=urn:ietf:params:oauth:grant-type:device_code" % [client_id.uri_encode(), device_code.uri_encode()]).to_utf8_buffer()
	var h := PackedStringArray(["Accept: application/json", "Content-Type: application/x-www-form-urlencoded"])
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_WEB + "/login/oauth/access_token", h, body)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	if j.has("access_token"):
		return {"ok": true, "done": true, "token": str(j["access_token"]), "refresh_token": str(j.get("refresh_token", ""))}
	var err_code := str(j.get("error", ""))
	if err_code == "authorization_pending" or err_code == "slow_down":
		return {"ok": true, "done": false, "slow_down": err_code == "slow_down"}
	return {"ok": false, "error": str(j.get("error_description", err_code))}


func list_user_repos(token: String, page: int = 1) -> Dictionary:
	var url := "%s/user/repos?affiliation=owner,collaborator,organization_member&sort=updated&per_page=100&page=%d" % [GITHUB_API, page]
	var r := http_request(HTTPClient.METHOD_GET, url, _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var arr := _json_array(r)
	var repos: Array[Dictionary] = []
	for item in arr:
		var d: Dictionary = item
		repos.append({
			"full_name": str(d.get("full_name", "")),
			"name": str(d.get("name", "")),
			"private": bool(d.get("private", false)),
			"default_branch": str(d.get("default_branch", "main")),
			"clone_url": str(d.get("clone_url", "")),
			"description": str(d.get("description", "")) if d.get("description") != null else "",
			"size_kb": int(d.get("size", 0)),
			"updated_at": str(d.get("updated_at", "")),
		})
	return {"ok": true, "repos": repos}


func create_github_repo(token: String, repo_name: String, description: String, is_private: bool) -> Dictionary:
	var payload := JSON.stringify({"name": repo_name, "description": description, "private": is_private, "auto_init": false}).to_utf8_buffer()
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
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
	var is_bp: bool = GitConfigScript.is_boilerplate_only(items)
	return {
		"ok": true,
		"empty": items.is_empty(),
		"boilerplate_only": is_bp,
		"default_branch": def_br,
		"clone_url": str(info.get("clone_url", "")),
		"items": items,
	}


# ==============================================================================
# ISSUES И GISTS
# ==============================================================================

func list_issues(token: String, full_name: String, state: String = "open") -> Dictionary:
	var url := "%s/repos/%s/issues?state=%s&per_page=50" % [GITHUB_API, full_name, state]
	var r := http_request(HTTPClient.METHOD_GET, url, _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var out: Array[Dictionary] = []
	for it in _json_array(r):
		var d: Dictionary = it
		if d.has("pull_request"):
			continue
		var usr: Dictionary = d.get("user", {}) if typeof(d.get("user")) == TYPE_DICTIONARY else {}
		out.append({
			"number": int(d.get("number", 0)),
			"title": str(d.get("title", "")),
			"body": str(d.get("body", "")) if d.get("body") != null else "",
			"state": str(d.get("state", "open")),
			"user": str(usr.get("login", "")),
			"comments": int(d.get("comments", 0)),
			"html_url": str(d.get("html_url", "")),
		})
	return {"ok": true, "issues": out}


func create_issue(token: String, full_name: String, title: String, body_txt: String) -> Dictionary:
	var payload := JSON.stringify({"title": title, "body": body_txt}).to_utf8_buffer()
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var r := http_request(HTTPClient.METHOD_POST, "%s/repos/%s/issues" % [GITHUB_API, full_name], h, payload)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	return {"ok": true, "number": int(j.get("number", 0)), "html_url": str(j.get("html_url", ""))}


func set_issue_state(token: String, full_name: String, number: int, state: String) -> Dictionary:
	var payload := JSON.stringify({"state": state}).to_utf8_buffer()
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var r := http_request(HTTPClient.METHOD_PATCH, "%s/repos/%s/issues/%d" % [GITHUB_API, full_name, number], h, payload)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	return {"ok": true}


func list_gists(token: String) -> Dictionary:
	var r := http_request(HTTPClient.METHOD_GET, GITHUB_API + "/gists?per_page=40", _github_headers(token))
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var out: Array[Dictionary] = []
	for g in _json_array(r):
		var gd: Dictionary = g
		var files_dict: Dictionary = gd.get("files", {}) if typeof(gd.get("files")) == TYPE_DICTIONARY else {}
		out.append({
			"id": str(gd.get("id", "")),
			"description": str(gd.get("description", "")) if gd.get("description") != null else "",
			"public": bool(gd.get("public", false)),
			"files": PackedStringArray(files_dict.keys()),
			"html_url": str(gd.get("html_url", "")),
		})
	return {"ok": true, "gists": out}


func create_gist(token: String, filename: String, content: String, description: String, is_public: bool) -> Dictionary:
	var payload := JSON.stringify({
		"description": description,
		"public": is_public,
		"files": {filename: {"content": content}},
	}).to_utf8_buffer()
	var h := _github_headers(token)
	h.append("Content-Type: application/json")
	var r := http_request(HTTPClient.METHOD_POST, GITHUB_API + "/gists", h, payload)
	if not bool(r["ok"]):
		return {"ok": false, "error": _api_error(r)}
	var j := _json_dict(r)
	return {"ok": true, "id": str(j.get("id", "")), "html_url": str(j.get("html_url", ""))}


# ==============================================================================
# АВТООБНОВЛЕНИЕ ПЛАГИНА ИЗ https://github.com/vovawees/godot-git
# ==============================================================================

func check_plugin_update(token: String, current_version: String, update_repo: String) -> Dictionary:
	var h := _github_headers(token)
	var rel_r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/releases/latest" % [GITHUB_API, update_repo], h)
	if bool(rel_r["ok"]):
		var rel := _json_dict(rel_r)
		var tag := str(rel.get("tag_name", "")).trim_prefix("v")
		var zip_url := str(rel.get("zipball_url", ""))
		if not tag.is_empty():
			return {
				"ok": true,
				"has_update": _is_newer_version(tag, current_version),
				"latest_version": tag,
				"zip_url": zip_url,
				"notes": str(rel.get("body", "")),
			}

	for cfg_path in ["addons/godot_git/plugin.cfg", "plugin.cfg"]:
		var cr := http_request(HTTPClient.METHOD_GET, "%s/repos/%s/contents/%s" % [GITHUB_API, update_repo, cfg_path], h)
		if bool(cr["ok"]):
			var cj := _json_dict(cr)
			var raw_b64 := str(cj.get("content", "")).replace("\n", "")
			var txt := Marshalls.base64_to_raw(raw_b64).get_string_from_utf8()
			var cfg := ConfigFile.new()
			if cfg.parse(txt) == OK:
				var rv := str(cfg.get_value("plugin", "version", current_version)).trim_prefix("v")
				var info_r := http_request(HTTPClient.METHOD_GET, "%s/repos/%s" % [GITHUB_API, update_repo], h)
				var def_br := "main"
				if bool(info_r["ok"]):
					def_br = str(_json_dict(info_r).get("default_branch", "main"))
				return {
					"ok": true,
					"has_update": _is_newer_version(rv, current_version),
					"latest_version": rv,
					"zip_url": "%s/repos/%s/zipball/%s" % [GITHUB_API, update_repo, def_br],
					"notes": "Обновление из ветки %s" % def_br,
				}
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
		return {"ok": false, "error": "Не удалось открыть архив обновления"}

	var files := zr.get_files()
	var updated_count := 0
	for entry_path in files:
		if entry_path.ends_with("/"):
			continue
		var rel := ""
		var idx_addon := entry_path.find("/addons/godot_git/")
		if idx_addon >= 0:
			rel = entry_path.substr(idx_addon + 18)
		else:
			var first_slash := entry_path.find("/")
			if first_slash >= 0:
				rel = entry_path.substr(first_slash + 1)
		if rel.is_empty() or rel.begins_with("."):
			continue
		if rel.ends_with(".gd") or rel == "plugin.cfg":
			var bytes := zr.read_file(entry_path)
			var dst := target_addon_dir.path_join(rel)
			DirAccess.make_dir_recursive_absolute(dst.get_base_dir())
			var wf := FileAccess.open(dst, FileAccess.WRITE)
			if wf != null:
				wf.store_buffer(bytes)
				wf.close()
				updated_count += 1
	zr.close()
	DirAccess.remove_absolute(tmp_zip)
	if updated_count == 0:
		return {"ok": false, "error": "В архиве не найдены файлы плагина"}
	return {"ok": true, "updated_files": updated_count}


static func _is_newer_version(remote_v: String, local_v: String) -> bool:
	var a := remote_v.split(".")
	var b := local_v.split(".")
	var n := maxi(a.size(), b.size())
	for i in n:
		var va := int(a[i]) if i < a.size() else 0
		var vb := int(b[i]) if i < b.size() else 0
		if va != vb:
			return va > vb
	return false
