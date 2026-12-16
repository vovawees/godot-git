@tool
extends EditorPlugin

## Главный модуль плагина Godot Git (RU) для Godot 4.8.
## Регистрирует EditorDock в левой панели, контекстное меню FileSystem/ScriptEditor,
## безопасную перезагрузку сцен/скриптов и фоновую автосинхронизацию.

const GitConfigScript = preload("res://addons/godot_git/git_config.gd")
const GitCoreScript = preload("res://addons/godot_git/git_core.gd")
const GitCloudScript = preload("res://addons/godot_git/git_cloud.gd")
const GitDockScript = preload("res://addons/godot_git/git_dock.gd")


class GitContextMenu extends EditorContextMenuPlugin:
	var on_action: Callable

	func _init(p_cb: Callable) -> void:
		on_action = p_cb

	func _get_menu_options(data: Dictionary[StringName, Variant]) -> void:
		if data.has(&"selected_files"):
			var files: PackedStringArray = data[&"selected_files"]
			if files.is_empty(): return
			add_context_menu_item("Git: Индексировать (Stage)", on_action.bind("ctx_stage", files))
			add_context_menu_item("Git: Смотреть Diff", on_action.bind("ctx_diff", files))
			add_context_menu_item("Git: Откатить файл", on_action.bind("ctx_discard", files))
			add_context_menu_item("GitHub: Отправить в Gist", on_action.bind("ctx_gist_files", files))
		elif data.has(&"selected_resource"):
			var res: Variant = data[&"selected_resource"]
			if res is Script:
				var scr: Script = res as Script
				add_context_menu_item("GitHub: Отправить скрипт в Gist", on_action.bind("ctx_gist_script", PackedStringArray([scr.resource_path])))


var _cfg: GitConfigScript
var _core: GitCoreScript
var _cloud: GitCloudScript
var _dock: EditorDock
var _dock_ui: GitDockScript
var _ctx_fs: GitContextMenu
var _ctx_script: GitContextMenu

var _bg_timer: Timer
var _last_bg_fetch_ts: int = 0
var _active_task_id: int = -1
var _is_busy: bool = false
var _bg_task_id: int = -1
var _bg_running: bool = false
var _bg_backoff_until_ts: int = 0

func _enter_tree() -> void:
	_cfg = GitConfigScript.new()
	_cfg.load_all()
	_core = GitCoreScript.new(_cfg.get_project_root())
	_cloud = GitCloudScript.new()

	_dock_ui = GitDockScript.new(_cfg, _cloud)
	_dock_ui.action_requested.connect(_on_ui_action)

	_dock = EditorDock.new()
	_dock.title = "Git"
	_dock.dock_icon = _build_git_icon()
	_dock.default_slot = EditorDock.DOCK_SLOT_LEFT_UL
	_dock.available_layouts = EditorDock.DOCK_LAYOUT_ALL | EditorDock.DOCK_LAYOUT_MAIN_SCREEN
	_dock.add_child(_dock_ui)
	add_dock(_dock)

	_ctx_fs = GitContextMenu.new(_on_context_menu_action)
	_ctx_script = GitContextMenu.new(_on_context_menu_action)
	add_context_menu_plugin(EditorContextMenuPlugin.CONTEXT_SLOT_FILESYSTEM, _ctx_fs)
	add_context_menu_plugin(EditorContextMenuPlugin.CONTEXT_SLOT_SCRIPT_EDITOR, _ctx_script)

	var se := EditorInterface.get_script_editor()
	if se != null: se.editor_script_changed.connect(_on_active_script_changed)
	resource_saved.connect(_on_resource_saved)

	_bg_timer = Timer.new()
	_bg_timer.wait_time = 5.0
	_bg_timer.one_shot = false
	_bg_timer.timeout.connect(_on_bg_timer_tick)
	add_child(_bg_timer)
	_bg_timer.start()

	call_deferred("_startup_sequence")


func _exit_tree() -> void:
	if _bg_task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_bg_task_id)
		_bg_task_id = -1
	if _active_task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_active_task_id)
		_active_task_id = -1
	if _ctx_fs != null: remove_context_menu_plugin(_ctx_fs); _ctx_fs = null
	if _ctx_script != null: remove_context_menu_plugin(_ctx_script); _ctx_script = null
	var se := EditorInterface.get_script_editor()
	if se != null and se.editor_script_changed.is_connected(_on_active_script_changed):
		se.editor_script_changed.disconnect(_on_active_script_changed)
	if resource_saved.is_connected(_on_resource_saved):
		resource_saved.disconnect(_on_resource_saved)
	if _bg_timer != null: _bg_timer.queue_free(); _bg_timer = null
	if _dock != null: remove_dock(_dock); _dock.queue_free(); _dock = null
	_dock_ui = null


