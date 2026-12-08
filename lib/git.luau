--!strict

local config = require("./config")

local git = {}

local GIT_TIMEOUT_MS = 30000

local function trim(s: string): string
	local out = string.gsub(s, "^%s*(.-)%s*$", "%1")
	return out
end

local function first_line(s: string): string
	local line = string.match(s, "^([^\r\n]+)")
	return trim(line or "")
end

local function error_message(result: ProcessResult, fallback: string): string
	if result.timed_out then
		return "git command timed out"
	end
	local err = trim(result.stderr)
	if err ~= "" then
		return first_line(err)
	end
	local out = trim(result.stdout)
	if out ~= "" then
		return first_line(out)
	end
	return fallback
end

--- Resolves the main repository root (even if `cwd` is inside a linked worktree).
function git.resolve_repo_root(cwd: string, cb: (repo_root: string?, err: string?, cx: WindowCx?) -> ()): ()
	tern.process.run(
		{ "git", "-C", cwd, "rev-parse", "--path-format=absolute", "--git-common-dir", "--show-toplevel" },
		{ timeout_ms = GIT_TIMEOUT_MS },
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
	tern.process.run(
		{ "git", "-C", repo_root, "rev-parse", "--verify", "--quiet", ref .. "^{commit}" },
		{ timeout_ms = GIT_TIMEOUT_MS },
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
	tern.process.run(
		{ "git", "-C", repo_root, "symbolic-ref", "--short", "refs/remotes/origin/HEAD" },
		{ timeout_ms = GIT_TIMEOUT_MS },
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

	tern.process.run(
		{ "git", "-C", repo_root, "show-ref", "--verify", "--quiet", "refs/heads/" .. branch },
		{ timeout_ms = GIT_TIMEOUT_MS },
		function(ref_res, _cx)
			local argv: { string }
			if ref_res.status == 0 then
				argv = { "git", "-C", repo_root, "worktree", "add", worktree_path, branch }
			else
				argv = { "git", "-C", repo_root, "worktree", "add", "-b", branch, worktree_path, base_branch }
			end
			tern.process.run(argv, { timeout_ms = GIT_TIMEOUT_MS }, function(add_res, cx2)
				if add_res.status == 0 then
					cb(true, nil, cx2)
				else
					cb(false, error_message(add_res, "git worktree add failed"), cx2)
				end
			end)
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
		tern.process.run(
			{ "git", "-C", repo_root, "worktree", "prune" },
			{ timeout_ms = GIT_TIMEOUT_MS },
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

	tern.process.run(argv, { timeout_ms = GIT_TIMEOUT_MS }, function(res, cx)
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
		cb(false, error_message(res, "git worktree remove failed"), is_dirty, cx)
	end)
end

--- Deletes a local git branch.
function git.delete_branch(
	repo_root: string,
	branch: string,
	force: boolean,
	cb: (ok: boolean, err: string?, cx: WindowCx?) -> ()
): ()
	local flag = if force then "-D" else "-d"
	tern.process.run(
		{ "git", "-C", repo_root, "branch", flag, branch },
		{ timeout_ms = GIT_TIMEOUT_MS },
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
