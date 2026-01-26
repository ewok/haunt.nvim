---@toc_entry Bookmark Structure
---@tag haunt-bookmark
---@tag Bookmark
---@text
--- # Bookmark Structure ~
---
--- Bookmarks are stored as tables with the following fields:

--- Bookmark data structure.
---
--- Represents a single bookmark in haunt.nvim.
---
---@class Bookmark
---@field file string Absolute path to the bookmarked file
---@field line number 1-based line number of the bookmark
---@field note string|nil Optional annotation text displayed as virtual text
---@field id string Unique bookmark identifier (auto-generated)
---@field extmark_id number|nil Extmark ID for line tracking (internal)
---@field annotation_extmark_id number|nil Extmark ID for annotation display (internal)

---@class PersistenceModule
---@field set_data_dir fun(dir: string|nil)
---@field ensure_data_dir fun(): string|nil, string|nil
---@field get_git_info fun(): {root: string|nil, branch: string|nil}
---@field get_storage_path fun(): string|nil, string|nil
---@field invalidate_git_cache fun()
---@field get_loaded_storage_path fun(): string|nil
---@field set_loaded_storage_path fun(path: string|nil)
---@field save_bookmarks fun(bookmarks: Bookmark[], filepath?: string): boolean
---@field load_bookmarks fun(filepath?: string): Bookmark[]|nil
---@field create_bookmark fun(file: string, line: number, note?: string): Bookmark|nil, string|nil
---@field is_valid_bookmark fun(bookmark: table): boolean

---@private
---@type PersistenceModule
---@diagnostic disable-next-line: missing-fields
local M = {}

local utils = require("haunt.utils")

---@private
---@type string|nil
local custom_data_dir = nil

-- Git info cache with TTL
---@type {root: string|nil, branch: string|nil}|nil
local _git_info_cache = nil
---@type number
local _cache_time = 0
---@type number
local CACHE_TTL = 5000 -- 5 seconds in milliseconds

-- Track the storage path from which bookmarks were last loaded
-- Used to detect branch changes and save to the correct location
---@type string|nil
local _loaded_storage_path = nil

-- Track if we've already warned about git not being available
---@type boolean
local _git_warning_shown = false

--- Gets the git root directory for the current working directory
---@return string|nil git_root The git repository root path, or nil if not in a git repo
local function get_git_root()
	local result = vim.fn.systemlist("git rev-parse --show-toplevel")
	local exit_code = vim.v.shell_error

	if exit_code == 0 and result[1] then
		return result[1]
	end

	-- Exit code 128 typically means "not a git repository" - this is expected
	-- Exit code 127 means "command not found" - git is not installed
	if exit_code == 127 and not _git_warning_shown then
		_git_warning_shown = true
		vim.notify(
			"haunt.nvim: git command not found. Bookmarks will be stored per working directory instead of per repository/branch.",
			vim.log.levels.DEBUG
		)
	end

	return nil
end

--- Gets the current git branch name or commit hash for detached HEAD
---@return string|nil branch The current git branch name, short commit hash, or nil if not in a git repo
local function get_git_branch()
	local result = vim.fn.systemlist("git branch --show-current")
	local exit_code = vim.v.shell_error

	if exit_code ~= 0 then
		return nil
	end

	local branch = result[1]
	if branch and branch ~= "" then
		return branch
	end

	-- Detached HEAD (e.g., tag checkout): use short commit hash as identifier
	local hash_result = vim.fn.systemlist("git rev-parse --short HEAD")
	if vim.v.shell_error == 0 and hash_result[1] and hash_result[1] ~= "" then
		return hash_result[1]
	end

	return nil
end

--- Gets the origin remote URL for current git repo
---@return string|nil origin_url The origin remote URL, or nil if not available
local function get_origin_url()
	local result = vim.fn.systemlist("git remote get-url origin")
	if vim.v.shell_error == 0 and result[1] and result[1] ~= "" then
		return result[1]
	end
	return nil
end

--- Set custom data directory
--- Expands ~ to home directory and ensures trailing slash
---@param dir string|nil Custom data directory path, or nil to reset to default
function M.set_data_dir(dir)
	if dir == nil then
		custom_data_dir = nil
		return
	end

	local expanded = vim.fn.expand(dir)

	if expanded:sub(-1) ~= "/" then
		expanded = expanded .. "/"
	end

	custom_data_dir = expanded
end

--- Ensures the haunt data directory exists
---@return string data_dir The haunt data directory path
function M.ensure_data_dir()
	local config = require("haunt.config")
	local data_dir = custom_data_dir or config.DEFAULT_DATA_DIR
	vim.fn.mkdir(data_dir, "p")
	return data_dir
end

