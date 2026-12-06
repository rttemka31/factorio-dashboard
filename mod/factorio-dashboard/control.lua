-- Periodically dumps production, power and research statistics to script-output/dashboard/stats.json

local OUTPUT_FILE = "dashboard/stats.json"
local INTERVAL = 300       -- ticks (5 s): fast pass (1-minute rates, research) and file write
local SLOW_INTERVAL = 1800 -- ticks (30 s): 10-minute and 1-hour rates change slowly
local SCAN_INTERVAL = 3600 -- ticks (60 s): rescan electric poles and generators

local PERIODS = {
  m1 = defines.flow_precision_index.one_minute,
  m10 = defines.flow_precision_index.ten_minutes,
  h1 = defines.flow_precision_index.one_hour,
}
local GENERATOR_TYPES = {"generator", "burner-generator", "fusion-generator"}

-- Non-persistent cache, rebuilt after loading a save. It only feeds the output file,
-- never game state, so it can't cause desyncs.
--   surfaces[name] = {items = {}, fluids = {}, power = {}}
--   scan[surface_index] = {poles = {network_id = pole}, capacity = W, solar = W}
local cache = {surfaces = {}, scan = {}}

-- item name -> {group, subgroup, machine_only}; prototypes don't change while the game runs
local item_groups = {}
local machine_only -- item name -> true when no recipe for it can be crafted by hand

-- Things the player can pick up or mine by hand: ores, trees, rocks, fish, plants
local HAND_MINABLE_TYPES = {["resource"] = true, ["tree"] = true, ["simple-entity"] = true, ["fish"] = true, ["plant"] = true}

-- An item is "machine only" if some recipe makes it, but none of those recipes
-- is in a crafting category the player character can handcraft, and it can't be
-- mined by hand either (Space Age crushes asteroids into ores, but ores are still hand-minable)
local function build_machine_only()
  local character = prototypes.entity["character"]
  local hand = character and character.crafting_categories or {}
  local made, handmade = {}, {}

  for _, entity in pairs(prototypes.entity) do
    local mining = HAND_MINABLE_TYPES[entity.type] and entity.mineable_properties
    if mining and mining.minable and not mining.fluid_amount then
      for _, product in pairs(mining.products or {}) do
        if product.type == "item" then handmade[product.name] = true end
      end
    end
  end

  for _, recipe in pairs(prototypes.recipe) do
    if not recipe.hidden then
      local by_hand = not recipe.hidden_from_player_crafting and hand[recipe.category] or false
      if not by_hand and not recipe.hidden_from_player_crafting then
        for _, category in ipairs(recipe.additional_categories or {}) do
          if hand[category] then by_hand = true end
        end
      end
      for _, product in pairs(recipe.products) do
        if product.type == "item" then
          made[product.name] = true
          if by_hand then handmade[product.name] = true end
        end
      end
    end
  end

  machine_only = {}
  for name in pairs(made) do
    if not handmade[name] then machine_only[name] = true end
  end
end

local function item_group(name)
  local entry = item_groups[name]
  if not entry then
    if not machine_only then build_machine_only() end
    local proto = prototypes.item[name]
    entry = proto and {proto.group.name, proto.subgroup.name} or {"other", "other"}
    entry[3] = machine_only[name] or false
    item_groups[name] = entry
  end
  return entry
end

