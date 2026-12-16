@tool
extends VBoxContainer

## Самостоятельный модуль GitHub Задач (Issues) для Godot 4.8.
## Мгновенное (0 мс) обновление после действий, ETag/304 автопроверка без траты лимита API,
## чтение, редактирование, метки, тред комментариев (правка/удаление) и удаление через GraphQL.

const GitConfigScript = preload("res://addons/godot_git/git_config.gd")
const GitCloudScript = preload("res://addons/godot_git/git_cloud.gd")

signal branch_from_issue_requested(branch_name: String)
signal status_message(msg: String, is_err: bool)

const BTN_OPEN_DETAIL := 1
const BTN_BRANCH := 2
const BTN_DELETE := 4

var cfg: GitConfigScript
var cloud: GitCloudScript
var _scale: float = 1.0
var _is_mobile: bool = false
var _fuzzy := FuzzySearch.new()

var _task_id: int = -1
var _busy: bool = false
var _issues: Array[Dictionary] = []
var _comments: Array[Dictionary] = []
var _current_issue: Dictionary = {}
var _optimistic_pins: Dictionary = {}
var _etags: Dictionary = {}
var _editing_comment_id: int = 0
var _pending_confirm: String = ""
var _pending_payload: Dictionary = {}
var _poll_timer: Timer

var _list_page: VBoxContainer
var _state_opt: OptionButton
var _search_edit: LineEdit
var _tree: Tree
var _create_box: PanelContainer
var _new_title: LineEdit
var _new_body: TextEdit
var _new_labels: LineEdit
var _busy_lbl: Label

var _detail_page: VBoxContainer
var _det_num_lbl: Label
var _det_state_btn: Button
var _det_title_lbl: Label
var _det_meta_lbl: Label
var _det_body_rtl: RichTextLabel
var _det_edit_box: PanelContainer
var _det_edit_title: LineEdit
var _det_edit_body: TextEdit
var _det_edit_labels: LineEdit
var _comments_box: VBoxContainer
var _new_comment_edit: TextEdit
var _send_comment_btn: Button
var _confirm_dlg: ConfirmationDialog


func setup(p_cfg: GitConfigScript, p_cloud: GitCloudScript) -> void:
	cfg = p_cfg
	cloud = p_cloud


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scale = EditorInterface.get_editor_scale() if Engine.is_editor_hint() else 1.0
	_is_mobile = OS.get_name() == "Android" or DisplayServer.is_touchscreen_available()
	_build_ui()

	_poll_timer = Timer.new()
	_poll_timer.wait_time = 20.0
	_poll_timer.one_shot = false
	_poll_timer.timeout.connect(_on_poll_timeout)
	add_child(_poll_timer)
	_poll_timer.start()


func _exit_tree() -> void:
	if _poll_timer != null:
		_poll_timer.stop()
	if _task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_task_id)
		_task_id = -1


func _bh() -> int:
	return int((36 if _is_mobile else 28) * _scale)


func _ed_icon(names: Array[String]) -> Texture2D:
	if not Engine.is_editor_hint(): return null
	var th := EditorInterface.get_editor_theme()
	if th != null:
		for nm in names:
			if th.has_icon(nm, &"EditorIcons"): return th.get_icon(nm, &"EditorIcons")
	return null


func _ed_color(cname: String, fb: Color) -> Color:
	if not Engine.is_editor_hint(): return fb
	var th := EditorInterface.get_editor_theme()
	return th.get_color(cname, &"Editor") if (th != null and th.has_color(cname, &"Editor")) else fb


func _btn(txt: String, tip: String = "", icons: Array[String] = [], accent: bool = false, cb: Callable = Callable()) -> Button:
	var b := Button.new()
	b.text = txt; b.tooltip_text = tip; b.custom_minimum_size = Vector2(0, _bh())
	if not icons.is_empty():
		var ic := _ed_icon(icons)
		if ic != null: b.icon = ic
	if accent:
		var acc := _ed_color("accent_color", Color(0.28, 0.56, 0.92))
		var sb := StyleBoxFlat.new()
		sb.bg_color = Color(acc.r, acc.g, acc.b, 0.28); sb.border_color = Color(acc.r, acc.g, acc.b, 0.75)
		sb.set_border_width_all(1); sb.set_corner_radius_all(int(4 * _scale))
		sb.content_margin_left = int(8 * _scale); sb.content_margin_right = int(8 * _scale)
		b.add_theme_stylebox_override("normal", sb)
	if cb.is_valid(): b.pressed.connect(cb)
	return b


