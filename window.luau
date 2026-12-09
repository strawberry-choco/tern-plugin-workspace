--!strict

local config = require("./lib/config")
local git = require("./lib/git")
local store = require("./lib/store")
local sidebar = require("./lib/sidebar")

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

--- Opens a terminal tab of the workspace's session and types the setup commands into it,
--- so they run where the user can watch, interrupt and re-run them: a command that fails
--- leaves the workspace, its session and its record in place. The session's first tab is
--- not a reliable target: it follows the user's new-tab preference, which can open an
--- agent chat or a block chooser there instead of a shell. The list becomes one line,
--- which the shell parses whole before running any of it, so a command that reads stdin
--- cannot swallow the ones after it.
local function run_setup_commands(cx: WindowCx, worktree_path: string, commands: { string }): ()
	if #commands == 0 then
		return
	end
	-- The caller's sessions:create switched to the workspace's session, and new_tab opens a
	-- tab in the current one, so the terminal joins that session. No launch block is named,
	-- so the pane runs a shell whatever the new-tab preference says.
	local pane = cx.layout:new_tab({ cwd = worktree_path })
	if pane == nil then
		cx:toast("error", "Setup commands not run", "Could not open a terminal tab in the new session")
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
		run_setup_commands(cx1, worktree_path, effective_cfg.setup_commands)
	end)
end

-- Create workspace flow:
-- 1. Resolve git repo root from `start_dir` (or focused pane cwd)
-- 2. Prompt user for workspace / branch name
-- 3. Resolve base branch & workspace location from config
-- 4. Create git worktree
-- 5. Open workspace as a new Tern session and persist metadata
-- 6. Open a terminal tab in the new session and type the configured setup commands into it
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

-- Sessions sidebar: a `tern.canvas` pane this window owns and feeds from window
-- Lua. It groups every session by repository, shows a status dot per session —
-- an unseen turn finish (green, red when it failed) over waiting for input
-- (amber) and working (blue) — and switches sessions on a click. The canvas
-- lives in a tab, so `follow_sidebar` opens one in whatever tab the window
-- shows; `lib/sidebar` builds the view itself, pure, and workspace.css sets
-- the dot colors over the view root's class.

local SIDEBAR_TITLE = "Sessions"
local SIDEBAR_ABOUT =
	"Sessions grouped by repository, one status dot per session for its agent tabs. Click a session to switch to it."
local SIDEBAR_DEFAULT_RATIO = 0.22
local SIDEBAR_REFRESH_MS = 60
--- A pane fresh from `cx.canvas:open` is not yet addressable by `cx.canvas:set`
--- (it answers "pane is not a canvas" until the pane registers). The first
--- refresh after that window feeds it; until then it shows the view `open` drew.
local SIDEBAR_SETTLE_MS = 500

-- Canvas panes this window feeds. Canvases persist reloads and restarts while
-- window state does not, so `discover_sidebar` refills this on every cycle.
local sidebar_panes: { [number]: boolean } = {}
-- True while the sidebar should open in whatever tab the window shows.
local sidebar_follow = false
-- The share of its split the sidebar last had, so a re-open keeps the width.
local sidebar_ratio: number? = nil
-- cwd -> repository root once git answered; false is a settled "no repository".
local sidebar_repo: { [string]: (string | false)? } = {}
local sidebar_repo_pending: { [string]: boolean } = {}
-- When each pane's canvas opened, to skip the first `set` on a fresh pane.
local sidebar_opened_at: { [number]: number } = {}
local sidebar_refresh_due = false
-- The groups the last view drew, in draw order: a canvas action names a group
-- head by its key, and this maps it back to the repository the user acted on.
local sidebar_groups: { sidebar.GroupInfo } = {}

local refresh_sidebar: (cx: WindowCx) -> ()
local discover_sidebar: (cx: WindowCx) -> ()

--- The repository a directory belongs to, for grouping: a recorded workspace
--- answers from the store, a directory git already answered comes from the
--- cache, and an unknown one starts `git rev-parse`, the sidebar re-rendering
--- when it lands. nil keeps the session ungrouped until then.
local function resolve_sidebar_repo(cwd: string): string?
	local cached = sidebar_repo[cwd]
	if cached ~= nil then
		if cached == false then
			return nil
		end
		return cached
	end
	local rec = store.find_by_cwd(cwd)
	if rec ~= nil then
		sidebar_repo[cwd] = rec.repo_root
		return rec.repo_root
	end
	if sidebar_repo_pending[cwd] then
		return nil
	end
	sidebar_repo_pending[cwd] = true
	git.resolve_repo_root(cwd, function(repo_root: string?, _repo_err: string?, cx1: WindowCx?)
		sidebar_repo_pending[cwd] = nil
		sidebar_repo[cwd] = if repo_root ~= nil then repo_root else false
		if cx1 ~= nil then
			refresh_sidebar(cx1)
		end
	end)
	return nil
