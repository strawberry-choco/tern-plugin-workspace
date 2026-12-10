--!strict

-- The window's user-facing surface as one port: every flow asks the user and
-- reports through here. The awaitable answer rules — a dismissed picker, one
-- another question displaced, a window that went away — live here once.

local ui = {}

function ui.is_ios(): boolean
	return tern.runtime.os == "ios"
end

--- Shows a toast; `sub` is its secondary line.
function ui.toast(cx: WindowCx, level: ToastLevel, text: string, sub: string?): ()
	cx:toast(level, text, sub)
end

--- Shows a picker. `fn` runs only for a real answer, with the fresh context the
--- answer arrived on; a dismissal, a displaced question or a gone window is a
--- no-op.
function ui.pick(cx: WindowCx, opts: PickOptions, fn: (choice: PickItem, answer_cx: WindowCx) -> ()): ()
	cx:pick(opts):next(function(choice, err, answer_cx)
		if answer_cx == nil or err ~= nil or choice == nil then
			return
		end
		fn(choice, answer_cx)
	end)
end

--- Shows a prompt. `fn` runs only for a submitted answer, which may be empty.
function ui.prompt(cx: WindowCx, opts: PromptOptions, fn: (text: string, answer_cx: WindowCx) -> ()): ()
	cx:prompt(opts):next(function(text, err, answer_cx)
		if answer_cx == nil or err ~= nil or text == nil then
			return
		end
		fn(text, answer_cx)
	end)
end

function ui.refresh(): ()
	tern.chrome.refresh()
end

function ui.trim(s: string): string
	local out = string.gsub(s, "^%s*(.-)%s*$", "%1")
	return out
end

function ui.clip(s: string, max_len: number): string
	if #s <= max_len then
		return s
	end
	if max_len <= 1 then
		return string.sub(s, 1, max_len)
	end
	return string.sub(s, 1, max_len - 1) .. "…"
end

--- A tab of the shown session, `cwd` in it; nil when the window refused.
function ui.new_tab(cx: WindowCx, cwd: string): number?
	return cx.layout:new_tab({ cwd = cwd })
end

function ui.run(cx: WindowCx, pane: number, line: string): ()
	cx:run(pane, line)
end

return ui
