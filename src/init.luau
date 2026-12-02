--!strict
-- RoVision game module (server only). Docs: https://rovision.gg/partners/api/docs

local RunService = game:GetService("RunService")

if not RunService:IsServer() then
	error(
		"🔴 [RoVision] RoVision працює лише на сервері. Покладіть "
			.. "модуль у ServerScriptService і підключайте його зі Script.",
		0
	)
end

local HttpService = game:GetService("HttpService")
local MarketplaceService = game:GetService("MarketplaceService")

-- Bans first: lookups are batched in the order they are created, so ban checks go out first.
local Bans = require(script.Bans)
local Allowlists = require(script.Allowlists)
local GamePasses = require(script.GamePasses)
local Http = require(script.Http)
local Live = require(script.Live)
local Log = require(script.Log)
local Lookups = require(script.Lookups)
local Reports = require(script.Reports)
local Team = require(script.Team)
local Types = require(script.Types)
local Updates = require(script.Updates)
local Util = require(script.Util)

export type Ban = Types.Ban
export type BanScope = Types.BanScope
export type BanCategory = Types.BanCategory
export type ReportCategory = Types.ReportCategory
export type InitOptions = Types.InitOptions
export type BansOptions = Types.BansOptions
export type BanOptions = Types.BanOptions
export type ReportOptions = Types.ReportOptions
export type Role = Types.Role
export type AllowOptions = Types.AllowOptions
export type AllowlistEntry = Types.AllowlistEntry
export type RequireAllowedOptions = Types.RequireAllowedOptions
export type Connection = Types.Connection
export type Signal<T...> = Types.Signal<T...>

local VERSION = "1.3.0"
local DEFAULT_BASE_URL = "https://api.rovision.gg"
local SECRET_NAME = "rovision"
local DEFAULT_RECHECK_INTERVAL = 300
local MIN_RECHECK_INTERVAL = 60
-- Studio gets no live updates from the site, so it re-checks this often instead (see Init).
local STUDIO_RECHECK_INTERVAL = 15
local CLOSE_TIMEOUT = 10 -- seconds of the 30 s BindToClose budget

local KNOWN_OPTIONS = { ApiKey = true, BaseUrl = true, Debug = true, Bans = true }
local KNOWN_BANS_OPTIONS = { Enforce = true, KickMessage = true, RecheckInterval = true, Live = true }
local KNOWN_GATE_OPTIONS = { KickMessage = true, AllowOwnersAndTeam = true }

local RoVision = {}

RoVision.Version = VERSION

-- Fires with (player, ban) when a player in this server has an active ban that applies to this game:
-- on join, on a periodic re-check, after RoVision:Ban, or when a ban change arrives from the site or
-- another server (Bans.Live). Fires before the kick (Enforce = true), and is the place for custom
-- handling when Enforce = false.
RoVision.PlayerBanned = Bans.PlayerBanned

-- Fires with (player, newRole, oldRole) when a re-check or a live update shows that the team role of a
-- player in this server changed. A role is nil when the player isn't on the team.
RoVision.RoleChanged = Team.RoleChanged

-- Fires with (player, lists) when a re-check or a live update shows that the whitelists a player in this
-- server is on changed. `lists` holds all their keys.
RoVision.ListsChanged = Allowlists.ListsChanged

-- Fires with (player, gamePassIds) when a re-check or a live update shows that game pass transfers made on
-- the site changed for a player in this server: a pass was moved to or away from them, or a transfer was
-- cancelled. `gamePassIds` holds the passes whose answer may have changed; check them again with
-- UserOwnsGamePassAsync and give or take the perks.
RoVision.GamePassesChanged = GamePasses.GamePassesChanged

local initialized = false

local function invalidArgument(method: string, name: string, expected: string, value: any): never
	error(`🔴 [RoVision] {method}: {name} має бути {expected}, а отримано {typeof(value)}.`, 0)
end

local function invalidOption(name: string, expected: string, value: any): never
	return invalidArgument("Init", name, expected, value)
end

local function warnUnknown(method: string, options: { [any]: any }, known: { [string]: boolean }, prefix: string)
	for key in options do
		if not known[key] then
			Log.Warn(`{method}: невідомий параметр {prefix}{tostring(key)} ігнорується.`)
		end
	end
end

