--!strict

-- Attach an existing worktree: git already has the directory, so a click opens
-- a session in it and never runs `git worktree add`. The worktree is recorded
-- first when the plugin never made it, so switch, delete and the chrome treat
-- it like any other workspace.

local config = require("../config")
local store = require("../store")
local ui = require("../ui")
local switch = require("../flows/switch")

type WorkspaceRecord = store.WorkspaceRecord

local attach = {}

--- The record for a worktree git already has. A recorded workspace answers by
--- its path first, then by its branch (git spells paths physically, so a
--- record can hold `/tmp/...` where git reports `/private/tmp/...`). A worktree
--- the plugin never recorded gets one, with no branch when HEAD is detached.
local function record_for(repo_root: string, path: string, branch: string?): WorkspaceRecord
	local id = tern.sha256(path):sub(1, 16)
	local existing = store.get(id)
	if existing ~= nil then
		return existing
	end
	local branch_name = if branch ~= nil then branch else ""
	if branch_name ~= "" then
		local by_branch = store.find_by_branch(repo_root, branch_name)
		-- A record whose directory is gone points at a worktree moved by hand;
		-- the path git lists now is the one to record and open.
		if by_branch ~= nil and tern.fs.exists(by_branch.path) then
			return by_branch
		end
	end
	local name = if branch_name ~= "" then branch_name else config.basename(path)
	local repo_name = config.basename(repo_root)
	local rec: WorkspaceRecord = {
		id = id,
		name = name,
		branch = branch_name,
		path = path,
		repo_root = repo_root,
		repo_name = repo_name,
		base_branch = "",
		session_name = repo_name .. "/" .. name,
		session_id = nil,
		created_at = math.floor(tern.now()),
	}
	store.upsert(rec)
	return store.get(id) or rec
end

--- Opens the session of an existing worktree at `path`. The directory is never
--- created or checked out here: `switch.open` only makes the session that was
--- missing.
function attach.open(cx: WindowCx, repo_root: string, path: string, branch: string?): ()
	if not tern.fs.exists(path) then
		ui.toast(cx, "error", "Worktree directory missing", path)
		return
	end
	switch.open(cx, record_for(repo_root, path, branch))
end

return attach
