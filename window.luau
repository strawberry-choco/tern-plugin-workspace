--!strict

local config = require("./lib/config")
local git = require("./lib/git")
local store = require("./lib/store")

type WorkspaceRecord = store.WorkspaceRecord

local WIDGET_ID = "workspaces"
local MAX_CARD_WORKSPACES = 30

local active_workspace: WorkspaceRecord? = nil

-- The branch a create flow is making a worktree for, while `git worktree add` runs: that call is
-- the one step of the flow slow enough to notice, and chrome is the only surface a window half has.
local creating_branch: string? = nil

local function set_creating(branch: string?): ()
	if creating_branch == branch then
		return
	end
	creating_branch = branch
	tern.chrome.refresh()
end

local function clip(s: string, max_len: number): string
	if #s <= max_len then
		return s
	end
	if max_len <= 1 then
		return string.sub(s, 1, max_len)
	end
	return string.sub(s, 1, max_len - 1) .. "…"
end

local function trim(s: string): string
	local out = string.gsub(s, "^%s*(.-)%s*$", "%1")
	return out
end

local function focused_cwd(cx: WindowCx): string?
	local focused = cx.session:focused()
	if focused ~= nil then
		local pane = cx.session:pane(focused)
		if pane ~= nil and pane.cwd ~= nil and pane.cwd ~= "" then
			return pane.cwd
		end
	end
	for _, tab in cx.session:tabs() do
		if tab.cwd ~= nil and tab.cwd ~= "" then
			return tab.cwd
		end
	end
	return nil
end

local function find_matching_session(cx: WindowCx, rec: WorkspaceRecord): ManagedSession?
	local ok, sessions = pcall(function()
		return cx.sessions:list()
	end)
	if not ok or type(sessions) ~= "table" then
		return nil
	end
	if rec.session_id ~= nil then
		for _, s in sessions do
			if s.id == rec.session_id then
				return s
			end
		end
	end
	for _, s in sessions do
		if s.name == rec.session_name then
			return s
		end
	end
	return nil
end

local function unique_session_name(cx: WindowCx, base_name: string): string
	local existing: { [string]: boolean } = {}
	local ok, sessions = pcall(function()
		return cx.sessions:list()
	end)
	if ok and type(sessions) == "table" then
		for _, s in sessions do
			existing[s.name] = true
		end
	end
	if not existing[base_name] then
		return base_name
	end
	local n = 2
	while existing[base_name .. " (" .. tostring(n) .. ")"] do
		n += 1
	end
	return base_name .. " (" .. tostring(n) .. ")"
end

local function sync_current_session(cx: WindowCx): ()
	local ok, cur = pcall(function()
		return cx.sessions:current()
	end)
	local matched: WorkspaceRecord? = nil
	if ok and cur ~= nil then
		matched = store.find_by_session(cur.id, cur.name)
		if matched ~= nil then
			store.bind_session(matched.id, cur.id, cur.name)
		end
	end

	local prev_id = if active_workspace ~= nil then active_workspace.id else nil
	local next_id = if matched ~= nil then matched.id else nil
	active_workspace = matched
	if prev_id ~= next_id then
		tern.chrome.refresh()
	end
end

local function resolve_active_for_pane(pane: StatusPaneInfo?): WorkspaceRecord?
	if active_workspace ~= nil then
		return active_workspace
	end
	if pane ~= nil and pane.cwd ~= nil and pane.cwd ~= "" then
		return store.find_by_cwd(pane.cwd)
	end
	return nil
end

local function open_or_switch_workspace(cx: WindowCx, rec: WorkspaceRecord): ()
	local existing = find_matching_session(cx, rec)
	if existing ~= nil then
		store.bind_session(rec.id, existing.id, existing.name)
		cx.sessions:switch(existing.id)
		sync_current_session(cx)
		return
	end
	if not tern.fs.exists(rec.path) then
		cx:toast("error", "Workspace directory missing", rec.path)
		return
	end
	local session_name = unique_session_name(cx, rec.session_name)
	local ok_session, created_or_err = pcall(function()
		return cx.sessions:create({
			name = session_name,
			cwd = rec.path,
		})
	end)
	local created: ManagedSession? = if ok_session then created_or_err else nil
	if created == nil then
		tern.log.warn("workspace: session create failed", rec.path, tostring(created_or_err))
		cx:toast("error", "Could not open the workspace's session", tostring(created_or_err))
		return
	end
	store.bind_session(rec.id, created.id, created.name)
	active_workspace = store.get(rec.id)
	tern.chrome.refresh()
end

