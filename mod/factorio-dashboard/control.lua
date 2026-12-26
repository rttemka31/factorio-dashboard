-- Periodically dumps production, power, research, machine and enemy statistics to
-- script-output/dashboard/stats.json, where the dashboard server picks them up. Things that
-- rarely change (recipes, item groups) go to recipes.json.
--
-- Everything lives in a non-persistent cache that is rebuilt after loading a save. It only
-- feeds the output file, never game state, so it can't cause desyncs. Work is spread over
-- ticks: one job (one surface and one period, or one stripe of a search) per tick, and
-- machines are checked in small batches.

local OUTPUT_FILE = "dashboard/stats.json"
local RECIPES_FILE = "dashboard/recipes.json"
local SLOW_INTERVAL = 1800     -- ticks (30 s): 10-minute and 1-hour rates change slowly
local SCAN_INTERVAL = 3600     -- ticks (60 s): find poles, generators, accumulators and machines again
local STRIPE = 128             -- tiles: height of the area searched in one tick
local MARGIN = 32              -- tiles searched around the known area of the base
local MACHINE_PASS = 600       -- ticks (10 s) between two checks of all machines
local MACHINE_BATCH = 100      -- machines checked per tick
local MACHINE_WINDOW = 6       -- checks averaged together (6 x 10 s = 1 minute)
local MISSING_SAMPLE = 3       -- waiting machines of each recipe that are checked for missing ingredients
local ACCUMULATOR_SAMPLE = 100 -- accumulators the charge is read from
local ATTACK_GAP = 3600        -- ticks without losses after which the next loss starts a new attack
local LOSS_WINDOW = 216000     -- ticks (1 hour) of losses to remember

local SETTING_INTERVAL = "factorio-dashboard-update-interval"
local SETTING_MACHINES = "factorio-dashboard-machine-status"

local PERIODS = {
  m1 = defines.flow_precision_index.one_minute,
  m10 = defines.flow_precision_index.ten_minutes,
  h1 = defines.flow_precision_index.one_hour,
}
local PERIOD_TICKS = {m1 = 3600, m10 = 36000, h1 = 216000}
local IS_GENERATOR = {["generator"] = true, ["burner-generator"] = true, ["fusion-generator"] = true}
local SCAN_TYPES = {
  "electric-pole", "solar-panel", "accumulator", "generator", "burner-generator", "fusion-generator",
  "assembling-machine", "furnace", "rocket-silo", "mining-drill", "lab",
}

-- Machine status -> dashboard column: w = working, i = waiting for ingredients, o = output full,
-- p = no power or fuel. Everything else (no recipe, disabled by circuit...) goes to x.
local STATUS_COLUMN = {}
for column, names in pairs({
  w = {"working", "normal", "preparing_rocket_for_launch", "launching_rocket"},
  i = {"no_ingredients", "item_ingredient_shortage", "fluid_ingredient_shortage", "no_input_fluid", "low_input_fluid",
       "missing_required_fluid", "missing_science_packs", "waiting_for_source_items", "no_minable_resources"},
  o = {"full_output", "not_enough_space_in_output", "full_burnt_result_output", "waiting_for_space_in_destination"},
  p = {"no_power", "low_power", "no_fuel", "not_plugged_in_electric_network", "recharging_after_power_outage"},
}) do
  for _, name in ipairs(names) do
    local status = defines.entity_status[name]
    if status then STATUS_COLUMN[status] = column end
  end
end

--   surfaces[name] = {items, fluids, power, machines, enemy} -- what goes into the file
--   scan[surface_index] = {poles, capacity, solar, accumulators, buffer, machines, keys, speeds, outputs}
--   scanning[surface_index] = the same, while a new search is in progress
--   bounds[surface_index] = {x1, y1, x2, y2} of the base: buildings of the types searched for
--   windows[surface_index] = last MACHINE_WINDOW machine checks
--   losses[surface_name] = {ticks = {...}, attack = {start, last, count, x, y, name}}
--   groups[item_name] = {group, subgroup, machine_only} of every item seen in the statistics
--   recipes_dirty = true when recipes.json has to be written again
local cache = {
  surfaces = {}, scan = {}, scanning = {}, bounds = {}, windows = {}, losses = {}, groups = {},
  jobs = {}, job_index = 1,
}
local interval, check_machines -- from mod settings