-- Returns the Authorization header value, or nil when there is no usable key.
local function resolveAuthorization(apiKey: any): (string | Secret)?
	if apiKey == nil then
		local ok, secret = pcall(HttpService.GetSecret, HttpService, SECRET_NAME)
		if ok then
			return secret:AddPrefix("Bearer ")
		end
		Log.Warn(
			`Немає API-ключа: секрет "{SECRET_NAME}" не вдалося прочитати `
				.. `({secret}). Додайте його в Creator Dashboard → ваша гра → Secrets (у `
				.. "Studio секрети задаються окремо) або передайте ApiKey в "
				.. "Init. Доти бани не перевіряються й гра пускає всіх "
				.. "гравців; IsModerator, IsAdmin та IsAllowed повертають false."
		)
		return nil
	end
	if typeof(apiKey) == "Secret" then
		return (apiKey :: Secret):AddPrefix("Bearer ")
	end
	if type(apiKey) == "string" then
		local key = Util.Trim(apiKey)
		if key == "" then
			Log.Warn(
				"ApiKey - порожній рядок. Поки ключа немає, бани "
					.. "не перевіряються й гра пускає всіх "
					.. "гравців; IsModerator, IsAdmin та IsAllowed повертають false."
			)
			return nil
		end
		if string.sub(key, 1, 3) ~= "rv_" then
			Log.Warn("ApiKey не схожий на ключ RoVision (rv_live_…).")
		end
		if not RunService:IsStudio() then
			Log.Warn(
				"ApiKey передано звичайним рядком на живому сервері: "
					.. "його прочитає кожен, у кого є копія місця. Збережіть "
					.. `ключ у Secrets і передавайте HttpService:GetSecret("{SECRET_NAME}").`
			)
		end
		return "Bearer " .. key
	end
	return invalidOption("ApiKey", "Secret або рядком", apiKey)
end

--[[
	Starts the module. Call once per server, from a server Script, before other methods.
	Doesn't yield. Invalid option types throw; a missing key only warns (the module then lets everyone in).
]]
function RoVision:Init(options: InitOptions?)
	if initialized then
		Log.Warn("Init уже викликано; цей виклик ігнорується.")
		return
	end
	local raw: any = if options == nil then {} else options
	if type(raw) ~= "table" then
		invalidOption("options", "таблицею", raw)
	end
	warnUnknown("Init", raw, KNOWN_OPTIONS, "")

	local baseUrl = raw.BaseUrl
	if baseUrl == nil then
		baseUrl = DEFAULT_BASE_URL
	elseif type(baseUrl) ~= "string" or not string.match(baseUrl, "^https?://") then
		invalidOption("BaseUrl", "URL-рядком, що починається з https://", baseUrl)
	end

	local debugMode = raw.Debug
	if debugMode == nil then
		debugMode = false
	elseif type(debugMode) ~= "boolean" then
		invalidOption("Debug", "true або false", debugMode)
	end

	local bansOptions = raw.Bans
	if bansOptions == nil then
		bansOptions = {}
	elseif type(bansOptions) ~= "table" then
		invalidOption("Bans", "таблицею", bansOptions)
	end
	warnUnknown("Init", bansOptions, KNOWN_BANS_OPTIONS, "Bans.")

	local enforce = bansOptions.Enforce
	if enforce == nil then
		enforce = true
	elseif type(enforce) ~= "boolean" then
		invalidOption("Bans.Enforce", "true або false", enforce)
	end

	local kickMessage = bansOptions.KickMessage
	if kickMessage ~= nil and type(kickMessage) ~= "string" and type(kickMessage) ~= "function" then
		invalidOption("Bans.KickMessage", "рядком або функцією function(ban): string", kickMessage)
	end

	local recheckInterval = bansOptions.RecheckInterval
	if recheckInterval == nil then
		recheckInterval = DEFAULT_RECHECK_INTERVAL
	elseif type(recheckInterval) ~= "number" or recheckInterval ~= recheckInterval or recheckInterval == math.huge then
		invalidOption("Bans.RecheckInterval", "числом секунд", recheckInterval)
	elseif recheckInterval < MIN_RECHECK_INTERVAL then
		Log.Warn(`Bans.RecheckInterval піднято до мінімуму: {MIN_RECHECK_INTERVAL} с.`)
		recheckInterval = MIN_RECHECK_INTERVAL
	end

	local live = bansOptions.Live
	if live == nil then
		live = true
	elseif type(live) ~= "boolean" then
		invalidOption("Bans.Live", "true або false", live)
	end

	-- Roblox delivers Open Cloud messages only to live servers, so a Studio test never hears
	-- about changes made on the site. Frequent re-checks stand in for them there.
	local studioRecheck = live and RunService:IsStudio() and recheckInterval > STUDIO_RECHECK_INTERVAL
	if studioRecheck then
		recheckInterval = STUDIO_RECHECK_INTERVAL
	end

	Log.SetDebug(debugMode)
	local authorization = resolveAuthorization(raw.ApiKey)

	initialized = true
	Http.Configure(baseUrl, authorization, VERSION)
	Bans.Start({ Enforce = enforce, KickMessage = kickMessage })
	Team.Start()
	Allowlists.Start()
	GamePasses.Start()
	Lookups.Start(recheckInterval)
	-- Without a key nothing can be re-checked, so there is no point in listening.
	if live and authorization ~= nil then
		Live.Start({
			bans_changed = Bans.Changed,
			team_changed = Team.Changed,
			allowlists_changed = Allowlists.Changed,
			game_passes_changed = GamePasses.Changed,
		})
	end
	if studioRecheck then
		Log.Warn(
			"Миттєві оновлення не працюють у Studio: Roblox "
				.. "доставляє повідомлення Open Cloud лише на живі "
				.. "сервери, тож зміни банів, ролей, білих списків і "
				.. "перенесення геймпасів із сайту доходять до цього "
				.. "тесту лише під час повторних перевірок (у Studio - "
				.. `кожні {STUDIO_RECHECK_INTERVAL} с). Щоб перевірити миттєвий `
				.. "кік, опублікуйте місце й зайдіть на живий сервер "
				.. "(його BaseUrl має бути доступний з Roblox, а не localhost)."
		)
	end
	game:BindToClose(function()
		Live.Stop()
		Reports.Flush(CLOSE_TIMEOUT)
	end)
	Log.Debug(
		`v{VERSION} started: {baseUrl}, Enforce = {enforce}, RecheckInterval = {recheckInterval} s, Live = {live}`,
		"ok"
	)
	-- Once per server: a warning in Output when a newer module release is out.
	if authorization ~= nil then
		Updates.Check(VERSION)
	end
