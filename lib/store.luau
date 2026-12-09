--!strict

local config = require("./config")

local store = {}

export type WorkspaceRecord = {
	id: string,
	name: string,
	branch: string,
	path: string,
	repo_root: string,
	repo_name: string,
	base_branch: string,
	session_name: string,
	session_id: number?,
	created_at: number,
}

local KV_KEY = "workspaces"

-- In-memory mirror so pure chrome formatters (4 ms budget) never read disk.
local records: { [string]: WorkspaceRecord } = {}
local loaded = false

local function parse_record(key: string, raw: any): WorkspaceRecord?
	if type(raw) ~= "table" then
		return nil
	end
	if
		type(raw.name) ~= "string"
		or type(raw.branch) ~= "string"
		or type(raw.path) ~= "string"
		or type(raw.repo_root) ~= "string"
		or type(raw.repo_name) ~= "string"
		or type(raw.session_name) ~= "string"
	then
		return nil
	end
	return {
		id = if type(raw.id) == "string" then raw.id else key,
		name = raw.name,
		branch = raw.branch,
		path = config.trim_path(raw.path),
		repo_root = config.trim_path(raw.repo_root),
		repo_name = raw.repo_name,
		base_branch = if type(raw.base_branch) == "string" then raw.base_branch else "",
		session_name = raw.session_name,
		session_id = if type(raw.session_id) == "number" then raw.session_id else nil,
		created_at = if type(raw.created_at) == "number" then raw.created_at else 0,
	}
end

function store.reload(): ()
	local next_records: { [string]: WorkspaceRecord } = {}
	local ok, stored = pcall(tern.kv.get, KV_KEY)
	if ok and type(stored) == "table" then
		for key, raw in pairs(stored) do
			if type(key) == "string" then
				local rec = parse_record(key, raw)
				if rec ~= nil then
					next_records[rec.id] = rec
				end
			end
		end
	end
	records = next_records
	loaded = true
end

local function ensure_loaded(): ()
	if not loaded then
		store.reload()
	end
end

local function persist(): ()
	local out: { [string]: any } = {}
	for id, rec in pairs(records) do
		out[id] = {
			id = rec.id,
			name = rec.name,
			branch = rec.branch,
			path = rec.path,
			repo_root = rec.repo_root,
			repo_name = rec.repo_name,
			base_branch = rec.base_branch,
			session_name = rec.session_name,
			session_id = rec.session_id,
			created_at = rec.created_at,
		}
	end
	tern.kv.set(KV_KEY, out)
end

function store.get(id: string): WorkspaceRecord?
	ensure_loaded()
	return records[id]
end

function store.list(): { WorkspaceRecord }
	ensure_loaded()
	local out: { WorkspaceRecord } = {}
	for _, rec in pairs(records) do
		table.insert(out, rec)
	end
	table.sort(out, function(a, b)
		if a.created_at ~= b.created_at then
			return a.created_at > b.created_at
		end
		return a.session_name < b.session_name
	end)
	return out
end

function store.count(): number
	ensure_loaded()
	local n = 0
	for _ in pairs(records) do
		n += 1
	end
	return n
end

--- Stores `rec`, keeping `created_at` above every stored record so the list
--- stays newest first. `tern.now` is a monotonic clock that restarts with the
--- process, so a record made after a restart would otherwise sort last.
function store.upsert(rec: WorkspaceRecord): ()
	ensure_loaded()
	local highest = 0
	for _, other in pairs(records) do
		if other.created_at > highest then
			highest = other.created_at
		end
	end
	if rec.created_at <= highest then
		rec.created_at = highest + 1
	end
	records[rec.id] = rec
	persist()
end

function store.remove(id: string): WorkspaceRecord?
	ensure_loaded()
	local existing = records[id]
	if existing == nil then
		return nil
	end
	records[id] = nil
	persist()
	return existing
end

function store.find_by_session(session_id: number?, session_name: string?): WorkspaceRecord?
	ensure_loaded()
	if session_id ~= nil then
		for _, rec in pairs(records) do
			if rec.session_id == session_id then
				return rec
			end
		end
	end
	if session_name ~= nil and session_name ~= "" then
		for _, rec in pairs(records) do
			if rec.session_name == session_name then
				return rec
			end
		end
	end
	return nil
end

function store.find_by_cwd(cwd: string?): WorkspaceRecord?
	ensure_loaded()
	if cwd == nil or cwd == "" then
		return nil
	end
	local best: WorkspaceRecord? = nil
	local best_len = 0
	for _, rec in pairs(records) do
		if config.is_path_inside(cwd, rec.path) and #rec.path > best_len then
			best = rec
			best_len = #rec.path
		end
	end
	return best
end
--- The newest recorded workspace for one branch of one repository. Git checks a branch out in
--- at most one worktree, so at most one record is live; a stale one (its worktree moved or
--- re-made by hand) sorts after any live record.
function store.find_by_branch(repo_root: string, branch: string): WorkspaceRecord?
	ensure_loaded()
	local best: WorkspaceRecord? = nil
	for _, rec in pairs(records) do
		if rec.repo_root == repo_root and rec.branch == branch then
			if best == nil or rec.created_at > best.created_at then
				best = rec
			end
		end
	end
	return best
end

function store.bind_session(id: string, session_id: number, session_name: string): ()
	ensure_loaded()
	local rec = records[id]
	if rec == nil then
		return
	end
	if rec.session_id == session_id and rec.session_name == session_name then
		return
	end
	rec.session_id = session_id
	rec.session_name = session_name
	persist()
end

function store.clear_session(session_id: number): boolean
	ensure_loaded()
	local changed = false
	for _, rec in pairs(records) do
		if rec.session_id == session_id then
			rec.session_id = nil
			changed = true
		end
	end
	if changed then
		persist()
	end
	return changed
end

return store
