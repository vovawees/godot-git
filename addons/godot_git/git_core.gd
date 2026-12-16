@tool
extends RefCounted

## Чистый GDScript Git-движок (строго SHA-1) для Godot 4.8 (Linux и Android).
## Реализует: объекты (loose + pack v2/idx v2 + OFS_DELTA/REF_DELTA), RFC 1950/1951 DEFLATE/zlib,
## бинарный .git/index (v2/v3) с mtime+size кэшем, .gitignore, статус, stage, commit,
## ветки, теги, Myers/LCS diff и 3-сторонний merge с разрешением конфликтов.

const ZERO_OID := "0000000000000000000000000000000000000000"

const OBJ_COMMIT := 1
const OBJ_TREE := 2
const OBJ_BLOB := 3
const OBJ_TAG := 4
const OBJ_OFS_DELTA := 6
const OBJ_REF_DELTA := 7

const MODE_FILE_INT := 0x81A4 # 100644
const MODE_EXEC_INT := 0x81ED # 100755
const PERM_EXEC_MASK := 0x49  # 0111
const PERM_OWNER_X := 0x40    # 0100
const CHMOD_755 := 0x1ED      # 0755

const _LEN_BASE: Array[int] = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258]
const _LEN_EXT: Array[int] = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0]
const _DIST_BASE: Array[int] = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577]
const _DIST_EXT: Array[int] = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13]
const _CL_ORDER: Array[int] = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15]

var repo_root: String = ""
var _fixed_lit_huff: Dictionary = {}
var _fixed_dist_huff: Dictionary = {}
var _crc32_table: PackedInt32Array = PackedInt32Array()
var _pack_cache: Dictionary = {}


func _init(p_root: String = "") -> void:
	repo_root = p_root
	_init_tables()


func set_root(p_root: String) -> void:
	repo_root = p_root
	_pack_cache.clear()


func git_dir() -> String:
	return repo_root.path_join(".git")


func is_git_repo() -> bool:
	var gd := git_dir()
	return DirAccess.dir_exists_absolute(gd) and FileAccess.file_exists(gd.path_join("HEAD"))


# ==============================================================================
# НИЗКОУРОВНЕВЫЕ ПРИМИТИВЫ: SHA-1, BIG-ENDIAN, CRC32, ZLIB / DEFLATE
# ==============================================================================

func _init_tables() -> void:
	var fl := PackedInt32Array()
	fl.resize(288)
	for i in 144: fl[i] = 8
	for i in range(144, 256): fl[i] = 9
	for i in range(256, 280): fl[i] = 7
	for i in range(280, 288): fl[i] = 8
	_fixed_lit_huff = _build_canon_huff(fl)

	var fd := PackedInt32Array()
	fd.resize(32)
	for i in 32: fd[i] = 5
	_fixed_dist_huff = _build_canon_huff(fd)

	_crc32_table.resize(256)
	for i in 256:
		var c: int = i
		for _j in 8:
			if (c & 1) != 0:
				c = ((c >> 1) & 0x7FFFFFFF) ^ 0xEDB88320
			else:
				c = (c >> 1) & 0x7FFFFFFF
		_crc32_table[i] = c


static func sha1_raw(data: PackedByteArray) -> PackedByteArray:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA1)
	if not data.is_empty():
		ctx.update(data)
	return ctx.finish()


static func sha1_hex(data: PackedByteArray) -> String:
	return sha1_raw(data).hex_encode()


static func hex_to_raw(hex: String) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(20)
	for i in 20:
		out[i] = ("0x" + hex.substr(i * 2, 2)).hex_to_int()
	return out


func _crc32(data: PackedByteArray) -> int:
	var c: int = 0xFFFFFFFF
	for b in data:
		c = (_crc32_table[(c ^ b) & 0xFF] ^ ((c >> 8) & 0x00FFFFFF)) & 0xFFFFFFFF
	return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF


static func _u16_be(buf: PackedByteArray, off: int) -> int:
	return (buf[off] << 8) | buf[off + 1]


static func _u32_be(buf: PackedByteArray, off: int) -> int:
	return ((buf[off] & 0xFF) << 24) | ((buf[off + 1] & 0xFF) << 16) | ((buf[off + 2] & 0xFF) << 8) | (buf[off + 3] & 0xFF)


static func _w16_be(buf: PackedByteArray, off: int, v: int) -> void:
	buf[off] = (v >> 8) & 0xFF
	buf[off + 1] = v & 0xFF


static func _w32_be(buf: PackedByteArray, off: int, v: int) -> void:
	buf[off] = (v >> 24) & 0xFF
	buf[off + 1] = (v >> 16) & 0xFF
	buf[off + 2] = (v >> 8) & 0xFF
	buf[off + 3] = v & 0xFF