func _card() -> VBoxContainer:
	var p := PanelContainer.new()
	var th := EditorInterface.get_editor_theme() if Engine.is_editor_hint() else null
	if th != null and th.has_stylebox(&"panel", &"Panel"):
		p.add_theme_stylebox_override("panel", th.get_stylebox(&"panel", &"Panel"))
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", int(4 * _scale))
	p.add_child(v)
	return v


func _build_ui() -> void:
	add_theme_constant_override("separation", int(4 * _scale))

	_list_page = VBoxContainer.new()
	_list_page.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_list_page.add_theme_constant_override("separation", int(4 * _scale))
	add_child(_list_page)

	var top := HBoxContainer.new(); _list_page.add_child(top)
	_state_opt = OptionButton.new(); _state_opt.fit_to_longest_item = false
	_state_opt.add_item("Открытые", 0); _state_opt.add_item("Закрытые", 1); _state_opt.add_item("Все", 2)
	_state_opt.item_selected.connect(func(_i: int) -> void: refresh_issues(false))
	top.add_child(_state_opt)

	_search_edit = LineEdit.new(); _search_edit.placeholder_text = "Поиск задач..."; _search_edit.right_icon = _ed_icon(["Search"])
	_search_edit.clear_button_enabled = true; _search_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_search_edit.text_changed.connect(func(_s: String) -> void: _render_list())
	top.add_child(_search_edit)

	var b_ref := _btn("", "Обновить задачи", ["Reload"], false, func() -> void: refresh_issues(false))
	b_ref.custom_minimum_size.x = _bh(); top.add_child(b_ref)
	top.add_child(_btn("+ Задача", "Создать новую задачу", ["Add"], true, func() -> void: _create_box.visible = not _create_box.visible))

	var cv := _card()
	_create_box = cv.get_parent() as PanelContainer; _create_box.visible = false; _list_page.add_child(_create_box)
	_new_title = LineEdit.new(); _new_title.placeholder_text = "Заголовок задачи..."; cv.add_child(_new_title)
	_new_body = TextEdit.new(); _new_body.placeholder_text = "Подробности..."; _new_body.custom_minimum_size = Vector2(0, int(68 * _scale)); _new_body.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY; cv.add_child(_new_body)
	_new_labels = LineEdit.new(); _new_labels.placeholder_text = "Метки через запятую (bug, enhancement)..."; cv.add_child(_new_labels)
	var cr_btns := HBoxContainer.new(); cv.add_child(cr_btns)
	cr_btns.add_child(_btn("+ Инфо Godot", "", [], false, func() -> void: _new_body.text += "\n\n---\nGodot %s | %s" % [str(Engine.get_version_info().get("string", "4.8")), OS.get_name()]))
	var b_go := _btn("Создать сразу", "", ["ArrowUp"], true, _on_create_submit); b_go.size_flags_horizontal = Control.SIZE_EXPAND_FILL; cr_btns.add_child(b_go)

	_busy_lbl = Label.new(); _busy_lbl.visible = false; _busy_lbl.add_theme_color_override("font_color", _ed_color("accent_color", Color(0.55, 0.85, 1.0))); _list_page.add_child(_busy_lbl)

	_tree = Tree.new(); _tree.hide_root = true; _tree.columns = 1; _tree.select_mode = Tree.SELECT_ROW
	_tree.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_tree.add_theme_constant_override("v_separation", int((10 if _is_mobile else 5) * _scale))
	_tree.button_clicked.connect(_on_tree_btn); _tree.item_activated.connect(_on_tree_activated)
	_list_page.add_child(_tree)

	_detail_page = VBoxContainer.new(); _detail_page.visible = false; _detail_page.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_detail_page.add_theme_constant_override("separation", int(5 * _scale)); add_child(_detail_page)

	var dbar := HBoxContainer.new(); _detail_page.add_child(dbar)
	dbar.add_child(_btn("Назад", "К списку задач", ["Back"], false, func() -> void: _detail_page.visible = false; _list_page.visible = true))
	_det_num_lbl = Label.new(); _det_num_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL; dbar.add_child(_det_num_lbl)
	_det_state_btn = _btn("Закрыть", "", [], false, _on_toggle_current_state); dbar.add_child(_det_state_btn)
	dbar.add_child(_btn("", "Редактировать", ["Edit"], false, func() -> void: _det_edit_box.visible = not _det_edit_box.visible))
	dbar.add_child(_btn("", "Создать ветку", ["Add"], false, func() -> void:
		if not _current_issue.is_empty():
			branch_from_issue_requested.emit(GitConfigScript.sanitize_branch_name("issue-%d-%s" % [int(_current_issue["number"]), str(_current_issue["title"]).substr(0, 22)]))
	))
	dbar.add_child(_btn("", "Удалить задачу навсегда", ["Remove"], false, func() -> void:
		if not _current_issue.is_empty(): _ask_confirm("Удалить задачу #%d с GitHub навсегда?" % int(_current_issue["number"]), "delete_issue", {"issue": _current_issue})
	))
	dbar.add_child(_btn("", "Открыть в браузере", ["ExternalLink"], false, func() -> void:
		if not _current_issue.is_empty(): OS.shell_open(str(_current_issue["html_url"]))
	))

	var dscroll := ScrollContainer.new(); dscroll.size_flags_vertical = Control.SIZE_EXPAND_FILL; dscroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_detail_page.add_child(dscroll)
	var dv := VBoxContainer.new(); dv.size_flags_horizontal = Control.SIZE_EXPAND_FILL; dv.add_theme_constant_override("separation", int(6 * _scale)); dscroll.add_child(dv)

	_det_title_lbl = Label.new(); _det_title_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART; dv.add_child(_det_title_lbl)
	_det_meta_lbl = Label.new(); _det_meta_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART; _det_meta_lbl.add_theme_color_override("font_color", _ed_color("disabled_font_color", Color(0.65, 0.72, 0.78))); dv.add_child(_det_meta_lbl)

	var ev := _card(); _det_edit_box = ev.get_parent() as PanelContainer; _det_edit_box.visible = false; dv.add_child(_det_edit_box)
	_det_edit_title = LineEdit.new(); _det_edit_title.placeholder_text = "Заголовок"; ev.add_child(_det_edit_title)
	_det_edit_body = TextEdit.new(); _det_edit_body.custom_minimum_size = Vector2(0, int(80 * _scale)); _det_edit_body.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY; ev.add_child(_det_edit_body)
	_det_edit_labels = LineEdit.new(); _det_edit_labels.placeholder_text = "Метки через запятую"; ev.add_child(_det_edit_labels)
	ev.add_child(_btn("Сохранить изменения", "", ["Save"], true, _on_save_issue_edit))

	_det_body_rtl = RichTextLabel.new(); _det_body_rtl.bbcode_enabled = true; _det_body_rtl.fit_content = true; _det_body_rtl.selection_enabled = true; dv.add_child(_det_body_rtl)

	var ch_hdr := Label.new(); ch_hdr.text = "Комментарии:"; ch_hdr.add_theme_color_override("font_color", _ed_color("accent_color", Color(0.55, 0.85, 1.0))); dv.add_child(ch_hdr)
	_comments_box = VBoxContainer.new(); _comments_box.add_theme_constant_override("separation", int(4 * _scale)); dv.add_child(_comments_box)

	var c_panel := _card(); _detail_page.add_child(c_panel.get_parent())
	_new_comment_edit = TextEdit.new(); _new_comment_edit.placeholder_text = "Написать комментарий..."; _new_comment_edit.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY; _new_comment_edit.custom_minimum_size = Vector2(0, int(52 * _scale)); c_panel.add_child(_new_comment_edit)
	_send_comment_btn = _btn("Отправить комментарий", "", ["ArrowUp"], true, _on_send_comment); c_panel.add_child(_send_comment_btn)

	_confirm_dlg = ConfirmationDialog.new(); _confirm_dlg.title = "Подтверждение"; _confirm_dlg.ok_button_text = "Да"; _confirm_dlg.cancel_button_text = "Отмена"
	_confirm_dlg.confirmed.connect(_on_confirmed_action); add_child(_confirm_dlg)


