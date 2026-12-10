--!strict

-- The window's session operations. Sessions belong to the window that made
-- them: `sessions:list`/`:switch`/`:close` only reach this window's pool, and
-- another window's session is "Unknown session" to them. Those host calls fail
-- by raising, so every one is guarded here, and the close handoff lives here
-- too: a delete elsewhere leaves `close_session:<sid>` in kv for the owning
-- window to drain.

local store = require("./store")
local app_state = require("./app_state")
local ui = require("./ui")

type WorkspaceRecord = store.WorkspaceRecord

local session_ops = {}

-- One key per session, like the unseen marks, so two windows never clobber each
-- other's requests. A key whose session was closed by hand, or that no window
-- holds, is inert.
local CLOSE_SESSION_PREFIX = "close_session:"

--- This window's sessions; empty when the host refused the list.
function session_ops.list(cx: WindowCx): { ManagedSession }
	local ok, sessions = pcall(function()
		return cx.sessions:list()
	end)
	if not ok or type(sessions) ~= "table" then
		return {}
	end
	return sessions
end

function session_ops.current(cx: WindowCx): ManagedSession?
	local ok, cur = pcall(function()
		return cx.sessions:current()
	end)
	if ok then
		return cur
	end
	return nil
end

--- The session showing `rec`: its recorded id first, then its name (a session
--- made later for the same workspace keeps the name). nil when this window does
--- not hold it.
function session_ops.find(cx: WindowCx, rec: WorkspaceRecord): ManagedSession?
	local sessions = session_ops.list(cx)
	if rec.session_id ~= nil then
		for _, session in sessions do
			if session.id == rec.session_id then
				return session
			end
		end
	end
	for _, session in sessions do
		if session.name == rec.session_name then
			return session
		end
	end
	return nil
end

--- `base_name`, or the first `base_name (n)` this window's sessions leave free.
function session_ops.unique_name(cx: WindowCx, base_name: string): string
	local existing: { [string]: boolean } = {}
	for _, session in session_ops.list(cx) do
		existing[session.name] = true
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

function session_ops.create(
	cx: WindowCx,
	opts: { name: string, cwd: string }
): (ManagedSession?, string?)
	local ok, created_or_err = pcall(function()
		return cx.sessions:create(opts)
	end)
	if ok then
		return created_or_err, nil
	end
	return nil, tostring(created_or_err)
end

function session_ops.close(cx: WindowCx, id: number): boolean
	local ok = pcall(function()
		cx.sessions:close(id)
	end)
	return ok
end

function session_ops.switch(cx: WindowCx, id: number): boolean
	local ok = pcall(function()
		cx.sessions:switch(id)
	end)
	return ok
end

--- The focused pane's directory, else the first tab's that has one.
function session_ops.focused_cwd(cx: WindowCx): string?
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

--- The session a pane's tab belongs to; nil for a parked pane, or one this
--- window does not know.
function session_ops.of_pane(cx: WindowCx, pane: number): number?
	local ok_tab, tab = pcall(function()
		return cx.session:tab_of(pane)
	end)
	if not ok_tab or tab == nil then
		return nil
	end
	local ok_tabs, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not ok_tabs then
		return nil
	end
	for _, session_tab in tabs do
		if session_tab.id == tab then
			return session_tab.session
		end
	end
	return nil
end

--- Asks the window that owns `session_id` to close it: this one cannot reach a
--- session it never showed.
function session_ops.request_close(session_id: number): ()
	pcall(function()
		tern.kv.set(CLOSE_SESSION_PREFIX .. tostring(session_id), true)
	end)
end

--- Closes this window's sessions another window asked it to close, and clears
--- each request that landed.
function session_ops.drain_close_requests(cx: WindowCx): ()
	for _, session in session_ops.list(cx) do
		local key = CLOSE_SESSION_PREFIX .. tostring(session.id)
		local got, wanted = pcall(tern.kv.get, key)
		if got and wanted == true then
			if session_ops.close(cx, session.id) then
				pcall(tern.kv.set, key, nil)
			end
		end
	end
end

--- Mirrors the shown session's workspace into `app_state` (binding the record
--- to a session that was re-made under the same name), then honors close
--- requests from other windows.
function session_ops.sync_current(cx: WindowCx): ()
	local cur = session_ops.current(cx)
	local matched: WorkspaceRecord? = nil
	if cur ~= nil then
		matched = store.find_by_session(cur.id, cur.name)
		if matched ~= nil then
			store.bind_session(matched.id, cur.id, cur.name)
		end
	end
	if app_state.set_active(matched) then
		ui.refresh()
	end
	session_ops.drain_close_requests(cx)
end

return session_ops