func _startup_sequence() -> void:
	_log("Плагин Godot Git (RU) v%s запущен (%s)" % [GitConfigScript.PLUGIN_VERSION, OS.get_name()])
	_dock_ui.sync_settings_to_ui()

	if _cfg.is_project_configured() and not _core.is_git_repo():
		if _cfg.is_logged_in() and _cfg.auto_bootstrap_zip:
			_dock_ui.show_zip_bootstrap_banner(true, "Проект настроен на %s, идёт автосинхронизация..." % _cfg.repo_full_name)
			_do_bootstrap_zip(false)
		else:
			_dock_ui.show_zip_bootstrap_banner(true, "Проект настроен для %s, но локальной папки .git нет." % _cfg.repo_full_name)
	else:
		_refresh_local_views()

	if _cfg.auto_check_updates:
		_do_check_plugin_update(true)


func _run_async(status_msg: String, work: Callable, on_done: Callable) -> bool:
	if _is_busy:
		_dock_ui.set_status_text("Дождитесь завершения текущей операции...", true)
		return false
	_is_busy = true
	_dock_ui.set_busy(true, status_msg)
	_active_task_id = WorkerThreadPool.add_task(func() -> void:
		var res: Variant = work.call()
		_finish_async.call_deferred(res, on_done)
	)
	return true


func _finish_async(res: Variant, on_done: Callable) -> void:
	if _active_task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_active_task_id)
		_active_task_id = -1
	_is_busy = false
	if not is_inside_tree() or _dock_ui == null: return
	_dock_ui.set_busy(false, "")
	on_done.call(res)


func _on_ui_action(action: String, payload: Dictionary) -> void:
	match action:
		"refresh_all":
			_refresh_local_views()
			if _cfg.is_logged_in() and _cfg.is_project_configured() and _core.is_git_repo():
				_do_fetch(false)
		"smart_sync": _do_smart_sync()
		"pull": _do_pull()
		"push": _do_push(bool(payload.get("force", false)))
		"stage_all":
			_core.stage_all(_cfg.large_file_limit_mb, false)
			_refresh_local_views()
		"unstage_all":
			var st := _core.get_status(_cfg.large_file_limit_mb)
			var arr := PackedStringArray()
			for it in (st["staged"] as Array): arr.append(str((it as Dictionary)["path"]))
			if not arr.is_empty(): _core.unstage_files(arr)
			_refresh_local_views()
		"stage_file":
			_core.stage_files(PackedStringArray([str(payload["path"])]))
			_refresh_local_views()
		"unstage_file":
			_core.unstage_files(PackedStringArray([str(payload["path"])]))
			_refresh_local_views()
		"discard_file":
			_core.discard_files(PackedStringArray([str(payload["path"])]))
			_reload_godot_after_fs_change(); _refresh_local_views()
		"show_diff":
			var d := _core.diff_file(str(payload["path"]), bool(payload.get("staged", false)))
			_dock_ui.show_diff_result(str(payload["path"]), d)
		"resolve_conflict":
			_core.resolve_conflict(str(payload["path"]), str(payload["choice"]))
			_reload_godot_after_fs_change(); _refresh_local_views()
		"fill_auto_commit_msg":
			var st_auto := _core.get_status(_cfg.large_file_limit_mb)
			_dock_ui.set_commit_message(GitConfigScript.generate_smart_commit_message(st_auto))
		"commit":
			_do_commit(str(payload["message"]), bool(payload.get("and_push", true)))
		"checkout_branch": _do_checkout_branch(str(payload["name"]), bool(payload.get("remote", false)))
		"checkout_oid": _do_checkout_oid(str(payload["oid"]))
		"create_branch":
			var cb := _core.create_branch(str(payload["name"]), str(payload.get("oid", "")))
			_report_op(cb, "Ветка создана: " + str(payload["name"])); _refresh_local_views()
		"create_and_checkout_branch":
			var cb2 := _core.create_branch(str(payload["name"]), "")
			if bool(cb2["ok"]): _core.checkout_branch(str(payload["name"]), false)
			_report_op(cb2, "Создана и открыта ветка: " + str(payload["name"])); _refresh_local_views()
		"delete_branch":
			var db := _core.delete_branch(str(payload["name"]))
			_report_op(db, "Ветка удалена"); _refresh_local_views()
		"merge_branch": _do_merge_branch(str(payload["name"]), bool(payload.get("remote", false)))
		"create_tag":
			var ct := _core.create_tag(str(payload["name"]))
			_report_op(ct, "Тег создан: " + str(payload["name"])); _refresh_local_views()
		"login_token": _do_verify_login(str(payload["token"]))
		"logout": _cfg.clear_auth(); _dock_ui.sync_settings_to_ui(); _log("Выполнен выход из GitHub")
		"start_oauth": _do_start_oauth(str(payload["client_id"]))
		"poll_oauth": _do_poll_oauth(str(payload["client_id"]), str(payload["device_code"]))
		"load_repos": _do_load_repos()
		"create_and_link_repo": _do_create_and_link_repo(str(payload["name"]), str(payload["description"]), bool(payload["private"]))
		"inspect_and_link_repo": _do_inspect_repo(payload)
		"execute_link_repo": _do_execute_link_repo(payload["repo"] as Dictionary, str(payload["mode"]))
		"bootstrap_zip": _do_bootstrap_zip(bool(payload.get("overwrite", true)))
		"load_gists": _do_load_gists()
		"create_gist": _do_create_gist(payload)
		"grab_current_script_for_gist": _grab_script_to_gist()
		"regen_gitignore": _cfg.ensure_godot_git_files(true); _log("Файлы .gitignore и .gitattributes обновлены"); _refresh_local_views()
		"private_settings_saved": _dock_ui.sync_settings_to_ui(); _log("Приватные настройки сохранены")
		"project_settings_saved": _dock_ui.sync_settings_to_ui(); _log("Настройки проекта сохранены")
		"check_plugin_update": _do_check_plugin_update(false)
		"install_plugin_update": _do_install_plugin_update()