func _run_async(label_msg: String, work: Callable, done: Callable) -> void:
	if _busy: return
	_busy = true
	if not label_msg.is_empty():
		_busy_lbl.text = label_msg; _busy_lbl.visible = true
	_task_id = WorkerThreadPool.add_task(func() -> void:
		var res: Variant = work.call()
		_finish_async.call_deferred(res, done)
	)


func _finish_async(res: Variant, done: Callable) -> void:
	if _task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_task_id)
		_task_id = -1
	_busy = false; _busy_lbl.visible = false
	if not is_inside_tree(): return
	done.call(res)


func _selected_state_key() -> String:
	var states := PackedStringArray(["open", "closed", "all"])
	var idx: int = _state_opt.selected
	if idx >= 0 and idx < states.size():
		return states[idx]
	return "open"


func _on_poll_timeout() -> void:
	if not visible or _busy or cfg == null or cloud == null: return
	if not cfg.auto_fetch_enabled or not cfg.is_logged_in() or cfg.repo_full_name.is_empty(): return
	if _detail_page.visible and not _current_issue.is_empty():
		_load_comments(int(_current_issue["number"]), true)
	else:
		refresh_issues(true)


func refresh_issues(silent: bool = false) -> void:
	if cfg == null or cloud == null or not cfg.is_logged_in() or cfg.repo_full_name.is_empty():
		return
	var st := _selected_state_key()
	var tok := cfg.github_token
	var fn := cfg.repo_full_name
	var prev_etag := str(_etags.get(st, "")) if silent else ""

	_run_async("" if silent else "Загрузка задач...", func() -> Dictionary:
		return cloud.list_issues_conditional(tok, fn, st, prev_etag)
	, func(res: Dictionary) -> void:
		if not bool(res["ok"]):
			if not silent: status_message.emit(str(res.get("error", "Ошибка загрузки задач")), true)
			return
		if bool(res.get("not_modified", false)):
			return
		var new_etag := str(res.get("etag", ""))
		if not new_etag.is_empty(): _etags[st] = new_etag

		var loaded: Array = res.get("issues", []) as Array
		_issues.clear()
		var present_nums := {}
		for it in loaded:
			var d: Dictionary = it
			_issues.append(d)
			present_nums[int(d["number"])] = true

		var now := Time.get_unix_time_from_system()
		for pnum in _optimistic_pins.keys():
			var pin: Dictionary = _optimistic_pins[pnum]
			if now - float(pin["ts"]) > 18.0 or present_nums.has(pnum):
				_optimistic_pins.erase(pnum)
			elif st == "open" or st == "all":
				_issues.push_front(pin["issue"] as Dictionary)
		_render_list()
		if not silent: status_message.emit("Задачи обновлены (%d)" % _issues.size(), false)
	)


