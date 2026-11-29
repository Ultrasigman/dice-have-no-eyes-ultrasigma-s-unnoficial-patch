-- Mod Name: Ultrasigma's Unnoficial Patch
local supported_build = "2026.11.27-76d72f4"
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

local function download_global(kernel, board, handle, count, cancelled, receive)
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
						entries[#entries + 1] = entry
					end
					if failed then break end
				end
				if failed then break end
				async.stall()
			end
			if not failed then
				return receive(entries, false)
			end
			async.stall()
		end
		receive(nil, true)
	end)
end

local function patch_scoreboards(source)
	source = "local download_global = ...\n" .. source
	source = patch_once(source, "local function sync_scoreboards(k, callback)\n", [[local function sync_scoreboards(k, callback, cancelled)
	cancelled = cancelled or function() return false end
]])
	local steam_guard = "\tif DELAY_STEAM then return false end\n"
	source = patch_once(source, steam_guard, steam_guard
		.. '\tlocal syncing_title = game_state:in_state("title")\n')

	local find_error = "if err or not data or not data.leaderboardFound then"
	local find_done = "waiting_done = waiting_done + 1"
	local indent = "\t\t\t\t\t"
	source = patch_once(source, find_done .. "\n" .. indent .. find_error,
		find_error .. "\n" .. indent .. "\t" .. find_done)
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
		"download_global(k, board, data.steamLeaderboard, get_count, cancelled, function(data, err)")
	local guarded
	source, guarded = source:gsub("if err or not data then", "if cancelled() then return end\n" .. indent .. "\tif err or not data then")
	assert(guarded == 2, "game download callbacks changed")
	source = patch_once(source, [[while waiting_count ~= waiting_done do
			async.stall()
		end
		if callback then]], [[while not cancelled() and waiting_count ~= waiting_done do
			async.stall()
		end
		if callback and not cancelled() then]])
	return patch_once(source,
		'or (STEAM.friends.getFriendPersonaName(v.steamIDUser) or ""):lower(),',
		'or (board.steam_id == "LUCK" and "" or (STEAM.friends.getFriendPersonaName(v.steamIDUser) or ""):lower()),')
end

local function patch_scoreboard_screen(source)
	local back_start = "\t\t--then make the ui\n"
	local back = assert(source:match("\t\t%-%-then make the ui\n(.-)\n\n\t\tlocal board_pos = "))
	source = patch_once(source, back_start .. back .. "\n\n", "")
	back = ("\n" .. back):gsub("\n\t", "\n"):sub(2)
	back = patch_once(back, 'state.target = "title"', [[if leaving then return end
			leaving = true
			state.target = "title"]])

	local reset = "\tstate.target = false\n\tstate.transition = false\n"
	source = patch_once(source, "\n" .. reset, "")
	local enter = "function state:enter()\n"
	source = patch_once(source, enter, enter .. reset)

	local sync = 'require("src.sync_scoreboards")(self.k, function(page_config)'
	source = patch_once(source, "\t" .. sync, [[
	local kernel = self.k
	local leaving = false
	local function cancelled()
		return leaving or self.k ~= kernel or not game_state:in_state("scoreboard")
	end
]] .. back .. "\n\n\t" .. sync .. "\n\t\tif cancelled() then return end")
	source = patch_once(source, "\tend)\nend\n\nfunction state:update(dt)",
		"\tend, cancelled)\nend\n\nfunction state:update(dt)")

	local average = [[if #raw_luck > 0 then
			page_config.luck.average = raw_luck:mean()
		end]]
	source = patch_once(source, average, "page_config.luck.average = #raw_luck > 0 and raw_luck:mean() or nil")
	local percentile = [[if you_idx and #raw_luck > 0 then
			page_config.luck.percentile = (you_idx / #raw_luck)
		else
			page_config.luck.percentile = 0.5
		end]]
	source = patch_once(source, percentile, [[page_config.luck.percentile = nil
		if you_idx and you_idx >= 1 and you_idx <= #raw_luck then
			page_config.luck.percentile = you_idx / #raw_luck
		end]])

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
	package.preload[name] = compile(patch_scoreboard_screen(game_source(path)), path)
end

local function prepare(stock_display)
	local loop_path = "lib/soup/main_loop.lua"
	local boards_path = "src/sync_scoreboards.lua"
	assert(not package.loaded["src.sync_scoreboards"] and not package.preload["src.sync_scoreboards"],
		"the scoreboard module is already loaded")
	assert_no_file_override(loop_path)
	assert_no_file_override(boards_path)
	local display = compile(patch_display(stock_display), display_path)
	local loop = compile(patch_main_loop(game_source(loop_path)), loop_path)
	local boards = compile(patch_scoreboards(game_source(boards_path)), boards_path)
	return display, loop("lib.soup.main_loop"), boards
end

local stock_display = original_entry(display_path)
if BUILD_ID == supported_build then
	local ok, display, loop, boards = pcall(prepare, stock_display)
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
		print("Ultrasigma's Unnoficial Patch enabled for " .. BUILD_ID)
		return display(...)
	end
	print("Ultrasigma's Unnoficial Patch skipped: " .. tostring(display))
end
return compile(stock_display, display_path)(...)