func _on_context_menu_action(action: String, files: PackedStringArray) -> void:
	var root := _cfg.get_project_root()
	var rels := PackedStringArray()
	for f in files:
		var abs_p := ProjectSettings.globalize_path(f).simplify_path()
		if abs_p.begins_with(root + "/"): rels.append(abs_p.substr(root.length() + 1))

	if action == "ctx_stage" and not rels.is_empty():
		_core.stage_files(rels); _refresh_local_views(); _dock.make_visible()
	elif action == "ctx_diff" and not rels.is_empty():
		_dock_ui.show_diff_result(rels[0], _core.diff_file(rels[0], false)); _dock.make_visible()
	elif action == "ctx_discard" and not rels.is_empty():
		_core.discard_files(rels); _reload_godot_after_fs_change(); _refresh_local_views()
	elif (action == "ctx_gist_files" or action == "ctx_gist_script") and not files.is_empty():
		_dock_ui.fill_gist_editor(files[0].get_file(), FileAccess.get_file_as_string(files[0])); _dock.make_visible()


func _refresh_local_views() -> void:
	if _dock_ui == null: return
	_dock_ui.sync_settings_to_ui()
	if not _core.is_git_repo():
		_dock_ui.update_status_view({}, {"ahead": 0, "behind": 0})
		_dock_ui.update_history_view({"current": _cfg.default_branch, "local": [], "remote": []}, [])
		return
	var st := _core.get_status(_cfg.large_file_limit_mb)
	var br := _core.list_branches()
	var commits := _core.get_log("", 60)
	var cur_br := str(st.get("branch", _cfg.default_branch))
	var rem_oid := _core.resolve_ref("refs/remotes/origin/" + cur_br)
	var ab := _core.get_ahead_behind(str(st.get("head_oid", "")), rem_oid)
	_dock_ui.update_status_view(st, ab)
	_dock_ui.update_history_view(br, commits)
	_update_active_script_gutter()


func _do_commit(raw_msg: String, and_push: bool) -> void:
	if not _core.is_git_repo(): _core.init_repo(_cfg.default_branch)
	var st := _core.get_status(_cfg.large_file_limit_mb)
	if (st["staged"] as Array).is_empty():
		_core.stage_all(_cfg.large_file_limit_mb, false)
		st = _core.get_status(_cfg.large_file_limit_mb)

	var msg := raw_msg.strip_edges()
	if msg.is_empty():
		msg = GitConfigScript.generate_smart_commit_message(st)

	var res := _core.commit(msg, _cfg.get_commit_author_name(), _cfg.get_commit_author_email())
	if not bool(res["ok"]):
		if and_push and str(res.get("error", "")).contains("Нет индексированных"):
			_do_push(false)
			return
		_report_op(res, ""); return
	_cfg.push_recent_commit(msg)
	_dock_ui.clear_commit_message()
	_log("Коммит (%s): %s" % [str(res["oid"]).substr(0, 7), msg])
	_refresh_local_views()
	if and_push: _do_push(false)


