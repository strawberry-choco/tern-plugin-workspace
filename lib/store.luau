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

-- Every window runs this module against the one kv key, so a snapshot taken at
-- window start must never be written back: another window's delete, create or
-- rebind would be silently undone, and a record it made since would be dropped.
-- Reads therefore go through `tern.kv.get`, which re-reads the file when another
-- VM changed it, and every mutation merges into what kv holds now before being
-- written, so the window's own change is the only difference. (Two windows
-- mutating within the same read-then-write gap can still race — kv has one JSON
-- value per key, no compare-and-swap — but the gap is a synchronous block, not
-- the minutes a startup snapshot used to live for.)
--
-- The parsed cache below only avoids re-parsing an unchanged table: it is the
-- exact table `kv.get` last returned. A failed kv read keeps it, as kv keeps its
-- own last good cache and retries on the next call.

local cached_raw: any = nil
local records: { [string]: WorkspaceRecord } = {}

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

local function copy_record(rec: WorkspaceRecord): WorkspaceRecord
	return {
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

local function copy_records(src: { [string]: WorkspaceRecord }): { [string]: WorkspaceRecord }
	local out: { [string]: WorkspaceRecord } = {}
	for id, rec in pairs(src) do
		out[id] = rec
	end
	return out
end

--- The records kv holds now, re-read when another VM changed the file.
local function read_records(): { [string]: WorkspaceRecord }
	local ok, raw = pcall(tern.kv.get, KV_KEY)
	if not ok then
		return records
	end
	if raw == cached_raw then
		return records
	end
	local next_records: { [string]: WorkspaceRecord } = {}
	if type(raw) == "table" then
		for key, raw_record in pairs(raw) do
			if type(key) == "string" then
				local rec = parse_record(key, raw_record)
				if rec ~= nil then
					next_records[rec.id] = rec
				end
			end
		end
	end
	records = next_records
	cached_raw = raw
	return records
end

--- Writes `next_records` as the whole key and takes them as this VM's belief
--- only when the write landed; a failed write is logged and left for the next
--- one to heal, so the cache never holds a change kv did not accept.
local function write_records(next_records: { [string]: WorkspaceRecord }): ()
	local out: { [string]: any } = {}
	for id, rec in pairs(next_records) do
		out[id] = copy_record(rec)
	end
	local ok = pcall(tern.kv.set, KV_KEY, out)
	if not ok then
		tern.log.warn("workspace: kv write failed")
		return
	end
	records = next_records
	-- Not the table `kv.get` returns now: another VM may have written between
	-- the set and the next read, and the cache must not vouch for a table this
	-- VM did not parse.
	cached_raw = nil
end

--- Drops the parsed cache so the next read parses whatever kv holds. Reads
--- already follow other VMs' writes, so this is for hand edits of kv.json.
function store.reload(): ()
	cached_raw = nil
end

--- Stores `rec`, keeping `created_at` above every stored record so the list
--- stays newest first. `tern.now` is a monotonic clock that restarts with the
--- process, so a record made after a restart would otherwise sort last.
function store.upsert(rec: WorkspaceRecord): ()
	local live = read_records()
	local highest = 0
	for _, other in pairs(live) do
		if other.created_at > highest then
			highest = other.created_at
		end
	end
	if rec.created_at <= highest then
		rec.created_at = highest + 1
	end
	local next_records = copy_records(live)
	next_records[rec.id] = rec
	write_records(next_records)
end

function store.remove(id: string): WorkspaceRecord?
	local live = read_records()
	local existing = live[id]
	if existing == nil then
		return nil
	end
	local next_records = copy_records(live)
	next_records[id] = nil
	write_records(next_records)
	return existing
end

function store.get(id: string): WorkspaceRecord?
	return read_records()[id]
end

function store.list(): { WorkspaceRecord }
	local live = read_records()
	local out: { WorkspaceRecord } = {}
	for _, rec in pairs(live) do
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
	local n = 0
	for _ in pairs(read_records()) do
		n += 1
	end
	return n
end

function store.find_by_session(session_id: number?, session_name: string?): WorkspaceRecord?
	local live = read_records()
	if session_id ~= nil then
		for _, rec in pairs(live) do
			if rec.session_id == session_id then
				return rec
			end
		end
	end
	if session_name ~= nil and session_name ~= "" then
		for _, rec in pairs(live) do
			if rec.session_name == session_name then
				return rec
			end
		end
	end
	return nil
end

function store.find_by_cwd(cwd: string?): WorkspaceRecord?
	if cwd == nil or cwd == "" then
		return nil
	end
	local live = read_records()
	local best: WorkspaceRecord? = nil
	local best_len = 0
	for _, rec in pairs(live) do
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
	local best: WorkspaceRecord? = nil
	for _, rec in pairs(read_records()) do
		if rec.repo_root == repo_root and rec.branch == branch then
			if best == nil or rec.created_at > best.created_at then
				best = rec
			end
		end
	end
	return best
end

--- Rebinds one record: the merge reads what kv holds now, so a record deleted in
--- another window is simply gone and nothing is written back for it.
function store.bind_session(id: string, session_id: number, session_name: string): ()
	local live = read_records()
	local rec = live[id]
	if rec == nil then
		return
	end
	if rec.session_id == session_id and rec.session_name == session_name then
		return
	end
	local next_records = copy_records(live)
	local next_rec = copy_record(rec)
	next_rec.session_id = session_id
	next_rec.session_name = session_name
	next_records[id] = next_rec
	write_records(next_records)
end

function store.clear_session(session_id: number): boolean
	local live = read_records()
	local next_records: { [string]: WorkspaceRecord } = {}
	local changed = false
	for id, rec in pairs(live) do
		if rec.session_id == session_id then
			local next_rec = copy_record(rec)
			next_rec.session_id = nil
			next_records[id] = next_rec
			changed = true
		else
			next_records[id] = rec
		end
	end
	if changed then
		write_records(next_records)
	end
	return changed
end

return store
