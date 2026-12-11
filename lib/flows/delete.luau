--!strict

-- Delete worktree: remove the worktree (a dirty one asks for force first),
-- optionally the branch, the record, and the session. A session this window
-- does not hold is closed by handoff through kv instead (see session_ops).

local git = require("../git")
local store = require("../store")
local ui = require("../ui")
local session_ops = require("../session_ops")
local app_state = require("../app_state")

type WorkspaceRecord = store.WorkspaceRecord

local delete = {}

--- Removes the record and closes the session when this window holds it. The
--- close of a session another window made is requested instead: the record is
--- gone either way, and the toast says where the session closes.
local function finalize(cx: WindowCx, rec: WorkspaceRecord, delete_branch: boolean, branch_warning: string?): ()
	local matched = session_ops.find(cx, rec)
	store.remove(rec.id)
	if matched ~= nil then
		session_ops.close(cx, matched.id)
	end
	session_ops.sync_current(cx)
	ui.refresh()
	local session_note: string? = nil
	local sid = rec.session_id
	if matched == nil and sid ~= nil then
		session_ops.request_close(sid)
		session_note = "session '" .. rec.session_name .. "' closes in its window when next used"
	end
	if branch_warning ~= nil then
		local detail = branch_warning
		if session_note ~= nil then
			detail = detail .. "; " .. session_note
		end
		ui.toast(cx, "info", "Worktree deleted (branch kept)", detail)
	elseif session_note ~= nil then
		ui.toast(cx, "info", "Worktree deleted (session elsewhere)", session_note)
	else
		local detail = if delete_branch then rec.branch .. " (branch deleted)" else rec.path
		ui.toast(cx, "success", "Worktree deleted", detail)
	end
end

local function finish_delete(cx: WindowCx, rec: WorkspaceRecord, delete_branch: boolean, force: boolean): ()
	if not delete_branch then
		finalize(cx, rec, false, nil)
		return
	end
	if rec.branch == "" then
		finalize(cx, rec, false, "No branch to delete (detached worktree)")
		return
	end
	git.delete_branch(rec.repo_root, rec.branch, force, function(ok_branch, branch_err, cx2)
		if cx2 == nil then
			return
		end
		if ok_branch then
			finalize(cx2, rec, true, nil)
		else
			finalize(cx2, rec, true, branch_err or ("Could not delete branch " .. rec.branch))
		end
	end)
end

local function execute_delete(cx: WindowCx, rec: WorkspaceRecord, delete_branch: boolean, force: boolean): ()
	git.remove_worktree(rec.repo_root, rec.path, force, function(ok, err, is_dirty, cx1)
		if cx1 == nil then
			return
		end
		if ok then
			finish_delete(cx1, rec, delete_branch, force)
			return
		end

		if is_dirty and not force then
			ui.pick(
				cx1,
				{
					placeholder = "Worktree has uncommitted changes: " .. rec.name,
					icon = "warn",
					action = "confirm",
					items = {
						{
							id = "cancel",
							label = "Cancel",
							detail = "Keep worktree and uncommitted changes",
							icon = "x",
						},
						{
							id = "force_delete",
							label = "Force delete worktree & session",
							detail = "Discard uncommitted changes at " .. rec.path,
							icon = "trash",
						},
					},
				},
				function(choice, cx2)
					if choice.id == "force_delete" then
						execute_delete(cx2, rec, delete_branch, true)
					end
				end
			)
			return
		end

		ui.toast(cx1, "error", "Failed to delete worktree", err or rec.path)
	end)
end

--- The delete picker's choices; a detached worktree has no branch to delete.
local function delete_items(rec: WorkspaceRecord): { PickItem }
	local items: { PickItem } = {
		{
			id = "cancel",
			label = "Cancel",
			detail = "Keep worktree and session",
			icon = "x",
		},
		{
			id = "delete_keep_branch",
			label = "Delete worktree & session (keep branch)",
			detail = "Removes worktree and closes session '" .. rec.session_name .. "'",
			icon = "trash",
		},
	}
	if rec.branch ~= "" then
		table.insert(items, {
			id = "delete_with_branch",
			label = "Delete worktree, session & branch",
			detail = "Removes worktree, closes session, and deletes branch '" .. rec.branch .. "'",
			icon = "trash",
		})
	end
	return items
end

local function confirm_delete_workspace(cx: WindowCx, rec: WorkspaceRecord): ()
	ui.pick(
		cx,
		{
			placeholder = "Delete worktree '" .. rec.name .. "'? (" .. rec.path .. ")",
			icon = "trash",
			action = "confirm",
			items = delete_items(rec),
		},
		function(choice, cx1)
			if choice.id == "delete_keep_branch" then
				execute_delete(cx1, rec, false, false)
			elseif choice.id == "delete_with_branch" and rec.branch ~= "" then
				execute_delete(cx1, rec, true, false)
			end
		end
	)
end

--- Deletes `target_id`'s workspace when given, else the shown session's, else
--- asks which one.
function delete.start(cx: WindowCx, target_id: string?): ()
	session_ops.sync_current(cx)

	if target_id ~= nil then
		local rec = store.get(target_id)
		if rec == nil then
			ui.toast(cx, "error", "Worktree not found", target_id)
			return
		end
		confirm_delete_workspace(cx, rec)
		return
	end

	local active = app_state.active()
	if active ~= nil then
		confirm_delete_workspace(cx, active)
		return
	end

	local all = store.list()
	if #all == 0 then
		ui.toast(cx, "info", "No worktrees to delete")
		return
	end

	local items: { PickItem } = {}
	for _, rec in all do
		table.insert(items, {
			id = rec.id,
			label = rec.session_name,
			detail = rec.path,
			group = rec.repo_name,
			icon = "trash",
		})
	end

	ui.pick(
		cx,
		{
			placeholder = "Select worktree to delete",
			icon = "trash",
			action = "delete",
			items = items,
		},
		function(choice, cx1)
			local rec = store.get(tostring(choice.id))
			if rec ~= nil then
				confirm_delete_workspace(cx1, rec)
			end
		end
	)
end

return delete