--- The shell pane of `session_id`: the focused pane when it belongs to that session, else the
--- session's first terminal pane. nil when the session has no shell to type into.
local function session_shell_pane(cx: WindowCx, session_id: number): number?
	local tabs: { [number]: boolean } = {}
	for _, info in cx.session:sessions() do
		if info.id == session_id then
			for _, tab in info.tabs do
				tabs[tab] = true
			end
		end
	end
	if next(tabs) == nil then
		return nil
	end

	local focused = cx.session:focused()
	if focused ~= nil then
		local pane = cx.session:pane(focused)
		if pane ~= nil and pane.tab ~= nil and tabs[pane.tab] == true then
			return focused
		end
	end

	for _, pane in cx.session:panes() do
		if pane.kind == "terminal" and pane.tab ~= nil and tabs[pane.tab] == true then
			return pane.pane
		end
	end
	return nil
end

--- Types the configured setup commands into the new session's shell, so they run where the
--- user can watch, interrupt and re-run them: a command that fails leaves the workspace, its
--- session and its record in place. The list becomes one line, which the shell parses whole
--- before running any of it, so a command that reads stdin cannot swallow the ones after it.
local function run_setup_commands(cx: WindowCx, session_id: number, commands: { string }): ()
	if #commands == 0 then
		return
	end
	local pane = session_shell_pane(cx, session_id)
	if pane == nil then
		cx:toast("error", "Setup commands not run", "The new session has no shell pane")
		return
	end
	cx:run(pane, table.concat(commands, "; ") .. "\r")
end

--- The second line of a base-branch failure: git's or the plugin's own reason, plus the scope that
--- named the branch, since that setting is the one the user has to change.
local function base_branch_detail(effective: config.Effective, err: string?): string
	local detail = err or "Check workspace settings"
	if effective.base_branch == "" then
		return detail
	end
	return detail .. " · base branch from " .. effective.base_branch_source
end

--- Where the workspace for `branch_name` would go, or nil after reporting why it cannot: the
--- location setting is unusable, or the directory already exists — a recorded workspace there is
--- switched to instead of failing, anything else asks for the setting to change.
local function resolve_free_worktree_dir(
	cx: WindowCx,
	effective_cfg: config.Effective,
	repo_root: string,
	branch_name: string
): string?
	local worktree_path, path_err =
		config.resolve_workspace_dir(effective_cfg.location, repo_root, branch_name)
	if worktree_path == nil then
		cx:toast("error", "Invalid workspace location", path_err or effective_cfg.location)
		return nil
	end
	if tern.fs.exists(worktree_path) then
		local existing_rec = store.get(tern.sha256(worktree_path):sub(1, 16))
		if existing_rec ~= nil then
			open_or_switch_workspace(cx, existing_rec)
			cx:toast("info", "Switched to existing workspace", existing_rec.name)
		else
			cx:toast(
				"error",
				"Workspace path already exists",
				worktree_path .. " · change the Workspace location setting (" .. effective_cfg.location_source .. ")"
			)
		end
		return nil
	end
	return worktree_path
end

--- Makes the worktree, opens its session, records the workspace, and types the setup commands.
--- `base_branch` names where a NEW `branch_name` starts — `git worktree add` reads it only when
--- the branch does not exist — and the from-branch flow passes the branch itself, so a branch
--- that vanished mid-flow fails instead of quietly making a different workspace.
local function create_workspace(
	cx: WindowCx,
	repo_root: string,
	repo_name: string,
	effective_cfg: config.Effective,
	branch_name: string,
	base_branch: string,
	worktree_path: string
): ()
	set_creating(branch_name)
	git.create_worktree(repo_root, worktree_path, branch_name, base_branch, function(ok, add_err, cx1)
		if cx1 == nil then
			creating_branch = nil
			return
		end
		set_creating(nil)
		if not ok then
			cx1:toast("error", "Failed to create workspace", add_err or worktree_path)
			return
		end

		local desired_name = repo_name .. "/" .. branch_name
		local session_name = unique_session_name(cx1, desired_name)
		-- The worktree exists by now, so a session that fails must not cost the record: it is
		-- written either way, keeping the workspace switchable by name and deletable.
		local ok_session, session_or_err = pcall(function()
			return cx1.sessions:create({
				name = session_name,
				cwd = worktree_path,
			})
		end)
		local session: ManagedSession? = if ok_session then session_or_err else nil
		local bound_name = session_name
		local bound_id: number? = nil
		if session ~= nil then
			bound_name = session.name
			bound_id = session.id
		end

		local rec: WorkspaceRecord = {
			id = tern.sha256(worktree_path):sub(1, 16),
			name = branch_name,
			branch = branch_name,
			path = worktree_path,
			repo_root = repo_root,
			repo_name = repo_name,
			base_branch = base_branch,
			session_name = bound_name,
			session_id = bound_id,
			created_at = math.floor(tern.now()),
		}
		local persist_ok, persist_err = pcall(function()
			store.upsert(rec)
		end)
		if not persist_ok then
			tern.log.warn("workspace: could not store the record", worktree_path, tostring(persist_err))
			cx1:toast(
				"error",
				"Workspace created but not recorded",
				tostring(persist_err) .. " · the directory " .. worktree_path .. " exists"
			)
			return
		end
		active_workspace = rec
		tern.chrome.refresh()
		if session == nil then
			tern.log.warn("workspace: session create failed", worktree_path, tostring(session_or_err))
			cx1:toast(
				"error",
				"Workspace created, its session did not open",
				tostring(session_or_err) .. " · switch to the workspace again to retry"
			)
			return
		end
		cx1:toast("success", "Workspace created", branch_name .. " → " .. worktree_path)
		-- Last, so anything this raises cannot lose the record or the session binding.
		run_setup_commands(cx1, session.id, effective_cfg.setup_commands)
	end)
