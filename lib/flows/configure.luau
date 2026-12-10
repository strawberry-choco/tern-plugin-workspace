--!strict

-- Configure workspace settings: the base branch and setup commands per
-- repository and for every repository, and the workspace location. A list
-- setting is edited row by row in a picker that reopens after every change.

local config = require("../config")
local git = require("../git")
local ui = require("../ui")
local session_ops = require("../session_ops")

local configure = {}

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
			label = ui.clip(command, 120),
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

	ui.pick(
		cx,
		{
			placeholder = scope.title,
			icon = "sliders",
			action = "edit",
			items = items,
		},
		function(choice, cx1)
			local id = choice.id

			if id == "done" then
				local count = #scope.read()
				local detail = if count == 0
					then "none"
					elseif count == 1 then "1 command"
					else tostring(count) .. " commands"
				ui.toast(cx1, "success", scope.title .. " saved", detail)
			elseif id == "add" then
				ui.prompt(
					cx1,
					{
						placeholder = "Shell line to run in the new session",
						icon = "folder-plus",
						action = "add",
					},
					function(raw, cx2)
						local next_line = ui.trim(raw)
						if next_line == "" then
							return
						end
						local next_commands = table.clone(commands)
						table.insert(next_commands, next_line)
						scope.save(next_commands)
						edit_setup_commands(cx2, scope)
					end
				)
			elseif id == "remove" then
				local removals: { PickItem } = {
					{ id = "cancel", label = "Cancel", detail = "Change nothing", icon = "x" },
				}
				for index, command in ipairs(commands) do
					table.insert(removals, {
						id = tostring(index),
						label = ui.clip(command, 120),
						detail = "Remove this line",
						icon = "trash",
					})
				end
				ui.pick(
					cx1,
					{
						placeholder = scope.title .. " · remove",
						icon = "trash",
						action = "remove",
						items = removals,
					},
					function(picked, cx2)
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
					end
				)
			elseif id == "clear" then
				scope.clear()
				edit_setup_commands(cx1, scope)
			else
				local index = tonumber(string.match(id, "^edit:(%d+)$"))
				local command = if index ~= nil then commands[index] else nil
				if command == nil then
					return
				end
				ui.prompt(
					cx1,
					{
						value = command,
						placeholder = "Shell line to run in the new session",
						icon = "sliders",
						action = "save",
					},
					function(raw, cx2)
						local next_line = ui.trim(raw)
						if next_line == "" then
							return
						end
						local next_commands = table.clone(commands)
						next_commands[index] = next_line
						scope.save(next_commands)
						edit_setup_commands(cx2, scope)
					end
				)
			end
		end
	)
end

--- Asks for a base branch and saves it through `save`; an empty answer means auto-detect.
local function prompt_base_branch(
	cx: WindowCx,
	scope: string,
	current: string,
	save: (branch: string, cx: WindowCx) -> ()
): ()
	ui.prompt(
		cx,
		{
			value = current,
			placeholder = "Branch to create " .. scope .. " workspaces from (leave empty to auto-detect)",
			icon = "branch",
			action = "save",
		},
		function(val, cx1)
			local next_branch = ui.trim(val)
			if next_branch ~= "" then
				local ok_name, val_err = config.validate_branch_name(next_branch)
				if not ok_name then
					ui.toast(cx1, "error", "Invalid base branch name", val_err or next_branch)
					return
				end
			end
			save(next_branch, cx1)
		end
	)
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

--- The settings picker: this repository's base branch and setup commands (when the focused
--- pane is in one), the base branch and setup commands shared by every repository, and the
--- workspace location.
function configure.start(cx: WindowCx): ()
	local cwd = session_ops.focused_cwd(cx)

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

		ui.pick(
			cx1,
			{
				placeholder = if repo_root ~= nil
					then "Workspace settings · " .. repo_label
					else "Workspace settings",
				icon = "sliders",
				action = "edit",
				items = items,
			},
			function(choice, cx2)
				local root = repo_root

				if choice.id == "repo_branch" and root ~= nil then
					prompt_base_branch(cx2, "this repo's", effective.base_branch, function(branch, cx3)
						config.set_repo_base_branch(root, branch)
						ui.toast(
							cx3,
							"success",
							"Base branch for " .. repo_label .. " updated",
							if branch ~= "" then branch else "auto-detect"
						)
					end)
				elseif choice.id == "repo_branch_clear" and root ~= nil then
					config.clear_repo_base_branch(root)
					ui.toast(cx2, "success", "Base branch for " .. repo_label .. " cleared")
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
						ui.toast(
							cx3,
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
					ui.prompt(
						cx2,
						{
							value = effective.location,
							placeholder = "Workspace directory (e.g. ~/workspaces or ../.worktrees)",
							icon = "folder",
							action = "save",
						},
						function(val, cx3)
							local next_loc = ui.trim(val)
							if next_loc == "" then
								next_loc = config.DEFAULTS.location
							end
							config.set_global_location(next_loc)
							ui.toast(cx3, "success", "Workspace location updated", next_loc)
						end
					)
				elseif choice.id == "reset" then
					config.reset_all()
					ui.toast(cx2, "success", "Workspace settings reset", "Location: " .. config.DEFAULTS.location)
				end
			end
		)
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

return configure
