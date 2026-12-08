--!strict

local config = {}

export type Config = {
	base_branch: string,
	setup_commands: { string },
	location: string,
}

--- The effective settings for one repository: each string setting carries the scope it came
--- from, while `setup_commands` resolves through those same scopes without one.
export type Effective = {
	base_branch: string,
	base_branch_source: string,
	setup_commands: { string },
	setup_commands_source: string,
	location: string,
	location_source: string,
}

local KV_KEY = "config"
local REPO_CONFIG_FILE = ".tern/workspace-config.json"

config.MAX_SETUP_COMMANDS = 32

config.DEFAULTS = {
	base_branch = "",
	location = "~/workspaces",
}

config.SOURCE_AUTO = "auto-detect"
config.SOURCE_REPO = "this repo"
config.SOURCE_REPO_FILE = REPO_CONFIG_FILE
config.SOURCE_GLOBAL = "all repos"

local function trim_whitespace(s: string): string
	local out = string.gsub(s, "^%s*(.-)%s*$", "%1")
	return out
end

local function nonempty_string(value: any): string?
	if type(value) == "string" then
		local trimmed = trim_whitespace(value)
		if trimmed ~= "" then
			return trimmed
		end
	end
	return nil
end

--- A command without its trailing `;` runs: entries join into one `; `-separated line, where
--- `;;` is a syntax error the shell reports before running any of it.
local function strip_trailing_semicolons(command: string): string
	local stripped = string.gsub(command, "%;[%s;]*$", "")
	return trim_whitespace(stripped)
end

--- One scope's configured setup commands: a single command string, or an array of them.
--- `nil` when that scope says nothing, so the next one applies; an empty list is an override
--- that means "run nothing here".
local function setup_command_list(value: any): { string }?
	if type(value) == "string" then
		local one = strip_trailing_semicolons(value)
		if one == "" then
			return {}
		end
		return { one }
	end
	if type(value) ~= "table" then
		return nil
	end
	local commands: { string } = {}
	for _, entry in ipairs(value) do
		if type(entry) == "string" then
			local command = strip_trailing_semicolons(entry)
			if command ~= "" and #commands < config.MAX_SETUP_COMMANDS then
				table.insert(commands, command)
			end
		end
	end
	return commands
end

function config.trim_path(path: string): string
	if path == "/" then
		return "/"
	end
	local out = string.gsub(path, "/+$", "")
	if out == "" then
		return "/"
	end
	return out
end

function config.basename(path: string): string
	local trimmed = config.trim_path(path)
	if trimmed == "/" then
		return "root"
	end
	return string.match(trimmed, "([^/]+)$") or trimmed
end

function config.dirname(path: string): string?
	local trimmed = config.trim_path(path)
	if trimmed == "/" then
		return nil
	end
	local parent = string.match(trimmed, "^(.*)/[^/]+$")
	if parent == nil then
		return nil
	end
	if parent == "" then
		return "/"
	end
	return parent
end

function config.normalize_path(path: string): string
	local is_abs = string.sub(path, 1, 1) == "/"
	local parts: { string } = {}
	for part in string.gmatch(path, "[^/]+") do
		if part == ".." then
			if #parts > 0 and parts[#parts] ~= ".." then
				table.remove(parts)
			elseif not is_abs then
				table.insert(parts, "..")
			end
		elseif part ~= "." and part ~= "" then
			table.insert(parts, part)
		end
	end
	local joined = table.concat(parts, "/")
	if is_abs then
		return "/" .. joined
	end
	return if joined == "" then "." else joined
end