end

--[[
	Returns the active ban that applies to this game, or nil. Yields (batched with other
	checks, ~1 s; cached for 5 minutes or until a ban change arrives). The second value is false
	when the API couldn't be reached; then the first is nil.
]]
function RoVision:CheckBan(target: Player | number): (Ban?, boolean)
	if not initialized then
		Log.Warn("CheckBan: спершу викличте RoVision:Init.")
		return nil, false
	end
	local userId = Util.UserIdOf(target)
	if not userId then
		Log.Warn(`CheckBan: очікується Player або UserId, а отримано {typeof(target)}.`)
		return nil, false
	end
	local ok, ban = Bans.Check(userId)
	return ban, ok
end

--[[
	Bans a player in this game (game scope), e.g. from an admin command. Yields.
	Kicks the player if they are in this server (unless Bans.Enforce = false) and fires PlayerBanned;
	the game's other servers learn about the ban within seconds (Bans.Live).
	Returns (true, ban) or (false, error message). Check that the caller is allowed to ban first!
]]
function RoVision:Ban(target: Player | number, options: BanOptions): (boolean, Ban | string)
	if not initialized then
		Log.Warn("Ban: спершу викличте RoVision:Init.")
		return false, "RoVision:Init was not called"
	end
	local userId = Util.UserIdOf(target)
	if not userId or userId <= 0 then
		return false, "expected a Player or a positive UserId"
	end
	local ok, result = Bans.Ban(userId, options)
	if ok then
		Live.Announce("bans_changed", userId)
	end
	return ok, result
end

--[[
	Lifts this game's game-scope bans of a user. Yields. Studio and RoVision bans are not affected.
	The game's other servers learn about it within seconds (Bans.Live).
	Returns (true, number of lifted bans) or (false, error message).
]]
function RoVision:Unban(target: Player | number): (boolean, number | string)
	if not initialized then
		Log.Warn("Unban: спершу викличте RoVision:Init.")
		return false, "RoVision:Init was not called"
	end
	local userId = Util.UserIdOf(target)
	if not userId or userId <= 0 then
		return false, "expected a Player or a positive UserId"
	end
	local ok, result = Bans.Unban(userId)
	if ok then
		Live.Announce("bans_changed", userId)
	end
	return ok, result
end

--[[
	Sends a report to RoVision moderators (for a network ban), e.g. from an anti-cheat.
	Never yields: the report is queued and sent in the background. Nobody is banned
	automatically; a moderator reviews every report. Returns true if the report was queued.
]]
function RoVision:Report(target: Player | number, report: ReportOptions): boolean
	if not initialized then
		Log.Warn("Report: спершу викличте RoVision:Init.")
		return false
	end
	local userId = Util.UserIdOf(target)
	if not userId then
		Log.Warn(`Report: очікується Player або UserId, а отримано {typeof(target)}.`)
		return false
	end
	if userId <= 0 then
		Log.Debug(`Report about test player {userId} skipped.`)
		return false
	end
	return Reports.Enqueue(userId, report)