local function unlocked_qualities(force)
  local list = {}
  for name in pairs(prototypes.quality) do
    if force.is_quality_unlocked(name) then list[#list + 1] = name end
  end
  return list
end

-- Flow for one prototype, summed over the given qualities (nil = no quality, e.g. fluids)
local function flow(stats, name, category, precision, qualities)
  if not qualities then
    return stats.get_flow_count{name = name, category = category, precision_index = precision}
  end
  local total = 0
  for _, quality in ipairs(qualities) do
    total = total + stats.get_flow_count{
      name = {name = name, quality = quality}, category = category, precision_index = precision,
    }
  end
  return total
end

-- Writes {produced, consumed} per minute into target[name][key]; drops entries that went to zero
local function update_rates(target, stats, key, precision, qualities)
  for _, entry in pairs(target) do entry[key] = nil end

  local names = {}
  for name in pairs(stats.input_counts) do names[name] = true end
  for name in pairs(stats.output_counts) do names[name] = true end
  for name in pairs(names) do
    local produced = flow(stats, name, "input", precision, qualities)
    local consumed = flow(stats, name, "output", precision, qualities)
    if produced > 0 or consumed > 0 then
      target[name] = target[name] or {}
      target[name][key] = {produced, consumed}
    end
  end

  for name, entry in pairs(target) do
    if next(entry) == nil then target[name] = nil end
  end
end

-- Finds one pole per electric network and sums the max output of generators
local function scan_surface(surface, force)
  local poles = {}
  for _, pole in pairs(surface.find_entities_filtered{type = "electric-pole", force = force}) do
    local id = pole.electric_network_id
    if id and not poles[id] then poles[id] = pole end
  end

  local capacity, solar = 0, 0
  for _, gen in pairs(surface.find_entities_filtered{type = GENERATOR_TYPES, force = force}) do
    local proto = gen.prototype
    local max = gen.type == "fusion-generator"
      and proto.get_max_energy_production(gen.quality)
      or proto.get_max_power_output(gen.quality)
    capacity = capacity + (max or 0) * 60
  end
  for _, panel in pairs(surface.find_entities_filtered{type = "solar-panel", force = force}) do
    solar = solar + panel.prototype.get_max_energy_production(panel.quality) * 60
  end

  cache.scan[surface.index] = {poles = poles, capacity = capacity, solar = solar}
end

-- Statistics objects of all live electric networks on a surface
local function network_stats(surface)
  local list, seen = {}, {}
  local scan = cache.scan[surface.index]
  if scan then
    for _, pole in pairs(scan.poles) do
      local id = pole.valid and pole.electric_network_id
      if id and not seen[id] then
        seen[id] = true
        list[#list + 1] = pole.electric_network_statistics
      end
    end
  end
  if surface.has_global_electric_network then
    list[#list + 1] = surface.global_electric_network_statistics
  end
  return list
end

-- Power in watts for one period: totals plus per-entity breakdown.
-- For electric networks "input" is consumption and "output" is production (the opposite
-- of item statistics). Values are per tick, hence * 60.
local function power_for_period(list, precision, qualities)
  local result = {p = 0, c = 0, producers = {}, consumers = {}}
  for _, stats in ipairs(list) do
    for name in pairs(stats.input_counts) do
      local w = flow(stats, name, "input", precision, qualities) * 60
      result.consumers[name] = (result.consumers[name] or 0) + w
      result.c = result.c + w
    end
    for name in pairs(stats.output_counts) do
      local w = flow(stats, name, "output", precision, qualities) * 60
      result.producers[name] = (result.producers[name] or 0) + w
      result.p = result.p + w
    end
  end
  return result
end

local function surface_cache(surface)
  local entry = cache.surfaces[surface.name]
  if not entry then
    entry = {items = {}, fluids = {}, power = {}}
    cache.surfaces[surface.name] = entry
  end
  return entry
end

local function update_period(force, key)
  local precision = PERIODS[key]
  local qualities = unlocked_qualities(force)
  for _, surface in pairs(game.surfaces) do
    local entry = surface_cache(surface)
    update_rates(entry.items, force.get_item_production_statistics(surface), key, precision, qualities)
    update_rates(entry.fluids, force.get_fluid_production_statistics(surface), key, precision, nil)

    local list = network_stats(surface)
    if #list > 0 then
      entry.power[key] = power_for_period(list, precision, qualities)
      if key == "m1" then
        local now = power_for_period(list, defines.flow_precision_index.five_seconds, qualities)
        local scan = cache.scan[surface.index]
        entry.power.now = {now.p, now.c}
        entry.power.capacity = scan and scan.capacity or 0
        entry.power.solar = scan and scan.solar or 0
      end
    else
      entry.power = {}
    end
  end
end

local function collect_research(force)
  local tech = force.current_research
  if not tech then return nil end

  local ingredients = {}
  for _, ingredient in pairs(tech.research_unit_ingredients) do
    ingredients[#ingredients + 1] = {name = ingredient.name, amount = ingredient.amount}
  end
  local queue = {}
  for i, queued in ipairs(force.research_queue or {}) do
    if i > 1 then queue[#queue + 1] = {name = queued.name, level = queued.level} end
    if #queue >= 5 then break end
  end

  return {
    name = tech.name,
    level = tech.level,
    progress = force.research_progress,
    units = tech.research_unit_count,
    ingredients = ingredients,
    queue = queue,
  }
end

local function write_file(force)
  local surfaces, groups = {}, {}
  for _, surface in pairs(game.surfaces) do
    local entry = cache.surfaces[surface.name]
    if entry and (next(entry.items) or next(entry.fluids) or next(entry.power)) then
      surfaces[surface.name] = entry
      for name in pairs(entry.items) do groups[name] = item_group(name) end
    end
  end
  local data = {tick = game.tick, research = collect_research(force), surfaces = surfaces, groups = groups}
  helpers.write_file(OUTPUT_FILE, helpers.table_to_json(data), false)
end

script.on_event(defines.events.on_tick, function(event)
  local force = game.forces["player"]
  if not force then return end
  local tick = event.tick

  -- Right after loading a save the cache is empty: fill everything at once
  if not cache.ready then
    for _, surface in pairs(game.surfaces) do scan_surface(surface, force) end
    for key in pairs(PERIODS) do update_period(force, key) end
    write_file(force)
    cache.ready = true
    return
  end

  if tick % SCAN_INTERVAL == 50 then
    for _, surface in pairs(game.surfaces) do scan_surface(surface, force) end
  end

  if tick % INTERVAL == 0 then
    update_period(force, "m1")
    write_file(force)
  elseif tick % SLOW_INTERVAL == 100 then
    update_period(force, "m10")
  elseif tick % SLOW_INTERVAL == 200 then
    update_period(force, "h1")
  end
end)
