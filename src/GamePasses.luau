--!strict
-- Game passes moved between Roblox accounts on the site. Roblox can't move a purchase, so the game's team
-- records a transfer on RoVision: the account it came from no longer owns the pass, the one it went to does.
-- The latest active transfer that names a player decides; without one, Roblox's answer stands.
-- Checks go through Lookups (batched, prefetched on join, cached per player with all their decisions).
-- Fails open to Roblox: if the API can't be reached, UserOwnsGamePassAsync gives MarketplaceService's answer.

local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")

local Log = require(script.Parent.Log)
local Lookups = require(script.Parent.Lookups)
local Signal = require(script.Parent.Signal)
local Types = require(script.Parent.Types)

local CHECK_PATH = "/game-api/v1/game-passes/check"

-- RoVision's decisions for one player: game pass ids moved to them (Granted) and away from them (Revoked).
type Decisions = {
	Granted: { [number]: true },
	Revoked: { [number]: true },
}

type Decision = "granted" | "revoked"

local GamePasses = {}

GamePasses.GamePassesChanged = Signal.new() :: Types.Signal<Player, { number }>

local EMPTY: Decisions = table.freeze({
	Granted = table.freeze({} :: { [number]: true }),
	Revoked = table.freeze({} :: { [number]: true }),
})
local known: { [number]: Decisions } = {} -- UserId -> last decisions seen for a player in this server
local started = false

-- Game pass ids come as decimal strings; numbers are accepted too.
local function parsePassId(raw: any): number?
	local id: number? = nil
	if type(raw) == "string" and string.match(raw, "^%d+$") then
		id = tonumber(raw)
	elseif type(raw) == "number" then
		id = raw
	end
	if id and id > 0 and id % 1 == 0 and id < 2 ^ 53 then
		return id
	end
	return nil
end

local function parseIds(raw: any): { [number]: true }
	local ids: { [number]: true } = {}
	if type(raw) == "table" then
		for _, value in raw do
			local id = parsePassId(value)
			if id then
				ids[id] = true
			end
		end
	end
	return table.freeze(ids)
end

local function parseDecisions(raw: any): Decisions?
	if type(raw) ~= "table" then
		return nil
	end
	local decisions: Decisions = {
		Granted = parseIds(raw.granted),
		Revoked = parseIds(raw.revoked),
	}
	return table.freeze(decisions)
end

local function decisionOf(decisions: Decisions, gamePassId: number): Decision?
	if decisions.Granted[gamePassId] then
		return "granted"
	elseif decisions.Revoked[gamePassId] then
		return "revoked"
	end
	return nil
end

-- Pass ids whose decision differs between two answers, sorted.
local function changedPasses(previous: Decisions, current: Decisions): { number }
	local seen: { [number]: true } = {}
	local changed: { number } = {}
	for _, decisions in { previous, current } do
		for _, ids in { decisions.Granted, decisions.Revoked } do
			for id in ids do
				if not seen[id] then
					seen[id] = true
					if decisionOf(previous, id) ~= decisionOf(current, id) then
						table.insert(changed, id)
					end
				end
			end
		end
	end
	table.sort(changed)
	return changed
end

local function onAnswer(player: Player, ok: boolean, decisions: Decisions?, _reason: Lookups.Reason)
	local userId = player.UserId
	if not ok then
		-- Meanwhile the game gets Roblox's answer, as if RoVision had no decisions; when the API answers with
		-- some, GamePassesChanged fires for them.
		if known[userId] == nil then
			known[userId] = EMPTY
		end
		return
	end
	local previous = known[userId]
	local current = decisions or EMPTY
	known[userId] = current
	if previous == nil then
		return -- the first answer for this player
	end
	local changed = changedPasses(previous, current)
	if #changed == 0 then
		return
	end
	Log.Debug(`{player.Name} ({userId}) game pass transfers changed: {table.concat(changed, ", ")}`)
	GamePasses.GamePassesChanged:Fire(player, changed)
end

local config: Lookups.Config<Decisions> = {
	Name = "Game pass check",
	Path = CHECK_PATH,
	Field = "passes",
	Parse = parseDecisions,
	FailureNote = "Until it responds, UserOwnsGamePassAsync gives Roblox's answer without RoVision transfers.",
	OnAnswer = onAnswer,
}
local lookup: Lookups.Lookup<Decisions> = Lookups.new(config)

-- Positive whole number (or its decimal string, as MarketplaceService accepts), or nil.
function GamePasses.NormalizeId(raw: any): number?
	return parsePassId(raw)
end

--[[
	Yields. Whether the user owns the game pass: a RoVision transfer to them -> true, away from them -> false,
	otherwise MarketplaceService:UserOwnsGamePassAsync (its errors propagate, as with the original).
	Studio test players and an unreachable API get Roblox's answer.
]]
function GamePasses.UserOwnsGamePassAsync(userId: number, gamePassId: number): boolean
	if userId > 0 then
		local ok, decisions = lookup.Check(userId)
		if not ok then
			Log.WarnThrottled(
				"passes-unknown",
				60,
				`UserOwnsGamePassAsync: game pass transfers of {userId} are unknown (the RoVision API can't be `
					.. "reached), so Roblox's answer is used."
			)
		elseif decisions then
			local decision = decisionOf(decisions, gamePassId)
			if decision then
				return decision == "granted"
			end
		end
	end
	return MarketplaceService:UserOwnsGamePassAsync(userId, gamePassId)
end

-- The game pass transfers of these users changed on the site (a message from Live).
function GamePasses.Changed(userIds: { number })
	lookup.Changed(userIds)
end

function GamePasses.Start()
	if started then
		return
	end
	started = true
	Players.PlayerRemoving:Connect(function(player)
		known[player.UserId] = nil
	end)
end

return GamePasses