end

---------------------------------------------------------------------------
-- Team roles

--[[
	Returns the player's team role in this game, or nil: not on the team, or the Roblox account isn't
	linked to RoVision. Yields (prefetched on join, so usually instant; cached for 5 minutes or until a
	team change arrives). The second value is false when the API couldn't be reached.
]]
function RoVision:GetRole(target: Player | number): (Role?, boolean)
	if not initialized then
		Log.Warn("GetRole: спершу викличте RoVision:Init.")
		return nil, false
	end
	local userId = Util.UserIdOf(target)
	if not userId then
		Log.Warn(`GetRole: очікується Player або UserId, а отримано {typeof(target)}.`)
		return nil, false
	end
	local ok, role = Team.GetRole(userId)
	return role :: Role?, ok
end

local function hasRole(method: string, target: any, minimum: string): boolean
	if not initialized then
		Log.Warn(`{method}: спершу викличте RoVision:Init.`)
		return false
	end
	local userId = Util.UserIdOf(target)
	if not userId then
		Log.Warn(`{method}: очікується Player або UserId, а отримано {typeof(target)}.`)
		return false
	end
	return Team.Has(userId, minimum, method)
end

--[[
	Whether the player is the owner, an admin or a moderator of this game's team. Yields like GetRole.
	Fails closed: false (with a warning) when the API couldn't be reached.
]]
function RoVision:IsModerator(target: Player | number): boolean
	return hasRole("IsModerator", target, "moderator")
end

--[[
	Whether the player is the owner or an admin of this game's team. Yields like GetRole.
	Fails closed: false (with a warning) when the API couldn't be reached.
]]
function RoVision:IsAdmin(target: Player | number): boolean
	return hasRole("IsAdmin", target, "admin")
end

---------------------------------------------------------------------------
-- Whitelists

-- Normalized list key, or nil (with a warning once per key).
local function listKey(method: string, key: any): string?
	local normalized = Allowlists.NormalizeKey(key)
	if not normalized then
		Log.WarnOnce(
			`bad-key:{tostring(key)}`,
			`{method}: "{tostring(key)}" - не ключ списку (2-32 символи `
				.. 'a-z, 0-9, - і _; "rovision:<ключ>" для списків RoVision).'
		)
	end
	return normalized
end

--[[
	Whether the player is on the list `key`: this game's or its studio's list, or "rovision:<key>" for a
	RoVision-wide list. Yields (prefetched on join; cached for 5 minutes or until a change arrives).
	Fails closed: (false, false) when the API couldn't be reached; the second value is whether it answered.
]]
function RoVision:IsAllowed(target: Player | number, key: string): (boolean, boolean)
	if not initialized then
		Log.Warn("IsAllowed: спершу викличте RoVision:Init.")
		return false, false
	end
	local userId = Util.UserIdOf(target)
	if not userId then
		Log.Warn(`IsAllowed: очікується Player або UserId, а отримано {typeof(target)}.`)
		return false, false
	end
	local list = listKey("IsAllowed", key)
	if not list then
		return false, true -- no list can have this key
	end
	return Allowlists.IsAllowed(userId, list)
end

--[[
	All list keys the player is on, sorted. Yields like IsAllowed.
	The second value is false when the API couldn't be reached; then the list is empty.
]]
function RoVision:GetLists(target: Player | number): ({ string }, boolean)
	if not initialized then
		Log.Warn("GetLists: спершу викличте RoVision:Init.")
		return {}, false
	end
	local userId = Util.UserIdOf(target)
	if not userId then
		Log.Warn(`GetLists: очікується Player або UserId, а отримано {typeof(target)}.`)
		return {}, false
	end
	return Allowlists.GetLists(userId)
end

--[[
	Adds a player to one of this game's own lists (not studio or RoVision lists), e.g. from an admin
	command. Yields. Other servers learn about it within seconds (Bans.Live).
	Returns (true, entry) or (false, error message). Check that the caller is allowed to do this first!
]]
function RoVision:Allow(
	target: Player | number,
	key: string,
	options: AllowOptions?
): (boolean, AllowlistEntry | string)
	if not initialized then
		Log.Warn("Allow: спершу викличте RoVision:Init.")
		return false, "RoVision:Init was not called"
	end
	local userId = Util.UserIdOf(target)
	if not userId or userId <= 0 then
		return false, "expected a Player or a positive UserId"
	end
	local list = listKey("Allow", key)
	if not list then
		return false, `"{tostring(key)}" isn't a list key`
	end
	local ok, result = Allowlists.Allow(userId, list, options)
	if ok then
		Live.Announce("allowlists_changed", userId)
	end
	return ok, result
