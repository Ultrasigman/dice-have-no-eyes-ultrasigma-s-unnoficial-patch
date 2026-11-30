-- Mod Name: Ultrasigma's Unnoficial Patch
local supported_build = "2026.11.30-aa562bc"
local display_path = "src/display.lua"

-- Read the fused EXE's ZIP directly so the game modules cannot resolve to their overrides.
local function little_endian(bytes, position, size)
	local number = 0
	for index = position + size - 1, position, -1 do
		number = number * 256 + bytes:byte(index)
	end
	return number
end

local function read_zip_entry(file, entry_path)
	local size = assert(file:seek("end"))
	local tail_start = math.max(0, size - 65557)
	assert(file:seek("set", tail_start))
	local tail = assert(file:read("*a"))
	local eocd
	for position = #tail - 21, 1, -1 do
		if tail:sub(position, position + 3) == "PK\5\6"
			and little_endian(tail, position + 20, 2) == #tail - position - 21
		then
			eocd = position
			break
		end
	end
	assert(eocd, "installed game ZIP directory is missing")

	local directory_size = little_endian(tail, eocd + 12, 4)
	local directory_start = tail_start + eocd - 1 - directory_size
	local zip_start = directory_start - little_endian(tail, eocd + 16, 4)
	assert(file:seek("set", directory_start))
	local directory = assert(file:read(directory_size))
	local position = 1
	while position + 45 <= #directory do
		assert(directory:sub(position, position + 3) == "PK\1\2", "invalid game ZIP directory entry")
		local name_length = little_endian(directory, position + 28, 2)
		local extra_length = little_endian(directory, position + 30, 2)
		local comment_length = little_endian(directory, position + 32, 2)
		local name_start = position + 46
		if directory:sub(name_start, name_start + name_length - 1) == entry_path then
			local offset = little_endian(directory, position + 42, 4)
			local compressed_size = little_endian(directory, position + 20, 4)
			local method = little_endian(directory, position + 10, 2)
			assert(file:seek("set", zip_start + offset))
			local header = assert(file:read(30))
			assert(header:sub(1, 4) == "PK\3\4", "invalid game ZIP entry")
			assert(file:seek("cur", little_endian(header, 27, 2) + little_endian(header, 29, 2)))
			local content = assert(file:read(compressed_size))
			if method == 0 then return content end
			assert(method == 8, "unsupported compression in game ZIP entry")
			return love.data.decompress("string", "deflate", content)
		end
		position = name_start + name_length + extra_length + comment_length
	end
	error("missing game file: " .. entry_path)
end

local function original_entry(entry_path)
	local source = love.filesystem.getSource()
	local file = io.open(source .. "/" .. entry_path, "rb")
	if file then
		local content = file:read("*a")
		file:close()
		return content
	end

	file = assert(io.open(source, "rb"))
	local ok, result = pcall(read_zip_entry, file, entry_path)
	file:close()
	assert(ok, result)
	return result
end

local function patch_once(source, marker, replacement)
	local first, last = source:find(marker, 1, true)
	assert(first and not source:find(marker, last + 1, true), "game source structure changed: " .. marker)
	return source:sub(1, first - 1) .. replacement .. source:sub(last + 1)
end

local function compile(source, entry_path)
	return assert(loadstring(source, "@" .. entry_path))
end

local function game_source(entry_path)
	return (original_entry(entry_path):gsub("\r\n", "\n"))
end