end

-- Create workspace flow:
-- 1. Resolve git repo root from `start_dir` (or focused pane cwd)
-- 2. Prompt user for workspace / branch name
-- 3. Resolve base branch & workspace location from config
-- 4. Create git worktree
-- 5. Open workspace as a new Tern session and persist metadata
-- 6. Type the configured setup commands into the new session's shell
local function start_create_flow(cx: WindowCx, start_dir: string?): ()
	if tern.runtime.os == "ios" then
		cx:toast("error", "Workspaces require desktop Tern", "Git worktrees cannot run on iOS")
		return
	end
	local cwd = if start_dir ~= nil and start_dir ~= "" then start_dir else focused_cwd(cx)
	if cwd == nil or cwd == "" then
		cx:toast("error", "No project directory", "Focus a pane inside a git repository first")
		return
	end

	git.resolve_repo_root(cwd, function(repo_root, repo_err, cx1)
		if cx1 == nil then
			return
		end
		if repo_root == nil then
			cx1:toast("error", "Not a git repository", repo_err or cwd)
			return
		end

		local repo_name = config.basename(repo_root)
		local effective_cfg = config.load_for_repo(repo_root)
		local base_hint = if effective_cfg.base_branch ~= ""
			then effective_cfg.base_branch .. " · " .. effective_cfg.base_branch_source
			else effective_cfg.base_branch_source
		cx1:prompt({
			placeholder = "Workspace / branch name for " .. repo_name .. " (from " .. base_hint .. ")",
			icon = "branch",
			action = "create",
		}):next(function(raw_name, prompt_err, cx2)
			if cx2 == nil then
				return
			end
			if prompt_err ~= nil then
				cx2:toast("error", "Workspace prompt failed", prompt_err)
				return
			end
			if raw_name == nil then
				return
			end

			local branch_name = trim(raw_name)
			local valid, val_err = config.validate_branch_name(branch_name)
			if not valid then
				cx2:toast("error", "Invalid workspace/branch name", val_err or branch_name)
				return
			end

			local worktree_path = resolve_free_worktree_dir(cx2, effective_cfg, repo_root, branch_name)
			if worktree_path == nil then
				return
			end

			git.resolve_base_branch(repo_root, effective_cfg.base_branch, function(base_branch, base_err, cx3)
				if cx3 == nil then
					return
				end
				if base_branch == nil then
					cx3:toast("error", "Could not resolve base branch", base_branch_detail(effective_cfg, base_err))
					return
				end
				create_workspace(cx3, repo_root, repo_name, effective_cfg, branch_name, base_branch, worktree_path)
			end)
		end)
	end)
end