static func zlib_compress(data: PackedByteArray) -> PackedByteArray:
	if data.is_empty():
		return PackedByteArray([0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
	return data.compress(FileAccess.COMPRESSION_DEFLATE)


static func zlib_decompress_standalone(comp: PackedByteArray) -> PackedByteArray:
	if comp.is_empty():
		return PackedByteArray()
	return comp.decompress_dynamic(-1, FileAccess.COMPRESSION_DEFLATE)


static func _build_canon_huff(lengths: PackedInt32Array) -> Dictionary:
	var max_bits := 0
	for l in lengths:
		if l > max_bits:
			max_bits = l
	var bl_count := PackedInt32Array()
	bl_count.resize(max_bits + 1)
	for l in lengths:
		if l > 0:
			bl_count[l] += 1
	var offsets := PackedInt32Array()
	offsets.resize(max_bits + 1)
	var total := 0
	for b in range(1, max_bits + 1):
		offsets[b] = total
		total += bl_count[b]
	var syms := PackedInt32Array()
	syms.resize(total)
	var pos := offsets.duplicate()
	for sym in lengths.size():
		var l := lengths[sym]
		if l > 0:
			syms[pos[l]] = sym
			pos[l] += 1
	return {"bl_count": bl_count, "syms": syms, "max_bits": max_bits}


func zlib_decompress_at(buf: PackedByteArray, start: int, expected_size: int = -1) -> Dictionary:
	var n := buf.size()
	if start + 6 > n:
		return {"ok": false, "error": "Слишком короткий zlib-поток"}
	var pos := start
	var cmf := buf[pos]
	var flg := buf[pos + 1]
	pos += 2
	if ((cmf * 256 + flg) % 31) != 0 or (cmf & 0x0F) != 8:
		return {"ok": false, "error": "Некорректный заголовок zlib"}
	if (flg & 0x20) != 0:
		pos += 4

	var st := [pos, 0, 0]
	var out := PackedByteArray()
	var w := 0
	if expected_size > 0:
		out.resize(expected_size)

	while true:
		var bfinal := _read_bits(buf, st, 1)
		var btype := _read_bits(buf, st, 2)
		if btype == 0:
			st[1] = 0
			st[2] = 0
			var p: int = st[0]
			if p + 4 > n:
				return {"ok": false, "error": "Обрыв stored-блока DEFLATE"}
			var ln: int = buf[p] | (buf[p + 1] << 8)
			p += 4
			if p + ln > n:
				return {"ok": false, "error": "Не хватает данных в stored-блоке"}
			if expected_size <= 0:
				out.append_array(buf.slice(p, p + ln))
				w += ln
			else:
				if w + ln > out.size():
					out.resize(w + ln)
				for i in ln:
					out[w + i] = buf[p + i]
				w += ln
			st[0] = p + ln
		elif btype == 1 or btype == 2:
			var lh: Dictionary
			var dh: Dictionary
			if btype == 1:
				lh = _fixed_lit_huff
				dh = _fixed_dist_huff
			else:
				var hlit := _read_bits(buf, st, 5) + 257
				var hdist := _read_bits(buf, st, 5) + 1
				var hclen := _read_bits(buf, st, 4) + 4
				var cl := PackedInt32Array()
				cl.resize(19)
				for i in hclen:
					cl[_CL_ORDER[i]] = _read_bits(buf, st, 3)
				var ch := _build_canon_huff(cl)
				var lens := PackedInt32Array()
				lens.resize(hlit + hdist)
				var li := 0
				while li < hlit + hdist:
					var sym := _decode_canon(buf, st, ch)
					if sym < 16:
						lens[li] = sym
						li += 1
					elif sym == 16:
						var rep := _read_bits(buf, st, 2) + 3
						var prev := lens[li - 1]
						for _k in rep:
							lens[li] = prev
							li += 1
					elif sym == 17:
						var rep2 := _read_bits(buf, st, 3) + 3
						for _k in rep2:
							lens[li] = 0
							li += 1
					else:
						var rep3 := _read_bits(buf, st, 7) + 11
						for _k in rep3:
							lens[li] = 0
							li += 1
				lh = _build_canon_huff(lens.slice(0, hlit))
				dh = _build_canon_huff(lens.slice(hlit, hlit + hdist))

			while true:
				var sym := _decode_canon(buf, st, lh)
				if sym < 256:
					if w >= out.size():
						out.resize(maxi(64, out.size() * 2))
					out[w] = sym
					w += 1
				elif sym == 256:
					break
				else:
					var idx := sym - 257
					var copy_len: int = _LEN_BASE[idx] + _read_bits(buf, st, _LEN_EXT[idx])
					var d_sym := _decode_canon(buf, st, dh)
					var dist: int = _DIST_BASE[d_sym] + _read_bits(buf, st, _DIST_EXT[d_sym])
					if w + copy_len > out.size():
						out.resize(maxi(w + copy_len, out.size() * 2))
					for _k in copy_len:
						out[w] = out[w - dist]
						w += 1
		else:
			return {"ok": false, "error": "Неизвестный тип блока DEFLATE: %d" % btype}
		if bfinal == 1:
			break

	out.resize(w)
	var end_pos: int = int(st[0]) + 4
	if end_pos > n:
		return {"ok": false, "error": "Неполная контрольная сумма Adler-32"}
	return {"ok": true, "data": out, "next_pos": end_pos}


static func _read_bits(buf: PackedByteArray, st: Array, count: int) -> int:
	if count == 0:
		return 0
	var p: int = st[0]
	var bb: int = st[1]
	var bc: int = st[2]
	while bc < count:
		bb |= buf[p] << bc
		p += 1
		bc += 8
	var val: int = bb & ((1 << count) - 1)
	st[0] = p
	st[1] = bb >> count
	st[2] = bc - count
	return val


static func _decode_canon(buf: PackedByteArray, st: Array, huff: Dictionary) -> int:
	var bl_count: PackedInt32Array = huff["bl_count"]
	var syms: PackedInt32Array = huff["syms"]
	var max_bits: int = huff["max_bits"]
	var code := 0
	var first := 0
	var index := 0
	for l in range(1, max_bits + 1):
		code |= _read_bits(buf, st, 1)
		var cnt := bl_count[l]
		if code - cnt < first:
			return syms[index + (code - first)]
		index += cnt
		first = (first + cnt) << 1
		code <<= 1
	return -1


# ==============================================================================
# ИНИЦИАЛИЗАЦИЯ, ХРАНИЛИЩЕ ОБЪЕКТОВ (LOOSE + PACK / IDX)
# ==============================================================================

func init_repo(default_branch: String = "main") -> Dictionary:
	var gd := git_dir()
	for sub in ["objects/info", "objects/pack", "refs/heads", "refs/tags", "refs/remotes/origin", "info"]:
		DirAccess.make_dir_recursive_absolute(gd.path_join(sub))
	_write_text(gd.path_join("HEAD"), "ref: refs/heads/%s\n" % default_branch)
	_write_text(gd.path_join("config"), "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n")
	_write_text(gd.path_join("description"), "Godot 4.8 project repository\n")
	return {"ok": true}


func hash_object(type_str: String, content: PackedByteArray, write: bool = false) -> String:
	var hdr := ("%s %d" % [type_str, content.size()]).to_utf8_buffer()
	var raw := PackedByteArray()
	raw.append_array(hdr)
	raw.append(0)
	raw.append_array(content)
	var oid := sha1_hex(raw)
	if write:
		var obj_dir := git_dir().path_join("objects").path_join(oid.substr(0, 2))
		var obj_path := obj_dir.path_join(oid.substr(2))
		if not FileAccess.file_exists(obj_path):
			DirAccess.make_dir_recursive_absolute(obj_dir)
			var f := FileAccess.open(obj_path, FileAccess.WRITE)
			if f != null:
				f.store_buffer(zlib_compress(raw))
				f.close()
	return oid


func object_exists(oid: String) -> bool:
	if oid.length() != 40 or oid == ZERO_OID:
		return false
	var loose := git_dir().path_join("objects").path_join(oid.substr(0, 2)).path_join(oid.substr(2))
	if FileAccess.file_exists(loose):
		return true
	return _find_in_packs(oid) >= 0


func read_object(oid: String) -> Dictionary:
	if oid.length() != 40 or oid == ZERO_OID:
		return {"ok": false, "error": "Неверный OID"}
	var loose := git_dir().path_join("objects").path_join(oid.substr(0, 2)).path_join(oid.substr(2))
	if FileAccess.file_exists(loose):
		var comp := FileAccess.get_file_as_bytes(loose)
		var raw := zlib_decompress_standalone(comp)
		var nul := raw.find(0)
		if nul < 0:
			return {"ok": false, "error": "Повреждённый loose-объект: %s" % oid}
		var header := raw.slice(0, nul).get_string_from_utf8()
		var sp := header.find(" ")
		var tname := header.substr(0, sp)
		return {"ok": true, "type": tname, "data": raw.slice(nul + 1)}

	var hit := _find_in_packs_with_path(oid)
	if hit.is_empty():
		return {"ok": false, "error": "Объект %s не найден" % oid.substr(0, 8)}
	return _read_pack_object_at(str(hit["pack_path"]), int(hit["offset"]))


func _read_blob_bytes(oid: String) -> PackedByteArray:
	if oid.is_empty() or oid == ZERO_OID:
		return PackedByteArray()
	var o := read_object(oid)
	if o["ok"]:
		return o["data"] as PackedByteArray
	return PackedByteArray()


func _read_commit_tree(commit_oid: String) -> Dictionary:
	if commit_oid.is_empty() or commit_oid == ZERO_OID:
		return {}
	var cobj := read_object(commit_oid)
	if not cobj["ok"] or str(cobj["type"]) != "commit":
		return {}
	var cinfo := parse_commit(cobj["data"] as PackedByteArray)
	return read_tree_flat(str(cinfo["tree"]))


func _ensure_pack_index_loaded(pack_dir: String) -> void:
	var dir := DirAccess.open(pack_dir)
	if dir == null:
		return
	for fn in dir.get_files():
		if not fn.ends_with(".idx"):
			continue
		var idx_path := pack_dir.path_join(fn)
		var pack_path := pack_dir.path_join(fn.trim_suffix(".idx") + ".pack")
		if _pack_cache.has(pack_path) or not FileAccess.file_exists(pack_path):
			continue
		var bytes := FileAccess.get_file_as_bytes(idx_path)
		if bytes.size() < 1072 or _u32_be(bytes, 0) != 0xFF744F63 or _u32_be(bytes, 4) != 2:
			continue
		var fanout := PackedInt32Array()
		fanout.resize(256)
		for i in 256:
			fanout[i] = _u32_be(bytes, 8 + i * 4)
		var count := fanout[255]
		var oids_start := 1032
		var off_start := oids_start + count * 20 + count * 4
		_pack_cache[pack_path] = {
			"fanout": fanout,
			"count": count,
			"idx_bytes": bytes,
			"oids_start": oids_start,
			"off_start": off_start,
			"pack_bytes": PackedByteArray(),
		}


func _find_in_packs(oid: String) -> int:
	return int(_find_in_packs_with_path(oid).get("offset", -1))


func _find_in_packs_with_path(oid: String) -> Dictionary:
	var pack_dir := git_dir().path_join("objects/pack")
	_ensure_pack_index_loaded(pack_dir)
	var target := hex_to_raw(oid)
	var first_byte := target[0]
	for pack_path in _pack_cache.keys():
		var info: Dictionary = _pack_cache[pack_path]
		var fanout: PackedInt32Array = info["fanout"]
		var lo := 0 if first_byte == 0 else fanout[first_byte - 1]
		var hi := fanout[first_byte] - 1
		var idx_bytes: PackedByteArray = info["idx_bytes"]
		var oids_start: int = info["oids_start"]
		while lo <= hi:
			var mid := (lo + hi) >> 1
			var p := oids_start + mid * 20
			var cmp := _cmp_raw20(idx_bytes, p, target)
			if cmp == 0:
				var off_pos: int = int(info["off_start"]) + mid * 4
				var off := _u32_be(idx_bytes, off_pos)
				return {"pack_path": pack_path, "offset": off}
			elif cmp < 0:
				lo = mid + 1
			else:
				hi = mid - 1
	return {}


static func _cmp_raw20(buf: PackedByteArray, off: int, target: PackedByteArray) -> int:
	for i in 20:
		var a := buf[off + i]
		var b := target[i]
		if a != b:
			return -1 if a < b else 1
	return 0


func _get_pack_bytes(pack_path: String) -> PackedByteArray:
	var info: Dictionary = _pack_cache.get(pack_path, {})
	var pb: PackedByteArray = info.get("pack_bytes", PackedByteArray())
	if pb.is_empty():
		pb = FileAccess.get_file_as_bytes(pack_path)
		if not info.is_empty():
			info["pack_bytes"] = pb
	return pb


func _read_pack_object_at(pack_path: String, offset: int) -> Dictionary:
	var pb := _get_pack_bytes(pack_path)
	if pb.is_empty() or offset < 12 or offset >= pb.size() - 20:
		return {"ok": false, "error": "Некорректное смещение в packfile"}
	var hdr := _read_pack_entry_header(pb, offset)
	var obj_type: int = hdr["type"]
	var exp_size: int = hdr["size"]
	var p: int = hdr["pos"]

	if obj_type >= 1 and obj_type <= 4:
		var inf := zlib_decompress_at(pb, p, exp_size)
		if not inf["ok"]:
			return inf
		return {"ok": true, "type": _type_int_to_str(obj_type), "data": inf["data"]}
	elif obj_type == OBJ_OFS_DELTA:
		var ofs_res := _read_ofs_varint(pb, p)
		p = int(ofs_res["pos"])
		var base_offset := offset - int(ofs_res["val"])
		var inf_d := zlib_decompress_at(pb, p, exp_size)
		if not inf_d["ok"]:
			return inf_d
		var base_obj := _read_pack_object_at(pack_path, base_offset)
		if not base_obj["ok"]:
			return base_obj
		return {"ok": true, "type": base_obj["type"], "data": _apply_delta(base_obj["data"] as PackedByteArray, inf_d["data"] as PackedByteArray)}
	elif obj_type == OBJ_REF_DELTA:
		var base_oid := pb.slice(p, p + 20).hex_encode()
		p += 20
		var inf_r := zlib_decompress_at(pb, p, exp_size)
		if not inf_r["ok"]:
			return inf_r
		var base_obj2 := read_object(base_oid)
		if not base_obj2["ok"]:
			return base_obj2
		return {"ok": true, "type": base_obj2["type"], "data": _apply_delta(base_obj2["data"] as PackedByteArray, inf_r["data"] as PackedByteArray)}
	return {"ok": false, "error": "Неподдерживаемый тип объекта в packfile: %d" % obj_type}


static func _type_int_to_str(t: int) -> String:
	match t:
		OBJ_COMMIT: return "commit"
		OBJ_TREE: return "tree"
		OBJ_BLOB: return "blob"
		OBJ_TAG: return "tag"
		_: return "blob"


static func _type_str_to_int(s: String) -> int:
	match s:
		"commit": return OBJ_COMMIT
		"tree": return OBJ_TREE
		"blob": return OBJ_BLOB
		"tag": return OBJ_TAG
		_: return OBJ_BLOB


static func _read_pack_entry_header(pb: PackedByteArray, pos: int) -> Dictionary:
	var c := pb[pos]
	pos += 1
	var obj_type := (c >> 4) & 7
	var size := c & 15
	var shift := 4
	while (c & 0x80) != 0:
		c = pb[pos]
		pos += 1
		size |= (c & 0x7F) << shift
		shift += 7
	return {"type": obj_type, "size": size, "pos": pos}


static func _read_ofs_varint(pb: PackedByteArray, pos: int) -> Dictionary:
	var c := pb[pos]
	pos += 1
	var val := c & 0x7F
	while (c & 0x80) != 0:
		c = pb[pos]
		pos += 1
		val = ((val + 1) << 7) | (c & 0x7F)
	return {"val": val, "pos": pos}


static func _read_delta_varint(buf: PackedByteArray, pos: int) -> Array:
	var val := 0
	var shift := 0
	while true:
		var c := buf[pos]
		pos += 1
		val |= (c & 0x7F) << shift
		if (c & 0x80) == 0:
			break
		shift += 7
	return [val, pos]


static func _apply_delta(base: PackedByteArray, delta: PackedByteArray) -> PackedByteArray:
	var p := 0
	var r1 := _read_delta_varint(delta, p)
	p = int(r1[1])
	var r2 := _read_delta_varint(delta, p)
	var out_size: int = int(r2[0])
	p = int(r2[1])

	var out := PackedByteArray()
	out.resize(out_size)
	var w := 0
	while p < delta.size():
		var cmd := delta[p]
		p += 1
		if (cmd & 0x80) != 0:
			var cp_off := 0
			var cp_size := 0
			if (cmd & 0x01) != 0: cp_off |= delta[p]; p += 1
			if (cmd & 0x02) != 0: cp_off |= delta[p] << 8; p += 1
			if (cmd & 0x04) != 0: cp_off |= delta[p] << 16; p += 1
			if (cmd & 0x08) != 0: cp_off |= delta[p] << 24; p += 1
			if (cmd & 0x10) != 0: cp_size |= delta[p]; p += 1
			if (cmd & 0x20) != 0: cp_size |= delta[p] << 8; p += 1
			if (cmd & 0x40) != 0: cp_size |= delta[p] << 16; p += 1
			if cp_size == 0:
				cp_size = 0x10000
			for i in cp_size:
				out[w + i] = base[cp_off + i]
			w += cp_size
		elif cmd > 0:
			for i in cmd:
				out[w + i] = delta[p + i]
			p += cmd
			w += cmd
	out.resize(w)
	return out


func unpack_packfile(pack_bytes: PackedByteArray) -> Dictionary:
	if pack_bytes.size() < 32:
		return {"ok": false, "error": "Пустой или битый packfile"}
	if pack_bytes.slice(0, 4).get_string_from_utf8() != "PACK":
		return {"ok": false, "error": "Нет сигнатуры PACK"}
	var version := _u32_be(pack_bytes, 4)
	if version != 2:
		return {"ok": false, "error": "Неподдерживаемая версия packfile: %d" % version}
	var expected_sha := pack_bytes.slice(pack_bytes.size() - 20)
	var calc_sha := sha1_raw(pack_bytes.slice(0, pack_bytes.size() - 20))
	if calc_sha != expected_sha:
		return {"ok": false, "error": "Контрольная сумма packfile не совпадает"}

	var count := _u32_be(pack_bytes, 8)
	var pos := 12
	var parsed_entries: Array[Dictionary] = []
	var offset_map: Dictionary = {}
	var oid_map: Dictionary = {}

	for i in count:
		var entry_offset := pos
		var hdr := _read_pack_entry_header(pack_bytes, pos)
		var t: int = hdr["type"]
		var exp_size: int = hdr["size"]
		pos = int(hdr["pos"])
		var base_offset := -1
		var base_oid := ""
		if t == OBJ_OFS_DELTA:
			var r := _read_ofs_varint(pack_bytes, pos)
			base_offset = entry_offset - int(r["val"])
			pos = int(r["pos"])
		elif t == OBJ_REF_DELTA:
			base_oid = pack_bytes.slice(pos, pos + 20).hex_encode()
			pos += 20

		var inf := zlib_decompress_at(pack_bytes, pos, exp_size)
		if not inf["ok"]:
			return {"ok": false, "error": "Ошибка zlib в pack на объекте %d: %s" % [i, str(inf.get("error", ""))]}
		var comp_end: int = int(inf["next_pos"])
		var crc := _crc32(pack_bytes.slice(entry_offset, comp_end))
		pos = comp_end

		var inf_data: PackedByteArray = inf["data"]
		var rec := {
			"offset": entry_offset,
			"type": t,
			"data": inf_data,
			"base_offset": base_offset,
			"base_oid": base_oid,
			"crc": crc,
			"oid": "",
			"resolved_type": "",
			"resolved_data": PackedByteArray(),
		}
		offset_map[entry_offset] = parsed_entries.size()
		parsed_entries.append(rec)

		if t >= 1 and t <= 4:
			var ts := _type_int_to_str(t)
			var oid := hash_object(ts, inf_data, false)
			rec["oid"] = oid
			rec["resolved_type"] = ts
			rec["resolved_data"] = inf_data
			oid_map[oid] = {"type": ts, "data": inf_data}

	var pending := true
	var guard := 0
	while pending and guard < 64:
		pending = false
		guard += 1
		var progressed := false
		for rec in parsed_entries:
			if not str(rec["oid"]).is_empty():
				continue
			pending = true
			var base_obj: Dictionary = {}
			if int(rec["type"]) == OBJ_OFS_DELTA:
				var bidx: int = int(offset_map.get(rec["base_offset"], -1))
				if bidx >= 0 and not str(parsed_entries[bidx]["oid"]).is_empty():
					base_obj = {"type": parsed_entries[bidx]["resolved_type"], "data": parsed_entries[bidx]["resolved_data"]}
			elif int(rec["type"]) == OBJ_REF_DELTA:
				var boid: String = str(rec["base_oid"])
				if oid_map.has(boid):
					base_obj = oid_map[boid]
				else:
					var ext := read_object(boid)
					if ext["ok"]:
						base_obj = {"type": ext["type"], "data": ext["data"]}
			if not base_obj.is_empty():
				var full_data := _apply_delta(base_obj["data"] as PackedByteArray, rec["data"] as PackedByteArray)
				var ts2: String = str(base_obj["type"])
				var oid2 := hash_object(ts2, full_data, false)
				rec["oid"] = oid2
				rec["resolved_type"] = ts2
				rec["resolved_data"] = full_data
				oid_map[oid2] = {"type": ts2, "data": full_data}
				progressed = true
		if pending and not progressed:
			return {"ok": false, "error": "Не удалось разрешить цепочку дельт в packfile"}

	var idx_entries: Array[Dictionary] = []
	for rec in parsed_entries:
		idx_entries.append({"oid": rec["oid"], "crc": rec["crc"], "offset": rec["offset"]})
	idx_entries.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["oid"]) < str(b["oid"]))

	var pack_sha := calc_sha.hex_encode()
	var pack_dir := git_dir().path_join("objects/pack")
	DirAccess.make_dir_recursive_absolute(pack_dir)
	var pack_file := pack_dir.path_join("pack-%s.pack" % pack_sha)
	var idx_file := pack_dir.path_join("pack-%s.idx" % pack_sha)

	var pf := FileAccess.open(pack_file, FileAccess.WRITE)
	if pf != null:
		pf.store_buffer(pack_bytes)
		pf.close()

	var idx_buf := _build_pack_idx_v2(idx_entries, calc_sha)
	var idf := FileAccess.open(idx_file, FileAccess.WRITE)
	if idf != null:
		idf.store_buffer(idx_buf)
		idf.close()

	_pack_cache.clear()
	return {"ok": true, "count": count, "pack_sha": pack_sha}