local function patch_display(source)
	source = "local load_scoreboard_fallbacks = select(2, ...)\n" .. source:gsub("\r\n", "\n")
	local read_dark_mode = "\t--read dark mode"
	source = patch_once(source, read_dark_mode, [[
	local saved_vsync = SAVE.display.vsync
	if saved_vsync == 0 or saved_vsync == 1 then
		self.flags.vsync = saved_vsync
		love.window.setVSync(saved_vsync)
	end

]] .. read_dark_mode)

	local reset_fonts = "function display:setup_fonts()\n\tself._font_cache = {}"
	source = patch_once(source, reset_fonts, [[function display:setup_fonts()
	if not self._font_cache or self._font_cache_scale ~= self.scale or self._font_cache_type ~= self.font_type then
		self._font_cache = {}
		self._font_cache_scale = self.scale
		self._font_cache_type = self.font_type
	end]])

	source = patch_once(source, "size = size * (font_cfg.size_adjust or 1)",
		"size = math.floor(size * (font_cfg.size_adjust or 1))")

	local get_font_raw = "function display:get_font_raw(font_name, size, face, skip_lookup)"
	source = patch_once(source, get_font_raw, [[function display:get_scoreboard_font()
	local name, size, face, raw = table.unpack4(self._last_set_font_values)
	return self:get_font_raw(name, raw and size or size * self.print_scale, face, false, true)
end

function display:get_font_raw(font_name, size, face, skip_lookup, scoreboard)]])
	local font_family = "local family = skip_lookup and font_name or self:map_font_name(font_name)"
	source = patch_once(source, font_family, font_family .. [[

	if scoreboard then family = family .. ":scoreboard" end]])
	source = patch_once(source, "if font_cfg.fallbacks then\n\t\t\tmatching_font:setFallbacks(unpack(functional.map(font_cfg.fallbacks, function(name)", [[local fallbacks = {}
		if font_cfg.fallbacks then
			fallbacks = functional.map(font_cfg.fallbacks, function(name)]])
	source = patch_once(source, "end)))\n\t\tend\n\tend\n\tmatching_size[filename]", [=[end)
		end
		if scoreboard then
			for _, font in ipairs(load_scoreboard_fallbacks(size, font_cfg)) do
				fallbacks[#fallbacks + 1] = font
			end
		end
		if #fallbacks > 0 then matching_font:setFallbacks(unpack(fallbacks)) end
	end
	matching_size[filename]]=])

	source = patch_once(source, [[function display:_font_adjust(cfg)
	cfg = cfg or self._current_font_cfg
	--adjust scale
	lg.scale(1/self.print_scale)
	--do y offset if required
	if cfg and display.DO_Y_ADJUST then
		local y_adjust = cfg.y_adjust_locale and cfg.y_adjust_locale[self._current_font_code or require("locale").get_code()] or cfg.y_adjust or 0
		local y = y_adjust * lg.getFont():getHeight()
		lg.translate(0, y)
	end
end]], [[function display:_font_y_offset(cfg)
	cfg = cfg or self._current_font_cfg
	if not cfg or not self.DO_Y_ADJUST then return 0 end
	local y_adjust = cfg.y_adjust_locale and cfg.y_adjust_locale[self._current_font_code or require("locale").get_code()] or cfg.y_adjust or 0
	return y_adjust * lg.getFont():getHeight()
end

function display:_font_adjust(cfg)
	lg.scale(1/self.print_scale)
	local y = self:_font_y_offset(cfg)
	if y ~= 0 then lg.translate(0, y) end
end]])

	local allocate_canvases = "\t--canvases\n\tlocal function screen_cv()"
	source = patch_once(source, allocate_canvases, [[
	-- The window can change size without changing the render targets.
	local dpi_scale = love.window.getDPIScale()
	if self.current_frame and self._canvas_fullscreen == self.flags.fullscreen and self._canvas_dpi_scale == dpi_scale then
		local width, height = self.current_frame:getDimensions()
		if width == self.width and height == self.height then return end
	end
	self._canvas_fullscreen = self.flags.fullscreen
	self._canvas_dpi_scale = dpi_scale
]] .. allocate_canvases)
	source = patch_once(source, "_fullscreen = flags._fullscreen", "_fullscreen = flags.fullscreen")
	return patch_once(source, "_fullscreen ~= flags._fullscreen", "_fullscreen ~= flags.fullscreen")
end

local function patch_main_loop(source)
	local step = "local raw_dt = love.timer.step()"
	source = patch_once(source, step, step .. "\n\t\t\tlocal sampled_at = love.timer.getTime()")
	local first = assert(source:find("\t\t\t-- fuzzy timing snapping", 1, true))
	local stop = assert(source:find("\t\t\t-- dt clamping", first, true))
	source = source:sub(1, first - 1) .. source:sub(stop)
	source = patch_once(source, "while frametimer > self.frametime do", "while frametimer >= self.frametime do")
	local old_sleep = [[local time_until_now = love.timer.getTime() - start_of_loop
				local sleep_f = math.clamp01((time_until_now * 1.2) / self.frametime)
				local sleep_time = math.lerp(self.frametime / 2, 0, sleep_f)]]
	source = patch_once(source, old_sleep, [[local until_tick = (self.frametime - frametimer) / self.timescale
				local sleep_time = until_tick - (love.timer.getTime() - sampled_at)]])
	return patch_once(source, "\t\t\tlocal start_of_loop = love.timer.getTime()\n", "")
end

local function download_global(kernel, board, handle, count, cancelled, summarize, receive)
	local user_stats = STEAM.userStats
	if board.steam_id ~= "LUCK" or not board.fetch_all_data then
		return user_stats.downloadLeaderboardEntries(handle, "Global", 1, count, receive)
	end
	if count <= 0 then return receive({}, false) end

	-- LuaSteam assembles each page inside RunCallbacks on the main thread.
	local page_size, concurrent_pages = 128, 3
	kernel.systems.async:call(function()
		for attempt = 1, 2 do
			if cancelled() then return end
			local total = attempt == 1 and count or user_stats.getLeaderboardEntryCount(handle)
			local entries, players = {}, {}
			local score_sum, score_count = 0, 0
			local failed = total <= 0
			local batch_size = page_size * concurrent_pages
			for batch_first = 1, total, batch_size do
				if cancelled() then return end
				local pages, pending = {}, 0
				local batch_last = math.min(batch_first + batch_size - 1, total)
				for first = batch_first, batch_last, page_size do
					local last = math.min(first + page_size - 1, total)
					local page = {count = last - first + 1}
					pages[#pages + 1] = page
					pending = pending + 1
					user_stats.downloadLeaderboardEntries(handle, "Global", first, last, function(data, err)
						if cancelled() then return end
						page.rows = not err and data
						pending = pending - 1
					end)
				end
				local deadline = love.timer.getTime() + 8
				while pending > 0 and not cancelled() and love.timer.getTime() < deadline do async.stall() end
				if cancelled() then return end
				if pending > 0 then
					failed = true
					break
				end
				for _, page in ipairs(pages) do
					if not page.rows or #page.rows ~= page.count then
						failed = true
						break
					end
					for _, entry in ipairs(page.rows) do
						local player = tostring(entry.steamIDUser)
						if players[player] then
							failed = true
							break
						end
						players[player] = true
						if summarize then
							local score = tonumber(entry.score)
							if score then
								score_sum = score_sum + score
								score_count = score_count + 1
							end
						else
							entries[#entries + 1] = entry
						end
					end
					if failed then break end
				end
				if failed then break end
				async.stall()
			end
			if not failed then
				if summarize and score_count > 0 then
					return receive(entries, false, {count = score_count, average = score_sum / score_count / STEAM_LUCK_SCALE})
				end
				return receive(entries, false)
			end
			async.stall()
		end
		receive(nil, true)
	end)
end

local function read_scoreboard_name(steam_id)
	local name = STEAM.friends.getFriendPersonaName(steam_id)
	if type(name) == "string" and #name <= 900 and require("utf8").len(name) then return name end
	return ""
end

local function patch_scoreboards(source)
	source = "local download_global, read_name = ...\n" .. source
	source = patch_once(source, "local function sync_scoreboards(k, callback, upload_only)\n", [[local function sync_scoreboards(k, callback, upload_only, cancelled, on_config)
	cancelled = cancelled or function() return false end
]])
	local steam_guard = "\tif DELAY_STEAM then return false end\n"
	source = patch_once(source, steam_guard, "\tif DELAY_STEAM and not on_config then return false end\n")
	local waiting_count = "\tlocal waiting_count = 1\n"
	source = patch_once(source, waiting_count, [[
	if on_config then on_config(page_config) end
	if DELAY_STEAM then
		if callback then callback(page_config) end
		return false
	end
	local deadline = on_config and love.timer.getTime() + 30 or math.huge
]] .. waiting_count)

	local find_error = "if err or not data or not data.leaderboardFound then"
	local find_done = "waiting_done = waiting_done + 1"
	local indent = "\t\t\t\t\t"
	source = patch_once(source, find_done .. "\n" .. indent .. find_error,
		find_error .. "\n" .. indent .. "\t" .. find_done)
	source = patch_once(source, "if upload_only then return end", [[if upload_only then
						waiting_done = waiting_done + 1
						return
					end]])
	for _, marker in ipairs({
		"\t\t\tlocal steam_entry_override_just_you = nil",
		"\t\t\t\tk.systems.async:call(function()",
		indent .. "local score = board.formula()",
		indent .. 'print("requesting personal entry for", board.steam_id)',
	}) do
		local tabs = marker:match("^\t+")
		source = patch_once(source, marker, tabs .. "if cancelled() then return end\n" .. marker)
	end

	local request = '\n\t\t\t\t\tprint("requesting best entries for", board.steam_id)'
	source = patch_once(source, request,
		"\n" .. indent .. "if cancelled() then return end"
		.. "\n" .. indent .. "-- Keep the find task pending across both yields while it queues requests."
		.. "\n" .. indent .. find_done .. request)
	source = patch_once(source,
		'STEAM.userStats.downloadLeaderboardEntries(data.steamLeaderboard, "Global", 1, get_count, function(data, err)',
		"download_global(k, board, data.steamLeaderboard, get_count, cancelled, on_config, function(data, err, luck_summary)")
	local guarded
	source, guarded = source:gsub("if err or not data then", "if cancelled() then return end\n" .. indent .. "\tif err or not data then")
	assert(guarded == 2, "game download callbacks changed")
	for field, target in pairs({personal_ready = "board.you = mapped_data[1]", global_ready = "board.rows = mapped_data"}) do
		source = patch_once(source, target, target .. "\n" .. indent .. "\tboard." .. field .. " = true")
	end
	source = patch_once(source, "board.global_ready = true", "board.global_ready = true\n" .. indent .. "\tboard.luck_summary = luck_summary")
	source = patch_once(source, [[while waiting_count ~= waiting_done do
			async.stall()
		end
		if callback then]], [[while not cancelled() and waiting_count ~= waiting_done and love.timer.getTime() < deadline do
			async.stall()
		end
		if callback and not cancelled() then]])
	return patch_once(source, [[("${rank}. ${name}"):apply_template({
						name = steam_entry_override_just_you
							and TS("you")
							or (STEAM.friends.getFriendPersonaName(v.steamIDUser) or ""):lower(),
						rank = v.globalRank,
					}),]], [[v.globalRank .. ". " .. (steam_entry_override_just_you and TS("you")
						or board.steam_id == "LUCK" and ""
						or read_name(v.steamIDUser)),]])
end

local scoreboard_cache = {}
local cache_directory = "ultrasigma-scoreboards"
local cache_magic = "DHNE-SCORES-1\n"
local cache_limit = 128 * 1024

function scoreboard_cache.account_path()
	local account = STEAM.user.getSteamID()
	if not account then return end
	local id = love.data.encode("string", "hex", love.data.hash("sha256", tostring(account)))
	return cache_directory .. "/" .. id
end

local function decode_scoreboard_cache(raw)
	assert(raw:sub(1, #cache_magic) == cache_magic)
	local bytes = raw:sub(1, -33)
	assert(love.data.hash("sha256", bytes) == raw:sub(-32))
	local unpack_data = love.data.unpack
	local serial, average, percentile, count, pos = unpack_data("<I4ddI1", bytes, #cache_magic + 1)
	assert(count <= 16)
	for _, fraction in ipairs({average, percentile}) do
		assert(fraction == -1 or (fraction >= 0 and fraction <= 1))
	end
	local cache = {serial = serial, boards = {}}
	if average >= 0 then cache.average = average end
	if percentile >= 0 then cache.percentile = percentile end

	local utf8_len = require("utf8").len
	local function read_row()
		local player, score
		player, score, pos = unpack_data("<s2s2", bytes, pos)
		assert(#player <= 1024 and #score <= 1024 and utf8_len(player) and utf8_len(score))
		return {player, score}
	end
	for _ = 1, count do
		local id, rows, personal
		id, rows, personal, pos = unpack_data("<s1I1I1", bytes, pos)
		assert(id:match("^[A-Z_]+$") and not cache.boards[id])
		assert((rows <= 16 or rows == 255) and personal <= 2)
		local entry = {}
		if rows ~= 255 then
			entry.rows = {}
			for i = 1, rows do entry.rows[i] = read_row() end
		end
		if personal == 1 then entry.you = false end
		if personal == 2 then entry.you = read_row() end
		cache.boards[id] = entry
	end
	assert(pos == #bytes + 1)
	return cache
end

local function encode_scoreboard_cache(cache, serial)
	local pack = love.data.pack
	local boards, count = {}, 0
	for id, entry in pairs(cache.boards) do
		local rows = entry.rows and #entry.rows or 255
		local personal = entry.you == nil and 0 or (entry.you and 2 or 1)
		boards[#boards + 1] = pack("string", "<s1I1I1", id, rows, personal)
		for _, row in ipairs(entry.rows or {}) do
			boards[#boards + 1] = pack("string", "<s2s2", row[1], row[2])
		end
		if entry.you then
			boards[#boards + 1] = pack("string", "<s2s2", entry.you[1], entry.you[2])
		end
		count = count + 1
	end
	local header = pack("string", "<I4ddI1", serial, cache.average or -1, cache.percentile or -1, count)
	local bytes = cache_magic .. header .. table.concat(boards)
	return bytes .. love.data.hash("sha256", bytes)
end

local function cache_file(path, slot)
	return path .. "." .. slot .. ".bin"
end

function scoreboard_cache.load(path)
	if not path then return end
	local latest
	for slot = 0, 1 do
		local raw = love.filesystem.read(cache_file(path, slot), cache_limit + 1)
		if raw and #raw <= cache_limit then
			local ok, cache = pcall(decode_scoreboard_cache, raw)
			if ok and (not latest or latest.serial < cache.serial) then
				cache.slot = slot
				latest = cache
			end
		end
	end
	return latest
end

function scoreboard_cache.save(path, previous, cache)
	if not path then return end
	local serial = previous and previous.serial + 1 or 1
	local slot = previous and 1 - previous.slot or 0
	local ok, bytes = pcall(encode_scoreboard_cache, cache, serial)
	if ok and #bytes <= cache_limit and pcall(decode_scoreboard_cache, bytes) then
		if love.filesystem.createDirectory(cache_directory)
			and love.filesystem.write(cache_file(path, slot), bytes)
		then return end
	end
	print("Scoreboards cache could not be saved")
end

function scoreboard_cache.view(config, snapshot)
	local view = table.copy(config)
	view.luck = table.copy(config.luck)
	view.luck.average, view.luck.percentile = snapshot.average, snapshot.percentile
	view.boards = {}
	for i, board in ipairs(config.boards) do
		local entry = snapshot.boards[board.steam_id]
		if entry then
			board = table.copy(board)
			if entry.rows then board.rows = entry.rows end
			if entry.you ~= nil then
				board.you = entry.you
				local rank = entry.you and entry.you[1]:match("^(%d+)%.")
				if rank then board.you = {rank .. ". " .. TS("you"), entry.you[2]} end
			end
		end
		view.boards[i] = board
	end
	return view
end

function scoreboard_cache.merge(previous, config)
	local merged = {boards = {}, average = previous and previous.average, percentile = previous and previous.percentile}
	local updated, incomplete, retained = false, false, false
	for _, board in ipairs(config.boards) do
		updated = updated or board.global_ready or board.personal_ready
		incomplete = incomplete or not board.global_ready or not board.personal_ready
		if board.steam_id == "LUCK" then
			if board.global_ready then
				merged.average = config.luck.average
				if board.personal_ready or not merged.average then
					merged.percentile = config.luck.percentile
				else
					retained = retained or merged.percentile ~= nil
				end
			else
				retained = retained or merged.average ~= nil or merged.percentile ~= nil
			end
		elseif not board.hidden then
			local old = previous and previous.boards[board.steam_id]
			local entry = old and table.copy(old) or {}
			if board.global_ready then entry.rows = board.rows
			else retained = retained or entry.rows ~= nil end
			if board.personal_ready then entry.you = board.you or false
			else retained = retained or entry.you ~= nil end
			if entry.rows or entry.you ~= nil then merged.boards[board.steam_id] = entry end
		end
	end
	return merged, updated, incomplete, retained
end

local function visible_scoreboard_name(name)
	local utf8 = require("utf8")
	if not utf8.len(name) then return "?" end
	local characters = {}
	for _, code in utf8.codes(name) do
		if code <= 0x20 or (code >= 0x7f and code <= 0xa0) or code == 0xad or code == 0x1680
			or (code >= 0x2000 and code <= 0x200a) or (code >= 0x2028 and code <= 0x2029)
			or code == 0x202f or code == 0x205f or code == 0x2800 or code == 0x3000 or code == 0x3164 or code == 0xffa0
		then
			characters[#characters + 1] = " "
		elseif not (code == 0x061c or (code >= 0x200b and code <= 0x200f)
			or (code >= 0x202a and code <= 0x202e) or (code >= 0x2060 and code <= 0x206f)
			or (code >= 0xfe00 and code <= 0xfe0f) or code == 0xfeff
			or (code >= 0xe0000 and code <= 0xe01ef))
		then
			characters[#characters + 1] = utf8.char(code)
		end
	end
	local text = table.concat(characters):match("^ *(.-) *$")
	return text ~= "" and text or "?"
end

local function bind_scoreboard_names(board)
	local draw_row = board._draw_row
	local cached_font, fallback, prepared
	local utf8 = require("utf8")
	function board:_draw_row(row)
		local label = row[1]
		if type(label) ~= "string" or not label:find("^%d+%.") then return draw_row(self, row) end
		local font = lg.getFont()
		if font ~= cached_font then
			cached_font, fallback = font, nil
			prepared = setmetatable({}, {__mode = "k"})
		end
		local entry = prepared[row]
		if not entry then
			local rank, name = label:match("^(%d+%.)%s*(.*)$")
			name = visible_scoreboard_name(name)
			local name_font = font
			if not font:hasGlyphs(name) then
				if fallback == nil then
					local ok, result = pcall(display.get_scoreboard_font, display)
					fallback = ok and result or false
					if not ok then print("Scoreboards fallback font unavailable: " .. tostring(result)) end
				end
				name_font = fallback or font
				if not name_font:hasGlyphs(name) then
					name = name:gsub(utf8.charpattern, function(char)
						return name_font:hasGlyphs(char) and char or "?"
					end)
				end
			end
			entry = {row = {rank .. " " .. name, row[2]}, font = name_font}
			prepared[row] = entry
		end
		if entry.font ~= font then lg.setFont(entry.font) end
		draw_row(self, entry.row)
		if entry.font ~= font then lg.setFont(font) end
	end
end

local function patch_scoreboard_screen(source)
	source = "local cache, bind_names = ...\n" .. source
	local reset = "\tstate.target = false\n\tstate.transition = false\n"
	source = patch_once(source, "\n" .. reset, "")
	local enter = "function state:enter()\n"
	source = patch_once(source, enter, enter .. reset)

	local back = "\tlocal backnext_size = "
	source = patch_once(source, back, [[
	local kernel = self.k
	local leaving, finished = false, false
	local function cancelled()
		return leaving or finished or self.k ~= kernel or not game_state:in_state("scoreboard")
	end

]] .. back)
	local back_click = '\n\t\t\tstate.target = "title"\n'
	source = patch_once(source, back_click, [[

			if leaving then return end
			leaving = true]] .. back_click)

	local sync = 'require("src.sync_scoreboards")(self.k, function(page_config)'
	source = patch_once(source, "\t" .. sync .. "\n\t\tself.k:remove(waiting)", [[
	local path = cache.account_path()
	local saved = cache.load(path)
	local status, update_view
	kernel:add_from_system("ui", {
		pos = vec2(display:dimensions_scaled()):smuli(0.52, 0.11),
		draw = function()
			if not status then return end
			local russian = require("locale").get_code() == "ru"
			local text
			if status == "refreshing" then
				text = russian and "Обновление таблиц…" or "Refreshing scores…"
			elseif status == "saved" then
				text = russian and "Показаны сохранённые данные" or "Showing saved scores"
			else
				text = russian and "Часть данных недоступна" or "Some scores are unavailable"
			end
			local alpha = status == "refreshing" and (0.8 + 0.2 * math.sin(TIME() * math.tau)) or 1
			lg.setColor(0.71, 0.87, 1, alpha)
			display:set_font("ui", 14)
			display:print_shadowed(text, -200, 0, 400, "center")
		end,
	})

	local function summarize_luck(page_config)]])

	local luck = [[--map any complex data

		--(luck/rolls)
		local luck_board = functional.find_match(page_config.boards, function(v) return v.steam_id == "LUCK" end)
		local raw_luck = sequence(functional.map(luck_board.rows, function(v)
			local n = tonumber(v[2])
			return n and n / STEAM_LUCK_SCALE or nil
		end))
		if #raw_luck > 0 then
			page_config.luck.average = raw_luck:mean()
		end

		local you_idx = luck_board.you and tonumber(luck_board.you[1]:split_and_trim(" ")[1])
		if you_idx and #raw_luck > 0 then
			page_config.luck.percentile = (you_idx / #raw_luck)
		else
			page_config.luck.percentile = 0.5
		end]]
	source = patch_once(source, luck, [[local board = functional.find_match(page_config.boards, function(v) return v.steam_id == "LUCK" end)
		local summary = board.luck_summary
		local rank = board.you and tonumber(board.you[1]:match("^(%d+)%."))
		page_config.luck.average = summary and summary.average
		page_config.luck.percentile = nil
		if summary and rank and rank >= 1 and rank <= summary.count then
			page_config.luck.percentile = rank / summary.count
		end]])
	local table_start = "\t\tlocal board_pos = "
	source = patch_once(source, table_start, [[	end

	local function show_scores(page_config)
		if update_view then
			update_view(page_config)
			return
		end
		kernel:remove(waiting)
]] .. table_start)
	source = patch_once(source,
		"local visible_boards = functional.filter(page_config.boards, function(v) return not v.hidden end)",
		"local visible_boards")
	local board = "}).table\n\n\t\tlocal board_index"
	source = patch_once(source, board, "}).table\n\t\tbind_names(board)\n\n\t\tlocal board_index")
	local first_board = "\t\tshow_board(state.board_index or 1)"
	source = patch_once(source, first_board, [[
		update_view = function(scores)
			page_config = scores
			visible_boards = functional.filter(scores.boards, function(v) return not v.hidden end)
			show_board(state.board_index or 1)
		end
		update_view(page_config)]])
	source = patch_once(source, "\tend)\nend\n\nfunction state:update(dt)", [[	end

	require("src.sync_scoreboards")(kernel, function(page_config)
		if cancelled() then return end
		finished = true
		summarize_luck(page_config)
		local snapshot, updated, incomplete, retained = cache.merge(saved, page_config)
		show_scores(cache.view(page_config, snapshot))
		status = incomplete and (retained and "saved" or "partial") or nil
		if updated then cache.save(path, saved, snapshot) end
	end, nil, cancelled, function(config)
		if saved then
			show_scores(cache.view(config, saved))
			status = "refreshing"
		end
	end)
end

function state:update(dt)]])

	local condition = "if luck.rolls > 100 then"
	source = patch_once(source, condition, [[local russian = require("locale").get_code() == "ru"
				if luck.rolls > 100 and luck.percentile then]])
	local low_rolls = [[else
					display:print_shadowed(
						TS("need more rolls"),]]
	source = patch_once(source, low_rolls, [[elseif luck.rolls > 100 then
					lg.setColor(1, 1, 1, 0.7)
					display:print_shadowed(russian and "Данные недоступны" or "Data unavailable", 0, 0, w, "center")
					lg.translate(0, 50)
				]] .. low_rolls)
	return patch_once(source, '("%0.1f%%"):format(luck.average * 100)',
		'luck.average and ("%0.1f%%"):format(luck.average * 100) or (russian and "Недоступно" or "Unavailable")')
end

local function install_greed_option()
	local fs = love.filesystem
	local options_name, options_path = "src.states.options", "src/states/options.lua"
	local intro_name, intro_path = "src.states.intro_greed", "src/states/intro_greed.lua"
	for _, name in ipairs({options_name, intro_name}) do
		assert(not package.loaded[name] and not package.preload[name], name .. " is already registered")
	end

	local read = fs.read
	local marker = '\tlocal are_you_sure = require("src.are_you_sure")(state.k)'
	local options_source = patch_once((assert(read(options_path)):gsub("\r\n", "\n")), marker, [[
	add_button({
		label = function()
			return require("locale").get_code() == "ru" and "Пропуск Greed Intro" or "Skip Greed Intro"
		end,
		value = function()
			return TS(SAVE.accessibility.ultrasigma_skip_greed_intro == true and "yes" or "no")
		end,
		click = function()
			SAVE.accessibility.ultrasigma_skip_greed_intro = SAVE.accessibility.ultrasigma_skip_greed_intro ~= true
		end,
	})

]] .. marker)
	local options = compile(options_source, options_path)
	local intro = compile(assert(read(intro_path)), intro_path)
	local function load_intro(...)
		local state = intro(...)
		local enter = state.enter
		function state:enter(machine, ...)
			if machine and machine.prev_state_name == "(none)" and not self.return_state
				and SAVE:has_unlock("intro_success") and SAVE.accessibility.ultrasigma_skip_greed_intro == true
			then
				return "title"
			end
			return enter(self, machine, ...)
		end
		return state
	end

	-- Animation Speed compiles the options source itself. Keep its changes layered on ours.
	function fs.read(path, ...)
		if path == options_path and select("#", ...) == 0 then return options_source, #options_source end
		return read(path, ...)
	end
	table.insert(package.loaders, 2, function(name)
		if name == options_name then return options end
		if name == intro_name then return load_intro end
	end)
end

local function assert_no_file_override(path)
	local override = io.open(love.filesystem.getSaveDirectory() .. "/" .. path, "rb")
	if override then
		override:close()
		error(path .. " already has a save-directory override")
	end
end

local function install_scoreboards()
	local sync_path, view_path = "src/sync_scoreboards.lua", "src/states/scoreboard.lua"
	local sync_name, view_name = "src.sync_scoreboards", "src.states.scoreboard"
	for _, name in ipairs({sync_name, view_name}) do
		assert(not package.loaded[name] and not package.preload[name], name .. " is already registered")
	end
	assert_no_file_override(sync_path)
	assert_no_file_override(view_path)
	local sync = compile(patch_scoreboards(game_source(sync_path)), sync_path)
	local view = compile(patch_scoreboard_screen(game_source(view_path)), view_path)
	package.preload[sync_name] = function() return sync(download_global, read_scoreboard_name) end
	package.preload[view_name] = function() return view(scoreboard_cache, bind_scoreboard_names) end
end

local star_budgets = setmetatable({}, {__mode = "k"})

local function take_star_effect(kernel, kind, limit)
	local frame = TIME()
	local budget = star_budgets[kernel]
	if not budget then
		budget = {}
		star_budgets[kernel] = budget
	end
	if budget.frame ~= frame then
		budget.frame, budget.pink, budget.gold, budget.spawn = frame, 0, 0, 0
	end
	local used = budget[kind]
	if used >= limit then return false end
	budget[kind] = used + 1
	return true
end

local function patch_pickup(source)
	source = "local take_star_effect = ...\nlocal star_spawn_voice\n" .. source
	local image = "\tlocal img = args.image\n"
	source = patch_once(source, image, image .. [[
	local gold_star = img == assets.star_gold
	local is_star = gold_star or img == assets.star
]])

	local collect = assert(source:match("(\t\t\tlocal now = TIME%(%).-\n)\t\t\tself:hop%(100%)"))
	local change_frame = "\t\t\tsprite.frame:sset(2, 0)\n"
	local effects = patch_once(collect, "\n" .. change_frame .. "\n", "\n")
	effects = ("\n" .. effects):gsub("\n(\t)", "\n\t%1"):sub(2)
	source = patch_once(source, collect, change_frame .. [[
			-- TIME is shared by all fixed updates in one frame.
			if not is_star or take_star_effect(k, gold_star and "gold" or "pink", gold_star and 1 or 4) then
]] .. effects .. [[
			else
				self.pulse_scale = 1
			end
]])

	local spawn_audio = [[if not audio_files["star_spawn"].source:isPlaying() then
		audio:play_now("star_spawn", nil, true)
	end
	audio:play_now(table.pick_random({"star_pickup_1", "star_pickup_2", "star_pickup_3", "star_pickup_4"}))]]
	return patch_once(source, spawn_audio, [[if is_star then
		if not star_spawn_voice or not star_spawn_voice:isPlaying() then
			star_spawn_voice = audio:play_now("star_spawn", nil, true)
		end
	elseif not audio_files["star_spawn"].source:isPlaying() then
		audio:play_now("star_spawn", nil, true)
	end
	if not is_star or take_star_effect(k, "spawn", 4) then
		audio:play_now(table.pick_random({"star_pickup_1", "star_pickup_2", "star_pickup_3", "star_pickup_4"}))
	end]])
end

local function install_pickup_effects()
	local name, path = "src.entities.pickup", "src/entities/pickup.lua"
	assert(not package.loaded[name] and not package.preload[name], name .. " is already registered")
	assert_no_file_override(path)
	local pickup = compile(patch_pickup(game_source(path)), path)
	package.preload[name] = function() return pickup(take_star_effect) end
end

local function bind_tape_worm(kernel, node)
	local active = 0
	local max_active, per_feed = 32, 24
	local function release()
		active = active - 1
	end
	local function decorative() end
	function node:do_unlock()
		if not SAVE:try_take_stars(self.cost) or not SAVE:try_take_gold_stars(self.gold_cost) then return end
		SAVE:add_stars(self.args.stars)
		local count = math.min(per_feed, max_active - active)
		if count == 0 then return end

		-- Reserve slots before scheduling so repeated feeds share the same limit.
		active = active + count
		kernel.systems.async:call(function()
			local star = require("src.entities.star")
			for _ = 1, count do
				local effect = star(kernel, {
					pos = kernel.camera:ui_to_world(self.pos),
					on_collect = decorative,
				})
				effect:add({removed = release})
				async.stall()
			end
		end)
	end
end

local function reuse_scroll_canvas(source, render, indent)
	source = patch_once(source, "local cv = love.graphics.newCanvas(" .. render .. ".composite:getDimensions())",
		"local cv = " .. render .. ".prev")
	return patch_once(source, render .. ".composite = cv",
		"cv:setFilter(lg.getDefaultFilter())\n" .. indent
		.. render .. ".prev, " .. render .. ".composite = " .. render .. ".composite, cv")
end

local function install_star_guts()
	local name, path = "src.states.unlock", "src/states/unlock.lua"
	assert(not package.loaded[name] and not package.preload[name], name .. " is already registered")
	local fs = love.filesystem
	local screen = reuse_scroll_canvas(game_source(path), "connection_rendering", "\t\t\t\t")
	local load_screen
	if fs.getRealDirectory(path) ~= fs.getSource() then
		local pool_source = assert(fs.read(path))
		assert(pool_source:match("^[^\r\n]+") == "-- Mod Name: Star Guts Pool", path .. " has another override")
		-- Star Guts Pool reads the stock screen directly from the EXE.
		local ok, pool = pcall(function()
			return compile(patch_once(pool_source, "local source = original_file(screen_path)",
				"local source = select(2, ...) or original_file(screen_path)"), path)
		end)
		if ok then
			load_screen = function(module_name) return pool(module_name, screen) end
		else
			print("Star Guts Pool scroll fix unavailable: " .. tostring(pool))
			load_screen = assert(fs.load(path))
		end
	else
		load_screen = compile(screen, path)
	end
	package.preload[name] = function(...)
		local state = load_screen(...)
		local update = state.update
		local checked_kernel
		function state:update(dt)
			local kernel = self.k
			if kernel and kernel ~= checked_kernel then
				for _, node in kernel.systems.ui.all:ipairs() do
					if node.key == "tape_worm" then
						checked_kernel = kernel
						if node.cost == 0 and node.gold_cost == 1 and node.args and node.args.stars == 500 then
							bind_tape_worm(kernel, node)
						end
						break
					end
				end
			end
			return update(self, dt)
		end
		return state
	end
end

local function patch_shop_coins(source)
	-- The run handles the payout. Keep the fallback for other shop callers and
	-- leave the stock payout block available to existing source patches.
	local payout = "\t\t\tlocal owed = math.max(0, ui_money.total_money)"
	source = patch_once(source, payout, [[
			if k.state.current_shop == e then
				return e:publish("shop_done", e)
			end
]] .. payout)
	local sprite = '\t\t\tlocal s = e:add_from_system("sprite", coin.sprite)'
	source = patch_once(source, sprite, sprite .. [[
			if args.ref and args.ref.dice.ghost then
				s.colour = args.ref.sprite.colour
				s.uniforms.ghost_wavy = 1
			end]])
	source = patch_once(source, "special_ref = self.dice and self.dice.ref,",
		"special_ref = self.dice and self.dice.ref or self.coin and self.coin.ref,")

	local first = "\t\t\t\t\tlocal limit = math.abs(ui_money.total_money) + 5"
	local after = "\n\t\t\t\tend\n\t\t\t\treturn false\n\t\t\tend\n\n\t\t\treturn true"
	local start = assert(source:find(first, 1, true), "shop payment start changed")
	local finish = assert(source:find(after, start, true), "shop payment end changed")
	return patch_once(source, source:sub(start, finish - 1), [[
					if need_to_pay > 0 then
						local effect_counts = {}
						for _, coin in ipairs(our_coins) do
							local die = coin.coin.ref and coin.coin.ref.dice or coin.coin.config
							local count = (die.cycle and 1 or 0) + (die.impatient and 1 or 0)
								+ (die.ghost and 1 or 0) + ((die.score_times or 1) > 1 and 1 or 0)
							for side, effect in ipairs(die.side_effects or {}) do
								if effect ~= "none" and (side ~= 1 or effect ~= "bust") then
									count = count + 1
								end
							end
							effect_counts[coin] = count
						end
						our_coins:stable_sort(function(a, b)
							if effect_counts[a] == effect_counts[b] then return a.cost < b.cost end
								return effect_counts[a] < effect_counts[b]
						end)

						local chosen_count = 0
						for _, coin in ipairs(our_coins) do
							if need_to_pay <= 0 then break end
							need_to_pay = need_to_pay - coin.cost
							chosen_count = chosen_count + 1
						end
						-- Drop any redundant coins, starting with the most effects.
						for i = chosen_count, 1, -1 do
							local coin = our_coins[i]
							if need_to_pay + coin.cost <= 0 then
								need_to_pay = need_to_pay + coin.cost
							else
								coin.swap_sides = true
							end
						end
					end

					-- Take change from the shop's side, without reversing a pending payment.
					while need_to_pay < 0 do
						local chosen = shop_coins:find_match(function(coin)
							return coin.cost > 1 and coin.cost <= -need_to_pay
						end) or shop_coins:find_match(function(coin) return coin.cost == 1 end)
						if not chosen then break end
						chosen.swap_sides = true
						need_to_pay = need_to_pay + chosen.cost
						shop_coins:remove_value(chosen)
					end]])
end

local function patch_coin_peek(source)
	local sides = "\t\t\t\tside_values = {1, is_five and 5 or 2},"
	local config = "\t\t\tlocal cfg = button.coin.config"
	source = patch_once(source, config, config .. "\n\t\t\tlocal die = button.coin.ref and button.coin.ref.dice")
	return patch_once(source, sides, [[
				cycle = die and die.cycle,
				impatient = die and die.impatient,
				ghost = die and die.ghost,
				score_times = die and die.score_times,
				hp = die and die.cycle and die.hp,
]] .. sides)
end

local function patch_coin_merges(source)
	local gather = "\tlocal function gather_coins(group)"
	source = patch_once(source, gather, [[
	local function is_plain_merge_coin(die)
		return die.side_values[1] == 1 and die.side_effects[1] == "bust" and die.side_effects[2] == "none"
			and not (die.cycle or die.impatient or die.ghost or die.gods_dice or die.locked)
			and (die.score_times or 1) == 1 and (die.score_times_bonus or 0) == 0
			and #die.block_side == 0
	end

]] .. gather)
	local pull = "\t\t\t\tif not v.dice.dead then\n\t\t\t\t\tv.dice.vel:vset(centre)"
	source = patch_once(source, pull, [[
				-- A market purchase can remove a coin while the animation is yielding.
				if v.destroyed or not v.dice or v.dice.dead or v.dice.hp <= 0 then return end
]] .. pull)
	local combine = assert(source:match("(function state:combine_coins%(%).-)%s+function state:queue_combine_coins%(%)"))
	return patch_once(source, combine, [[function state:combine_coins()
		local combined = false
		for _, head in ipairs({2, 5}) do
			local small = head == 2
			local value = small and 1 or 5
			local count = small and 5 or 4
			local function eligible(v)
				local die = v.dice
				return v.coin and v.coin.value == value and die and not v.destroyed and not die.dead and die.hp > 0
					and not die.rolling and not die:points() and die.side_values[2] == head and is_plain_merge_coin(die)
			end
			while true do
				local group = sequence()
				for _, coin in ipairs(state.player_dice) do
					if not coin._merging and eligible(coin) then
						group:push(coin)
						if #group == count then break end
					end
				end
				if #group < count then break end

				local centre = gather_coins(group)
				local valid = centre and group:all(function(v)
					return eligible(v) and state.player_dice:contains(v)
				end)
				if valid then
					for _, coin in ipairs(group) do state:destroy_dice_or_item(coin) end
					require("src.entities.explosion")(state.k, {
						pos = centre:copy(),
						strength = small and 0.8 or 1,
						screenshake = small and 3 or 4,
						flash = 0,
						hop = small and 100 or 150,
						push = small and 200 or 150,
					})
					local result = small and state:add_coin({value = 5, pos = centre, nomerge = true})
						or state:add_gem(centre)
					result.dice:text_pop("MERGED")
					combined = true
				else
					for _, coin in ipairs(group) do coin._merging = nil end
				end
			end
		end
		return combined
	end]])
end

local function patch_score_hud(source)
	local bank_button = '\tlocal ui_bank_button = self.k:add_from_system("ui", {'
	source = patch_once(source, bank_button, [[
	local max_hud_integer = 1e18 -- Keep the integer formatter within LuaJIT's signed range.
	local score_gap = 20
	local score_margin = 8

	local function score_text(value)
		if math.abs(value) < max_hud_integer then return format_big_number(value) end
		return ("%g"):format(value)
	end

	-- Draw from the center of the box using one line at the current font size.
	local function draw_hud_number(value, text, width, height, shadowed)
		local font = lg.getFont()
		local print_scale = display.print_scale
		local limit = width - 8
		local text_width = font:getWidth(text) / print_scale
		if text_width > limit then
			local compact = ("%.4g"):format(value):gsub("e%+?(-?)0*(%d+)$", "e%1%2")
			local compact_width = font:getWidth(compact) / print_scale
			if compact_width < text_width then
				text, text_width = compact, compact_width
			end
		end

		local text_height = (font:getHeight() + (shadowed and 4 or 0)) / print_scale
		local x = -text_width / 2
		local y = -text_height / 2 - display:_font_y_offset() / print_scale
		lg.push()
		lg.scale(math.min(1, limit / text_width, height / text_height))
		if shadowed then
			display:print_shadowed(text, x, y, text_width + 2, "left")
		else
			display:print(text, x, y)
		end
		lg.pop()
	end

]] .. bank_button)
	source = patch_once(source, [[
			display:print_shadowed(
				format_big_number(math.floor((self.shown_pending or 0) + 0.5)),
				0,
				-font_size/2,
				self.halfsize.x,
				"center"
			)]], [[
			lg.translate(self.halfsize.x / 2, 0)
			local value = math.floor((self.shown_pending or 0) + 0.5)
			draw_hud_number(value, score_text(value), self.halfsize.x, self.halfsize.y * 2, true)]])
	source = patch_once(source, [[
			local digit_count_mul = math.max(3, ("%d"):format(self.hand.points):len()) / 3]], [[
			local digits = math.abs(hand.points) < max_hud_integer and #("%d"):format(hand.points) or 6
			local digit_count_mul = math.max(3, digits) / 3
			self.pos:sset(display.width_scaled * 0.5, display.height_scaled * 0.85)]])
	source = patch_once(source, "):mini(self.maximum_size)", [[
):mini(self.maximum_size)
			local available = (display.width_scaled - score_gap) / 2 - score_margin
			self.box_size.x = math.min(self.box_size.x, available)]])
	source = patch_once(source, [[
			local pad = self.pad

			local gap = 20
			local corner_radius = 5

			local ty = (self.box_size.y - self.font_size) / 2]], [[
			local corner_radius = 5]])
	source = patch_once(source, [[
				{format_big_number(self.hand.points), -1, 0xFF00FFF6},
				{("%g"):format(self.hand.multiplier), 1, 0xFFC474FC},
			}) do
				local msg, direction, text_col = table.unpack3(v)
				lg.push()
				lg.translate((self.box_size.x/2 + gap/2) * direction, 0)]], [[
				{self.hand.points, score_text(self.hand.points), -1, 0xFF00FFF6},
				{self.hand.multiplier, ("%g"):format(self.hand.multiplier), 1, 0xFFC474FC},
			}) do
				local value, msg, direction, text_col = table.unpack4(v)
				lg.push()
				lg.translate((self.box_size.x/2 + score_gap/2) * direction, 0)]])
	return patch_once(source, 'display:printf(msg, 0, ty, self.box_size.x, "center")', [[
lg.translate(self.box_size.x / 2, self.box_size.y / 2)
				draw_hud_number(value, msg, self.box_size.x, self.box_size.y)]])
end

local function patch_bank_timeline(source)
	local splash_frequency = "local splash_freq = math.ceil(math.max(self.points.total / 500, 50))"
	source = patch_once(source, splash_frequency, [[local distance = player_target - start
				local bank_total, moved = self.points.points, 0
				local splash_freq = math.ceil(math.max(self.points.total / 500, distance / 32, 50))]])

	local interval = "local star_interval = math.max(1, math.floor(k.state.points.total / (20 + k.state.encounter_level * 10)))"
	source = patch_once(source, interval, interval .. [[

				local first_star = math.floor(start / star_interval)
				local stars = math.floor(player_target / star_interval) - first_star
				local visual_stars = math.min(stars, 24)
				local spawned, represented = 0, 0]])

	source = patch_once(source, "local after = math.min(before + chunk, player_target)", [[-- Track movement from the start when a chunk is smaller than the displayed score's precision.
					moved = math.min(moved + chunk, distance)
					local after = moved == distance and player_target or start + moved]])
	source = patch_once(source, "self.points.points = self.points.points - (after - before)",
		"self.points.points = bank_total - moved")

	local splash_loop = [[local ppos = self.points:points_to_pos(before):saddi(-25, -40)
					for _ = 1, math.min(5, math.floor(after / splash_freq) - math.floor(before / splash_freq)) do]]
	source = patch_once(source, splash_loop, [[if math.floor(after / splash_freq) > math.floor(before / splash_freq) then
						local ppos = self.points:points_to_pos(before):saddi(-25, -40)]])

	local star_loop = [[if not k.state.banked then
						local bank_ui = vec2(display:dimensions_scaled()):smuli(0.5, 0.16):saddi(0, 32)
						local spawn_pos = k.camera:ui_to_world(bank_ui)
						for _ = 1, math.floor(after / star_interval) - math.floor(before / star_interval) do]]
	source = patch_once(source, star_loop, [[if not k.state.banked and visual_stars > 0 then
						local earned = math.floor(after / star_interval) - first_star
						local visible = math.floor(earned * visual_stars / stars)
						local spawn_pos
						while spawned < visible do
							spawned = spawned + 1
							local through = math.ceil(spawned * stars / visual_stars)
							local amount = through - represented
							represented = through
							if not spawn_pos then
								local bank_ui = vec2(display:dimensions_scaled()):smuli(0.5, 0.16):saddi(0, 32)
								spawn_pos = k.camera:ui_to_world(bank_ui)
							end]])
	local reward = [[k.state.stars_pending = (k.state.stars_pending or 0) + 1
									k.state.stars_from_banking = (k.state.stars_from_banking or 0) + 1]]
	return patch_once(source, reward, reward:gsub(" %+ 1", " + amount"))
end

local function patch_overshoot_stars(source)
	local loop = [[local star_overshoot_stars = math.min(star_overshoot_bonus, 200)
							local star_overshoot_nostars = star_overshoot_bonus - star_overshoot_stars
							for i = 1, star_overshoot_stars do]]
	source = patch_once(source, loop, [[local count = math.min(star_overshoot_bonus, 24)
							local represented = 0
							for i = 1, count do
								local through = math.floor(i * star_overshoot_bonus / count)
								local amount = through - represented
								represented = through]])
	local reward = "\n\t\t\t\t\t\t\t\t\t\tstate.stars_pending = state.stars_pending + 1\n"
	source = patch_once(source, reward, reward:gsub("%+ 1", "+ amount"))
	return patch_once(source, [[
							end
							async.yield()
							for i = 1, star_overshoot_nostars do
								state.stars_pending = state.stars_pending + 1
								if i % 69 == 0 then
									async.yield()
								end
							end]], [[
								-- Flush the pickups before the reward summary collects them, even with Fast Animations.
								if i % 4 == 0 or i == count then async.stall() end
							end]])
end

local function patch_run(source)
	local ok, hud = pcall(patch_score_hud, source)
	if ok then source = hud else print("Score HUD fix unavailable: " .. tostring(hud)) end
	local overshoot_ok, overshoot = pcall(patch_overshoot_stars, source)
	if overshoot_ok then source = overshoot else print("Overshoot star fix unavailable: " .. tostring(overshoot)) end
	source = patch_coin_merges(source)
	local args = "\t\t\tpos = args.pos or self:coin_spawn_pos(),"
	source = patch_once(source, args, args .. [[
			center_roll = true,
			cycle = args.special and args.special.cycle,
			impatient = args.special and args.special.impatient,]])
	local radii = [[
					local a_rad = a.coin and coin_rad or dice_rad
					local b_rad = b.coin and coin_rad or dice_rad]]
	source = patch_once(source, radii, radii .. [[
					-- Keep each coin's center outside its neighbor's click radius.
					if a.coin and b.coin and not (a._merging or b._merging) then
						local small_coin_rad = (a.coin.value == 1 and b.coin.value == 1) and 18.5 or 17
						a_rad = a.coin.value == 5 and 20 or small_coin_rad
						b_rad = b.coin.value == 5 and 20 or small_coin_rad
					end]])
	local restore = "\t\t\t--set side if not-null"
	return patch_once(source, restore, [[
			if v.coin and e.dice.cycle and v.hp and v.max_hp then
				e.dice.hp, e.dice.max_hp = v.hp, v.max_hp
				e.dice_cycle_effect.done_hp = true
			end
]] .. restore)
end

local function install_custom_dice_merge_compat()
	local name, path = "src.states.load", "src/states/load.lua"
	local fs = love.filesystem
	if fs.getRealDirectory(path) == fs.getSource() then return end
	local source = assert(fs.read(path))
	if not source:sub(1, 160):find("-- Mod Name: custom-dice-mod", 1, true) then return end
	assert(not package.loaded[name] and not package.preload[name], name .. " is already registered")
	local predicate = 'return entity.coin and die.side_values[2] == recipe.coin_head and die.side_effects[2] == "none"'
	local loader = compile(patch_once(source, predicate, [[local value = recipe.coin_head == 2 and 1 or 5
			return entity.coin and entity.coin.value == value and die.side_values[2] == recipe.coin_head
				and is_plain_merge_coin(die)]]), path)
	table.insert(package.loaders, 2, function(module_name) if module_name == name then return loader end end)
end

local function patch_tax_audit(source)
	local debt_buttons = "\t\t\tlocal left_button, right_button"
	source = patch_once(source, debt_buttons, debt_buttons .. "\n\t\t\tlocal debt_fish_cost")
	source = patch_once(source, "local DEBT_FISH_COST = 50", "local DEBT_FISH_COST = 50\n\t\t\t\tdebt_fish_cost = DEBT_FISH_COST")
	local navigation = "\t\t\t-- gamepad nav"
	return patch_once(source, navigation, [[
			if has_debt then
				local function debt_has_no_payment()
					if debt_fish_cost and (state.fish or 0) >= debt_fish_cost then return false end
					local yen = 0
					for _, entity in ipairs(state.player_dice) do
						if entity.coin then
							yen = yen + entity.coin.value
							if yen >= s.bribe_cost then return false end
						elseif not entity.item then
							return false
						end
					end
					return true
				end

				local draw_payment, pay = left_button.draw, left_button.click
				function left_button:draw()
					if not debt_has_no_payment() then return draw_payment(self) end
					if self.hovered then self:hover_anim() end
					local hw, hh = self.halfsize:unpack()
					lg.setColor(colour.unpack_argb(0x80FF8C00))
					lg.rectangle("fill", -hw, -hh, hw*2, hh*2, 3, 3)
					local font_size = self.hovered and 11 or 10
					display:set_font("ui", font_size)
					lg.setColor(1, 1, 1, 1)
					display:print_shadowed(TS("Take on 2 Debt Dues"), -hw, -font_size/2, hw*2, "center")
				end
				function left_button:click()
					if s.done then return end
					if not debt_has_no_payment() then return pay(self) end
					take_dues(2)
					s.done = true
				end
			end

]] .. navigation)
end

local function install_module_patches(patches)
	local fs = love.filesystem
	local read = fs.read
	local sources, loaders = {}, {}
	for name, patch in pairs(patches) do
		assert(not package.loaded[name] and not package.preload[name], name .. " is already registered")
		local path = name:gsub("%.", "/") .. ".lua"
		local source = patch((assert(read(path)):gsub("\r\n", "\n")))
		sources[path] = source
		loaders[name] = compile(source, path)
	end

	-- Custom Dice reads these sources before registering its own loaders.
	function fs.read(path, ...)
		local source = sources[path]
		if source and select("#", ...) == 0 then return source, #source end
		return read(path, ...)
	end
	table.insert(package.loaders, 2, function(name) return loaders[name] end)
end

local function install_coin_fixes()
	install_module_patches({
		["src.entities.shop"] = patch_shop_coins,
		["src.entities.dice_peek"] = patch_coin_peek,
		["src.states.game"] = patch_run,
	})
	local ok, err = pcall(install_custom_dice_merge_compat)
	if not ok then print("Custom Dice merge fix unavailable: " .. tostring(err)) end
end

local function install_star_guts_background()
	install_module_patches({
		["src.entities.guts_background"] = function(source) return reuse_scroll_canvas(source, "net", "\t\t") end,
	})
end

local function install_tax_audit()
	install_module_patches({["src.states.tax_audit"] = patch_tax_audit})
end

local function install_bank_timeline()
	install_module_patches({["src.entities.encounter_timeline"] = patch_bank_timeline})
end

-- The two bundled font subsets are kept in this Lua file for single-file Mod Manager imports.
--[[
Copyright 2022 The Noto Project Authors (https://github.com/notofonts/symbols)
Copyright 2022 The Noto Project Authors (https://github.com/notofonts/thai)

This Font Software is licensed under the SIL Open Font License, Version 1.1.
This license is copied below, and is also available with a FAQ at:
https://scripts.sil.org/OFL


-----------------------------------------------------------
SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007
-----------------------------------------------------------

PREAMBLE
The goals of the Open Font License (OFL) are to stimulate worldwide
development of collaborative font projects, to support the font creation
efforts of academic and linguistic communities, and to provide a free and
open framework in which fonts may be shared and improved in partnership
with others.

The OFL allows the licensed fonts to be used, studied, modified and
redistributed freely as long as they are not sold by themselves. The
fonts, including any derivative works, can be bundled, embedded,
redistributed and/or sold with any software provided that any reserved
names are not used by derivative works. The fonts and derivatives,
however, cannot be released under any other type of license. The
requirement for fonts to remain under this license does not apply
to any document created using the fonts or their derivatives.

DEFINITIONS
"Font Software" refers to the set of files released by the Copyright
Holder(s) under this license and clearly marked as such. This may
include source files, build scripts and documentation.

"Reserved Font Name" refers to any names specified as such after the
copyright statement(s).

"Original Version" refers to the collection of Font Software components as
distributed by the Copyright Holder(s).

"Modified Version" refers to any derivative made by adding to, deleting,
or substituting -- in part or in whole -- any of the components of the
Original Version, by changing formats or by porting the Font Software to a
new environment.

"Author" refers to any designer, engineer, programmer, technical
writer or other person who contributed to the Font Software.

PERMISSION & CONDITIONS
Permission is hereby granted, free of charge, to any person obtaining
a copy of the Font Software, to use, study, copy, merge, embed, modify,
redistribute, and sell modified and unmodified copies of the Font
Software, subject to the following conditions:

1) Neither the Font Software nor any of its individual components,
in Original or Modified Versions, may be sold by itself.

2) Original or Modified Versions of the Font Software may be bundled,
redistributed and/or sold with any software, provided that each copy
contains the above copyright notice and this license. These can be
included either as stand-alone text files, human-readable headers or
in the appropriate machine-readable metadata fields within text or
binary files as long as those fields can be easily viewed by the user.

3) No Modified Version of the Font Software may use the Reserved Font
Name(s) unless explicit written permission is granted by the corresponding
Copyright Holder. This restriction only applies to the primary font name as
presented to the users.

4) The name(s) of the Copyright Holder(s) or the Author(s) of the Font
Software shall not be used to promote, endorse or advertise any
Modified Version, except to acknowledge the contribution(s) of the
Copyright Holder(s) and the Author(s) or with their explicit written
permission.

5) The Font Software, modified or unmodified, in part or in whole,
must be distributed entirely under this license, and must not be
distributed under any other license. The requirement for fonts to
remain under this license does not apply to any document created
using the Font Software.

TERMINATION
This license becomes null and void if any of the above conditions are
not met.

DISCLAIMER
THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO ANY WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT
OF COPYRIGHT, PATENT, TRADEMARK, OR OTHER RIGHT. IN NO EVENT SHALL THE
COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
INCLUDING ANY GENERAL, SPECIAL, INDIRECT, INCIDENTAL, OR CONSEQUENTIAL
DAMAGES, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF THE USE OR INABILITY TO USE THE FONT SOFTWARE OR FROM
OTHER DEALINGS IN THE FONT SOFTWARE.
]]
local scoreboard_font_data = {
	-- NotoSansSymbols2-Regular, U+2190–27FF and U+2900–2BFF
	{"ScoreboardsSymbols.ttf", [[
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
avaqr1ZbV0dWV68ev3rx6i2rr1h9cPXfV3+7hl0jromvaVuzeM2WNdeu2b/m+bWqtYPXzlx769q/rePWNa9bue7mdc+s+/4s4SzP
WZPO2n3W6+ut69vWX7T+uQ38BueGqg1DN0zbsHzD5Rv2b3hxwz83BjY2bRy7cdXGCzf+ZePnG3/dZNsU2dS0aenmTZv3bn5p82eb
/3u25ezIlpItfbeM3TJ3y9otT2z5x5afzuHOKTqn7pz2c84859xzDp7z93O+PfenrQVba7cu3Hr21qu37t/6+tYfzjOc5z+v5bzV
511w3v3nvXM+Oj+6Tb9t4ra52y7Zdsu25y6ou+DDC7dd9PT2vO3fXfyvSwZcatvh2TFnx8+XXXHZjztLdp6/84adn1/e9/Ill2/a
pdtVsWvmrr27jl0x+YqXr/jlyrwrt15531VLrjp41X93v7D7pz31ey6/2nq1/+pJV59/9d+u/u81oWuGX3PZNY9e8/q17dfdfN1n
19ddv+H6e67/7obYDZNuuPiGfTccu7Hxxmtv/OEm902Dbrropidu6rx59M07bt5384lbCm/J3NJxy/Zb7rzlnVtNtw69dfute279
7Lai2xbcdsFtL97uuX3u7Yf3qvaO2Lts75/2vrL3uzvsd9TfMfaOOXfsv+P1O8vvvPzOI3cNvmv3Xc/dXXT3A3dL99Tfs+GePfe8
f2/y3lX37r73+Xulfe37Fu7bt+/Qvlf3HbnPfV/yvqH3zbxvw32P3Xdkf+n+YfvP2b9v/6v7f7rfev/c+//vQN8DNxx458CPoC0l
Yc70ALoLRjnGFginU1XJhNNhVy3PC4fzAFAxdQBgLE+eOBNfxy6FkVEAq7WGtbEsmiu9gNIoLb3wn//85zqswXznf6Xp6AZ0jTSL
YD/xIPozWEDAuiyyNj9r+9OWLUi1Zs0Q9CA6ILVJQ5Q4R+Q4PGtLIoQqOo//VepE7BAY5w5KQ6WhvTDZWL+NTa5Zg1RbtpwGk4hQ
EuIgVur86/HObkQ01h6mE2acUAYxYsk4BIvY+fzzW7bMWYyfWVw8qXPepN6x0hlLJC1aklu2PD+neBK+alLx4s4GJb+pkJ8R4pRh
qLuMqFI57E7xg/Sw6IQRW1LVmfSQuh3XDlvx2WR9+3sbz3p7TE4qA8m/qiqdCkcyTlLnf9qSzmTSW4ZPHD9EP+K99eveHa0f98Xq
5Z8paRZAmgikCYTDaUgUTDdicKuqkklHMKByAAKV4MHgOiHk63i5zZUIetXWivjZXCBsK3IXBC1FRdwQZ1XF3v79XCqxKrG3Mu20
FobfqK2xcayjuvaNcKGVUXLr09VqSdpq27ac26sWn0a3sFbQgBg+UoYjYcI7mUaccRixQCvBKaJbKjNLJrqttupEYOAZTQUt/V1F
zZlMWaOgrp1SX3pmespNiUC5V3Cy5SNqxpy9/s5UUpWL203qHlDSOgpH0h4s0ooSVELSM6i/09+3pqa03xmD/JWZgSNHjWp0cqlx
teOWLd2XqVI51d5yf+Wtk+c8VFevz6nBYoIzmaiiVZcpw7QqgxACmCnVTtEREOTqDCa5YMhcVJBXZIWaO7u43M5iPj8UsDms5SVD
SM3VVDs4zl5TQ2rOkU7sdUeMBQ6Vy+Y4Y29FlbN3XQJDwv+5UJdbetVltl9Br8LZLqX0JtpHncx7YP/r1UfPDyQSgWBlJXJSJxhI
kLjMFegD3Ad0ViYUoI1SRcsGxUHq2um18F83rbZ22hU10+vqp9XUTqurm14DOSdPfMi2gn3RBjyWAToChKEbcTIBLGU34kgCuC1V
hoMBIzx7cKY37idHXrqosXHRpSNH7ljU0LBox8jmVROTyYmrmrNu9ZRMZkp1zRmZzBkB8j4bj7gtuRGJuy4btQaS9aIu+Yeo66ql
36cslEqFAH6fqu9oPAAqCz+B2djdME8g/dgSRChoiSQtyYiQfHEPciHXno+e7jh8uMOD7kcu6UupHTyHDxP7QZJR4a1gUaApMxEU
8VsiCIkWv4j+eRAlFqLtC6WXUaJNeq9NeklFQqQVC6WjKNmGQm3SyxRDIz4ONjqKIZT2wx8SMhGH3+FHn0ntJMdjhw8TT+MeaY/0
5WGg4+mTcs4g+LOE/BYBCehXyJNm9TjN5EKUVC1EiYPSy5C5B4JQ8kLIune5eQQltiT5TNACf6hV+lLOr+NpKLcL3S+1/+sw+T4p
b4uI4C/kh9KjSDKb085sRm0qqAQ50NOGEhdKL7UxJ5UbIVJggRZfIHnLOXrI1+FG2gTScKDkcO/cQ0iw+KHQUHy/JYNegVzk7Eg+
UOuqbCNceKHcDEre7E7IWwM8KOedRihNsneQmu+ioJy29isetABa4AqFDqgTqJrhHYQhZHpOXERrUcs4qDyS+SfpCPnTQcpDlmBy
j8xGezq/Qz/vISn3rLwcpmEE/UWXe8YRdoKaZXNwGWSJ2YUNJSOsjNDfA6O0+pOlxwjSJumTph5o8blLO2OAuqkJUPfAbQGbRg9K
kxaCk09S/DnEfnOoYw/SfLOn41Auufi5Q1L7OMB8KIuVDQFWM8yjSe/JEKxi0IKSGRGIzvajdesI1nXr9kgH2jdvbj88nXaplVi9
juBd13kU37h58+Hj92E1dK1uvEawynkVarOYSW1Q3D1quCuDPZKb5nAst67lXEi1yNlk61zmhlHADbT9MoBc5gZHJJnlh2Cyq/Qr
lXTjGnGFwgp7PHIuco+6Fur4vzJnkR4l1zDpVDKdtF9lm+7LwzIXzezmNehjlNlIDTDb2RbsAj7XEq0kY0vagjqcJvQlHR+9an91
xEUXSb+gol+2o+3SCqSVjqCWgfCRR6Gj7AV4Glg8GD4DnSpCVLFn3um8Cs975yCySt+pf131q/Si9CIdZWz4BFhxYbgOhTIh6En4
hDR7rLSmA00eaUus+W639PoyGm8o+zjW03gZPs1HeGwa1/kSTo5D+4Y+1u/Ffo991BNbJhKKhNjITR1o21h09f6Rtt3frUlIF8q4
ZrJ/Bgsz8HgoAloBoAO9I+PhRIeRQ31VumDMJl2CltmLA1pVycZLd5xdUb5px6WbZqp9zfV2Z7PL0dDsUedXVUTcLMe6I5VVcqk/
YJ/AZzFFZFSRx7SMPwDqBlFnqpL+iOwlgwnolCoVbhCL86MZh3RmTYXRmO9y1aLrKmMGQ15ctJd5kU/6oqgsmF/scFWlbVaHvago
qtWURx1Ou6M43+2B5voukE/zZerYR3AhrRkqwnj8UOd6MJPguveL3//ht2McXHfwB7BRkdqdT2uXtLY1G0/kobGTCuBlRCwdPf63
UKKxaPzQ9c+t/2jmc/QDBQYMTnYX7kdTO5k8sGYBDuC7dBJ0LQcolCFLsscfXv+ng1Zx2Jz6cRcVdd7m6R9PNxSPdG5B0S0l0yeH
zJlLB4FfejsX5Fr+BNvAYq+ivd1mC1r2nfX992d5wIwUk96SBsk1wuNL8XSZCxDhgnduR5lxaH10HE88UenccXK82awdVkBJPFIr
UFoZzcdfE5w9MYVCdJjDl0Ji6W8EDR8dhzK3S38b14sunqUlRMHvz/oaCIuhh4GsnlTZ6KiVzCLg0fosqh5UlWI6Ek+W3pKxzAaq
vu5dQpYnw+6kaBbH56SclMJsGb8EbBoZGylkFuGZtMauI0hpcWkp1mMbrP1o5FLQ+qUFIRHOOrc7EZVcmH0KjwVZQajQYL8/BOql
9DV7SeeD6PvOFEbFqFh682vmFHH5kF+Je/xd/KJkzsb9mtLwF/ZhvJPosKDnouSvv7Jba8E2OFu6mpang70GXwvynvAo9DPoVOkk
zFQIV7dI9/Tp59NbBmQa0Hg0tmOaLeSOrHt/2LBpx+S6SEHaGSRtJp2CKUZSrg+Y8yQtOm//JjQajZXuku5oyKTeXxtxh+zTjh2b
NmyYXDOt6J+sgfId5Wv0OAzqxX86gKcckLwydpa9HY+h+nLab/HLnA9zGPSpNBzttzZsuWrSpKvObmQ3o5GbJy/razNa+y47Q5bb
n7Pz8HKQlyYqMS1UYhJVjrT+A1ppFbpQexkKSe8tQCbpB620Dp2Xfz0aeb30iPQIYbDYIx/9b3i8v40HSnI+yEe1UpZ0xp8RHXwo
IvgFP7pMuvlZdG3x81IxevDWgDTjHvQYO/2CB9sfWZPZu6vfzSelj/gjpHM5hExI9It+/HixNPNZsBEfefZWacgMqfkedD3b/uAF
059Ys33X3nE0/Ynn8Id4vlKOSDoYgdpEfCjkgCKhi4fvmwzm25ukDYSDQJ1VV1eHp6Cp54OSdPzHSdKrJ2GA1sgk0xmEFAwN0pHJ
+4ajETkYzkdTp4Srpb9JH/94fBagoDiOsmvBvq8BjYXUZiQDJUEOPhOBYgh+XGOUKppHjsRRLyD8/sMP7Z2fDRiAC9SzB227cIv0
re/ap58evmzZqTBlIpkemOq9nW+PHNmM/m5ETbmYtly4bdBs6UffcwomwoX72Ti+g5YKZiZ+B1EfYX7is5jRdQcehhWANumAtObh
A+iS4ePHziMCa97Y8dK5Eixbwc4XZjL7D3Qcxj0fzH7KYK2hlunDNMOaBLQyGa6CAtDmF5NkMgvMa8ShZCRIJrKncvhkJgjT5x5f
+Ae1UX1kvXTleeeh+euPCEaNZ/j4aGzc8M63CzqaXb6WRadypPObOwqq9PCVNnR9TVbZGwf6H3z6xYe9LU1OVdHQlvz8lqFP3Gx2
tJX3/PrPzbMabp7ZSP9pPyxmQ1BH+aSXZzIRQYiExAwICqczmUhkYCgCvyD8euNQPPP6fQg/ujteZahcl9Y5daKPN4Utu83Fj64Y
ylUsST1WtiSUsRr0qOGiRltbrOOQ3M/PAu7+gGixUGu0zpKZdCRIKg5kEdQPjO2Puw6uly7p+Hnhwp870LL1B13RBZmqjrNUqWk7
dzhVzh07p6VUZVNCwalMDsVEH6kCgkMZUcxEImleFKvAoAN2GjDLYHf+qN2PStK+62fioTcibN4dK+R9IlDdsKQ4MnBJ2WOpJRXc
0BWPPnaoY2a4fnsj0su4OXYB3s+EADeoH1D8YCAScooZovFAhRBDkyDAg0Cm3wLSldlVRvWUZsQMmf2iuazUoho2aUIpF4pwKkvA
zT3G82quoX8c5i2TH1alzlVHk6IKZu3jLuzLuWqqbLvzqgrjAZrvNPZTdBQ4jfJWhlcJwKjQDGk/lIgnlqesZoD/YTZInakmaV9N
MlGLRhb2cSHWaFIXDp9aMXpj8TRNbEbQML+6eY5bnNfsHl9piE6JagKD+uerK2cmc8sYUfS5CFE3qJ5FSszLlh4RXhDmFaAycY3K
XFZmfrFsavAE0zxFbVTZyxDDcTz/GOcKWlRcJMSVTpjEqcRETH2u6GMfngyadGm/xkfNYbEgk7fbVlUrcv23j1LJViamgZ0A67N1
1FJC7QUZAQS/AHSQ+g5HZK3PSUxZHlYEChSrAjUS0Vi4LVzRL90yeH1h+8iiEdFqs1lUl9Q57HWl6jybdUBqbqM3GmvKDG5J9yuP
FGb8/gHlZYMCgVRD3F9eneCQ1qxxaPUcx0ab+sQ4jjMb8zWcCmOcqC73x6OpVK1X761NpyKU3ip2Kw7ASqPME910hpV/CASdlait
Mo20IqlEwJcPqB5SPqS8fHhhqMaiNqkEq0nQmF1mfbCgsMg/ujIx1DekeoCj7oyWIWdkqsqGZGo4HIpFy1weo9/mcqpYjtcjtiJU
p9cn4vECzNWlh5QlRrWGY8OGU9oGsH+FXRfV0HsDkGmGKM1JQoYI1sgE2NjkqhMVAx5Y8IByCEqngsGAANUenJOy9+tnT30ZjJoq
kn0TaeA8b4F4vmgyievdOpOuyZBO9E1WOPNdlgFlrvC6dWFXWciSqvZyhT51vle8QCywWQtcG90cX2sp0XurU6JLkNvZxf4bN4HU
VGij2kcq6SfUebBMXi/qKG0yceRRRalzenXOFIq4fIZ+bqdJ70sb/F6366DdZLY94MprElRpn9VobXH7/K5MYdnOioGucm/GZJ8c
9GvCrgqXP5T3tMNp0Iv2p/MHGMJBbdjinh700FlbGGZJCdDHdWSsgV6a1GAyARMRmYgJeBIZ8YaSr87tuOmhoT9IzzzUeQj/5Ycw
UiGVdEw6hoqr7vlEevOeqk9oifPYqbhRmTnAKGzDczpfxKmjeetRyXrpO3lMylrUTrKmgcVMsYKNupS4lwZy/KPIOzo6dlvkftce
dxLGUUM2T89kpm8eorgn5VCc85K68oi8hIuwM/9Ynrh03kMXtbdf9NC8rDvtjs2DBm2+Y5ri7sh9R9zinJfUZXqU0/MbeZ6+gKcv
2e9jt/xe9Z2MHD/bhf53sCO/UlknYZdau7GclAParuT9h+rGf1rqO+t/s9llDkVPAnZtDu5uXF1Je8YULUr2ySzvsq5Tcm3R6Sj+
7UqXrv9NjkUzTt26eaeqf8upKx/NOE3FU+TUKseY8HV4LeB1M1EyevXCnEzDF2VNEHUWP5RlbtPS0RUVo5c2NS0ZU1ExZom0X2pe
2oL0NWe2FjcvHyR9yA9Za4Lw7HvqooES17JE2l3cembN4DWtnPThoOXNPfMPnCr/SLYjwgDlZ9NBmn8OXnDLABNBO2jtEB4FiiCf
paYc8poIuSGgaVAXgVLLkpY/krfFnxUBMACC8hDszrvvElIHS0ahANe6ZjDFvGIBoOWkk4oeQoEcCrk/mHeC2I4sMvvYQB2PnFTu
JrkeB64guFtJ9baYckjrS6IVQXm7SURBQiEc8MnhJhG05AATZuKw8+gUUgMWNGHBkrWoBAvo++C1wUgWQRayKoceH7Njfl39gh2j
xly2sL5uwWUra1fX1h705hkLUXVt7Zp0uvOrpDtQt2DHmLGXLairX3jZ6FE7FtYPwxt1nVdqNHi+rvNWXGsRJbvGpoug78JS+bDZ
00dKV6NZbTMrJzAwS8/SKcB8RwQ7bAT28WRgxjIQdk2Ng51fc2DP12rYS8YgGGSTCVBfFTepuLzi+hVX7PUs9Hrm/+Bzsld69GQs
FttfXBz/vLQ0Ko2JxeLo+Xg8GozFY52tpfFYczwew9dCSGcZ8Z0JETqvyMaSxioJ7wck+OY4hOfH4sSJx4ZFS+PwNl68QnaK41tj
ymeb/Ayvsp4hkTj5i0cKSeJea111f2St66TR+3fWu2pnDYvHh82qrZ1N3Nm/v+5VQWNnU4FLbI89qGz93+kkvYUIKCImSGf9n+mu
rZtaUzO1rnZadfW0/w9laKmeBhiqqykG2X7yAwqhT4FryRy01/omUEsWigOE1Hv8oMjT/0DGFy5LBAKJih98mYAcFsx4Q0m/vDRL
sW6Cddwx0K42slIAa329yg0H3b6tHFFJ/kdWVI7YhN6UiqvlgIoRCfhmcniChR4VJ6Oc3xL6nfpNsi5pxaANU9PpqRsGZd36ee2l
pe3z6hUXBsfjXyZzIxC3OicGdWntoPmUAiOZ79og/2A272Q2U8gxeRIO2Ba4vZuOLNau0RHNlzHC7gooQ5KUKWmhgtVPytCFLymt
IGlxP0I12p7FJ61Y0EUk6qIR1mRsWaK6ycwOqF06BprfW1nL6sVAlUPh6G6yujTjLgTFWd04m55qGZQOqo/oFDocXfl3Z1ss5wc7
LWWadeTsKZCaJkSzfvKWREPzsxmNYkhshTodsY91U9VFTHEuFUQrUuJ2lSSnBF2U07jLuQA7Q9mBgOOSGraw/nIx7Mw8KqlpW2Xf
050/qmwMSYOulWZKM5WY0kx0LbpOOpPyfR+8HV8h245DYDsGm/506VVUhuLSG0eP9kFx2fPLqeLCknRX3F+yUdG/Txk348/BK1m6
EJ8irt/fRUPnh+jfWSJ+Yag8W8752em0hGTHL4MiGdEGwCsuLv7ggw8aAI7/W/GgvfAlaT6QP9Qj99XuutLR2iIoetcYuvbVV1/t
VW2vvPLqq2RuxjJ92M/RQtIaGdg0xTaxNzf1QaXSa1Cm7neC/DYEMofGOH4RO77i+B00YuhTwi1nSB/DWd6/ETwIeizsCy6VPma/
PO6iu+T7wGlMmkca3rFfyhnQ8w3ZN4L8Dhal/ZCqgb3++Iwu7DgHuyDjD5G1SpLH0U8/lfMJwYEYyl3HWROcoWFlyZXE73P4/c4i
ylfZN4Ii1WC6Cu87B+OdnR00VggWFRRrrIjfhxolK8aBtIVM4B0WezDkT8BD0B+Ah70rVqDjK1ZIsOm4vV3i2tVr0Y9r10rGtaGR
6MjIkZJ2JG2f7jx13bnayIIZZDgTT+689cBRmncTniyNBVaC9eTkiR/ZfPzu72o158Oe+atgfzzs1OmphQR/x/1ftRrhd7Sc5O/k
P8rn8+Pz/H7/XV5v4C6fL3hnIOC/IxDw3Zl90Vl9ss+ffUIrIcksSDoHQqRBuWl3B3y+AAF/r8/5Pr/fR+ACeBUgcH4QsBA4PwCo
CGyTk54MZLWyR8uZyIhKWg/5qZGjC0grjsBbOjfmAm1PXLlRenOj9NZG6Y3Np8dH+NiWAxTfxo33bNx4N3xv2kRRlfbMAOw2J2Mj
erqXCQKvxIFbksAvdcAx/eVcWNg5IeSADYBX/MRFOf7c5ywAVUCLQhT9R+Pos3Qn8dJwEtLZuXEjZnNiZmtC/kB9KJ63sp43Nssf
OufILZO8SuyW6Y+kURCBAZ1PB2GfpQM2bjocsBEEv18qDXsAz37yIFq+ecIDnbc+cbd0lZLpoAPoT9KFDx7avBmq7IwD0hi08J5D
m5nfzgdMuIIFsrJkoIpgXxxY7aHqaJug5QefxLMfkIZt3hx+AN0pXXX3E0pOqAatOiRNwHNgOp2G3NDdBzpvOXSPtAtyc+fkpqK5
2WhuBYwf5lTFsMKSgDWWaqaB6ccMAM12ODOKGQvnWCZDL5cpgtWDTCQoRDJBnrgZ6vJpAb4FWB9KwzpFRgZehpPeiUkSISnHgrdC
MsInIyKtP+ny1JwBE0YZRnuTs9ENE0caR72WnN0plZfjLSWdxyZMbMfJ9mET90ycOME3YcIE1Apf0vUVFXhLuYTGTBiOK0e0jydv
DxW2jp1wa+HACWOXp1J4S2Xr2Hjn0THFf22LyBywLr1vwpjRvtS+iaPH+FNbysphxeC1CRPa7MPb3K0TxwPaVyeQz/gJFZWV084o
Ozx2wgjt6JGmtgmTJo2feKh13KSBAyeOTSRTs6ZXtsbhE5Gtrd/BqPoFHbuIRD36HZGfZCz+FypF/1TGLXgTITx87I39+/917Fho
P43B4AvoajPESHaNBWOlN4iJE4/tvCsEex1OH6/z8Oniqbri0WhYn410yljIr8Tq/LkrHtsjV50Sk4x3VD5A9J9/Rq6fswkgpR5i
DoXTs+fCjhqSxiBr/6QXE+XZ4h+Kqzu//eIL9P0X0pEo+J9DZV9IZvS9dKRHSk02JeRG1oMhPaSUjpC4sH3niy9o2iKK5ovTp0xn
U0KekA7SdqXUAqrTpSQSlUofmpIQ90V3SuqV67AWX46vVtq2q0Wmdf4fdnZ+XQueG0NY3g3bFZPGgzj0LcWxB70BJ7J64kA3S5eh
eunZPeCZQo4BUxzZmDIOdDN9S98w7Hj8CNFhYAU9CaeNduJHOgdSDeR5/C2cKsWkB6MkfqSKDUkdTM80fuRHf5EWwaLeI0zPNDxC
+NvOgZCM4JS5RknF07xCfjm7Th++RnqAZBqFXTU4BwfZ/2vRsJB152Lcr/MJQsAi6QE0DLX1xkfoyJIidaBhnbMg0ZUn4wOqWItC
WBQwwimqyykBBxR+XY8H05gWhUbWkrMvNgmT3aLOn9Df/yn6fKLo9+PBnQ+F0KvSbvokij6ld2SxUBxJkPVFZC/CV18p8U8Zy6Jg
74pEa/p6fBdIAEzajYdz0tejwbf1DC/F+K7OC+DNrbfJfJV9w9M0sJcAknXuQ4elSpJ45cpVvWOVYhZ2lFAkIYh0623SF9+sIrkX
Mfugrt+iudtsRVfs2ke2xPR+Y+GLUAzeXNErnPU/cgV90TO8FKNhZFPOvl1XEHq73/A0l0gyAhl9e984mlfo4MlxoEyZCGQpHT94
kGQ7btz4k+KwfiETJNnvGncfxHnnYO8YpViA7aeUkNBBIOXb+8bL9b0SJNYLhE6QafiCzrvw2JUgwVCXLKP9hMhEIrZ6httkKXhX
15suXAhZKK4XyEu5lbLveJoTa1EyK5bqIT/Jip7NkbMKjyjCmLwkWRSfHAcosMlynbwlDvpOqu+dH1DD+ylB5K1MFORL902cmAur
YI8pEjtXE2MQjD+CMrdDvSw9IWW3JFLek8106GDxY8s8y1CFZ5lH+mfl8IqKERX0W6p9Eu17snMxhKNzIYb0ajH66rXX2sDrIXFH
VwyvJBHp97XF8JGOQ/gy+L/vtdfkVlrPfgB3BpAV94C8CkksF0BLldxRBcVVCShxYkBl3KKubC0tbYlpY/nBEs6Wdo+Z7LSuf7pv
u7lqVEW8tUIsDPlMerNtysjAuKAsx/6Nf8ALmRJ59wko/yLZU5EG+zAYoQRyviKTScrL3MQsRTZaWGDf/BRP2AQrx1aLb2As3r+x
nK9sKx8wUmvSjtqRSnP2Wm//uDMTDVoCostospWhUqExFctrH5Ef5WtquOEtLUVWMeUpYmG+CIcuiH78PjsdTvSTGVwQWqEO5k5r
4NTxDjgx/CCc132ZeRfuifqR+S+xDHfLqWCOn8/x+3P8wmnC6WkJULJgE1BGJCDSvQzKawH2U2REQSQgwE4KcljgNIgQNf9F0lXd
VkCyAwAc9jQpcklN/oEiQHgkkoT6ztMajVqAuxRX+q/iwdsVz7nZN6MVz18vvtRaNRa1N+kasd3iSOZXFrhWLFywMlWRn4JZMW7U
NbWjsVXWi6W5WVzqLI5/rV45uN4fnTRm7MSYr7Z11afZGHdkY7QbrVYjwCWKK12cjVKUjfIPrZpV12K1Du+iATmg7x2g6x3QOXXB
nGQkIlhUpaYy1MaPjhQ5nOnAqPHjRw2IOIoio/k2VGYqVVmESHHFrEW49SQEn49uq5toMlhqA3VNTXWBWovBOL6xbTT6pHfMPrQA
OWDqHWNVsa3GmYnRvbEnfmWr4QYRB+zCqYXT62fLKxYZesqJ7r0g/4KKLE90hQkqeS8JeSYHoWgQK4sYsjVDJcCuA+KqgPuqSBTZ
uExWaKroM2w7kXc7QU8kiUgu1D7+pb1Pk2guzxTaKgoKKh1O2OigG25Nh9x19WJ0TDis0UgfawzpSF66zKiLlNq9YZ7n1I01U2qa
U/bWaJjXWNWxwRFHqSHPPmQgbw8FqqfWlA6Os3mVJl1ZmcEdVMXsFTrBoTcYMRvQlyRKhuBwXkFxPOTu18dubqqsbIFcVRr7YEdh
lctc09/TsBCOBuaX6LWecpuhLGkVa5N6WxhWmXDn9zVTq+vmugsbLakijMsSBvOIuFnUTi0aODwF+ZaVDCkxODX1JTo3TO7M/kGG
ahfGbKHaog5EHO3lpYNLFO0M7lF4EOZnTBLqhbWJrEg3a8CmIJHW0UeefqVSZ+zDt5Cg8qjDekuRrbowZkAMOtMn/d97vJbLawrl
b5poh/tV5BHuEOBzUQ3ewYrQnllMAs2ADEulh9/SE1zWoK26keB/VRqNH6yWPnjPmRws47LKeUQ6z6MWpY9Bsfv4j55Oyj3DhR5o
307s19vbh19E3IuGt6ybnEpNXteSdX2lpT4Ab24ckqYyNxJxES7zksjeMnKPIkh9dhvcI0ZOKPhA9tcwLXBzwRS4k2EFWKkuAIn7
FPOiImmJFFTJ0ugkr0i9wJrw4M/6ezyAnz9dpFA3Iv6U6LtD0f8yNp0SF35GZTCUaQo4vfRcl+/FrK9FbbBrK6Papjw8SjDCOQTD
GE1jnvRoV7DU2eVFvu4YqCiL4fjXWR8q6/IVq4xG8Gml/5xuuBwOw6XQNVxKb2ST4jOyPlavE7TaoKZCrT7ZM1Qv6K2auF8zPqQH
YcKZdQOpNxs4+5TvtV3pfSejRDpBoyvSVFg67znl4M22NTfHugdvzJ+MQtYr2IvhtkUN2fEd8ttsft4Wen6BJKH6pctRrQTTmy8t
qPFeNEa6+17p6RdkK+7f2bfgdi961qU7lZARwZgSEYLimyvhuMKYDRsg0ZfLpdeeeuqp9v2vtQ9//UAFmvgoWiFtf1S6/cOBO3e+
u+yHH5bJJxgYdjCeB9zdBreLdJC7X8DymQ7SnbF0Mxwc9VQ5RGWrnHxgNkFHb/qcSUXIYC6Sk7NBsI6CeRQ26NqJOU6OIdDDIGnC
lkQw07MhEfkJVAjg4F7reXcYQsY8s+iLCWrBhRHsdrWHTKP3zOm4+kHOVOQsbXcgVywasrkgXoNemqu/foWtUKstsEt2r85hiThL
mt1cAy4tqzSbVHn942LU7ND6pINFdcFgbShUFwjWaWz982pSJkdhscGYbxiiDeUbNAYO88PmV61ZyWMOnvKD+iHehqDPnKx197dp
NDabBj0VRXBg+6CK01otLKfVhDx6g96j0XKsxarlVC8F64Mkk7oi8IDckGt2PlMPN7acBXraLriD4w64neUQuUk0W8eZTLaG5Qol
gq1Lb4Pahsqlu+p61C2bgHPOkZS8S5FUJFFxHYJDJDtboSbJpjunzU9P/ULVg4nNEaTfdjoYdjWNrbfqngBCYKOs0+knbQU+MIv3
ah4epEsaiPEr7l59OCCKfU3QWKhhUKz4gRuX3PhAcWxAI3aNLMrzhg0NBmmuYVKfOEJzNC6z2aXVkm/NHIRKGv0edu9lS3buxZ4i
PAPoDRUYDLsNhoJiOI37i9KstbGWaLQlVtwcjTYjY53Hm0xryzufqizXViW8HrQ8p12ROqqukdxRTY3G1hwe53ZUFxjzDK1aOHYR
tnu3bNq0xWsPVvmD+tb6fr6C0eFmpWFXWtUaVxvsGgUzBcZtLo3aqpq3eMlclfRkSWx0SbwxMBajxkaEx4aaotGxMTSDcoK0IEtX
MdB41GRQmRxms8OkMpg+Ay6QeQG+J3FaLUdAsZexGB/ubX073LkIj+u8E9zKejxOtj90xfN1x7QFyGHxKrpBupHNiEZWUHWl/tai
jjUm89RV7oLmAnHQuMnFxujo9ha3VkHb+QNb35622YuQc0ZV+eKOKYWG0mUbN9aqeuVny8lPVv2pht+Vz7rogQPRA/dH74f/LOr/
ZgPgDQMnEJInjrEBuK9N3t8wEe7x2QE3Dd0NIybV1agOQjhKpPOPU4SJpwhjlc26aTrFE+12MdM1u4Mz1HTgJEMgnfVlaHrCuAJN
77QlquTtvQr72+m4GKL7VANEj+TTsryDb3IZgApNVOuDRT6byhDwmy8Ff9ALfr/ferjbb75hfIfX7FKbzKPWDuq4QURY53eWpZZO
9a2V3jNWVc2amakyGp0a24joxIqK8bGRNo14uGZgmdXoUlsyGwe3npOwWjPRYjSjT9/KKDCi9HV5i82GxRKzo6Qohf7j8FkCPn+B
t8qgC9sKohGfPRCwFZi8+fApN2j9FncwUGj35ithBZVaJczm7fyqskSs8ve9wukxh7xaqwaptNXphnEaOPOzRq+x6eFj0+gxzwlq
0azWqDVWh1rgeOlOs8duKvXUr7SaLOazamobLJarVKlYvdVZn7xKq4sFg5OrsVpon9ngzFq5+mIHrALDWJa0ZcjAxMLRy9J33y2V
wuj28L33oj3r10tzylHbjBmKXqqkkOPTqHIcOsod4y7DGVjpmZk9VSifIsxu067K0MMBsrzMVPX4J4xBthxU0UshhCAc5wiQ8SfZ
pUUKdGu1rFsG8dBIv6hOF9JjZNDajCZnYf+gr48lHqqLe9pC9goRFtONyaBvVGlJY6m3qNAOuorNXTIwvmwtWqLTgDafbxEEU4FD
o7K3unw2tdrqd6kM3nyridNHjTajxsSpXRZXoZNn89wBF0wpeJbFnBqzZpNR5/E6nGqE8qaltqWDJY5KvVrQxvoODQRa+8YE7Cof
NCIQGDGojDlVrUSCtPh0CMiW3NnjXx5GSE0p9z6oaCCdEYG4z+rZMHg4wlntGoYQkgyvyaxdWjKwxG3TFmjsUPB433jpKF8waRQs
vFhhDw/zxOuKSix9fMH+hU6T0aY1IawO6XTRvp1fuPxWtdrmc7XaVRpHgUkQLPl2qCqdylESTG9LTcuDk6BwwCNfZzSZWazmMMvC
AQveFXDnsbyzEKpLzZk0UHlRPWey5nsNlWVyRZS7sBDr2xoIDO0b0wpqPVn7Cp34krsBrKeNcOPZA8w7zK/IieKKrUZmG1mOZMIy
z+SwTNdmf8owVUSJoRwToTWapDYLKivCVJDIU1YyFFNugkMkcHxErOqyhihaDRUu8uxWqW1BpfpNJkQkt7CSF4zByuSY5kPpo3kI
CYVwWi4ahxhTAnJM0PATdNosm1jIW8AciMgvFdGn0BUMkkA8vH00K1RqjXGzs8zlbbLMqG7wDg84406j1ZjwN80pHVhW6M+zqN1O
ZBaNVYNLV66bGm1aN6+oOWg3aRxqZ1HEU1wXmVYTqDKqzchvNyVSES5fH+DUnF7UeX28x2T0O7T5arvb4jEiFaf22ng1q6vwiH70
0ul6T+dlkQoD4jRcYZ09kLL4jKE2T2Uorwh4rbDFI1gMzrDH3r+wss6IeKvaHLEVNFTaCzkNb1RrzUWhwuYSZ7pUI5iMGoOrMehI
xPVGA8v7G7xhr9VepMZak0dfMDgmIIOrpFQnYEvKKKo1KltpUIQpdEtRWIC84eI1HZwnMeQVhJx2HmFkaWwNX1kTKHUE3GXe1OqS
scDEgksMuESjhcNarC3IE7Q63qXXCHqeV4XyjCY2T+AxDvIw+Jt4wapVWbR6tTls1hsKT9PPUVhl4eAWNUFdEYdMQUzwgs1mMbMc
KCfWrTqtJaDDZpVRh7BdpbXxdgfS+a1arc652GHRuF2CTm+w8yYPzDNUvODUO6zDtGatrlBn0sKMTFeIOV0h6TNTTyzGh9ivoM/M
hJsJ34J7/DRwjxH0mUiaXsRDlUpgORAGZEClLJdO5QgY+kVEirxTGBxbVdY2mMyep5ENfSSWU/kWhYSsldL9gDnDs4KYTShIZDZX
0KQpIjiII1D+VeRaROkioiwG5UzpQS/ZS3cwO8ioLyMiBctkiRLJXTgRJVU6rYQSEmwBeqkNFEPlyO5dS0WIiCRbxXZSFvjf2CZ+
2ga1QmsHCx2C1prTkkojR///cRhHuHRwL2ZQeGRuDjdQ9rid8N7JLGmvGly2Yl1m+KhuKQFD44xMo7c9SKWEIUmkxIDygoDbqnY7
sMllRB+BJC+stwVBgzTAIEE6rrmJdlyz0RnmoWsv8hjDtvyGSkcB7bMaS5HD1ix3Z2k/CBanIAajhVSwBKsMWcES5nsKFkNAESxe
Q0/BogcRNTfUHEReM0zkXH0CzsoSnUkPEkAsaAHRUKIVanJlgCwWOk8Q0dN6Kpn0m2OMMgoDv+aMw91dRB6F5UFYoIMB7RHyCBzJ
9pRe/KtMliFMOS9HJXfGw9J7l4JyB6IYiYQPUxEvwrnC3xzQUVX3SJKUzfHZfpIdsJJAbiI7vgRIl6AxsuML/ZdTZsfEiNxxaG8i
4xP0FOVAHe3tcIpoRWbdirLBVUaXCTvcaqs7UFA+oHROkz9psBqBh4Lt3sbMDJDsrjKnOW7UVgrsqOFRvV/0VOhYNW/zqjkVMngt
brs6X+sIGEwe3ufViXpghIA+nw+nEia7H5nVhqpgzbRIXXFhNCgKTo3JHmwOzV0nNZ9OE8FFfNhpNAuelkJfk7koL1TpGRY2gPEy
aKsvhE6KDBVDHEUWjdrIa7gCR2VDgS1sUVt5mIFWFjazop9n9SZdSaUz0McFXGYWtCVpZ0mL1mVAQmxwgd5j0mJ1kd3qjbgcpYGa
K8OtjbDUjHi7M1SQZzBznA6BrNBwQrioBeZdYrDUptKoRWPKggVdaUmAM+ihG6v1WotKaxV4E0wg+SDGvJDHmox5IRXP6wWN3sXr
tEJeAYgGzFmMogusUQIok2NLVqe8ZW7/aZQmFLZaiShizRabTYDuCqKIj1eo4RihwFnWggDSWv06BHN/m1Zlx0hnVJmxLmDR6hZb
HXqnwKu0gs5j4u0GsLu53BqLY1ihjsOFOt4oaE0w2IBMyRlj4LcWoM/8nfke8aTPEOttl3WXGDWqum27IpLPNFIGi8jqGh0j5C6W
ppYK0anKympFuRKyChNYNhQdieCQr5SjihtcSOBwVHXre4o2RLTCZFZ7yk4kiUpHJtYQSswg2dEoq1fRVQlZpcpUpUgYfZ0dyuRB
CWiLJDKKpkn7Fh0nUVaDyyhTF9L9VN3DI3xDrAfV+lO1HBp+Kk75He5yn4Y3/hf+kv5xyka37jwNlwADPdmLHQrRuFOwmirLh2xG
o2s9dVc9Xj3D0uTtlg6j2zPrVpaCQBHNyOlWW/L8hWUDiUBJGKlACQz3NlTDHblmtbEqQEWCJ1LkVDuoSCiat66pt3AxehTh4jf2
FC5chAoXnjUY9fGEI9gIHd0Ip35LoaM3F4r+OJUNhXYiGyLmrGzob3cUmbUze0mBsNdlkDaCkGkLGX2WVMBeB/oqB0ImAmLIYKFi
qI+lCI65wS86nHiGnYk/glubn2d+RHlwk0UKjYMbiP8Pbgb+Av0H2rMWn40fxx/BLTzyfYaRcNdAQU22mVR2SMkZWLomy1l7CdWo
5EGBHnWLKId4u6yP3VOYromMQx7WFCTBiKoLLT0rRy4WlG0rSViNpSwvz0KRzPVOZeQJBhU9TCRKJPQosCuSfkIIpVM1pbOpBFkv
k2fzct6JjDzEEn9XCUlUxZQkygOwQMqUitCxkSelk7VMUProIJn04qzptA+GFGJCVMn9l01kNc9sX5VJkvXVFJhTKZFyb5ellNzr
TZjiJ32Y3H9I5oMiFQZQSpVcVmW1u9tklQxkm46uYUfILY2koDJlGUEQyzGdVmZgWmnCJLVs+urSgUnzC6qsuKSH74l8rSJHyFPZ
qS49SO6gK/RgUw6XYyFCrMSCPCMWQAjLXkfEhMU+LFjV4A4JecEfdm/QRX64/EvIJMQIeOGCLoEKWCGSVlQIAdafYf1BBBBI2xJ8
hH/EDP0TM3IZoJkTymycXFgQCVfJk10hq5aDBhIibU3PlJPyyPjt5G5Jgc7OSayIrGKQ9xGZqTLEai4fPw/SBvnK7NP7olGHzsbp
9HkGUQuHFwSNAGczNA69zqk1e1zuiF/nNxsdCAz+VjPrXdC/zywfbwdByjkNATFUHLbrHZzGqtPa1SynUgtqq9WDrHD3hJa36lzR
GoPOB3NRFjaROVWcxosCJT5vcQgVgqrphmCMnegxwaxTu4y8TW+2B/LUnN0gmOBqHJPDisHS16DWslwBJ7B6jgSqDQ6ed/lEk87K
G52CSc3pjgiGfFPQqjfoWBUGGcxy9smN9ZMdLKviBH3QHPT6X9KZ1Ygz2NG9eqOKVav0cBW3L5jHIrEALkNAZGogpOwcD/e0w5hg
8NptPmvxwBIVzCE0JrVVozYRsSzA2GBW6Xi7RjTp800eszMYcIEDcxgVBwo2K0A5WcFV4NGr1UYEw4vg1gxojvrzo7a8mFWrdr9g
DbmL3fZIvl/6xqtVcdiodepMdkFt0eLy16NFyKJz2HXOPJXVdL3GpDOZYf7KqrQgp7XaeYY8vVOl53UGvZ63aqxgHQNbPIIy6AWj
1urNi7idWGWCIGwSYKsE0vFcoRmIULO8HgYQFQ/rdXrWqAIVw6jhVSoLq1JpYMzVsAYVXNcu6OCYPyzDqUysWY2hJjELVQW3xsM9
ZphT6cGYz8P6D4wGLLzSaXQGnRHsohqVVqW22KXnQbjzZriWSQCqBJvOGQAGsNnDLtaBvgYeMRp8ThvMxk2wuGFWIT2X7+Z5y+cw
OoAmyXEaFdLqYARSCyq1DUHZtKzZqtaqG/KcbCRgcZthl0e+Id+Y53W5RI3IGaoKDPkGgxv+9XlWVyCEHHlmGGt4tRY785y4vi5R
zeUXcLA2L+iM5sqQz1Fg15NhV9SbAV+5qAJ7MxAlFrjderdeC9d31CJHvsUIKdRavqCQZz1Gm15nN/gw6wsQkySn5Y0WPFonCsYC
mJEZzRaz1aVVCzA2q5BFtCJDYYEnD6k8wCwGDvjBzApqrdNqNZt0BvDoRJ41tUENa7QazGKNLWAzFhriqYq4zW5zGPIMGp3VYlUh
b6mTgzVWMVFo1BfmVzgLDWa1RWNR29Q6HbSCAFZA2vB6MnfGWNBo1FIy1CfqcoJCwmOIq7brjGA81eh0WpWW42HSbcc81sExIbXJ
ZLKCag9za0GvNfAw6wUv9FvOGDaa9NB0Kk7FGQWrJt+ZX+BFLT6v2W102fU23uzMCxrsLqPb7PX5yWoNcBL0JY43a7UlnNEDCpIA
c31QvEa4NEKB1+mzCE6tBtr7cg3PIYgMJgBCMccStcsIZVTZgFxeo7UUuswgl3m4clkFC9XQ/hwsVWDgQiAarFxsHq83c3k6DEpU
HiuyeaiwALmxWyhE+Uhwo3ythzeo1LxKx+axTkQ/+TifzctjXQ6didXYwIAKXcHAa4wCsYDxwGgmYatGCyQL2J7nwIBfzVl0NnUw
X200Aeca8oU8sBBY8yB+oQlKwmlZ0Hc5TwGGVhW06hkcoj0QxBKnAnM1iyBAw/NZ2/0C2D/oJauYdPxF8rYu2OysbLSTTZd+x8cN
NQEf8opwlEVajq6trw34pJdtloAfnVUZLagtQs15FXq7sb4iXFgXkm53+rTwQH6fMckgNoZ/oatH5JxQfzgldIrz4j33hbDKBdJ8
RL4Smu+xwy0iax8QA+1ru2BeXf3cC9raLpxbVzf3wraWtWQbyFrYBjIplZ689t+jW8a5Q+jggYg4rmW09FKsvq44XlsfGzVgkiZg
cwZUkwYgkqz9ApL8gnaCppSmBzyQvnnA2slJNHTUpdFr9X18LBus118bveSh2ni8liB6ObZHpTWwe2LZko6C30PzwHkJ+SzUSnKf
T3bNVYjIupm8mCHrCbysQyTD3TdmK1twqJqBIkQBIvs/WFAuMkQpIddki/IeuQy1UhCLlnx6llyFJCt77HAXW9paWtbi7FMyIFad
EPq2B/UNU6uPf8pWT6sX/O1N6lQmNrC00TGwBOKxKGqJJxJxa1EkXhHOhIpiN9lD0VC19Ex4UKE5XlveWmpdby0dWlZTYq5vb5xZ
4J55L68RY0PKIoH5bKwlXjfKIjoXNzema2fUwUqAq25GbbqxebFTtIyqi7fE2Hn+SNmQmKgBu1ieK+CQXrGPyaDQQNHjsQ8Oo8yY
h/Ld9mjpoOKSaLSkeFBp1J5qSCX6yCcIf2Et8Btd8k5JOOkJ91OTsxRguYdTE7AbHxaug46kmBOOSo8d+/bo0Zf3Hzmy/+jR4qNH
Jx49qiEh3x7zHSWBL5OQiUfpvo0s9h6YUZxEPqYkous12Xjk3jIbXLfJJtmQI2QjJ5fQVLX0Ikqpt6lRQnpZvW7hQg150qKU9KJ2
G3lX3aGc2jPBL+PIOHqWI4hCP/549Mcfv//iCzVxj/54jPxEJPw6TH92CF6XPWlhgy0DvAIz8JedLhmwbvHiz+g/Ob3ZM41JTpXM
TYmiu1E0N3FX8tOk5nMw0Hy7MChZy6n5k1Lbeuae7EVBDzQ5iH6LjiyervJTJN1V8Efo6MKRUxNdaHIQnR4T36tUubWSS1AXJtUp
MIlk9zUcZDkFPhyQMZFrQ3si7YGWo2cxTfC7h064/2Io/FYQE6I2btnSIXYtygtZQ0r2hWwoIa+SXQb6k14JyhTHIdtB6EyG7v1N
yBedr9PpuKKicLVbO7SgIK/gEo2BXHvmKSgRtW6vQQc7iY7CGI5xocdT4oAgnd7lKpx217OJCdVVA0eMOK95YXT4wKqxiybcuimW
DFoa+vSJxSa2WtjlQ4vrGzPpsXHki+tcjsLagppYqK2/HUcnw2YkT0OybGgc3uhFbW1NXSTc3t+KY5MD8KY+VTasePukMaV9gw5V
bXGysBDISRTXqhxt/avbY7QXfosfgN9Jy6d3h0WCLFkMyRlbxKQYBIC97spGVUUoU3swuRcvMv6/JTyu8PnL4x7TTsNVmm+GD3JJ
y/sv7luXNDgdJUNKi5pTuqLAwr5foWkqnQp0HV95md9Thte31L7hatnSt6N/44LgFDHjK2kt8VcHJqXq6J4NFf4Kdugr+yZD/8ut
7pcM2jCtqmrqxkGDNk6lbu3M1uL40DNrFPfP3jK6HVJF4+TEHZQTibp/ofsrybZJrhdFfX6fpshptnl30zdw47RT0TdYoe+z3nRm
pm8YcGo6s9s7u+jFOfR6T6bVlnNnRc/6Sk/dWCPjKDupfpCxaxsp2wN//OQc2Jwc/L+V2wtKbij4+9l272JFzAwUgV8BuZKc9bLJ
EgdFiGTBOW+EbomSlSAkEkSDWMyfQP6o5Vi2nqMI2iMLXrZHLF1PqdktLUl0RVKfMsXJUlHJICvbc1OYTpaCvaRfV3aUQhhH8R34
xWx+CC7TJunglmQRDsq/5sSlnRfhMzq/AY8T7f868c3VVVXS/YmvK09Oa4M0JG8WcAwm8TvfwGcMojjQ/spvEtK9JOk3lfKNxSe+
gt+Se53u8YygUBruP+YdjTq4ivhb9IpO2odg3w3qXw93qVqkT1u8UOOtJ55ir2Ntf/BeuJ/HX7OiX78V14yfcDVxr54wbOvMmpqZ
W4cNPY+45/XJfUfi1kLg0NxIhMruPE++Zat3DidhpL0o+5sZ3pN/NeOke2pyf0WjrqKttLStoqytvLytxy9qFJe3lVUMK4N38E1P
OAPbVOBOuElgEmjIF8Nv5v2ZgZ+DyLlqPJFdklYppncwMWWITVQ22cG2OWorjCjWJkFepIK7imELnQB7I2EBgFxT6QQ7GaxRkPhk
M4WM1ikSsz8vh8E/vRQS7As8/eWWiBxCA/mu33KhJkuRLpGLciA1gZIMoF7vn3V/KjUHbqsdsGmOPzFr4sTZ/Wo0nDlRqXepDVwV
UjtZ1i6C1WVohzlPk2+z5msMTnVHK4tUFrMeO/Qorba4Nf4IHCJBNX1FmLUWuhBX4Neaou580W6yYSQW6izSB7pCF48sTkEoLjNo
PQUqrcPK62NR9KY+FtNrvEa+wKs1lhcLApi+WFehdJGtqhS2JKm50sZAkwOB/SIU+8AUC2tYHon9PA1leqwtT84a//+YexcAOaoy
bXiqqruru7q7uqu6Ln2/32/T09e5z2QymZkkM7lMQm6QEEISQkIgQrgahUCIbriqwCIKKqIgi4DIjywiuuqiLsgi+rEsi6z/ellE
F/2U32X3Y5r/OVXdPT0BvO23//cn07eqU+ecOufUOe953/d53q37znqgVi1tHtq6m9yLILOWMMsmstAOUZvPcjgMisHRqEMvwxu2
hu0cfHxoo80U2maCBTqZi5lVo9N59kaa5kIhtyEomGUawe4tkZCBj4dMFqMoOz1WYyDCGZ7gYnGrUO+Dc4gDGogYL9bqsonnKIrj
TYkNXnssBDW+ZDH31kRLNP6GOZm2Gu2sVHV6LHwj4PbkJNZJUjtZvia74Uln8ZQybj6je+m2d5rj2H/NIV7eqZhr9iGa4sXvtHo1
tK2Y7hBBFJzEFZMoHPUdWMvZpq55BmH3hbRk80V+6teRnRj5pR0zqVoCVj+GX9pPfXdKtpft3enejbII/ZhlePnkkAW6FIvEbThr
37zVZfFC8TK8fGJEVryivNHOila/Kv5tRASV58s0FzWaqRvjUBtGuU9GOTpOma+yMnHK+n/7rSIbsci/sMqWiOCiussin/G6KHvs
srlEABO9rMR7OJel0bC4OI9NspSum5u7viR4PLJYp14UI3CjzvN8PiD7bk7GOWfGAxtV2sVFP8vFk7QnLSTzdDL+XtkJYjcl7oAH
N5/yaZLCor+pn7DBtT1OKWHJ/MFq253uhZK4oW6lL184SgUGpiE6FVfmZ/q3bo3FKhXyIg6paZy+hxqwTOdjg9HYQKwwZXlsdZV6
T9ofSKUC/jQ4C0j5R2nClBAHW8EM+v0sxEk8Cv6R6xA38y/hq/oJMrsQ1/VqixCW6KDJ3HKSX2lDn4I6nqdkxnuHNB3RpnN60fXF
RTKtacZ8Yo+HU2oNfmTEOZ7YAwChJF5lYA9OkdgEDSg4alDMN2Tqxfvfd+TIex/cesvIe9935P57LrzwwsEbNm68bujCiy6+a9mh
3h07Tjt2/LTTtm8/Nro/t2lT/uzR4X35LZu3XlIYHM7lhgcLroBN9bijzoDNY+fk5OcuPBy47FPbtt55aeCii6l/9QrwbF846HEI
IO+JOA0L/26QHWnqL9PN26PRf49UKpOPTlUqHm91xaOTlcp3C4Wh4aKKf4WRoUKhJjojxWI0Go0V8rGo4OQDiWTAwUO0xmeg4lfk
gF9R/CJcN3jeAtWSxc5yRq75FWRzZbQWCNSiVyKbLbtt9l1QB9rt3BlWy9E9FtNu2k4bjXvsh3eb93DGPaYDewx7sJPR+/NJ4CQJ
w+8kWCd2IjLqpYi8ejWisd6g9ennEHn1S4hz+g3EN31KXz3Qc0K76wT0HVNe0jek5969c9+pb9uX6+feuWNb/aponfkO/cr+F4bD
e9/3wBfe2x4NF9zbGgzHTnv7WLh4KxkKxQEyFIbyMeie3fGY6va4I28bB6yycL7HYZLtdLbv5GFwdTv1py4NtkaNUSLJ33XUUIcw
bCqVqeaNGDbU1ejw0UJBUYvasIlGC0tHTdrHOwKB5JJBY7GQMaO/v+OIYeGTwZ1hsBqP7nGQAWMyLB0wL+Gaq2K4phpbHGUGKI1/
7yizd80aMcwaJLoqWSku6jmCGL/HEff3+necM5jFJ/5tU4bSGVadCe7ks8RARnaStTZhNQZFEMRd2iHWWMNPYj7VvuMrKCtr2jfy
edIUMfGe4vbtp1199WnkfWRffvPmzZdp42HrZZ05wY85QY0KmBNsVjm1/VMXB5znbMrtrJ3xucNS8KJPUZ90mzhG8C5coQoOennB
4Iw042mHTH0snW7+bZTyRE6eGSi6PRdEi6RXyRyQ8kPzH47pvar4A7IcwFTAOmwc154KPhnsT/DumsRZonU/n+gPruahi95lt+3d
bbGewWV5erfJsnu3fY/RKLJ7zGftNu2xGfYYgNfrnguqWNfnEQP3XEiNl2E2OIYo1tci5vI9iL/8MKIePwHk9JPvPBP8iZ2mn1w8
+3v7LNXutHfos/9aZ3cmgHfs67Pzi309UIziobcGRRFOD2537Pd0tZPntL7uO7mrd/+Z42PpHPDYOw4QPPfJxQGiP/Z2rBTA7drw
4H8y1MD4aIgWThsfjdDi+EDj6wPEQcaHwdQ9Pm77M4eVhmgmCPyLe0qIZr0JUuKBlpf5n4KQT70rEt71LqoQtoVsp/7uj4Wp33AS
Jj19EgL9tDbcPP4nIcdL7wIT//TJqPCrU4oGAie7tiNw7p9p7Z0LeBYne85d5I9QNf6IpawNjdYXqeV5wmj+HB17CDlI2pmKtFuQ
TbU93tmUfkRr1I5PAf0vvstXKau/416tLFyzyAAxlTZ7qexUNjeVtfWWFPFVUEHIoi1UDmUmjMnsP1m3WRYq9OkcP7EsNyjznMfj
lWS3Y3QoORo3GFS26I1mD9APfPSjsf3OAzx/wLlwfJFEIsBnJjPIORJwnTIAHgkq43Qxbi8yH8hQyaDjUk/E2zxNXuYdnfAErKrP
F5LkcaN02pb0iiyMpYwcqBRXEpNXT6X5G+Y4IiwRHHIEOqR+cGrNg0trL6K9H8FcdhPmsr/S+B+ehl/qT3t+27OAuEgiFUBgmxq1
jJqF79CZ8Ie6DFFSbkJ09Hva7BAn44vZLgzy4mG2G42sdvA2JwOYF1HExMbU+bakmPpihvUu7PE7fDf+uRV8G466U9nKH11B9V0q
FfvfUcE/rQXh3c0HTABR+5qRNtb5V4sw7HILOv27RbD1CpieaZq3a9fc3E7qp36lX841b2NtFL4FOOoBWPpZLd21rM1sImefYR0W
ts6F4Wmxpf2VX/hV5yv91J9an+a/LdZhpqtuN/1R9bmhU3Lz9k7VvvhfqM4f3zz0iJW1BowECj7QAW2PLULFh9oQ8JEu0PguG8z+
8P7ndIQ5L5i1tEjKIamTgUslyci5t5M3bWVNFgM5KfAs3G+yXD9neadv1/151WlXobti/wer80e1js6B/m5cNx+H5PYwMNRP97zQ
8+M/nenG+N/NdKO+W8HdGoyu7+9a0bI2S4D8/22MNtSHWl8WdraZZMS3Udpcf/2fS2kz1c59sl0e1Vra720z2Hzu7Qw28B+Ar82f
z2Fzzt7/EofNwJ9BVWNn3YImp4BbqflLsEhdAV3QEHwwtvXswer6Xqyut/Tc2XNfi+vjhZ6f9Pya2P8asSUiCxkVyhKiKUSewRB6
uyQSOUlmgbOl6//kWvzHLHXUY1z1oY7UlJvIGO4zbw7E28RZzU3PP73j4TPE3d1SEcIWLspNIZdt6NPn/H+7kP2BhSNnmGuJaunl
2TtMFxuigQ7jV/ZEY+t7l0hhi1Ja2EfR68aaH/z/19KgY4PfBJ5a0BHYRgTpZVhwW7uowRcLNF948fPJ5rak4Qj10eZZU7tIsLwW
q3TrGv2KVmI9GfFMeut/gWvyVC36SgSSaJ7sq1Vi3RGIejZChHSBRHkHwywZ6UZNRI8xmEUJmS2xf2uuRrVbc0RBnKNuyed4PpdH
BEXzt8I+E62YfOFvMS+88AL/nebvjP5ffAcHjXw2R92Wz9rt2XxzbzbHgxfSzEUSjz6aiHDNIBI3X6e4x+JRjovGH9Oscz+Aa1oW
z+0MeGZ71K4YY5r5vQOwauuTiY2n9eAa4a8MLKx2XNcwtx5UV7kzP399fO3koBBzCh6zVCvbQRGyjPcOZMIIVALnuvGpQT6374zw
0IaJYHPT+cf2589wmPl5PAW+tBwMlqXDE/299ZH8aDlfZhCmjFdsh/x80BFIp8vhRsyZNDjZQDzOw7PXHvCWT1zBmyJCrkZ9Nqh4
0+6gN15uvm9ZJBUORjNd9zqMez2lfa/EHKUFi+k8uO07xQzVqLDGlh4RZi59R2XqVqa7yl0b0S/nGstH0humJb6vJpm9ghhxDk6u
HYQzFm827y7tP3Y+dW9o2fxw6Ix9ecfA5LhCm53hRqh/YrxeHKzl5LQv7k6Wg/lyutqwmotjIbviMDCMoS9XHvfkA0LIxF9xouwN
2eG16YjFAqDZiDmiIKC/Nw1a63QsFGpe4s541EA57gkR28xbzzHT4O2saP5/p4J56Qrobj4CzfxftUZiVQc8LMLo2iB4eGOQGRow
SeIaj3Vdgwm5QDessQno4AMltVQt390qMN+pCW2qNmoe6jroJ/EuF2C1hvf7ksW8+/SXEsOxaqKQHHDxo5HQsEtMDEcrs3DHpifS
94yUpyvN/0XR/PJkvfeh0hhjtETi63fI61i2v9w3sGvXxkipFwrRYkynFQ2x5QEEQtxEfSSS8Ywkm/9mkIRYje/t76caTrfbKciy
YLbZzBa7nfKX3L889ZO9TV+kUApHe3ujSjSs4lWMD0WL0/BBVgVnwGiM+n1JMKiMjYRSFu/O6MTtd3uiofO9DJubjSWolVXelvY2
Ziaya1UlV4pEeguxSMkTVQjxqRJtnr2sVg+yr0VV+WM0HHhYmq3kchO/1mvidEtWi9luN1usX/J9vLYnUC5Fo/neeKDkCYEnlby0
kf155tNMAN6Pe4n/o+5Howlgmr0VPUmA+QBfwUuVmM/aoBDdtKyp61u2FNLfGvCr2yRMuj5KnCBrrQh1hEkkViJWOA1/Qv1yxXsm
Y5zNk6l4Y4VcOOnsZbMSFw7LHv4Ut3j+rrO/NABv5W1jO/bPHD8nXqsNwKleyqfc9d2Tey9c86GLk0P4dpbbWA7IaRtn5sQ34Qw8
sM0aEaRgcEN8WSGVET1O99YD+5KVimBwbWuotuGpQS6grBuQXN7y6IHtvXtqM8cOwsPvtNHT9s0dXUEZKht39a654aL0cO3MyX0X
zH34ktQQPeqILy+IwH47/b2uWHOO8g7Ne2wOLpXya96kbz2BSKmPaN4DZaBVp2EH+YNeBEwLIIJW7JZetejgZJbU7JNopAfW6kbC
te3PGbjm1E6/fOXM5WfU6zsvZ70xlyVlcuejsVh+dASEGSPNfzarLsMdhkSCKj2SjOObS5kgl645cXYnq2Bj5+UzM7qbj5YX9ew3
gR/4pvIbLQ+8dsF9l7+kMaiuWeMZrF3iSIe19ethJkLfB3YlRJd1kfAthA1cE+NVcOMgVH2qhVlVO5p4TP+LP1i1zb/A6nB2ctBB
d3+HL7PHudvEjc8t56fK6WQyXZ4SJmdHONNu5zDMq3QolDbDqZ6hJLGYZm0ANBtiw6HVKwrFqdWBYbjS00azyVku+uG7bwDWotww
22cliq6aEAxqr/kSOGubLjHvZeBcDgI6SYSfNZXNwPcajthGeF0bR+GGDVd7OGGb5s12AdBMOzuPVQDe7CAig8P5aOsHS7zPV1sN
0FOe/tYLhgpNmPVs0BoFiSeJxrveisKOb5r3Wg3kr5SGz5dBl6zjtk5nfrBwm2N5NrvcQa17cx81Q1HNR5lbm49S1MKD+HxQP5em
71+Ypz6Y6O1NUOaFBynGCLU9Z6SYhefoYnNB/9X8J8pMUmBc7nnrcvrLzK1gGLus5+aeLwCm4dee8hbdgD7m2kxWOvqnhd/Eo6+7
VmgoH53gojVA29bT1jNNIJ7aBMBIIImE8KH5cGieF7FoCzCqM3YkW+sm4f0x6YBOVlkCim4zBegldEKEtnytZa2qHZYClMPobDRk
tm/NTFLLIYBdxGpJkr4bSJlS7dK0KrbYDajrxk/3p0uyORWVrCaz2cCqbkFgGKB0DA5bMtKwWZwOADU4wCQATxDsBrOZtsT8oaTF
Bg02ZTJarYG4JOOr/9yNlNUV8NIASgBXYeBFi4Hno+AIEJyfBPHMiB8ELGAq4qLwBCAjzeH8H8m8IsgOq9VjCcUtLGD3vMEQVUN9
qt3tsADVQkmlTN/e3Ck+s1uJuDmM82KGs/jkSMJqNtb7ODcHhb3Na/KBe1Cx97rtPGOIsRS/QwzLVtEbsTp8YdVodyvRxFGfbzox
NV+LDiiRvNEieP2A7uaWlf3LBh2x1HR5ohaU+2uSyWCdnVQGqrZ8Kp8UhleEijVlOo3HcrQCyKc37HNR9hTjDtLvAVKDsdhcsIEG
Ksuriitpayzzz28Ms0ZjWAqUvHK/4pset/eCHKA8oC6f/YepIYEHssrZ6+PLMREeqFbBIfiGXk7m1CCBHHEurjw7EVsRcwE7E0/7
M0Pp3qrZ5A8rDIvA8/G80Syk7EE2wFt4mzUUEwIJ1mQ3uRLAWFTNZ0QB3zHlqqK3L0q7CUQ1rs3NPzVcSH8LVsNToce4T7NEwysM
8VRrrZ3cqIE8n4sQTVYbs7rrf7JjDmrR2BAaPZZclSAHIN21gckYWUadAKnFgaX7KLE6E4fmarI4VHUxGeUZW/w0LV16i4dOe8xi
FAgYdZRdnSKyFttv7HN4HKKjIRkqq+enJFfBMy4pFilpFrN8wLFhm1f19tsj1kA95J4clxwyl9hWiA4WrJZyyltyUowraHOOrJws
Mnw8bHHyLruYoG4VR5ap3rzHHnVGgr4VM2Ex6vwokG25rBLfMCRXXZmK0ZKv+TLb0nYP9V7C1ODL530Ezb86GBeEeHDhe+fyIZa3
Ox3NPRsNUUfcZ7zBIfopazTk3TPIFQeqUbttVLJGgpxLyAL7Vo7QyqlDV6ZpG+ty0kbghUQ3z1gGrg+cEmmauVBvJWVOrRp0BvxG
s4OfNRhpBGi2GiJ7tucYX1LkJMutQAO6i05HyZdLm9JeIM1oq1s0RgmZxq6tp+4iePv+Hf2N7f0UEM0HCUi71vxRyRpjd+pebXbm
UUQ/WYN58XPgBnwNWvtziN9Ra8JB17XgpqnWkfpJfFdadOcuzqfOT23OAbgzSsiXKw3SeZU2pWNbZk6ldApe/aVqHgnd5aW0uatD
ZqEuoZcir0QXnhUSgl6nljhOpDK91u3sMDqBaCVXtq/XQlN30qc6kZi176nWpS2i4MX7XKwDGbpdhBaderMmSZYVDYevtqZ/tQPb
1aZ0rXEwwdNXDVuNvXmuGjOqbhNgmUY/K1iOmW00bTPbJLOJB07SYPayQt7OyyvdeckfjBgMbik4EgSBWtTWyBUwnnkhLjzE8gu/
hUwv2by2pAnoQqPBCvAfY2Eps9lh4Hwc2BRpBx0AAo0nUar3T7KSVQIgcI61MvdZGBPL0UaXlTdYbDaT3SBaHQhKble94wB1NRmH
yx1xQJWleKlnJCBAAVd0BnhAFaWYzSYXTfAB46ATwNXIw28HE5DigGxyBZhfhgFK6y8BQgrYKEfbhhmoO1Rg9RisIordYbHxTrfN
EDByAmbqXm8IfnpG2THsAH5dBN3bqMHjFFOqt+yxKQLQd26zmbFBOoJLnRFoMdlkiUtGq1ExiCaH5LBb7bDQmlx+i91q9CvGgMDY
7IwFWEvewBmm1KTDkQ94U0BEuljBTJvh/o8Q5AWHYhddisHAgzZYtFm4hHTazCxAj1YzkW96KSA50XQGu9UBUgKj3WxQxLgtDAgk
xQM1V7QF+F67nd0ymUdNIGtRfUYTfY5qFtBXWPVxDKIWoHc0QHxA3Bp4IQjs3f6AS8n43JIlFFaarzu9EK9Y0MCBzZPlPY6o0WLB
4gioKKD2CpCsWQvB4VmNZnrawJuTwB2uTgPtiD7HKhqnEXqcNxIII5gO7ECrclY7MIBwpTRanEEbTyB/nDlsFs1Gm9EkEyxfzAom
G8kWdzpNLrNsM0FjRKNTzADU2mxcxgVBEJBlxWxxwH9RsWkzxmHmeboffg2nQCP+6Z6Hel6mREQ5KDLE7UTjEgXOutLQNSAghQHQ
nTwFkoMhz1EsRYiaAYjQUPQNLBIVgqZmW4+dqgtbTKM1UwCjrVmqCQi+RW4hsUTdqRrbKcjpXiO5LhXVHzhsK1hdEmtvl1teLIk2
t0wvjeUM1SA54p0sQ5IMGEW9XCkDxk0CyZP1C8zF2gdZ7FKxFOKcaw83MfViatGIz2K4IT3iPFu5X1TkkJ9Bs/YNrckW3L3AnYfP
MydipmWRC+EmQCf4zUV/Bn4tojqePwqAKCguXOysVPL3h9W8FF/hSVptm2dFlXbJBjae/o5isHIywxHiJoLvnAMaBT6WZDwykttA
182FqJONcDKORoVUMWUzej0M9nP2oEj7oh7KCYzwwuuusEcRbHb4tVCPDpkxCBhGCTrA+jSSTkgFNUqqTDOswyTaOIfJJqyLvsEK
aTfnvCXpSCgKdpPGjNvFYQlyBwmcGyODi8Ct02AzmQD5NNgFIziLDjslNRXPBOEh4XWVx0YZgp9lKIiLefcpPGs3iYplPKgEwafE
GKgGSgSgm57Fuwb0xPDyMeC1pYzG5msiPHaiRix02GxbJcDdHavVKmcSeUGNxhw5b8AQM4R9NoMHlOiipNqBVw4Hkg4PD5AoJ5iB
z2VFAcpOxlNakUN4TwhaUtCqgDMrYDNYWUeM1kokAVgMdJIG24jVXCGIU+ZKAzY9DD1PUK7aHeAY5i1CzErJHoM5oq+aBuaL9FF4
+N3V869UmXo/9QT1FNHMJ5NdKyX51uEwbnSWPv3HGI39cKM0ysRao5Ps9TqU9O0VcXFxpDSaiBYcqqVs0/gW9MesDHKDRbyTdokm
iTXaRPdER9ToXrZbxBN4aYdTXetw5wN10vjuUYLOukFSLz53HdUXHiedA4LchHaxduXifeiLpr6As12N8fYP/G/JBF2twbY0YO3/
iw1TXVKRxcZHjZK9jM4hQq5o7aq7l/5UN/UFVQvyMki3zNAJWuC2bbExInD7JuCasSI7g1jKJIPJ6o4VOKvPtS6t9MaN+fyysSwt
+eE8agBzi1nBNAwgtt8vmsNqnAMOnDUeRDTO/VKB+rzFHiGmBa9oMgKYzvMpj8qCwDBswSTgIKhwO5Yeqz3nd0QZINxtLOsysMCf
Y01u8pybtRu4mAD0ORjaUIzPAZh6QISgCUT9INDWboz6FJYFysIGBTcu5gMhV0YFjyX2/RJr34olx+6WXeZEYIXBbKpgDXIaVVAS
gFdB5EAAgcEOcLsIL0yDHe5NCd4gQC62m4gcoCHMgYmHjoAnBHIwDHAMzwYUJcYHUDhMbjYaCgKzQTTISoIsNIzVwOWweIJezc4y
CjaIWIxtLhF8r7JMniU8VsgzZ0CDkeBMhK2CJooEUPYQaLqRTHl5IUCFsDwT7DcFdgQsbGAIYhxgkgDqXl4mFJS4LNtdMRXbT3IK
200jraREQTGEUS78/222mNsiwCwDAkYTL6kGg8NaUu1OC02ebmxmMYF5GlZbCioU0C0MDLCMy6GazKScFShu2h6gVtogANFuJW+1
+bAOazWnPRoO3uRgDeg2CxeAvz9nkQC7txK7CBiHFL8BYgVUKjzWfit2ygwINsgkgs0dlDJMHGmxAhh9BowagwG8eQYyM4mcCiZw
2oAWvwINgl2wmZFdeVzgwzTEMQ6D1cWJjMvKQvCgjYTsyGqwQccjgkrOzNsN6FCWMRJxB06nJtYOnp/rIXWBRYE1SE7BaxGNhLUA
wHqGNDQHepLAMPkBlgoPWpEBSTzoDDAN0nbOhjneZgazBPguLAabwQmZA+gLNubkLaBOIhwWBgrMqxAcQYhACmTQaFhJFIuR5kDR
xCIj1ujF0LCZJTAIrArkJUFNlISQzkWdZ75HvQL90BYNt9NhbWTbTOStXV9LqQ5yCBJ2GuTjbLe1Xa1phKa6Aqll4a7oF6kKfSkE
Pk4VhJrbXxV3rD311LU7xKp/ouztC0TrXntv9IMfLC4bSibqkfSWZBSTAl5bbH3L4ulwaG0yPSlODs+sGsRHOj6n8qG8zc75XZKS
i+2Yn98Ry03GZBjT4oHDl2UKzqTbEzqNDqXy6VQuHjbssCRD2Ww6F5sdHpmL5RIBMa3dtYi7fgZ+BaP6XWsunp07blFfqppbnjbX
pTQhhDhgksZJtQjWtdmePi8SFUPxwYHKjo2zsxt3lAdDABxUy3v27insGg4WhXA6L7npwcHVgqOe2eCgPa58rMwH/D7RI8ezg+tm
59YOBnt79+wFgXp5KJC2KvcpIqWteQwDSI3J5nHb7Zq28wcMRz8Pr8MetRpjwWykBXPQ9/akl7TVRtVrryptdZl2O6OGhk6iXQET
IDnANti2joHAmAytGT7Ffs+oms3Y+5hou0fGXgFyPEtIZUBYAu0iZgDGw4qi6AZeAI+ox+/s669luaRCER4bBmmiZiceSc5s8tUL
NkghJW5U8uKxspjzdivQTCxGv2ek32mvplkZojn0vEbKFp5NusohWznvm5wZL7JeIIRoPL5m0cBLohViNVh0QkNV+7JTNq0Qzo7m
zCLf4qJ460HmPPpe7J81HiwdZlUqGvoQlkSzAJCubLTporQm0g0DakPf0bItDjliHWt19//w1yS7w0wYPTC5MCbFhLEtyCYrZyaC
O/gcDGbs157ecbGnz2M0uW3aTITm5WCdCQUSAffkOZnMsCuxLijxTlURvFxycNlQHPMuH8LzjSdc/axDNvPMVza/x99gCBsIlL5e
hyBCT+LzxYNJLYt0g/f3tPTcBfphLdZuioLkBhAhXPzOrlMzzUfxRk3VoZ6dqTcfm61Tq6hV9eYj2lvzEZzUrr8JkXeP6Ncvsrl/
55aXXyZ/L710y8vntL6TP+2KY/QeejfwE7gCdFLVWAp8UFCWpkA539AIsYi1TaNIrpBmRZ7kgYHVrcWsB3cZsvtWtbaXIdxLLZ/o
lihClBNEjseQa1E8pVpDcA9ncsITBTpvI8zDQUsi2wc2U0IwC2ofEJEYwa+D2YzGdEpnk7686EoAC2Em5D12iJ8QHq22o3FvIARn
cmjQabK2U2A6lLiAFC8nxlXVYzuCMjgz72bAoWTLV4u28mB/PBipy9g7gioF65KNc5MlYNOqKOjycx6sDehhhrbZCHEQJG8WPsp/
VaoPreDEFPyRgdYzYF3k3Lbe6OhMHXZrxqS148X0U/RN0HhjdKZSOs+8CXyhaEvcNz6SMSKiVjW1DtpAYyYrdzhEKwRDSN4IMpHW
RcCW9KgqIZrsmzTmKxg1yK5M02Lr9q4Y+RlrbZTI9Ka1bqylNdSEstgNZlo0aHIiFjyy5JpoHssUY3RsWV2pEPob2gQyLAcEDyxo
2CwTOh3MTIwpnLBawurYrN2ucC5bHFwCNI+VDA0BUQX6BfO56nQRbQOmHmPQTIQDC2MAqh3LLdl1kIXLYDWHT+uNJgyc3/AXjNsG
qh2Q4djJPovwG5tMdtYo2sPnrDv7AyaDqjLY/RudRiKLKCBwQoubslXJ2ReZWm+FBk7m/BTIiqCaUzFtOmnBbrYdUOcaa7daFYvZ
r9B+hgFzLqQtomExMNETw7mKSSzrUSqZAfpZaGVbvtwkYpRmMm/tXNWOIUIfwWQp6PibkebUeoZ4hH2pD3yu3Ey9VI+KaTwl5TVz
q1mPqppL1UovzqwYyK7IkROueL1QnwFxkUvi0duZ4vTMVtaDnV6lFxrHlHmmXm5EnCRlCWfMXilMTlhUycNGe/uS6V41W9dnhu8i
btJ3EZeox9h2B6rVWsxoi94A2g6FLF/VVGrRpQ3qX2InLy/ejbaymdgW/QP1xdK45PGGlIgxLhRlOeMtjIwUssFgSYkbI0pazizr
LY1jux4yxKP5Ql9hZDSfDQTKStxcLpeXVUbznrTbnXPGjWBLwiM/XiqNB4NZktyLi4skfaVQDMcNIbVSIXkFAtkSF8dqWCqMdN3d
6rY9mGy/avqYbkMEMfdUtNvqggySO2vdlv4skEEfi7VuC/eVHEvki1i267VZfE2MJVcjrIoYVT1ZfMeRkRFntFqZ08/1Ls+E/M6R
kcQoaKiSpfFcyC+OjnYS+kOyuqyI78lRLRstZQq/i/momOjrW4uv2r18B6Ps73su6PRUa/OjplIdusWORNWhlG80TLElyTtu8egt
GGyXJtf4APULwBzYoTPVhmYI8Vf88SxsJoYTTnzksNkJ5XIhwqqV84ZyzhMGxR3KxQJYicKhnCEQy4XciuFaMRfy5g3Y/pDEdqsh
6w/lxGsNLl8oF/cbco1cyIzJMe0P5p360VjAkAuFs+DvSORCWmn4yBkgf7ZyyPlIaSbVE4JARtNaaf64XhrS+tNazbQ2ex79/zyJ
Y23UHjQtOkejQp43oLZh7WCpT1h3bN606ZTba3VH1lI/pbZ2vnHh7nCvNbvsL5ctE7PSwbm1c+WzT0/2i1nr5PbKaj0GbDvfkXfP
OVXRgd413YQY09DerKxpx6jbudM3b5nf8PE6KbWxqbp2Qz9K7eP8vFENCdHTz8rnz94ZEkIqlLFy2BXesa9Y3Lsj6gop2WW3TCx3
Zl3nzs6tq+xr1eu0yppxd/XsbQEXzEu8QY2Iwa1nVXv3nBYVI6qBZxRksV2Pi/EC8y1mXSf6U8LlMurRn5gGgkok1Of2NN+kJo8f
o6aab+5qvvA//+ev3//vzZ+uWd985d/T1NxXneAduMv51eYXv37Js89SvhMq0j2mntByXmDs9D8g38Db/QUSnehS1CdWHyPUAcdW
g0KgHxQCzdee/Pbso/8yv+5fHmUG9hwDs8CZjYE9V62ePbZnYNeNN/7LkddfP6LvNBzMqUwINVdJZNeU0YVquxK1cjc1wN/s/g2V
3X8Olf7N7uZ/liZClXCoEhx3UPkHeWqi+QT/YPMHX8tNgNY8hFPFCT2qtItZzchai4S1nEmbsN1tokYXnx3TV6aepfyHzqWCL655
q+dnP/vZua80f7dpS/ONVy7x9fqHs9nhYRcVv9NJ5Zs/cN7ZfOmeY08+SZmvdRNWJve1g/5eX3Z4KJcd1kqWmTOZglZyQCuZxOJi
27G4QPoFwwb8QFWszqlv7P0dlT/nXCr7+t7m75599tmNX3tl46affC05+eH7Jibv+/DknTJVupN0xp3NZ79+/m23/fIyEpv6snsf
3vbii9sevkS/U4ZZy3i6ylu8U0h1kKOg7WyX99ezz1Huiy6i3M+uar5x//33lz/+9Ozs03eY8xfekM/feFH+fIbqf1iilOar0sPN
bz8+euLEc4dNzz1nOnz+sakPfnDq2C6dmSyDts2gRBuYHUR4Eri777MmsGoCDhcJKpViGrWv7nqNiu/bT0Vf291srtlGDb72wuHm
39HeTRe98DQgL3eQKNR3NF98/H5q45t7NxouSW5snngt3XzjlkP6+KARa/Y5ICxVoscjhRBpEreSWoxtRiUu2vY8ZdpxzsavTz0z
f+iWNx5/fPb+52bXPHs/HaTM11P+8JvSLb82HOq/9trnD7355qGWj+P36QdJBGdEidekX0JoqgnAMjX0tZknnpj52oefIB9PGF46
9/3n4u+l9qdms/0R/WP60ZP4l4SK0EYvMa0otwKOUesP3/+TwR9/vv8ng4M/G/zZwonBnwyeTz1ImZtv7D6G/2devbt507Ezr9q9
+6ozm29QbPM/tBr+lFHp75B8jS7kCpowkm0FsZ1YkIWhni7qL8wvp19tPkFNvJp+2dxPfpDngfzwvcOxfj21lve/YtX5Ny1vBnkn
anBeRrAdRNxhjbIReTPU56RXxGeaf0fVnxFfUdzkB1Vv/h1+SB7tmOSWXm0fe1Vy66m16MA/Y0bo15C3F+MxjN10sicDH9Fe4k1K
WrqmbTUq2m5D1tzmGYwYrFpYmyLo1Qj2CEYydFLU50vPOk+8/voJ57MlZfGrLSs9f/jG5x/yU6Vnmzubz+56KE4ZDu9y5/Pe10/w
SFp+Rk/6TBlX8Sdep+6iis/sf/7B5POHL8luyv/y/N343vz2Mzt1Welf0JO/0UYCYyQjwYiGSJCRkGCoq8rNV80/+YmZUsrOMqWQ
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
Ft6HUKMfgRJ4n/cRkiDD/weNVEi4
]]},
	-- NotoSansThaiLooped-Regular, U+0E00–0E7F
	{"ScoreboardsThai.ttf", [[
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
]]},
}

local scoreboard_font_files
local function load_scoreboard_fallbacks(size, config)
	if not scoreboard_font_files then
		local files = {}
		for _, entry in ipairs(scoreboard_font_data) do
			local compressed = love.data.decode("string", "base64", entry[2])
			local bytes = love.data.decompress("string", "zlib", compressed)
			files[#files + 1] = love.filesystem.newFileData(bytes, entry[1])
		end
		for _, path in ipairs({"assets/fonts/vollkorn/Vollkorn-BlackItalic.ttf", "assets/fonts/NotoEmoji-Bold.ttf"}) do
			if love.filesystem.getInfo(path, "file") then files[#files + 1] = path end
		end
		scoreboard_font_files = files
	end
	local fonts = {}
	for _, path in ipairs(scoreboard_font_files) do
		local font = lg.newFont(path, size, config.hinting or "normal")
		font:setFilter(config.filter or "linear")
		fonts[#fonts + 1] = font
	end
	return fonts
end

local function prepare(stock_display, module_name)
	local loop_path = "lib/soup/main_loop.lua"
	assert_no_file_override(loop_path)
	local display = compile(patch_display(stock_display), display_path)
	local loop = compile(patch_main_loop(game_source(loop_path)), loop_path)
	return display(module_name, load_scoreboard_fallbacks), loop("lib.soup.main_loop")
end

local stock_display = original_entry(display_path)
if BUILD_ID ~= supported_build then
	print("Ultrasigma's Unnoficial Patch was tested on " .. supported_build .. ", running on " .. tostring(BUILD_ID))
end
local ok, display, loop = pcall(prepare, stock_display, ...)
if ok then
	soup.main_loop = loop
	package.loaded["lib.soup.main_loop"] = loop
	local option_ok, option_error = pcall(install_greed_option)
	if not option_ok then
		print("Skip Greed Intro option unavailable: " .. tostring(option_error))
	end
	local scoreboard_ok, scoreboard_error = pcall(install_scoreboards)
	if not scoreboard_ok then
		print("Scoreboards screen fixes unavailable: " .. tostring(scoreboard_error))
	end
	local pickup_ok, pickup_error = pcall(install_pickup_effects)
	if not pickup_ok then
		print("Star pickup fixes unavailable: " .. tostring(pickup_error))
	end
	local guts_ok, guts_error = pcall(install_star_guts)
	if not guts_ok then
		print("Star Guts screen fixes unavailable: " .. tostring(guts_error))
	end
	local background_ok, background_error = pcall(install_star_guts_background)
	if not background_ok then
		print("Star Guts background fix unavailable: " .. tostring(background_error))
	end
	local coin_ok, coin_error = pcall(install_coin_fixes)
	if not coin_ok then
		print("Coin fixes unavailable: " .. tostring(coin_error))
	end
	local tax_ok, tax_error = pcall(install_tax_audit)
	if not tax_ok then
		print("Tax Audit fix unavailable: " .. tostring(tax_error))
	end
	local bank_ok, bank_error = pcall(install_bank_timeline)
	if not bank_ok then
		print("Bank timeline fix unavailable: " .. tostring(bank_error))
	end
	print("Ultrasigma's Unnoficial Patch enabled for " .. tostring(BUILD_ID))
	return display
end
print("Ultrasigma's Unnoficial Patch skipped: " .. tostring(display))
return compile(stock_display, display_path)(...)
