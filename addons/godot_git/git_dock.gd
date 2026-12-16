@tool
extends VBoxContainer

## Переработанный адаптивный интерфейс Godot Git (RU) для Godot 4.8 (Linux / Android).
## Использует нативную тему и иконки редактора, Tree-списки, полноразмерный Diff
## и встроенный пошаговый Мастер подключения проекта.

const GitConfigScript = preload("res://addons/godot_git/git_config.gd")

signal action_requested(action: String, payload: Dictionary)

const BTN_DIFF := 1
const BTN_STAGE := 2
const BTN_UNSTAGE := 3
const BTN_DISCARD := 4
const BTN_OURS := 5
const BTN_THEIRS := 6
const BTN_MARK := 7
const BTN_ISSUE_BRANCH := 11
const BTN_ISSUE_TOGGLE := 12
const BTN_ISSUE_WEB := 13
const BTN_GIST_COPY := 21
const BTN_GIST_WEB := 22

var cfg: GitConfigScript
var _is_busy: bool = false
var _is_mobile: bool = false
var _scale: float = 1.0
var _fuzzy := FuzzySearch.new()
var _force_wizard: bool = false
var _wizard_step: int = 1
var _zip_mode: bool = false

# Кэш данных
var _last_status: Dictionary = {}
var _last_ahead_behind: Dictionary = {"ahead": 0, "behind": 0}
var _repos_cache: Array[Dictionary] = []
var _issues_cache: Array[Dictionary] = []
var _gists_cache: Array[Dictionary] = []
var _commits_cache: Array[Dictionary] = []
var _branches_cache: Dictionary = {}
var _selected_repo: Dictionary = {}
var _selected_commit: Dictionary = {}
var _current_diff_path: String = ""
var _current_diff_staged: bool = false
var _pending_confirm_action: String = ""
var _pending_confirm_payload: Dictionary = {}
var _fallback_icons: Dictionary = {}

var _oauth_poll_timer: Timer = null
var _oauth_client_id: String = ""
var _oauth_device_code: String = ""

# Корневые переключатели (Мастер / Рабочая область)
var _view_wizard: VBoxContainer
var _view_workspace: VBoxContainer

# Элементы Мастера настройки
var _wiz_title_lbl: Label
var _wiz_sub_lbl: Label
var _wiz_back_to_ws_btn: Button
var _wiz_step_auth: VBoxContainer
var _wiz_step_repo: VBoxContainer
var _wiz_step_confirm: VBoxContainer
var _wiz_step_zip: VBoxContainer
var _wiz_token_edit: LineEdit
var _wiz_oauth_toggle_btn: Button
var _wiz_oauth_box: VBoxContainer
var _wiz_client_id_edit: LineEdit
var _wiz_oauth_code_lbl: Label
var _wiz_repo_search: LineEdit
var _wiz_repos_tree: Tree
var _wiz_create_box: PanelContainer
var _wiz_new_name_edit: LineEdit
var _wiz_new_desc_edit: LineEdit
var _wiz_new_priv_chk: CheckBox
var _wiz_confirm_lbl: Label
var _wiz_btn_force: Button
var _wiz_btn_pull: Button
var _wiz_btn_attach: Button
var _wiz_zip_lbl: Label

# Шапка рабочего экрана
var _ws_repo_lbl: Label
var _ws_branch_btn: Button
var _ws_sync_badge: Label
var _ws_menu_btn: MenuButton
var _ws_update_btn: Button
var _ws_sync_btn: Button
var _ws_pull_btn: Button
var _ws_push_btn: Button
var _ws_refresh_btn: Button
var _ws_busy_bar: ProgressBar
var _ws_status_lbl: Label
var _branch_popup: PopupMenu

# Основные вкладки
var _main_tabs: TabContainer

# Вкладка 1: Изменения + полноразмерный Diff
var _changes_list_page: VBoxContainer
var _changes_diff_page: VBoxContainer
var _filter_files_edit: LineEdit
var _oversized_lbl: Label
var _changes_tree: Tree
var _diff_title_lbl: Label
var _diff_rtl: RichTextLabel
var _diff_stage_btn: Button
var _diff_discard_btn: Button
var _commit_preset_opt: OptionButton
var _commit_msg_edit: TextEdit
var _commit_btn: Button
var _commit_push_btn: Button

# Вкладка 2: Ветки и История
var _branch_opt: OptionButton
var _commits_tree: Tree
var _commit_detail_rtl: RichTextLabel
var _checkout_commit_btn: Button
var _branch_from_commit_btn: Button

# Вкладка 3: GitHub (Задачи / Gists / Настройки / Журнал)
var _gh_nav_btns: Array[Button] = []
var _gh_pages: Array[Control] = []
var _issues_state_opt: OptionButton
var _issues_tree: Tree
var _gists_tree: Tree

# Настройки (внутри вкладки 3)
var _priv_auth_lbl: Label
var _priv_token_edit: LineEdit
var _priv_name_edit: LineEdit
var _priv_email_edit: LineEdit
var _priv_autofetch_chk: CheckBox
var _priv_interval_spin: SpinBox
var _priv_autopull_chk: CheckBox
var _priv_autozip_chk: CheckBox
var _priv_autoupdate_chk: CheckBox
var _priv_depth_mob_spin: SpinBox
var _priv_depth_pc_spin: SpinBox
var _priv_touch_chk: CheckBox
var _proj_repo_lbl: Label
var _proj_branch_edit: LineEdit
var _proj_limit_spin: SpinBox
var _proj_ignore_export_chk: CheckBox
var _proj_autogen_gi_chk: CheckBox
var _update_info_lbl: Label
var _install_update_btn: Button
var _log_rtl: RichTextLabel

# Модальные окна
var _new_branch_dlg: ConfirmationDialog
var _new_branch_edit: LineEdit
var _new_tag_dlg: ConfirmationDialog
var _new_tag_edit: LineEdit
var _new_issue_dlg: ConfirmationDialog
var _issue_title_edit: LineEdit
var _issue_body_edit: TextEdit
var _new_gist_dlg: ConfirmationDialog
var _gist_file_edit: LineEdit
var _gist_desc_edit: LineEdit
var _gist_code_edit: TextEdit
var _gist_public_chk: CheckBox
var _confirm_dlg: ConfirmationDialog


func _init(p_cfg: GitConfigScript = null) -> void:
	cfg = p_cfg if p_cfg != null else GitConfigScript.new()


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scale = EditorInterface.get_editor_scale() if Engine.is_editor_hint() else 1.0
	_is_mobile = cfg.is_mobile_platform() or DisplayServer.is_touchscreen_available() or cfg.compact_mobile_mode
	_build_ui()

	_oauth_poll_timer = Timer.new()
	_oauth_poll_timer.wait_time = 5.0
	_oauth_poll_timer.one_shot = false
	_oauth_poll_timer.timeout.connect(_on_oauth_poll_tick)
	add_child(_oauth_poll_timer)

	sync_settings_to_ui()


# ==============================================================================
# ПОМОЩНИКИ НАТИВНОЙ ТЕМЫ GODOT 4.8
# ==============================================================================

func _ed_theme() -> Theme:
	if Engine.is_editor_hint():
		return EditorInterface.get_editor_theme()
	return null


func _ed_icon(names: Array[String]) -> Texture2D:
	var th := _ed_theme()
	if th == null:
		return null
	for nm in names:
		if th.has_icon(nm, &"EditorIcons"):
			return th.get_icon(nm, &"EditorIcons")
	return null


