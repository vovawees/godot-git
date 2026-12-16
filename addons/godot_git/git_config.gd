@tool
extends RefCounted

## Модуль конфигурации и утилит для Godot Git (RU).
## Разделяет Приватные настройки разработчика (вне res://) и Настройки проекта (res://.godot-git.cfg).

const PLUGIN_VERSION := "1.0.0"
const PLUGIN_AUTHOR := "vovawe"
const SELF_UPDATE_REPO := "vovawees/godot-git"
const PROJECT_CFG_FILE := ".godot-git.cfg"
const PRIVATE_CFG_FILE := "godot_git_private.cfg"
const DEFAULT_OAUTH_CLIENT_ID := ""

# URL создания классического токена GitHub: все права включены заранее + бессрочный срок (No expiration)
const GITHUB_PAT_NEW_URL := "https://github.com/settings/tokens/new?scopes=repo,workflow,write:packages,delete:packages,admin:org,admin:public_key,admin:repo_hook,admin:org_hook,gist,notifications,user,project,delete_repo,write:discussion,admin:enterprise,audit_log,codespace,copilot,admin:gpg_key,admin:ssh_signing_key&description=Godot-Git-RU&default_expires_at=none&expiration=none"

const COMMIT_PRESETS: PackedStringArray = [
	"фича:",
	"фикс:",
	"ассеты:",
	"сцена:",
	"рефактор:",
	"баланс:",
	"wip:",
]

const BOILERPLATE_NAMES: PackedStringArray = [
	"readme",
	"readme.md",
	"readme.txt",
	"readme.rst",
	"license",
	"license.md",
	"license.txt",
	"licence",
	"licence.md",
	".gitignore",
	".gitattributes",
	".github",
	"contributing.md",
	"code_of_conduct.md",
	"security.md",
]

# --- ПРИВАТНЫЕ НАСТРОЙКИ (у каждого участника свои, не коммитятся) ---
var github_token: String = ""
var github_refresh_token: String = ""
var github_login: String = ""
var author_name: String = ""
var author_email: String = ""
var github_avatar_url: String = ""
var oauth_client_id: String = ""

var auto_fetch_enabled: bool = true
var auto_fetch_interval_sec: int = 20
var auto_pull_when_clean: bool = true
var auto_bootstrap_zip: bool = true
var auto_check_updates: bool = true
var shallow_depth_mobile: int = 1
var shallow_depth_desktop: int = 0
var compact_mobile_mode: bool = true
var recent_commits: PackedStringArray = PackedStringArray()
var cached_update_version: String = ""
var cached_update_url: String = ""

# --- НАСТРОЙКИ ПРОЕКТА (коммитятся в репозиторий в res://.godot-git.cfg) ---
var repo_full_name: String = ""
var remote_url: String = ""
var default_branch: String = "main"
var large_file_limit_mb: int = 45
var ignore_export_presets: bool = false
var auto_generate_gitignore: bool = true
var project_tag: String = ""

# --- ЖУРНАЛ ОПЕРАЦИЙ ВНУТРИ РЕДАКТОРА ---
var logs: Array[Dictionary] = []
var _log_mutex := Mutex.new()


func get_project_root() -> String:
	var root := ProjectSettings.globalize_path("res://").simplify_path()
	if root.length() > 1 and root.ends_with("/"):
		root = root.substr(0, root.length() - 1)
	return root


func get_private_cfg_path() -> String:
	var cfg_dir := ""
	if Engine.is_editor_hint():
		var paths := EditorInterface.get_editor_paths()
		if paths != null:
			cfg_dir = paths.get_config_dir()
	if cfg_dir.is_empty():
		cfg_dir = ProjectSettings.globalize_path("user://")
	return cfg_dir.path_join(PRIVATE_CFG_FILE)


func get_project_cfg_path() -> String:
	return get_project_root().path_join(PROJECT_CFG_FILE)


func load_all() -> void:
	load_private()
	load_project()