-- Create workspace from an existing branch flow:
-- 1. Resolve git repo root from the focused pane cwd
-- 2. List the repo's local branches, newest first, with the worktree each is checked out at
-- 3. Pick one: a checked-out branch cannot get a second worktree (git refuses it), so its
--    recorded workspace is switched to, or its path reported; any other branch gets one
-- 4. The same create steps run, with the branch itself as the base
local function start_create_from_branch_flow(cx: WindowCx): ()
	if tern.runtime.os == "ios" then
		cx:toast("error", "Workspaces require desktop Tern", "Git worktrees cannot run on iOS")
		return
	end
	sync_current_session(cx)
	local cwd = focused_cwd(cx)
	if cwd == nil or cwd == "" then
		cx:toast("error", "No project directory", "Focus a pane inside a git repository first")
		return
	end

	git.resolve_repo_root(cwd, function(repo_root, repo_err, cx1)
		if cx1 == nil then
			return
		end
		if repo_root == nil then
			cx1:toast("error", "Not a git repository", repo_err or cwd)
			return
		end

		local repo_name = config.basename(repo_root)
		local effective_cfg = config.load_for_repo(repo_root)
		git.list_branches(repo_root, function(branches, list_err, cx2)
			if cx2 == nil then
				return
			end
			if branches == nil then
				cx2:toast("error", "Could not list branches", list_err or repo_root)
				return
			end
			if #branches == 0 then
				cx2:toast("info", "No branches to use", "This repository has no local branches yet")
				return
			end

			local active_branch = if active_workspace ~= nil then active_workspace.branch else nil
			local items: { PickItem } = {}
			for _, branch in branches do
				local detail: string
				if branch.checked_out_at ~= nil then
					detail = "Checked out at " .. clip(branch.checked_out_at, 72)
				elseif branch.subject ~= nil then
					detail = clip(
						if branch.when ~= nil then branch.when .. " · " .. branch.subject else branch.subject,
						100
					)
				elseif branch.when ~= nil then
					detail = branch.when
				else
					detail = "Local branch"
				end
				table.insert(items, {
					id = branch.name,
					label = branch.name,
					detail = detail,
					group = if branch.checked_out_at ~= nil then "Checked out elsewhere" else "Local branches",
					icon = "branch",
					current = (active_branch == branch.name),
				})
			end

			cx2:pick({
				placeholder = "Branch of " .. repo_name .. " to open as a workspace",
				icon = "branch",
				action = "create",
				items = items,
			}):next(function(choice, pick_err, cx3)
				if cx3 == nil or pick_err ~= nil or choice == nil then
					return
				end
				local branch_name = tostring(choice.id)
				local picked: git.Branch? = nil
				for _, branch in branches do
					if branch.name == branch_name then
						picked = branch
						break
					end
				end
				if picked == nil then
					return
				end

				if picked.checked_out_at ~= nil then
					-- The record is matched by branch, not by sha256 of git's path: git spells
					-- worktree paths physically (/private/tmp) while the record keeps the location
					-- setting's spelling (/tmp through that symlink), so a path hash misses.
					local existing_rec = store.find_by_branch(repo_root, branch_name)
					if existing_rec ~= nil then
						open_or_switch_workspace(cx3, existing_rec)
						cx3:toast("info", "Switched to existing workspace", existing_rec.name)
					else
						cx3:toast(
							"error",
							"Branch is already checked out",
							branch_name .. " is checked out at " .. picked.checked_out_at
						)
					end
					return
				end

				local worktree_path = resolve_free_worktree_dir(cx3, effective_cfg, repo_root, branch_name)
				if worktree_path == nil then
					return
				end
				create_workspace(cx3, repo_root, repo_name, effective_cfg, branch_name, branch_name, worktree_path)
			end)
		end)
	end)
end

local function finish_delete(
	cx: WindowCx,
	rec: WorkspaceRecord,
	delete_branch: boolean,
	force: boolean
): ()
	local function finalize(final_cx: WindowCx, branch_warning: string?): ()
		local matched = find_matching_session(final_cx, rec)
		store.remove(rec.id)
		if matched ~= nil then
			pcall(function()
				final_cx.sessions:close(matched.id)
			end)
		end
		sync_current_session(final_cx)
		tern.chrome.refresh()
		if branch_warning ~= nil then
			final_cx:toast("info", "Workspace & session deleted (branch kept)", branch_warning)
		else
			local detail = if delete_branch then rec.branch .. " (branch deleted)" else rec.path
			final_cx:toast("success", "Workspace deleted", detail)
		end
	end

	if not delete_branch then
		finalize(cx, nil)
		return
	end

	git.delete_branch(rec.repo_root, rec.branch, force, function(ok_branch, branch_err, cx2)
		if cx2 == nil then
			return
		end
		if ok_branch then
			finalize(cx2, nil)
		else
			finalize(cx2, branch_err or ("Could not delete branch " .. rec.branch))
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
			cx1:pick({
				placeholder = "Workspace has uncommitted changes: " .. rec.name,
				icon = "warn",
				action = "confirm",
				items = {
					{
						id = "cancel",
						label = "Cancel",
						detail = "Keep workspace and uncommitted changes",
						icon = "x",
					},
					{
						id = "force_delete",
						label = "Force delete workspace & session",
						detail = "Discard uncommitted changes at " .. rec.path,
						icon = "trash",
					},
				},
			}):next(function(choice, pick_err, cx2)
				if cx2 == nil or pick_err ~= nil or choice == nil then
					return
				end
				if choice.id == "force_delete" then
					execute_delete(cx2, rec, delete_branch, true)
				end
			end)
			return
		end

		cx1:toast("error", "Failed to delete workspace", err or rec.path)
	end)
end

