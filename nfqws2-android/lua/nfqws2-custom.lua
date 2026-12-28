-- nfqws2-custom.lua — исправленные совместимые хелперы для пользовательских CUSTOM-стратегий.
-- Основные апстримные файлы (zapret-lib.lua, zapret-antidpi.lua, zapret-auto.lua)
-- остаются чистыми и соответствуют bol-van/zapret2 (bf03efeff).

-- QUIC fake Initial с поддержкой blob/fooling.
-- Аргументы: blob (имя блоба или по умолчанию fake_default_quic), repeats (1..16),
--            ip_ttl, ip6_ttl, badsum, ipfrag (позиция фрагментации, кратная 8).
function quic_fake_initial(ctx, desync)
	if not desync.dis or not desync.dis.udp then
		if not desync.dis or not desync.dis.icmp then
			instance_cutoff_shim(ctx, desync)
		end
		return
	end
	if not direction_check(desync) then
		return
	end
	if not payload_check(desync) then
		return
	end

	local fake_data = nil
	if desync.arg and desync.arg.blob then
		fake_data = blob(desync, desync.arg.blob)
	elseif blob_exist and blob_exist(desync, "fake_default_quic") then
		fake_data = blob(desync, "fake_default_quic")
	end
	if not fake_data then
		local pad_len = tonumber((desync.arg and desync.arg.pad) or 1200) or 1200
		if pad_len < 64 then pad_len = 64 end
		if pad_len > 1350 then pad_len = 1350 end
		fake_data = "\xc0\x00\x00\x00\x01\x08" .. string.rep("\x00", 8) .. "\x00\x00" .. string.rep("\x00", pad_len - 16)
	end

	local repeats = tonumber((desync.arg and desync.arg.repeats) or 1) or 1
	if repeats < 1 then repeats = 1 end
	if repeats > 16 then repeats = 16 end

	local opts = {
		rawsend = rawsend_opts(desync),
		reconstruct = reconstruct_opts(desync),
		ipfrag = ipfrag_opts(desync),
		fooling = fooling_opts(desync),
		ipid = desync.arg
	}
	local dis = deepcopy(desync.dis)
	dis.payload = fake_data
	if b_debug then DLOG("quic_fake_initial: send len=" .. #fake_data .. " repeats=" .. repeats) end
	for i = 1, repeats do
		rawsend_dissect_ipfrag(dis, opts)
	end
	return VERDICT_PASS
end

-- Безопасный паддинг пакетов Discord Voice / IP discovery / STUN.
-- Исправлен баг старой версии: использовалось TCP-поле th_dport вместо UDP uh_dport,
-- из-за чего условие никогда не срабатывало.
-- Аргументы: pad_rnd (по умолчанию 24, ограничено MTU 1420), max_len (1420).
function discord_voice_obfs(ctx, desync)
	if not desync.dis or not desync.dis.udp then
		if not desync.dis or not desync.dis.icmp then
			instance_cutoff_shim(ctx, desync)
		end
		return
	end
	if not direction_check(desync) then
		return
	end
	local dport = desync.dis.udp.uh_dport or 0
	local is_voice = (dport >= 19294 and dport <= 19344) or (dport >= 50000 and dport <= 50100)
	if not is_voice then
		return
	end
	local pld = desync.dis.payload or ""
	if #pld < 2 then
		return
	end
	local max_len = tonumber((desync.arg and desync.arg.max_len) or 1420) or 1420
	local pad_len = tonumber((desync.arg and desync.arg.pad_rnd) or 24) or 24
	if pad_len < 1 then return end
	if #pld + pad_len > max_len then
		pad_len = max_len - #pld
	end
	if pad_len <= 0 then
		return
	end
	local dis = deepcopy(desync.dis)
	dis.payload = pld .. string.rep("\x00", pad_len)
	if b_debug then DLOG("discord_voice_obfs: dport=" .. dport .. " +" .. pad_len .. "B") end
	local opts = {
		rawsend = rawsend_opts(desync),
		reconstruct = reconstruct_opts(desync),
		ipfrag = ipfrag_opts(desync),
		fooling = fooling_opts(desync),
		ipid = desync.arg
	}
	if rawsend_dissect_ipfrag(dis, opts) then
		return VERDICT_DROP
	end
	return VERDICT_PASS
end

-- Совместимая обертка над multisplit с реальной обработкой split_ext.
-- Аргументы: split_ext (0/1), pos (переопределяет позиции), seqovl, seqovl_pattern.
function tls_ext_split(ctx, desync)
	if not desync.dis or not desync.dis.tcp then
		if not desync.dis or not desync.dis.icmp then
			instance_cutoff_shim(ctx, desync)
		end
		return
	end
	local arg = deepcopy(desync.arg or {})
	if not arg.pos then
		local split_ext = tostring(arg.split_ext or "1")
		if split_ext ~= "0" and split_ext ~= "false" then
			arg.pos = "1,sniext+1,midsld"
		else
			arg.pos = "1,midsld"
		end
	end
	local orig_arg = desync.arg
	desync.arg = arg
	local rc = multisplit(ctx, desync)
	desync.arg = orig_arg
	return rc
end

-- ==============================================================================
-- circular_persist — обертка над circular с постоянной памятью стратегий по доменам
-- и автоматическим распределением доменов по спискам state/strat_lists/<profile>_s<N>.list.
--
-- Принцип работы:
--   1. При первом обращении загружает state/domain_strategies.tsv в autostate[key][hostkey].
--   2. Использует стандартный nld (рекомендуется nld=2), чтобы поддомены CDN
--      (например, rr1---sn-*.googlevideo.com) делили одну запись (googlevideo.com).
--   3. Когда домен переходит на другую стратегию (1->2->3->4), обновляет TSV и
--      автоматически переносит домен в список <profile>_s<new>.list, удаляя из старого.
--   4. Запись троттлится (при смене стратегии — не чаще раза в 3с, для новых записей
--      strategy=1 — раз в 30с), чтобы не изнашивать флеш-память и не тормозить CPU.
--
-- Путь берется из переменной окружения NFQWS2_STATE_DIR (либо /data/adb/nfqws2/state).
-- Апстримный lua/zapret-auto.lua при этом остается нетронутым.
-- ==============================================================================
local cp_loaded_files = {}
local cp_meta = {}          -- cp_meta[askey][hostkey] = { n = number, ts = number, cool = {[s]=until_ts}, cooln = {[s]=cnt} }
local cp_dirty = false
local cp_dirty_urgent = false
local cp_last_flush = 0
local cp_known_max = {}     -- cp_known_max[askey] = max strategy count

local CP_COOL_BASE = 60     -- базовая пауза после сбоя стратегии (сек)
local CP_COOL_MAX  = 900    -- максимальная пауза (15 мин)

local function cp_sanitize_token(s)
	if not s then return nil end
	s = tostring(s)
	if #s == 0 or #s > 253 then return nil end
	if s:find("[\t\r\n ]") then return nil end
	return s
end

local function cp_parse_kv_map(csv)
	local m = {}
	if not csv or #csv == 0 then return m end
	for k, v in csv:gmatch("(%d+):(%d+)") do
		local kn = tonumber(k)
		local vn = tonumber(v)
		if kn and kn >= 1 and vn and vn >= 1 then
			m[kn] = vn
		end
	end
	return m
end

local function cp_encode_kv_map(m)
	if not m then return "" end
	local keys = {}
	for k, v in pairs(m) do
		if v and v > 0 then keys[#keys + 1] = k end
	end
	if #keys == 0 then return "" end
	table.sort(keys)
	local parts = {}
	for _, k in ipairs(keys) do
		parts[#parts + 1] = tostring(k) .. ":" .. tostring(m[k])
	end
	return table.concat(parts, ",")
end

local function cp_get_paths(desync)
	local base = (desync.arg and desync.arg.state_dir) or os.getenv("NFQWS2_STATE_DIR") or "/data/adb/nfqws2/state"
	local tsv = (desync.arg and desync.arg.save) or (base .. "/domain_strategies.tsv")
	local listdir = (desync.arg and desync.arg.listdir) or (base .. "/strat_lists")
	return tsv, listdir
end

local function cp_load_once(tsv)
	if cp_loaded_files[tsv] then return end
	cp_loaded_files[tsv] = true
	local f = io.open(tsv, "r")
	if not f then return end
	if not autostate then autostate = {} end
	for line in f:lines() do
		line = line:gsub("\r$", "")
		if #line > 0 and line:sub(1, 1) ~= "#" then
			local askey, hostkey, nstr, tsstr, coolnstr = line:match("^([^\t]+)\t([^\t]+)\t(%d+)\t?(%d*)\t?([^\t]*)$")
			local n = tonumber(nstr)
			local ts = tonumber(tsstr) or 0
			if askey and hostkey and n and n >= 1 then
				if not autostate[askey] then autostate[askey] = {} end
				if not autostate[askey][hostkey] then autostate[askey][hostkey] = {} end
				autostate[askey][hostkey].nstrategy = n
				if not cp_meta[askey] then cp_meta[askey] = {} end
				cp_meta[askey][hostkey] = {
					n = n,
					ts = ts,
					cool = {},
					cooln = cp_parse_kv_map(coolnstr)
				}
			end
		end
	end
	f:close()
	if b_debug then DLOG("circular_persist: loaded state from " .. tsv) end
end

local function cp_write_atomic(path, content)
	local tmp = path .. ".tmp"
	local f = io.open(tmp, "wb")
	if not f then return false end
	local ok = f:write(content)
	f:close()
	if not ok then
		os.remove(tmp)
		return false
	end
	os.remove(path)
	local r_ok = os.rename(tmp, path)
	if not r_ok then
		os.remove(tmp)
		return false
	end
	return true
end

local function cp_flush(tsv, listdir, max_entries)
	local rows = {}
	for askey, tbl in pairs(cp_meta) do
		for hostkey, rec in pairs(tbl) do
			if rec and rec.n and rec.n >= 1 then
				rows[#rows + 1] = {
					askey = askey,
					hostkey = hostkey,
					n = rec.n,
					ts = rec.ts or 0
				}
			end
		end
	end
	table.sort(rows, function(a, b)
		if a.ts ~= b.ts then return a.ts > b.ts end
		if a.askey ~= b.askey then return a.askey < b.askey end
		return a.hostkey < b.hostkey
	end)
	if max_entries and max_entries > 0 and #rows > max_entries then
		local trimmed = {}
		local keep_set = {}
		for i = 1, max_entries do
			trimmed[i] = rows[i]
			local k = rows[i].askey .. "\t" .. rows[i].hostkey
			keep_set[k] = true
		end
		rows = trimmed
		for askey, tbl in pairs(cp_meta) do
			for hostkey, _ in pairs(tbl) do
				if not keep_set[askey .. "\t" .. hostkey] then
					tbl[hostkey] = nil
				end
			end
		end
	end

	-- 1) Записываем единую таблицу domain_strategies.tsv (колонки 1..4 обратно совместимы, 5 — cooln backoff)
	local now = os.time()
	local tsv_lines = {}
	local buckets = {}
	for _, r in ipairs(rows) do
		local rec = cp_meta[r.askey] and cp_meta[r.askey][r.hostkey]
		if rec and rec.cool then
			-- Удаляем только истекшие временные блокировки cool, СОХРАНЯЯ cooln для экспоненциального backoff
			for s, until_ts in pairs(rec.cool) do
				if not until_ts or until_ts <= now then
					rec.cool[s] = nil
				end
			end
		end
		local cooln_csv = rec and cp_encode_kv_map(rec.cooln) or ""
		if #cooln_csv > 0 then
			tsv_lines[#tsv_lines + 1] = r.askey .. "\t" .. r.hostkey .. "\t" .. tostring(r.n) .. "\t" .. tostring(r.ts) .. "\t" .. cooln_csv
		else
			tsv_lines[#tsv_lines + 1] = r.askey .. "\t" .. r.hostkey .. "\t" .. tostring(r.n) .. "\t" .. tostring(r.ts)
		end
		if not buckets[r.askey] then buckets[r.askey] = {} end
		if not buckets[r.askey][r.n] then buckets[r.askey][r.n] = {} end
		buckets[r.askey][r.n][#buckets[r.askey][r.n] + 1] = r.hostkey
	end
	local tsv_data = (#tsv_lines > 0) and (table.concat(tsv_lines, "\n") .. "\n") or ""
	cp_write_atomic(tsv, tsv_data)

	-- 2) Пересобираем списки доменов по стратегиям state/strat_lists/<profile>_s<N>.list
	for askey, max_n in pairs(cp_known_max) do
		local ab = buckets[askey] or {}
		for n = 1, max_n do
			local list_path = listdir .. "/" .. askey .. "_s" .. tostring(n) .. ".list"
			local doms = ab[n]
			if doms and #doms > 0 then
				table.sort(doms)
				cp_write_atomic(list_path, table.concat(doms, "\n") .. "\n")
			else
				cp_write_atomic(list_path, "")
			end
		end
	end

	cp_dirty = false
	cp_dirty_urgent = false
	cp_last_flush = os.time()
end

local function cp_count_strategies(hrec, desync)
	if hrec.ctstrategy then return end
	local uniq = {}
	for _, instance in pairs(desync.plan) do
		if instance.arg and instance.arg.strategy then
			local n = tonumber(instance.arg.strategy)
			if not n or n < 1 then
				error("circular_persist: strategy number '" .. tostring(instance.arg.strategy) .. "' is invalid")
			end
			uniq[n] = true
			if instance.arg.final then
				hrec.final = n
			end
		end
	end
	local n = 0
	for _ in pairs(uniq) do n = n + 1 end
	if n ~= #uniq then
		error("circular_persist: strategy numbers must start from 1 and increment without gaps")
	end
	hrec.ctstrategy = n
end

function circular_persist(ctx, desync)
	orchestrate(ctx, desync)

	if not desync.track then
		if b_debug then DLOG_ERR("circular_persist: conntrack is missing but required") end
		return
	end

	local tsv, listdir = cp_get_paths(desync)
	cp_load_once(tsv)

	local hrec = automate_host_record(desync)
	if not hrec then
		if b_debug then DLOG("circular_persist: passing with no tampering") end
		return
	end

	local askey = (desync.arg and desync.arg.key and #desync.arg.key > 0) and desync.arg.key or desync.func_instance
	local hostkey = cp_sanitize_token(standard_hostkey(desync))
	cp_count_strategies(hrec, desync)
	if hrec.ctstrategy == 0 then
		error("circular_persist: add strategy=N argument to each following instance")
	end
	if askey then
		local prev_max = cp_known_max[askey] or 0
		if hrec.ctstrategy > prev_max then cp_known_max[askey] = hrec.ctstrategy end
	end

	-- Защита от выхода за пределы числа стратегий (например, после обновления пресета)
	if hrec.nstrategy and (hrec.nstrategy < 1 or hrec.nstrategy > hrec.ctstrategy) then
		hrec.nstrategy = 1
	end
	local is_new = false
	if not hrec.nstrategy then
		hrec.nstrategy = 1
		is_new = true
	end

	local old_n = hrec.nstrategy
	local rotated = false
	local now = os.time()
	local rec = nil
	if askey and hostkey then
		if not cp_meta[askey] then cp_meta[askey] = {} end
		rec = cp_meta[askey][hostkey]
		if not rec then
			rec = { n = hrec.nstrategy, ts = now, cool = {}, cooln = {} }
			cp_meta[askey][hostkey] = rec
		else
			if not rec.cool then rec.cool = {} end
			if not rec.cooln then rec.cooln = {} end
		end
	end

	local verdict = VERDICT_PASS
	local cooln_reset = false
	if hrec.final ~= hrec.nstrategy then
		local crec = automate_conn_record(desync)
		if automate_failure_check(desync, hrec, crec) then
			-- Помечаем упавшую стратегию экспоненциальной паузой (cooln сохраняется при истечении cool!)
			if rec then
				local cnt = (rec.cooln[old_n] or 0) + 1
				if cnt > 6 then cnt = 6 end
				rec.cooln[old_n] = cnt
				local wait_s = CP_COOL_BASE * (2 ^ (cnt - 1))
				if wait_s > CP_COOL_MAX then wait_s = CP_COOL_MAX end
				rec.cool[old_n] = now + wait_s
			end
			-- Выбираем следующую стратегию, не находящуюся на паузе (либо с самым ранним окончанием cool)
			local chosen = nil
			local best_s = nil
			local best_until = nil
			for offset = 1, hrec.ctstrategy do
				local cand = ((old_n + offset - 1) % hrec.ctstrategy) + 1
				if cand ~= old_n or hrec.ctstrategy == 1 then
					local until_ts = rec and rec.cool[cand]
					if not until_ts or until_ts <= now then
						if rec and until_ts then rec.cool[cand] = nil end
						chosen = cand
						break
					end
					if not best_until or until_ts < best_until then
						best_until = until_ts
						best_s = cand
					end
				end
			end
			hrec.nstrategy = chosen or best_s or ((old_n % hrec.ctstrategy) + 1)
			rotated = true
			if b_debug then
				DLOG("circular_persist: [" .. tostring(askey) .. "] " .. tostring(hostkey) .. " switched " .. old_n .. " -> " .. hrec.nstrategy .. (rec and rec.cooln[old_n] and (" (backoff#" .. rec.cooln[old_n] .. ")") or ""))
			end
		elseif rec and rec.cooln[hrec.nstrategy] and type(standard_success_detector) == "function" and standard_success_detector(desync, crec) then
			-- Сбрасываем cooln только при подтверждённом успехе (standard_success_detector из zapret-auto.lua)
			rec.cooln[hrec.nstrategy] = nil
			rec.cool[hrec.nstrategy] = nil
			cooln_reset = true
		end
	end

	if askey and hostkey and rec then
		if rotated or is_new or cooln_reset or (rec.n ~= hrec.nstrategy) then
			rec.n = hrec.nstrategy
			rec.ts = now
			cp_dirty = true
			if rotated then cp_dirty_urgent = true end
		end
		if cp_dirty then
			local max_entries = tonumber((desync.arg and desync.arg.max_entries) or 500) or 500
			local min_gap = cp_dirty_urgent and 3 or (tonumber((desync.arg and desync.arg.save_interval) or 30) or 30)
			if (now - cp_last_flush) >= min_gap then
				pcall(cp_flush, tsv, listdir, max_entries)
			end
		end
	end

	while true do
		local instance = plan_instance_pop(desync)
		if not instance then break end
		if instance.arg and instance.arg.strategy and tonumber(instance.arg.strategy) == hrec.nstrategy then
			verdict = plan_instance_execute(desync, verdict, instance)
		end
	end

	return verdict
end