func _build_pack_idx_v2(sorted_entries: Array[Dictionary], pack_sha_raw: PackedByteArray) -> PackedByteArray:
	var n := sorted_entries.size()
	var total := 8 + 1024 + n * 20 + n * 4 + n * 4 + 20 + 20
	var out := PackedByteArray()
	out.resize(total)
	_w32_be(out, 0, 0xFF744F63)
	_w32_be(out, 4, 2)

	var fanout := PackedInt32Array()
	fanout.resize(256)
	for e in sorted_entries:
		var fb := ("0x" + str(e["oid"]).substr(0, 2)).hex_to_int()
		fanout[fb] += 1
	var running := 0
	for i in 256:
		running += fanout[i]
		_w32_be(out, 8 + i * 4, running)

	var oid_base := 1032
	var crc_base := oid_base + n * 20
	var off_base := crc_base + n * 4
	for i in n:
		var e: Dictionary = sorted_entries[i]
		var raw_oid := hex_to_raw(str(e["oid"]))
		for j in 20:
			out[oid_base + i * 20 + j] = raw_oid[j]
		_w32_be(out, crc_base + i * 4, int(e["crc"]))
		_w32_be(out, off_base + i * 4, int(e["offset"]))

	var psha_pos := off_base + n * 4
	for j in 20:
		out[psha_pos + j] = pack_sha_raw[j]
	var idx_sha := sha1_raw(out.slice(0, total - 20))
	var isha_pos := psha_pos + 20
	for j in 20:
		out[isha_pos + j] = idx_sha[j]
	return out