end

-- Agent turns that ended while the user was in another session, one kv key per
-- agent pane: `unseen:<pane>` = "done" | "failed". omp-status's scheme: the
-- marks survive reloads, every window half shares them, and a write touches
-- one key, so two windows never clobber each other's marks. A pane this window
-- never sees close (a restart that reids panes) can leave a stale key behind;
-- it is inert.
local UNSEEN_PREFIX = "unseen:"

local function get_unseen(pane: number): ("done" | "failed")?
	local ok, value = pcall(function()
		return tern.kv.get(UNSEEN_PREFIX .. tostring(pane))
	end)
	if ok and (value == "done" or value == "failed") then
		return value
	end
	return nil
end

local function set_unseen(pane: number, result: string?): ()
	pcall(function()
		tern.kv.set(UNSEEN_PREFIX .. tostring(pane), result)
	end)
end

--- The session a pane's tab belongs to; nil for a parked pane, or one this
--- window does not know.
local function session_of_pane(cx: WindowCx, pane: number): number?
	local ok_t, tab = pcall(function()
		return cx.session:tab_of(pane)
	end)
	if not ok_t or tab == nil then
		return nil
	end
	local ok_tabs, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not ok_tabs or type(tabs) ~= "table" then
		return nil
	end
	for _, t in tabs do
		if t.id == tab then
			return t.session
		end
	end
	return nil
end

--- Retires the unseen-finish marks of the session the window is showing: the
--- user is looking at it, so its green and red dots stop being news. Runs on
--- every refresh cycle — sidebar open or not — so visiting a session always
--- counts.
local function sweep_unseen(cx: WindowCx): ()
	local ok, cur = pcall(function()
		return cx.sessions:current()
	end)
	if not ok or cur == nil then
		return
	end
	local ok_p, raw_panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok_p or type(raw_panes) ~= "table" then
		return
	end
	local ok_t, raw_tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not ok_t or type(raw_tabs) ~= "table" then
		return
	end
	local tab_session: { [number]: number } = {}
	for _, tab in raw_tabs do
		tab_session[tab.id] = tab.session
	end
	for _, pane in raw_panes do
		local tab = pane.tab
		if tab ~= nil and tab_session[tab] == cur.id and get_unseen(pane.pane) ~= nil then
			set_unseen(pane.pane, nil)
		end
	end
end

