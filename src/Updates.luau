--!strict
-- Warns when a newer RoVision module is out. Once per server, right after Init, the module asks the RoVision API for
-- the latest release (the API reads the module's GitHub releases) and compares it with its own version. A failure is
-- only a Debug line: the check never gets in the way.

local Http = require(script.Parent.Http)
local Log = require(script.Parent.Log)

local CHECK_PATH = "/game-api/v1/module"
local RELEASES_URL = "https://github.com/vision-core-dev/rovision-game-api/releases/latest"

local Updates = {}

-- "1.2.3" or "v1.2.3" -> { 1, 2, 3 }; nil for anything else (e.g. a "dev" build).
local function parse(version: any): { number }?
	if type(version) ~= "string" then
		return nil
	end
	local major, minor, patch = string.match(version, "^v?(%d+)%.(%d+)%.(%d+)$")
	if not major then
		return nil
	end
	return { tonumber(major) :: number, tonumber(minor) :: number, tonumber(patch) :: number }
end

-- Negative when a is older than b, 0 when they are the same, positive when a is newer.
local function compare(a: { number }, b: { number }): number
	for index = 1, 3 do
		if a[index] ~= b[index] then
			return a[index] - b[index]
		end
	end
	return 0
end

local function check(current: string)
	local mine = parse(current)
	if not mine then
		Log.Debug(`Version check skipped: {current} isn't a release build.`)
		return
	end
	local response = Http.Request("GET", CHECK_PATH, nil, { MaxAttempts = 2 })
	if not response.Ok then
		Log.Debug(`Version check failed: {response.Error}`, "fail")
		return
	end
	local latest = if type(response.Data) == "table" then response.Data.latest else nil
	local newest = if type(latest) == "table" then parse(latest.version) else nil
	if not newest then
		Log.Debug("Version check: the latest release is unknown.")
		return
	end
	local version = string.format("%d.%d.%d", newest[1], newest[2], newest[3])
	if compare(mine, newest) >= 0 then
		Log.Debug(`v{current} is up to date (latest release: v{version}).`, "ok")
		return
	end
	local url = latest.url
	if type(url) ~= "string" or not string.match(url, "^https://") then
		url = RELEASES_URL
	end
	Log.Warn(
		`Вийшла нова версія модуля: v{version}, а в цій грі `
			.. `v{current}. Завантажте RoVision.rbxm з {url} і замініть `
			.. "ним модуль у ServerScriptService (якщо модуль "
			.. "підключено через Rojo, оновіть його папку).",
		"update"
	)
end

-- Asks in the background, once. Doesn't yield.
function Updates.Check(current: string)
	task.spawn(check, current)
end

return Updates