func _do_fetch(silent: bool) -> void:
	if not _cfg.is_logged_in() or not _cfg.is_project_configured(): return
	var url := _cfg.remote_url; var tok := _cfg.github_token
	var br := str(_core.get_head_state().get("branch", _cfg.default_branch))
	var depth := _cfg.get_effective_depth()
	_run_async("Проверка сервера..." if not silent else "", func() -> Dictionary:
		return _cloud.fetch_remote(_core, url, tok, br, depth)
	, func(res: Dictionary) -> void:
		_last_bg_fetch_ts = int(Time.get_unix_time_from_system())
		if bool(res["ok"]):
			if not silent: _log("Сервер проверен (%s)" % br)
			_refresh_local_views()
			if _cfg.auto_pull_when_clean:
				var st := _core.get_status(_cfg.large_file_limit_mb)
				var rem_oid := _core.resolve_ref("refs/remotes/origin/" + br)
				var ab := _core.get_ahead_behind(str(st.get("head_oid", "")), rem_oid)
				if bool(st["clean"]) and int(ab["behind"]) > 0:
					_log("Найдены обновления (%d), авто-Pull..." % int(ab["behind"])); _do_pull()
		elif not silent:
			_report_op(res, "")
	)


func _do_pull() -> void:
	if not _cfg.is_logged_in() or not _cfg.is_project_configured():
		_dock_ui.set_status_text("Сначала войдите в GitHub и подключите репозиторий", true); return
	_save_editor_before_fs_op()
	var url := _cfg.remote_url; var tok := _cfg.github_token
	var br := str(_core.get_head_state().get("branch", _cfg.default_branch))
	var depth := _cfg.get_effective_depth()
	var an := _cfg.get_commit_author_name(); var ae := _cfg.get_commit_author_email()
	_run_async("Получение изменений с GitHub...", func() -> Dictionary:
		if not _core.is_git_repo(): return _cloud.clone_or_attach_project(_core, url, tok, br, depth, true)
		var f := _cloud.fetch_remote(_core, url, tok, br, depth)
		if not bool(f["ok"]): return f
		var rem_oid := _core.resolve_ref("refs/remotes/origin/" + br)
		if rem_oid.is_empty(): return {"ok": true, "kind": "up_to_date"}
		return _core.merge_commit_oid(rem_oid, an, ae, "origin/" + br)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			if str(res.get("kind", "")) == "up_to_date": _log("У вас уже актуальная версия")
			else: _log("Проект обновлён с GitHub"); _reload_godot_after_fs_change()
		else: _report_op(res, ""); _reload_godot_after_fs_change()
		_refresh_local_views()
	)


func _do_push(force: bool) -> void:
	if not _cfg.is_logged_in() or not _cfg.is_project_configured():
		_dock_ui.set_status_text("Сначала войдите в GitHub и подключите репозиторий", true); return
	var url := _cfg.remote_url; var tok := _cfg.github_token
	var br := str(_core.get_head_state().get("branch", _cfg.default_branch))
	_run_async("Отправка на GitHub...", func() -> Dictionary:
		return _cloud.push_branch(_core, url, tok, br, force)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			if bool(res.get("up_to_date", false)): _log("Всё уже отправлено — изменений нет")
			else: _log("Отправлено на GitHub (объектов: %d)" % int(res.get("pushed_objects", 0)))
		else: _report_op(res, "")
		_refresh_local_views()
	)


func _do_smart_sync() -> void:
	if not _cfg.is_logged_in() or not _cfg.is_project_configured():
		_dock_ui.set_status_text("Войдите в GitHub и подключите репозиторий", true); return
	_save_editor_before_fs_op()
	var url := _cfg.remote_url; var tok := _cfg.github_token
	var br := str(_core.get_head_state().get("branch", _cfg.default_branch))
	var depth := _cfg.get_effective_depth()
	var an := _cfg.get_commit_author_name(); var ae := _cfg.get_commit_author_email()
	_run_async("Синхронизация с GitHub...", func() -> Dictionary:
		if not _core.is_git_repo(): return _cloud.clone_or_attach_project(_core, url, tok, br, depth, false)
		var f := _cloud.fetch_remote(_core, url, tok, br, depth)
		if not bool(f["ok"]): return f
		var rem_oid := _core.resolve_ref("refs/remotes/origin/" + br)
		var pulled := false
		if not rem_oid.is_empty():
			var m := _core.merge_commit_oid(rem_oid, an, ae, "origin/" + br)
			if not bool(m["ok"]): return m
			pulled = str(m.get("kind", "")) != "up_to_date"
		var p := _cloud.push_branch(_core, url, tok, br, false)
		p["pulled"] = pulled
		return p
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			if bool(res.get("pulled", false)): _reload_godot_after_fs_change()
			_log("Синхронизация завершена")
		else: _report_op(res, "")
		_refresh_local_views()
	)


func _do_checkout_branch(bname: String, from_remote: bool) -> void:
	_save_editor_before_fs_op()
	var res := _core.checkout_branch(bname, from_remote)
	_report_op(res, "Ветка: " + bname)
	if bool(res["ok"]): _reload_godot_after_fs_change()
	_refresh_local_views()


