@tool
extends VBoxContainer

## Главный интерфейс Godot Git (RU) для Godot 4.8 (Linux / Android).
## Вкладки: Изменения (дерево с иконками + Diff + 1-кнопка Коммит+Push с автосообщением),
## Задачи (git_issues.gd) и GitHub (Ветки, Gists, Настройки, Журнал).

const GitConfigScript = preload("res://addons/godot_git/git_config.gd")
const GitCloudScript = preload("res://addons/godot_git/git_cloud.gd")
const GitIssuesScript = preload("res://addons/godot_git/git_issues.gd")

signal action_requested(action: String, payload: Dictionary)

const BTN_DIFF := 1
const BTN_STAGE := 2
const BTN_UNSTAGE := 3
const BTN_DISCARD := 4
const BTN_OURS := 5
const BTN_THEIRS := 6
const BTN_MARK := 7
const BTN_GRP_STAGE_ALL := 8
const BTN_GRP_UNSTAGE_ALL := 9
const BTN_GIST_CP := 21
const BTN_GIST_WEB := 22

var cfg: GitConfigScript
var cloud: GitCloudScript
var _is_busy: bool = false
var _is_mobile: bool = false
var _scale: float = 1.0
var _fuzzy := FuzzySearch.new()
var _force_wizard: bool = false
var _wizard_step: int = 1
var _zip_mode: bool = false

var _last_status: Dictionary = {}
var _repos_cache: Array[Dictionary] = []
var _gists_cache: Array[Dictionary] = []
var _commits_cache: Array[Dictionary] = []
var _branches_cache: Dictionary = {}
var _selected_repo: Dictionary = {}
var _selected_commit: Dictionary = {}
var _diff_path: String = ""
var _diff_staged: bool = false
var _confirm_act: String = ""
var _confirm_data: Dictionary = {}
var _prompt_act: String = ""
var _fallback_icons: Dictionary = {}
var _oauth_timer: Timer
var _oauth_cid: String = ""
var _oauth_dcode: String = ""

var _view_wizard: VBoxContainer
var _view_workspace: VBoxContainer
var _wiz_title: Label
var _wiz_sub: Label
var _wiz_back_btn: Button
var _wiz_auth: VBoxContainer
var _wiz_repo: VBoxContainer
var _wiz_confirm: VBoxContainer
var _wiz_zip: VBoxContainer
var _wiz_tok: LineEdit
var _wiz_oauth_box: VBoxContainer
var _wiz_cid_edit: LineEdit
var _wiz_oauth_lbl: Label
var _wiz_search: LineEdit
var _wiz_repos_tree: Tree
var _wiz_new_box: PanelContainer
var _wiz_new_name: LineEdit
var _wiz_new_desc: LineEdit
var _wiz_new_priv: CheckBox
var _wiz_confirm_lbl: Label
var _wiz_b_force: Button
var _wiz_b_pull: Button
var _wiz_b_keep: Button
var _wiz_zip_lbl: Label

var _ws_repo_lbl: Label
var _ws_branch_btn: Button
var _ws_badge: Label
var _ws_up_btn: Button
var _ws_sync_btn: Button
var _ws_pull_btn: Button
var _ws_ref_btn: Button
var _ws_bar: ProgressBar
var _ws_status_lbl: Label
var _branch_popup: PopupMenu
var _main_tabs: TabContainer

var _ch_list_box: VBoxContainer
var _ch_diff_box: VBoxContainer
var _ch_filter: LineEdit
var _ch_over_lbl: Label
var _ch_clean_box: PanelContainer
var _ch_tree: Tree
var _diff_lbl: Label
var _diff_rtl: RichTextLabel
var _diff_st_btn: Button
var _diff_rev_btn: Button
var _cm_preset: OptionButton
var _cm_edit: TextEdit
var _cm_push_btn: Button

var issues_tab: GitIssuesScript

var _br_opt: OptionButton
var _commits_tree: Tree
var _commit_rtl: RichTextLabel
var _co_commit_btn: Button
var _br_commit_btn: Button

var _gh_btns: Array[Button] = []
var _gh_pages: Array[Control] = []
var _gists_tree: Tree

var _priv_auth_lbl: Label
var _priv_tok: LineEdit
var _priv_name: LineEdit
var _priv_email: LineEdit
var _priv_autofetch: CheckBox
var _priv_interval: SpinBox
var _priv_autopull: CheckBox
var _priv_autozip: CheckBox
var _priv_autoup: CheckBox
var _priv_dmob: SpinBox
var _priv_dpc: SpinBox
var _priv_touch: CheckBox
var _proj_repo_lbl: Label
var _proj_br: LineEdit
var _proj_lim: SpinBox
var _proj_ign_exp: CheckBox
var _proj_autogen: CheckBox
var _up_lbl: Label
var _up_btn: Button
var _log_rtl: RichTextLabel

var _prompt_dlg: ConfirmationDialog
var _prompt_edit: LineEdit
var _gist_dlg: ConfirmationDialog
var _gist_file: LineEdit
var _gist_desc: LineEdit
var _gist_code: TextEdit
var _gist_pub: CheckBox
var _confirm_dlg: ConfirmationDialog


func _init(p_cfg: GitConfigScript = null, p_cloud: GitCloudScript = null) -> void:
	cfg = p_cfg if p_cfg != null else GitConfigScript.new()
	cloud = p_cloud if p_cloud != null else GitCloudScript.new()


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scale = EditorInterface.get_editor_scale() if Engine.is_editor_hint() else 1.0
	_is_mobile = cfg.is_mobile_platform() or DisplayServer.is_touchscreen_available() or cfg.compact_mobile_mode
	_build_ui()
	_oauth_timer = Timer.new()
	_oauth_timer.wait_time = 5.0
	_oauth_timer.timeout.connect(func() -> void: action_requested.emit("poll_oauth", {"client_id": _oauth_cid, "device_code": _oauth_dcode}))
	add_child(_oauth_timer)
	sync_settings_to_ui()


func _ed_theme() -> Theme:
	return EditorInterface.get_editor_theme() if Engine.is_editor_hint() else null


func _ed_icon(names: Array[String]) -> Texture2D:
	var th := _ed_theme()
	if th != null:
		for nm in names:
			if th.has_icon(nm, &"EditorIcons"): return th.get_icon(nm, &"EditorIcons")
	return null