func load_private() -> void:
	var cfg := ConfigFile.new()
	var err := cfg.load(get_private_cfg_path())
	if err != OK:
		return
	github_token = str(cfg.get_value("auth", "github_token", ""))
	github_refresh_token = str(cfg.get_value("auth", "github_refresh_token", ""))
	github_login = str(cfg.get_value("auth", "github_login", ""))
	author_name = str(cfg.get_value("auth", "author_name", ""))
	author_email = str(cfg.get_value("auth", "author_email", ""))
	github_avatar_url = str(cfg.get_value("auth", "github_avatar_url", ""))
	oauth_client_id = str(cfg.get_value("auth", "oauth_client_id", ""))

	auto_fetch_enabled = bool(cfg.get_value("sync", "auto_fetch_enabled", true))
	auto_fetch_interval_sec = maxi(10, int(cfg.get_value("sync", "auto_fetch_interval_sec", 20)))
	auto_pull_when_clean = bool(cfg.get_value("sync", "auto_pull_when_clean", true))
	auto_bootstrap_zip = bool(cfg.get_value("sync", "auto_bootstrap_zip", true))
	auto_check_updates = bool(cfg.get_value("sync", "auto_check_updates", true))
	shallow_depth_mobile = maxi(0, int(cfg.get_value("sync", "shallow_depth_mobile", 1)))
	shallow_depth_desktop = maxi(0, int(cfg.get_value("sync", "shallow_depth_desktop", 0)))
	compact_mobile_mode = bool(cfg.get_value("ui", "compact_mobile_mode", true))
	recent_commits = cfg.get_value("ui", "recent_commits", PackedStringArray())
	cached_update_version = str(cfg.get_value("update", "cached_version", ""))
	cached_update_url = str(cfg.get_value("update", "cached_url", ""))


func save_private() -> Error:
	var path := get_private_cfg_path()
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var cfg := ConfigFile.new()
	cfg.set_value("auth", "github_token", github_token)
	cfg.set_value("auth", "github_refresh_token", github_refresh_token)
	cfg.set_value("auth", "github_login", github_login)
	cfg.set_value("auth", "author_name", author_name)
	cfg.set_value("auth", "author_email", author_email)
	cfg.set_value("auth", "github_avatar_url", github_avatar_url)
	cfg.set_value("auth", "oauth_client_id", oauth_client_id)

	cfg.set_value("sync", "auto_fetch_enabled", auto_fetch_enabled)
	cfg.set_value("sync", "auto_fetch_interval_sec", auto_fetch_interval_sec)
	cfg.set_value("sync", "auto_pull_when_clean", auto_pull_when_clean)
	cfg.set_value("sync", "auto_bootstrap_zip", auto_bootstrap_zip)
	cfg.set_value("sync", "auto_check_updates", auto_check_updates)
	cfg.set_value("sync", "shallow_depth_mobile", shallow_depth_mobile)
	cfg.set_value("sync", "shallow_depth_desktop", shallow_depth_desktop)
	cfg.set_value("ui", "compact_mobile_mode", compact_mobile_mode)
	cfg.set_value("ui", "recent_commits", recent_commits)
	cfg.set_value("update", "cached_version", cached_update_version)
	cfg.set_value("update", "cached_url", cached_update_url)
	return cfg.save(path)


func load_project() -> void:
	repo_full_name = ""
	remote_url = ""
	default_branch = "main"
	large_file_limit_mb = 45
	ignore_export_presets = false
	auto_generate_gitignore = true
	project_tag = ""

	var cfg := ConfigFile.new()
	if cfg.load(get_project_cfg_path()) != OK:
		return
	repo_full_name = str(cfg.get_value("project", "repo_full_name", ""))
	remote_url = str(cfg.get_value("project", "remote_url", ""))
	default_branch = str(cfg.get_value("project", "default_branch", "main"))
	large_file_limit_mb = clampi(int(cfg.get_value("project", "large_file_limit_mb", 45)), 5, 95)
	ignore_export_presets = bool(cfg.get_value("project", "ignore_export_presets", false))
	auto_generate_gitignore = bool(cfg.get_value("project", "auto_generate_gitignore", true))
	project_tag = str(cfg.get_value("project", "project_tag", ""))