local function confirm_delete_workspace(cx: WindowCx, rec: WorkspaceRecord): ()
	cx:pick({
		placeholder = "Delete workspace '" .. rec.name .. "'? (" .. rec.path .. ")",
		icon = "trash",
		action = "confirm",
		items = {
			{
				id = "cancel",
				label = "Cancel",
				detail = "Keep workspace and session",
				icon = "x",
			},
			{
				id = "delete_keep_branch",
				label = "Delete workspace & session (keep branch)",
				detail = "Removes worktree and closes session '" .. rec.session_name .. "'",
				icon = "trash",
			},
			{
				id = "delete_with_branch",
				label = "Delete workspace, session & branch",
				detail = "Removes worktree, closes session, and deletes branch '" .. rec.branch .. "'",
				icon = "trash",
			},
		},
	}):next(function(choice, err, cx1)
		if cx1 == nil or err ~= nil or choice == nil then
			return
		end
		if choice.id == "delete_keep_branch" then
			execute_delete(cx1, rec, false, false)
		elseif choice.id == "delete_with_branch" then
			execute_delete(cx1, rec, true, false)
		end
	end)
end

local function start_delete_flow(cx: WindowCx, target_id: string?): ()
	sync_current_session(cx)

	if target_id ~= nil then
		local rec = store.get(target_id)
		if rec == nil then
			cx:toast("error", "Workspace not found", target_id)
			return
		end
		confirm_delete_workspace(cx, rec)
		return
	end

	if active_workspace ~= nil then
		confirm_delete_workspace(cx, active_workspace)
		return
	end

	local all = store.list()
	if #all == 0 then
		cx:toast("info", "No workspaces to delete")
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

	cx:pick({
		placeholder = "Select workspace to delete",
		icon = "trash",
		action = "delete",
		items = items,
	}):next(function(choice, err, cx1)
		if cx1 == nil or err ~= nil or choice == nil then
			return
		end
		local rec = store.get(tostring(choice.id))
		if rec ~= nil then
			confirm_delete_workspace(cx1, rec)
		end
	end)
end

local function start_switch_flow(cx: WindowCx): ()
	sync_current_session(cx)
	local all = store.list()
	if #all == 0 then
		cx:toast("info", "No workspaces yet", "Run 'Create workspace' to make one")
		return
	end

	local items: { PickItem } = {}
	local active_id = if active_workspace ~= nil then active_workspace.id else nil
	for _, rec in all do
		table.insert(items, {
			id = rec.id,
			label = rec.branch,
			detail = rec.path,
			group = rec.repo_name,
			icon = "tree",
			current = (rec.id == active_id),
		})
	end

	cx:pick({
		placeholder = "Switch to workspace",
		icon = "tree",
		action = "open",
		items = items,
	}):next(function(choice, err, cx1)
		if cx1 == nil or err ~= nil or choice == nil then
			return
		end
		local rec = store.get(tostring(choice.id))
		if rec ~= nil then
			open_or_switch_workspace(cx1, rec)
		end
	end)
end

--- Asks for a base branch and saves it through `save`; an empty answer means auto-detect.
local function prompt_base_branch(
	cx: WindowCx,
	scope: string,
	current: string,
	save: (branch: string, cx: WindowCx) -> ()
): ()
	cx:prompt({
		value = current,
		placeholder = "Branch to create " .. scope .. " workspaces from (leave empty to auto-detect)",
		icon = "branch",
		action = "save",
	}):next(function(val, p_err, cx1)
		if cx1 == nil or p_err ~= nil or val == nil then
			return
		end
		local next_branch = trim(val)
		if next_branch ~= "" then
			local ok_name, val_err = config.validate_branch_name(next_branch)
			if not ok_name then
				cx1:toast("error", "Invalid base branch name", val_err or next_branch)
				return
			end
		end
		save(next_branch, cx1)
	end)
end

local function describe_base(effective: config.Effective): string
	if effective.base_branch == "" then
		return "auto-detect"
	end
	return effective.base_branch .. " · " .. effective.base_branch_source
end

--- The setup commands a settings row describes, with the scope they came from (nil: the list
--- shared by every repository, which carries no source of its own).
local function describe_setup(commands: { string }, source: string?): string
	local count = #commands
	if count == 0 then
		if source == nil or source == config.SOURCE_AUTO then
			return "none"
		end
		return "none · " .. source
	end
	local label = if count == 1 then "1 command" else tostring(count) .. " commands"
	return if source == nil then label else label .. " · " .. source
end

--- One scope's setup commands: how to read them, whether it stores a list of its own, and how
--- to save or clear that list.
type SetupScope = {
	title: string,
	read: () -> { string },
	has_override: () -> boolean,
	save: (commands: { string }) -> (),
	clear: () -> (),
}