end

--[[
	Removes a player from one of this game's own lists. Yields. Other servers learn about it within
	seconds (Bans.Live). Returns (true, number of removed entries) or (false, error message).
]]
function RoVision:Disallow(target: Player | number, key: string): (boolean, number | string)
	if not initialized then
		Log.Warn("Disallow: спершу викличте RoVision:Init.")
		return false, "RoVision:Init was not called"
	end
	local userId = Util.UserIdOf(target)
	if not userId or userId <= 0 then
		return false, "expected a Player or a positive UserId"
	end
	local list = listKey("Disallow", key)
	if not list then
		return false, `"{tostring(key)}" isn't a list key`
	end
	local ok, result = Allowlists.Disallow(userId, list)
	if ok then
		Live.Announce("allowlists_changed", userId)
	end
	return ok, result
end

--[[
	A gate for closed tests and private servers: from now on, players who aren't on the list `key` are
	kicked on join, and when a change or a re-check shows they're no longer on it. With AllowOwnersAndTeam
	(default true) the owners and the team's admins and moderators pass too. While the API can't be
	reached, players stay and are checked again; only a definite "not on the list" kicks. Studio test
	players (negative UserIds) always pass. Call after Init; invalid arguments throw. Doesn't yield.
]]
function RoVision:RequireAllowed(key: string, options: RequireAllowedOptions?)
	if not initialized then
		error("🔴 [RoVision] RequireAllowed: спершу викличте RoVision:Init.", 0)
	end
	local list = Allowlists.NormalizeKey(key)
	if not list then
		error(
			`🔴 [RoVision] RequireAllowed: "{tostring(key)}" - не ключ списку (2-32 `
				.. 'символи a-z, 0-9, - і _; "rovision:<ключ>" для списків RoVision).',
			0
		)
	end
	local raw: any = if options == nil then {} else options
	if type(raw) ~= "table" then
		invalidArgument("RequireAllowed", "options", "таблицею", raw)
	end
	warnUnknown("RequireAllowed", raw, KNOWN_GATE_OPTIONS, "")

	local kickMessage = raw.KickMessage
	if kickMessage ~= nil and (type(kickMessage) ~= "string" or Util.Trim(kickMessage) == "") then
		invalidArgument("RequireAllowed", "KickMessage", "непорожнім рядком", kickMessage)
	end
	local allowTeam = raw.AllowOwnersAndTeam
	if allowTeam == nil then
		allowTeam = true
	elseif type(allowTeam) ~= "boolean" then
		invalidArgument("RequireAllowed", "AllowOwnersAndTeam", "true або false", allowTeam)
	end

	Allowlists.Require(list :: string, kickMessage, allowTeam)
	Log.Debug(`RequireAllowed: players need "{list}"{if allowTeam then " (the team passes)" else ""}.`)
end

---------------------------------------------------------------------------
-- Game passes

--[[
	Drop-in for MarketplaceService:UserOwnsGamePassAsync(userId, gamePassId) that knows about game pass
	transfers made on the site: a pass moved to the player counts as owned, a pass moved away from them
	doesn't. Without a transfer it's Roblox's answer. Yields (transfers are prefetched on join; cached for
	5 minutes or until a change arrives). Errors like MarketplaceService when Roblox fails and no transfer
	decides. If the RoVision API can't be reached, or Init wasn't called, it's Roblox's answer.
]]
function RoVision:UserOwnsGamePassAsync(target: Player | number, gamePassId: number): boolean
	local userId = Util.UserIdOf(target)
	if not userId then
		error(
			"🔴 [RoVision] UserOwnsGamePassAsync: очікується "
				.. `Player або UserId, а отримано {typeof(target)}.`,
			0
		)
	end
	local passId = GamePasses.NormalizeId(gamePassId)
	if not passId then
		error(
			"🔴 [RoVision] UserOwnsGamePassAsync: gamePassId має бути додатним "
				.. `цілим числом, а отримано {tostring(gamePassId)}.`,
			0
		)
	end
	if not initialized then
		Log.WarnOnce(
			"passes-init",
			"UserOwnsGamePassAsync: спершу викличте RoVision:Init. Доти "
				.. "метод дає відповідь Roblox без перенесень RoVision."
		)
		return MarketplaceService:UserOwnsGamePassAsync(userId, passId)
	end
	return GamePasses.UserOwnsGamePassAsync(userId, passId)
end

return RoVision