--- Get git repository information for the current working directory
--- Uses caching with 5-second TTL to avoid repeated system calls
--- @return { root: string|nil, branch: string|nil }
--- Returns a table with:
---   - root: absolute path to git repository root, or nil if not in a git repo
---   - branch: name of current branch, or nil if not in a git repo, detached HEAD, or no commits
function M.get_git_info()
	local now = vim.uv.hrtime() / 1e6 -- Convert to milliseconds

	-- Check if cache is valid
	if _git_info_cache and (now - _cache_time) < CACHE_TTL then
		return _git_info_cache
	end

	-- Cache miss or expired - fetch fresh data
	local result = {
		root = get_git_root(),
		branch = get_git_branch(),
	}

	-- Update cache
	_git_info_cache = result
	_cache_time = now

	return result
end

--- Invalidate the git info cache
--- Call this when you suspect the branch may have changed externally
--- (e.g., on FocusGained, after shell commands, etc.)
function M.invalidate_git_cache()
	_git_info_cache = nil
	_cache_time = 0
end

--- Get the storage path from which bookmarks were last loaded
--- Returns nil if no bookmarks have been loaded yet
---@return string|nil path The storage path, or nil if not set
function M.get_loaded_storage_path()
	return _loaded_storage_path
end

--- Set the storage path from which bookmarks were loaded
--- Called by store.lua after loading bookmarks
---@param path string|nil The storage path to track
function M.set_loaded_storage_path(path)
	_loaded_storage_path = path
end

--- Generates a storage path for the current git repository and branch
--- Uses a 12-character SHA256 hash of "repo_root|branch" for the filename
--- For detached HEAD states (e.g., tag checkouts), uses the short commit hash as identifier
--- Falls back to CWD and "__default__" branch when not in a git repository
--- When per_branch_bookmarks is false, only uses repo_root for the hash (bookmarks shared across branches)
---@return string path The full path to the storage file
function M.get_storage_path()
	local config = require("haunt.config").get()
	local data_dir = M.ensure_data_dir()
	local repo_root = get_git_root() and get_origin_url() or vim.fn.getcwd()

	-- Skip branch scoping if per_branch_bookmarks is disabled
	if not config.per_branch_bookmarks then
		local hash = vim.fn.sha256(repo_root):sub(1, 12)
		return data_dir .. hash .. ".json"
	end

	local branch = get_git_branch() or "__default__"
	local key = repo_root .. "|" .. branch
	local hash = vim.fn.sha256(key):sub(1, 12)

	return data_dir .. hash .. ".json"
end

--- Save bookmarks to JSON file
--- Uses version 2 format (relative paths + repo identifier) when in a git repo with origin remote
--- Falls back to version 1 format (absolute paths) otherwise
---@param bookmarks table Array of bookmark tables to save
---@param filepath? string Optional custom file path (defaults to git-based path)
---@return boolean success True if save was successful, false otherwise
function M.save_bookmarks(bookmarks, filepath)
	-- Validate input
	if type(bookmarks) ~= "table" then
		vim.notify("haunt.nvim: save_bookmarks: bookmarks must be a table", vim.log.levels.ERROR)
		return false
	end

	-- Get storage path
	local storage_path = filepath or M.get_storage_path()
	if not storage_path then
		vim.notify("haunt.nvim: save_bookmarks: could not determine storage path", vim.log.levels.ERROR)
		return false
	end

	-- Ensure storage directory exists
	M.ensure_data_dir()

	-- Check if we're in a git repo with origin remote
	local git_root = get_git_root()
	local origin_url = git_root and get_origin_url() or nil

	local data
	if origin_url then
		-- Version 2: relative paths with repo identifier
		local bookmarks_to_save = {}
		for _, bookmark in ipairs(bookmarks) do
			local bm_copy = vim.deepcopy(bookmark)
			bm_copy.file = utils.to_relative_path(bm_copy.file, git_root)
			table.insert(bookmarks_to_save, bm_copy)
		end
		data = {
			version = 2,
			repo = origin_url,
			bookmarks = bookmarks_to_save,
		}
	else
		data = {
			version = 1,
			bookmarks = bookmarks,
		}
	end

	-- Encode to JSON
	local ok, json_str = pcall(vim.json.encode, data)
	if not ok then
		vim.notify("haunt.nvim: save_bookmarks: JSON encoding failed: " .. tostring(json_str), vim.log.levels.ERROR)
		return false
	end

	-- Write to file
	local write_ok = pcall(vim.fn.writefile, { json_str }, storage_path)
	if not write_ok then
		vim.notify("haunt.nvim: save_bookmarks: failed to write file: " .. storage_path, vim.log.levels.ERROR)
		return false
	end

	return true
end

