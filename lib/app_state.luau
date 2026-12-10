--!strict

-- The window half's own mutable state, one place for it: the workspace the
-- shown session belongs to, and the branch a create flow is making a worktree
-- for (the one slow step chrome reports as `Creating <branch>`). Renderers read
-- it; flows write it. It holds no Tern handles, so nothing here expires.

local store = require("./store")

type WorkspaceRecord = store.WorkspaceRecord

local app_state = {}

local active_workspace: WorkspaceRecord? = nil
local creating_branch: string? = nil

function app_state.active(): WorkspaceRecord?
	return active_workspace
end

--- Sets the active workspace; true when the id changed.
function app_state.set_active(rec: WorkspaceRecord?): boolean
	local prev_id = if active_workspace ~= nil then active_workspace.id else nil
	local next_id = if rec ~= nil then rec.id else nil
	active_workspace = rec
	return prev_id ~= next_id
end

function app_state.creating(): string?
	return creating_branch
end

--- Sets the branch being created; true when it changed.
function app_state.set_creating(branch: string?): boolean
	if creating_branch == branch then
		return false
	end
	creating_branch = branch
	return true
end

return app_state