func _render_list() -> void:
	_tree.clear()
	var root := _tree.create_item()
	var q := _search_edit.text.strip_edges()
	var list: Array[Dictionary] = _issues
	if not q.is_empty() and not _issues.is_empty():
		var titles := PackedStringArray()
		for it in _issues: titles.append("#%d %s" % [int(it["number"]), str(it["title"])])
		var ms: Array[FuzzySearchMatch] = _fuzzy.search_all(q, titles)
		list = []
		for m in ms: list.append(_issues[m.original_index])

	if list.is_empty():
		_tree.create_item(root).set_text(0, "Задач пока нет")
		return

	var ic_open := _ed_icon(["StatusSuccess", "CheckBox"])
	var ic_closed := _ed_icon(["StatusError", "Close"])
	var ic_br := _ed_icon(["Add"])
	var ic_tgl := _ed_icon(["Edit"])
	var ic_del := _ed_icon(["Remove"])

	for d in list:
		var row := _tree.create_item(root)
		var is_open := str(d["state"]) == "open"
		var lbls: PackedStringArray = d.get("labels", PackedStringArray())
		var ltxt := (" [" + ", ".join(lbls) + "]") if not lbls.is_empty() else ""
		var ccnt := int(d.get("comments", 0))
		var ctxt := (" · %d комм." % ccnt) if ccnt > 0 else ""
		row.set_text(0, "#%d %s%s%s" % [int(d["number"]), str(d["title"]), ltxt, ctxt])
		row.set_icon(0, ic_open if is_open else ic_closed)
		row.set_custom_color(0, _ed_color("font_color", Color(0.9, 0.92, 0.95)) if is_open else _ed_color("disabled_font_color", Color(0.6, 0.65, 0.7)))
		row.set_metadata(0, d)
		if ic_tgl != null: row.add_button(0, ic_tgl, BTN_OPEN_DETAIL, false, "Открыть / Редактировать")
		if ic_br != null: row.add_button(0, ic_br, BTN_BRANCH, false, "Создать ветку")
		if ic_del != null: row.add_button(0, ic_del, BTN_DELETE, false, "Удалить задачу")