func save_project() -> Error:
	if project_tag.is_empty():
		var seed_str := "%s_%d_%d" % [get_project_root(), Time.get_unix_time_from_system(), randi()]
		project_tag = seed_str.sha1_text().substr(0, 12)
	var cfg := ConfigFile.new()
	cfg.set_value("project", "repo_full_name", repo_full_name)
	cfg.set_value("project", "remote_url", remote_url)
	cfg.set_value("project", "default_branch", default_branch)
	cfg.set_value("project", "large_file_limit_mb", large_file_limit_mb)
	cfg.set_value("project", "ignore_export_presets", ignore_export_presets)
	cfg.set_value("project", "auto_generate_gitignore", auto_generate_gitignore)
	cfg.set_value("project", "project_tag", project_tag)
	cfg.set_value("project", "plugin_repo", SELF_UPDATE_REPO)
	return cfg.save(get_project_cfg_path())


func clear_auth() -> void:
	github_token = ""
	github_refresh_token = ""
	github_login = ""
	github_avatar_url = ""
	save_private()


func is_logged_in() -> bool:
	return not github_token.strip_edges().is_empty()


func is_project_configured() -> bool:
	return not remote_url.strip_edges().is_empty()


func get_effective_client_id() -> String:
	var cid := oauth_client_id.strip_edges()
	if not cid.is_empty():
		return cid
	return DEFAULT_OAUTH_CLIENT_ID


func get_effective_depth() -> int:
	if is_mobile_platform():
		return shallow_depth_mobile
	return shallow_depth_desktop


func get_commit_author_name() -> String:
	if not author_name.strip_edges().is_empty():
		return author_name.strip_edges()
	if not github_login.strip_edges().is_empty():
		return github_login.strip_edges()
	return "Разработчик Godot"


func get_commit_author_email() -> String:
	if not author_email.strip_edges().is_empty():
		return author_email.strip_edges()
	if not github_login.strip_edges().is_empty():
		return "%s@users.noreply.github.com" % github_login.strip_edges()
	return "dev@godot.local"


func push_recent_commit(msg: String) -> void:
	var clean := msg.strip_edges()
	if clean.is_empty():
		return
	var arr := Array(recent_commits)
	arr.erase(clean)
	arr.push_front(clean)
	if arr.size() > 12:
		arr.resize(12)
	recent_commits = PackedStringArray(arr)
	save_private()


func is_mobile_platform() -> bool:
	var os_name := OS.get_name()
	return os_name == "Android" or os_name == "iOS"


func ensure_godot_git_files(overwrite: bool = false) -> void:
	var root := get_project_root()
	var gitignore_path := root.path_join(".gitignore")
	if overwrite or not FileAccess.file_exists(gitignore_path):
		var content := build_godot48_gitignore()
		var f := FileAccess.open(gitignore_path, FileAccess.WRITE)
		if f != null:
			f.store_string(content)
			f.close()

	var gitattr_path := root.path_join(".gitattributes")
	if overwrite or not FileAccess.file_exists(gitattr_path):
		var f2 := FileAccess.open(gitattr_path, FileAccess.WRITE)
		if f2 != null:
			f2.store_string(build_godot48_gitattributes())
			f2.close()


func build_godot48_gitignore() -> String:
	var lines: PackedStringArray = [
		"# Godot 4.8 — сгенерировано плагином Godot Git (RU)",
		".godot/",
		"*.tmp",
		"*.bak",
		"*~",
		".DS_Store",
		"Thumbs.db",
		"",
		"# Сборки и ключи подписи",
		"build/",
		"builds/",
		"export/",
		"exports/",
		"android/build/",
		"*.apk",
		"*.aab",
		"*.keystore",
		"*.jks",
		"",
		"# Системные и IDE кэши",
		".vscode/",
		".idea/",
		"*.translation",
	]
	if ignore_export_presets:
		lines.append("export_presets.cfg")
	lines.append("")
	lines.append("# ВАЖНО: .uid и .import файлы Godot 4.8 и .godot-git.cfg НЕ игнорируются, чтобы проект синхронизировался целиком.")
	return "\n".join(lines) + "\n"


func build_godot48_gitattributes() -> String:
	return "\n".join([
		"* text=auto eol=lf",
		"*.gd text diff=python",
		"*.tscn text",
		"*.tres text",
		"*.godot text",
		"*.cfg text",
		"*.uid text",
		"*.import text",
		"*.md text",
		"*.png binary",
		"*.webp binary",
		"*.jpg binary",
		"*.jpeg binary",
		"*.ogg binary",
		"*.wav binary",
		"*.mp3 binary",
		"*.glb binary",
		"*.gltf binary",
		"*.fbx binary",
		"*.ttf binary",
		"*.otf binary",
		"*.woff2 binary",
		"*.zip binary",
		"*.apk binary",
		"*.aab binary",
	]) + "\n"