func build_packfile(object_oids: PackedStringArray) -> PackedByteArray:
	var uniq: Dictionary = {}
	var ordered: Array[String] = []
	for oid in object_oids:
		if oid.length() == 40 and oid != ZERO_OID and not uniq.has(oid):
			uniq[oid] = true
			ordered.append(oid)

	var out := PackedByteArray()
	out.resize(12)
	out[0] = 80; out[1] = 65; out[2] = 67; out[3] = 75
	_w32_be(out, 4, 2)
	_w32_be(out, 8, ordered.size())

	for oid in ordered:
		var obj := read_object(oid)
		if not obj["ok"]:
			continue
		var data: PackedByteArray = obj["data"]
		var t_int := _type_str_to_int(str(obj["type"]))
		var size := data.size()
		var first := (t_int << 4) | (size & 0x0F)
		size >>= 4
		if size > 0:
			first |= 0x80
		out.append(first)
		while size > 0:
			var b := size & 0x7F
			size >>= 7
			if size > 0:
				b |= 0x80
			out.append(b)
		out.append_array(zlib_compress(data))

	var tail := sha1_raw(out)
	out.append_array(tail)
	return out


# ==============================================================================
# ДЕРЕВЬЯ, КОММИТЫ, ТЕГИ, ССЫЛКИ (REFS), HEAD
# ==============================================================================

func parse_tree(data: PackedByteArray) -> Array[Dictionary]:
	var res: Array[Dictionary] = []
	var p := 0
	while p < data.size():
		var sp := data.find(32, p)
		var mode := data.slice(p, sp).get_string_from_utf8()
		var nul := data.find(0, sp + 1)
		var entry_name := data.slice(sp + 1, nul).get_string_from_utf8()
		var oid := data.slice(nul + 1, nul + 21).hex_encode()
		res.append({"mode": mode, "name": entry_name, "oid": oid, "is_dir": mode == "40000" or mode == "040000"})
		p = nul + 21
	return res


func read_tree_flat(tree_oid: String, prefix: String = "", out: Dictionary = {}) -> Dictionary:
	if tree_oid.is_empty() or tree_oid == ZERO_OID:
		return out
	var obj := read_object(tree_oid)
	if not obj["ok"] or str(obj["type"]) != "tree":
		return out
	for e in parse_tree(obj["data"] as PackedByteArray):
		var ename: String = str(e["name"])
		var rel: String = ename if prefix.is_empty() else prefix.path_join(ename)
		if bool(e["is_dir"]):
			read_tree_flat(str(e["oid"]), rel, out)
		else:
			out[rel] = {"oid": str(e["oid"]), "mode": "100755" if str(e["mode"]) == "100755" else "100644"}
	return out


func build_tree_from_flat(flat: Dictionary) -> String:
	var root_node := {}
	for path in flat.keys():
		var parts := str(path).split("/")
		var cur: Dictionary = root_node
		for i in parts.size() - 1:
			var part := parts[i]
			if not cur.has(part):
				cur[part] = {}
			cur = cur[part] as Dictionary
		cur[parts[parts.size() - 1]] = flat[path]
	return _write_tree_node(root_node)


func _write_tree_node(node: Dictionary) -> String:
	var items: Array[Dictionary] = []
	for entry_name in node.keys():
		var val: Variant = node[entry_name]
		var ename := str(entry_name)
		if typeof(val) == TYPE_DICTIONARY and not (val as Dictionary).has("oid"):
			var sub_oid := _write_tree_node(val as Dictionary)
			items.append({"sort_key": ename + "/", "mode": "40000", "name": ename, "oid": sub_oid})
		else:
			var vd: Dictionary = val as Dictionary
			var mode_str := str(vd.get("mode", "100644"))
			if mode_str == "100644" or mode_str == "0100644":
				mode_str = "100644"
			else:
				mode_str = "100755"
			items.append({"sort_key": ename, "mode": mode_str, "name": ename, "oid": str(vd["oid"])})
	items.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["sort_key"]) < str(b["sort_key"]))

	var buf := PackedByteArray()
	for it in items:
		buf.append_array(("%s %s" % [str(it["mode"]), str(it["name"])]).to_utf8_buffer())
		buf.append(0)
		buf.append_array(hex_to_raw(str(it["oid"])))
	return hash_object("tree", buf, true)


func parse_commit(data: PackedByteArray) -> Dictionary:
	var text := data.get_string_from_utf8()
	var split := text.find("\n\n")
	var hdr := text if split < 0 else text.substr(0, split)
	var msg := "" if split < 0 else text.substr(split + 2).strip_edges()
	var info := {
		"tree": "",
		"parents": PackedStringArray(),
		"author_name": "",
		"author_email": "",
		"author_time": 0,
		"message": msg,
	}
	for line in hdr.split("\n"):
		if line.begins_with("tree "):
			info["tree"] = line.substr(5).strip_edges()
		elif line.begins_with("parent "):
			var p: PackedStringArray = info["parents"]
			p.append(line.substr(7).strip_edges())
			info["parents"] = p
		elif line.begins_with("author "):
			var parsed := _parse_ident(line.substr(7))
			info["author_name"] = parsed["name"]
			info["author_email"] = parsed["email"]
			info["author_time"] = parsed["time"]
	return info


static func _parse_ident(s: String) -> Dictionary:
	var lt := s.find("<")
	var gt := s.find(">")
	if lt < 0 or gt < lt:
		return {"name": s.strip_edges(), "email": "", "time": 0}
	var nm := s.substr(0, lt).strip_edges()
	var em := s.substr(lt + 1, gt - lt - 1).strip_edges()
	var rest := s.substr(gt + 1).strip_edges().split(" ")
	var ts := int(rest[0]) if rest.size() > 0 else 0
	return {"name": nm, "email": em, "time": ts}


func get_head_state() -> Dictionary:
	var head_path := git_dir().path_join("HEAD")
	if not FileAccess.file_exists(head_path):
		return {"detached": false, "branch": "main", "ref": "refs/heads/main", "oid": ""}
	var raw := FileAccess.get_file_as_string(head_path).strip_edges()
	if raw.begins_with("ref: "):
		var ref := raw.substr(5).strip_edges()
		var br := ref.trim_prefix("refs/heads/")
		return {"detached": false, "branch": br, "ref": ref, "oid": resolve_ref(ref)}
	return {"detached": true, "branch": "", "ref": "", "oid": raw}


func resolve_ref(ref_name: String) -> String:
	var rf := git_dir().path_join(ref_name)
	if FileAccess.file_exists(rf):
		return FileAccess.get_file_as_string(rf).strip_edges()
	var packed := git_dir().path_join("packed-refs")
	if FileAccess.file_exists(packed):
		for line in FileAccess.get_file_as_string(packed).split("\n"):
			var l := line.strip_edges()
			if l.is_empty() or l.begins_with("#") or l.begins_with("^"):
				continue
			var sp := l.split(" ")
			if sp.size() >= 2 and sp[1] == ref_name:
				return sp[0]
	return ""


func update_ref(ref_name: String, oid: String) -> Error:
	var rf := git_dir().path_join(ref_name)
	DirAccess.make_dir_recursive_absolute(rf.get_base_dir())
	return _write_text(rf, oid + "\n")


func delete_ref(ref_name: String) -> void:
	var rf := git_dir().path_join(ref_name)
	if FileAccess.file_exists(rf):
		DirAccess.remove_absolute(rf)


func list_branches() -> Dictionary:
	var hs := get_head_state()
	var local_list: Array[Dictionary] = []
	var remote_list: Array[Dictionary] = []
	var seen: Dictionary = {}

	_walk_refs_dir(git_dir().path_join("refs/heads"), "refs/heads/", local_list, seen)
	_walk_refs_dir(git_dir().path_join("refs/remotes"), "refs/remotes/", remote_list, seen)

	var packed := git_dir().path_join("packed-refs")
	if FileAccess.file_exists(packed):
		for line in FileAccess.get_file_as_string(packed).split("\n"):
			var l := line.strip_edges()
			if l.is_empty() or l.begins_with("#") or l.begins_with("^"):
				continue
			var sp := l.split(" ")
			if sp.size() < 2 or seen.has(sp[1]):
				continue
			seen[sp[1]] = true
			if sp[1].begins_with("refs/heads/"):
				local_list.append({"name": sp[1].trim_prefix("refs/heads/"), "ref": sp[1], "oid": sp[0]})
			elif sp[1].begins_with("refs/remotes/"):
				remote_list.append({"name": sp[1].trim_prefix("refs/remotes/"), "ref": sp[1], "oid": sp[0]})

	return {"current": hs["branch"], "detached": hs["detached"], "head_oid": hs["oid"], "local": local_list, "remote": remote_list}


func _walk_refs_dir(dir_path: String, prefix: String, out: Array[Dictionary], seen: Dictionary) -> void:
	var d := DirAccess.open(dir_path)
	if d == null:
		return
	for fn in d.get_files():
		var ref := prefix + fn
		var oid := FileAccess.get_file_as_string(dir_path.path_join(fn)).strip_edges()
		seen[ref] = true
		out.append({"name": ref.trim_prefix("refs/heads/").trim_prefix("refs/remotes/"), "ref": ref, "oid": oid})
	for sub in d.get_directories():
		_walk_refs_dir(dir_path.path_join(sub), prefix + sub + "/", out, seen)


# ==============================================================================
# БИНАРНЫЙ .git/index (v2/v3) С КЭШЕМ MTIME + SIZE
# ==============================================================================