func _on_create_submit() -> void:
	var t := _new_title.text.strip_edges()
	if t.is_empty(): status_message.emit("Введите заголовок задачи", true); return
	var lbls := PackedStringArray()
	for s in _new_labels.text.split(",", false):
		var clean := s.strip_edges()
		if not clean.is_empty(): lbls.append(clean)
	var tok := cfg.github_token; var fn := cfg.repo_full_name; var b := _new_body.text
	_run_async("Создание задачи...", func() -> Dictionary:
		return cloud.create_issue(tok, fn, t, b, lbls)
	, func(res: Dictionary) -> void:
		if not bool(res["ok"]): status_message.emit(str(res.get("error", "Ошибка создания")), true); return
		var created: Dictionary = res["issue"]
		_new_title.text = ""; _new_body.text = ""; _new_labels.text = ""; _create_box.visible = false
		_issues.push_front(created)
		_optimistic_pins[int(created["number"])] = {"ts": Time.get_unix_time_from_system(), "issue": created}
		_etags.clear()
		_render_list()
		status_message.emit("Задача #%d создана" % int(created["number"]), false)
	)


func _on_tree_activated() -> void:
	var sel := _tree.get_selected()
	if sel == null: return
	var m: Variant = sel.get_metadata(0)
	if typeof(m) == TYPE_DICTIONARY: _open_issue_detail(m as Dictionary)


func _on_tree_btn(item: TreeItem, _col: int, id: int, _mb: int) -> void:
	var m: Variant = item.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY: return
	var d: Dictionary = m
	if id == BTN_OPEN_DETAIL: _open_issue_detail(d)
	elif id == BTN_BRANCH: branch_from_issue_requested.emit(GitConfigScript.sanitize_branch_name("issue-%d-%s" % [int(d["number"]), str(d["title"]).substr(0, 22)]))
	elif id == BTN_DELETE: _ask_confirm("Удалить задачу #%d навсегда?" % int(d["number"]), "delete_issue", {"issue": d})


func _open_issue_detail(d: Dictionary) -> void:
	_current_issue = d; _editing_comment_id = 0; _det_edit_box.visible = false
	_list_page.visible = false; _detail_page.visible = true
	_render_detail_header(); _comments.clear(); _render_comments()
	_load_comments(int(d["number"]), false)


func _render_detail_header() -> void:
	var is_open := str(_current_issue.get("state", "open")) == "open"
	_det_num_lbl.text = "#%d · %s" % [int(_current_issue["number"]), "Открыта" if is_open else "Закрыта"]
	_det_state_btn.text = "Закрыть" if is_open else "Переоткрыть"
	_det_title_lbl.text = str(_current_issue.get("title", ""))
	var lbls: PackedStringArray = _current_issue.get("labels", PackedStringArray())
	_det_meta_lbl.text = "@%s · %s  %s" % [str(_current_issue.get("user", "")), str(_current_issue.get("created_at", "")), ("[" + ", ".join(lbls) + "]") if not lbls.is_empty() else ""]
	var b := str(_current_issue.get("body", ""))
	_det_body_rtl.text = b.replace("[", "[lb]") if not b.is_empty() else "[color=#889]Без описания[/color]"
	_det_edit_title.text = str(_current_issue.get("title", ""))
	_det_edit_body.text = b; _det_edit_labels.text = ", ".join(lbls)


