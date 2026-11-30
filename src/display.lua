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
	source = source:gsub("\r\n", "\n")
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

local function patch_scoreboards(source)
	source = "local download_global = ...\n" .. source
	source = patch_once(source, "local function sync_scoreboards(k, callback, upload_only)\n", [[local function sync_scoreboards(k, callback, upload_only, cancelled, on_config)
	cancelled = cancelled or function() return false end
]])
	local steam_guard = "\tif DELAY_STEAM then return false end\n"
	source = patch_once(source, steam_guard, "\tif DELAY_STEAM and not on_config then return false end\n"
		.. '\tlocal syncing_title = game_state:in_state("title")\n')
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
		.. "\n" .. indent .. find_done
		.. '\n' .. indent .. 'if syncing_title and board.steam_id == "LUCK" then return end' .. request)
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
	return patch_once(source,
		'or (STEAM.friends.getFriendPersonaName(v.steamIDUser) or ""):lower(),',
		'or (board.steam_id == "LUCK" and "" or (STEAM.friends.getFriendPersonaName(v.steamIDUser) or ""):lower()),')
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

local function patch_scoreboard_screen(source)
	source = "local cache = ...\n" .. source
	local back = assert(source:match('(\tlocal backnext_size = .-)\n\n\trequire%("src.sync_scoreboards"%)'))
	source = patch_once(source, back .. "\n\n", "")
	back = patch_once(back, 'state.target = "title"', [[if leaving then return end
			leaving = true
			state.target = "title"]])

	local reset = "\tstate.target = false\n\tstate.transition = false\n"
	source = patch_once(source, "\n" .. reset, "")
	local enter = "function state:enter()\n"
	source = patch_once(source, enter, enter .. reset)

	local sync = 'require("src.sync_scoreboards")(self.k, function(page_config)'
	source = patch_once(source, "\t" .. sync .. "\n\t\tself.k:remove(waiting)", [[
	local kernel = self.k
	local leaving, finished = false, false
	local function cancelled()
		return leaving or finished or self.k ~= kernel or not game_state:in_state("scoreboard")
	end
]] .. back .. [[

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

local function install_scoreboard_screen()
	local name, path = "src.states.scoreboard", "src/states/scoreboard.lua"
	assert(not package.loaded[name] and not package.preload[name], name .. " is already registered")
	assert_no_file_override(path)
	local view = compile(patch_scoreboard_screen(game_source(path)), path)
	package.preload[name] = function() return view(scoreboard_cache) end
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
	local start = "\t\t\t\tlocal start = self.points.player"
	local finish = "\n\n\t\t\t\t--\n\t\t\t\tif self.points.player == self.points.total then"
	local first = assert(source:find(start, 1, true))
	local last = assert(source:find(finish, first, true))
	return patch_once(source, source:sub(first, last - 1), [[
				local player_start = self.points.player
				local progress_total = math.max(0, player_target - player_start)
				local step = math.max(1, math.ceil(progress_total / (SAVE.accessibility.fast_anim and 20 or 240)))
				local bank_total = self.points.points
				local splash_freq = math.ceil(math.max(self.points.total / 500, progress_total / 32, 50))
				local star_interval = math.max(1, math.floor(self.points.total / (20 + k.state.encounter_level * 10)))
				local first_star = math.floor(player_start / star_interval)
				local stars = k.state.banked and 0 or math.floor(player_target / star_interval) - first_star
				local visual_stars = math.min(stars, 24)
				local spawned, represented, moved = 0, 0, 0
				local spawn_pos
				-- Each batch advances the timeline and counts the reward thresholds it crossed.
				while moved < progress_total do
					local previous = self.points.player
					moved = math.min(progress_total, moved + step)
					local current = moved == progress_total and player_target or player_start + moved
					self.points.player = current
					self.points.points = bank_total - moved

					if math.floor(current / splash_freq) > math.floor(previous / splash_freq) then
						particle.splash(k, {
							count = 1,
							base = particle.configs.star_pink,
							config = {
								pos = self.points:points_to_pos(previous):saddi(-15, -190),
								pos_offset = {5},
								vel = {100, self.vel},
								acc = vec2(0, -100),
							},
						})
					end

					if visual_stars > 0 then
						local earned = math.floor(current / star_interval) - first_star
						local visible = math.floor(earned * visual_stars / stars)
						while spawned < visible do
							spawned = spawned + 1
							local through = math.ceil(spawned * stars / visual_stars)
							local amount = through - represented
							represented = through
							if not spawn_pos then
								local bank_ui = vec2(display:dimensions_scaled()):smuli(0.5, 0.16):saddi(0, 32)
								spawn_pos = k.camera:ui_to_world(bank_ui)
							end
							local angle = math.pi * 0.5 + (love.math.random() - 0.5) * math.rad(100)
							star_pickup(k, {
								pos = spawn_pos:copy(),
								vel = vec2:polar(math.random_lerp(200, 1000), angle),
								on_collect = function()
									k.state.stars_pending = (k.state.stars_pending or 0) + amount
									k.state.stars_from_banking = (k.state.stars_from_banking or 0) + amount
								end,
							})
						end
					end

					local pitch = math.lerp(0.8, 2.0, moved / progress_total)
					audio:play_now(table.pick_random({"roll_click_1", "roll_click_2", "roll_click_3"}), {
						pitch = {pitch, pitch},
						volume = {0.5, 0.5},
					}, true)
					if moved == progress_total then self.points:clear() end
					async.stall()
				end
				if progress_total == 0 and bank_total > 0 then self.points:clear() end]])
end

local function patch_overshoot_stars(source)
	local start = "\t\t\t\t\t\t\t--cap the amount of stars spawned"
	local first = assert(source:find(start, 1, true))
	local last = assert(source:find("\t\t\t\t\t\t\twait_or_button(1.5)", first, true))
	return patch_once(source, source:sub(first, last - 1), [[
							local count = math.min(star_overshoot_bonus, 24)
							local represented = 0
							for i = 1, count do
								local through = math.floor(i * star_overshoot_bonus / count)
								local amount = through - represented
								represented = through
								local angle = math.pi * 0.5 + (love.math.random() - 0.5) * math.rad(100)
								star_pickup(state.k, {
									pos = spawn_pos:copy(),
									vel = vec2:polar(math.random_lerp(200, 1000), angle),
									on_collect = function()
										state.stars_pending = state.stars_pending + amount
									end,
								})
								-- Flush the pickups before the reward summary collects them, even with Fast Animations.
								if i % 4 == 0 or i == count then async.stall() end
							end
]])
end

local function patch_run(source)
	local ok, hud = pcall(patch_score_hud, source)
	if ok then source = hud else print("Score HUD fix unavailable: " .. tostring(hud)) end
	source = patch_overshoot_stars(source)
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

local function prepare(stock_display, ...)
	local loop_path = "lib/soup/main_loop.lua"
	local boards_path = "src/sync_scoreboards.lua"
	assert(not package.loaded["src.sync_scoreboards"] and not package.preload["src.sync_scoreboards"],
		"the scoreboard module is already loaded")
	assert_no_file_override(loop_path)
	assert_no_file_override(boards_path)
	local display = compile(patch_display(stock_display), display_path)
	local loop = compile(patch_main_loop(game_source(loop_path)), loop_path)
	local boards = compile(patch_scoreboards(game_source(boards_path)), boards_path)
	return display(...), loop("lib.soup.main_loop"), boards
end

local stock_display = original_entry(display_path)
if BUILD_ID ~= supported_build then
	print("Ultrasigma's Unnoficial Patch was tested on " .. supported_build .. ", running on " .. tostring(BUILD_ID))
end
local ok, display, loop, boards = pcall(prepare, stock_display, ...)
if ok then
	soup.main_loop = loop
	package.loaded["lib.soup.main_loop"] = loop
	package.preload["src.sync_scoreboards"] = function()
		return boards(download_global)
	end
	local option_ok, option_error = pcall(install_greed_option)
	if not option_ok then
		print("Skip Greed Intro option unavailable: " .. tostring(option_error))
	end
	local scoreboard_ok, scoreboard_error = pcall(install_scoreboard_screen)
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