func _do_checkout_oid(oid: String) -> void:
	_save_editor_before_fs_op()
	var res := _core.checkout_oid(oid, true)
	_report_op(res, "Открыт коммит: " + oid.substr(0, 7))
	if bool(res["ok"]): _reload_godot_after_fs_change()
	_refresh_local_views()


func _do_merge_branch(bname: String, from_remote: bool) -> void:
	_save_editor_before_fs_op()
	var oid := _core.resolve_ref(("refs/remotes/origin/" + bname) if from_remote else ("refs/heads/" + bname))
	if oid.is_empty(): _dock_ui.set_status_text("Коммит ветки не найден", true); return
	var res := _core.merge_commit_oid(oid, _cfg.get_commit_author_name(), _cfg.get_commit_author_email(), bname)
	_report_op(res, "Слияние с '%s' выполнено" % bname)
	_reload_godot_after_fs_change(); _refresh_local_views()


func _do_verify_login(token: String) -> void:
	if token.is_empty(): return
	_run_async("Проверка токена GitHub...", func() -> Dictionary:
		return _cloud.verify_github_token(token)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			_cfg.github_token = token; _cfg.github_login = str(res["login"])
			if _cfg.author_name.is_empty(): _cfg.author_name = str(res["name"])
			if _cfg.author_email.is_empty(): _cfg.author_email = str(res["email"])
			_cfg.github_avatar_url = str(res["avatar_url"]); _cfg.save_private()
			_log("Вход выполнен: @" + _cfg.github_login); _dock_ui.sync_settings_to_ui()
			if _cfg.is_project_configured() and not _core.is_git_repo() and _cfg.auto_bootstrap_zip: _do_bootstrap_zip(false)
			elif not _cfg.is_project_configured(): _do_load_repos()
		else: _report_op(res, "")
	)


func _do_start_oauth(client_id: String) -> void:
	_run_async("Запрос кода авторизации...", func() -> Dictionary: return _cloud.start_oauth_device_flow(client_id)
	, func(res: Dictionary) -> void:
		if not bool(res["ok"]): _report_op(res, ""); return
		var d: Dictionary = res["data"]
		_dock_ui.show_oauth_device_code(str(d.get("user_code", "")), str(d.get("verification_uri", "https://github.com/login/device")), client_id, str(d.get("device_code", "")), float(d.get("interval", 5)))
	)


func _do_poll_oauth(client_id: String, device_code: String) -> void:
	if _is_busy: return
	_run_async("", func() -> Dictionary: return _cloud.poll_oauth_device_flow(client_id, device_code)
	, func(r: Dictionary) -> void:
		if not bool(r["ok"]): _dock_ui.stop_oauth_polling(); _report_op(r, ""); return
		if bool(r.get("done", false)): _dock_ui.stop_oauth_polling(); _cfg.github_refresh_token = str(r.get("refresh_token", "")); _do_verify_login(str(r["token"]))
	)


func _do_load_repos() -> void:
	if not _cfg.is_logged_in(): _dock_ui.set_status_text("Сначала войдите в GitHub", true); return
	var tok := _cfg.github_token
	_run_async("Загрузка репозиториев...", func() -> Dictionary: return _cloud.list_user_repos(tok, 1)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			var repos: Array = res.get("repos", [])
			_dock_ui.set_repos_list(repos); _log("Репозиториев: %d" % repos.size())
		else: _report_op(res, "")
	)


func _do_create_and_link_repo(rname: String, desc: String, is_priv: bool) -> void:
	if not _cfg.is_logged_in(): _dock_ui.set_status_text("Сначала войдите в GitHub", true); return
	var tok := _cfg.github_token
	_run_async("Создание репозитория...", func() -> Dictionary: return _cloud.create_github_repo(tok, rname, desc, is_priv)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			_log("Создан репозиторий: " + str(res["full_name"]))
			_do_execute_link_repo({"full_name": str(res["full_name"]), "clone_url": str(res["clone_url"]), "default_branch": str(res["default_branch"])}, "force_init")
		else: _report_op(res, "")
	)


func _do_inspect_repo(repo: Dictionary) -> void:
	var tok := _cfg.github_token; var fn := str(repo["full_name"])
	_run_async("Проверка %s..." % fn, func() -> Dictionary: return _cloud.inspect_repo_empty_or_boilerplate(tok, fn)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]): _dock_ui.show_link_choice_dialog(repo, res)
		else: _report_op(res, "")
	)