func _on_save_issue_edit() -> void:
	if _current_issue.is_empty(): return
	var num := int(_current_issue["number"])
	var lbls := PackedStringArray()
	for s in _det_edit_labels.text.split(",", false):
		var c := s.strip_edges()
		if not c.is_empty(): lbls.append(c)
	var fields := {"title": _det_edit_title.text.strip_edges(), "body": _det_edit_body.text, "labels": Array(lbls)}
	var tok := cfg.github_token; var fn := cfg.repo_full_name
	_run_async("Сохранение задачи...", func() -> Dictionary:
		return cloud.update_issue(tok, fn, num, fields)
	, func(res: Dictionary) -> void:
		if not bool(res["ok"]): status_message.emit(str(res.get("error", "")), true); return
		var upd: Dictionary = res["issue"]
		_replace_issue_in_cache(upd); _current_issue = upd; _etags.clear()
		_det_edit_box.visible = false; _render_detail_header(); _render_list()
		status_message.emit("Задача #%d обновлена" % num, false)
	)


func _on_toggle_current_state() -> void:
	if _current_issue.is_empty(): return
	var num := int(_current_issue["number"])
	var next_st := "closed" if str(_current_issue["state"]) == "open" else "open"
	var tok := cfg.github_token; var fn := cfg.repo_full_name
	_run_async("Смена статуса...", func() -> Dictionary:
		return cloud.update_issue(tok, fn, num, {"state": next_st})
	, func(res: Dictionary) -> void:
		if not bool(res["ok"]): status_message.emit(str(res.get("error", "")), true); return
		var upd: Dictionary = res["issue"]
		_replace_issue_in_cache(upd); _current_issue = upd; _etags.clear()
		_render_detail_header(); _render_list()
		status_message.emit("Задача #%d: %s" % [num, "закрыта" if next_st == "closed" else "открыта"], false)
	)


func _replace_issue_in_cache(upd: Dictionary) -> void:
	var num := int(upd["number"])
	for i in _issues.size():
		if int(_issues[i]["number"]) == num: _issues[i] = upd; return
	_issues.push_front(upd)


func _load_comments(num: int, silent: bool = false) -> void:
	var tok := cfg.github_token; var fn := cfg.repo_full_name
	var ckey := "c_%d" % num
	var prev_etag := str(_etags.get(ckey, "")) if silent else ""
	_run_async("", func() -> Dictionary:
		return cloud.list_issue_comments_conditional(tok, fn, num, prev_etag)
	, func(res: Dictionary) -> void:
		if not bool(res["ok"]) or bool(res.get("not_modified", false)): return
		var netag := str(res.get("etag", ""))
		if not netag.is_empty(): _etags[ckey] = netag
		_comments.clear()
		for c in (res.get("comments", []) as Array): _comments.append(c as Dictionary)
		_render_comments()
	)


func _render_comments() -> void:
	for ch in _comments_box.get_children():
		_comments_box.remove_child(ch)
		ch.queue_free()
	if _comments.is_empty():
		var l := Label.new(); l.text = "Комментариев пока нет"; l.add_theme_color_override("font_color", _ed_color("disabled_font_color", Color(0.6, 0.65, 0.7)))
		_comments_box.add_child(l); return
	for c in _comments:
		var cid := int(c["id"])
		var cbody := str(c["body"])
		var cuser := str(c["user"])
		var cdate := str(c["created_at"])
		var cv := _card(); _comments_box.add_child(cv.get_parent())
		var top := HBoxContainer.new(); cv.add_child(top)
		var ml := Label.new(); ml.text = "@%s · %s" % [cuser, cdate]; ml.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		ml.add_theme_color_override("font_color", _ed_color("disabled_font_color", Color(0.7, 0.75, 0.8))); top.add_child(ml)
		var b_ed := _btn("", "Редактировать", ["Edit"], false, func() -> void:
			_editing_comment_id = cid; _new_comment_edit.text = cbody; _send_comment_btn.text = "Сохранить правку комментария"
		)
		b_ed.custom_minimum_size.x = _bh(); top.add_child(b_ed)
		var b_dl := _btn("", "Удалить", ["Remove"], false, func() -> void: _ask_confirm("Удалить этот комментарий?", "delete_comment", {"id": cid}))
		b_dl.custom_minimum_size.x = _bh(); top.add_child(b_dl)
		var rtl := RichTextLabel.new(); rtl.fit_content = true; rtl.selection_enabled = true; rtl.text = cbody; cv.add_child(rtl)