func _ed_icon_safe(names: Array[String], fallback_color: Color) -> Texture2D:
	var ic := _ed_icon(names)
	if ic != null:
		return ic
	var key := fallback_color.to_html()
	if _fallback_icons.has(key):
		return _fallback_icons[key] as Texture2D
	var img := Image.create(12, 12, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	for y in range(2, 10):
		for x in range(2, 10):
			img.set_pixel(x, y, fallback_color)
	var tex := ImageTexture.create_from_image(img)
	_fallback_icons[key] = tex
	return tex


func _ed_color(cname: String, fallback: Color) -> Color:
	var th := _ed_theme()
	if th != null and th.has_color(cname, &"Editor"):
		return th.get_color(cname, &"Editor")
	return fallback


func _row_btn_h() -> int:
	return int((38 if _is_mobile else 28) * _scale)


func _make_btn(text: String, tip: String = "", icon_names: Array[String] = [], accent: bool = false) -> Button:
	var b := Button.new()
	b.text = text
	b.tooltip_text = tip
	b.custom_minimum_size = Vector2(0, _row_btn_h())
	b.clip_text = true
	if not icon_names.is_empty():
		var ic := _ed_icon(icon_names)
		if ic != null:
			b.icon = ic
	if accent:
		var acc := _ed_color("accent_color", Color(0.28, 0.56, 0.92))
		var sb := StyleBoxFlat.new()
		sb.bg_color = Color(acc.r, acc.g, acc.b, 0.28)
		sb.border_color = Color(acc.r, acc.g, acc.b, 0.75)
		sb.set_border_width_all(1)
		sb.set_corner_radius_all(int(4 * _scale))
		sb.content_margin_left = int(8 * _scale)
		sb.content_margin_right = int(8 * _scale)
		b.add_theme_stylebox_override("normal", sb)
		var sb_h := sb.duplicate() as StyleBoxFlat
		sb_h.bg_color = Color(acc.r, acc.g, acc.b, 0.42)
		b.add_theme_stylebox_override("hover", sb_h)
	return b


func _make_section_panel() -> PanelContainer:
	var p := PanelContainer.new()
	var th := _ed_theme()
	if th != null and th.has_stylebox(&"panel", &"Panel"):
		p.add_theme_stylebox_override("panel", th.get_stylebox(&"panel", &"Panel"))
	return p


func _setup_tree(t: Tree) -> void:
	t.hide_root = true
	t.columns = 1
	t.select_mode = Tree.SELECT_ROW
	t.allow_reselect = true
	t.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	t.size_flags_vertical = Control.SIZE_EXPAND_FILL
	t.add_theme_constant_override("v_separation", int((10 if _is_mobile else 4) * _scale))


# ==============================================================================
# СБОРКА ИНТЕРФЕЙСА
# ==============================================================================

func _build_ui() -> void:
	add_theme_constant_override("separation", int(4 * _scale))

	_view_wizard = VBoxContainer.new()
	_view_wizard.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_view_wizard.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_view_wizard.add_theme_constant_override("separation", int(6 * _scale))
	add_child(_view_wizard)
	_build_wizard_ui()

	_view_workspace = VBoxContainer.new()
	_view_workspace.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_view_workspace.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_view_workspace.add_theme_constant_override("separation", int(4 * _scale))
	add_child(_view_workspace)
	_build_workspace_ui()

	_build_dialogs()


func _build_wizard_ui() -> void:
	var scroll := ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_view_wizard.add_child(scroll)

	var box := VBoxContainer.new()
	box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	box.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_theme_constant_override("separation", int(8 * _scale))
	scroll.add_child(box)

	var hdr := _make_section_panel()
	box.add_child(hdr)
	var hv := VBoxContainer.new()
	hdr.add_child(hv)
	var top := HBoxContainer.new()
	hv.add_child(top)
	_wiz_title_lbl = Label.new()
	_wiz_title_lbl.text = "Мастер настройки Git"
	_wiz_title_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_wiz_title_lbl.add_theme_color_override("font_color", _ed_color("accent_color", Color(0.5, 0.8, 1.0)))
	top.add_child(_wiz_title_lbl)

	_wiz_back_to_ws_btn = _make_btn("К проекту", "Вернуться к панели Git", ["Forward"])
	_wiz_back_to_ws_btn.visible = false
	_wiz_back_to_ws_btn.pressed.connect(func() -> void:
		_force_wizard = false
		_update_mode_visibility()
	)
	top.add_child(_wiz_back_to_ws_btn)

	_wiz_sub_lbl = Label.new()
	_wiz_sub_lbl.text = "Подключите GitHub за 2 простых шага"
	_wiz_sub_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_wiz_sub_lbl.add_theme_color_override("font_color", _ed_color("disabled_font_color", Color(0.65, 0.7, 0.75)))
	hv.add_child(_wiz_sub_lbl)

	# --- ШАГ 1: ВХОД В GITHUB ---
	_wiz_step_auth = VBoxContainer.new()
	_wiz_step_auth.add_theme_constant_override("separation", int(6 * _scale))
	box.add_child(_wiz_step_auth)

	var auth_info := Label.new()
	auth_info.text = "1. Войдите в GitHub (все галочки прав и бессрочный срок выбраны автоматически — нажмите Generate token и вставьте токен сюда):"
	auth_info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_wiz_step_auth.add_child(auth_info)

	var b_tok_page := _make_btn("Создать токен (все права, без срока)", "Откроет GitHub со всеми включёнными правами и No expiration", ["ExternalLink"])
	b_tok_page.pressed.connect(func() -> void: OS.shell_open(GitConfigScript.GITHUB_PAT_NEW_URL))
	_wiz_step_auth.add_child(b_tok_page)

	_wiz_token_edit = LineEdit.new()
	_wiz_token_edit.placeholder_text = "Вставьте токен (ghp_... / github_pat_...)"
	_wiz_token_edit.secret = true
	_wiz_step_auth.add_child(_wiz_token_edit)

	var b_login := _make_btn("Войти и продолжить", "", ["StatusSuccess", "CheckBox"], true)
	b_login.pressed.connect(func() -> void:
		action_requested.emit("login_token", {"token": _wiz_token_edit.text.strip_edges()})
	)
	_wiz_step_auth.add_child(b_login)

	_wiz_oauth_toggle_btn = _make_btn("Войти по коду (OAuth) ▾", "Альтернативный вход если у вас есть OAuth Client ID")
	_wiz_oauth_toggle_btn.pressed.connect(func() -> void:
		_wiz_oauth_box.visible = not _wiz_oauth_box.visible
	)
	_wiz_step_auth.add_child(_wiz_oauth_toggle_btn)

	_wiz_oauth_box = VBoxContainer.new()
	_wiz_oauth_box.visible = false
	_wiz_step_auth.add_child(_wiz_oauth_box)
	_wiz_client_id_edit = LineEdit.new()
	_wiz_client_id_edit.placeholder_text = "OAuth Client ID..."
	_wiz_oauth_box.add_child(_wiz_client_id_edit)
	var b_oauth := _make_btn("Запросить код входа")
	b_oauth.pressed.connect(func() -> void:
		var cid := _wiz_client_id_edit.text.strip_edges()
		if cid.is_empty(): cid = cfg.get_effective_client_id()
		if cid.is_empty():
			set_status_text("Введите OAuth Client ID или используйте вход по токену", true)
			return
		action_requested.emit("start_oauth", {"client_id": cid})
	)
	_wiz_oauth_box.add_child(b_oauth)
	_wiz_oauth_code_lbl = Label.new()
	_wiz_oauth_code_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_wiz_oauth_box.add_child(_wiz_oauth_code_lbl)

	# --- ШАГ 2: ВЫБОР ИЛИ СОЗДАНИЕ РЕПОЗИТОРИЯ ---
	_wiz_step_repo = VBoxContainer.new()
	_wiz_step_repo.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_wiz_step_repo.add_theme_constant_override("separation", int(6 * _scale))
	box.add_child(_wiz_step_repo)

	var rh := HBoxContainer.new()
	_wiz_step_repo.add_child(rh)
	_wiz_repo_search = LineEdit.new()
	_wiz_repo_search.placeholder_text = "Найти репозиторий..."
	_wiz_repo_search.right_icon = _ed_icon(["Search"])
	_wiz_repo_search.clear_button_enabled = true
	_wiz_repo_search.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_wiz_repo_search.text_changed.connect(func(_t: String) -> void: _render_wizard_repos())
	rh.add_child(_wiz_repo_search)

	var b_rload := _make_btn("", "Обновить список репо", ["Reload"])
	b_rload.custom_minimum_size.x = _row_btn_h()
	b_rload.pressed.connect(func() -> void: action_requested.emit("load_repos", {}))
	rh.add_child(b_rload)

	var b_rnew := _make_btn("+ Новый", "Создать новый репозиторий на GitHub", ["Add"], true)
	b_rnew.pressed.connect(func() -> void: _wiz_create_box.visible = not _wiz_create_box.visible)
	rh.add_child(b_rnew)

	_wiz_create_box = _make_section_panel()
	_wiz_create_box.visible = false
	_wiz_step_repo.add_child(_wiz_create_box)
	var nrv := VBoxContainer.new()
	nrv.add_theme_constant_override("separation", int(4 * _scale))
	_wiz_create_box.add_child(nrv)
	_wiz_new_name_edit = LineEdit.new()
	_wiz_new_name_edit.placeholder_text = "Имя нового репозитория (латиницей)..."
	nrv.add_child(_wiz_new_name_edit)
	_wiz_new_desc_edit = LineEdit.new()
	_wiz_new_desc_edit.placeholder_text = "Описание (необязательно)"
	nrv.add_child(_wiz_new_desc_edit)
	_wiz_new_priv_chk = CheckBox.new()
	_wiz_new_priv_chk.text = "Приватный репозиторий"
	_wiz_new_priv_chk.button_pressed = true
	nrv.add_child(_wiz_new_priv_chk)
	var b_cr_go := _make_btn("Создать и загрузить проект", "", ["ArrowUp"], true)
	b_cr_go.pressed.connect(func() -> void:
		var nm := _wiz_new_name_edit.text.strip_edges()
		if nm.is_empty():
			set_status_text("Введите имя нового репозитория", true)
			return
		action_requested.emit("create_and_link_repo", {
			"name": nm,
			"description": _wiz_new_desc_edit.text.strip_edges(),
			"private": _wiz_new_priv_chk.button_pressed,
		})
	)
	nrv.add_child(b_cr_go)

	_wiz_repos_tree = Tree.new()
	_setup_tree(_wiz_repos_tree)
	_wiz_repos_tree.custom_minimum_size = Vector2(0, int(220 * _scale))
	_wiz_repos_tree.item_selected.connect(_on_wizard_repo_selected)
	_wiz_repos_tree.item_activated.connect(_on_wizard_repo_activated)
	_wiz_step_repo.add_child(_wiz_repos_tree)

	var b_next_repo := _make_btn("Подключить выбранный репозиторий →", "", [], true)
	b_next_repo.pressed.connect(_on_wizard_repo_activated)
	_wiz_step_repo.add_child(b_next_repo)

	# --- ШАГ 3: ПОДТВЕРЖДЕНИЕ ВЫБРАННОГО РЕПОЗИТОРИЯ ---
	_wiz_step_confirm = VBoxContainer.new()
	_wiz_step_confirm.add_theme_constant_override("separation", int(6 * _scale))
	box.add_child(_wiz_step_confirm)

	_wiz_confirm_lbl = Label.new()
	_wiz_confirm_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_wiz_step_confirm.add_child(_wiz_confirm_lbl)

	_wiz_btn_force = _make_btn("Загрузить проект на GitHub", "", ["ArrowUp"], true)
	_wiz_btn_force.pressed.connect(func() -> void:
		action_requested.emit("execute_link_repo", {"repo": _selected_repo, "mode": "force_init"})
	)
	_wiz_step_confirm.add_child(_wiz_btn_force)

	_wiz_btn_pull = _make_btn("Скачать проект с GitHub (обновить файлы)", "", ["ArrowDown"])
	_wiz_btn_pull.pressed.connect(func() -> void:
		action_requested.emit("execute_link_repo", {"repo": _selected_repo, "mode": "pull_overwrite"})
	)
	_wiz_step_confirm.add_child(_wiz_btn_pull)

	_wiz_btn_attach = _make_btn("Подключить без перезаписи моих файлов")
	_wiz_btn_attach.pressed.connect(func() -> void:
		action_requested.emit("execute_link_repo", {"repo": _selected_repo, "mode": "attach_keep"})
	)
	_wiz_step_confirm.add_child(_wiz_btn_attach)

	var b_back_r := _make_btn("← Выбрать другой репозиторий", "", ["Back"])
	b_back_r.pressed.connect(func() -> void:
		_wizard_step = 2
		_update_mode_visibility()
	)
	_wiz_step_confirm.add_child(b_back_r)

	# --- ЭКРАН ВОССТАНОВЛЕНИЯ ИЗ ZIP ---
	_wiz_step_zip = VBoxContainer.new()
	_wiz_step_zip.add_theme_constant_override("separation", int(6 * _scale))
	box.add_child(_wiz_step_zip)

	_wiz_zip_lbl = Label.new()
	_wiz_zip_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_wiz_step_zip.add_child(_wiz_zip_lbl)

	var b_zip_sync := _make_btn("Синхронизировать и обновить файлы", "", ["Reload"], true)
	b_zip_sync.pressed.connect(func() -> void: action_requested.emit("bootstrap_zip", {"overwrite": true}))
	_wiz_step_zip.add_child(b_zip_sync)

	var b_zip_keep := _make_btn("Подключить историю, оставив мои файлы")
	b_zip_keep.pressed.connect(func() -> void: action_requested.emit("bootstrap_zip", {"overwrite": false}))
	_wiz_step_zip.add_child(b_zip_keep)

	var b_zip_other := _make_btn("Выбрать другой репозиторий")
	b_zip_other.pressed.connect(func() -> void:
		_zip_mode = false
		_wizard_step = 2
		_update_mode_visibility()
		action_requested.emit("load_repos", {})
	)
	_wiz_step_zip.add_child(b_zip_other)


func _build_workspace_ui() -> void:
	# --- ШАПКА ---
	var hdr := _make_section_panel()
	_view_workspace.add_child(hdr)
	var hv := VBoxContainer.new()
	hv.add_theme_constant_override("separation", int(4 * _scale))
	hdr.add_child(hv)

	var r1 := HBoxContainer.new()
	r1.add_theme_constant_override("separation", int(4 * _scale))
	hv.add_child(r1)

	_ws_repo_lbl = Label.new()
	_ws_repo_lbl.text = "owner/repo"
	_ws_repo_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ws_repo_lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_ws_repo_lbl.clip_text = true
	r1.add_child(_ws_repo_lbl)

	_ws_branch_btn = _make_btn("main ▾", "Быстрая смена ветки")
	_ws_branch_btn.custom_minimum_size.y = int(26 * _scale)
	_ws_branch_btn.pressed.connect(_open_branch_quick_menu)
	r1.add_child(_ws_branch_btn)

	_branch_popup = PopupMenu.new()
	_branch_popup.id_pressed.connect(_on_quick_branch_picked)
	add_child(_branch_popup)

	_ws_sync_badge = Label.new()
	_ws_sync_badge.add_theme_color_override("font_color", _ed_color("warning_color", Color(0.95, 0.8, 0.35)))
	r1.add_child(_ws_sync_badge)

	_ws_update_btn = _make_btn("Апдейт!", "Доступно обновление плагина", ["ArrowUp"], true)
	_ws_update_btn.visible = false
	_ws_update_btn.custom_minimum_size.y = int(26 * _scale)
	_ws_update_btn.pressed.connect(func() -> void: action_requested.emit("install_plugin_update", {}))
	r1.add_child(_ws_update_btn)

	_ws_menu_btn = MenuButton.new()
	_ws_menu_btn.text = "⋮"
	_ws_menu_btn.flat = true
	_ws_menu_btn.custom_minimum_size = Vector2(int(26 * _scale), int(26 * _scale))
	var mp := _ws_menu_btn.get_popup()
	mp.add_item("Мастер подключения / сменить репо", 1)
	mp.add_item("Проверить обновление плагина", 2)
	mp.add_item("Force Push (перезаписать сервер)", 3)
	mp.id_pressed.connect(_on_header_menu_selected)
	r1.add_child(_ws_menu_btn)

	var r2 := HBoxContainer.new()
	r2.add_theme_constant_override("separation", int(4 * _scale))
	hv.add_child(r2)

	_ws_sync_btn = _make_btn("Синхр.", "Скачать обновления и отправить коммиты", ["Reload"], true)
	_ws_sync_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ws_sync_btn.pressed.connect(func() -> void: action_requested.emit("smart_sync", {}))
	r2.add_child(_ws_sync_btn)

	_ws_pull_btn = _make_btn("Pull", "Скачать с GitHub", ["ArrowDown"])
	_ws_pull_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ws_pull_btn.pressed.connect(func() -> void: action_requested.emit("pull", {}))
	r2.add_child(_ws_pull_btn)

	_ws_push_btn = _make_btn("Push", "Отправить на GitHub", ["ArrowUp"])
	_ws_push_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ws_push_btn.pressed.connect(func() -> void: action_requested.emit("push", {"force": false}))
	r2.add_child(_ws_push_btn)

	_ws_refresh_btn = _make_btn("", "Обновить локальный статус", ["ReloadSmall", "Reload"])
	_ws_refresh_btn.custom_minimum_size.x = _row_btn_h()
	_ws_refresh_btn.pressed.connect(func() -> void: action_requested.emit("refresh_all", {}))
	r2.add_child(_ws_refresh_btn)

	_ws_busy_bar = ProgressBar.new()
	_ws_busy_bar.indeterminate = true
	_ws_busy_bar.show_percentage = false
	_ws_busy_bar.custom_minimum_size = Vector2(0, int(4 * _scale))
	_ws_busy_bar.visible = false
	hv.add_child(_ws_busy_bar)

	_ws_status_lbl = Label.new()
	_ws_status_lbl.text = "Готово"
	_ws_status_lbl.clip_text = true
	_ws_status_lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_ws_status_lbl.add_theme_font_size_override("font_size", int(12 * _scale))
	_ws_status_lbl.add_theme_color_override("font_color", _ed_color("disabled_font_color", Color(0.7, 0.75, 0.8)))
	hv.add_child(_ws_status_lbl)

	# --- 3 НАТИВНЫЕ ВКЛАДКИ ---
	_main_tabs = TabContainer.new()
	_main_tabs.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_main_tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_main_tabs.clip_tabs = true
	_main_tabs.get_tab_bar().scrolling_enabled = true
	_view_workspace.add_child(_main_tabs)

	var t1 := _build_tab_changes()
	t1.name = "Изменения"
	_main_tabs.add_child(t1)

	var t2 := _build_tab_history()
	t2.name = "Ветки"
	_main_tabs.add_child(t2)

	var t3 := _build_tab_github()
	t3.name = "GitHub"
	_main_tabs.add_child(t3)


# ==============================================================================
# ВКЛАДКА 1: ИЗМЕНЕНИЯ + ПОЛНОРАЗМЕРНЫЙ DIFF
# ==============================================================================

func _build_tab_changes() -> Control:
	var root := MarginContainer.new()
	root.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_theme_constant_override("margin_top", int(4 * _scale))

	_changes_list_page = VBoxContainer.new()
	_changes_list_page.add_theme_constant_override("separation", int(4 * _scale))
	root.add_child(_changes_list_page)

	var bar := HBoxContainer.new()
	bar.add_theme_constant_override("separation", int(4 * _scale))
	_changes_list_page.add_child(bar)

	_filter_files_edit = LineEdit.new()
	_filter_files_edit.placeholder_text = "Фильтр файлов..."
	_filter_files_edit.right_icon = _ed_icon(["Search"])
	_filter_files_edit.clear_button_enabled = true
	_filter_files_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_filter_files_edit.text_changed.connect(func(_s: String) -> void: _render_changes_tree())
	bar.add_child(_filter_files_edit)

	var b_sall := _make_btn("", "Индексировать все изменения", ["Add"])
	b_sall.custom_minimum_size.x = _row_btn_h()
	b_sall.pressed.connect(func() -> void: action_requested.emit("stage_all", {}))
	bar.add_child(b_sall)

	var b_uall := _make_btn("", "Снять всё с индекса", ["Remove"])
	b_uall.custom_minimum_size.x = _row_btn_h()
	b_uall.pressed.connect(func() -> void: action_requested.emit("unstage_all", {}))
	bar.add_child(b_uall)

	_oversized_lbl = Label.new()
	_oversized_lbl.visible = false
	_oversized_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_oversized_lbl.add_theme_color_override("font_color", _ed_color("warning_color", Color(1.0, 0.7, 0.3)))
	_changes_list_page.add_child(_oversized_lbl)

	_changes_tree = Tree.new()
	_setup_tree(_changes_tree)
	_changes_tree.button_clicked.connect(_on_changes_tree_button)
	_changes_tree.item_activated.connect(_on_changes_tree_activated)
	_changes_list_page.add_child(_changes_tree)

	var cbox := _make_section_panel()
	_changes_list_page.add_child(cbox)
	var cv := VBoxContainer.new()
	cv.add_theme_constant_override("separation", int(4 * _scale))
	cbox.add_child(cv)

	_commit_preset_opt = OptionButton.new()
	_commit_preset_opt.fit_to_longest_item = false
	_commit_preset_opt.clip_text = true
	_commit_preset_opt.item_selected.connect(_on_commit_preset_picked)
	cv.add_child(_commit_preset_opt)

	_commit_msg_edit = TextEdit.new()
	_commit_msg_edit.placeholder_text = "Сообщение коммита..."
	_commit_msg_edit.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_commit_msg_edit.custom_minimum_size = Vector2(0, int((66 if _is_mobile else 54) * _scale))
	cv.add_child(_commit_msg_edit)

	var cbtns := HBoxContainer.new()
	cbtns.add_theme_constant_override("separation", int(4 * _scale))
	cv.add_child(cbtns)

	_commit_btn = _make_btn("Коммит", "Локальный коммит")
	_commit_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_commit_btn.pressed.connect(func() -> void: _emit_commit(false))
	cbtns.add_child(_commit_btn)

	_commit_push_btn = _make_btn("Коммит и Push", "Автоиндекс (если пуст), коммит и отправка", ["ArrowUp"], true)
	_commit_push_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_commit_push_btn.pressed.connect(func() -> void: _emit_commit(true))
	cbtns.add_child(_commit_push_btn)

	# --- ЭКРАН ПОЛНОРАЗМЕРНОГО DIFF ---
	_changes_diff_page = VBoxContainer.new()
	_changes_diff_page.visible = false
	_changes_diff_page.add_theme_constant_override("separation", int(4 * _scale))
	root.add_child(_changes_diff_page)

	var dh := HBoxContainer.new()
	dh.add_theme_constant_override("separation", int(4 * _scale))
	_changes_diff_page.add_child(dh)

	var b_back := _make_btn("Назад", "Вернуться к списку файлов", ["Back"])
	b_back.pressed.connect(func() -> void:
		_changes_diff_page.visible = false
		_changes_list_page.visible = true
	)
	dh.add_child(b_back)

	_diff_title_lbl = Label.new()
	_diff_title_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_diff_title_lbl.clip_text = true
	_diff_title_lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	dh.add_child(_diff_title_lbl)

	_diff_stage_btn = _make_btn("", "Добавить / Убрать из индекса", ["Add"])
	_diff_stage_btn.custom_minimum_size.x = _row_btn_h()
	_diff_stage_btn.pressed.connect(func() -> void:
		var act := "unstage_file" if _current_diff_staged else "stage_file"
		action_requested.emit(act, {"path": _current_diff_path})
		_changes_diff_page.visible = false
		_changes_list_page.visible = true
	)
	dh.add_child(_diff_stage_btn)

	_diff_discard_btn = _make_btn("", "Откатить изменения файла", ["UndoRedo", "Reload"])
	_diff_discard_btn.custom_minimum_size.x = _row_btn_h()
	_diff_discard_btn.pressed.connect(func() -> void:
		_ask_confirm("Отменить изменения в '%s'?" % _current_diff_path, "discard_file", {"path": _current_diff_path})
	)
	dh.add_child(_diff_discard_btn)

	_diff_rtl = RichTextLabel.new()
	_diff_rtl.bbcode_enabled = true
	_diff_rtl.selection_enabled = true
	_diff_rtl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_diff_rtl.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_changes_diff_page.add_child(_diff_rtl)

	return root


# ==============================================================================
# ВКЛАДКА 2: ВЕТКИ И ИСТОРИЯ
# ==============================================================================

func _build_tab_history() -> Control:
	var v := VBoxContainer.new()
	v.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	v.size_flags_vertical = Control.SIZE_EXPAND_FILL
	v.add_theme_constant_override("separation", int(5 * _scale))

	var br_row := HBoxContainer.new()
	br_row.add_theme_constant_override("separation", int(4 * _scale))
	v.add_child(br_row)

	_branch_opt = OptionButton.new()
	_branch_opt.fit_to_longest_item = false
	_branch_opt.clip_text = true
	_branch_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	br_row.add_child(_branch_opt)

	var b_sw := _make_btn("Перекл.", "Переключиться на выбранную ветку", [], true)
	b_sw.pressed.connect(func() -> void:
		if _branch_opt.selected >= 0:
			var m: Variant = _branch_opt.get_item_metadata(_branch_opt.selected)
			if typeof(m) == TYPE_DICTIONARY:
				action_requested.emit("checkout_branch", m as Dictionary)
	)
	br_row.add_child(b_sw)

	var b_nb := _make_btn("", "Создать новую ветку", ["Add"])
	b_nb.custom_minimum_size.x = _row_btn_h()
	b_nb.pressed.connect(func() -> void:
		_new_branch_edit.text = ""
		_new_branch_dlg.popup_centered_clamped(Vector2i(int(340 * _scale), int(140 * _scale)), 0.92)
	)
	br_row.add_child(b_nb)

	var br_row2 := HBoxContainer.new()
	br_row2.add_theme_constant_override("separation", int(4 * _scale))
	v.add_child(br_row2)

	var b_mg := _make_btn("Слить (Merge)", "Слить выбранную ветку в текущую")
	b_mg.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	b_mg.pressed.connect(func() -> void:
		if _branch_opt.selected >= 0:
			var m2: Variant = _branch_opt.get_item_metadata(_branch_opt.selected)
			if typeof(m2) == TYPE_DICTIONARY:
				action_requested.emit("merge_branch", m2 as Dictionary)
	)
	br_row2.add_child(b_mg)

	var b_tag := _make_btn("+ Тег", "Поставить тег на HEAD")
	b_tag.pressed.connect(func() -> void:
		_new_tag_edit.text = ""
		_new_tag_dlg.popup_centered_clamped(Vector2i(int(320 * _scale), int(140 * _scale)), 0.92)
	)
	br_row2.add_child(b_tag)

	var b_del := _make_btn("", "Удалить выбранную локальную ветку", ["Remove"])
	b_del.custom_minimum_size.x = _row_btn_h()
	b_del.pressed.connect(func() -> void:
		if _branch_opt.selected >= 0:
			var m3: Variant = _branch_opt.get_item_metadata(_branch_opt.selected)
			if typeof(m3) == TYPE_DICTIONARY:
				_ask_confirm("Удалить ветку '%s'?" % str((m3 as Dictionary).get("name", "")), "delete_branch", m3 as Dictionary)
	)
	br_row2.add_child(b_del)

	_commits_tree = Tree.new()
	_setup_tree(_commits_tree)
	_commits_tree.item_selected.connect(_on_commit_tree_selected)
	v.add_child(_commits_tree)

	var dbox := _make_section_panel()
	v.add_child(dbox)
	var dv := VBoxContainer.new()
	dv.add_theme_constant_override("separation", int(4 * _scale))
	dbox.add_child(dv)

	_commit_detail_rtl = RichTextLabel.new()
	_commit_detail_rtl.bbcode_enabled = true
	_commit_detail_rtl.custom_minimum_size = Vector2(0, int(60 * _scale))
	_commit_detail_rtl.text = "Выберите коммит в списке"
	dv.add_child(_commit_detail_rtl)

	var dbtns := HBoxContainer.new()
	dv.add_child(dbtns)
	_checkout_commit_btn = _make_btn("Открыть версию")
	_checkout_commit_btn.disabled = true
	_checkout_commit_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_checkout_commit_btn.pressed.connect(func() -> void:
		if not _selected_commit.is_empty():
			_ask_confirm("Переключить проект на коммит %s?" % str(_selected_commit["oid"]).substr(0, 7), "checkout_oid", {"oid": _selected_commit["oid"]})
	)
	dbtns.add_child(_checkout_commit_btn)

	_branch_from_commit_btn = _make_btn("Ветка отсюда")
	_branch_from_commit_btn.disabled = true
	_branch_from_commit_btn.pressed.connect(func() -> void:
		if not _selected_commit.is_empty():
			action_requested.emit("create_branch", {"name": "fix-" + str(_selected_commit["oid"]).substr(0, 7), "oid": _selected_commit["oid"]})
	)
	dbtns.add_child(_branch_from_commit_btn)

	return v


# ==============================================================================
# ВКЛАДКА 3: GITHUB (ЗАДАЧИ / GISTS / НАСТРОЙКИ / ЖУРНАЛ)
# ==============================================================================

func _build_tab_github() -> Control:
	var root := VBoxContainer.new()
	root.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_theme_constant_override("separation", int(5 * _scale))

	var nav := HBoxContainer.new()
	nav.add_theme_constant_override("separation", int(3 * _scale))
	root.add_child(nav)

	var labels := ["Задачи", "Gists", "Настройки", "Журнал"]
	_gh_nav_btns.clear()
	for i in labels.size():
		var b := _make_btn(labels[i])
		b.toggle_mode = true
		b.button_pressed = (i == 0)
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		b.pressed.connect(_select_gh_subpage.bind(i))
		nav.add_child(b)
		_gh_nav_btns.append(b)

	var stack := MarginContainer.new()
	stack.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	stack.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_child(stack)

	# --- 3.1 Задачи (Issues) ---
	var p_iss := VBoxContainer.new()
	p_iss.add_theme_constant_override("separation", int(4 * _scale))
	stack.add_child(p_iss)

	var ih := HBoxContainer.new()
	p_iss.add_child(ih)
	_issues_state_opt = OptionButton.new()
	_issues_state_opt.fit_to_longest_item = false
	_issues_state_opt.add_item("Открытые", 0)
	_issues_state_opt.add_item("Закрытые", 1)
	_issues_state_opt.item_selected.connect(func(_i: int) -> void: _load_issues_clicked())
	ih.add_child(_issues_state_opt)

	var b_iload := _make_btn("", "Загрузить задачи", ["Reload"])
	b_iload.custom_minimum_size.x = _row_btn_h()
	b_iload.pressed.connect(_load_issues_clicked)
	ih.add_child(b_iload)

	var b_inew := _make_btn("+ Задача", "Создать новую задачу (Issue)", ["Add"], true)
	b_inew.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	b_inew.pressed.connect(func() -> void:
		_issue_title_edit.text = ""
		_issue_body_edit.text = ""
		_new_issue_dlg.popup_centered_clamped(Vector2i(int(380 * _scale), int(280 * _scale)), 0.92)
	)
	ih.add_child(b_inew)

	_issues_tree = Tree.new()
	_setup_tree(_issues_tree)
	_issues_tree.button_clicked.connect(_on_issues_tree_button)
	p_iss.add_child(_issues_tree)

	# --- 3.2 Gists ---
	var p_gists := VBoxContainer.new()
	p_gists.visible = false
	p_gists.add_theme_constant_override("separation", int(4 * _scale))
	stack.add_child(p_gists)

	var gh := HBoxContainer.new()
	p_gists.add_child(gh)
	var b_gload := _make_btn("Загрузить", "Мои Gists", ["Reload"])
	b_gload.pressed.connect(func() -> void: action_requested.emit("load_gists", {}))
	gh.add_child(b_gload)
	var b_gnew := _make_btn("+ Новый Gist", "Создать Gist (можно из скрипта)", ["Add"], true)
	b_gnew.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	b_gnew.pressed.connect(func() -> void:
		_gist_file_edit.text = "snippet.gd"
		_gist_desc_edit.text = ""
		_gist_code_edit.text = ""
		_new_gist_dlg.popup_centered_clamped(Vector2i(int(400 * _scale), int(340 * _scale)), 0.92)
	)
	gh.add_child(b_gnew)

	_gists_tree = Tree.new()
	_setup_tree(_gists_tree)
	_gists_tree.button_clicked.connect(_on_gists_tree_button)
	p_gists.add_child(_gists_tree)

	# --- 3.3 Настройки ---
	var p_set := _build_settings_subpage()
	p_set.visible = false
	stack.add_child(p_set)

	# --- 3.4 Журнал ---
	var p_log := VBoxContainer.new()
	p_log.visible = false
	p_log.add_theme_constant_override("separation", int(4 * _scale))
	stack.add_child(p_log)

	var lh := HBoxContainer.new()
	p_log.add_child(lh)
	var b_lcp := _make_btn("Копировать", "", ["ActionCopy"])
	b_lcp.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	b_lcp.pressed.connect(func() -> void: DisplayServer.clipboard_set(_log_rtl.get_parsed_text()))
	lh.add_child(b_lcp)
	var b_lcl := _make_btn("Очистить", "", ["Remove"])
	b_lcl.pressed.connect(func() -> void:
		cfg.clear_logs()
		refresh_logs()
	)
	lh.add_child(b_lcl)

	_log_rtl = RichTextLabel.new()
	_log_rtl.bbcode_enabled = true
	_log_rtl.selection_enabled = true
	_log_rtl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_log_rtl.size_flags_vertical = Control.SIZE_EXPAND_FILL
	p_log.add_child(_log_rtl)

	_gh_pages = [p_iss, p_gists, p_set, p_log]
	return root


func _build_settings_subpage() -> Control:
	var scroll := ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED

	var v := VBoxContainer.new()
	v.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	v.add_theme_constant_override("separation", int(8 * _scale))
	scroll.add_child(v)

	# --- Приватные ---
	var priv_p := _make_section_panel()
	v.add_child(priv_p)
	var pv := VBoxContainer.new()
	pv.add_theme_constant_override("separation", int(4 * _scale))
	priv_p.add_child(pv)

	var ph := Label.new()
	ph.text = "Приватные настройки (только ваши)"
	ph.add_theme_color_override("font_color", _ed_color("accent_color", Color(0.55, 0.85, 1.0)))
	pv.add_child(ph)

	_priv_auth_lbl = Label.new()
	_priv_auth_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	pv.add_child(_priv_auth_lbl)

	var b_new_pat := _make_btn("Создать токен (все права, без срока)", "Откроет GitHub со всеми галочками и No expiration", ["ExternalLink"])
	b_new_pat.pressed.connect(func() -> void: OS.shell_open(GitConfigScript.GITHUB_PAT_NEW_URL))
	pv.add_child(b_new_pat)

	var trow := HBoxContainer.new()
	pv.add_child(trow)
	_priv_token_edit = LineEdit.new()
	_priv_token_edit.placeholder_text = "Токен GitHub..."
	_priv_token_edit.secret = true
	_priv_token_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trow.add_child(_priv_token_edit)
	var b_tin := _make_btn("Войти", "", [], true)
	b_tin.pressed.connect(func() -> void: action_requested.emit("login_token", {"token": _priv_token_edit.text.strip_edges()}))
	trow.add_child(b_tin)
	var b_tout := _make_btn("Выйти")
	b_tout.pressed.connect(func() -> void: action_requested.emit("logout", {}))
	trow.add_child(b_tout)

	_priv_name_edit = LineEdit.new()
	_priv_name_edit.placeholder_text = "Имя автора коммитов"
	pv.add_child(_priv_name_edit)
	_priv_email_edit = LineEdit.new()
	_priv_email_edit.placeholder_text = "Email автора коммитов"
	pv.add_child(_priv_email_edit)

	_priv_autofetch_chk = _wrap_chk("Фоновая проверка обновлений сервера")
	pv.add_child(_priv_autofetch_chk)

	var irow := HBoxContainer.new()
	pv.add_child(irow)
	var il := Label.new()
	il.text = "Интервал (сек):"
	il.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	irow.add_child(il)
	_priv_interval_spin = SpinBox.new()
	_priv_interval_spin.min_value = 30
	_priv_interval_spin.max_value = 900
	_priv_interval_spin.step = 15
	irow.add_child(_priv_interval_spin)

	_priv_autopull_chk = _wrap_chk("Авто-Pull когда нет локальных правок")
	pv.add_child(_priv_autopull_chk)
	_priv_autozip_chk = _wrap_chk("Автосинхронизация ZIP-проектов")
	pv.add_child(_priv_autozip_chk)
	_priv_autoupdate_chk = _wrap_chk("Проверять обновления плагина")
	pv.add_child(_priv_autoupdate_chk)

	var drow := HBoxContainer.new()
	pv.add_child(drow)
	var dl := Label.new()
	dl.text = "Глубина (Тел / ПК):"
	dl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	drow.add_child(dl)
	_priv_depth_mob_spin = SpinBox.new()
	_priv_depth_mob_spin.min_value = 0
	_priv_depth_mob_spin.max_value = 100
	drow.add_child(_priv_depth_mob_spin)
	_priv_depth_pc_spin = SpinBox.new()
	_priv_depth_pc_spin.min_value = 0
	_priv_depth_pc_spin.max_value = 100
	drow.add_child(_priv_depth_pc_spin)

	_priv_touch_chk = _wrap_chk("Тач-режим (увеличенные строки)")
	pv.add_child(_priv_touch_chk)

	var b_sp := _make_btn("Сохранить приватные", "", ["Save"], true)
	b_sp.pressed.connect(_on_save_private_pressed)
	pv.add_child(b_sp)

	# --- Проекта ---
	var proj_p := _make_section_panel()
	v.add_child(proj_p)
	var jv := VBoxContainer.new()
	jv.add_theme_constant_override("separation", int(4 * _scale))
	proj_p.add_child(jv)

	var jh := Label.new()
	jh.text = "Настройки проекта (.godot-git.cfg)"
	jh.add_theme_color_override("font_color", _ed_color("success_color", Color(0.55, 0.9, 0.65)))
	jv.add_child(jh)

	_proj_repo_lbl = Label.new()
	_proj_repo_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	jv.add_child(_proj_repo_lbl)

	var b_wiz := _make_btn("Сменить репозиторий (Мастер)", "", ["Tools"])
	b_wiz.pressed.connect(func() -> void: open_wizard(true))
	jv.add_child(b_wiz)

	var br_r := HBoxContainer.new()
	jv.add_child(br_r)
	var brl := Label.new()
	brl.text = "Ветка по умолч.:"
	brl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	br_r.add_child(brl)
	_proj_branch_edit = LineEdit.new()
	_proj_branch_edit.custom_minimum_size = Vector2(int(100 * _scale), 0)
	br_r.add_child(_proj_branch_edit)

	var lr := HBoxContainer.new()
	jv.add_child(lr)
	var ll := Label.new()
	ll.text = "Лимит файла (МБ):"
	ll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lr.add_child(ll)
	_proj_limit_spin = SpinBox.new()
	_proj_limit_spin.min_value = 5
	_proj_limit_spin.max_value = 95
	lr.add_child(_proj_limit_spin)

	_proj_ignore_export_chk = _wrap_chk("Игнорировать export_presets.cfg")
	jv.add_child(_proj_ignore_export_chk)
	_proj_autogen_gi_chk = _wrap_chk("Авто-шаблон .gitignore для Godot 4.8")
	jv.add_child(_proj_autogen_gi_chk)

	var pr_btns := HBoxContainer.new()
	jv.add_child(pr_btns)
	var b_gi := _make_btn("Обновить .gitignore")
	b_gi.pressed.connect(func() -> void: action_requested.emit("regen_gitignore", {}))
	pr_btns.add_child(b_gi)
	var b_sj := _make_btn("Сохранить", "", ["Save"], true)
	b_sj.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	b_sj.pressed.connect(_on_save_project_pressed)
	pr_btns.add_child(b_sj)

	# --- Обновление плагина ---
	var up_p := _make_section_panel()
	v.add_child(up_p)
	var uv := VBoxContainer.new()
	uv.add_theme_constant_override("separation", int(4 * _scale))
	up_p.add_child(uv)

	_update_info_lbl = Label.new()
	_update_info_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	uv.add_child(_update_info_lbl)

	var urow := HBoxContainer.new()
	uv.add_child(urow)
	var b_cu := _make_btn("Проверить", "", ["Reload"])
	b_cu.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	b_cu.pressed.connect(func() -> void: action_requested.emit("check_plugin_update", {}))
	urow.add_child(b_cu)
	_install_update_btn = _make_btn("Установить", "", ["ArrowUp"], true)
	_install_update_btn.disabled = true
	_install_update_btn.pressed.connect(func() -> void: action_requested.emit("install_plugin_update", {}))
	urow.add_child(_install_update_btn)
	var b_gh := _make_btn("GitHub", "", ["ExternalLink"])
	b_gh.pressed.connect(func() -> void: OS.shell_open("https://github.com/" + GitConfigScript.SELF_UPDATE_REPO))
	urow.add_child(b_gh)

	return scroll


func _wrap_chk(txt: String) -> CheckBox:
	var c := CheckBox.new()
	c.text = txt
	c.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	c.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return c


func _build_dialogs() -> void:
	_new_branch_dlg = ConfirmationDialog.new()
	_new_branch_dlg.title = "Новая ветка"
	_new_branch_dlg.ok_button_text = "Создать"
	_new_branch_dlg.cancel_button_text = "Отмена"
	_new_branch_edit = LineEdit.new()
	_new_branch_edit.placeholder_text = "Имя ветки (например: feature/ui)..."
	_new_branch_dlg.add_child(_new_branch_edit)
	_new_branch_dlg.confirmed.connect(func() -> void:
		var bn := GitConfigScript.sanitize_branch_name(_new_branch_edit.text)
		if not bn.is_empty():
			action_requested.emit("create_branch", {"name": bn, "oid": ""})
	)
	add_child(_new_branch_dlg)

	_new_tag_dlg = ConfirmationDialog.new()
	_new_tag_dlg.title = "Создать тег"
	_new_tag_dlg.ok_button_text = "Создать"
	_new_tag_dlg.cancel_button_text = "Отмена"
	_new_tag_edit = LineEdit.new()
	_new_tag_edit.placeholder_text = "Имя тега (например: v1.0.0)..."
	_new_tag_dlg.add_child(_new_tag_edit)
	_new_tag_dlg.confirmed.connect(func() -> void:
		var tn := _new_tag_edit.text.strip_edges()
		if not tn.is_empty():
			action_requested.emit("create_tag", {"name": tn})
	)
	add_child(_new_tag_dlg)

	_new_issue_dlg = ConfirmationDialog.new()
	_new_issue_dlg.title = "Новая задача (Issue)"
	_new_issue_dlg.ok_button_text = "Создать"
	_new_issue_dlg.cancel_button_text = "Отмена"
	var iv := VBoxContainer.new()
	_new_issue_dlg.add_child(iv)
	_issue_title_edit = LineEdit.new()
	_issue_title_edit.placeholder_text = "Заголовок задачи..."
	iv.add_child(_issue_title_edit)
	_issue_body_edit = TextEdit.new()
	_issue_body_edit.placeholder_text = "Описание..."
	_issue_body_edit.size_flags_vertical = Control.SIZE_EXPAND_FILL
	iv.add_child(_issue_body_edit)
	var b_sys := _make_btn("+ Вставить версию Godot и ОС")
	b_sys.pressed.connect(func() -> void:
		_issue_body_edit.text += "\n\n---\nGodot %s | %s" % [str(Engine.get_version_info().get("string", "4.8")), OS.get_name()]
	)
	iv.add_child(b_sys)
	_new_issue_dlg.confirmed.connect(func() -> void:
		var t := _issue_title_edit.text.strip_edges()
		if not t.is_empty():
			action_requested.emit("create_issue", {"title": t, "body": _issue_body_edit.text})
	)
	add_child(_new_issue_dlg)

	_new_gist_dlg = ConfirmationDialog.new()
	_new_gist_dlg.title = "Создать Gist"
	_new_gist_dlg.ok_button_text = "Опубликовать"
	_new_gist_dlg.cancel_button_text = "Отмена"
	var gv := VBoxContainer.new()
	_new_gist_dlg.add_child(gv)
	var gf_r := HBoxContainer.new()
	gv.add_child(gf_r)
	_gist_file_edit = LineEdit.new()
	_gist_file_edit.placeholder_text = "snippet.gd"
	_gist_file_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	gf_r.add_child(_gist_file_edit)
	_gist_public_chk = CheckBox.new()
	_gist_public_chk.text = "Публичный"
	gf_r.add_child(_gist_public_chk)
	_gist_desc_edit = LineEdit.new()
	_gist_desc_edit.placeholder_text = "Описание Gist..."
	gv.add_child(_gist_desc_edit)
	_gist_code_edit = TextEdit.new()
	_gist_code_edit.placeholder_text = "Код..."
	_gist_code_edit.size_flags_vertical = Control.SIZE_EXPAND_FILL
	gv.add_child(_gist_code_edit)
	var b_grab := _make_btn("Взять открытый скрипт / выделение")
	b_grab.pressed.connect(func() -> void: action_requested.emit("grab_current_script_for_gist", {}))
	gv.add_child(b_grab)
	_new_gist_dlg.confirmed.connect(func() -> void:
		var fn := _gist_file_edit.text.strip_edges()
		if fn.is_empty(): fn = "snippet.gd"
		if not _gist_code_edit.text.strip_edges().is_empty():
			action_requested.emit("create_gist", {
				"filename": fn,
				"content": _gist_code_edit.text,
				"description": _gist_desc_edit.text.strip_edges(),
				"public": _gist_public_chk.button_pressed,
			})
	)
	add_child(_new_gist_dlg)

	_confirm_dlg = ConfirmationDialog.new()
	_confirm_dlg.title = "Подтверждение"
	_confirm_dlg.ok_button_text = "Да"
	_confirm_dlg.cancel_button_text = "Отмена"
	_confirm_dlg.confirmed.connect(func() -> void:
		if not _pending_confirm_action.is_empty():
			action_requested.emit(_pending_confirm_action, _pending_confirm_payload)
	)
	add_child(_confirm_dlg)


# ==============================================================================
# ЛОГИКА МАСТЕРА И ПЕРЕКЛЮЧЕНИЯ РЕЖИМОВ
# ==============================================================================

func open_wizard(force_step_repo: bool = false) -> void:
	_force_wizard = true
	_zip_mode = false
	_wizard_step = 2 if (force_step_repo and cfg.is_logged_in()) else (1 if not cfg.is_logged_in() else 2)
	_update_mode_visibility()
	if cfg.is_logged_in() and _repos_cache.is_empty():
		action_requested.emit("load_repos", {})


func close_wizard() -> void:
	_force_wizard = false
	_zip_mode = false
	_update_mode_visibility()


func show_zip_bootstrap_banner(show_it: bool, info_text: String = "") -> void:
	_zip_mode = show_it
	if not info_text.is_empty():
		_wiz_zip_lbl.text = info_text
	_update_mode_visibility()


func _update_mode_visibility() -> void:
	var need_wizard := _force_wizard or _zip_mode or not cfg.is_project_configured() or not cfg.is_logged_in()
	_view_wizard.visible = need_wizard
	_view_workspace.visible = not need_wizard
	_wiz_back_to_ws_btn.visible = cfg.is_project_configured() and cfg.is_logged_in() and not _zip_mode

	if not need_wizard:
		return

	_wiz_step_auth.visible = false
	_wiz_step_repo.visible = false
	_wiz_step_confirm.visible = false
	_wiz_step_zip.visible = false

	if _zip_mode:
		_wiz_title_lbl.text = "Проект из архива (ZIP)"
		_wiz_sub_lbl.text = "Подключите историю к текущему репозиторию"
		_wiz_step_zip.visible = true
	elif not cfg.is_logged_in():
		_wiz_title_lbl.text = "Мастер настройки · Шаг 1 из 2"
		_wiz_sub_lbl.text = "Авторизация в GitHub (@аккаунт)"
		_wiz_step_auth.visible = true
	elif _wizard_step == 3 and not _selected_repo.is_empty():
		_wiz_title_lbl.text = "Мастер настройки · Шаг 3"
		_wiz_sub_lbl.text = str(_selected_repo.get("full_name", ""))
		_wiz_step_confirm.visible = true
	else:
		_wiz_title_lbl.text = "Мастер настройки · Шаг 2 из 2"
		_wiz_sub_lbl.text = "Выберите существующий или создайте новый репозиторий"
		_wiz_step_repo.visible = true
		if _repos_cache.is_empty():
			action_requested.emit("load_repos", {})


func _render_wizard_repos() -> void:
	_wiz_repos_tree.clear()
	var root := _wiz_repos_tree.create_item()
	var q := _wiz_repo_search.text.strip_edges()
	var list: Array[Dictionary] = _repos_cache
	if not q.is_empty():
		var names := PackedStringArray()
		for r_item in _repos_cache:
			names.append(str(r_item["full_name"]))
		var matches: Array[FuzzySearchMatch] = _fuzzy.search_all(q, names)
		list = []
		for m in matches:
			list.append(_repos_cache[m.original_index])

	var ic_lock := _ed_icon_safe(["Lock"], Color(0.95, 0.72, 0.35))
	var ic_pub := _ed_icon_safe(["AssetLib", "WorldEnvironment"], Color(0.45, 0.78, 0.98))
	for repo_d in list:
		var it := _wiz_repos_tree.create_item(root)
		var is_priv := bool(repo_d["private"])
		it.set_text(0, "%s  [%s]" % [str(repo_d["full_name"]), str(repo_d["default_branch"])])
		it.set_icon(0, ic_lock if is_priv else ic_pub)
		it.set_metadata(0, repo_d)


func _on_wizard_repo_selected() -> void:
	var sel := _wiz_repos_tree.get_selected()
	if sel == null:
		return
	var m: Variant = sel.get_metadata(0)
	if typeof(m) == TYPE_DICTIONARY:
		_selected_repo = m as Dictionary


func _on_wizard_repo_activated() -> void:
	_on_wizard_repo_selected()
	if _selected_repo.is_empty():
		set_status_text("Выберите репозиторий из списка", true)
		return
	action_requested.emit("inspect_and_link_repo", _selected_repo)


func show_link_choice_dialog(repo: Dictionary, inspect: Dictionary) -> void:
	_selected_repo = repo.duplicate()
	_selected_repo["default_branch"] = str(inspect.get("default_branch", repo.get("default_branch", "main")))
	_selected_repo["clone_url"] = str(inspect.get("clone_url", repo.get("clone_url", "")))

	var is_bp := bool(inspect.get("boilerplate_only", false))
	var fn := str(_selected_repo.get("full_name", ""))
	if is_bp:
		_wiz_confirm_lbl.text = "Репозиторий %s пуст (или содержит только README/Лицензию).\nПлагин заменит заглушку, сгенерирует .gitignore и зальёт ваш проект." % fn
		_wiz_btn_force.text = "Очистить заглушку и загрузить проект"
		_wiz_btn_pull.visible = false
		_wiz_btn_attach.visible = false
	else:
		_wiz_confirm_lbl.text = "В репозитории %s уже есть файлы проекта. Что сделать?" % fn
		_wiz_btn_force.text = "Перезаписать GitHub моим проектом (Force Push)"
		_wiz_btn_pull.visible = true
		_wiz_btn_attach.visible = true

	_force_wizard = true
	_wizard_step = 3
	_update_mode_visibility()


# ==============================================================================
# ОБНОВЛЕНИЕ СОСТОЯНИЯ РАБОЧЕЙ ОБЛАСТИ
# ==============================================================================

func set_busy(busy: bool, msg: String = "") -> void:
	_is_busy = busy
	_ws_busy_bar.visible = busy
	for b in [_ws_sync_btn, _ws_pull_btn, _ws_push_btn, _ws_refresh_btn, _commit_btn, _commit_push_btn]:
		if b != null:
			b.disabled = busy
	if not msg.is_empty():
		_ws_status_lbl.text = msg
		_wiz_sub_lbl.text = msg


func set_status_text(msg: String, is_err: bool = false) -> void:
	_ws_status_lbl.text = msg
	_ws_status_lbl.tooltip_text = msg
	var col := _ed_color("error_color", Color(1.0, 0.5, 0.45)) if is_err else _ed_color("disabled_font_color", Color(0.75, 0.8, 0.85))
	_ws_status_lbl.add_theme_color_override("font_color", col)
	if _view_wizard.visible:
		_wiz_sub_lbl.text = msg
		_wiz_sub_lbl.add_theme_color_override("font_color", col)


func sync_settings_to_ui() -> void:
	_ws_repo_lbl.text = cfg.repo_full_name if not cfg.repo_full_name.is_empty() else "Нет репозитория"
	_proj_repo_lbl.text = "Репозиторий: %s" % _ws_repo_lbl.text
	_priv_auth_lbl.text = ("Аккаунт: @%s" % cfg.github_login) if cfg.is_logged_in() else "Вход не выполнен"

	_priv_token_edit.text = cfg.github_token
	_wiz_token_edit.text = cfg.github_token
	_wiz_client_id_edit.text = cfg.oauth_client_id
	_priv_name_edit.text = cfg.author_name
	_priv_email_edit.text = cfg.author_email
	_priv_autofetch_chk.button_pressed = cfg.auto_fetch_enabled
	_priv_interval_spin.value = cfg.auto_fetch_interval_sec
	_priv_autopull_chk.button_pressed = cfg.auto_pull_when_clean
	_priv_autozip_chk.button_pressed = cfg.auto_bootstrap_zip
	_priv_autoupdate_chk.button_pressed = cfg.auto_check_updates
	_priv_depth_mob_spin.value = cfg.shallow_depth_mobile
	_priv_depth_pc_spin.value = cfg.shallow_depth_desktop
	_priv_touch_chk.button_pressed = cfg.compact_mobile_mode

	_proj_branch_edit.text = cfg.default_branch
	_proj_limit_spin.value = cfg.large_file_limit_mb
	_proj_ignore_export_chk.button_pressed = cfg.ignore_export_presets
	_proj_autogen_gi_chk.button_pressed = cfg.auto_generate_gitignore

	_commit_preset_opt.clear()
	_commit_preset_opt.add_item("Быстрая вставка префикса / истории...")
	for p in GitConfigScript.COMMIT_PRESETS:
		_commit_preset_opt.add_item(p)
	for m in cfg.recent_commits:
		_commit_preset_opt.add_item("↺ " + m)

	var has_up := not cfg.cached_update_version.is_empty() and not cfg.cached_update_url.is_empty()
	_ws_update_btn.visible = has_up
	_install_update_btn.disabled = not has_up
	if has_up:
		_ws_update_btn.text = "v" + cfg.cached_update_version
		_update_info_lbl.text = "Версия %s → Доступна %s (github.com/%s)" % [GitConfigScript.PLUGIN_VERSION, cfg.cached_update_version, GitConfigScript.SELF_UPDATE_REPO]
	else:
		_update_info_lbl.text = "Версия %s · Автор: vovawe · github.com/%s" % [GitConfigScript.PLUGIN_VERSION, GitConfigScript.SELF_UPDATE_REPO]

	_update_mode_visibility()
	refresh_logs()


func update_status_view(st: Dictionary, ahead_behind: Dictionary) -> void:
	_last_status = st
	_last_ahead_behind = ahead_behind
	var br := str(st.get("branch", cfg.default_branch))
	if bool(st.get("detached", false)):
		br = str(st.get("head_oid", "")).substr(0, 7)
	_ws_branch_btn.text = br + " ▾"

	var ah := int(ahead_behind.get("ahead", 0))
	var bh := int(ahead_behind.get("behind", 0))
	var b := ""
	if ah > 0: b += "↑%d " % ah
	if bh > 0: b += "↓%d" % bh
	_ws_sync_badge.text = b.strip_edges()

	var over: Array = st.get("oversized", [])
	_oversized_lbl.visible = not over.is_empty()
	if not over.is_empty():
		_oversized_lbl.text = "Пропущены крупные файлы (>%d МБ): %d шт." % [cfg.large_file_limit_mb, over.size()]

	_render_changes_tree()


func _render_changes_tree() -> void:
	_changes_tree.clear()
	var root := _changes_tree.create_item()
	if _last_status.is_empty():
		var empty_it := _changes_tree.create_item(root)
		empty_it.set_text(0, "Локальный Git не инициализирован")
		return

	var q := _filter_files_edit.text.strip_edges()
	var conflicted := _filter_items(_last_status.get("conflicted", []) as Array, q)
	var staged := _filter_items(_last_status.get("staged", []) as Array, q)
	var unstaged := _filter_items(_last_status.get("unstaged", []) as Array, q)
	var untracked := _filter_items(_last_status.get("untracked", []) as Array, q)

	if conflicted.is_empty() and staged.is_empty() and unstaged.is_empty() and untracked.is_empty():
		var ok_it := _changes_tree.create_item(root)
		ok_it.set_text(0, "Нет локальных изменений")
		ok_it.set_custom_color(0, _ed_color("success_color", Color(0.55, 0.9, 0.65)))
		return

	var ic_diff := _ed_icon_safe(["Search", "File"], Color(0.55, 0.78, 0.95))
	var ic_add := _ed_icon_safe(["Add"], Color(0.45, 0.9, 0.55))
	var ic_rem := _ed_icon_safe(["Remove"], Color(0.95, 0.5, 0.45))
	var ic_undo := _ed_icon_safe(["UndoRedo", "Reload"], Color(0.95, 0.75, 0.4))
	var ic_ok := _ed_icon_safe(["StatusSuccess", "CheckBox"], Color(0.45, 0.9, 0.55))

	if not conflicted.is_empty():
		var grp_c := _changes_tree.create_item(root)
		grp_c.set_text(0, "Конфликты (%d)" % conflicted.size())
		grp_c.set_custom_color(0, _ed_color("error_color", Color(1.0, 0.45, 0.45)))
		for item in conflicted:
			var p := str((item as Dictionary)["path"])
			var ci := _changes_tree.create_item(grp_c)
			ci.set_text(0, "! " + p)
			ci.set_metadata(0, {"path": p, "kind": "conflict"})
			ci.add_button(0, ic_ok, BTN_OURS, false, "Взять нашу версию")
			ci.add_button(0, ic_add, BTN_THEIRS, false, "Взять с сервера")
			ci.add_button(0, ic_diff, BTN_MARK, false, "Отметить решённым")

	if not staged.is_empty():
		var grp_s := _changes_tree.create_item(root)
		grp_s.set_text(0, "В индексе (%d)" % staged.size())
		grp_s.set_custom_color(0, _ed_color("success_color", Color(0.45, 0.9, 0.58)))
		for item2 in staged:
			var d2: Dictionary = item2
			var p2 := str(d2["path"])
			var si := _changes_tree.create_item(grp_s)
			si.set_text(0, "[%s] %s" % [str(d2.get("status", "M")), p2])
			si.set_metadata(0, {"path": p2, "staged": true, "kind": "file"})
			si.add_button(0, ic_diff, BTN_DIFF, false, "Смотреть Diff")
			si.add_button(0, ic_rem, BTN_UNSTAGE, false, "Убрать из индекса")

	var work: Array = unstaged + untracked
	if not work.is_empty():
		var grp_w := _changes_tree.create_item(root)
		grp_w.set_text(0, "Изменённые и новые (%d)" % work.size())
		grp_w.set_custom_color(0, _ed_color("warning_color", Color(0.95, 0.78, 0.4)))
		for item3 in work:
			var d3: Dictionary = item3
			var p3 := str(d3["path"])
			var wi := _changes_tree.create_item(grp_w)
			wi.set_text(0, "[%s] %s" % [str(d3.get("status", "M")), p3])
			wi.set_metadata(0, {"path": p3, "staged": false, "kind": "file"})
			wi.add_button(0, ic_diff, BTN_DIFF, false, "Смотреть Diff")
			wi.add_button(0, ic_add, BTN_STAGE, false, "Добавить в индекс")
			wi.add_button(0, ic_undo, BTN_DISCARD, false, "Откатить файл")


func _filter_items(items: Array, query: String) -> Array:
	if query.is_empty() or items.is_empty():
		return items
	var paths := PackedStringArray()
	for it in items:
		paths.append(str((it as Dictionary)["path"]))
	var res: Array[FuzzySearchMatch] = _fuzzy.search_all(query, paths)
	var out: Array = []
	for m in res:
		out.append(items[m.original_index])
	return out


func _on_changes_tree_button(item: TreeItem, _col: int, id: int, _mb: int) -> void:
	var m: Variant = item.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY:
		return
	var md: Dictionary = m
	var path := str(md.get("path", ""))
	match id:
		BTN_DIFF:
			_current_diff_path = path
			_current_diff_staged = bool(md.get("staged", false))
			action_requested.emit("show_diff", {"path": path, "staged": _current_diff_staged})
		BTN_STAGE:
			action_requested.emit("stage_file", {"path": path})
		BTN_UNSTAGE:
			action_requested.emit("unstage_file", {"path": path})
		BTN_DISCARD:
			_ask_confirm("Отменить изменения в '%s'?" % path, "discard_file", {"path": path})
		BTN_OURS:
			action_requested.emit("resolve_conflict", {"path": path, "choice": "ours"})
		BTN_THEIRS:
			action_requested.emit("resolve_conflict", {"path": path, "choice": "theirs"})
		BTN_MARK:
			action_requested.emit("resolve_conflict", {"path": path, "choice": "mark"})


func _on_changes_tree_activated() -> void:
	var item := _changes_tree.get_selected()
	if item == null:
		return
	var m: Variant = item.get_metadata(0)
	if typeof(m) == TYPE_DICTIONARY and str((m as Dictionary).get("kind", "")) == "file":
		var md: Dictionary = m
		_current_diff_path = str(md["path"])
		_current_diff_staged = bool(md.get("staged", false))
		action_requested.emit("show_diff", {"path": _current_diff_path, "staged": _current_diff_staged})


func show_diff_result(rel: String, diff: Dictionary) -> void:
	_current_diff_path = rel
	_changes_list_page.visible = false
	_changes_diff_page.visible = true
	_diff_title_lbl.text = rel
	_diff_stage_btn.icon = _ed_icon_safe(["Remove"] if _current_diff_staged else ["Add"], Color(0.55, 0.85, 0.65))
	_diff_discard_btn.visible = not _current_diff_staged

	if bool(diff.get("binary", false)):
		_diff_rtl.text = "Бинарный файл (%s → %s)" % [
			GitConfigScript.format_bytes_ru(int(diff.get("old_size", 0))),
			GitConfigScript.format_bytes_ru(int(diff.get("new_size", 0))),
		]
		return
	var hunks: Array = diff.get("hunks", [])
	if hunks.is_empty():
		_diff_rtl.text = "Отличий не найдено"
		return
	var bb := PackedStringArray()
	for h in hunks:
		var hd: Dictionary = h
		bb.append("[color=#66b8ff]@@ -%d,%d +%d,%d @@[/color]" % [int(hd["old_start"]), int(hd["old_count"]), int(hd["new_start"]), int(hd["new_count"])])
		for ln in (hd["lines"] as Array):
			var lnd: Dictionary = ln
			var t := str(lnd["type"])
			var txt := str(lnd["text"]).replace("[", "[lb]")
			if t == "+":
				bb.append("[color=#66e68a]+ %s[/color]" % txt)
			elif t == "-":
				bb.append("[color=#ff7272]- %s[/color]" % txt)
			else:
				bb.append("[color=#99a3ad]  %s[/color]" % txt)
	_diff_rtl.text = "\n".join(bb)


func update_history_view(branches: Dictionary, commits: Array) -> void:
	_branches_cache = branches
	_commits_cache.clear()
	for c in commits:
		_commits_cache.append(c as Dictionary)

	_branch_opt.clear()
	var current := str(branches.get("current", ""))
	var idx := 0
	for b in (branches.get("local", []) as Array):
		var bd: Dictionary = b
		var nm := str(bd["name"])
		_branch_opt.add_item("⎇ " + nm, idx)
		_branch_opt.set_item_metadata(idx, {"name": nm, "remote": false, "oid": str(bd["oid"])})
		if nm == current:
			_branch_opt.select(idx)
		idx += 1
	for rb in (branches.get("remote", []) as Array):
		var rbd: Dictionary = rb
		var rnm := str(rbd["name"])
		_branch_opt.add_item("☁ " + rnm, idx)
		_branch_opt.set_item_metadata(idx, {"name": rnm.trim_prefix("origin/"), "remote": true, "oid": str(rbd["oid"])})
		idx += 1

	_commits_tree.clear()
	var root := _commits_tree.create_item()
	for c2 in _commits_cache:
		var it := _commits_tree.create_item(root)
		var short_id := str(c2["oid"]).substr(0, 7)
		var ago := GitConfigScript.format_time_ago_ru(int(c2["author_time"]))
		var title_line := str(c2["message"]).split("\n")[0]
		it.set_text(0, "%s · %s (%s)" % [short_id, title_line, ago])
		it.set_metadata(0, c2)


func _on_commit_tree_selected() -> void:
	var sel := _commits_tree.get_selected()
	if sel == null:
		return
	var m: Variant = sel.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY:
		return
	_selected_commit = m as Dictionary
	_checkout_commit_btn.disabled = false
	_branch_from_commit_btn.disabled = false
	var ago := GitConfigScript.format_time_ago_ru(int(_selected_commit["author_time"]))
	_commit_detail_rtl.text = "[b]%s[/b] (%s) · %s\n%s" % [
		str(_selected_commit["oid"]).substr(0, 10), ago, str(_selected_commit["author_name"]), str(_selected_commit["message"]).replace("[", "[lb]")
	]


func set_repos_list(repos: Array) -> void:
	_repos_cache.clear()
	for r_item in repos:
		_repos_cache.append(r_item as Dictionary)
	_render_wizard_repos()


func set_issues_list(issues: Array) -> void:
	_issues_cache.clear()
	for it in issues:
		_issues_cache.append(it as Dictionary)
	_issues_tree.clear()
	var root := _issues_tree.create_item()
	if _issues_cache.is_empty():
		var emp := _issues_tree.create_item(root)
		emp.set_text(0, "Задач не найдено")
		return
	var ic_br := _ed_icon_safe(["Add"], Color(0.45, 0.9, 0.55))
	var ic_tgl := _ed_icon_safe(["StatusSuccess", "CheckBox"], Color(0.55, 0.85, 0.95))
	var ic_web := _ed_icon_safe(["ExternalLink"], Color(0.75, 0.8, 0.85))
	for d in _issues_cache:
		var row := _issues_tree.create_item(root)
		row.set_text(0, "#%d %s (@%s)" % [int(d["number"]), str(d["title"]), str(d["user"])])
		row.set_metadata(0, d)
		row.add_button(0, ic_br, BTN_ISSUE_BRANCH, false, "Создать ветку из задачи")
		row.add_button(0, ic_tgl, BTN_ISSUE_TOGGLE, false, "Закрыть / Открыть задачу")
		row.add_button(0, ic_web, BTN_ISSUE_WEB, false, "Открыть на GitHub")


func _on_issues_tree_button(item: TreeItem, _col: int, id: int, _mb: int) -> void:
	var m: Variant = item.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY:
		return
	var d: Dictionary = m
	if id == BTN_ISSUE_BRANCH:
		var bn := GitConfigScript.sanitize_branch_name("issue-%d-%s" % [int(d["number"]), str(d["title"]).substr(0, 24)])
		action_requested.emit("create_and_checkout_branch", {"name": bn})
	elif id == BTN_ISSUE_TOGGLE:
		var ns := "closed" if str(d["state"]) == "open" else "open"
		action_requested.emit("set_issue_state", {"number": int(d["number"]), "state": ns})
	elif id == BTN_ISSUE_WEB:
		OS.shell_open(str(d["html_url"]))


func set_gists_list(gists: Array) -> void:
	_gists_cache.clear()
	for g in gists:
		_gists_cache.append(g as Dictionary)
	_gists_tree.clear()
	var root := _gists_tree.create_item()
	var ic_cp := _ed_icon_safe(["ActionCopy"], Color(0.55, 0.85, 0.95))
	var ic_web := _ed_icon_safe(["ExternalLink"], Color(0.75, 0.8, 0.85))
	for gd in _gists_cache:
		var files: PackedStringArray = gd["files"]
		var row := _gists_tree.create_item(root)
		row.set_text(0, "%s %s" % [", ".join(files), str(gd["description"])])
		row.set_metadata(0, gd)
		row.add_button(0, ic_cp, BTN_GIST_COPY, false, "Копировать ссылку")
		row.add_button(0, ic_web, BTN_GIST_WEB, false, "Открыть Gist")


func _on_gists_tree_button(item: TreeItem, _col: int, id: int, _mb: int) -> void:
	var m: Variant = item.get_metadata(0)
	if typeof(m) != TYPE_DICTIONARY:
		return
	var gd: Dictionary = m
	if id == BTN_GIST_COPY:
		DisplayServer.clipboard_set(str(gd["html_url"]))
		set_status_text("Ссылка на Gist скопирована")
	elif id == BTN_GIST_WEB:
		OS.shell_open(str(gd["html_url"]))


func fill_gist_editor(filename: String, content: String) -> void:
	_main_tabs.current_tab = 2
	_select_gh_subpage(1)
	_gist_file_edit.text = filename
	_gist_code_edit.text = content
	if not _new_gist_dlg.visible:
		_new_gist_dlg.popup_centered_clamped(Vector2i(int(400 * _scale), int(340 * _scale)), 0.92)


func show_oauth_device_code(user_code: String, verify_url: String, client_id: String, device_code: String, interval_sec: float) -> void:
	_wiz_oauth_box.visible = true
	_oauth_client_id = client_id
	_oauth_device_code = device_code
	DisplayServer.clipboard_set(user_code)
	_wiz_oauth_code_lbl.text = "Код скопирован: %s\nПодтвердите вход в браузере..." % user_code
	OS.shell_open(verify_url)
	_oauth_poll_timer.wait_time = maxf(5.0, interval_sec)
	_oauth_poll_timer.start()


func stop_oauth_polling() -> void:
	if _oauth_poll_timer != null:
		_oauth_poll_timer.stop()


func refresh_logs() -> void:
	if _log_rtl == null:
		return
	var arr := cfg.get_logs_snapshot()
	var lines := PackedStringArray()
	for entry in arr:
		var col := "#ff7070" if bool(entry["err"]) else "#b8c4d0"
		lines.append("[color=#708090][%s][/color] [color=%s]%s[/color]" % [str(entry["time"]), col, str(entry["msg"]).replace("[", "[lb]")])
	_log_rtl.text = "\n".join(lines)


func clear_commit_message() -> void:
	_commit_msg_edit.text = ""


# ==============================================================================
# ОБРАБОТЧИКИ СОБЫТИЙ
# ==============================================================================

func _select_gh_subpage(idx: int) -> void:
	for i in _gh_pages.size():
		_gh_pages[i].visible = (i == idx)
	for i in _gh_nav_btns.size():
		_gh_nav_btns[i].button_pressed = (i == idx)


func _open_branch_quick_menu() -> void:
	_branch_popup.clear()
	var idx := 0
	for b in (_branches_cache.get("local", []) as Array):
		var nm := str((b as Dictionary)["name"])
		_branch_popup.add_item("⎇ " + nm, idx)
		_branch_popup.set_item_metadata(idx, {"name": nm, "remote": false})
		idx += 1
	for rb in (_branches_cache.get("remote", []) as Array):
		var rnm := str((rb as Dictionary)["name"])
		_branch_popup.add_item("☁ " + rnm, idx)
		_branch_popup.set_item_metadata(idx, {"name": rnm.trim_prefix("origin/"), "remote": true})
		idx += 1
	if idx == 0:
		return
	var btn_rect: Rect2 = _ws_branch_btn.get_screen_rect()
	_branch_popup.popup(Rect2i(Vector2i(int(btn_rect.position.x), int(btn_rect.end.y)), Vector2i(int(180 * _scale), 0)))


func _on_quick_branch_picked(id: int) -> void:
	var m: Variant = _branch_popup.get_item_metadata(id)
	if typeof(m) == TYPE_DICTIONARY:
		action_requested.emit("checkout_branch", m as Dictionary)


func _on_header_menu_selected(id: int) -> void:
	if id == 1:
		open_wizard(true)
	elif id == 2:
		action_requested.emit("check_plugin_update", {})
	elif id == 3:
		_ask_confirm("Принудительно перезаписать ветку на GitHub (Force Push)?", "push", {"force": true})


func _on_commit_preset_picked(idx: int) -> void:
	if idx <= 0:
		return
	var txt := _commit_preset_opt.get_item_text(idx)
	if txt.begins_with("↺ "):
		_commit_msg_edit.text = txt.substr(2)
	else:
		var cur := _commit_msg_edit.text.strip_edges()
		if not cur.begins_with(txt):
			_commit_msg_edit.text = txt + " " + cur
	_commit_preset_opt.select(0)


func _emit_commit(and_push: bool) -> void:
	var msg := _commit_msg_edit.text.strip_edges()
	if msg.is_empty():
		set_status_text("Введите сообщение коммита", true)
		return
	action_requested.emit("commit", {"message": msg, "and_push": and_push})


func _load_issues_clicked() -> void:
	var st := "open" if _issues_state_opt.selected == 0 else "closed"
	action_requested.emit("load_issues", {"state": st})


func _on_oauth_poll_tick() -> void:
	action_requested.emit("poll_oauth", {"client_id": _oauth_client_id, "device_code": _oauth_device_code})


func _on_save_private_pressed() -> void:
	cfg.github_token = _priv_token_edit.text.strip_edges()
	cfg.oauth_client_id = _wiz_client_id_edit.text.strip_edges()
	cfg.author_name = _priv_name_edit.text.strip_edges()
	cfg.author_email = _priv_email_edit.text.strip_edges()
	cfg.auto_fetch_enabled = _priv_autofetch_chk.button_pressed
	cfg.auto_fetch_interval_sec = int(_priv_interval_spin.value)
	cfg.auto_pull_when_clean = _priv_autopull_chk.button_pressed
	cfg.auto_bootstrap_zip = _priv_autozip_chk.button_pressed
	cfg.auto_check_updates = _priv_autoupdate_chk.button_pressed
	cfg.shallow_depth_mobile = int(_priv_depth_mob_spin.value)
	cfg.shallow_depth_desktop = int(_priv_depth_pc_spin.value)
	cfg.compact_mobile_mode = _priv_touch_chk.button_pressed
	cfg.save_private()
	action_requested.emit("private_settings_saved", {})


func _on_save_project_pressed() -> void:
	cfg.default_branch = GitConfigScript.sanitize_branch_name(_proj_branch_edit.text)
	if cfg.default_branch.is_empty():
		cfg.default_branch = "main"
	cfg.large_file_limit_mb = int(_proj_limit_spin.value)
	cfg.ignore_export_presets = _proj_ignore_export_chk.button_pressed
	cfg.auto_generate_gitignore = _proj_autogen_gi_chk.button_pressed
	cfg.save_project()
	action_requested.emit("project_settings_saved", {})


func _ask_confirm(text: String, action: String, payload: Dictionary) -> void:
	_pending_confirm_action = action
	_pending_confirm_payload = payload
	_confirm_dlg.dialog_text = text
	_confirm_dlg.popup_centered_clamped(Vector2i(int(340 * _scale), int(140 * _scale)), 0.92)
