--!strict

local config = require("./config")

local git = {}

local GIT_TIMEOUT_MS = 30000
-- `worktree add` checks a whole tree out and `worktree remove` deletes one: a monorepo
-- worktree runs to gigabytes, and the delete alone measured ~22 s here, well past the
-- read-query budget. A killed remove leaves a half-deleted worktree, so these two get a
-- budget sized for the work instead.
local WORKTREE_TIMEOUT_MS = 300000

--- Runs a git command; a spawn failure (no `git` on PATH, iOS) raises instead of producing a
--- result, so it is turned into one here and every caller keeps using its `(value, err, cx)` shape.
local function run_git(
	argv: { string },
	cb: (result: ProcessResult, cx: WindowCx?) -> (),
	timeout_ms: number?
): ()
	local ok, spawn_err = pcall(function()
		tern.process.run(argv, { timeout_ms = if timeout_ms ~= nil then timeout_ms else GIT_TIMEOUT_MS }, cb)
	end)
	if ok then
		return
	end
	local message = "git could not be started: " .. tostring(spawn_err)
	tern.log.warn("workspace: git spawn failed", message)
	tern.timer(0, function(cx)
		cb({ status = -1, stdout = "", stderr = message, timed_out = false }, cx)
	end)
end

local function trim(s: string): string
	local out = string.gsub(s, "^%s*(.-)%s*$", "%1")
	return out
end

local function first_line(s: string): string
	local line = string.match(s, "^([^\r\n]+)")
	return trim(line or "")
end