func _on_send_comment() -> void:
	if _current_issue.is_empty(): return
	var txt := _new_comment_edit.text.strip_edges()
	if txt.is_empty(): return
	var tok := cfg.github_token; var fn := cfg.repo_full_name; var num := int(_current_issue["number"])

	if _editing_comment_id > 0:
		var cid := _editing_comment_id
		_run_async("Обновление комментария...", func() -> Dictionary:
			return cloud.update_issue_comment(tok, fn, cid, txt)
		, func(res: Dictionary) -> void:
			if not bool(res["ok"]): status_message.emit(str(res.get("error", "")), true); return
			for i in _comments.size():
				if int(_comments[i]["id"]) == cid: _comments[i]["body"] = txt; break
			_editing_comment_id = 0; _new_comment_edit.text = ""; _send_comment_btn.text = "Отправить комментарий"
			_etags.erase("c_%d" % num); _render_comments()
			status_message.emit("Комментарий обновлён", false)
		)
	else:
		_run_async("Отправка комментария...", func() -> Dictionary:
			return cloud.add_issue_comment(tok, fn, num, txt)
		, func(res: Dictionary) -> void:
			if not bool(res["ok"]): status_message.emit(str(res.get("error", "")), true); return
			_comments.append(res["comment"] as Dictionary)
			_current_issue["comments"] = int(_current_issue.get("comments", 0)) + 1
			_new_comment_edit.text = ""; _etags.erase("c_%d" % num)
			_render_comments(); _render_list()
			status_message.emit("Комментарий добавлен", false)
		)


func _ask_confirm(txt: String, act: String, payload: Dictionary) -> void:
	_pending_confirm = act; _pending_payload = payload; _confirm_dlg.dialog_text = txt
	_confirm_dlg.popup_centered_clamped(Vector2i(int(340 * _scale), int(140 * _scale)), 0.92)


func _on_confirmed_action() -> void:
	var tok := cfg.github_token; var fn := cfg.repo_full_name
	if _pending_confirm == "delete_issue":
		var iss: Dictionary = _pending_payload["issue"]
		var num := int(iss["number"]); var nid := str(iss.get("node_id", ""))
		_run_async("Удаление задачи #%d..." % num, func() -> Dictionary:
			return cloud.delete_issue_graphql(tok, nid)
		, func(res: Dictionary) -> void:
			if not bool(res["ok"]): status_message.emit("Удаление недоступно (%s). Закройте задачу." % str(res.get("error", "")), true); return
			for i in range(_issues.size() - 1, -1, -1):
				if int(_issues[i]["number"]) == num: _issues.remove_at(i)
			_optimistic_pins.erase(num); _etags.clear()
			_detail_page.visible = false; _list_page.visible = true; _render_list()
			status_message.emit("Задача #%d удалена" % num, false)
		)
	elif _pending_confirm == "delete_comment":
		var cid := int(_pending_payload["id"])
		_run_async("Удаление комментария...", func() -> Dictionary:
			return cloud.delete_issue_comment(tok, fn, cid)
		, func(res: Dictionary) -> void:
			if not bool(res["ok"]): status_message.emit(str(res.get("error", "")), true); return
			for i in range(_comments.size() - 1, -1, -1):
				if int(_comments[i]["id"]) == cid: _comments.remove_at(i)
			_etags.clear(); _render_comments()
			status_message.emit("Комментарий удалён", false)
		)