-- Prototypes don't change while the game runs, so these are filled once
local item_groups = {}    -- item name -> {group, subgroup, machine_only}
local machine_only        -- item name -> true when no recipe for it can be crafted by hand
local output_cache = {}   -- "name" or "name/quality" -> max output of a generator in W
local is_accumulator = {} -- entity name -> boolean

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

local function accumulator_name(name)
  local result = is_accumulator[name]
  if result == nil then
    local proto = prototypes.entity[name]
    result = proto ~= nil and proto.type == "accumulator"
    is_accumulator[name] = result
  end
  return result
end

local function read_settings()
  interval = settings.global[SETTING_INTERVAL].value * 60
  check_machines = settings.global[SETTING_MACHINES].value
end

local function unlocked_qualities(force)
  local list = {}
  for name in pairs(prototypes.quality) do
    if force.is_quality_unlocked(name) then list[#list + 1] = name end
  end
  return list
end

-- The dashboard shows 1-3 digits; full doubles would only make the file bigger and slower to write
local function round(v)
  if v >= 100 or v <= -100 then return math.floor(v + 0.5) end
  return math.floor(v * 100 + 0.5) / 100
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
    local produced = round(flow(stats, name, "input", precision, qualities))
    local consumed = round(flow(stats, name, "output", precision, qualities))
    if produced > 0 or consumed > 0 then
      target[name] = target[name] or {}
      target[name][key] = {produced, consumed}
    end
  end

  for name, entry in pairs(target) do
    if next(entry) == nil then target[name] = nil end
  end
end

local function surface_entry(surface)
  local entry = cache.surfaces[surface.name]
  if not entry then
    entry = {items = {}, fluids = {}, power = {}}
    cache.surfaces[surface.name] = entry
  end
  return entry
end

-- ---------- jobs: one per tick ----------

local function push(fn, a, b)
  cache.jobs[#cache.jobs + 1] = {fn, a, b}
end

local function run_next_job()
  local job = cache.jobs[cache.job_index]
  if not job then return end
  cache.jobs[cache.job_index] = nil
  cache.job_index = cache.job_index + 1
  job[1](job[2], job[3])
end

-- ---------- searching for buildings ----------
-- A search over a whole surface walks every tree and ore tile of the explored map, which takes
-- milliseconds even when nothing is found. So only the first search after loading covers the
-- whole surface; it also finds where the base is. Later searches cover just that area (grown
-- whenever something is built) in stripes, one stripe per tick.

local function output_of(entity)
  local q = cache.qualities
  local key = (#q == 1 and q[1] == "normal") and entity.name or (entity.name .. "/" .. entity.quality.name)
  local w = output_cache[key]
  if not w then
    local proto, quality = entity.prototype, entity.quality
    if proto.type == "generator" or proto.type == "burner-generator" then
      w = (proto.get_max_power_output(quality) or 0) * 60
    else
      w = (proto.get_max_energy_production(quality) or 0) * 60
    end
    output_cache[key] = w
  end
  return w
end

local function new_scan()
  return {poles = {}, capacity = 0, solar = 0, accumulators = {}, buffer = 0, machines = {}, keys = {}, speeds = {}, outputs = {}, seen = {}}
end

local function add_entity(scan, entity)
  local id = entity.unit_number -- stripes overlap: big buildings on the border are found twice
  if id then
    if scan.seen[id] then return end
    scan.seen[id] = true
  end
  local kind = entity.type
  if kind == "electric-pole" then
    local network = entity.electric_network_id -- one pole per electric network is enough
    if network and not scan.poles[network] then scan.poles[network] = entity end
  elseif kind == "solar-panel" then
    scan.solar = scan.solar + output_of(entity)
  elseif IS_GENERATOR[kind] then
    scan.capacity = scan.capacity + output_of(entity)
  elseif kind == "accumulator" then
    -- Accumulators in one network charge together, so a sample is enough for the charge level
    if #scan.accumulators < ACCUMULATOR_SAMPLE then
      scan.accumulators[#scan.accumulators + 1] = entity
      scan.buffer = scan.buffer + (entity.electric_buffer_size or 0)
    end
  elseif check_machines then
    scan.machines[#scan.machines + 1] = entity -- keys are filled in later, while checking statuses
  end
end

local function extend_bounds(index, position)
  local b = cache.bounds[index]
  local x, y = position.x, position.y
  if not b then
    cache.bounds[index] = {x, y, x, y}
    return
  end
  if x < b[1] then b[1] = x elseif x > b[3] then b[3] = x end
  if y < b[2] then b[2] = y elseif y > b[4] then b[4] = y end
end

local function full_scan(index)
  local surface = game.surfaces[index]
  local scan = new_scan()
  for _, entity in pairs(surface.find_entities_filtered{type = SCAN_TYPES, force = cache.force}) do
    add_entity(scan, entity)
    extend_bounds(index, entity.position)
  end
  scan.seen = nil
  cache.scan[index] = scan
end

local function scan_stripe(index, area)
  local surface = game.surfaces[index]
  local scan = cache.scanning[index]
  if not (scan and surface and surface.valid) then return end
  for _, entity in pairs(surface.find_entities_filtered{area = area, type = SCAN_TYPES, force = cache.force}) do
    add_entity(scan, entity)
  end
end

local function scan_done(index)
  local scan = cache.scanning[index]
  cache.scanning[index] = nil
  if not scan then return end
  scan.seen = nil
  cache.scan[index] = scan
end

local function push_scan(index)
  local b = cache.bounds[index]
  if not b then -- nothing of ours on this surface
    cache.scan[index] = nil
    return
  end
  cache.scanning[index] = new_scan()
  local x1, x2 = b[1] - MARGIN, b[3] + MARGIN
  for y = b[2] - MARGIN, b[4] + MARGIN, STRIPE do
    push(scan_stripe, index, {{x1, y}, {x2, y + STRIPE}})
  end
  push(scan_done, index)
end

local function on_built(event)
  local entity = event.entity or event.destination
  if entity and entity.valid then extend_bounds(entity.surface.index, entity.position) end
end

local built_filters = {}
for _, t in ipairs(SCAN_TYPES) do built_filters[#built_filters + 1] = {filter = "type", type = t} end
for _, name in ipairs({
  "on_built_entity", "on_robot_built_entity", "on_space_platform_built_entity",
  "script_raised_built", "script_raised_revive", "on_entity_cloned",
}) do
  script.on_event(defines.events[name], on_built, built_filters)
end

-- ---------- rates ----------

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
      local w = math.floor(flow(stats, name, "input", precision, qualities) * 60 + 0.5)
      result.consumers[name] = (result.consumers[name] or 0) + w
      result.c = result.c + w
    end
    for name in pairs(stats.output_counts) do
      local w = math.floor(flow(stats, name, "output", precision, qualities) * 60 + 0.5)
      result.producers[name] = (result.producers[name] or 0) + w
      result.p = result.p + w
    end
  end
  return result
end

-- Charge level (0..1) and how much the accumulators are giving out right now (W)
local function accumulator_state(scan, now)
  if not scan or scan.buffer <= 0 then return nil end
  local energy = 0
  for _, acc in pairs(scan.accumulators) do
    if acc.valid then energy = energy + acc.energy end
  end
  local out = 0
  for name, w in pairs(now.producers) do
    if accumulator_name(name) then out = out + w end
  end
  return {charge = round(math.min(1, energy / scan.buffer)), out = out}
end

-- {total, by time, by pollution, by killing spawners}; nil where enemies don't evolve
local function evolution_of(surface)
  local force = game.forces["enemy"]
  if not (force and surface.planet) then return nil end
  local total = force.get_evolution_factor(surface)
  if total <= 0 then return nil end
  return {
    total,
    force.get_evolution_factor_by_time(surface),
    force.get_evolution_factor_by_pollution(surface),
    force.get_evolution_factor_by_killing_spawners(surface),
  }
end

-- Pollution emitted / absorbed per minute, evolution of the enemies
local function update_enemy(surface, entry, key, precision)
  local enemy = entry.enemy or {}
  local pollutant = surface.pollutant_type
  if pollutant then
    local stats = game.get_pollution_statistics(surface)
    local emitted, absorbed = 0, 0
    for name in pairs(stats.input_counts) do
      emitted = emitted + stats.get_flow_count{name = name, category = "input", precision_index = precision}
    end
    for name in pairs(stats.output_counts) do
      absorbed = absorbed + stats.get_flow_count{name = name, category = "output", precision_index = precision}
    end
    enemy[key] = {round(emitted), round(absorbed)}
  end

  if key == "m1" then
    enemy.pollutant = pollutant and pollutant.name or nil
    enemy.cloud = pollutant and round(surface.get_total_pollution()) or nil
    local ok, evolution = pcall(evolution_of, surface)
    enemy.evolution = ok and evolution or nil
  end
  entry.enemy = next(enemy) and enemy or nil
end

local function update_surface(index, key)
  local surface = game.surfaces[index]
  if not (surface and surface.valid) then return end
  local force = cache.force
  local precision = PERIODS[key]
  local qualities = cache.qualities
  local entry = surface_entry(surface)

  update_rates(entry.items, force.get_item_production_statistics(surface), key, precision, qualities)
  update_rates(entry.fluids, force.get_fluid_production_statistics(surface), key, precision, nil)

  local list = network_stats(surface)
  if #list > 0 then
    entry.power[key] = power_for_period(list, precision, qualities)
    if key == "m1" then
      local now = power_for_period(list, defines.flow_precision_index.five_seconds, qualities)
      local scan = cache.scan[index]
      entry.power.now = {now.p, now.c}
      entry.power.capacity = scan and scan.capacity or 0
      entry.power.solar = scan and scan.solar or 0
      entry.power.accumulators = accumulator_state(scan, now)
    end
  else
    entry.power = {}
  end

  -- Enemies and pollution are extras: never let them break the main statistics
  pcall(update_enemy, surface, entry, key, precision)
end

-- ---------- idle machines ----------

-- Machines are grouped by what they make: recipe, mined resource, or the machine itself (labs)
local function machine_key(entity)
  local kind = entity.type
  if kind == "mining-drill" then
    local target = entity.mining_target
    return target and ("resource:" .. target.name) or ("entity:" .. entity.name)
  elseif kind == "lab" then
    return "entity:" .. entity.name
  end
  local recipe = entity.get_recipe()
  if recipe then return "recipe:" .. recipe.name end
  if kind == "furnace" then
    -- An idle furnace forgets its recipe, but remembers the previous one
    local previous = entity.previous_recipe
    local name = previous and previous.name
    if name then return "recipe:" .. (type(name) == "string" and name or name.name) end
  end
  return false -- assembler without a recipe: not part of production
end

-- n = machines, w/i/o/p/x = how many are in each state, s = total crafting speed,
-- q = the same with the productivity bonus (what comes out)
local COLUMNS = {"n", "w", "i", "o", "p", "x", "s", "q"}
local function empty_counts() return {n = 0, w = 0, i = 0, o = 0, p = 0, x = 0, s = 0, q = 0, m = {}, checked = 0} end

-- Crafting speed with modules and beacons, and the same with the productivity bonus
local function machine_speed(entity)
  local speed = entity.crafting_speed
  return speed, speed * (1 + entity.productivity_bonus)
end

local CRAFTER_INPUT = defines.inventory.crafter_input or defines.inventory.assembling_machine_input
local ingredients_cache = {} -- "recipe:name" -> ingredients

-- Looks into a waiting machine: which ingredients are not enough for one craft
local function note_missing(entity, key, counts)
  counts.checked = counts.checked + 1
  local ingredients = ingredients_cache[key]
  if not ingredients then
    local recipe = prototypes.recipe[string.sub(key, #"recipe:" + 1)]
    ingredients = recipe and recipe.ingredients or {}
    ingredients_cache[key] = ingredients
  end
  local _, quality = entity.get_recipe()
  local inventory = entity.get_inventory(CRAFTER_INPUT)
  for _, ingredient in pairs(ingredients) do
    local name, have = ingredient.name, 0
    if ingredient.type == "fluid" then
      have = entity.get_fluid_count(name)
    elseif inventory then
      have = inventory.get_item_count(quality and {name = name, quality = quality.name} or name)
    end
    if have < ingredient.amount then counts.m[name] = (counts.m[name] or 0) + 1 end
  end
end

-- {name = count} -> names, the most common first
local function sorted_names(counts)
  local names = {}
  for name in pairs(counts) do names[#names + 1] = name end
  table.sort(names, function(a, b)
    if counts[a] ~= counts[b] then return counts[a] > counts[b] end
    return a < b
  end)
  return names
end

-- Averages the last checks of every surface into entry.machines
local function finish_machine_pass(pass)
  for _, surface in pairs(game.surfaces) do
    local index = surface.index
    local window = cache.windows[index] or {}
    window[#window + 1] = pass.counts[index] or {}
    if #window > MACHINE_WINDOW then table.remove(window, 1) end
    cache.windows[index] = window

    local result = {}
    for _, counts in ipairs(window) do
      for key, c in pairs(counts) do
        local r = result[key] or empty_counts()
        result[key] = r
        for _, column in ipairs(COLUMNS) do r[column] = r[column] + c[column] end
        for name, v in pairs(c.m) do r.m[name] = (r.m[name] or 0) + v end
      end
    end
    for _, r in pairs(result) do
      for _, column in ipairs(COLUMNS) do
        local precision = (column == "s" or column == "q") and 100 or 10
        r[column] = math.floor(r[column] / #window * precision + 0.5) / precision
      end
      if r.q == r.s then r.q = nil end
      if r.s == 0 then r.s = nil end -- labs and drills have no crafting speed
      r.m = next(r.m) and sorted_names(r.m) or nil
      r.checked = nil
    end
    local entry = (next(result) or cache.surfaces[surface.name]) and surface_entry(surface)
    if entry then entry.machines = next(result) and result or nil end
  end
end

-- Checks up to MACHINE_BATCH machines per tick; a full pass starts every MACHINE_PASS ticks
local function machine_step(tick)
  local pass = cache.pass
  if not pass then
    if tick < cache.next_pass then return end
    cache.next_pass = tick + MACHINE_PASS
    pass = {lists = {}, l = 1, i = 1, counts = {}}
    for index, scan in pairs(cache.scan) do
      if #scan.machines > 0 then pass.lists[#pass.lists + 1] = {index = index, scan = scan} end
    end
    cache.pass = pass
  end

  local budget = MACHINE_BATCH
  while budget > 0 do
    local item = pass.lists[pass.l]
    if not item then
      finish_machine_pass(pass)
      cache.pass = nil
      return
    end
    local machines, keys = item.scan.machines, item.scan.keys
    local speeds, outputs = item.scan.speeds, item.scan.outputs
    local last = math.min(#machines, pass.i + budget - 1)
    local counts = pass.counts[item.index] or {}
    pass.counts[item.index] = counts
    for i = pass.i, last do
      local entity = machines[i]
      if entity.valid then
        local key = keys[i]
        if key == nil then
          local ok, result = pcall(machine_key, entity)
          key = ok and result or false
          keys[i] = key
          if key and entity.type ~= "mining-drill" and entity.type ~= "lab" then
            speeds[i], outputs[i] = machine_speed(entity)
          end
        end
        if key then
          local c = counts[key]
          if not c then
            c = empty_counts()
            counts[key] = c
          end
          local column = STATUS_COLUMN[entity.status] or "x"
          c.n = c.n + 1
          c[column] = c[column] + 1
          if speeds[i] then
            c.s = c.s + speeds[i]
            c.q = c.q + outputs[i]
            if column == "i" and c.checked < MISSING_SAMPLE then pcall(note_missing, entity, key, c) end
          end
        end
      end
    end
    budget = budget - (last - pass.i + 1)
    if last >= #machines then
      pass.l = pass.l + 1
      pass.i = 1
    else
      pass.i = last + 1
    end
  end
end

local function clear_machines()
  cache.pass = nil
  cache.windows = {}
  for _, entry in pairs(cache.surfaces) do entry.machines = nil end
end

-- ---------- losses to enemies ----------

script.on_event(defines.events.on_entity_died, function(event)
  local killer = event.force
  if not (killer and killer.name == "enemy") then return end
  local entity = event.entity
  local name = entity.surface.name
  local record = cache.losses[name]
  if not record then
    record = {ticks = {}}
    cache.losses[name] = record
  end
  local tick = event.tick
  local attack = record.attack
  if not attack or tick - attack.last > ATTACK_GAP then
    attack = {start = tick, count = 0}
    record.attack = attack
  end
  local position = entity.position
  attack.last = tick
  attack.count = attack.count + 1
  attack.x, attack.y = math.floor(position.x), math.floor(position.y)
  attack.name = entity.name
  record.ticks[#record.ticks + 1] = tick
end, {{filter = "force", force = "player"}})

-- Number of losses during each period, plus the last attack
local function attach_losses(name, entry, tick)
  local record = cache.losses[name]
  if not record then return end
  local ticks = record.ticks
  if ticks[1] and ticks[1] < tick - LOSS_WINDOW then
    local kept = {}
    for _, t in ipairs(ticks) do
      if t >= tick - LOSS_WINDOW then kept[#kept + 1] = t end
    end
    ticks = kept
    record.ticks = kept
  end
  local enemy = entry.enemy or {}
  enemy.losses = {}
  for key, length in pairs(PERIOD_TICKS) do
    local n = 0
    for i = #ticks, 1, -1 do
      if ticks[i] < tick - length then break end
      n = n + 1
    end
    enemy.losses[key] = n
  end
  enemy.attack = record.attack
  entry.enemy = enemy
end

-- ---------- research ----------

local function collect_research(force)
  local tech = force.current_research
  if not tech then return nil end

  local ingredients = {}
  for _, ingredient in pairs(tech.research_unit_ingredients) do
    ingredients[#ingredients + 1] = {name = ingredient.name, amount = ingredient.amount}
  end
  local queue = {}
  for i, queued in ipairs(force.research_queue or {}) do
    if i > 1 then
      queue[#queue + 1] = {
        name = queued.name, level = queued.level,
        units = queued.research_unit_count, time = queued.research_unit_energy,
      }
    end
    if #queue >= 5 then break end
  end

  return {
    name = tech.name,
    level = tech.level,
    progress = force.research_progress,
    units = tech.research_unit_count,
    time = tech.research_unit_energy,
    ingredients = ingredients,
    queue = queue,
  }
end

-- ---------- output ----------
-- Building the JSON and writing the file take milliseconds each, so they get separate ticks

local function encode_stats()
  local tick = game.tick
  local surfaces = {}
  for _, surface in pairs(game.surfaces) do
    local entry = cache.surfaces[surface.name]
    if entry then
      attach_losses(surface.name, entry, tick)
      if next(entry.items) or next(entry.fluids) or next(entry.power) or entry.machines or entry.enemy then
        surfaces[surface.name] = entry
        for name in pairs(entry.items) do
          if not cache.groups[name] then
            cache.groups[name] = item_group(name)
            cache.recipes_dirty = true
          end
        end
      end
    end
  end
  local data = {
    tick = tick,
    interval = interval / 60,
    machines = check_machines,
    seed = cache.seed,
    research = collect_research(cache.force),
    surfaces = surfaces,
  }
  cache.stats_json = helpers.table_to_json(data)
end

local function write_stats()
  helpers.write_file(OUTPUT_FILE, cache.stats_json, false)
  cache.stats_json = nil
end

-- {{name, amount, 1 if it's a fluid}, ...}; random amounts are averaged
local function recipe_side(list)
  local result = {}
  for _, entry in pairs(list) do
    local amount = entry.amount or ((entry.amount_min or 0) + (entry.amount_max or 0)) / 2
    amount = amount * (entry.probability or 1) + (entry.extra_count_fraction or 0)
    amount = math.floor(amount * 10000 + 0.5) / 10000 -- uranium-235 comes out with a chance of 0.007
    result[#result + 1] = {entry.name, amount, entry.type == "fluid" and 1 or nil}
  end
  return result
end

-- Recipes the player can use now: {t = seconds, i = ingredients, p = products}
local function encode_recipes()
  local recipes = {}
  for name, recipe in pairs(cache.force.recipes) do
    if recipe.enabled and not recipe.hidden then
      recipes[name] = {t = recipe.energy, i = recipe_side(recipe.ingredients), p = recipe_side(recipe.products)}
    end
  end
  cache.recipes_json = helpers.table_to_json({recipes = recipes, groups = cache.groups})
end

local function write_recipes()
  helpers.write_file(RECIPES_FILE, cache.recipes_json, false)
  cache.recipes_json = nil
end

local function on_recipes_changed(event)
  if event.research.force == cache.force then cache.recipes_dirty = true end
end
script.on_event(defines.events.on_research_finished, on_recipes_changed)
script.on_event(defines.events.on_research_reversed, on_recipes_changed)

-- ---------- scheduling ----------

local function start_cycle(tick)
  -- Very short interval or lots of surfaces: finish the previous cycle first
  while cache.jobs[cache.job_index] do run_next_job() end
  cache.jobs, cache.job_index = {}, 1
  cache.next_cycle = tick + interval

  local scan = tick >= cache.next_scan
  if scan then
    cache.next_scan = tick + SCAN_INTERVAL
    cache.qualities = unlocked_qualities(cache.force)
  end
  local slow = tick >= cache.next_slow
  if slow then cache.next_slow = tick + SLOW_INTERVAL end

  for _, surface in pairs(game.surfaces) do
    local index = surface.index
    if scan then push_scan(index) end
    push(update_surface, index, "m1")
    if slow then
      push(update_surface, index, "m10")
      push(update_surface, index, "h1")
    end
  end
  push(encode_stats)
  push(write_stats)
  if cache.recipes_dirty then
    cache.recipes_dirty = false
    push(encode_recipes)
    push(write_recipes)
  end
end

-- Right after loading a save the cache is empty: fill everything at once
local function start(force, tick)
  read_settings()
  cache.force = force
  cache.qualities = unlocked_qualities(force)
  local ok, seed = pcall(function() return game.surfaces[1].map_gen_settings.seed end)
  cache.seed = ok and seed and tostring(seed) or nil

  for _, surface in pairs(game.surfaces) do
    full_scan(surface.index)
    for key in pairs(PERIODS) do update_surface(surface.index, key) end
  end
  encode_stats()
  write_stats()
  cache.recipes_dirty = true -- written with the first regular update

  cache.next_cycle = tick + interval
  cache.next_scan = tick + SCAN_INTERVAL
  cache.next_slow = tick + SLOW_INTERVAL
  cache.next_pass = tick
  cache.ready = true
end

script.on_event(defines.events.on_tick, function(event)
  local tick = event.tick
  if not cache.ready then
    local force = game.forces["player"]
    if force then start(force, tick) end
    return
  end
  if tick >= cache.next_cycle then start_cycle(tick) end
  run_next_job()
  if check_machines then machine_step(tick) end
end)

script.on_event(defines.events.on_runtime_mod_setting_changed, function(event)
  if not cache.ready or (event.setting ~= SETTING_INTERVAL and event.setting ~= SETTING_MACHINES) then return end
  local was_checking = check_machines
  read_settings()
  cache.next_cycle = math.min(cache.next_cycle, event.tick + interval)
  if not check_machines then
    clear_machines()
  elseif not was_checking then
    cache.next_scan = event.tick -- find the machines right away
  end
end)