--- Edits one scope's setup commands row by row: a line can be edited, appended, removed or the
--- whole override cleared, and the picker reopens after every change so a list can be built in
--- one visit. The scope's readers re-read what was stored, so the rows show saved values.
local function edit_setup_commands(cx: WindowCx, scope: SetupScope): ()
	local commands = scope.read()
	local items: { PickItem } = {}
	for index, command in ipairs(commands) do
		table.insert(items, {
			id = "edit:" .. tostring(index),
			label = clip(command, 120),
			detail = "Edit this line",
			group = "Commands",
			icon = "sliders",
		})
	end
	if #commands < config.MAX_SETUP_COMMANDS then
		table.insert(items, {
			id = "add",
			label = "Add command",
			detail = "Append a line",
			group = "Change",
			icon = "folder-plus",
		})
	end
	if #commands > 0 then
		table.insert(items, {
			id = "remove",
			label = "Remove a command",
			group = "Change",
			icon = "trash",
		})
	end
	if scope.has_override() then
		table.insert(items, {
			id = "clear",
			label = "Clear these commands",
			detail = "Fall back to the next scope",
			group = "Change",
			icon = "x",
		})
	end
	table.insert(items, { id = "done", label = "Done", group = "Change" })

	cx:pick({
		placeholder = scope.title,
		icon = "sliders",
		action = "edit",
		items = items,
	}):next(function(choice, err, cx1)
		if cx1 == nil or err ~= nil or choice == nil then
			return
		end
		local id = choice.id

		if id == "done" then
			local count = #scope.read()
			local detail = if count == 0
				then "none"
				elseif count == 1 then "1 command"
				else tostring(count) .. " commands"
			cx1:toast("success", scope.title .. " saved", detail)
		elseif id == "add" then
			cx1:prompt({
				placeholder = "Shell line to run in the new session",
				icon = "folder-plus",
				action = "add",
			}):next(function(raw, prompt_err, cx2)
				local next_line = if raw ~= nil then trim(raw) else ""
				if cx2 == nil or prompt_err ~= nil or next_line == "" then
					return
				end
				local next_commands = table.clone(commands)
				table.insert(next_commands, next_line)
				scope.save(next_commands)
				edit_setup_commands(cx2, scope)
			end)
		elseif id == "remove" then
			local removals: { PickItem } = {
				{ id = "cancel", label = "Cancel", detail = "Change nothing", icon = "x" },
			}
			for index, command in ipairs(commands) do
				table.insert(removals, {
					id = tostring(index),
					label = clip(command, 120),
					detail = "Remove this line",
					icon = "trash",
				})
			end
			cx1:pick({
				placeholder = scope.title .. " · remove",
				icon = "trash",
				action = "remove",
				items = removals,
			}):next(function(picked, pick_err, cx2)
				if cx2 == nil or pick_err ~= nil or picked == nil then
					return
				end
				local index = tonumber(picked.id)
				local command = if index ~= nil then commands[index] else nil
				if command == nil then
					edit_setup_commands(cx2, scope)
					return
				end
				local next_commands = table.clone(commands)
				table.remove(next_commands, index)
				scope.save(next_commands)
				edit_setup_commands(cx2, scope)
			end)
		elseif id == "clear" then
			scope.clear()
			edit_setup_commands(cx1, scope)
		else
			local index = tonumber(string.match(id, "^edit:(%d+)$"))
			local command = if index ~= nil then commands[index] else nil
			if command == nil then
				return
			end
			cx1:prompt({
				value = command,
				placeholder = "Shell line to run in the new session",
				icon = "sliders",
				action = "save",
			}):next(function(raw, prompt_err, cx2)
				local next_line = if raw ~= nil then trim(raw) else ""
				if cx2 == nil or prompt_err ~= nil or next_line == "" then
					return
				end
				local next_commands = table.clone(commands)
				next_commands[index] = next_line
				scope.save(next_commands)
				edit_setup_commands(cx2, scope)
			end)
		end
	end)
end

