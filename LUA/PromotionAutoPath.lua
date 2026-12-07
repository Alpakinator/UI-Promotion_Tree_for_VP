-- Auto-promotion paths. In the class view the player can set, for each class
-- tree, the order in which its units take promotions. A unit with a
-- promotion ready then takes the first promotion on its class's path that it
-- does not hold and can take now, so a unique unit born with a promotion on the
-- path goes on to the next one. Off until a path is set; paths belong to one
-- game and player and are kept in the save (Modding.OpenSaveData).

PromotionAutoPath = PromotionAutoPath or {}
local AutoPath = PromotionAutoPath

local TABLE = "PromotionTree_AutoPaths"
local MAX_STEPS_AT_ONCE = 30

-- Saved paths: [playerID][classKey] = { promotion types in order }.
local paths = nil
local classKeyOfUnitType = nil

local function saveDataQuery()
  return Modding.OpenSaveData().Query
end

local function quoted(text)
  return "'" .. tostring(text):gsub("'", "''") .. "'"
end

local function tableExists(DBQuery)
  for row in DBQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name = '" .. TABLE .. "'") do
    if row.name then
      return true
    end
  end
  return false
end

local function load()
  if paths then
    return paths
  end
  paths = {}
  local ok, err = pcall(function()
    local DBQuery = saveDataQuery()
    if not tableExists(DBQuery) then
      return
    end
    for row in DBQuery("SELECT Player, ClassKey, Path FROM " .. TABLE) do
      local player = tonumber(row.Player)
      local types = {}
      for promotionType in tostring(row.Path):gmatch("[^,]+") do
        if GameInfo.UnitPromotions[promotionType] then
          types[#types + 1] = promotionType
        end
      end
      if player and #types > 0 then
        paths[player] = paths[player] or {}
        paths[player][row.ClassKey] = types
      end
    end
  end)
  if not ok then
    print("Promotion Tree auto-promotion: could not read the saved paths: " .. tostring(err))
  end
  return paths
end

-- The saved path of a class tree, or nil when auto-promotion is off for it.
function AutoPath.Get(playerID, classKey)
  local byClass = load()[playerID]
  return byClass and byClass[classKey] or nil
end

function AutoPath.HasAny(playerID)
  return next(load()[playerID] or {}) ~= nil
end

-- Saves a class tree's path; an empty one turns auto-promotion off for it.
function AutoPath.Set(playerID, classKey, types)
  load()
  paths[playerID] = paths[playerID] or {}
  local copy = {}
  for i, promotionType in ipairs(types or {}) do
    copy[i] = promotionType
  end
  paths[playerID][classKey] = #copy > 0 and copy or nil
  local ok, err = pcall(function()
    local DBQuery = saveDataQuery()
    if not tableExists(DBQuery) then
      for _ in
        DBQuery(
          "CREATE TABLE "
            .. TABLE
            .. " (Player INTEGER NOT NULL, ClassKey TEXT NOT NULL, Path TEXT NOT NULL, PRIMARY KEY (Player, ClassKey))"
        )
      do
      end
    end
    local where = " WHERE Player = " .. math.floor(playerID) .. " AND ClassKey = " .. quoted(classKey)
    for _ in DBQuery("DELETE FROM " .. TABLE .. where) do
    end
    if #copy > 0 then
      for _ in
        DBQuery(
          "INSERT INTO "
            .. TABLE
            .. " (Player, ClassKey, Path) VALUES ("
            .. math.floor(playerID)
            .. ", "
            .. quoted(classKey)
            .. ", "
            .. quoted(table.concat(copy, ","))
            .. ")"
        )
      do
      end
    end
  end)
  if not ok then
    print("Promotion Tree auto-promotion: could not save the path: " .. tostring(err))
  end
end

-- The class tree (catalogue key) a unit type belongs to.
function AutoPath.ClassKeyOfUnitType(unitType)
  if not classKeyOfUnitType then
    classKeyOfUnitType = {}
    for _, profile in ipairs(PromotionClassCatalog.List()) do
      for _, member in ipairs(profile.UnitTypes or { profile.UnitType }) do
        classKeyOfUnitType[member] = profile.Key
      end
    end
  end
  return classKeyOfUnitType[unitType]
end

function AutoPath.ForUnit(liveUnit)
  if not AutoPath.HasAny(liveUnit:GetOwner()) then
    return nil
  end
  local unit = GameInfo.Units[liveUnit:GetUnitType()]
  local classKey = unit and AutoPath.ClassKeyOfUnitType(unit.Type)
  return classKey and AutoPath.Get(liveUnit:GetOwner(), classKey) or nil
end

-- The promotion a unit takes next from `types`: the first it does not hold
-- and can take now. Held ones (free promotions included) and ones it cannot
-- take, such as another branch's, are passed over. nil when none is left.
function AutoPath.Next(liveUnit, types)
  for _, promotionType in ipairs(types or {}) do
    local promotion = GameInfo.UnitPromotions[promotionType]
    if
      promotion
      and not liveUnit:IsHasPromotion(promotion.ID)
      and liveUnit:CanPromote(promotion.ID, -1)
    then
      return promotion.ID
    end
  end
  return nil
end

-- Single player and hotseat: the unit takes every promotion its XP pays for
-- along its path, at once.
function AutoPath.PromoteUnit(liveUnit)
  local types = AutoPath.ForUnit(liveUnit)
  if not types then
    return 0
  end
  local taken = 0
  while taken < MAX_STEPS_AT_ONCE and liveUnit:IsPromotionReady() do
    local promotionID = AutoPath.Next(liveUnit, types)
    if not promotionID then
      break
    end
    liveUnit:Promote(promotionID, -1)
    if not liveUnit:IsHasPromotion(promotionID) then
      break
    end
    taken = taken + 1
  end
  return taken
end

-- Single player and hotseat, on the player's own turn: every unit with a
-- promotion ready, except skipUnitID (the one open in the tree, whose
-- promotions the player is choosing by hand).
function AutoPath.PromoteAll(playerID, skipUnitID)
  local player = Players[playerID]
  if not player or not player:IsTurnActive() or not AutoPath.HasAny(playerID) then
    return 0
  end
  local taken = 0
  for liveUnit in player:Units() do
    if liveUnit:GetID() ~= skipUnitID and liveUnit:IsPromotionReady() then
      taken = taken + AutoPath.PromoteUnit(liveUnit)
    end
  end
  return taken
end

-- Network multiplayer: a promotion is an action on the selected unit, one at
-- a time, so the selected unit takes the next step whenever it is refreshed.
local sent = nil -- { unitID, promotionID, turn }
function AutoPath.PromoteSelected(liveUnit)
  if not liveUnit or not liveUnit:IsPromotionReady() then
    return
  end
  local types = AutoPath.ForUnit(liveUnit)
  if not types then
    return
  end
  local turn = Game.GetGameTurn()
  if
    sent
    and sent.unitID == liveUnit:GetID()
    and sent.turn == turn
    and not liveUnit:IsHasPromotion(sent.promotionID)
  then
    return -- still on its way
  end
  local promotionID = AutoPath.Next(liveUnit, types)
  if not promotionID then
    return
  end
  local action = GetActionForPromotion(promotionID)
  if action and Game.CanHandleAction(action) then
    sent = { unitID = liveUnit:GetID(), promotionID = promotionID, turn = turn }
    Game.HandleAction(action)
  end
end

-- Editing a path in the class view: a class planner (which keeps every
-- choice legal) plus the order of the choices.
function AutoPath.NewPlan(graph, types)
  local plan = PromotionClassPlanner.New(graph)
  plan.sequence = {}
  for _, promotionType in ipairs(types or {}) do
    if PromotionClassPlanner.CanChoose(plan, promotionType) then
      PromotionClassPlanner.Toggle(plan, promotionType)
      plan.sequence[#plan.sequence + 1] = promotionType
    end
  end
  return plan
end

-- Adds a promotion the path can take next to its end, or removes a chosen
-- one with every later choice that needed it. Returns whether it changed.
function AutoPath.Toggle(plan, promotionType)
  local changed = PromotionClassPlanner.Toggle(plan, promotionType)
  if not changed then
    return false
  end
  if plan.selected[promotionType] then
    plan.sequence[#plan.sequence + 1] = promotionType
    return true
  end
  -- A kept step may now rest on another alternative prerequisite chosen
  -- after it: keep the order, but move each step behind what it needs.
  local remaining = {}
  for _, chosen in ipairs(plan.sequence) do
    if plan.selected[chosen] then
      remaining[#remaining + 1] = chosen
    end
  end
  local placed = PromotionClassPlanner.New(plan.graph)
  local sequence = {}
  while #remaining > 0 do
    local pick
    for i, chosen in ipairs(remaining) do
      if PromotionClassPlanner.CanChoose(placed, chosen) then
        pick = i
        break
      end
    end
    if not pick then
      break -- cannot happen: the planner keeps only steps it can reach
    end
    local chosen = table.remove(remaining, pick)
    PromotionClassPlanner.Toggle(placed, chosen)
    sequence[#sequence + 1] = chosen
  end
  plan.sequence = sequence
  return true
end

function AutoPath.Reset(plan)
  PromotionClassPlanner.Reset(plan)
  plan.sequence = {}
end