func _do_execute_link_repo(repo: Dictionary, mode: String) -> void:
	_cfg.repo_full_name = str(repo.get("full_name", "")); _cfg.remote_url = str(repo.get("clone_url", ""))
	_cfg.default_branch = str(repo.get("default_branch", "main"))
	if _cfg.default_branch.is_empty(): _cfg.default_branch = "main"
	if _cfg.auto_generate_gitignore: _cfg.ensure_godot_git_files(false)
	_cfg.save_project()
	var tok := _cfg.github_token; var url := _cfg.remote_url; var br := _cfg.default_branch
	var depth := _cfg.get_effective_depth(); var an := _cfg.get_commit_author_name(); var ae := _cfg.get_commit_author_email(); var lim := _cfg.large_file_limit_mb
	_run_async("Настройка %s..." % _cfg.repo_full_name, func() -> Dictionary:
		if mode == "force_init":
			_core.init_repo(br); _core.stage_all(lim, false)
			var st := _core.get_status(lim)
			if not (st["staged"] as Array).is_empty():
				var cr := _core.commit("Начальный коммит проекта", an, ae)
				if not bool(cr["ok"]): return cr
			elif str(_core.get_head_state().get("oid", "")).is_empty():
				return {"ok": false, "error": "Нет файлов для отправки"}
			return _cloud.push_branch(_core, url, tok, br, true)
		elif mode == "pull_overwrite": return _cloud.clone_or_attach_project(_core, url, tok, br, depth, true)
		else: return _cloud.clone_or_attach_project(_core, url, tok, br, depth, false)
	, func(res: Dictionary) -> void:
		_dock_ui.close_wizard()
		_report_op(res, "Репозиторий %s подключён!" % _cfg.repo_full_name)
		_reload_godot_after_fs_change(); _refresh_local_views()
	)


func _do_bootstrap_zip(overwrite: bool) -> void:
	var tok := _cfg.github_token; var url := _cfg.remote_url; var br := _cfg.default_branch; var depth := _cfg.get_effective_depth()
	_run_async("Синхронизация с %s..." % _cfg.repo_full_name, func() -> Dictionary:
		return _cloud.clone_or_attach_project(_core, url, tok, br, depth, overwrite)
	, func(res: Dictionary) -> void:
		_dock_ui.show_zip_bootstrap_banner(false)
		_report_op(res, "ZIP-проект синхронизирован!")
		if overwrite: _reload_godot_after_fs_change()
		_refresh_local_views()
	)


func _do_load_gists() -> void:
	if not _cfg.is_logged_in(): return
	var tok := _cfg.github_token
	_run_async("Загрузка Gists...", func() -> Dictionary: return _cloud.list_gists(tok)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]): _dock_ui.set_gists_list(res.get("gists", []) as Array)
		else: _report_op(res, "")
	)


func _do_create_gist(payload: Dictionary) -> void:
	if not _cfg.is_logged_in(): _dock_ui.set_status_text("Сначала войдите в GitHub", true); return
	var tok := _cfg.github_token
	_run_async("Публикация Gist...", func() -> Dictionary:
		return _cloud.create_gist(tok, str(payload["filename"]), str(payload["content"]), str(payload["description"]), bool(payload["public"]))
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			var url := str(res["html_url"]); DisplayServer.clipboard_set(url)
			_log("Gist создан (ссылка скопирована): " + url)
			if res.has("gist"): _dock_ui.append_gist_immediate(res["gist"] as Dictionary)
		else: _report_op(res, "")
	)


func _grab_script_to_gist() -> void:
	var se := EditorInterface.get_script_editor()
	if se == null: return
	var scr := se.get_current_script()
	if scr == null: _dock_ui.set_status_text("Откройте скрипт в редакторе", true); return
	var content := scr.source_code
	var cur_ed := se.get_current_editor()
	if cur_ed != null:
		var base := cur_ed.get_base_editor()
		if base is CodeEdit:
			var sel := (base as CodeEdit).get_selected_text()
			if not sel.strip_edges().is_empty(): content = sel
	_dock_ui.fill_gist_editor(scr.resource_path.get_file(), content)


func _do_check_plugin_update(silent: bool) -> void:
	var tok := _cfg.github_token; var cv := GitConfigScript.PLUGIN_VERSION; var repo := GitConfigScript.SELF_UPDATE_REPO
	_run_async("Проверка обновлений плагина..." if not silent else "", func() -> Dictionary:
		return _cloud.check_plugin_update(tok, cv, repo)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]) and bool(res.get("has_update", false)):
			_cfg.cached_update_version = str(res["latest_version"]); _cfg.cached_update_url = str(res["zip_url"]); _cfg.save_private()
			_log("Доступно обновление: v" + _cfg.cached_update_version); _dock_ui.sync_settings_to_ui()
		elif not silent:
			if bool(res["ok"]): _log("Установлена последняя версия (%s)" % cv)
			else: _report_op(res, "")
	)