func read_index() -> Dictionary:
	var idx_path := git_dir().path_join("index")
	var entries := {}
	if not FileAccess.file_exists(idx_path):
		return entries
	var b := FileAccess.get_file_as_bytes(idx_path)
	if b.size() < 32 or b.slice(0, 4).get_string_from_utf8() != "DIRC":
		return entries
	var ver := _u32_be(b, 4)
	var count := _u32_be(b, 8)
	var p := 12
	for _i in count:
		if p + 62 > b.size():
			break
		var entry_start := p
		var mtime_s := _u32_be(b, p + 8)
		var mtime_ns := _u32_be(b, p + 12)
		var mode := _u32_be(b, p + 24)
		var fsize := _u32_be(b, p + 36)
		var oid := b.slice(p + 40, p + 60).hex_encode()
		var flags := _u16_be(b, p + 60)
		var stage := (flags >> 12) & 3
		p += 62
		if ver >= 3 and (flags & 0x4000) != 0:
			p += 2
		var nul := b.find(0, p)
		if nul < 0:
			break
		var path := b.slice(p, nul).get_string_from_utf8()
		var pad_len := 8 - ((nul - entry_start) % 8)
		p = nul + pad_len
		var key := "%s#%d" % [path, stage] if stage > 0 else path
		entries[key] = {
			"path": path,
			"mtime_s": mtime_s,
			"mtime_ns": mtime_ns,
			"mode": "100755" if (mode & PERM_EXEC_MASK) != 0 else "100644",
			"size": fsize,
			"oid": oid,
			"stage": stage,
		}
	return entries


func write_index(entries: Dictionary) -> Error:
	var list: Array[Dictionary] = []
	for k in entries.keys():
		list.append(entries[k] as Dictionary)
	list.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		if str(a["path"]) == str(b["path"]):
			return int(a.get("stage", 0)) < int(b.get("stage", 0))
		return str(a["path"]) < str(b["path"])
	)

	var out := PackedByteArray()
	out.resize(12)
	out[0] = 68; out[1] = 73; out[2] = 82; out[3] = 67
	_w32_be(out, 4, 2)
	_w32_be(out, 8, list.size())

	for e in list:
		var path_bytes: PackedByteArray = str(e["path"]).to_utf8_buffer()
		var base_len := 62 + path_bytes.size()
		var pad := 8 - (base_len % 8)
		var entry := PackedByteArray()
		entry.resize(base_len + pad)
		var mtime_s := int(e.get("mtime_s", 0))
		_w32_be(entry, 0, mtime_s)
		_w32_be(entry, 8, mtime_s)
		_w32_be(entry, 12, int(e.get("mtime_ns", 0)))
		var mode_int := MODE_EXEC_INT if str(e.get("mode", "100644")) == "100755" else MODE_FILE_INT
		_w32_be(entry, 24, mode_int)
		_w32_be(entry, 36, int(e.get("size", 0)))
		var oid_raw := hex_to_raw(str(e["oid"]))
		for j in 20:
			entry[40 + j] = oid_raw[j]
		var name_len := mini(path_bytes.size(), 0x0FFF)
		var stage := int(e.get("stage", 0)) & 3
		_w16_be(entry, 60, (stage << 12) | name_len)
		for j in path_bytes.size():
			entry[62 + j] = path_bytes[j]
		out.append_array(entry)

	out.append_array(sha1_raw(out))
	var f := FileAccess.open(git_dir().path_join("index"), FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_buffer(out)
	f.close()
	return OK


# ==============================================================================
# .gitignore И СКАНИРОВАНИЕ РАБОЧЕГО КАТАЛОГА
# ==============================================================================

func _load_gitignore_rules() -> Array[Dictionary]:
	var rules: Array[Dictionary] = []
	var gi := repo_root.path_join(".gitignore")
	if not FileAccess.file_exists(gi):
		return rules
	for raw in FileAccess.get_file_as_string(gi).split("\n"):
		var line := raw.strip_edges()
		if line.is_empty() or line.begins_with("#"):
			continue
		var neg := line.begins_with("!")
		if neg:
			line = line.substr(1)
		var dir_only := line.ends_with("/")
		if dir_only:
			line = line.trim_suffix("/")
		var anchored := line.begins_with("/")
		if anchored:
			line = line.substr(1)
		if line.is_empty():
			continue
		rules.append({
			"pattern": line,
			"neg": neg,
			"dir_only": dir_only,
			"anchored": anchored or line.contains("/"),
		})
	return rules


static func _is_ignored(rel: String, is_dir: bool, rules: Array[Dictionary]) -> bool:
	if rel == ".git" or rel.begins_with(".git/") or rel == ".godot" or rel.begins_with(".godot/"):
		return true
	var ignored := false
	var base := rel.get_file()
	for r in rules:
		if bool(r["dir_only"]) and not is_dir:
			continue
		var pat: String = str(r["pattern"])
		var matched := false
		if bool(r["anchored"]):
			matched = rel.match(pat) or (is_dir and (rel + "/").match(pat + "/"))
		else:
			matched = base.match(pat) or rel.match("*/" + pat)
		if matched:
			ignored = not bool(r["neg"])
	return ignored


func scan_working_files() -> Array[String]:
	var rules := _load_gitignore_rules()
	var out: Array[String] = []
	_scan_dir_rec("", rules, out)
	out.sort()
	return out


func _scan_dir_rec(rel_dir: String, rules: Array[Dictionary], out: Array[String]) -> void:
	var full := repo_root if rel_dir.is_empty() else repo_root.path_join(rel_dir)
	var d := DirAccess.open(full)
	if d == null:
		return
	for fn in d.get_files():
		var rel := fn if rel_dir.is_empty() else rel_dir.path_join(fn)
		if not _is_ignored(rel, false, rules):
			out.append(rel)
	for sub in d.get_directories():
		if sub == "." or sub == "..":
			continue
		var rel_sub := sub if rel_dir.is_empty() else rel_dir.path_join(sub)
		if not _is_ignored(rel_sub, true, rules):
			_scan_dir_rec(rel_sub, rules, out)


func _file_blob_oid(rel: String, write_obj: bool = false) -> Dictionary:
	var full := repo_root.path_join(rel)
	var data := FileAccess.get_file_as_bytes(full)
	var oid := hash_object("blob", data, write_obj)
	var mtime := FileAccess.get_modified_time(full)
	var mode := "100644"
	if OS.get_name() != "Windows":
		var perm := FileAccess.get_unix_permissions(full)
		if (perm & PERM_OWNER_X) != 0:
			mode = "100755"
	return {"oid": oid, "size": data.size(), "mtime": mtime, "mode": mode}


# ==============================================================================
# СТАТУС, STAGE, UNSTAGE, DISCARD, COMMIT
# ==============================================================================

func get_status(large_limit_mb: int = 45) -> Dictionary:
	var hs := get_head_state()
	var head_tree := _read_commit_tree(str(hs["oid"]))

	var idx := read_index()
	var staged: Array[Dictionary] = []
	var unstaged: Array[Dictionary] = []
	var untracked: Array[Dictionary] = []
	var conflicted: Array[Dictionary] = []
	var oversized: Array[Dictionary] = []
	var max_bytes := large_limit_mb * 1048576

	var conflict_paths := {}
	for key in idx.keys():
		var e: Dictionary = idx[key]
		if int(e.get("stage", 0)) > 0:
			var cp: String = str(e["path"])
			if not conflict_paths.has(cp):
				conflict_paths[cp] = true
				conflicted.append({"path": cp, "status": "U"})

	for path in idx.keys():
		var e: Dictionary = idx[path]
		if int(e.get("stage", 0)) > 0:
			continue
		if not head_tree.has(path):
			staged.append({"path": path, "status": "A"})
		else:
			var hte: Dictionary = head_tree[path]
			if str(hte["oid"]) != str(e["oid"]):
				staged.append({"path": path, "status": "M"})
	for path in head_tree.keys():
		if not idx.has(path) and not conflict_paths.has(path):
			staged.append({"path": path, "status": "D"})

	var work_files := scan_working_files()
	var work_set := {}
	for rel in work_files:
		work_set[rel] = true
		var full := repo_root.path_join(rel)
		var fsize := FileAccess.get_size(full)
		if fsize > max_bytes:
			oversized.append({"path": rel, "size": fsize})
		if conflict_paths.has(rel):
			continue
		if not idx.has(rel):
			untracked.append({"path": rel, "status": "?", "size": fsize})
		else:
			var e: Dictionary = idx[rel]
			var mtime := FileAccess.get_modified_time(full)
			if fsize != int(e["size"]) or mtime != int(e["mtime_s"]):
				var info := _file_blob_oid(rel, false)
				if str(info["oid"]) != str(e["oid"]):
					unstaged.append({"path": rel, "status": "M", "size": fsize})

	for path in idx.keys():
		var e: Dictionary = idx[path]
		if int(e.get("stage", 0)) > 0 or conflict_paths.has(path):
			continue
		if not work_set.has(path):
			unstaged.append({"path": path, "status": "D", "size": 0})

	staged.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["path"]) < str(b["path"]))
	unstaged.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["path"]) < str(b["path"]))
	untracked.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["path"]) < str(b["path"]))

	return {
		"branch": hs["branch"],
		"detached": hs["detached"],
		"head_oid": hs["oid"],
		"staged": staged,
		"unstaged": unstaged,
		"untracked": untracked,
		"conflicted": conflicted,
		"oversized": oversized,
		"clean": staged.is_empty() and unstaged.is_empty() and untracked.is_empty() and conflicted.is_empty(),
	}


func stage_files(paths: PackedStringArray) -> Error:
	var idx := read_index()
	for rel in paths:
		for st in [1, 2, 3]:
			idx.erase("%s#%d" % [rel, st])
		var full := repo_root.path_join(rel)
		if FileAccess.file_exists(full):
			var info := _file_blob_oid(rel, true)
			idx[rel] = {
				"path": rel,
				"mtime_s": info["mtime"],
				"mtime_ns": 0,
				"mode": info["mode"],
				"size": info["size"],
				"oid": info["oid"],
				"stage": 0,
			}
		else:
			idx.erase(rel)
	return write_index(idx)