function config.is_path_inside(child: string, parent: string): boolean
	if child == "" or parent == "" then
		return false
	end
	local norm_child = config.trim_path(child)
	local norm_parent = config.trim_path(parent)
	if norm_child == norm_parent then
		return true
	end
	if norm_parent == "/" then
		return string.sub(norm_child, 1, 1) == "/"
	end
	local prefix = norm_parent .. "/"
	return string.sub(norm_child, 1, #prefix) == prefix
end

function config.validate_branch_name(name: string): (boolean, string?)
	local trimmed = trim_whitespace(name)
	if trimmed == "" then
		return false, "Branch name cannot be empty"
	end
	if trimmed ~= name then
		return false, "Branch name cannot have leading or trailing whitespace"
	end
	if string.find(name, "%s") then
		return false, "Branch name cannot contain whitespace"
	end
	if string.sub(name, 1, 1) == "-" then
		return false, "Branch name cannot start with '-'"
	end
	if string.sub(name, 1, 1) == "/" or string.sub(name, -1) == "/" then
		return false, "Branch name cannot start or end with '/'"
	end
	if string.find(name, "//", 1, true) then
		return false, "Branch name cannot contain '//'"
	end
	if string.find(name, "..", 1, true) then
		return false, "Branch name cannot contain '..'"
	end
	if string.find(name, "@{", 1, true) then
		return false, "Branch name cannot contain '@{'"
	end
	if string.find(name, "[~^:?*%[\\]") then
		return false, "Branch name contains invalid git ref characters"
	end
	if string.sub(name, -5) == ".lock" or string.sub(name, -1) == "." then
		return false, "Branch name cannot end with '.' or '.lock'"
	end
	if string.find(name, "/%.") or string.sub(name, 1, 1) == "." then
		return false, "Branch path segments cannot start with '.'"
	end
	return true, nil
end

function config.slugify_branch(name: string): string
	local slug = string.gsub(name, "[/\\]+", "-")
	slug = string.gsub(slug, "[^%w%.%-%_]+", "-")
	slug = string.gsub(slug, "%-+", "-")
	slug = string.gsub(slug, "^%-+", "")
	slug = string.gsub(slug, "%-+$", "")
	if slug == "" then
		return "workspace"
	end
	return slug
end

function config.expand_location(location: string, repo_root: string, home_override: string?): (string?, string?)
	local trimmed = trim_whitespace(location)
	if trimmed == "" then
		trimmed = config.DEFAULTS.location
	end
	if trimmed == "~" or string.sub(trimmed, 1, 2) == "~/" then
		local home = home_override or tern.getenv("HOME")
		if home == nil or home == "" then
			return nil, "HOME environment variable is not set"
		end
		return config.normalize_path(config.trim_path(home) .. string.sub(trimmed, 2)), nil
	end
	if string.sub(trimmed, 1, 1) == "/" then
		return config.normalize_path(trimmed), nil
	end
	return config.normalize_path(config.trim_path(repo_root) .. "/" .. trimmed), nil
end

function config.resolve_workspace_dir(
	location: string,
	repo_root: string,
	branch_name: string,
	home_override: string?
): (string?, string?)
	local base_dir, err = config.expand_location(location, repo_root, home_override)
	if base_dir == nil then
		return nil, err
	end
	local repo_name = config.basename(repo_root)
	local slug = config.slugify_branch(branch_name)
	return config.trim_path(base_dir) .. "/" .. repo_name .. "/" .. slug, nil
end

--- The stored settings table: `{ base_branch, location, repos = { [root] = {...} } }`.
local function read_raw(): { [string]: any }
	local ok, stored = pcall(tern.kv.get, KV_KEY)
	if ok and type(stored) == "table" then
		return stored
	end
	return {}
end

local function write_raw(raw: { [string]: any }): ()
	tern.kv.set(KV_KEY, raw)
end

--- The storage key for a repository: the git-canonical repository root, as
--- `lib/git.luau`'s `resolve_repo_root` returns it, so every path into one
--- repository — a subdirectory, another linked worktree — names one entry.
function config.repo_key(repo_root: string): string
	return config.trim_path(repo_root)
end

--- One repository's own stored overrides, or nil when it has none.
local function repo_entry(raw: { [string]: any }, repo_root: string): { [string]: any }?
	local repos = raw.repos
	if type(repos) ~= "table" then
		return nil
	end
	local entry = repos[config.repo_key(repo_root)]
	if type(entry) ~= "table" then
		return nil
	end
	return entry
end

--- `.tern/workspace-config.json` in the repository, when one is readable.
local function repo_file(repo_root: string): { [string]: any }?
	local path = config.trim_path(repo_root) .. "/" .. REPO_CONFIG_FILE
	if not tern.fs.exists(path) then
		return nil
	end
	local ok_read, text = pcall(tern.fs.read, path, 65536)
	if not ok_read or type(text) ~= "string" then
		return nil
	end
	local ok_dec, decoded = pcall(tern.json.decode, text)
	if not ok_dec or type(decoded) ~= "table" then
		return nil
	end
	return decoded
end

--- The settings in effect for `repo_root`, and the source of each value.
--- Precedence: this repo's stored setting, the repo's config file, the setting for all repos.
function config.load_for_repo(repo_root: string?): Effective
	local raw = read_raw()
	local entry = if repo_root ~= nil then repo_entry(raw, repo_root) else nil
	local file = if repo_root ~= nil then repo_file(repo_root) else nil

	local global_branch = nonempty_string(raw.base_branch) or ""
	local global_location = nonempty_string(raw.location) or config.DEFAULTS.location

	local base_branch: string
	local base_source: string
	if entry ~= nil and type(entry.base_branch) == "string" then
		base_branch = trim_whitespace(entry.base_branch)
		base_source = config.SOURCE_REPO
	elseif file ~= nil and type(file.base_branch) == "string" then
		base_branch = trim_whitespace(file.base_branch)
		base_source = config.SOURCE_REPO_FILE
	elseif global_branch ~= "" then
		base_branch = global_branch
		base_source = config.SOURCE_GLOBAL
	else
		base_branch = ""
		base_source = config.SOURCE_AUTO
	end

	local location: string
	local location_source: string
	local entry_location = if entry ~= nil then nonempty_string(entry.location) else nil
	local file_location = if file ~= nil then nonempty_string(file.location) else nil
	if entry_location ~= nil then
		location = entry_location
		location_source = config.SOURCE_REPO
	elseif file_location ~= nil then
		location = file_location
		location_source = config.SOURCE_REPO_FILE
	else
		location = global_location
		location_source = config.SOURCE_GLOBAL
	end

	local global_commands = setup_command_list(raw.setup_commands)
	local entry_commands = if entry ~= nil then setup_command_list(entry.setup_commands) else nil
	local file_commands = if file ~= nil then setup_command_list(file.setup_commands) else nil

	local setup_commands: { string }
	local setup_commands_source: string
	if entry_commands ~= nil then
		setup_commands = entry_commands
		setup_commands_source = config.SOURCE_REPO
	elseif file_commands ~= nil then
		setup_commands = file_commands
		setup_commands_source = config.SOURCE_REPO_FILE
	elseif global_commands ~= nil then
		setup_commands = global_commands
		setup_commands_source = config.SOURCE_GLOBAL
	else
		setup_commands = {}
		setup_commands_source = config.SOURCE_AUTO
	end

	return {
		base_branch = base_branch,
		base_branch_source = base_source,
		setup_commands = setup_commands,
		setup_commands_source = setup_commands_source,
		location = location,
		location_source = location_source,
	}
end

--- The settings shared by every repository (a repository may override them).
function config.load_global(): Config
	local raw = read_raw()
	return {
		base_branch = nonempty_string(raw.base_branch) or "",
		setup_commands = setup_command_list(raw.setup_commands) or {},
		location = nonempty_string(raw.location) or config.DEFAULTS.location,
	}
end

function config.set_global_base_branch(branch: string): ()
	local raw = read_raw()
	local trimmed = trim_whitespace(branch)
	if trimmed == "" then
		raw.base_branch = nil
	else
		raw.base_branch = trimmed
	end
	write_raw(raw)
end

function config.set_global_location(location: string): ()
	local raw = read_raw()
	local trimmed = trim_whitespace(location)
	if trimmed == "" or trimmed == config.DEFAULTS.location then
		raw.location = nil
	else
		raw.location = trimmed
	end
	write_raw(raw)
end

--- Sets this repository's own base branch (an empty string means auto-detect here).
function config.set_repo_base_branch(repo_root: string, branch: string): ()
	local raw = read_raw()
	local repos = if type(raw.repos) == "table" then raw.repos else {}
	local entry: { [string]: any } = if type(repos[config.repo_key(repo_root)]) == "table"
		then repos[config.repo_key(repo_root)]
		else {}
	entry.base_branch = trim_whitespace(branch)
	repos[config.repo_key(repo_root)] = entry
	raw.repos = repos
	write_raw(raw)
end

--- Whether this repository stores a base branch of its own.
function config.repo_base_branch_override(repo_root: string): boolean
	local entry = repo_entry(read_raw(), repo_root)
	return entry ~= nil and entry.base_branch ~= nil
end

--- Whether this repository stores a setup-command list of its own.
function config.repo_setup_commands_override(repo_root: string): boolean
	local entry = repo_entry(read_raw(), repo_root)
	return entry ~= nil and entry.setup_commands ~= nil
end

--- Drops one key of this repository's stored entry, keeping its other settings.
local function clear_repo_key(repo_root: string, key: string): ()
	local raw = read_raw()
	local repos = raw.repos
	if type(repos) ~= "table" then
		return
	end
	local entry = repos[config.repo_key(repo_root)]
	if type(entry) ~= "table" then
		return
	end
	entry[key] = nil
	if next(entry) == nil then
		repos[config.repo_key(repo_root)] = nil
	end
	if next(repos) == nil then
		raw.repos = nil
	end
	write_raw(raw)
end

--- Drops this repository's own base branch; the next scope applies again.
function config.clear_repo_base_branch(repo_root: string): ()
	clear_repo_key(repo_root, "base_branch")
end

--- Drops this repository's own setup commands; the next scope applies again.
function config.clear_repo_setup_commands(repo_root: string): ()
	clear_repo_key(repo_root, "setup_commands")
end

--- Sets this repository's own setup commands (an empty list means "run nothing here").
function config.set_repo_setup_commands(repo_root: string, commands: { string }): ()
	local raw = read_raw()
	local repos = if type(raw.repos) == "table" then raw.repos else {}
	local key = config.repo_key(repo_root)
	local entry: { [string]: any } = if type(repos[key]) == "table" then repos[key] else {}
	entry.setup_commands = setup_command_list(commands) or {}
	repos[key] = entry
	raw.repos = repos
	write_raw(raw)
end

--- Sets the setup commands shared by every repository (an empty list clears the key).
function config.set_global_setup_commands(commands: { string }): ()
	local raw = read_raw()
	local list = setup_command_list(commands) or {}
	if next(list) == nil then
		raw.setup_commands = nil
	else
		raw.setup_commands = list
	end
	write_raw(raw)
end

--- Drops the shared settings and every repository's overrides.
function config.reset_all(): ()
	tern.kv.set(KV_KEY, {})
end

return config