func _do_install_plugin_update() -> void:
	if _cfg.cached_update_url.is_empty(): return
	var tok := _cfg.github_token; var zurl := _cfg.cached_update_url; var adir := _cfg.get_project_root().path_join("addons/godot_git")
	_run_async("Установка обновления...", func() -> Dictionary: return _cloud.download_and_install_update(tok, zurl, adir)
	, func(res: Dictionary) -> void:
		if bool(res["ok"]):
			_cfg.cached_update_version = ""; _cfg.cached_update_url = ""; _cfg.save_private()
			_log("Обновлено файлов: %d. Перезапуск..." % int(res.get("updated_files", 0)))
			EditorInterface.get_resource_filesystem().scan(); call_deferred("_reload_self_plugin")
		else: _report_op(res, "")
	)


func _reload_self_plugin() -> void:
	EditorInterface.set_plugin_enabled("godot_git", false)
	EditorInterface.set_plugin_enabled.call_deferred("godot_git", true)


func _save_editor_before_fs_op() -> void:
	var se := EditorInterface.get_script_editor()
	if se != null: se.save_all_scripts()
	EditorInterface.save_all_scenes()


func _reload_godot_after_fs_change() -> void:
	var fs := EditorInterface.get_resource_filesystem()
	if fs != null: fs.scan()
	var se := EditorInterface.get_script_editor()
	if se != null: se.reload_open_files()
	for sp in EditorInterface.get_open_scenes(): EditorInterface.reload_scene_from_path(sp)


func _on_resource_saved(_res: Resource) -> void:
	if _core.is_git_repo(): call_deferred("_refresh_local_views")


func _on_active_script_changed(_script: Script) -> void:
	call_deferred("_update_active_script_gutter")


func _update_active_script_gutter() -> void:
	if not _core.is_git_repo(): return
	var se := EditorInterface.get_script_editor()
	if se == null: return
	var scr := se.get_current_script(); var ed := se.get_current_editor()
	if scr == null or ed == null: return
	var base := ed.get_base_editor()
	if not (base is CodeEdit): return
	var ce := base as CodeEdit
	var abs_p := ProjectSettings.globalize_path(scr.resource_path).simplify_path()
	var root := _cfg.get_project_root()
	if not abs_p.begins_with(root + "/"): return
	var rel := abs_p.substr(root.length() + 1)

	var g_idx := -1
	for i in ce.get_gutter_count():
		if ce.get_gutter_name(i) == "godot_git_diff": g_idx = i; break
	if g_idx == -1:
		ce.add_gutter(-1); g_idx = ce.get_gutter_count() - 1
		ce.set_gutter_name(g_idx, "godot_git_diff"); ce.set_gutter_type(g_idx, CodeEdit.GUTTER_TYPE_STRING)
		ce.set_gutter_width(g_idx, int(6 * EditorInterface.get_editor_scale())); ce.set_gutter_clickable(g_idx, false)
	for l in ce.get_line_count(): ce.set_line_gutter_text(l, g_idx, "")

	var marks := _core.get_script_gutter_markers(rel)
	var lc := ce.get_line_count()
	for ln in (marks["added"] as PackedInt32Array):
		if ln >= 0 and ln < lc: ce.set_line_gutter_text(ln, g_idx, "│"); ce.set_line_gutter_item_color(ln, g_idx, Color(0.28, 0.88, 0.48))
	for ln2 in (marks["modified"] as PackedInt32Array):
		if ln2 >= 0 and ln2 < lc: ce.set_line_gutter_text(ln2, g_idx, "│"); ce.set_line_gutter_item_color(ln2, g_idx, Color(0.95, 0.72, 0.25))


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_IN:
		_last_bg_fetch_ts = 0
		call_deferred("_on_bg_timer_tick")


func _on_bg_timer_tick() -> void:
	if _is_busy or _bg_running or _cfg == null or not _cfg.auto_fetch_enabled:
		return
	if not _cfg.is_logged_in() or not _cfg.is_project_configured() or not _core.is_git_repo():
		return
	var now := int(Time.get_unix_time_from_system())
	if now < _bg_backoff_until_ts:
		return
	if now - _last_bg_fetch_ts < _cfg.auto_fetch_interval_sec:
		return
	_run_silent_bg_sync()