func stage_all(large_limit_mb: int = 45, include_oversized: bool = false) -> Dictionary:
	var st := get_status(large_limit_mb)
	var to_stage := PackedStringArray()
	var skipped := PackedStringArray()
	var max_bytes := large_limit_mb * 1048576
	var unstaged_arr: Array = st["unstaged"]
	var untracked_arr: Array = st["untracked"]
	for item in unstaged_arr:
		var d: Dictionary = item
		if not include_oversized and int(d.get("size", 0)) > max_bytes:
			skipped.append(str(d["path"]))
		else:
			to_stage.append(str(d["path"]))
	for item in untracked_arr:
		var d2: Dictionary = item
		if not include_oversized and int(d2.get("size", 0)) > max_bytes:
			skipped.append(str(d2["path"]))
		else:
			to_stage.append(str(d2["path"]))
	if not to_stage.is_empty():
		stage_files(to_stage)
	return {"ok": true, "staged_count": to_stage.size(), "skipped": skipped}


func unstage_files(paths: PackedStringArray) -> Error:
	var hs := get_head_state()
	var head_tree := _read_commit_tree(str(hs["oid"]))

	var idx := read_index()
	for rel in paths:
		if head_tree.has(rel):
			var ht: Dictionary = head_tree[rel]
			var full := repo_root.path_join(rel)
			idx[rel] = {
				"path": rel,
				"mtime_s": FileAccess.get_modified_time(full) if FileAccess.file_exists(full) else 0,
				"mtime_ns": 0,
				"mode": ht["mode"],
				"size": FileAccess.get_size(full) if FileAccess.file_exists(full) else 0,
				"oid": ht["oid"],
				"stage": 0,
			}
		else:
			idx.erase(rel)
	return write_index(idx)


func discard_files(paths: PackedStringArray) -> Dictionary:
	var idx := read_index()
	for rel in paths:
		var full := repo_root.path_join(rel)
		if idx.has(rel):
			var e: Dictionary = idx[rel]
			var obj := read_object(str(e["oid"]))
			if not obj["ok"]:
				return obj
			DirAccess.make_dir_recursive_absolute(full.get_base_dir())
			var f := FileAccess.open(full, FileAccess.WRITE)
			if f != null:
				f.store_buffer(obj["data"] as PackedByteArray)
				f.close()
			e["mtime_s"] = FileAccess.get_modified_time(full)
			e["size"] = FileAccess.get_size(full)
		else:
			if FileAccess.file_exists(full):
				DirAccess.remove_absolute(full)
	write_index(idx)
	return {"ok": true}


func commit(message: String, author_name: String, author_email: String, extra_parents: PackedStringArray = PackedStringArray()) -> Dictionary:
	var clean_msg := message.strip_edges()
	if clean_msg.is_empty():
		return {"ok": false, "error": "Сообщение коммита не может быть пустым"}
	var idx := read_index()
	for k in idx.keys():
		var e: Dictionary = idx[k]
		if int(e.get("stage", 0)) > 0:
			return {"ok": false, "error": "Сначала разрешите все конфликты слияния"}

	var flat: Dictionary = {}
	for path in idx.keys():
		var e2: Dictionary = idx[path]
		flat[path] = {"oid": e2["oid"], "mode": e2["mode"]}

	var tree_oid := build_tree_from_flat(flat)
	var hs := get_head_state()
	var parents := PackedStringArray()
	var head_oid := str(hs["oid"])
	if not head_oid.is_empty():
		parents.append(head_oid)
	for ep in extra_parents:
		if not ep.is_empty() and not parents.has(ep):
			parents.append(ep)

	if parents.size() == 1:
		var prev := read_object(parents[0])
		if prev["ok"] and str(parse_commit(prev["data"] as PackedByteArray)["tree"]) == tree_oid:
			return {"ok": false, "error": "Нет индексированных изменений для коммита"}

	var ts := int(Time.get_unix_time_from_system())
	var tz_min := int(Time.get_time_zone_from_system().get("bias", 0))
	var sign := "+" if tz_min >= 0 else "-"
	var az := absi(tz_min)
	var tz_str := "%s%02d%02d" % [sign, int(az / 60.0), az % 60]

	var lines: PackedStringArray = ["tree " + tree_oid]
	for p in parents:
		lines.append("parent " + p)
	lines.append("author %s <%s> %d %s" % [author_name, author_email, ts, tz_str])
	lines.append("committer %s <%s> %d %s" % [author_name, author_email, ts, tz_str])
	lines.append("")
	lines.append(clean_msg)

	var commit_oid := hash_object("commit", ("\n".join(lines) + "\n").to_utf8_buffer(), true)
	if bool(hs["detached"]):
		_write_text(git_dir().path_join("HEAD"), commit_oid + "\n")
	else:
		update_ref(str(hs["ref"]), commit_oid)
	return {"ok": true, "oid": commit_oid, "tree": tree_oid}


# ==============================================================================
# ИСТОРИЯ КОММИТОВ, ВЕТКИ, ТЕГИ, CHECKOUT
# ==============================================================================

func get_log(start_oid: String = "", max_count: int = 80) -> Array[Dictionary]:
	var tip := start_oid if not start_oid.is_empty() else str(get_head_state()["oid"])
	var res: Array[Dictionary] = []
	if tip.is_empty():
		return res
	var queue: Array[String] = [tip]
	var visited: Dictionary = {}
	var heap: Array[Dictionary] = []
	while not queue.is_empty() and heap.size() < max_count * 2:
		var oid: String = queue.pop_front()
		if visited.has(oid) or oid == ZERO_OID:
			continue
		visited[oid] = true
		var obj := read_object(oid)
		if not obj["ok"] or str(obj["type"]) != "commit":
			continue
		var c := parse_commit(obj["data"] as PackedByteArray)
		c["oid"] = oid
		heap.append(c)
		var ps: PackedStringArray = c["parents"]
		for p in ps:
			if not visited.has(p):
				queue.append(p)
	heap.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a["author_time"]) > int(b["author_time"]))
	if heap.size() > max_count:
		heap.resize(max_count)
	return heap


func create_branch(branch_name: String, from_oid: String = "") -> Dictionary:
	var oid := from_oid if not from_oid.is_empty() else str(get_head_state()["oid"])
	if oid.is_empty():
		return {"ok": false, "error": "Нет базового коммита (сначала сделайте первый коммит)"}
	var ref := "refs/heads/" + branch_name
	if not resolve_ref(ref).is_empty():
		return {"ok": false, "error": "Ветка '%s' уже существует" % branch_name}
	update_ref(ref, oid)
	return {"ok": true, "ref": ref, "oid": oid}


func delete_branch(branch_name: String) -> Dictionary:
	var hs := get_head_state()
	if not bool(hs["detached"]) and str(hs["branch"]) == branch_name:
		return {"ok": false, "error": "Нельзя удалить текущую активную ветку"}
	delete_ref("refs/heads/" + branch_name)
	return {"ok": true}


func create_tag(tag_name: String, target_oid: String = "") -> Dictionary:
	var oid := target_oid if not target_oid.is_empty() else str(get_head_state()["oid"])
	if oid.is_empty():
		return {"ok": false, "error": "Нет коммита для тега"}
	update_ref("refs/tags/" + tag_name, oid)
	return {"ok": true}


func list_tags() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var seen := {}
	_walk_refs_dir(git_dir().path_join("refs/tags"), "refs/tags/", out, seen)
	return out


func checkout_branch(branch_name: String, create_from_remote: bool = false) -> Dictionary:
	var target_ref := "refs/heads/" + branch_name
	var target_oid := resolve_ref(target_ref)
	if target_oid.is_empty() and create_from_remote:
		target_oid = resolve_ref("refs/remotes/origin/" + branch_name)
		if not target_oid.is_empty():
			update_ref(target_ref, target_oid)
	if target_oid.is_empty():
		return {"ok": false, "error": "Ветка '%s' не найдена" % branch_name}
	var res := checkout_oid(target_oid, false)
	if res["ok"]:
		_write_text(git_dir().path_join("HEAD"), "ref: %s\n" % target_ref)
	return res


func checkout_oid(target_oid: String, detach_head: bool = true) -> Dictionary:
	var st := get_status(95)
	if not (st["unstaged"] as Array).is_empty() or not (st["staged"] as Array).is_empty() or not (st["conflicted"] as Array).is_empty():
		return {"ok": false, "error": "Есть несохранённые изменения. Закоммитьте или отмените их перед переключением"}
	var cobj := read_object(target_oid)
	if not cobj["ok"] or str(cobj["type"]) != "commit":
		return {"ok": false, "error": "Целевой коммит недоступен локально"}
	var target_tree := read_tree_flat(str(parse_commit(cobj["data"] as PackedByteArray)["tree"]))

	var cur_idx := read_index()
	for old_path in cur_idx.keys():
		if not target_tree.has(old_path):
			var fp := repo_root.path_join(str(old_path))
			if FileAccess.file_exists(fp):
				DirAccess.remove_absolute(fp)

	var new_idx := {}
	for path in target_tree.keys():
		var meta: Dictionary = target_tree[path]
		var bobj := read_object(str(meta["oid"]))
		if not bobj["ok"]:
			return bobj
		var fp := repo_root.path_join(str(path))
		DirAccess.make_dir_recursive_absolute(fp.get_base_dir())
		var f := FileAccess.open(fp, FileAccess.WRITE)
		if f != null:
			f.store_buffer(bobj["data"] as PackedByteArray)
			f.close()
		if str(meta["mode"]) == "100755" and OS.get_name() != "Windows":
			FileAccess.set_unix_permissions(fp, CHMOD_755)
		new_idx[path] = {
			"path": path,
			"mtime_s": FileAccess.get_modified_time(fp),
			"mtime_ns": 0,
			"mode": meta["mode"],
			"size": FileAccess.get_size(fp),
			"oid": meta["oid"],
			"stage": 0,
		}
	write_index(new_idx)
	if detach_head:
		_write_text(git_dir().path_join("HEAD"), target_oid + "\n")
	return {"ok": true, "oid": target_oid}


