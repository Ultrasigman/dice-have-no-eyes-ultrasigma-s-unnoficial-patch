-- Menu Stutter Fix for Dice Have No Eyes.
local supported_build = "2026.11.27-76d72f4"
local entry_path = "src/sync_scoreboards.lua"

-- The save directory shadows this module. Read that entry from the original
-- source directly. The fused EXE uses an ordinary ZIP after its executable stub.
local function little_endian(bytes, position, size)
	local number = 0
	for index = position + size - 1, position, -1 do
		number = number * 256 + bytes:byte(index)
	end
	return number
end

local function read_zip_entry(file)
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

local function original_entry()
	local source = love.filesystem.getSource()
	local file = io.open(source .. "/" .. entry_path, "rb")
	if file then
		local content = file:read("*a")
		file:close()
		return content
	end

	file = assert(io.open(source, "rb"))
	local ok, result = pcall(read_zip_entry, file)
	file:close()
	assert(ok, result)
	return result
end

local function patch_once(source, marker, replacement)
	local first, last = source:find(marker, 1, true)
	assert(first and not source:find(marker, last + 1, true), "game source structure changed: " .. marker)
	return source:sub(1, first - 1) .. replacement .. source:sub(last + 1)
end

local function prepare(source)
	source = source:gsub("\r\n", "\n")
	local steam_guard = "\tif DELAY_STEAM then return false end\n"
	source = patch_once(source, steam_guard, steam_guard
		.. '\tlocal syncing_title = game_state:in_state("title")\n')

	local request_global = '\n\t\t\t\t\tprint("requesting best entries for", board.steam_id)'
	source = patch_once(source, request_global,
		'\n\t\t\t\t\t-- Only Scoreboards needs the complete luck distribution.'
		.. '\n\t\t\t\t\tif syncing_title and board.steam_id == "LUCK" then return end'
		.. request_global)
	return assert(loadstring(source, "@" .. entry_path))
end

local source = original_entry()
if BUILD_ID == supported_build then
	local ok, sync = pcall(prepare, source)
	if ok then
		print("Menu Stutter Fix enabled for " .. BUILD_ID)
		return sync(...)
	end
	print("Menu Stutter Fix skipped: " .. tostring(sync))
else
	print("Menu Stutter Fix uses the original game for build " .. tostring(BUILD_ID))
end
return assert(loadstring(source, "@" .. entry_path))(...)