static func is_boilerplate_only(repo_contents: Array) -> bool:
	if repo_contents.is_empty():
		return true
	for item in repo_contents:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var fname := str(item.get("name", "")).to_lower()
		if fname in BOILERPLATE_NAMES:
			continue
		return false
	return true


static func format_bytes_ru(bytes: int) -> String:
	if bytes < 1024:
		return "%d Б" % bytes
	if bytes < 1048576:
		return "%.1f КБ" % (bytes / 1024.0)
	if bytes < 1073741824:
		return "%.2f МБ" % (bytes / 1048576.0)
	return "%.2f ГБ" % (bytes / 1073741824.0)


static func format_time_ago_ru(unix_ts: int) -> String:
	if unix_ts <= 0:
		return "неизвестно"
	var diff := maxi(0, int(Time.get_unix_time_from_system()) - unix_ts)
	if diff < 60:
		return "только что"
	if diff < 3600:
		return "%d мин назад" % int(diff / 60.0)
	if diff < 86400:
		return "%d ч назад" % int(diff / 3600.0)
	if diff < 2592000:
		return "%d дн назад" % int(diff / 86400.0)
	var dt := Time.get_datetime_dict_from_unix_time(unix_ts)
	return "%02d.%02d.%04d" % [dt.day, dt.month, dt.year]


static func sanitize_branch_name(raw: String) -> String:
	var s := raw.strip_edges().to_lower()
	var out := ""
	for i in s.length():
		var ch := s[i]
		if (ch >= "a" and ch <= "z") or (ch >= "0" and ch <= "9") or ch in ["-", "_", "/", "."]:
			out += ch
		elif ch == " ":
			out += "-"
	while out.contains("//"):
		out = out.replace("//", "/")
	out = out.trim_prefix("/").trim_suffix("/").trim_suffix(".lock")
	return out


func add_log(message: String, is_error: bool = false) -> void:
	_log_mutex.lock()
	var t := Time.get_time_dict_from_system()
	var stamp := "%02d:%02d:%02d" % [t.hour, t.minute, t.second]
	logs.append({"time": stamp, "msg": message, "err": is_error})
	if logs.size() > 150:
		logs.remove_at(0)
	_log_mutex.unlock()


func get_logs_snapshot() -> Array[Dictionary]:
	_log_mutex.lock()
	var copy := logs.duplicate()
	_log_mutex.unlock()
	return copy


func clear_logs() -> void:
	_log_mutex.lock()
	logs.clear()
	_log_mutex.unlock()

static func generate_smart_commit_message(st: Dictionary) -> String:
	var staged: Array = st.get("staged", [])
	var items: Array = staged if not staged.is_empty() else ((st.get("unstaged", []) as Array) + (st.get("untracked", []) as Array))
	if items.is_empty():
		return "Обновление проекта"
	if items.size() == 1:
		var it: Dictionary = items[0]
		var fname := str(it.get("path", "")).get_file()
		var code := str(it.get("status", "M"))
		if code == "A" or code == "?":
			return "Добавлен %s" % fname
		if code == "D":
			return "Удалён %s" % fname
		return "Обновлён %s" % fname

	var has_gd := false
	var has_tscn := false
	var has_assets := false
	var names := PackedStringArray()
	for raw in items:
		var d: Dictionary = raw
		var p := str(d.get("path", ""))
		var ext := p.get_extension().to_lower()
		if ext == "gd": has_gd = true
		elif ext == "tscn": has_tscn = true
		elif ext in ["png", "webp", "jpg", "ogg", "wav", "mp3", "glb", "tres", "res"]: has_assets = true
		if names.size() < 3:
			names.append(p.get_file())

	var prefix := "Обновление"
	if has_gd and has_tscn: prefix = "Скрипты и сцены"
	elif has_gd and not has_assets: prefix = "Скрипты"
	elif has_tscn and not has_gd: prefix = "Сцены"
	elif has_assets and not has_gd and not has_tscn: prefix = "Ресурсы и ассеты"

	if items.size() <= 3:
		return "%s: %s" % [prefix, ", ".join(names)]
	return "%s (%d ф.): %s, %s и др." % [prefix, items.size(), names[0], names[1]]