--- The settings picker: this repository's base branch and setup commands (when the focused
--- pane is in one), the base branch and setup commands shared by every repository, and the
--- workspace location.
local function start_configure_flow(cx: WindowCx): ()
	local cwd = focused_cwd(cx)

	local function present(repo_root: string?, cx1: WindowCx): ()
		local effective = config.load_for_repo(repo_root)
		local repo_label = if repo_root ~= nil then config.basename(repo_root) else ""
		local global = config.load_global()
		local items: { PickItem } = {}

		if repo_root ~= nil then
			table.insert(items, {
				id = "repo_branch",
				label = "Base branch for this repo",
				detail = repo_label .. " → " .. describe_base(effective),
				group = "This repository",
				icon = "branch",
			})
			table.insert(items, {
				id = "repo_setup",
				label = "Setup commands for this repo",
				detail = describe_setup(effective.setup_commands, effective.setup_commands_source),
				group = "This repository",
				icon = "sliders",
			})
			if config.repo_base_branch_override(repo_root) then
				table.insert(items, {
					id = "repo_branch_clear",
					label = "Clear this repo's base branch",
					detail = "Fall back to the setting for all repos",
					group = "This repository",
					icon = "x",
				})
			end
		end

		table.insert(items, {
			id = "global_branch",
			label = "Base branch for all repos",
			detail = if global.base_branch ~= "" then global.base_branch else "auto-detect",
			group = "Every repository",
			icon = "branch",
		})
		table.insert(items, {
			id = "global_setup",
			label = "Setup commands for all repos",
			detail = describe_setup(global.setup_commands, nil),
			group = "Every repository",
			icon = "sliders",
		})
		table.insert(items, {
			id = "location",
			label = "Workspace location",
			detail = effective.location .. " · " .. effective.location_source,
			group = "Every repository",
			icon = "folder",
		})
		table.insert(items, {
			id = "reset",
			label = "Reset workspace settings",
			detail = "Forget every base branch, setup command list and the workspace location",
			group = "Every repository",
			icon = "revert",
		})

		cx1:pick({
			placeholder = if repo_root ~= nil
				then "Workspace settings · " .. repo_label
				else "Workspace settings",
			icon = "sliders",
			action = "edit",
			items = items,
		}):next(function(choice, err, cx2)
			if cx2 == nil or err ~= nil or choice == nil then
				return
			end
			local root = repo_root

			if choice.id == "repo_branch" and root ~= nil then
				prompt_base_branch(cx2, "this repo's", effective.base_branch, function(branch, cx3)
					config.set_repo_base_branch(root, branch)
					cx3:toast(
						"success",
						"Base branch for " .. repo_label .. " updated",
						if branch ~= "" then branch else "auto-detect"
					)
				end)
			elseif choice.id == "repo_branch_clear" and root ~= nil then
				config.clear_repo_base_branch(root)
				cx2:toast("success", "Base branch for " .. repo_label .. " cleared")
			elseif choice.id == "repo_setup" and root ~= nil then
				edit_setup_commands(cx2, {
					title = "Setup commands for " .. repo_label,
					read = function()
						return config.load_for_repo(root).setup_commands
					end,
					has_override = function()
						return config.repo_setup_commands_override(root)
					end,
					save = function(commands)
						config.set_repo_setup_commands(root, commands)
					end,
					clear = function()
						config.clear_repo_setup_commands(root)
					end,
				})
			elseif choice.id == "global_branch" then
				prompt_base_branch(cx2, "every repo's", global.base_branch, function(branch, cx3)
					config.set_global_base_branch(branch)
					cx3:toast(
						"success",
						"Base branch for all repos updated",
						if branch ~= "" then branch else "auto-detect"
					)
				end)
			elseif choice.id == "global_setup" then
				edit_setup_commands(cx2, {
					title = "Setup commands for every repo",
					read = function()
						return config.load_global().setup_commands
					end,
					has_override = function()
						return #config.load_global().setup_commands > 0
					end,
					save = function(commands)
						config.set_global_setup_commands(commands)
					end,
					clear = function()
						config.set_global_setup_commands({})
					end,
				})
			elseif choice.id == "location" then
				cx2:prompt({
					value = effective.location,
					placeholder = "Workspace directory (e.g. ~/workspaces or ../.worktrees)",
					icon = "folder",
					action = "save",
				}):next(function(val, p_err, cx3)
					if cx3 == nil or p_err ~= nil or val == nil then
						return
					end
					local next_loc = trim(val)
					if next_loc == "" then
						next_loc = config.DEFAULTS.location
					end
					config.set_global_location(next_loc)
					cx3:toast("success", "Workspace location updated", next_loc)
				end)
			elseif choice.id == "reset" then
				config.reset_all()
				cx2:toast("success", "Workspace settings reset", "Location: " .. config.DEFAULTS.location)
			end
		end)
	end

	if cwd == nil or cwd == "" then
		present(nil, cx)
		return
	end
	git.resolve_repo_root(cwd, function(repo_root, _repo_err, cx1)
		if cx1 == nil then
			return
		end
		present(repo_root, cx1)
	end)
end

-- Commands
tern.command({
	id = "create",
	title = "Create workspace",
	icon = "folder-plus",
	keys = { "ctrl+alt+shift+w" },
	run = function(cx)
		start_create_flow(cx, nil)
	end,
})

tern.command({
	id = "create_from_branch",
	title = "Create workspace from branch",
	icon = "branch",
	run = function(cx)
		start_create_from_branch_flow(cx)
	end,
})

tern.command({
	id = "delete",
	title = "Delete workspace",
	icon = "trash",
	available = function(_cx)
		return active_workspace ~= nil or store.count() > 0
	end,
	run = function(cx)
		start_delete_flow(cx, nil)
	end,
})