--- Load bookmarks from JSON file
--- Supports both version 1 (absolute paths) and version 2 (relative paths + repo identifier)
---@param filepath? string Optional custom file path (defaults to git-based path)
---@return table bookmarks Array of bookmarks, or empty table if file doesn't exist or on error
function M.load_bookmarks(filepath)
	-- Get storage path
	local storage_path = filepath or M.get_storage_path()
	if not storage_path then
		vim.notify("haunt.nvim: load_bookmarks: could not determine storage path", vim.log.levels.WARN)
		return {}
	end

	-- Check if file exists
	if vim.fn.filereadable(storage_path) == 0 then
		-- File doesn't exist, return empty table (not an error)
		return {}
	end

	-- Read file
	local ok, lines = pcall(vim.fn.readfile, storage_path)
	if not ok then
		vim.notify("haunt.nvim: load_bookmarks: failed to read file: " .. storage_path, vim.log.levels.ERROR)
		return {}
	end

	-- Join lines into single string
	local json_str = table.concat(lines, "\n")

	-- Decode JSON
	local decode_ok, data = pcall(vim.json.decode, json_str)
	if not decode_ok then
		vim.notify("haunt.nvim: load_bookmarks: JSON decoding failed: " .. tostring(data), vim.log.levels.ERROR)
		return {}
	end

	-- Validate structure
	if type(data) ~= "table" then
		vim.notify("haunt.nvim: load_bookmarks: invalid data structure (not a table)", vim.log.levels.ERROR)
		return {}
	end

	-- Validate version field
	if not data.version then
		vim.notify("haunt.nvim: load_bookmarks: missing version field", vim.log.levels.WARN)
		return {}
	end

	-- Validate bookmarks field
	if type(data.bookmarks) ~= "table" then
		vim.notify("haunt.nvim: load_bookmarks: invalid bookmarks field (not a table)", vim.log.levels.ERROR)
		return {}
	end

	-- Handle different versions
	if data.version == 1 then
		-- Version 1: absolute paths, return as-is
		return data.bookmarks
	elseif data.version == 2 then
		-- Version 2: relative paths, convert to absolute using current git root
		local git_root = get_git_root()
		if not git_root then
			vim.notify(
				"haunt.nvim: load_bookmarks: bookmarks were saved in a git repo, but current dir is not a git repo",
				vim.log.levels.WARN
			)
			return {}
		end

		-- Convert relative paths to absolute
		for _, bookmark in ipairs(data.bookmarks) do
			bookmark.file = utils.to_absolute_path(bookmark.file, git_root)
		end

		return data.bookmarks
	else
		vim.notify("haunt.nvim: load_bookmarks: unsupported version: " .. tostring(data.version), vim.log.levels.ERROR)
		return {}
	end
end

--- Generate a unique bookmark ID
--- @param file string Absolute path to the file
--- @param line number 1-based line number
--- @return string id A 16-character unique identifier
local function generate_bookmark_id(file, line)
	local timestamp = tostring(vim.uv.hrtime())
	local id_key = file .. tostring(line) .. timestamp
	return vim.fn.sha256(id_key):sub(1, 16)
end

--- Create a new bookmark. Does NOT save it!
--- @param file string Absolute path to the file
--- @param line number 1-based line number
--- @param note? string Optional annotation text
--- @return Bookmark|nil bookmark A new bookmark table, or nil if validation fails
--- @return string|nil error_msg Error message if validation fails
function M.create_bookmark(file, line, note)
	-- Validate inputs
	if type(file) ~= "string" or file == "" then
		vim.notify("haunt.nvim: create_bookmark: file must be a non-empty string", vim.log.levels.ERROR)
		return nil, "file must be a non-empty string"
	end

	if type(line) ~= "number" or line < 1 then
		vim.notify("haunt.nvim: create_bookmark: line must be a positive number", vim.log.levels.ERROR)
		return nil, "line must be a positive number"
	end

	if note ~= nil and type(note) ~= "string" then
		vim.notify("haunt.nvim: create_bookmark: note must be nil or a string", vim.log.levels.ERROR)
		return nil, "note must be nil or a string"
	end

	return {
		file = file,
		line = line,
		note = note,
		id = generate_bookmark_id(file, line),
		extmark_id = nil, -- Will be set by display layer
	}
end

--- Validate a bookmark structure
--- @param bookmark any The value to validate
--- @return boolean valid True if the bookmark structure is valid
function M.is_valid_bookmark(bookmark)
	-- Check that bookmark is a table
	if type(bookmark) ~= "table" then
		return false
	end

	-- required fields
	if type(bookmark.file) ~= "string" or bookmark.file == "" then
		return false
	end

	if type(bookmark.line) ~= "number" or bookmark.line < 1 then
		return false
	end

	if type(bookmark.id) ~= "string" or bookmark.id == "" then
		return false
	end

	-- optional fields (nil | right type)
	if bookmark.note ~= nil and type(bookmark.note) ~= "string" then
		return false
	end

	if bookmark.extmark_id ~= nil and type(bookmark.extmark_id) ~= "number" then
		return false
	end

	return true
end

return M
