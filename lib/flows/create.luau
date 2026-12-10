--!strict

-- Create workspace: a git worktree for a new branch, opened as its own session
-- and recorded. The from-branch variant replaces the name prompt with a picker
-- over the repository's local branches.

local config = require("../config")
local git = require("../git")
local store = require("../store")
local ui = require("../ui")
local session_ops = require("../session_ops")
local app_state = require("../app_state")
local switch = require("../flows/switch")

type WorkspaceRecord = store.WorkspaceRecord

local create = {}

local function set_creating(branch: string?): ()
	if app_state.set_creating(branch) then
		ui.refresh()
	end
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
		ui.toast(cx, "error", "Invalid workspace location", path_err or effective_cfg.location)
		return nil
	end
	if tern.fs.exists(worktree_path) then
		local existing_rec = store.get(tern.sha256(worktree_path):sub(1, 16))
		if existing_rec ~= nil then
			switch.open(cx, existing_rec)
			ui.toast(cx, "info", "Switched to existing workspace", existing_rec.name)
		else
			ui.toast(
				cx,
				"error",
				"Workspace path already exists",
				worktree_path .. " · change the Workspace location setting (" .. effective_cfg.location_source .. ")"
			)
		end
		return nil
	end
	return worktree_path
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
	local pane = ui.new_tab(cx, worktree_path)
	if pane == nil then
		ui.toast(cx, "error", "Setup commands not run", "Could not open a terminal tab in the new session")
		return
	end
	ui.run(cx, pane, table.concat(commands, "; ") .. "\r")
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
			set_creating(nil)
			return
		end
		set_creating(nil)
		if not ok then
			ui.toast(cx1, "error", "Failed to create workspace", add_err or worktree_path)
			return
		end

		-- The worktree exists from here on, so the record goes in before the session: the
		-- session step is the one that can die unguarded (a reload loses its callback, the
		-- host can refuse it), and a record with no session still switches (opening makes
		-- one) and deletes — an orphaned worktree with no record is unreachable.
		local rec: WorkspaceRecord = {
			id = tern.sha256(worktree_path):sub(1, 16),
			name = branch_name,
			branch = branch_name,
			path = worktree_path,
			repo_root = repo_root,
			repo_name = repo_name,
			base_branch = base_branch,
			session_name = repo_name .. "/" .. branch_name,
			session_id = nil,
			created_at = math.floor(tern.now()),
		}
		local persist_ok, persist_err = pcall(function()
			store.upsert(rec)
		end)
		if not persist_ok then
			tern.log.warn("workspace: could not store the record", worktree_path, tostring(persist_err))
			ui.toast(
				cx1,
				"error",
				"Workspace created but not recorded",
				tostring(persist_err) .. " · the directory " .. worktree_path .. " exists"
			)
			return
		end
		app_state.set_active(rec)
		ui.refresh()

		local session_name = session_ops.unique_name(cx1, rec.session_name)
		local session, session_err = session_ops.create(cx1, { name = session_name, cwd = worktree_path })
		if session == nil then
			tern.log.warn("workspace: session create failed", worktree_path, tostring(session_err))
			ui.toast(
				cx1,
				"error",
				"Workspace created, its session did not open",
				tostring(session_err) .. " · switch to the workspace again to retry"
			)
			return
		end
		store.bind_session(rec.id, session.id, session.name)
		local bound = store.get(rec.id)
		if bound ~= nil then
			app_state.set_active(bound)
		end
		ui.toast(cx1, "success", "Workspace created", branch_name .. " → " .. worktree_path)
		-- Last, so anything this raises cannot lose the record or the session binding.
		run_setup_commands(cx1, worktree_path, effective_cfg.setup_commands)
	end)
end