tern.command({
	id = "switch",
	title = "Switch workspace",
	icon = "tree",
	available = function(_cx)
		return store.count() > 0
	end,
	run = function(cx)
		start_switch_flow(cx)
	end,
})

tern.command({
	id = "configure",
	title = "Configure workspace settings",
	icon = "sliders",
	run = function(cx)
		start_configure_flow(cx)
	end,
})

-- Files pane header button
tern.files.button({
	id = "create",
	title = "Create workspace from project",
	icon = "folder-plus",
	run = function(files, cx)
		start_create_flow(cx, files.root)
	end,
})

-- Status bar segments (Plugin segments widget)
tern.chrome.status(function(pane)
	local ws = resolve_active_for_pane(pane)
	local segments: { StatusSegment } = {
		{
			text = "Workspace",
			icon = "folder-plus",
			tone = "accent",
			command = "plugin.workspace.create",
		},
	}
	if creating_branch ~= nil then
		table.insert(segments, {
			text = "Creating " .. clip(creating_branch, 32),
			icon = "branch",
			tone = "accent",
		})
	end
	if ws ~= nil then
		table.insert(segments, {
			text = ws.name,
			icon = "tree",
			tone = "muted",
			command = "plugin.workspace.switch",
		})
		table.insert(segments, {
			text = "Delete",
			icon = "trash",
			tone = "error",
			command = "plugin.workspace.delete",
		})
	end
	return segments
end)

-- Widget bar widget + hover card with per-workspace Open/Delete actions
tern.chrome.widget(WIDGET_ID, {
	name = "Workspaces",
	description = "Create, switch, and delete git worktree workspaces",
	icon = "tree",
	styles = { "text" },
	render = function(pane)
		local ws = resolve_active_for_pane(pane)
		local all = store.list()

		local card: { WidgetCardRow } = {
			{
				id = "_actions",
				label = "Workspaces",
				text = tostring(#all) .. (if #all == 1 then " workspace" else " workspaces"),
				actions = {
					{ id = "create", label = "+ New" },
					{ id = "configure", label = "Settings" },
				},
			},
		}

		local limit = math.min(#all, MAX_CARD_WORKSPACES)
		for i = 1, limit do
			local rec = all[i]
			local is_current = ws ~= nil and ws.id == rec.id
			local actions: { WidgetCardButton } = {}
			if not is_current then
				table.insert(actions, { id = "switch", label = "Open" })
			end
			table.insert(actions, { id = "delete", label = "Delete" })
			table.insert(card, {
				id = rec.id,
				label = clip(rec.repo_name, 48),
				text = clip(rec.branch .. (if is_current then " (current)" else ""), 180),
				tone = if is_current then "accent" else nil,
				actions = actions,
			})
		end

		local text: string
		if creating_branch ~= nil then
			text = "Creating " .. clip(creating_branch, 24) .. "…"
		elseif ws ~= nil then
			text = ws.name
		elseif #all > 0 then
			text = "Workspaces (" .. tostring(#all) .. ")"
		else
			text = "+ Workspace"
		end

		return {
			text = text,
			icon = if creating_branch ~= nil then "branch" elseif ws ~= nil then "tree" else "folder-plus",
			tone = if creating_branch ~= nil or ws ~= nil then "accent" else nil,
			title = "Click to create a workspace; hover to manage workspaces",
			command = "plugin.workspace.create",
			card = card,
		}
	end,
})

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx)
	if ev.widget ~= WIDGET_ID then
		return false
	end
	if ev.act == "create" then
		start_create_flow(cx, nil)
		return true
	elseif ev.act == "configure" then
		start_configure_flow(cx)
		return true
	elseif ev.act == "switch" then
		local rec = store.get(ev.row)
		if rec ~= nil then
			open_or_switch_workspace(cx, rec)
		end
		return true
	elseif ev.act == "delete" then
		start_delete_flow(cx, ev.row)
		return true
	end
	return false
end)

-- Session lifecycle listeners
tern.on("window_start", function(cx: WindowCx)
	store.reload()
	sync_current_session(cx)
	tern.chrome.refresh()
end)

tern.on("focus", function(_ev: FocusEvent, cx: WindowCx)
	sync_current_session(cx)
end)

tern.on("tab_created", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
end)

tern.on("tab_closed", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
end)

tern.on("pane_created", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
end)

tern.on("pane_closed", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
end)

tern.on("cwd", function(_ev: CwdEvent, cx: WindowCx)
	sync_current_session(cx)
end)

tern.on("session_ended", function(ev: SessionEndedEvent, cx: WindowCx)
	store.clear_session(ev.session)
	sync_current_session(cx)
	tern.chrome.refresh()
end)
