--!strict

-- Switch worktree: show an existing workspace's session, or make one the first
-- time it is opened here. `open` is the single place that decides, so the switch
-- command, the widget card, the switcher and the from-branch flow agree.

local store = require("../store")
local ui = require("../ui")
local session_ops = require("../session_ops")
local app_state = require("../app_state")

type WorkspaceRecord = store.WorkspaceRecord

local switch = {}

--- Shows `rec`'s session when this window holds it, else opens one in its
--- directory and binds the record to it.
function switch.open(cx: WindowCx, rec: WorkspaceRecord): ()
	local existing = session_ops.find(cx, rec)
	if existing ~= nil then
		store.bind_session(rec.id, existing.id, existing.name)
		session_ops.switch(cx, existing.id)
		session_ops.sync_current(cx)
		return
	end
	if not tern.fs.exists(rec.path) then
		ui.toast(cx, "error", "Worktree directory missing", rec.path)
		return
	end
	local created, create_err = session_ops.create(cx, {
		name = session_ops.unique_name(cx, rec.session_name),
		cwd = rec.path,
	})
	if created == nil then
		tern.log.warn("workspace: session create failed", rec.path, tostring(create_err))
		ui.toast(cx, "error", "Could not open the worktree's session", tostring(create_err))
		return
	end
	store.bind_session(rec.id, created.id, created.name)
	app_state.set_active(store.get(rec.id))
	ui.refresh()
end

--- Asks which worktree to show, marking the one the window is in.
function switch.start(cx: WindowCx): ()
	session_ops.sync_current(cx)
	local all = store.list()
	if #all == 0 then
		ui.toast(cx, "info", "No worktrees yet", "Run 'Create worktree' to make one")
		return
	end

	local items: { PickItem } = {}
	local active = app_state.active()
	local active_id = if active ~= nil then active.id else nil
	for _, rec in all do
		table.insert(items, {
			id = rec.id,
			label = if rec.branch ~= "" then rec.branch else rec.name,
			detail = rec.path,
			group = rec.repo_name,
			icon = "tree",
			current = (rec.id == active_id),
		})
	end

	ui.pick(
		cx,
		{
			placeholder = "Switch to worktree",
			icon = "tree",
			action = "open",
			items = items,
		},
		function(choice, cx1)
			local rec = store.get(tostring(choice.id))
			if rec ~= nil then
				switch.open(cx1, rec)
			end
		end
	)
end

return switch