-- Create workspace flow:
-- 1. Resolve git repo root from `start_dir` (or focused pane cwd)
-- 2. Prompt user for workspace / branch name
-- 3. Resolve base branch & workspace location from config
-- 4. Create git worktree
-- 5. Record the workspace — before the session, so an interruption after the worktree
--    exists (a reload losing the callback, a refused session) still leaves it reachable
-- 6. Open it as a Tern session, bind the record to it, and type the setup commands
function create.start(cx: WindowCx, start_dir: string?): ()
	if ui.is_ios() then
		ui.toast(cx, "error", "Workspaces require desktop Tern", "Git worktrees cannot run on iOS")
		return
	end
	local cwd = if start_dir ~= nil and start_dir ~= "" then start_dir else session_ops.focused_cwd(cx)
	if cwd == nil or cwd == "" then
		ui.toast(cx, "error", "No project directory", "Focus a pane inside a git repository first")
		return
	end

	git.resolve_repo_root(cwd, function(repo_root, repo_err, cx1)
		if cx1 == nil then
			return
		end
		if repo_root == nil then
			ui.toast(cx1, "error", "Not a git repository", repo_err or cwd)
			return
		end

		local repo_name = config.basename(repo_root)
		local effective_cfg = config.load_for_repo(repo_root)
		local base_hint = if effective_cfg.base_branch ~= ""
			then effective_cfg.base_branch .. " · " .. effective_cfg.base_branch_source
			else effective_cfg.base_branch_source
		ui.prompt(
			cx1,
			{
				placeholder = "Workspace / branch name for " .. repo_name .. " (from " .. base_hint .. ")",
				icon = "branch",
				action = "create",
			},
			function(raw_name, cx2)
				local branch_name = ui.trim(raw_name)
				local valid, val_err = config.validate_branch_name(branch_name)
				if not valid then
					ui.toast(cx2, "error", "Invalid workspace/branch name", val_err or branch_name)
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
						ui.toast(cx3, "error", "Could not resolve base branch", base_branch_detail(effective_cfg, base_err))
						return
					end
					create_workspace(cx3, repo_root, repo_name, effective_cfg, branch_name, base_branch, worktree_path)
				end)
			end
		)
	end)
end

-- Create workspace from an existing branch flow:
-- 1. Resolve git repo root from the focused pane cwd
-- 2. List the repo's local branches, newest first, with the worktree each is checked out at
-- 3. Pick one: a checked-out branch cannot get a second worktree (git refuses it), so its
--    recorded workspace is switched to, or its path reported; any other branch gets one
-- 4. The same create steps run, with the branch itself as the base
function create.from_branch(cx: WindowCx): ()
	if ui.is_ios() then
		ui.toast(cx, "error", "Workspaces require desktop Tern", "Git worktrees cannot run on iOS")
		return
	end
	session_ops.sync_current(cx)
	local cwd = session_ops.focused_cwd(cx)
	if cwd == nil or cwd == "" then
		ui.toast(cx, "error", "No project directory", "Focus a pane inside a git repository first")
		return
	end

	git.resolve_repo_root(cwd, function(repo_root, repo_err, cx1)
		if cx1 == nil then
			return
		end
		if repo_root == nil then
			ui.toast(cx1, "error", "Not a git repository", repo_err or cwd)
			return
		end

		local repo_name = config.basename(repo_root)
		local effective_cfg = config.load_for_repo(repo_root)
		git.list_branches(repo_root, function(branches, list_err, cx2)
			if cx2 == nil then
				return
			end
			if branches == nil then
				ui.toast(cx2, "error", "Could not list branches", list_err or repo_root)
				return
			end
			if #branches == 0 then
				ui.toast(cx2, "info", "No branches to use", "This repository has no local branches yet")
				return
			end

			local active = app_state.active()
			local active_branch = if active ~= nil then active.branch else nil
			local items: { PickItem } = {}
			for _, branch in branches do
				local detail: string
				if branch.checked_out_at ~= nil then
					detail = "Checked out at " .. ui.clip(branch.checked_out_at, 72)
				elseif branch.subject ~= nil then
					detail = ui.clip(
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

			ui.pick(
				cx2,
				{
					placeholder = "Branch of " .. repo_name .. " to open as a workspace",
					icon = "branch",
					action = "create",
					items = items,
				},
				function(choice, cx3)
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
							switch.open(cx3, existing_rec)
							ui.toast(cx3, "info", "Switched to existing workspace", existing_rec.name)
						else
							ui.toast(
								cx3,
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
				end
			)
		end)
	end)
end

return create