--- The first line git marked as an error: `worktree add` writes progress lines ("Preparing
--- worktree …") to stderr before the `fatal:` line that says why it failed, and callers show the
--- user one line.
local function error_line(s: string): string?
	for line in string.gmatch(s, "[^\r\n]+") do
		local trimmed = trim(line)
		if string.match(trimmed, "^fatal:") ~= nil or string.match(trimmed, "^error:") ~= nil then
			return trimmed
		end
	end
	return nil
end

local function error_message(result: ProcessResult, fallback: string): string
	if result.timed_out then
		return "git command timed out"
	end
	local err = trim(result.stderr)
	if err ~= "" then
		return error_line(err) or first_line(err)
	end
	local out = trim(result.stdout)
	if out ~= "" then
		return first_line(out)
	end
	return fallback
end

--- Why `git worktree add` failed, in the user's terms: a timeout leaves a half-made worktree
--- behind, so it says that rather than a bare "timed out".
local function worktree_error(result: ProcessResult, worktree_path: string): string
	if result.timed_out then
		return "git timed out; " .. worktree_path .. " may be half-made — remove it and try again"
	end
	return error_message(result, "git worktree add failed")
end

--- Resolves the main repository root (even if `cwd` is inside a linked worktree).
function git.resolve_repo_root(cwd: string, cb: (repo_root: string?, err: string?, cx: WindowCx?) -> ()): ()
	run_git(
		{ "git", "-C", cwd, "rev-parse", "--path-format=absolute", "--git-common-dir", "--show-toplevel" },
		function(result, cx)
			if result.status ~= 0 then
				cb(nil, error_message(result, "Not a git repository"), cx)
				return
			end
			local lines: { string } = {}
			for line in string.gmatch(result.stdout, "[^\r\n]+") do
				table.insert(lines, trim(line))
			end
			local common_dir = lines[1]
			local toplevel = lines[2]
			if common_dir == nil or common_dir == "" or toplevel == nil or toplevel == "" then
				cb(nil, "Could not determine git repository root", cx)
				return
			end

			local abs_common: string
			if string.sub(common_dir, 1, 1) == "/" then
				abs_common = config.normalize_path(common_dir)
			else
				abs_common = config.normalize_path(config.trim_path(cwd) .. "/" .. common_dir)
			end

			-- For a normal repo or linked worktree, `--git-common-dir` ends with `/.git`.
			-- For a bare repo, it is the bare repo directory itself.
			if config.basename(abs_common) == ".git" then
				local parent = config.dirname(abs_common)
				if parent ~= nil then
					cb(parent, nil, cx)
					return
				end
			end
			cb(config.trim_path(toplevel), nil, cx)
		end
	)
end

local function verify_ref(repo_root: string, ref: string, cb: (ok: boolean, cx: WindowCx?) -> ()): ()
	run_git(
		{ "git", "-C", repo_root, "rev-parse", "--verify", "--quiet", ref .. "^{commit}" },
		function(result, cx)
			cb(result.status == 0, cx)
		end
	)
end

--- Resolves the base branch/ref to create a new worktree from.
function git.resolve_base_branch(
	repo_root: string,
	configured: string,
	cb: (branch: string?, err: string?, cx: WindowCx?) -> ()
): ()
	local trimmed = trim(configured)
	if trimmed ~= "" then
		verify_ref(repo_root, trimmed, function(ok, cx)
			if ok then
				cb(trimmed, nil, cx)
			else
				cb(nil, "Configured base branch '" .. trimmed .. "' does not exist in this repository", cx)
			end
		end)
		return
	end

	-- Auto-detect: origin/HEAD -> main -> master -> HEAD
	run_git(
		{ "git", "-C", repo_root, "symbolic-ref", "--short", "refs/remotes/origin/HEAD" },
		function(result, _cx)
			if result.status == 0 then
				local remote_ref = first_line(result.stdout)
				local local_name = string.match(remote_ref, "^origin/(.+)$")
				if local_name ~= nil and local_name ~= "" then
					verify_ref(repo_root, local_name, function(has_local, cx2)
						if has_local then
							cb(local_name, nil, cx2)
						else
							cb(remote_ref, nil, cx2)
						end
					end)
					return
				elseif remote_ref ~= "" then
					cb(remote_ref, nil, _cx)
					return
				end
			end

			verify_ref(repo_root, "main", function(has_main, cx2)
				if has_main then
					cb("main", nil, cx2)
					return
				end
				verify_ref(repo_root, "master", function(has_master, cx3)
					if has_master then
						cb("master", nil, cx3)
						return
					end
					verify_ref(repo_root, "HEAD", function(has_head, cx4)
						if has_head then
							cb("HEAD", nil, cx4)
						else
							cb(nil, "Repository has no commits yet", cx4)
						end
					end)
				end)
			end)
		end
	)
end

--- A local branch, for the from-branch create flow: `checked_out_at` is the worktree the
--- branch is checked out in, if any (git refuses a second worktree for it), and `when` and
--- `subject` describe its tip for the picker.
export type Branch = {
	name: string,
	checked_out_at: string?,
	when: string?,
	subject: string?,
}

--- One worktree `git worktree list` reports: the main checkout first, then each linked one.
--- `branch` is nil for a detached HEAD, and `prunable` marks a path git still lists though its
--- directory is gone until `git worktree prune` runs.
export type Worktree = {
	path: string,
	branch: string?,
	bare: boolean,
	prunable: boolean,
}

--- Parses `git worktree list --porcelain`, whose stanzas start with `worktree <path>` and carry
--- one `branch`, `detached`, `bare` or `prunable` line.
local function parse_worktrees(stdout: string): { Worktree }
	local out: { Worktree } = {}
	local current: Worktree? = nil
	for line in string.gmatch(stdout, "[^\r\n]+") do
		local raw_path = string.match(line, "^worktree (.+)$")
		if raw_path ~= nil then
			local worktree: Worktree = {
				path = config.trim_path(trim(raw_path)),
				branch = nil,
				bare = false,
				prunable = false,
			}
			current = worktree
			table.insert(out, worktree)
		elseif current ~= nil then
			local branch = string.match(line, "^branch refs/heads/(.+)$")
			if branch ~= nil then
				current.branch = trim(branch)
			elseif line == "bare" then
				current.bare = true
			elseif string.match(line, "^prunable") ~= nil then
				current.prunable = true
			end
		end
	end
	return out
end

--- Lists the repository's local branches, newest tip first. Branch names cannot contain
--- whitespace, so a tab-separated for-each-ref line splits cleanly; a subject may contain tabs,
--- and only the first two are separators.
function git.list_branches(
	repo_root: string,
	cb: (branches: { Branch }?, err: string?, cx: WindowCx?) -> ()
): ()
	run_git(
		{ "git", "-C", repo_root, "worktree", "list", "--porcelain" },
		function(wt_res, cx)
			if wt_res.status ~= 0 then
				cb(nil, error_message(wt_res, "git worktree list failed"), cx)
				return
			end
			local checked_out: { [string]: string } = {}
			for _, worktree in parse_worktrees(wt_res.stdout) do
				if worktree.branch ~= nil then
					checked_out[worktree.branch] = worktree.path
				end
			end

			run_git(
				{
					"git",
					"-C",
					repo_root,
					"for-each-ref",
					"--sort=-committerdate",
					"--format=%(refname:short)\t%(committerdate:relative)\t%(subject)",
					"refs/heads",
				},
				function(ref_res, cx2)
					if ref_res.status ~= 0 then
						cb(nil, error_message(ref_res, "git for-each-ref failed"), cx2)
						return
					end
					local branches: { Branch } = {}
					for line in string.gmatch(ref_res.stdout, "[^\r\n]+") do
						local name, when, subject = string.match(line, "^(.-)\t(.-)\t(.*)$")
						if name ~= nil and name ~= "" then
							table.insert(branches, {
								name = name,
								checked_out_at = checked_out[name],
								when = if when ~= "" then when else nil,
								subject = if subject ~= "" then subject else nil,
							})
						end
					end
					cb(branches, nil, cx2)
				end
			)
		end
	)
end

--- Every worktree of `repo_root`, the main checkout included. The sidebar lists the ones no
--- session covers, so a click can open one without creating a worktree.
function git.list_worktrees(
	repo_root: string,
	cb: (worktrees: { Worktree }?, err: string?, cx: WindowCx?) -> ()
): ()
	run_git(
		{ "git", "-C", repo_root, "worktree", "list", "--porcelain" },
		function(result, cx)
			if result.status ~= 0 then
				cb(nil, error_message(result, "git worktree list failed"), cx)
				return
			end
			cb(parse_worktrees(result.stdout), nil, cx)
		end
	)
end

--- Creates a git worktree at `worktree_path` for `branch` (branching from `base_branch` if new).
function git.create_worktree(
	repo_root: string,
	worktree_path: string,
	branch: string,
	base_branch: string,
	cb: (ok: boolean, err: string?, cx: WindowCx?) -> ()
): ()
	local parent = config.dirname(worktree_path)
	if parent ~= nil then
		local ok_mkdir, mkdir_err = pcall(tern.fs.mkdir, parent)
		if not ok_mkdir then
			tern.timer(0, function(fresh_cx)
				cb(false, "Cannot create directory " .. parent .. ": " .. tostring(mkdir_err), fresh_cx)
			end)
			return
		end
	end

	run_git(
		{ "git", "-C", repo_root, "show-ref", "--verify", "--quiet", "refs/heads/" .. branch },
		function(ref_res, _cx)
			local argv: { string }
			if ref_res.status == 0 then
				argv = { "git", "-C", repo_root, "worktree", "add", worktree_path, branch }
			else
				argv = { "git", "-C", repo_root, "worktree", "add", "-b", branch, worktree_path, base_branch }
			end
			run_git(argv, function(add_res, cx2)
				if add_res.status == 0 then
					cb(true, nil, cx2)
				else
					tern.log.warn(
						"workspace: git worktree add failed",
						worktree_path,
						tostring(add_res.status),
						trim(add_res.stderr)
					)
					cb(false, worktree_error(add_res, worktree_path), cx2)
				end
			end, WORKTREE_TIMEOUT_MS)
		end
	)
end

--- Removes a git worktree. Returns `(ok, err, is_dirty, cx)`.
function git.remove_worktree(
	repo_root: string,
	worktree_path: string,
	force: boolean,
	cb: (ok: boolean, err: string?, is_dirty: boolean, cx: WindowCx?) -> ()
): ()
	if not tern.fs.exists(worktree_path) then
		run_git(
			{ "git", "-C", repo_root, "worktree", "prune" },
			function(_res, cx)
				cb(true, nil, false, cx)
			end
		)
		return
	end

	local argv: { string } = { "git", "-C", repo_root, "worktree", "remove" }
	if force then
		table.insert(argv, "--force")
	end
	table.insert(argv, worktree_path)

	run_git(argv, function(res, cx)
		if res.status == 0 then
			cb(true, nil, false, cx)
			return
		end
		local stderr_lower = string.lower(res.stderr)
		local is_dirty = (
			string.find(stderr_lower, "modified or untracked", 1, true) ~= nil
			or string.find(stderr_lower, "contains modified", 1, true) ~= nil
			or string.find(stderr_lower, "use --force", 1, true) ~= nil
		)
		if res.timed_out then
			-- Deleting a tree this big is minutes of work on a loaded machine; a kill
			-- halfway leaves part of it, and another delete removes the rest.
			cb(
				false,
				"git timed out; part of " .. worktree_path .. " may remain — run delete again to finish",
				is_dirty,
				cx
			)
			return
		end
		cb(false, error_message(res, "git worktree remove failed"), is_dirty, cx)
	end, WORKTREE_TIMEOUT_MS)
end

--- Deletes a local git branch.
function git.delete_branch(
	repo_root: string,
	branch: string,
	force: boolean,
	cb: (ok: boolean, err: string?, cx: WindowCx?) -> ()
): ()
	local flag = if force then "-D" else "-d"
	run_git(
		{ "git", "-C", repo_root, "branch", flag, branch },
		function(res, cx)
			if res.status == 0 then
				cb(true, nil, cx)
			else
				cb(false, error_message(res, "git branch " .. flag .. " failed"), cx)
			end
		end
	)
end

return git