func build_index_from_working_tree_matching_oid(commit_oid: String) -> void:
	var target_tree := _read_commit_tree(commit_oid)
	var idx := {}
	for path in target_tree.keys():
		var meta: Dictionary = target_tree[path]
		var full := repo_root.path_join(str(path))
		if FileAccess.file_exists(full):
			idx[path] = {
				"path": path,
				"mtime_s": FileAccess.get_modified_time(full),
				"mtime_ns": 0,
				"mode": meta["mode"],
				"size": FileAccess.get_size(full),
				"oid": meta["oid"],
				"stage": 0,
			}
		else:
			idx[path] = {
				"path": path,
				"mtime_s": 0,
				"mtime_ns": 0,
				"mode": meta["mode"],
				"size": 0,
				"oid": meta["oid"],
				"stage": 0,
			}
	write_index(idx)


# ==============================================================================
# 3-СТОРОННИЙ MERGE, КОНФЛИКТЫ И AHEAD/BEHIND
# ==============================================================================

func find_lca(oid_a: String, oid_b: String) -> String:
	if oid_a.is_empty() or oid_b.is_empty():
		return ""
	var anc_a := {}
	var q: Array[String] = [oid_a]
	var guard := 0
	while not q.is_empty() and guard < 4000:
		guard += 1
		var cur: String = q.pop_front()
		if anc_a.has(cur):
			continue
		anc_a[cur] = true
		var o := read_object(cur)
		if o["ok"] and str(o["type"]) == "commit":
			var ps: PackedStringArray = parse_commit(o["data"] as PackedByteArray)["parents"]
			for p in ps:
				q.append(p)
	var q2: Array[String] = [oid_b]
	var vis := {}
	guard = 0
	while not q2.is_empty() and guard < 4000:
		guard += 1
		var cur2: String = q2.pop_front()
		if anc_a.has(cur2):
			return cur2
		if vis.has(cur2):
			continue
		vis[cur2] = true
		var o2 := read_object(cur2)
		if o2["ok"] and str(o2["type"]) == "commit":
			var ps2: PackedStringArray = parse_commit(o2["data"] as PackedByteArray)["parents"]
			for p in ps2:
				q2.append(p)
	return ""


func get_ahead_behind(local_oid: String, remote_oid: String) -> Dictionary:
	if local_oid.is_empty() or remote_oid.is_empty() or local_oid == remote_oid:
		return {"ahead": 0, "behind": 0}
	var lca := find_lca(local_oid, remote_oid)
	var ahead := _count_commits_until(local_oid, lca)
	var behind := _count_commits_until(remote_oid, lca)
	return {"ahead": ahead, "behind": behind}


func _count_commits_until(start_oid: String, stop_oid: String) -> int:
	if start_oid.is_empty() or start_oid == stop_oid:
		return 0
	var vis := {}
	var q: Array[String] = [start_oid]
	var count := 0
	while not q.is_empty() and count < 500:
		var cur: String = q.pop_front()
		if cur == stop_oid or vis.has(cur):
			continue
		vis[cur] = true
		var obj := read_object(cur)
		if not obj["ok"] or str(obj["type"]) != "commit":
			continue
		count += 1
		var ps: PackedStringArray = parse_commit(obj["data"] as PackedByteArray)["parents"]
		for p in ps:
			if p != stop_oid:
				q.append(p)
	return count


func merge_commit_oid(theirs_oid: String, author_name: String, author_email: String, theirs_label: String = "remote") -> Dictionary:
	var hs := get_head_state()
	var ours_oid := str(hs["oid"])
	if ours_oid.is_empty():
		var co := checkout_oid(theirs_oid, false)
		if co["ok"] and not bool(hs["detached"]):
			update_ref(str(hs["ref"]), theirs_oid)
		return {"ok": co["ok"], "kind": "fast_forward", "conflicts": []}
	if ours_oid == theirs_oid:
		return {"ok": true, "kind": "up_to_date", "conflicts": []}

	var base_oid := find_lca(ours_oid, theirs_oid)
	if base_oid == theirs_oid:
		return {"ok": true, "kind": "up_to_date", "conflicts": []}
	if base_oid == ours_oid:
		var ff := checkout_oid(theirs_oid, false)
		if not ff["ok"]:
			return ff
		if not bool(hs["detached"]):
			update_ref(str(hs["ref"]), theirs_oid)
		return {"ok": true, "kind": "fast_forward", "conflicts": []}

	var base_tree := _read_commit_tree(base_oid)
	var ours_tree := _read_commit_tree(ours_oid)
	var theirs_tree := _read_commit_tree(theirs_oid)

	var all_paths := {}
	for p in base_tree.keys(): all_paths[p] = true
	for p in ours_tree.keys(): all_paths[p] = true
	for p in theirs_tree.keys(): all_paths[p] = true

	var new_idx := {}
	var conflicts: Array[String] = []

	for path_k in all_paths.keys():
		var path := str(path_k)
		var b: Dictionary = base_tree.get(path, {})
		var o: Dictionary = ours_tree.get(path, {})
		var t: Dictionary = theirs_tree.get(path, {})
		var bo := str(b.get("oid", ""))
		var oo := str(o.get("oid", ""))
		var to := str(t.get("oid", ""))

		if oo == to:
			if not oo.is_empty():
				_write_merged_file(path, oo, str(o["mode"]), new_idx)
			else:
				_remove_working_file(path)
		elif oo == bo:
			if not to.is_empty():
				_write_merged_file(path, to, str(t["mode"]), new_idx)
			else:
				_remove_working_file(path)
		elif to == bo:
			if not oo.is_empty():
				_write_merged_file(path, oo, str(o["mode"]), new_idx)
			else:
				_remove_working_file(path)
		else:
			var o_bytes := _read_blob_bytes(oo)
			var t_bytes := _read_blob_bytes(to)
			var b_bytes := _read_blob_bytes(bo)
			var merged := _three_way_text_merge(b_bytes, o_bytes, t_bytes, theirs_label)
			var m_bytes: PackedByteArray = merged["bytes"]
			var fp := repo_root.path_join(path)
			DirAccess.make_dir_recursive_absolute(fp.get_base_dir())
			var fw := FileAccess.open(fp, FileAccess.WRITE)
			if fw != null:
				fw.store_buffer(m_bytes)
				fw.close()
			if bool(merged["clean"]):
				var m_oid := hash_object("blob", m_bytes, true)
				new_idx[path] = {"path": path, "mtime_s": FileAccess.get_modified_time(fp), "mtime_ns": 0, "mode": str(o.get("mode", t.get("mode", "100644"))), "size": m_bytes.size(), "oid": m_oid, "stage": 0}
			else:
				conflicts.append(path)
				if not bo.is_empty():
					new_idx[path + "#1"] = {"path": path, "mtime_s": 0, "mtime_ns": 0, "mode": str(b["mode"]), "size": b_bytes.size(), "oid": bo, "stage": 1}
				if not oo.is_empty():
					new_idx[path + "#2"] = {"path": path, "mtime_s": 0, "mtime_ns": 0, "mode": str(o["mode"]), "size": o_bytes.size(), "oid": oo, "stage": 2}
				if not to.is_empty():
					new_idx[path + "#3"] = {"path": path, "mtime_s": 0, "mtime_ns": 0, "mode": str(t["mode"]), "size": t_bytes.size(), "oid": to, "stage": 3}

	write_index(new_idx)
	if not conflicts.is_empty():
		_write_text(git_dir().path_join("MERGE_HEAD"), theirs_oid + "\n")
		return {"ok": false, "kind": "conflict", "conflicts": conflicts, "error": "Конфликт слияния в файлах: %d" % conflicts.size()}

	var cres := commit("Слияние с %s" % theirs_label, author_name, author_email, PackedStringArray([theirs_oid]))
	return {"ok": cres["ok"], "kind": "merged", "conflicts": [], "oid": cres.get("oid", "")}


func _write_merged_file(path: String, blob_oid: String, mode: String, idx: Dictionary) -> void:
	var obj := read_object(blob_oid)
	if not obj["ok"]:
		return
	var data: PackedByteArray = obj["data"]
	var fp := repo_root.path_join(path)
	DirAccess.make_dir_recursive_absolute(fp.get_base_dir())
	var f := FileAccess.open(fp, FileAccess.WRITE)
	if f != null:
		f.store_buffer(data)
		f.close()
	idx[path] = {"path": path, "mtime_s": FileAccess.get_modified_time(fp), "mtime_ns": 0, "mode": mode, "size": data.size(), "oid": blob_oid, "stage": 0}


func _remove_working_file(path: String) -> void:
	var fp := repo_root.path_join(path)
	if FileAccess.file_exists(fp):
		DirAccess.remove_absolute(fp)


func resolve_conflict(path: String, choice: String) -> Dictionary:
	var idx := read_index()
	var k2 := path + "#2"
	var k3 := path + "#3"
	var fp := repo_root.path_join(path)
	if choice == "ours":
		if idx.has(k2):
			var e2: Dictionary = idx[k2]
			var o2 := read_object(str(e2["oid"]))
			if o2["ok"]:
				var f := FileAccess.open(fp, FileAccess.WRITE)
				if f != null:
					f.store_buffer(o2["data"] as PackedByteArray)
					f.close()
		else:
			_remove_working_file(path)
	elif choice == "theirs":
		if idx.has(k3):
			var e3: Dictionary = idx[k3]
			var o3 := read_object(str(e3["oid"]))
			if o3["ok"]:
				var f2 := FileAccess.open(fp, FileAccess.WRITE)
				if f2 != null:
					f2.store_buffer(o3["data"] as PackedByteArray)
					f2.close()
		else:
			_remove_working_file(path)
	stage_files(PackedStringArray([path]))
	return {"ok": true}