func _ed_icon_safe(names: Array[String], col: Color) -> Texture2D:
	var ic := _ed_icon(names)
	if ic != null: return ic
	var k := col.to_html()
	if _fallback_icons.has(k): return _fallback_icons[k] as Texture2D
	var img := Image.create(12, 12, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	for y in range(2, 10):
		for x in range(2, 10): img.set_pixel(x, y, col)
	var tex := ImageTexture.create_from_image(img)
	_fallback_icons[k] = tex
	return tex


func _ed_color(cname: String, fb: Color) -> Color:
	var th := _ed_theme()
	return th.get_color(cname, &"Editor") if (th != null and th.has_color(cname, &"Editor")) else fb


func _btn_h() -> int:
	return int((38 if _is_mobile else 28) * _scale)


func _btn(text: String, tip: String = "", icons: Array[String] = [], accent: bool = false, cb: Callable = Callable(), do_clip: bool = false) -> Button:
	var b := Button.new()
	b.text = text
	b.tooltip_text = tip
	b.clip_text = do_clip
	b.custom_minimum_size = Vector2(0, _btn_h())
	if not icons.is_empty():
		var ic := _ed_icon(icons)
		if ic != null: b.icon = ic
	if accent:
		var acc := _ed_color("accent_color", Color(0.28, 0.56, 0.92))
		var sb := StyleBoxFlat.new()
		sb.bg_color = Color(acc.r, acc.g, acc.b, 0.28)
		sb.border_color = Color(acc.r, acc.g, acc.b, 0.75)
		sb.set_border_width_all(1)
		sb.set_corner_radius_all(int(4 * _scale))
		sb.content_margin_left = int(8 * _scale); sb.content_margin_right = int(8 * _scale)
		b.add_theme_stylebox_override("normal", sb)
		var sb_h := sb.duplicate() as StyleBoxFlat
		sb_h.bg_color = Color(acc.r, acc.g, acc.b, 0.42)
		b.add_theme_stylebox_override("hover", sb_h)
	if cb.is_valid(): b.pressed.connect(cb)
	return b


func _panel_box() -> VBoxContainer:
	var p := PanelContainer.new()
	var th := _ed_theme()
	if th != null and th.has_stylebox(&"panel", &"Panel"):
		p.add_theme_stylebox_override("panel", th.get_stylebox(&"panel", &"Panel"))
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", int(4 * _scale))
	p.add_child(v)
	return v


func _new_tree() -> Tree:
	var t := Tree.new()
	t.hide_root = true
	t.columns = 1
	t.select_mode = Tree.SELECT_ROW
	t.allow_reselect = true
	t.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	t.size_flags_vertical = Control.SIZE_EXPAND_FILL
	t.add_theme_constant_override("v_separation", int((10 if _is_mobile else 5) * _scale))
	return t


func _lbl(txt: String, wrap: bool = true, col: Color = Color(-1, 0, 0)) -> Label:
	var l := Label.new()
	l.text = txt
	if wrap: l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	if col.r >= 0.0: l.add_theme_color_override("font_color", col)
	return l


func _row_field(parent: Control, title: String, ctrl: Control) -> void:
	var h := HBoxContainer.new()
	parent.add_child(h)
	var l := _lbl(title, false)
	l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	h.add_child(l); h.add_child(ctrl)


func _chk(txt: String) -> CheckBox:
	var c := CheckBox.new()
	c.text = txt
	c.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	c.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return c


func _build_ui() -> void:
	add_theme_constant_override("separation", int(4 * _scale))
	_view_wizard = VBoxContainer.new()
	_view_wizard.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_view_wizard.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(_view_wizard)
	_build_wizard()

	_view_workspace = VBoxContainer.new()
	_view_workspace.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_view_workspace.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_view_workspace.add_theme_constant_override("separation", int(4 * _scale))
	add_child(_view_workspace)
	_build_workspace()
	_build_dialogs()


func _build_wizard() -> void:
	var sc := ScrollContainer.new()
	sc.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sc.size_flags_vertical = Control.SIZE_EXPAND_FILL
	sc.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_view_wizard.add_child(sc)

	var box := VBoxContainer.new()
	box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	box.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_theme_constant_override("separation", int(7 * _scale))
	sc.add_child(box)

	var hv := _panel_box()
	box.add_child(hv.get_parent())
	var top := HBoxContainer.new()
	hv.add_child(top)
	_wiz_title = _lbl("Мастер настройки Git", false, _ed_color("accent_color", Color(0.5, 0.8, 1.0)))
	_wiz_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	top.add_child(_wiz_title)
	_wiz_back_btn = _btn("К проекту", "Вернуться", ["Forward"], false, func() -> void: _force_wizard = false; _update_mode_visibility())
	_wiz_back_btn.visible = false
	top.add_child(_wiz_back_btn)
	_wiz_sub = _lbl("Подключите GitHub за 2 шага", true, _ed_color("disabled_font_color", Color(0.7, 0.75, 0.8)))
	hv.add_child(_wiz_sub)

	_wiz_auth = VBoxContainer.new()
	_wiz_auth.add_theme_constant_override("separation", int(6 * _scale))
	box.add_child(_wiz_auth)
	_wiz_auth.add_child(_lbl("1. Создайте токен на GitHub (все права и бессрочный срок выбраны заранее) и вставьте сюда:"))
	_wiz_auth.add_child(_btn("Создать токен (все права, без срока)", "", ["ExternalLink"], false, func() -> void: OS.shell_open(GitConfigScript.GITHUB_PAT_NEW_URL)))
	_wiz_tok = LineEdit.new(); _wiz_tok.placeholder_text = "Токен (ghp_... / github_pat_...)"; _wiz_tok.secret = true; _wiz_auth.add_child(_wiz_tok)
	_wiz_auth.add_child(_btn("Войти и продолжить", "", ["StatusSuccess", "CheckBox"], true, func() -> void: action_requested.emit("login_token", {"token": _wiz_tok.text.strip_edges()})))
	_wiz_auth.add_child(_btn("Войти по коду (OAuth) ▾", "", [], false, func() -> void: _wiz_oauth_box.visible = not _wiz_oauth_box.visible))
	_wiz_oauth_box = VBoxContainer.new(); _wiz_oauth_box.visible = false; _wiz_auth.add_child(_wiz_oauth_box)
	_wiz_cid_edit = LineEdit.new(); _wiz_cid_edit.placeholder_text = "OAuth Client ID..."; _wiz_oauth_box.add_child(_wiz_cid_edit)
	_wiz_oauth_box.add_child(_btn("Запросить код", "", [], false, func() -> void:
		var cid := _wiz_cid_edit.text.strip_edges() if not _wiz_cid_edit.text.strip_edges().is_empty() else cfg.get_effective_client_id()
		if cid.is_empty(): set_status_text("Введите OAuth Client ID", true)
		else: action_requested.emit("start_oauth", {"client_id": cid})
	))
	_wiz_oauth_lbl = _lbl(""); _wiz_oauth_box.add_child(_wiz_oauth_lbl)

	_wiz_repo = VBoxContainer.new()
	_wiz_repo.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_wiz_repo.add_theme_constant_override("separation", int(5 * _scale))
	box.add_child(_wiz_repo)
	var rh := HBoxContainer.new(); _wiz_repo.add_child(rh)
	_wiz_search = LineEdit.new(); _wiz_search.placeholder_text = "Найти репозиторий..."; _wiz_search.right_icon = _ed_icon(["Search"]); _wiz_search.clear_button_enabled = true; _wiz_search.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_wiz_search.text_changed.connect(func(_s: String) -> void: _render_wizard_repos())
	rh.add_child(_wiz_search)
	var b_rl := _btn("", "Обновить", ["Reload"], false, func() -> void: action_requested.emit("load_repos", {})); b_rl.custom_minimum_size.x = _btn_h(); rh.add_child(b_rl)
	rh.add_child(_btn("+ Новый", "Создать репо", ["Add"], true, func() -> void: _wiz_new_box.visible = not _wiz_new_box.visible))

	var nrv := _panel_box()
	_wiz_new_box = nrv.get_parent() as PanelContainer; _wiz_new_box.visible = false; _wiz_repo.add_child(_wiz_new_box)
	_wiz_new_name = LineEdit.new(); _wiz_new_name.placeholder_text = "Имя нового репозитория..."; nrv.add_child(_wiz_new_name)
	_wiz_new_desc = LineEdit.new(); _wiz_new_desc.placeholder_text = "Описание..."; nrv.add_child(_wiz_new_desc)
	_wiz_new_priv = _chk("Приватный репозиторий"); _wiz_new_priv.button_pressed = true; nrv.add_child(_wiz_new_priv)
	nrv.add_child(_btn("Создать и загрузить проект", "", ["ArrowUp"], true, func() -> void:
		var nm := _wiz_new_name.text.strip_edges()
		if nm.is_empty(): set_status_text("Введите имя репозитория", true)
		else: action_requested.emit("create_and_link_repo", {"name": nm, "description": _wiz_new_desc.text.strip_edges(), "private": _wiz_new_priv.button_pressed})
	))

	_wiz_repos_tree = _new_tree(); _wiz_repos_tree.custom_minimum_size = Vector2(0, int(220 * _scale))
	_wiz_repos_tree.item_selected.connect(_on_wizard_repo_selected)
	_wiz_repos_tree.item_activated.connect(_on_wizard_repo_activated)
	_wiz_repo.add_child(_wiz_repos_tree)
	_wiz_repo.add_child(_btn("Подключить выбранный →", "", [], true, _on_wizard_repo_activated))

	_wiz_confirm = VBoxContainer.new(); _wiz_confirm.add_theme_constant_override("separation", int(6 * _scale)); box.add_child(_wiz_confirm)
	_wiz_confirm_lbl = _lbl(""); _wiz_confirm.add_child(_wiz_confirm_lbl)
	_wiz_b_force = _btn("Загрузить проект", "", ["ArrowUp"], true, func() -> void: action_requested.emit("execute_link_repo", {"repo": _selected_repo, "mode": "force_init"}))
	_wiz_b_pull = _btn("Скачать проект с GitHub", "", ["ArrowDown"], false, func() -> void: action_requested.emit("execute_link_repo", {"repo": _selected_repo, "mode": "pull_overwrite"}))
	_wiz_b_keep = _btn("Подключить без перезаписи", "", [], false, func() -> void: action_requested.emit("execute_link_repo", {"repo": _selected_repo, "mode": "attach_keep"}))
	for b in [_wiz_b_force, _wiz_b_pull, _wiz_b_keep]: _wiz_confirm.add_child(b)
	_wiz_confirm.add_child(_btn("← Назад", "", ["Back"], false, func() -> void: _wizard_step = 2; _update_mode_visibility()))

	_wiz_zip = VBoxContainer.new(); _wiz_zip.add_theme_constant_override("separation", int(6 * _scale)); box.add_child(_wiz_zip)
	_wiz_zip_lbl = _lbl(""); _wiz_zip.add_child(_wiz_zip_lbl)
	_wiz_zip.add_child(_btn("Синхронизировать и обновить файлы", "", ["Reload"], true, func() -> void: action_requested.emit("bootstrap_zip", {"overwrite": true})))
	_wiz_zip.add_child(_btn("Подключить историю, оставив файлы", "", [], false, func() -> void: action_requested.emit("bootstrap_zip", {"overwrite": false})))
	_wiz_zip.add_child(_btn("Выбрать другой репозиторий", "", [], false, func() -> void: _zip_mode = false; _wizard_step = 2; _update_mode_visibility(); action_requested.emit("load_repos", {})))


func _build_workspace() -> void:
	var hv := _panel_box()
	_view_workspace.add_child(hv.get_parent())

	var r1 := HBoxContainer.new()
	r1.add_theme_constant_override("separation", int(4 * _scale))
	hv.add_child(r1)
	_ws_repo_lbl = _lbl("repo", false)
	_ws_repo_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ws_repo_lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_ws_repo_lbl.clip_text = true
	r1.add_child(_ws_repo_lbl)

	_ws_badge = _lbl("", false, _ed_color("warning_color", Color(0.95, 0.8, 0.35)))
	r1.add_child(_ws_badge)

	# Кнопка ветки БЕЗ clip_text чтобы никогда не сжималась в пустой квадрат!
	_ws_branch_btn = _btn("main", "Быстрая смена ветки", ["VcsBranches", "GuiOptionArrow", "Node"], false, _open_branch_quick_menu, false)
	_ws_branch_btn.custom_minimum_size = Vector2(int(64 * _scale), int(26 * _scale))
	r1.add_child(_ws_branch_btn)

	_branch_popup = PopupMenu.new()
	_branch_popup.id_pressed.connect(func(id: int) -> void:
		var m: Variant = _branch_popup.get_item_metadata(id)
		if typeof(m) == TYPE_DICTIONARY: action_requested.emit("checkout_branch", m as Dictionary)
	)
	add_child(_branch_popup)

	_ws_up_btn = _btn("Апдейт", "Обновить плагин", ["ArrowUp"], true, func() -> void: action_requested.emit("install_plugin_update", {}), false)
	_ws_up_btn.visible = false
	_ws_up_btn.custom_minimum_size.y = int(26 * _scale)
	r1.add_child(_ws_up_btn)

	var mb := MenuButton.new()
	mb.text = "⋮"
	mb.flat = true
	mb.custom_minimum_size = Vector2(int(26 * _scale), int(26 * _scale))
	var mp := mb.get_popup()
	mp.add_item("Мастер подключения / сменить репо", 1)
	mp.add_item("Проверить обновление плагина", 2)
	mp.add_item("Только локальный коммит (без Push)", 3)
	mp.add_item("Force Push (перезаписать сервер)", 4)
	mp.id_pressed.connect(func(id: int) -> void:
		if id == 1: open_wizard(true)
		elif id == 2: action_requested.emit("check_plugin_update", {})
		elif id == 3: _emit_commit(false)
		elif id == 4: _ask_confirm("Принудительно перезаписать ветку на GitHub (Force Push)?", "push", {"force": true})
	)
	r1.add_child(mb)

	# Уменьшили мусор: сверху только 2 действия (Синхр. и Получить) + обновление статуса!
	var r2 := HBoxContainer.new()
	r2.add_theme_constant_override("separation", int(4 * _scale))
	hv.add_child(r2)
	_ws_sync_btn = _btn("Синхр.", "Скачать обновления, слить и отправить коммиты", ["Reload"], true, func() -> void: action_requested.emit("smart_sync", {}), true)
	_ws_sync_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ws_pull_btn = _btn("Получить", "Скачать изменения с GitHub (Pull)", ["ArrowDown"], false, func() -> void: action_requested.emit("pull", {}), true)
	_ws_pull_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	r2.add_child(_ws_sync_btn)
	r2.add_child(_ws_pull_btn)
	_ws_ref_btn = _btn("", "Обновить локальный статус", ["ReloadSmall", "Reload"], false, func() -> void: action_requested.emit("refresh_all", {}))
	_ws_ref_btn.custom_minimum_size.x = _btn_h()
	r2.add_child(_ws_ref_btn)

	_ws_bar = ProgressBar.new()
	_ws_bar.indeterminate = true; _ws_bar.show_percentage = false
	_ws_bar.custom_minimum_size = Vector2(0, int(4 * _scale)); _ws_bar.visible = false
	hv.add_child(_ws_bar)

	_ws_status_lbl = _lbl("Готово", false, _ed_color("disabled_font_color", Color(0.7, 0.75, 0.8)))
	_ws_status_lbl.clip_text = true; _ws_status_lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_ws_status_lbl.add_theme_font_size_override("font_size", int(12 * _scale))
	hv.add_child(_ws_status_lbl)

	# === 3 ВКЛАДКИ: ИЗМЕНЕНИЯ | ЗАДАЧИ | GITHUB (Ветки внутри GitHub) ===
	_main_tabs = TabContainer.new()
	_main_tabs.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_main_tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_main_tabs.clip_tabs = true
	_main_tabs.get_tab_bar().scrolling_enabled = true
	_main_tabs.tab_changed.connect(func(tab: int) -> void:
		if tab == 1 and issues_tab != null: issues_tab.refresh_issues()
	)
	_view_workspace.add_child(_main_tabs)

	var t1 := _build_tab_changes(); t1.name = "Изменения"; _main_tabs.add_child(t1)
	issues_tab = GitIssuesScript.new()
	issues_tab.setup(cfg, cloud)
	issues_tab.name = "Задачи"
	issues_tab.branch_from_issue_requested.connect(func(bn: String) -> void: action_requested.emit("create_and_checkout_branch", {"name": bn}))
	issues_tab.status_message.connect(func(m: String, e: bool) -> void: cfg.add_log(m, e); set_status_text(m, e); refresh_logs())
	_main_tabs.add_child(issues_tab)
	var t3 := _build_tab_github(); t3.name = "GitHub"; _main_tabs.add_child(t3)


func _build_tab_changes() -> Control:
	var root := MarginContainer.new()
	root.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_theme_constant_override("margin_top", int(4 * _scale))

	_ch_list_box = VBoxContainer.new()
	_ch_list_box.add_theme_constant_override("separation", int(4 * _scale))
	root.add_child(_ch_list_box)

	var bar := HBoxContainer.new()
	_ch_list_box.add_child(bar)
	_ch_filter = LineEdit.new(); _ch_filter.placeholder_text = "Фильтр файлов..."; _ch_filter.right_icon = _ed_icon(["Search"]); _ch_filter.clear_button_enabled = true
	_ch_filter.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ch_filter.text_changed.connect(func(_s: String) -> void: _render_changes_tree())
	bar.add_child(_ch_filter)
	var b_sa := _btn("", "Добавить все файлы в индекс", ["Add"], false, func() -> void: action_requested.emit("stage_all", {})); b_sa.custom_minimum_size.x = _btn_h(); bar.add_child(b_sa)
	var b_ua := _btn("", "Убрать все из индекса", ["Remove"], false, func() -> void: action_requested.emit("unstage_all", {})); b_ua.custom_minimum_size.x = _btn_h(); bar.add_child(b_ua)

	_ch_over_lbl = _lbl("", true, _ed_color("warning_color", Color(1.0, 0.7, 0.3)))
	_ch_over_lbl.visible = false
	_ch_list_box.add_child(_ch_over_lbl)

	var clean_v := _panel_box()
	_ch_clean_box = clean_v.get_parent() as PanelContainer
	_ch_clean_box.visible = false
	_ch_clean_box.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_ch_list_box.add_child(_ch_clean_box)
	var cl_lbl := _lbl("✓ Рабочий каталог чист\nВсе изменения синхронизированы", true, _ed_color("success_color", Color(0.55, 0.9, 0.65)))
	cl_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	cl_lbl.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	cl_lbl.size_flags_vertical = Control.SIZE_EXPAND_FILL
	clean_v.add_child(cl_lbl)

	_ch_tree = _new_tree()
	_ch_tree.button_clicked.connect(_on_changes_btn)
	_ch_tree.item_activated.connect(_on_changes_activated)
	_ch_list_box.add_child(_ch_tree)

	var cv := _panel_box()
	_ch_list_box.add_child(cv.get_parent())

	var preset_row := HBoxContainer.new()
	cv.add_child(preset_row)
	_cm_preset = OptionButton.new(); _cm_preset.fit_to_longest_item = false; _cm_preset.clip_text = true; _cm_preset.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_cm_preset.item_selected.connect(func(idx: int) -> void:
		if idx <= 0: return
		var t := _cm_preset.get_item_text(idx)
		_cm_edit.text = t.substr(2) if t.begins_with("↺ ") else (t + " " + _cm_edit.text.strip_edges())
		_cm_preset.select(0)
	)
	preset_row.add_child(_cm_preset)
	preset_row.add_child(_btn("Авто", "Сгенерировать сообщение автоматически по изменённым файлам", ["AutoPlay", "Script"], false, func() -> void: action_requested.emit("fill_auto_commit_msg", {})))

	_cm_edit = TextEdit.new()
	_cm_edit.placeholder_text = "Сообщение (если пустое — придумается само)..."
	_cm_edit.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_cm_edit.custom_minimum_size = Vector2(0, int((58 if _is_mobile else 48) * _scale))
	cv.add_child(_cm_edit)

	# Одна главная кнопка Коммит + Push!
	_cm_push_btn = _btn("Коммит + Push ↑", "Зафиксировать изменения (автосообщение если пусто) и отправить на GitHub", ["ArrowUp"], true, func() -> void: _emit_commit(true), true)
	_cm_push_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	cv.add_child(_cm_push_btn)

	_ch_diff_box = VBoxContainer.new(); _ch_diff_box.visible = false; root.add_child(_ch_diff_box)
	var dh := HBoxContainer.new(); _ch_diff_box.add_child(dh)
	dh.add_child(_btn("Назад", "", ["Back"], false, func() -> void: _ch_diff_box.visible = false; _ch_list_box.visible = true))
	_diff_lbl = _lbl("", false); _diff_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL; _diff_lbl.clip_text = true; _diff_lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS; dh.add_child(_diff_lbl)
	_diff_st_btn = _btn("", "В индекс / Убрать", ["Add"], false, func() -> void:
		action_requested.emit("unstage_file" if _diff_staged else "stage_file", {"path": _diff_path})
		_ch_diff_box.visible = false; _ch_list_box.visible = true
	); _diff_st_btn.custom_minimum_size.x = _btn_h(); dh.add_child(_diff_st_btn)
	_diff_rev_btn = _btn("", "Откатить", ["UndoRedo", "Reload"], false, func() -> void: _ask_confirm("Отменить изменения в '%s'?" % _diff_path, "discard_file", {"path": _diff_path})); _diff_rev_btn.custom_minimum_size.x = _btn_h(); dh.add_child(_diff_rev_btn)
	_diff_rtl = RichTextLabel.new(); _diff_rtl.bbcode_enabled = true; _diff_rtl.selection_enabled = true; _diff_rtl.size_flags_vertical = Control.SIZE_EXPAND_FILL; _ch_diff_box.add_child(_diff_rtl)
	return root


func _build_tab_github() -> Control:
	var root := VBoxContainer.new()
	root.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_theme_constant_override("separation", int(4 * _scale))

	var nav := HBoxContainer.new()
	root.add_child(nav)
	_gh_btns.clear()
	var sub_names := ["Ветки", "Gists", "Настройки", "Журнал"]
	for i in sub_names.size():
		var b := _btn(sub_names[i], "", [], false, _select_gh_subpage.bind(i), true)
		b.toggle_mode = true
		b.button_pressed = (i == 0)
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		nav.add_child(b)
		_gh_btns.append(b)

	var stack := MarginContainer.new()
	stack.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	stack.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_child(stack)

	var p_br := _build_branches_subpage()
	stack.add_child(p_br)

	var p_g := VBoxContainer.new(); p_g.visible = false; stack.add_child(p_g)
	var gh := HBoxContainer.new(); p_g.add_child(gh)
	gh.add_child(_btn("Загрузить", "", ["Reload"], false, func() -> void: action_requested.emit("load_gists", {})))
	var b_gn := _btn("+ Новый Gist", "", ["Add"], true, func() -> void: _gist_file.text = "snippet.gd"; _gist_desc.text = ""; _gist_code.text = ""; _gist_dlg.popup_centered_clamped(Vector2i(int(380 * _scale), int(320 * _scale)), 0.92), true)
	b_gn.size_flags_horizontal = Control.SIZE_EXPAND_FILL; gh.add_child(b_gn)
	_gists_tree = _new_tree(); _gists_tree.button_clicked.connect(_on_gists_btn); p_g.add_child(_gists_tree)

	var p_set := _build_settings(); p_set.visible = false; stack.add_child(p_set)

	var p_log := VBoxContainer.new(); p_log.visible = false; stack.add_child(p_log)
	var lh := HBoxContainer.new(); p_log.add_child(lh)
	var b_cp := _btn("Копировать", "", ["ActionCopy"], false, func() -> void: DisplayServer.clipboard_set(_log_rtl.get_parsed_text())); b_cp.size_flags_horizontal = Control.SIZE_EXPAND_FILL; lh.add_child(b_cp)
	lh.add_child(_btn("Очистить", "", ["Remove"], false, func() -> void: cfg.clear_logs(); refresh_logs()))
	_log_rtl = RichTextLabel.new(); _log_rtl.bbcode_enabled = true; _log_rtl.selection_enabled = true; _log_rtl.size_flags_vertical = Control.SIZE_EXPAND_FILL; p_log.add_child(_log_rtl)

	_gh_pages = [p_br, p_g, p_set, p_log]
	return root


func _build_branches_subpage() -> Control:
	var v := VBoxContainer.new()
	v.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	v.size_flags_vertical = Control.SIZE_EXPAND_FILL
	v.add_theme_constant_override("separation", int(4 * _scale))

	var r1 := HBoxContainer.new(); v.add_child(r1)
	_br_opt = OptionButton.new(); _br_opt.fit_to_longest_item = false; _br_opt.clip_text = true; _br_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL; r1.add_child(_br_opt)
	r1.add_child(_btn("Перекл.", "", [], true, func() -> void:
		if _br_opt.selected >= 0:
			var m: Variant = _br_opt.get_item_metadata(_br_opt.selected)
			if typeof(m) == TYPE_DICTIONARY: action_requested.emit("checkout_branch", m as Dictionary)
	))
	var b_nb := _btn("", "Новая ветка", ["Add"], false, func() -> void: _ask_prompt("Новая ветка", "feature/ui", "create_branch")); b_nb.custom_minimum_size.x = _btn_h(); r1.add_child(b_nb)

	var r2 := HBoxContainer.new(); v.add_child(r2)
	var b_mg := _btn("Слить (Merge)", "", [], false, func() -> void:
		if _br_opt.selected >= 0:
			var m2: Variant = _br_opt.get_item_metadata(_br_opt.selected)
			if typeof(m2) == TYPE_DICTIONARY: action_requested.emit("merge_branch", m2 as Dictionary)
	, true); b_mg.size_flags_horizontal = Control.SIZE_EXPAND_FILL; r2.add_child(b_mg)
	r2.add_child(_btn("+ Тег", "", [], false, func() -> void: _ask_prompt("Создать тег", "v1.0.0", "create_tag")))
	var b_del := _btn("", "Удалить ветку", ["Remove"], false, func() -> void:
		if _br_opt.selected >= 0:
			var m3: Variant = _br_opt.get_item_metadata(_br_opt.selected)
			if typeof(m3) == TYPE_DICTIONARY: _ask_confirm("Удалить ветку '%s'?" % str((m3 as Dictionary).get("name", "")), "delete_branch", m3 as Dictionary)
	); b_del.custom_minimum_size.x = _btn_h(); r2.add_child(b_del)

	_commits_tree = _new_tree(); _commits_tree.item_selected.connect(_on_commit_selected); v.add_child(_commits_tree)

	var dv := _panel_box(); v.add_child(dv.get_parent())
	_commit_rtl = RichTextLabel.new(); _commit_rtl.bbcode_enabled = true; _commit_rtl.custom_minimum_size = Vector2(0, int(56 * _scale)); _commit_rtl.text = "Выберите коммит"; dv.add_child(_commit_rtl)
	var dbtns := HBoxContainer.new(); dv.add_child(dbtns)
	_co_commit_btn = _btn("Открыть версию", "", [], false, func() -> void:
		if not _selected_commit.is_empty(): _ask_confirm("Переключиться на %s?" % str(_selected_commit["oid"]).substr(0, 7), "checkout_oid", {"oid": _selected_commit["oid"]})
	, true); _co_commit_btn.disabled = true; _co_commit_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL; dbtns.add_child(_co_commit_btn)
	_br_commit_btn = _btn("Ветка отсюда", "", [], false, func() -> void:
		if not _selected_commit.is_empty(): action_requested.emit("create_branch", {"name": "fix-" + str(_selected_commit["oid"]).substr(0, 7), "oid": _selected_commit["oid"]})
	); _br_commit_btn.disabled = true; dbtns.add_child(_br_commit_btn)
	return v


func _build_settings() -> Control:
	var sc := ScrollContainer.new(); sc.size_flags_horizontal = Control.SIZE_EXPAND_FILL; sc.size_flags_vertical = Control.SIZE_EXPAND_FILL; sc.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	var v := VBoxContainer.new(); v.size_flags_horizontal = Control.SIZE_EXPAND_FILL; v.add_theme_constant_override("separation", int(7 * _scale)); sc.add_child(v)

	var pv := _panel_box(); v.add_child(pv.get_parent())
	pv.add_child(_lbl("Приватные настройки (только ваши)", false, _ed_color("accent_color", Color(0.55, 0.85, 1.0))))
	_priv_auth_lbl = _lbl(""); pv.add_child(_priv_auth_lbl)
	pv.add_child(_btn("Создать токен (все права, без срока)", "", ["ExternalLink"], false, func() -> void: OS.shell_open(GitConfigScript.GITHUB_PAT_NEW_URL)))
	var tr := HBoxContainer.new(); pv.add_child(tr)
	_priv_tok = LineEdit.new(); _priv_tok.placeholder_text = "Токен GitHub..."; _priv_tok.secret = true; _priv_tok.size_flags_horizontal = Control.SIZE_EXPAND_FILL; tr.add_child(_priv_tok)
	tr.add_child(_btn("Войти", "", [], true, func() -> void: action_requested.emit("login_token", {"token": _priv_tok.text.strip_edges()})))
	tr.add_child(_btn("Выйти", "", [], false, func() -> void: action_requested.emit("logout", {})))
	_priv_name = LineEdit.new(); _priv_name.placeholder_text = "Имя автора"; pv.add_child(_priv_name)
	_priv_email = LineEdit.new(); _priv_email.placeholder_text = "Email автора"; pv.add_child(_priv_email)
	_priv_autofetch = _chk("Умная автосинхронизация (без нагрузки и 429)"); pv.add_child(_priv_autofetch)
	_priv_interval = SpinBox.new(); _priv_interval.min_value = 10; _priv_interval.max_value = 900; _priv_interval.step = 5
	_row_field(pv, "Интервал (сек):", _priv_interval)
	_priv_autopull = _chk("Авто-Pull когда нет локальных правок"); pv.add_child(_priv_autopull)
	_priv_autozip = _chk("Автосинхронизация ZIP-проектов"); pv.add_child(_priv_autozip)
	_priv_autoup = _chk("Проверять обновления плагина"); pv.add_child(_priv_autoup)
	var dbox := HBoxContainer.new()
	_priv_dmob = SpinBox.new(); _priv_dmob.max_value = 100; _priv_dpc = SpinBox.new(); _priv_dpc.max_value = 100
	dbox.add_child(_priv_dmob); dbox.add_child(_priv_dpc)
	_row_field(pv, "Глубина (Тел / ПК):", dbox)
	_priv_touch = _chk("Тач-режим (увеличенные строки)"); pv.add_child(_priv_touch)
	pv.add_child(_btn("Сохранить приватные", "", ["Save"], true, _on_save_private))

	var jv := _panel_box(); v.add_child(jv.get_parent())
	jv.add_child(_lbl("Настройки проекта (.godot-git.cfg)", false, _ed_color("success_color", Color(0.55, 0.9, 0.65))))
	_proj_repo_lbl = _lbl(""); jv.add_child(_proj_repo_lbl)
	jv.add_child(_btn("Сменить репозиторий (Мастер)", "", ["Tools"], false, func() -> void: open_wizard(true)))
	_proj_br = LineEdit.new(); _proj_br.custom_minimum_size.x = int(100 * _scale); _row_field(jv, "Ветка по умолч.:", _proj_br)
	_proj_lim = SpinBox.new(); _proj_lim.min_value = 5; _proj_lim.max_value = 95; _row_field(jv, "Лимит файла (МБ):", _proj_lim)
	_proj_ign_exp = _chk("Игнорировать export_presets.cfg"); jv.add_child(_proj_ign_exp)
	_proj_autogen = _chk("Авто-шаблон .gitignore (Godot 4.8)"); jv.add_child(_proj_autogen)
	var jb := HBoxContainer.new(); jv.add_child(jb)
	jb.add_child(_btn("Обновить .gitignore", "", [], false, func() -> void: action_requested.emit("regen_gitignore", {})))
	var b_sj := _btn("Сохранить", "", ["Save"], true, _on_save_project); b_sj.size_flags_horizontal = Control.SIZE_EXPAND_FILL; jb.add_child(b_sj)

	var uv := _panel_box(); v.add_child(uv.get_parent())
	_up_lbl = _lbl(""); uv.add_child(_up_lbl)
	var ur := HBoxContainer.new(); uv.add_child(ur)
	var b_cu := _btn("Проверить", "", ["Reload"], false, func() -> void: action_requested.emit("check_plugin_update", {}), true); b_cu.size_flags_horizontal = Control.SIZE_EXPAND_FILL; ur.add_child(b_cu)
	_up_btn = _btn("Установить", "", ["ArrowUp"], true, func() -> void: action_requested.emit("install_plugin_update", {})); _up_btn.disabled = true; ur.add_child(_up_btn)
	ur.add_child(_btn("GitHub", "", ["ExternalLink"], false, func() -> void: OS.shell_open("https://github.com/" + GitConfigScript.SELF_UPDATE_REPO)))
	return sc


func _build_dialogs() -> void:
	_prompt_dlg = ConfirmationDialog.new(); _prompt_dlg.ok_button_text = "Создать"; _prompt_dlg.cancel_button_text = "Отмена"
	_prompt_edit = LineEdit.new(); _prompt_dlg.add_child(_prompt_edit)
	_prompt_dlg.confirmed.connect(func() -> void:
		var txt := _prompt_edit.text.strip_edges()
		if _prompt_act == "create_branch":
			var bn := GitConfigScript.sanitize_branch_name(txt)
			if not bn.is_empty(): action_requested.emit("create_branch", {"name": bn, "oid": ""})
		elif _prompt_act == "create_tag" and not txt.is_empty():
			action_requested.emit("create_tag", {"name": txt})
	)
	add_child(_prompt_dlg)

	_gist_dlg = ConfirmationDialog.new(); _gist_dlg.title = "Создать Gist"; _gist_dlg.ok_button_text = "Опубликовать"; _gist_dlg.cancel_button_text = "Отмена"
	var gv := VBoxContainer.new(); _gist_dlg.add_child(gv)
	var gr := HBoxContainer.new(); gv.add_child(gr)
	_gist_file = LineEdit.new(); _gist_file.placeholder_text = "snippet.gd"; _gist_file.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_gist_pub = _chk("Публичный"); gr.add_child(_gist_file); gr.add_child(_gist_pub)
	_gist_desc = LineEdit.new(); _gist_desc.placeholder_text = "Описание..."; gv.add_child(_gist_desc)
	_gist_code = TextEdit.new(); _gist_code.placeholder_text = "Код..."; _gist_code.size_flags_vertical = Control.SIZE_EXPAND_FILL; gv.add_child(_gist_code)
	gv.add_child(_btn("Взять открытый скрипт / выделение", "", [], false, func() -> void: action_requested.emit("grab_current_script_for_gist", {})))
	_gist_dlg.confirmed.connect(func() -> void:
		var fn := _gist_file.text.strip_edges() if not _gist_file.text.strip_edges().is_empty() else "snippet.gd"
		if not _gist_code.text.strip_edges().is_empty():
			action_requested.emit("create_gist", {"filename": fn, "content": _gist_code.text, "description": _gist_desc.text.strip_edges(), "public": _gist_pub.button_pressed})
	)
	add_child(_gist_dlg)

	_confirm_dlg = ConfirmationDialog.new(); _confirm_dlg.title = "Подтверждение"; _confirm_dlg.ok_button_text = "Да"; _confirm_dlg.cancel_button_text = "Отмена"
	_confirm_dlg.confirmed.connect(func() -> void:
		if not _confirm_act.is_empty(): action_requested.emit(_confirm_act, _confirm_data)
	)
	add_child(_confirm_dlg)


# ==============================================================================
# МАСТЕР И СОСТОЯНИЯ
# ==============================================================================

func open_wizard(force_repo: bool = false) -> void:
	_force_wizard = true; _zip_mode = false
	_wizard_step = 2 if (force_repo and cfg.is_logged_in()) else (1 if not cfg.is_logged_in() else 2)
	_update_mode_visibility()
	if cfg.is_logged_in() and _repos_cache.is_empty(): action_requested.emit("load_repos", {})


func close_wizard() -> void:
	_force_wizard = false; _zip_mode = false; _update_mode_visibility()


func show_zip_bootstrap_banner(show_it: bool, info_text: String = "") -> void:
	_zip_mode = show_it
	if not info_text.is_empty(): _wiz_zip_lbl.text = info_text
	_update_mode_visibility()


func _update_mode_visibility() -> void:
	var need := _force_wizard or _zip_mode or not cfg.is_project_configured() or not cfg.is_logged_in()
	_view_wizard.visible = need; _view_workspace.visible = not need
	_wiz_back_btn.visible = cfg.is_project_configured() and cfg.is_logged_in() and not _zip_mode
	if not need: return
	_wiz_auth.visible = false; _wiz_repo.visible = false; _wiz_confirm.visible = false; _wiz_zip.visible = false
	if _zip_mode: _wiz_title.text = "Проект из архива (ZIP)"; _wiz_sub.text = "Подключите историю к текущему репозиторию"; _wiz_zip.visible = true
	elif not cfg.is_logged_in(): _wiz_title.text = "Мастер · Шаг 1 из 2"; _wiz_sub.text = "Вход в GitHub"; _wiz_auth.visible = true
	elif _wizard_step == 3 and not _selected_repo.is_empty(): _wiz_title.text = "Мастер · Шаг 3"; _wiz_sub.text = str(_selected_repo.get("full_name", "")); _wiz_confirm.visible = true
	else:
		_wiz_title.text = "Мастер · Шаг 2 из 2"; _wiz_sub.text = "Выберите или создайте репозиторий"; _wiz_repo.visible = true
		if _repos_cache.is_empty(): action_requested.emit("load_repos", {})


func _render_wizard_repos() -> void:
	_wiz_repos_tree.clear()
	var root := _wiz_repos_tree.create_item()
	var q := _wiz_search.text.strip_edges()
	var list: Array[Dictionary] = _repos_cache
	if not q.is_empty():
		var names := PackedStringArray()
		for r_item in _repos_cache: names.append(str(r_item["full_name"]))
		var ms: Array[FuzzySearchMatch] = _fuzzy.search_all(q, names)
		list = []
		for m in ms: list.append(_repos_cache[m.original_index])
	var ic_lock := _ed_icon_safe(["Lock"], Color(0.95, 0.72, 0.35))
	var ic_pub := _ed_icon_safe(["AssetLib", "WorldEnvironment"], Color(0.45, 0.78, 0.98))
	for repo_d in list:
		var it := _wiz_repos_tree.create_item(root)
		it.set_text(0, "%s  [%s]" % [str(repo_d["full_name"]), str(repo_d["default_branch"])])
		it.set_icon(0, ic_lock if bool(repo_d["private"]) else ic_pub)
		it.set_metadata(0, repo_d)


func _on_wizard_repo_selected() -> void:
	var sel := _wiz_repos_tree.get_selected()
	if sel != null:
		var m: Variant = sel.get_metadata(0)
		if typeof(m) == TYPE_DICTIONARY: _selected_repo = m as Dictionary


func _on_wizard_repo_activated() -> void:
	_on_wizard_repo_selected()
	if _selected_repo.is_empty(): set_status_text("Выберите репозиторий из списка", true)
	else: action_requested.emit("inspect_and_link_repo", _selected_repo)


func show_link_choice_dialog(repo: Dictionary, inspect: Dictionary) -> void:
	_selected_repo = repo.duplicate()
	_selected_repo["default_branch"] = str(inspect.get("default_branch", repo.get("default_branch", "main")))
	_selected_repo["clone_url"] = str(inspect.get("clone_url", repo.get("clone_url", "")))
	var fn := str(_selected_repo.get("full_name", ""))
	if bool(inspect.get("boilerplate_only", false)):
		_wiz_confirm_lbl.text = "Репозиторий %s пуст (или только README/Лицензия).\nПлагин очистит заглушку и загрузит проект." % fn
		_wiz_b_force.text = "Очистить заглушку и загрузить проект"; _wiz_b_pull.visible = false; _wiz_b_keep.visible = false
	else:
		_wiz_confirm_lbl.text = "В %s уже есть файлы проекта. Выберите действие:" % fn
		_wiz_b_force.text = "Перезаписать GitHub моим проектом (Force Push)"; _wiz_b_pull.visible = true; _wiz_b_keep.visible = true
	_force_wizard = true; _wizard_step = 3; _update_mode_visibility()


# ==============================================================================
# ОБНОВЛЕНИЕ UI И УЛУЧШЕННОЕ ДЕРЕВО ИЗМЕНЕНИЙ
# ==============================================================================

func set_busy(busy: bool, msg: String = "") -> void:
	_is_busy = busy
	_ws_bar.visible = busy
	for b in [_ws_sync_btn, _ws_pull_btn, _ws_ref_btn, _cm_push_btn]:
		if b != null: b.disabled = busy
	if not msg.is_empty():
		_ws_status_lbl.text = msg; _wiz_sub.text = msg


func set_status_text(msg: String, is_err: bool = false) -> void:
	_ws_status_lbl.text = msg; _ws_status_lbl.tooltip_text = msg
	var col := _ed_color("error_color", Color(1.0, 0.5, 0.45)) if is_err else _ed_color("disabled_font_color", Color(0.75, 0.8, 0.85))
	_ws_status_lbl.add_theme_color_override("font_color", col)
	if _view_wizard.visible: _wiz_sub.text = msg; _wiz_sub.add_theme_color_override("font_color", col)


func sync_settings_to_ui() -> void:
	_ws_repo_lbl.text = cfg.repo_full_name if not cfg.repo_full_name.is_empty() else "Нет репозитория"
	_proj_repo_lbl.text = "Репозиторий: " + _ws_repo_lbl.text
	_priv_auth_lbl.text = ("Аккаунт: @" + cfg.github_login) if cfg.is_logged_in() else "Вход не выполнен"
	_priv_tok.text = cfg.github_token; _wiz_tok.text = cfg.github_token; _wiz_cid_edit.text = cfg.oauth_client_id
	_priv_name.text = cfg.author_name; _priv_email.text = cfg.author_email
	_priv_autofetch.button_pressed = cfg.auto_fetch_enabled; _priv_interval.value = cfg.auto_fetch_interval_sec
	_priv_autopull.button_pressed = cfg.auto_pull_when_clean; _priv_autozip.button_pressed = cfg.auto_bootstrap_zip
	_priv_autoup.button_pressed = cfg.auto_check_updates; _priv_dmob.value = cfg.shallow_depth_mobile; _priv_dpc.value = cfg.shallow_depth_desktop
	_priv_touch.button_pressed = cfg.compact_mobile_mode
	_proj_br.text = cfg.default_branch; _proj_lim.value = cfg.large_file_limit_mb
	_proj_ign_exp.button_pressed = cfg.ignore_export_presets; _proj_autogen.button_pressed = cfg.auto_generate_gitignore

	_cm_preset.clear(); _cm_preset.add_item("Быстрая вставка / история...")
	for p in GitConfigScript.COMMIT_PRESETS: _cm_preset.add_item(p)
	for m in cfg.recent_commits: _cm_preset.add_item("↺ " + m)

	var has_up := not cfg.cached_update_version.is_empty() and not cfg.cached_update_url.is_empty()
	_ws_up_btn.visible = has_up; _up_btn.disabled = not has_up
	_ws_up_btn.text = ("v" + cfg.cached_update_version) if has_up else ""
	_up_lbl.text = ("Версия %s → Доступна %s" % [GitConfigScript.PLUGIN_VERSION, cfg.cached_update_version]) if has_up else ("Версия %s · Автор: vovawe · github.com/%s" % [GitConfigScript.PLUGIN_VERSION, GitConfigScript.SELF_UPDATE_REPO])
	_update_mode_visibility()
	refresh_logs()


func update_status_view(st: Dictionary, ab: Dictionary) -> void:
	_last_status = st
	var br := str(st.get("branch", cfg.default_branch))
	if bool(st.get("detached", false)): br = str(st.get("head_oid", "")).substr(0, 7)
	_ws_branch_btn.text = br
	var ah := int(ab.get("ahead", 0)); var bh := int(ab.get("behind", 0))
	_ws_badge.text = (("%s%s" % [("↑%d " % ah) if ah > 0 else "", ("↓%d" % bh) if bh > 0 else ""])).strip_edges()
	var over: Array = st.get("oversized", [])
	_ch_over_lbl.visible = not over.is_empty()
	if not over.is_empty(): _ch_over_lbl.text = "Пропущены крупные файлы (>%d МБ): %d шт." % [cfg.large_file_limit_mb, over.size()]
	_render_changes_tree()


func _file_type_icon(rel_path: String) -> Texture2D:
	var ext := rel_path.get_extension().to_lower()
	if ext == "gd": return _ed_icon_safe(["GDScript", "Script"], Color(0.45, 0.78, 0.98))
	if ext == "tscn" or ext == "scn": return _ed_icon_safe(["PackedScene", "Node"], Color(0.55, 0.88, 0.65))
	if ext in ["tres", "res"]: return _ed_icon_safe(["ResourcePreloader", "Object"], Color(0.85, 0.75, 0.45))
	if ext in ["png", "webp", "jpg", "jpeg", "svg"]: return _ed_icon_safe(["ImageTexture", "Texture2D"], Color(0.85, 0.55, 0.95))
	if ext in ["ogg", "wav", "mp3"]: return _ed_icon_safe(["AudioStreamPlayer", "AudioStream"], Color(0.95, 0.7, 0.45))
	return _ed_icon_safe(["File", "TextFile"], Color(0.75, 0.8, 0.85))


func _format_file_label(rel_path: String, st_code: String) -> String:
	var fname := rel_path.get_file()
	var dir_p := rel_path.get_base_dir()
	var tag := "Изм"
	if st_code == "A": tag = "Доб"
	elif st_code == "D": tag = "Удал"
	elif st_code == "?": tag = "Нов"
	elif st_code == "U": tag = "Конфл"
	return ("[%s] %s  ·  %s" % [tag, fname, dir_p]) if not dir_p.is_empty() else ("[%s] %s" % [tag, fname])


func _render_changes_tree() -> void:
	_ch_tree.clear()
	var root := _ch_tree.create_item()
	if _last_status.is_empty():
		_ch_clean_box.visible = false; _ch_tree.visible = true
		_ch_tree.create_item(root).set_text(0, "Локальный Git не инициализирован")
		return

	var q := _ch_filter.text.strip_edges()
	var conf := _filter_items(_last_status.get("conflicted", []) as Array, q)
	var stg := _filter_items(_last_status.get("staged", []) as Array, q)
	var wrk := _filter_items((_last_status.get("unstaged", []) as Array) + (_last_status.get("untracked", []) as Array), q)

	if conf.is_empty() and stg.is_empty() and wrk.is_empty() and q.is_empty():
		_ch_clean_box.visible = true
		_ch_tree.visible = false
		return

	_ch_clean_box.visible = false
	_ch_tree.visible = true
	if conf.is_empty() and stg.is_empty() and wrk.is_empty():
		_ch_tree.create_item(root).set_text(0, "По фильтру ничего не найдено")
		return

	var ic_d := _ed_icon_safe(["Search", "File"], Color(0.55, 0.78, 0.95))
	var ic_a := _ed_icon_safe(["Add"], Color(0.45, 0.9, 0.55))
	var ic_r := _ed_icon_safe(["Remove"], Color(0.95, 0.5, 0.45))
	var ic_u := _ed_icon_safe(["UndoRedo", "Reload"], Color(0.95, 0.75, 0.4))
	var ic_o := _ed_icon_safe(["StatusSuccess", "CheckBox"], Color(0.45, 0.9, 0.55))

	if not conf.is_empty():
		var g1 := _ch_tree.create_item(root)
		g1.set_text(0, "Конфликты (%d)" % conf.size())
		g1.set_custom_bg_color(0, Color(0.45, 0.14, 0.14, 0.45))
		g1.set_custom_color(0, _ed_color("error_color", Color(1.0, 0.55, 0.55)))
		for it in conf:
			var p := str((it as Dictionary)["path"])
			var row := _ch_tree.create_item(g1)
			row.set_text(0, _format_file_label(p, "U"))
			row.set_icon(0, _file_type_icon(p))
			row.set_tooltip_text(0, p)
			row.set_metadata(0, {"path": p, "kind": "conflict"})
			row.add_button(0, ic_o, BTN_OURS, false, "Наша версия")
			row.add_button(0, ic_a, BTN_THEIRS, false, "Версия сервера")
			row.add_button(0, ic_d, BTN_MARK, false, "Отметить решённым")

	if not stg.is_empty():
		var g2 := _ch_tree.create_item(root)
		g2.set_text(0, "Готово к коммиту (%d)" % stg.size())
		g2.set_custom_bg_color(0, Color(0.14, 0.35, 0.2, 0.45))
		g2.set_custom_color(0, _ed_color("success_color", Color(0.55, 0.92, 0.65)))
		g2.add_button(0, ic_r, BTN_GRP_UNSTAGE_ALL, false, "Убрать все из индекса")
		for it2 in stg:
			var d2: Dictionary = it2
			var p2 := str(d2["path"])
			var row2 := _ch_tree.create_item(g2)
			row2.set_text(0, _format_file_label(p2, str(d2.get("status", "M"))))
			row2.set_icon(0, _file_type_icon(p2))
			row2.set_tooltip_text(0, p2)
			row2.set_metadata(0, {"path": p2, "staged": true, "kind": "file"})
			row2.add_button(0, ic_d, BTN_DIFF, false, "Смотреть Diff")
			row2.add_button(0, ic_r, BTN_UNSTAGE, false, "Убрать из индекса")

	if not wrk.is_empty():
		var g3 := _ch_tree.create_item(root)
		g3.set_text(0, "Изменённые и новые (%d)" % wrk.size())
		g3.set_custom_bg_color(0, Color(0.36, 0.28, 0.12, 0.45))
		g3.set_custom_color(0, _ed_color("warning_color", Color(0.95, 0.8, 0.45)))
		g3.add_button(0, ic_a, BTN_GRP_STAGE_ALL, false, "Добавить все в индекс")
		for it3 in wrk:
			var d3: Dictionary = it3
			var p3 := str(d3["path"])
			var row3 := _ch_tree.create_item(g3)
			row3.set_text(0, _format_file_label(p3, str(d3.get("status", "M"))))
			row3.set_icon(0, _file_type_icon(p3))
			row3.set_tooltip_text(0, p3)
			row3.set_metadata(0, {"path": p3, "staged": false, "kind": "file"})
			row3.add_button(0, ic_d, BTN_DIFF, false, "Смотреть Diff")
			row3.add_button(0, ic_a, BTN_STAGE, false, "Добавить в индекс")
			row3.add_button(0, ic_u, BTN_DISCARD, false, "Откатить изменения")


func _filter_items(items: Array, q: String) -> Array:
	if q.is_empty() or items.is_empty(): return items
	var paths := PackedStringArray()
	for it in items: paths.append(str((it as Dictionary)["path"]))
	var res: Array[FuzzySearchMatch] = _fuzzy.search_all(q, paths)
	var out: Array = []
	for m in res: out.append(items[m.original_index])
	return out


func _on_changes_btn(item: TreeItem, _col: int, id: int, _mb: int) -> void:
	if id == BTN_GRP_STAGE_ALL: action_requested.emit("stage_all", {}); return
	if id == BTN_GRP_UNSTAGE_ALL: action_requested.emit("unstage_all", {}); return
	var m: Variant = item.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY: return
	var md: Dictionary = m
	var p := str(md.get("path", ""))
	match id:
		BTN_DIFF: _diff_path = p; _diff_staged = bool(md.get("staged", false)); action_requested.emit("show_diff", {"path": p, "staged": _diff_staged})
		BTN_STAGE: action_requested.emit("stage_file", {"path": p})
		BTN_UNSTAGE: action_requested.emit("unstage_file", {"path": p})
		BTN_DISCARD: _ask_confirm("Отменить изменения в '%s'?" % p, "discard_file", {"path": p})
		BTN_OURS: action_requested.emit("resolve_conflict", {"path": p, "choice": "ours"})
		BTN_THEIRS: action_requested.emit("resolve_conflict", {"path": p, "choice": "theirs"})
		BTN_MARK: action_requested.emit("resolve_conflict", {"path": p, "choice": "mark"})


func _on_changes_activated() -> void:
	var item := _ch_tree.get_selected()
	if item == null: return
	var m: Variant = item.get_metadata(0)
	if typeof(m) == TYPE_DICTIONARY and str((m as Dictionary).get("kind", "")) == "file":
		var md: Dictionary = m
		_diff_path = str(md["path"]); _diff_staged = bool(md.get("staged", false))
		action_requested.emit("show_diff", {"path": _diff_path, "staged": _diff_staged})


func show_diff_result(rel: String, diff: Dictionary) -> void:
	_diff_path = rel; _ch_list_box.visible = false; _ch_diff_box.visible = true; _diff_lbl.text = rel
	_diff_st_btn.icon = _ed_icon_safe(["Remove"] if _diff_staged else ["Add"], Color(0.55, 0.85, 0.65))
	_diff_rev_btn.visible = not _diff_staged
	if bool(diff.get("binary", false)):
		_diff_rtl.text = "Бинарный файл (%s → %s)" % [GitConfigScript.format_bytes_ru(int(diff.get("old_size", 0))), GitConfigScript.format_bytes_ru(int(diff.get("new_size", 0)))]
		return
	var hunks: Array = diff.get("hunks", [])
	if hunks.is_empty(): _diff_rtl.text = "Отличий не найдено"; return
	var bb := PackedStringArray()
	for h in hunks:
		var hd: Dictionary = h
		bb.append("[color=#66b8ff]@@ -%d,%d +%d,%d @@[/color]" % [int(hd["old_start"]), int(hd["old_count"]), int(hd["new_start"]), int(hd["new_count"])])
		for ln in (hd["lines"] as Array):
			var lnd: Dictionary = ln
			var t := str(lnd["type"]); var txt := str(lnd["text"]).replace("[", "[lb]")
			if t == "+": bb.append("[color=#66e68a]+ %s[/color]" % txt)
			elif t == "-": bb.append("[color=#ff7272]- %s[/color]" % txt)
			else: bb.append("[color=#99a3ad]  %s[/color]" % txt)
	_diff_rtl.text = "\n".join(bb)


func update_history_view(branches: Dictionary, commits: Array) -> void:
	_branches_cache = branches
	_commits_cache.clear()
	for c in commits: _commits_cache.append(c as Dictionary)
	_br_opt.clear()
	var cur := str(branches.get("current", ""))
	var idx := 0
	for b in (branches.get("local", []) as Array):
		var nm := str((b as Dictionary)["name"])
		_br_opt.add_item("⎇ " + nm, idx); _br_opt.set_item_metadata(idx, {"name": nm, "remote": false, "oid": str((b as Dictionary)["oid"])})
		if nm == cur: _br_opt.select(idx)
		idx += 1
	for rb in (branches.get("remote", []) as Array):
		var rnm := str((rb as Dictionary)["name"])
		_br_opt.add_item("☁ " + rnm, idx); _br_opt.set_item_metadata(idx, {"name": rnm.trim_prefix("origin/"), "remote": true, "oid": str((rb as Dictionary)["oid"])})
		idx += 1
	_commits_tree.clear()
	var root := _commits_tree.create_item()
	for c2 in _commits_cache:
		var it := _commits_tree.create_item(root)
		it.set_text(0, "%s · %s (%s)" % [str(c2["oid"]).substr(0, 7), str(c2["message"]).split("\n")[0], GitConfigScript.format_time_ago_ru(int(c2["author_time"]))])
		it.set_metadata(0, c2)


func _on_commit_selected() -> void:
	var sel := _commits_tree.get_selected()
	if sel == null: return
	var m: Variant = sel.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY: return
	_selected_commit = m as Dictionary; _co_commit_btn.disabled = false; _br_commit_btn.disabled = false
	_commit_rtl.text = "[b]%s[/b] (%s) · %s\n%s" % [str(_selected_commit["oid"]).substr(0, 10), GitConfigScript.format_time_ago_ru(int(_selected_commit["author_time"])), str(_selected_commit["author_name"]), str(_selected_commit["message"]).replace("[", "[lb]")]


func set_repos_list(repos: Array) -> void:
	_repos_cache.clear()
	for r_item in repos: _repos_cache.append(r_item as Dictionary)
	_render_wizard_repos()


func set_gists_list(gists: Array) -> void:
	_gists_cache.clear()
	for g in gists: _gists_cache.append(g as Dictionary)
	_gists_tree.clear()
	var root := _gists_tree.create_item()
	var ic_c := _ed_icon_safe(["ActionCopy"], Color(0.55, 0.85, 0.95))
	var ic_w := _ed_icon_safe(["ExternalLink"], Color(0.75, 0.8, 0.85))
	for gd in _gists_cache:
		var files: PackedStringArray = gd["files"]
		var row := _gists_tree.create_item(root)
		row.set_text(0, "%s %s" % [", ".join(files), str(gd["description"])])
		row.set_metadata(0, gd)
		row.add_button(0, ic_c, BTN_GIST_CP, false, "Копировать ссылку")
		row.add_button(0, ic_w, BTN_GIST_WEB, false, "Открыть")


func append_gist_immediate(gd: Dictionary) -> void:
	_gists_cache.push_front(gd)
	set_gists_list(_gists_cache)


func _on_gists_btn(item: TreeItem, _col: int, id: int, _mb: int) -> void:
	var m: Variant = item.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY: return
	var gd: Dictionary = m
	if id == BTN_GIST_CP: DisplayServer.clipboard_set(str(gd["html_url"])); set_status_text("Ссылка на Gist скопирована")
	elif id == BTN_GIST_WEB: OS.shell_open(str(gd["html_url"]))


func fill_gist_editor(filename: String, content: String) -> void:
	_main_tabs.current_tab = 2
	_select_gh_subpage(1)
	_gist_file.text = filename; _gist_code.text = content
	if not _gist_dlg.visible: _gist_dlg.popup_centered_clamped(Vector2i(int(380 * _scale), int(320 * _scale)), 0.92)


func set_commit_message(msg: String) -> void:
	_cm_edit.text = msg


func clear_commit_message() -> void:
	_cm_edit.text = ""


func show_oauth_device_code(user_code: String, verify_url: String, client_id: String, device_code: String, interval_sec: float) -> void:
	_wiz_oauth_box.visible = true; _oauth_cid = client_id; _oauth_dcode = device_code
	DisplayServer.clipboard_set(user_code)
	_wiz_oauth_lbl.text = "Код скопирован: %s\nПодтвердите вход в браузере..." % user_code
	OS.shell_open(verify_url)
	_oauth_timer.wait_time = maxf(5.0, interval_sec); _oauth_timer.start()


func stop_oauth_polling() -> void:
	if _oauth_timer != null: _oauth_timer.stop()


func refresh_logs() -> void:
	if _log_rtl == null: return
	var lines := PackedStringArray()
	for entry in cfg.get_logs_snapshot():
		var col := "#ff7070" if bool(entry["err"]) else "#b8c4d0"
		lines.append("[color=#708090][%s][/color] [color=%s]%s[/color]" % [str(entry["time"]), col, str(entry["msg"]).replace("[", "[lb]")])
	_log_rtl.text = "\n".join(lines)


func _select_gh_subpage(idx: int) -> void:
	for i in _gh_pages.size(): _gh_pages[i].visible = (i == idx)
	for i in _gh_btns.size(): _gh_btns[i].button_pressed = (i == idx)


func _open_branch_quick_menu() -> void:
	_branch_popup.clear()
	var idx := 0
	for b in (_branches_cache.get("local", []) as Array):
		var nm := str((b as Dictionary)["name"])
		_branch_popup.add_item("⎇ " + nm, idx); _branch_popup.set_item_metadata(idx, {"name": nm, "remote": false}); idx += 1
	for rb in (_branches_cache.get("remote", []) as Array):
		var rnm := str((rb as Dictionary)["name"])
		_branch_popup.add_item("☁ " + rnm, idx); _branch_popup.set_item_metadata(idx, {"name": rnm.trim_prefix("origin/"), "remote": true}); idx += 1
	if idx == 0: return
	var rect: Rect2 = _ws_branch_btn.get_screen_rect()
	_branch_popup.popup(Rect2i(Vector2i(int(rect.position.x), int(rect.end.y)), Vector2i(int(180 * _scale), 0)))


func _emit_commit(and_push: bool) -> void:
	action_requested.emit("commit", {"message": _cm_edit.text.strip_edges(), "and_push": and_push})


func _on_save_private() -> void:
	cfg.github_token = _priv_tok.text.strip_edges(); cfg.oauth_client_id = _wiz_cid_edit.text.strip_edges()
	cfg.author_name = _priv_name.text.strip_edges(); cfg.author_email = _priv_email.text.strip_edges()
	cfg.auto_fetch_enabled = _priv_autofetch.button_pressed; cfg.auto_fetch_interval_sec = int(_priv_interval.value)
	cfg.auto_pull_when_clean = _priv_autopull.button_pressed; cfg.auto_bootstrap_zip = _priv_autozip.button_pressed
	cfg.auto_check_updates = _priv_autoup.button_pressed; cfg.shallow_depth_mobile = int(_priv_dmob.value)
	cfg.shallow_depth_desktop = int(_priv_dpc.value); cfg.compact_mobile_mode = _priv_touch.button_pressed
	cfg.save_private(); action_requested.emit("private_settings_saved", {})


func _on_save_project() -> void:
	cfg.default_branch = GitConfigScript.sanitize_branch_name(_proj_br.text)
	if cfg.default_branch.is_empty(): cfg.default_branch = "main"
	cfg.large_file_limit_mb = int(_proj_lim.value); cfg.ignore_export_presets = _proj_ign_exp.button_pressed
	cfg.auto_generate_gitignore = _proj_autogen.button_pressed; cfg.save_project()
	action_requested.emit("project_settings_saved", {})


func _ask_confirm(text: String, action: String, payload: Dictionary) -> void:
	_confirm_act = action; _confirm_data = payload; _confirm_dlg.dialog_text = text
	_confirm_dlg.popup_centered_clamped(Vector2i(int(340 * _scale), int(140 * _scale)), 0.92)


func _ask_prompt(title_txt: String, hint: String, action: String) -> void:
	_prompt_act = action; _prompt_dlg.title = title_txt; _prompt_edit.text = ""; _prompt_edit.placeholder_text = hint
	_prompt_dlg.popup_centered_clamped(Vector2i(int(340 * _scale), int(140 * _scale)), 0.92)
