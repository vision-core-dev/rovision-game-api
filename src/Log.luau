--!strict
-- Output helpers. Every line starts with a colour mark and [RoVision]: Studio's Output has no colours of its own, so
-- the mark shows at a glance what a line is about. Errors the module throws start with 🔴 too (see init.luau).

local PREFIX = "[RoVision] "

-- What a line is about. Debug lines pick one (info by default); warnings are "warn" unless they say otherwise.
export type Mark = "info" | "request" | "ok" | "retry" | "fail" | "live" | "player" | "warn" | "update"

local MARKS: { [string]: string } = {
	info = "⚪", -- anything else Debug shows
	request = "🔵", -- a request to the RoVision API
	ok = "🟢", -- a successful answer or action
	retry = "🟡", -- waiting to try again
	fail = "🔴", -- a failed request
	live = "🟣", -- live updates through MessagingService
	player = "🟤", -- what changed for a player in this server: a ban, a role, lists, game passes
	warn = "🟠", -- something to fix or know about
	update = "🆕", -- a newer module release is out
}

local Log = {}

local debugEnabled = false
local warnedOnce: { [string]: true } = {}
local lastWarnedAt: { [string]: number } = {}

local function line(mark: string, message: string): string
	return `{MARKS[mark] or MARKS.info} {PREFIX}{message}`
end

function Log.SetDebug(enabled: boolean)
	debugEnabled = enabled
end

function Log.IsDebug(): boolean
	return debugEnabled
end

-- Verbose output, only with Debug = true.
function Log.Debug(message: string, mark: Mark?)
	if debugEnabled then
		print(line(mark or "info", message))
	end
end

function Log.Warn(message: string, mark: Mark?)
	warn(line(mark or "warn", message))
end

-- Warns once per server for the given key; repeats go to Debug.
function Log.WarnOnce(key: string, message: string)
	if warnedOnce[key] then
		Log.Debug(message, "warn")
		return
	end
	warnedOnce[key] = true
	Log.Warn(message)
end

-- Warns at most once per `interval` seconds for the given key; repeats go to Debug.
function Log.WarnThrottled(key: string, interval: number, message: string)
	local now = os.clock()
	local last = lastWarnedAt[key]
	if last and now - last < interval then
		Log.Debug(message, "warn")
		return
	end
	lastWarnedAt[key] = now
	Log.Warn(message)
end

return Log