--- Every session as the sidebar draws it: its repository root, the states of
--- its agent tabs, and how their turns ended unseen — the sidebar's status
--- dot. A parked pane has no tab, so a parked agent joins no session until it
--- is dealt back into one. A cwd that does not exist locally (a remote
-- session's path) is never handed to git.
local function collect_sidebar(cx: WindowCx): { sidebar.SessionInput }
	local ok_s, raw_sessions = pcall(function()
		return cx.session:sessions()
	end)
	local sessions: { SessionInfo } = if ok_s and type(raw_sessions) == "table" then raw_sessions else {}
	local ok_t, raw_tabs = pcall(function()
		return cx.session:tabs()
	end)
	local tabs: { TabInfo } = if ok_t and type(raw_tabs) == "table" then raw_tabs else {}
	local ok_p, raw_panes = pcall(function()
		return cx.session:panes()
	end)
	local panes: { PaneInfo } = if ok_p and type(raw_panes) == "table" then raw_panes else {}

	local tab_session: { [number]: number } = {}
	local tab_cwd: { [number]: string } = {}
	for _, tab in tabs do
		tab_session[tab.id] = tab.session
		if tab.cwd ~= nil and tab.cwd ~= "" then
			tab_cwd[tab.id] = tab.cwd
		end
	end

	local pane_session: { [number]: number } = {}
	local pane_cwd: { [number]: string } = {}
	for _, pane in panes do
		local tab = pane.tab
		if tab ~= nil then
			local session = tab_session[tab]
			if session ~= nil then
				pane_session[pane.pane] = session
				if pane.cwd ~= nil and pane.cwd ~= "" and pane_cwd[session] == nil then
					pane_cwd[session] = pane.cwd
				end
			end
		end
	end

	local agent_states: { [number]: { sidebar.AgentState } } = {}
	local ok_a, raw_agents = pcall(function()
		return cx.agents:list()
	end)
	if ok_a and type(raw_agents) == "table" then
		for _, agent in raw_agents do
			local session = pane_session[agent.pane]
			if session ~= nil then
				local states = agent_states[session]
				if states == nil then
					states = {}
					agent_states[session] = states
				end
				table.insert(states, agent.state)
			end
		end
	end

	-- Unseen turn finishes, merged per session with green over red: a pane
	-- whose turn ended "done" beats one whose ended "failed".
	local unseen_by_session: { [number]: ("done" | "failed") } = {}
	for _, pane in panes do
		if pane.kind == "agent" then
			local pane_session_id = pane_session[pane.pane]
			local result = if pane_session_id ~= nil then get_unseen(pane.pane) else nil
			if result ~= nil and unseen_by_session[pane_session_id] ~= "done" then
				unseen_by_session[pane_session_id] = result
			end
		end
	end

	local out: { sidebar.SessionInput } = {}
	for _, session in sessions do
		local rep: string? = nil
		for _, tab_id in session.tabs do
			local cwd = tab_cwd[tab_id]
			if cwd ~= nil then
				rep = cwd
				break
			end
		end
		if rep == nil then
			rep = pane_cwd[session.id]
		end
		local repo_root: string? = nil
		if rep ~= nil and tern.fs.exists(rep) then
			repo_root = resolve_sidebar_repo(rep)
		end
		table.insert(out, {
			id = session.id,
			name = session.name,
			current = session.current,
			locked = session.locked,
			repo_root = repo_root,
			agents = agent_states[session.id] or {},
			unseen = unseen_by_session[session.id],
			workspace = store.find_by_session(session.id, session.name) ~= nil,
		})
	end
	return out
end

-- Group order and folds live in the plugin's key/value store, so the order is
-- the same in every window and a fold survives reloads. A fold is one key per
-- repository — `fold:<root>` = true while folded — so two windows toggling
-- different groups never overwrite each other; the order is one list, written
-- whole whenever a group moves.
local GROUP_ORDER_KEY = "group_order"
local FOLD_PREFIX = "fold:"
local FOLD_UNKNOWN = FOLD_PREFIX .. "no-repository"

local function fold_key(root: string): string
	if root == "" then
		return FOLD_UNKNOWN
	end
	return FOLD_PREFIX .. root
end

local function group_folded(root: string): boolean
	local ok, value = pcall(function()
		return tern.kv.get(fold_key(root))
	end)
	return ok and value == true
end

local function stored_group_order(): { string }
	local ok, value = pcall(function()
		return tern.kv.get(GROUP_ORDER_KEY)
	end)
	if not ok or type(value) ~= "table" then
		return {}
	end
	local order: { string } = {}
	for _, root in value do
		if type(root) == "string" and root ~= "" then
			table.insert(order, root)
		end
	end
	return order
end

local function write_group_order(order: { string }): ()
	pcall(function()
		tern.kv.set(GROUP_ORDER_KEY, order)
	end)
end

--- The view state for one build: the stored order, and whether each group the
--- sessions need is folded.
local function sidebar_state(sessions: { sidebar.SessionInput }): sidebar.SidebarState
	local folds: { [string]: boolean } = {}
	local seen: { [string]: boolean } = {}
	for _, session in sessions do
		local root = if session.repo_root ~= nil then session.repo_root else ""
		if not seen[root] then
			seen[root] = true
			folds[root] = group_folded(root)
		end
	end
	return { order = stored_group_order(), folds = folds }
end

--- Builds the view and keeps the group list a fold or reorder action needs.
local function build_sidebar_view(sessions: { sidebar.SessionInput }): Node
	local view, groups = sidebar.build(sessions, sidebar_state(sessions))
	sidebar_groups = groups
	return view
end

--- The repository root a canvas action's node names, or nil when the node is
--- not one of the groups the last build drew.
local function action_group_root(node: string): string?
	local padded = "." .. node .. "."
	for _, group in sidebar_groups do
		-- A fold lands on the head (its own key); a swipe lands on the 6-dot
		-- handle (`grp-<key>`) that lifts.
		if string.find(padded, "." .. group.key .. ".", 1, true) ~= nil
			or string.find(padded, ".grp-" .. group.key .. ".", 1, true) ~= nil
		then
			return group.root
		end
	end
	return nil
end

--- Folds or unfolds one group, stored for every window and reload.
local function toggle_group(root: string, cx: WindowCx): ()
	local folded = group_folded(root)
	pcall(function()
		tern.kv.set(fold_key(root), if folded then nil else true)
	end)
	refresh_sidebar(cx)
end

--- Moves one group a place up or down in the drawn order and stores the result.
--- The canvas reports only where a dragged child landed, never which child
--- moved, so a reorder is a one-place move from the node the user swiped.
local function move_group(root: string, delta: number, cx: WindowCx): ()
	if root == "" then
		return
	end
	local order: { string } = {}
	for _, group in sidebar_groups do
		if group.root ~= "" then
			table.insert(order, group.root)
		end
	end
	local from = table.find(order, root)
	if from == nil then
		return
	end
	local to = from + delta
	if to < 1 or to > #order then
		return
	end
	order[from], order[to] = order[to], order[from]
	write_group_order(order)
	refresh_sidebar(cx)
end

--- The share of its parent split a pane takes: `ratio` as the first child,
--- `1 - ratio` as the second. A pane deeper in the tree reports its own split,
--- which is the share a re-open reproduces.
local function pane_share(node: TabTree, pane: number): number?
	local first = node[1]
	if first == nil then
		return nil
	end
	local ratio = if node.ratio ~= nil then node.ratio else 0.5
	if first.pane == pane then
		return ratio
	end
	local second = node[2]
	if second ~= nil and second.pane == pane then
		return 1 - ratio
	end
	local nested = pane_share(first, pane)
	if nested ~= nil then
		return nested
	end
	if second ~= nil then
		return pane_share(second, pane)
	end
	return nil
end

--- Reads the width the user left the sidebar at, so a re-open keeps it: the
--- share of a canvas in the tab the window shows (the one the user just
--- resized), else of any canvas this window feeds.
local function remember_sidebar_ratio(cx: WindowCx): ()
	local focused_tab: number? = nil
	local ok_f, focused = pcall(function()
		return cx.session:focused()
	end)
	if ok_f and focused ~= nil then
		local ok_ft, tab_of_focused = pcall(function()
			return cx.session:tab_of(focused)
		end)
		if ok_ft then
			focused_tab = tab_of_focused
		end
	end
	local share_current: number? = nil
	local share_any: number? = nil
	for pane in pairs(sidebar_panes) do
		local ok_t, tab = pcall(function()
			return cx.session:tab_of(pane)
		end)
		if ok_t and tab ~= nil then
			local ok_l, layout = pcall(function()
				return cx.session:layout(tab)
			end)
			if ok_l and layout ~= nil then
				local share = pane_share(layout.root, pane)
				if share ~= nil and share > 0 and share < 1 then
					share_any = share
					if tab == focused_tab then
						share_current = share
					end
				end
			end
		end
	end
	local best = if share_current ~= nil then share_current else share_any
	if best ~= nil then
		sidebar_ratio = best
	end
end

--- Rebuilds the sidebar view and feeds it to every canvas this window owns.
function refresh_sidebar(cx: WindowCx): ()
	local view = build_sidebar_view(collect_sidebar(cx))
	local now = tern.now()
	for pane in pairs(sidebar_panes) do
		if now - (sidebar_opened_at[pane] or 0) < SIDEBAR_SETTLE_MS then
			continue
		end
		local ok, err = pcall(function()
			cx.canvas:set(pane, { view = view })
		end)
		if not ok then
			-- A canvas that stopped taking updates (its pane closed mid-render) is
			-- not something the user can act on; drop it and keep feeding the rest.
			sidebar_panes[pane] = nil
			sidebar_opened_at[pane] = nil
			tern.log.warn("workspace: sidebar update failed", pane, tostring(err))
		end
	end
	remember_sidebar_ratio(cx)
end

--- Opens the sidebar as a right split of the focused pane, at the width it last
--- had or a default, and adopts the new canvas pane. `announce` toasts a
--- failure; the follow-in only logs it and stops following.
local function open_sidebar(cx: WindowCx, announce: boolean): ()
	local view = build_sidebar_view(collect_sidebar(cx))
	local ratio = sidebar_ratio
	if ratio == nil or ratio <= 0 or ratio >= 1 then
		ratio = SIDEBAR_DEFAULT_RATIO
	end
	local ok, pane, open_err = pcall(function()
		return cx.canvas:open({
			title = SIDEBAR_TITLE,
			view = view,
			about = SIDEBAR_ABOUT,
			dir = "right",
			ratio = ratio,
			focus = false,
		})
	end)
	if not ok or pane == nil then
		sidebar_follow = false
		local reason = if open_err ~= nil then tostring(open_err) else "canvas unavailable"
		if announce then
			cx:toast("error", "Could not open the sessions sidebar", reason)
		else
			tern.log.warn("workspace: sidebar open failed", reason)
		end
		return
	end
	sidebar_panes[pane] = true
	sidebar_opened_at[pane] = tern.now()
	sidebar_follow = true
	-- The view `open` drew came from whatever the collect knew then, and the
	-- first refresh inside the settle window is skipped; one refresh after it
	-- lands the answers that arrived meanwhile (repository roots, agents).
	tern.timer(SIDEBAR_SETTLE_MS, function(cx1: WindowCx?)
		if cx1 ~= nil and next(sidebar_panes) ~= nil then
			refresh_sidebar(cx1)
		end
	end)
end

--- Closes every sidebar canvas this window feeds, remembering the width first.
local function close_sidebar(cx: WindowCx): ()
	remember_sidebar_ratio(cx)
	for pane in pairs(sidebar_panes) do
		local ok, err = pcall(function()
			cx.layout:close(pane)
		end)
		if not ok then
			tern.log.warn("workspace: sidebar close failed", pane, tostring(err))
		end
	end
	sidebar_panes = {}
	sidebar_opened_at = {}
	sidebar_follow = false
end

--- Whether one of this window's canvases sits in `tab_id`.
local function sidebar_in_tab(cx: WindowCx, tab_id: number): boolean
	for pane in pairs(sidebar_panes) do
		local ok, tab = pcall(function()
			return cx.session:tab_of(pane)
		end)
		if ok and tab == tab_id then
			return true
		end
	end
	return false
end

--- Keeps a sidebar in whatever tab the window shows: when none of the fed
--- canvases lives in the focused pane's tab, one opens there, so the sidebar
--- follows tab switches instead of hiding with the tab it opened in. A parked
--- pane names no tab, so focus there is left alone.
local function follow_sidebar(cx: WindowCx): ()
	if not sidebar_follow then
		return
	end
	local ok_f, focused = pcall(function()
		return cx.session:focused()
	end)
	if not ok_f or focused == nil then
		return
	end
	local ok_t, tab = pcall(function()
		return cx.session:tab_of(focused)
	end)
	if not ok_t or tab == nil then
		return
	end
	if not sidebar_in_tab(cx, tab) then
		open_sidebar(cx, false)
	end
end

--- Coalesces the burst of events a session switch or an agent turn makes into
--- one sidebar re-render, a frame later.
local function schedule_sidebar_refresh(): ()
	if sidebar_refresh_due then
		return
	end
	sidebar_refresh_due = true
	tern.timer(SIDEBAR_REFRESH_MS, function(cx: WindowCx?)
		sidebar_refresh_due = false
		if cx == nil then
			return
		end
		sweep_unseen(cx)
		discover_sidebar(cx)
		follow_sidebar(cx)
		if next(sidebar_panes) ~= nil then
			refresh_sidebar(cx)
		end
	end)
end

--- Merges canvases this plugin owns into the tracked set. Canvases persist
--- reloads and daemon restarts, but a fresh window's replicas can arrive after
--- `window_start`, so this runs on every refresh cycle, not only at startup.
function discover_sidebar(cx: WindowCx): ()
	local ok, canvases = pcall(function()
		return cx.canvas:list()
	end)
	if not ok or type(canvases) ~= "table" then
		tern.log.warn("workspace: canvas list failed", tostring(canvases))
		return
	end
	local found = false
	for _, canvas in canvases do
		if canvas.owner == tern.plugin.id then
			sidebar_panes[canvas.pane] = true
			found = true
		end
	end
	if found then
		sidebar_follow = true
	end
end

--- Feeds whatever the window starts with: adopted canvases above, and a first
--- render so a persisted canvas shows current state instead of its last frame.
local function adopt_sidebar(cx: WindowCx): ()
	discover_sidebar(cx)
	if next(sidebar_panes) ~= nil then
		refresh_sidebar(cx)
	end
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

tern.command({
	id = "sidebar",
	title = "Toggle sessions sidebar",
	icon = "sidebar",
	run = function(cx)
		sync_current_session(cx)
		discover_sidebar(cx)
		if next(sidebar_panes) ~= nil then
			close_sidebar(cx)
		else
			open_sidebar(cx, true)
		end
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

-- Sidebar actions: a group head's key names the group a fold applies to, the
-- 6-dot handle's key the group a swipe moves, and a row's key names the
-- session to switch to. The event carries its canvas's owner, so an action is
-- handled even before a refresh cycle has re-adopted the canvases after a
-- reload or restart.
tern.on("canvas_action", function(ev: CanvasAction, cx: WindowCx): boolean
	if ev.owner ~= tern.plugin.id then
		return false
	end
	if ev.act == "fold" or ev.act == "order-up" or ev.act == "order-down" then
		if not sidebar_panes[ev.pane] then
			sidebar_panes[ev.pane] = true
			sidebar_follow = true
		end
		local root = action_group_root(ev.node)
		if root == nil then
			return true
		end
		if ev.act == "fold" then
			toggle_group(root, cx)
		else
			move_group(root, if ev.act == "order-up" then -1 else 1, cx)
		end
		return true
	end
	if ev.act ~= "switch" then
		return false
	end
	if not sidebar_panes[ev.pane] then
		sidebar_panes[ev.pane] = true
		sidebar_follow = true
	end
	local session_id = tonumber(string.match(ev.node, "sess%-(%d+)"))
	local ok, raw_sessions = pcall(function()
		return cx.session:sessions()
	end)
	local target: SessionInfo? = nil
	if ok and type(raw_sessions) == "table" then
		for _, session in raw_sessions do
			if (session_id ~= nil and session.id == session_id)
				or (session_id == nil and session.name == ev.text)
			then
				target = session
				break
			end
		end
	end
	if target == nil then
		-- Our row, gone between renders: consume the click rather than toasting
		-- that nothing handles it.
		tern.log.warn("workspace: sidebar click matched no session", ev.node, tostring(ev.text))
		return true
	end
	local ok_switch, switch_err = pcall(function()
		cx.sessions:switch(target.id)
	end)
	if not ok_switch then
		cx:toast("error", "Could not switch session", tostring(switch_err))
		return true
	end
	sync_current_session(cx)
	discover_sidebar(cx)
	follow_sidebar(cx)
	if next(sidebar_panes) ~= nil then
		refresh_sidebar(cx)
	end
	return true
end)

-- Session lifecycle listeners
tern.on("window_start", function(cx: WindowCx)
	store.reload()
	sync_current_session(cx)
	adopt_sidebar(cx)
	tern.chrome.refresh()
end)

tern.on("focus", function(_ev: FocusEvent, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("tab_created", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("tab_closed", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("pane_created", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("pane_closed", function(ev: PaneEvent, cx: WindowCx)
	set_unseen(ev.pane, nil)
	if sidebar_panes[ev.pane] ~= nil then
		sidebar_panes[ev.pane] = nil
		sidebar_opened_at[ev.pane] = nil
		-- The last canvas going means the sidebar is closed, not that it should
		-- re-open in the next session the window shows.
		if next(sidebar_panes) == nil then
			sidebar_follow = false
		end
	end
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("cwd", function(_ev: CwdEvent, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("session_ended", function(ev: SessionEndedEvent, cx: WindowCx)
	store.clear_session(ev.session)
	sync_current_session(cx)
	tern.chrome.refresh()
	schedule_sidebar_refresh()
end)

-- Agent tab state: the sidebar's status dot. A new turn makes the next finish
-- news again.
tern.on("agent_state", function(ev: AgentStateEvent, _cx: WindowCx)
	if ev.new == "working" and get_unseen(ev.pane) ~= nil then
		set_unseen(ev.pane, nil)
	end
	schedule_sidebar_refresh()
end)

-- An agent turn that ended while the window showed another session is news:
-- the sidebar's green (done) or red (failed) dot, until the user visits the
-- session or the agent's next turn starts. Exited and closed agents carry no
-- result to show. omp-status's rule, at session grain.
tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	if ev.result == "done" or ev.result == "failed" then
		local session = session_of_pane(cx, ev.pane)
		local ok, cur = pcall(function()
			return cx.sessions:current()
		end)
		if session ~= nil and (not ok or cur == nil or cur.id ~= session) then
			if get_unseen(ev.pane) ~= ev.result then
				set_unseen(ev.pane, ev.result)
			end
		else
			set_unseen(ev.pane, nil)
		end
	else
		set_unseen(ev.pane, nil)
	end
	schedule_sidebar_refresh()
end)