static func _is_binary_bytes(data: PackedByteArray) -> bool:
	var lim := mini(data.size(), 4096)
	for i in lim:
		if data[i] == 0:
			return true
	return false


static func _three_way_text_merge(_b: PackedByteArray, o: PackedByteArray, t: PackedByteArray, label: String) -> Dictionary:
	if _is_binary_bytes(o) or _is_binary_bytes(t):
		return {"clean": false, "bytes": o}
	var ot := o.get_string_from_utf8()
	var tt := t.get_string_from_utf8()
	if ot == tt:
		return {"clean": true, "bytes": o}
	var merged_text := "<<<<<<< НАША ВЕРСИЯ\n%s\n=======\n%s\n>>>>>>> %s\n" % [ot.strip_edges(false, true), tt.strip_edges(false, true), label]
	return {"clean": false, "bytes": merged_text.to_utf8_buffer()}


# ==============================================================================
# ПОСТРОЧНЫЙ DIFF (MYERS/LCS) И МАРКЕРЫ ДЛЯ SCRIPTEDITOR
# ==============================================================================

func diff_file(rel: String, staged: bool = false) -> Dictionary:
	var old_bytes := PackedByteArray()
	var new_bytes := PackedByteArray()
	var idx := read_index()
	var hs := get_head_state()

	if staged:
		var ht := _read_commit_tree(str(hs["oid"]))
		if ht.has(rel):
			var hte: Dictionary = ht[rel]
			old_bytes = _read_blob_bytes(str(hte["oid"]))
		if idx.has(rel):
			var ie: Dictionary = idx[rel]
			new_bytes = _read_blob_bytes(str(ie["oid"]))
	else:
		if idx.has(rel):
			var ie2: Dictionary = idx[rel]
			old_bytes = _read_blob_bytes(str(ie2["oid"]))
		var full := repo_root.path_join(rel)
		if FileAccess.file_exists(full):
			new_bytes = FileAccess.get_file_as_bytes(full)

	if _is_binary_bytes(old_bytes) or _is_binary_bytes(new_bytes):
		return {"ok": true, "binary": true, "old_size": old_bytes.size(), "new_size": new_bytes.size(), "hunks": []}

	var a := old_bytes.get_string_from_utf8().split("\n")
	var b := new_bytes.get_string_from_utf8().split("\n")
	var hunks := _compute_unified_hunks(a, b, 3)
	return {"ok": true, "binary": false, "hunks": hunks}


func get_script_gutter_markers(rel: String) -> Dictionary:
	var d := diff_file(rel, false)
	var added := PackedInt32Array()
	var modified := PackedInt32Array()
	if not bool(d.get("ok", false)) or bool(d.get("binary", false)):
		return {"added": added, "modified": modified}
	var hunks_arr: Array = d.get("hunks", [])
	for h in hunks_arr:
		var hd: Dictionary = h
		var prev_del := false
		var lines_arr: Array = hd.get("lines", [])
		for ln in lines_arr:
			var lnd: Dictionary = ln
			var lt := str(lnd["type"])
			if lt == "-":
				prev_del = true
			elif lt == "+":
				if prev_del:
					modified.append(int(lnd["new_ln"]) - 1)
				else:
					added.append(int(lnd["new_ln"]) - 1)
			else:
				prev_del = false
	return {"added": added, "modified": modified}


static func _compute_unified_hunks(a: PackedStringArray, b: PackedStringArray, ctx_lines: int = 3) -> Array[Dictionary]:
	var na := a.size()
	var nb := b.size()
	var pref := 0
	while pref < na and pref < nb and a[pref] == b[pref]:
		pref += 1
	var suff := 0
	while suff < (na - pref) and suff < (nb - pref) and a[na - 1 - suff] == b[nb - 1 - suff]:
		suff += 1

	var a_mid := a.slice(pref, na - suff)
	var b_mid := b.slice(pref, nb - suff)
	var ops: Array[Dictionary] = []
	for i in pref:
		ops.append({"t": " ", "a": i + 1, "b": i + 1, "s": a[i]})

	var ma := a_mid.size()
	var mb := b_mid.size()
	if ma * mb <= 250000:
		var dp: Array[PackedInt32Array] = []
		dp.resize(ma + 1)
		for i in ma + 1:
			var row := PackedInt32Array()
			row.resize(mb + 1)
			dp[i] = row
		for i in range(ma - 1, -1, -1):
			for j in range(mb - 1, -1, -1):
				if a_mid[i] == b_mid[j]:
					dp[i][j] = dp[i + 1][j + 1] + 1
				else:
					dp[i][j] = maxi(dp[i + 1][j], dp[i][j + 1])
		var i := 0
		var j := 0
		while i < ma and j < mb:
			if a_mid[i] == b_mid[j]:
				ops.append({"t": " ", "a": pref + i + 1, "b": pref + j + 1, "s": a_mid[i]})
				i += 1
				j += 1
			elif dp[i + 1][j] >= dp[i][j + 1]:
				ops.append({"t": "-", "a": pref + i + 1, "b": 0, "s": a_mid[i]})
				i += 1
			else:
				ops.append({"t": "+", "a": 0, "b": pref + j + 1, "s": b_mid[j]})
				j += 1
		while i < ma:
			ops.append({"t": "-", "a": pref + i + 1, "b": 0, "s": a_mid[i]})
			i += 1
		while j < mb:
			ops.append({"t": "+", "a": 0, "b": pref + j + 1, "s": b_mid[j]})
			j += 1
	else:
		for i in ma:
			ops.append({"t": "-", "a": pref + i + 1, "b": 0, "s": a_mid[i]})
		for j in mb:
			ops.append({"t": "+", "a": 0, "b": pref + j + 1, "s": b_mid[j]})

	for s in suff:
		var ai := na - suff + s
		var bi := nb - suff + s
		ops.append({"t": " ", "a": ai + 1, "b": bi + 1, "s": a[ai]})

	var hunks: Array[Dictionary] = []
	var changed_indices: Array[int] = []
	for k in ops.size():
		if str(ops[k]["t"]) != " ":
			changed_indices.append(k)
	if changed_indices.is_empty():
		return hunks

	var groups: Array[Array] = []
	var g_start := maxi(0, changed_indices[0] - ctx_lines)
	var g_end := mini(ops.size() - 1, changed_indices[0] + ctx_lines)
	for ci in range(1, changed_indices.size()):
		var ns := maxi(0, changed_indices[ci] - ctx_lines)
		var ne := mini(ops.size() - 1, changed_indices[ci] + ctx_lines)
		if ns <= g_end + 1:
			g_end = ne
		else:
			groups.append([g_start, g_end])
			g_start = ns
			g_end = ne
	groups.append([g_start, g_end])

	for grp in groups:
		var lines: Array[Dictionary] = []
		var old_s := 0
		var new_s := 0
		var old_c := 0
		var new_c := 0
		for k in range(int(grp[0]), int(grp[1]) + 1):
			var op: Dictionary = ops[k]
			var t := str(op["t"])
			if t == " " or t == "-":
				if old_s == 0: old_s = int(op["a"])
				old_c += 1
			if t == " " or t == "+":
				if new_s == 0: new_s = int(op["b"])
				new_c += 1
			lines.append({"type": t, "old_ln": op["a"], "new_ln": op["b"], "text": op["s"]})
		hunks.append({"old_start": old_s, "old_count": old_c, "new_start": new_s, "new_count": new_c, "lines": lines})
	return hunks


# ==============================================================================
# СБОР ОБЪЕКТОВ ДЛЯ PUSH И ПОМОЩНИКИ
# ==============================================================================

func collect_missing_objects(local_tip: String, remote_tips: PackedStringArray) -> PackedStringArray:
	var have_commits := {}
	var have_trees := {}
	var rq: Array = Array(remote_tips)
	var guard := 0
	while not rq.is_empty() and guard < 400:
		guard += 1
		var roid := str(rq.pop_front())
		if roid.is_empty() or roid == ZERO_OID or have_commits.has(roid):
			continue
		have_commits[roid] = true
		var robj := read_object(roid)
		if robj["ok"] and str(robj["type"]) == "commit":
			var c := parse_commit(robj["data"] as PackedByteArray)
			have_trees[str(c["tree"])] = true
			var ps: PackedStringArray = c["parents"]
			for p in ps:
				rq.append(p)

	var out := PackedStringArray()
	var seen := {}
	var cq: Array[String] = [local_tip]
	while not cq.is_empty():
		var coid: String = cq.pop_front()
		if coid.is_empty() or coid == ZERO_OID or have_commits.has(coid) or seen.has(coid):
			continue
		var cobj := read_object(coid)
		if not cobj["ok"] or str(cobj["type"]) != "commit":
			continue
		seen[coid] = true
		out.append(coid)
		var cinfo := parse_commit(cobj["data"] as PackedByteArray)
		_collect_tree_recursive(str(cinfo["tree"]), have_trees, seen, out)
		var cps: PackedStringArray = cinfo["parents"]
		for p in cps:
			if not have_commits.has(p):
				cq.append(p)
	return out


func _collect_tree_recursive(tree_oid: String, have_trees: Dictionary, seen: Dictionary, out: PackedStringArray) -> void:
	if tree_oid.is_empty() or have_trees.has(tree_oid) or seen.has(tree_oid):
		return
	var tobj := read_object(tree_oid)
	if not tobj["ok"] or str(tobj["type"]) != "tree":
		return
	seen[tree_oid] = true
	out.append(tree_oid)
	for e in parse_tree(tobj["data"] as PackedByteArray):
		var eoid := str(e["oid"])
		if bool(e["is_dir"]):
			_collect_tree_recursive(eoid, have_trees, seen, out)
		elif not seen.has(eoid):
			seen[eoid] = true
			out.append(eoid)


static func _write_text(path: String, content: String) -> Error:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_string(content)
	f.close()
	return OK
