-- Taking several promotions with one click (unit view). For a card further
-- down the tree, find the fewest promotions the unit still needs to reach it
-- and an order the game accepts. When different sets of promotions are equally
-- short, each is an option and the player picks one: with two, by clicking the
-- card's top or bottom half.
--
-- Acquisition follows the graph's metadata: the required (AND) prerequisite and
-- one of the alternative (OR) prerequisites, as in PromotionClassPlanner.

local MAX_WAYS = 64

local function keyOf(set)
  local names = {}
  for name in pairs(set) do
    names[#names + 1] = name
  end
  table.sort(names)
  return table.concat(names, ","), #names
end

local function union(a, b)
  local set = {}
  for name in pairs(a) do
    set[name] = true
  end
  for name in pairs(b) do
    set[name] = true
  end
  return set
end

-- Every distinct set of promotions still to take that ends with promotionType
-- (itself included); nil when it cannot be reached. Held promotions cost
-- nothing; a promotion outside the drawn tree counts only if held, and one
-- the unit could not take even with its prerequisites (isOpen) not at all.
local function waysTo(graph, promotionType, isHeld, isOpen, memo, visiting)
  if isHeld(promotionType) then
    return { {} }
  end
  local node = graph.nodes[promotionType]
  if not node or not isOpen(promotionType) then
    return nil
  end
  if memo[promotionType] ~= nil then
    return memo[promotionType] or nil
  end
  if visiting[promotionType] then
    return nil
  end
  visiting[promotionType] = true

  local base = { {} }
  if node.requiredPrereq then
    base = waysTo(graph, node.requiredPrereq, isHeld, isOpen, memo, visiting)
  end
  local alternatives = { {} }
  local orPrereqs = node.orPrereqs or {}
  if base and #orPrereqs > 0 then
    alternatives = {}
    for _, prerequisite in ipairs(orPrereqs) do
      for _, way in ipairs(waysTo(graph, prerequisite, isHeld, isOpen, memo, visiting) or {}) do
        alternatives[#alternatives + 1] = way
      end
    end
  end

  local result, seen = {}, {}
  if base then
    for _, required in ipairs(base) do
      for _, alternative in ipairs(alternatives) do
        local set = union(required, alternative)
        set[promotionType] = true
        local key, size = keyOf(set)
        if not seen[key] then
          seen[key] = true
          result[#result + 1] = { set = set, key = key, size = size }
        end
      end
    end
  end
  -- Keep the shortest ways when an unusual tree branches too much.
  table.sort(result, function(a, b)
    if a.size ~= b.size then
      return a.size < b.size
    end
    return a.key < b.key
  end)
  local ways = {}
  for i = 1, math.min(#result, MAX_WAYS) do
    ways[i] = result[i].set
  end
  visiting[promotionType] = nil
  memo[promotionType] = #ways > 0 and ways or false
  return #ways > 0 and ways or nil
end

local function satisfied(graph, promotionType, has)
  local node = graph.nodes[promotionType]
  if node.requiredPrereq and not has(node.requiredPrereq) then
    return false
  end
  local orPrereqs = node.orPrereqs or {}
  if #orPrereqs == 0 then
    return true
  end
  for _, prerequisite in ipairs(orPrereqs) do
    if has(prerequisite) then
      return true
    end
  end
  return false
end

-- The steps of one way in an order the game accepts: each step's
-- prerequisites are held or taken earlier. The first step is one the game
-- offers now (canTakeNow); later ties go by tree order. nil if none fits.
local function orderSteps(graph, way, isHeld, canTakeNow)
  local position = {}
  for i, name in ipairs(graph.order) do
    position[name] = i
  end
  local taken, steps = {}, {}
  local function has(name)
    return taken[name] or isHeld(name)
  end
  local remaining = {}
  for name in pairs(way) do
    remaining[#remaining + 1] = name
  end
  table.sort(remaining, function(a, b)
    return (position[a] or 0) < (position[b] or 0)
  end)
  while #remaining > 0 do
    local pick
    for i, name in ipairs(remaining) do
      if satisfied(graph, name, has) and (#steps > 0 or canTakeNow(name)) then
        pick = i
        break
      end
    end
    if not pick then
      return nil
    end
    local name = table.remove(remaining, pick)
    taken[name] = true
    steps[#steps + 1] = name
  end
  return steps
end


-- Returns nil when target is held or cannot be reached, otherwise
--   { count = n, options = { { steps = { ... } }, ... } }
-- one option per shortest way the unit can start now, its steps in an order
-- the game accepts. isHeld(type) says whether the unit has a promotion;
-- canTakeNow(type) whether the game offers it right now; isOpen(type), if
-- given, whether it could take it once its prerequisites are held (its tech
-- researched, for one).
function PromotionPathPlan(graph, target, isHeld, canTakeNow, isOpen)
  if not graph or not graph.nodes or not graph.nodes[target] or isHeld(target) then
    return nil
  end
  local ways = waysTo(graph, target, isHeld, isOpen or function()
    return true
  end, {}, {})
  if not ways then
    return nil
  end
  local shortest, count = {}, nil
  for _, way in ipairs(ways) do
    local _, size = keyOf(way)
    if not count or size < count then
      shortest, count = { way }, size
    elseif size == count then
      shortest[#shortest + 1] = way
    end
  end
  local options = {}
  for _, way in ipairs(shortest) do
    local steps = orderSteps(graph, way, isHeld, canTakeNow)
    if steps then
      options[#options + 1] = { steps = steps }
    end
  end
  if #options == 0 then
    return nil
  end
  return { count = count, options = options }
end

-- The cards and pipes one option passes through, for the hover highlight:
-- every promotion it takes, and each edge into one of them from a promotion
-- that is held or also taken.
function PromotionPathHighlight(graph, steps, isHeld)
  local cards, edges, set = {}, {}, {}
  for _, name in ipairs(steps) do
    set[name] = true
  end
  for _, name in ipairs(steps) do
    cards[name] = true
    for _, parent in ipairs(graph.nodes[name].parents or {}) do
      if set[parent] or isHeld(parent) then
        edges[parent .. "\001" .. name] = true
      end
    end
  end
  return cards, edges
end

-- How many promotions the unit can take right now: its XP covers each further
-- level's threshold (CvUnit::experienceNeeded). 0 when no promotion is ready;
-- 1 if the formula disagrees with the game's own threshold.
function PromotionPathTakeableCount(liveUnit)
  if not (liveUnit.IsPromotionReady and liveUnit:IsPromotionReady()) then
    return 0
  end
  local level, xp = liveUnit:GetLevel(), liveUnit:GetExperience()
  local p = PromotionClassPlanner.ExperienceParameters(liveUnit:GetOwner())
  local function needed(atLevel)
    return PromotionClassPlanner.ExperienceRequired(
      atLevel,
      p.baseXP,
      p.playerModifier,
      p.gameSpeedPercent
    )
  end
  if needed(level) ~= liveUnit:ExperienceNeeded() then
    return 1
  end
  local count = 0
  while count < 30 and needed(level + count) <= xp do
    count = count + 1
  end
  return math.max(count, 1)
end

-- Unit view, when a promotion is ready: for each locked card the unit can
-- reach through several promotions, { plan, far } if it lacks the XP for all
-- of them, else { plan, options } with each option's `cards` and `edges` for
-- the hover. One option is taken with a click on the card; two (every
-- ambiguous card in Vox Populi) with a click on the card's top or bottom
-- half, once PromotionPathOrderOptions has put the upper path first. More
-- are only shown, and left to the player.
function PromotionPathPreviews(graph, liveUnit)
  local previews = {}
  local budget = PromotionPathTakeableCount(liveUnit)
  if budget < 1 then
    return previews
  end
  local held, available = {}, {}
  local function isHeld(promotionType)
    if held[promotionType] == nil then
      local promotion = GameInfo.UnitPromotions[promotionType]
      held[promotionType] = (promotion and HasPromotion(liveUnit, promotion.ID)) and true or false
    end
    return held[promotionType]
  end
  local function canTakeNow(promotionType)
    if available[promotionType] == nil then
      local promotion = GameInfo.UnitPromotions[promotionType]
      available[promotionType] = (promotion and CanAcquirePromotion(liveUnit, promotion.ID))
          and true
        or false
    end
    return available[promotionType]
  end
  -- What taking the prerequisites cannot change: the promotion's tech, and
  -- whether this unit may have it at all. CanAcquirePromotion checks these
  -- too, but only once the prerequisites are held.
  local open = {}
  local team = Teams[liveUnit:GetTeam()]
  local function isOpen(promotionType)
    if open[promotionType] == nil then
      local promotion = GameInfo.UnitPromotions[promotionType]
      local tech = promotion and promotion.TechPrereq and GameInfo.Technologies[promotion.TechPrereq]
      open[promotionType] = promotion ~= nil
        and not (tech and not team:IsHasTech(tech.ID))
        and not (liveUnit.IsPromotionValid and not liveUnit:IsPromotionValid(promotion.ID))
    end
    return open[promotionType]
  end
  for _, promotionType in ipairs(graph.order) do
    if not isHeld(promotionType) and not canTakeNow(promotionType) then
      local plan = PromotionPathPlan(graph, promotionType, isHeld, canTakeNow, isOpen)
      if plan and plan.count > 1 then
        local preview = { plan = plan, budget = budget }
        if plan.count > budget then
          preview.far = true
        else
          preview.options = plan.options
          for _, option in ipairs(preview.options) do
            option.cards, option.edges = PromotionPathHighlight(graph, option.steps, isHeld)
          end
          preview.take = #preview.options <= 2
        end
        previews[promotionType] = preview
      end
    end
  end
  return previews
end

-- Puts the upper path first in each two-path preview: the one whose own
-- cards (those the other path skips) sit higher, then further left.
-- positionOf(type) returns a card's x, y, or nil if it is not drawn.
function PromotionPathOrderOptions(previews, positionOf)
  for _, preview in pairs(previews) do
    local options = preview.options
    if options and #options == 2 then
      local function centre(option, other)
        local sx, sy, n = 0, 0, 0
        for name in pairs(option.cards) do
          if not other.cards[name] then
            local x, y = positionOf(name)
            if x then
              sx, sy, n = sx + x, sy + y, n + 1
            end
          end
        end
        if n == 0 then
          return 0, 0
        end
        return sx / n, sy / n
      end
      local ax, ay = centre(options[1], options[2])
      local bx, by = centre(options[2], options[1])
      if by < ay or (by == ay and bx < ax) then
        options[1], options[2] = options[2], options[1]
      end
    end
  end
end

local function stepNames(steps)
  local names = {}
  for i, step in ipairs(steps) do
    local promotion = GameInfo.UnitPromotions[step]
    names[i] = promotion and Locale.ConvertTextKey(promotion.Description) or step
  end
  return table.concat(names, ", ")
end

-- The tooltip line a preview adds to its card.
function PromotionPathTooltip(preview)
  local plan = preview.plan
  if preview.far then
    return Locale.ConvertTextKey("TXT_KEY_PROMO_PATH_FAR", plan.count, preview.budget)
  elseif #preview.options == 1 then
    return Locale.ConvertTextKey(
      "TXT_KEY_PROMO_PATH_TAKE",
      plan.count,
      stepNames(preview.options[1].steps)
    )
  elseif #preview.options == 2 then
    return Locale.ConvertTextKey(
      "TXT_KEY_PROMO_PATH_TWO",
      plan.count,
      stepNames(preview.options[1].steps),
      stepNames(preview.options[2].steps)
    )
  end
  return Locale.ConvertTextKey("TXT_KEY_PROMO_PATH_CHOOSE", plan.count)
end

-- A multi-pick in progress: { unitID, turn, steps = { promotion IDs }, nextStep }.
-- The game takes one promotion per action and checks it against the unit as
-- it is, so each step is sent once a unit-info refresh shows the previous one
-- has landed. Another promotion click, closing the tree, another unit or a
-- new turn drops it.
local pending = nil

function PromotionPathCancel()
  pending = nil
end

-- Call on every unit-info refresh with the selected unit.
function PromotionPathAdvance(liveUnit)
  local path = pending
  if not path then
    return
  end
  if not liveUnit or liveUnit:GetID() ~= path.unitID or Game.GetGameTurn() ~= path.turn then
    pending = nil
    return
  end
  local sent = path.steps[path.nextStep - 1]
  if sent and not HasPromotion(liveUnit, sent) then
    return -- still on its way
  end
  local promotionID = path.steps[path.nextStep]
  if not promotionID or not CanAcquirePromotion(liveUnit, promotionID) then
    pending = nil
    return
  end
  path.nextStep = path.nextStep + 1
  if path.nextStep > #path.steps then
    pending = nil
  end
  Game.HandleAction(GetActionForPromotion(promotionID))
end

-- Starts taking `steps` (promotion types, in order) for the selected unit.
function PromotionPathStart(liveUnit, steps)
  local ids = {}
  for i, step in ipairs(steps) do
    ids[i] = GameInfo.UnitPromotions[step].ID
  end
  pending = { unitID = liveUnit:GetID(), turn = Game.GetGameTurn(), steps = ids, nextStep = 1 }
  PromotionPathAdvance(liveUnit)
end