func _run_silent_bg_sync() -> void:
	_bg_running = true
	var url := _cfg.remote_url
	var tok := _cfg.github_token
	var br := str(_core.get_head_state().get("branch", _cfg.default_branch))
	var depth := _cfg.get_effective_depth()
	var can_auto_pull := _cfg.auto_pull_when_clean
	var se := EditorInterface.get_script_editor()
	var no_unsaved_scripts := (se == null) or se.get_unsaved_files().is_empty()

	_bg_task_id = WorkerThreadPool.add_task(func() -> void:
		# Шаг 1: сверхлёгкая проверка SHA-1 (~400 байт, не тратит лимит REST API)
		var chk: Dictionary = _cloud.check_remote_branch_oid(url, tok, br)
		if not bool(chk["ok"]):
			_finish_bg_sync.call_deferred({"ok": false, "rate_limited": bool(chk.get("rate_limited", false)), "retry_after": int(chk.get("retry_after", 60))})
			return
		var remote_oid := str(chk.get("oid", ""))
		var known_remote := _core.resolve_ref("refs/remotes/origin/" + br)
		if remote_oid.is_empty() or remote_oid == known_remote:
			_finish_bg_sync.call_deferred({"ok": true, "changed": false})
			return

		# Шаг 2: на сервере реально есть новый коммит — скачиваем packfile
		var f: Dictionary = _cloud.fetch_remote(_core, url, tok, br, depth)
		if not bool(f["ok"]):
			_finish_bg_sync.call_deferred(f)
			return

		var local_st := _core.get_status(_cfg.large_file_limit_mb)
		var local_oid := str(local_st.get("head_oid", ""))
		var pulled := false
		var changed_paths := PackedStringArray()
		if can_auto_pull and no_unsaved_scripts and bool(local_st["clean"]) and _core.find_lca(local_oid, remote_oid) == local_oid:
			var old_tree := _core._read_commit_tree(local_oid)
			var new_tree := _core._read_commit_tree(remote_oid)
			for p in new_tree.keys():
				if not old_tree.has(p) or str((old_tree[p] as Dictionary)["oid"]) != str((new_tree[p] as Dictionary)["oid"]):
					changed_paths.append(str(p))
			for op in old_tree.keys():
				if not new_tree.has(op):
					changed_paths.append(str(op))
			var co := _core.checkout_oid(remote_oid, false)
			if bool(co["ok"]):
				_core.update_ref("refs/heads/" + br, remote_oid)
				pulled = true

		_finish_bg_sync.call_deferred({"ok": true, "changed": true, "pulled": pulled, "changed_paths": changed_paths})
	)


func _finish_bg_sync(res: Dictionary) -> void:
	if _bg_task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_bg_task_id)
		_bg_task_id = -1
	_bg_running = false
	_last_bg_fetch_ts = int(Time.get_unix_time_from_system())
	if not is_inside_tree() or _dock_ui == null:
		return

	if not bool(res.get("ok", false)):
		if bool(res.get("rate_limited", false)):
			var sec := int(res.get("retry_after", 60))
			_bg_backoff_until_ts = _last_bg_fetch_ts + sec
			_log("Пауза автосинхронизации (%d сек) по лимиту сервера" % sec, false)
		return

	if bool(res.get("changed", false)):
		if bool(res.get("pulled", false)):
			var paths: PackedStringArray = res.get("changed_paths", PackedStringArray())
			_reload_specific_paths(paths)
			_log("Автосинхронизация: обновлено файлов (%d)" % paths.size())
		else:
			_dock_ui.set_status_text("На GitHub есть новые коммиты")
		_refresh_local_views()


func _reload_specific_paths(rel_paths: PackedStringArray) -> void:
	var fs := EditorInterface.get_resource_filesystem()
	if fs != null: fs.scan()
	var se := EditorInterface.get_script_editor()
	if se != null: se.reload_open_files()
	if rel_paths.is_empty(): return
	var open_scenes := EditorInterface.get_open_scenes()
	for sp in open_scenes:
		var sp_rel := sp.trim_prefix("res://")
		if rel_paths.has(sp_rel):
			EditorInterface.reload_scene_from_path(sp)

func _report_op(res: Dictionary, ok_msg: String) -> void:
	if bool(res.get("ok", false)):
		if not ok_msg.is_empty(): _log(ok_msg)
	else: _log(str(res.get("error", "Ошибка")), true)


func _log(msg: String, is_err: bool = false) -> void:
	_cfg.add_log(msg, is_err)
	if _dock_ui != null: _dock_ui.set_status_text(msg, is_err); _dock_ui.refresh_logs()


func _build_git_icon() -> Texture2D:
	var img := Image.create(16, 16, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	var col := Color(0.92, 0.42, 0.28, 1.0)
	for y in range(3, 14): img.set_pixel(4, y, col); img.set_pixel(5, y, col)
	for i in 5: img.set_pixel(5 + i, 9 - i, col); img.set_pixel(10, 5 + i, col)
	for dx in range(-1, 2):
		for dy in range(-1, 2):
			img.set_pixel(4 + dx, 3 + dy, col); img.set_pixel(4 + dx, 13 + dy, col); img.set_pixel(10 + dx, 5 + dy, col)
	return ImageTexture.create_from_image(img)
