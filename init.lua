local fill={}
local pos1={}
local pos2={}
local replace={}
local clipboard_state={}
local clipboard_entities={}
local selected_node={}
local delete_mode={}
local selection_shape={}
local undo_stack = {}
local redo_stack = {}
local paste_id_counter = 0
local MAX_HISTORY = 64
local protected_areas = {}
local protection_store
local mining_state = {}
local last_protection_message = {}
local MAX_AREA_NAME_LENGTH = 32
local MINING_REACH = 5

local function sort_pos(p1, p2)
    return {
        x = math.min(p1.x, p2.x),
        y = math.min(p1.y, p2.y),
        z = math.min(p1.z, p2.z)
    }, {
        x = math.max(p1.x, p2.x),
        y = math.max(p1.y, p2.y),
        z = math.max(p1.z, p2.z)
    }
end

local function parse_selection_pos(param)
	local arg = param:match("^%s*(.-)%s*$")
	if arg == "" then return nil end
	local x, y, z = arg:match("^(%S+)%s+(%S+)%s+(%S+)$")
	if not x then return false end
	x, y, z = tonumber(x), tonumber(y), tonumber(z)
	if not x or not y or not z
		or x == math.huge or x == -math.huge
		or y == math.huge or y == -math.huge
		or z == math.huge or z == -math.huge then
		return false
	end
	return vector.round({x = x, y = y, z = z})
end

local function boxes_overlap(p1, p2, q1, q2)
	return p1.x <= q2.x and p2.x >= q1.x
		and p1.y <= q2.y and p2.y >= q1.y
		and p1.z <= q2.z and p2.z >= q1.z
end

local function is_valid_area_name(area_name)
	return type(area_name) == "string" and #area_name > 0 and #area_name <= MAX_AREA_NAME_LENGTH
		and area_name:match("^[%w_%-%.]+$") ~= nil
end

local function find_protected_area(pos)
	if type(pos) ~= "table" then return nil end
	for area_name, area in pairs(protected_areas) do
		if pos.x >= area.p1.x and pos.x <= area.p2.x
			and pos.y >= area.p1.y and pos.y <= area.p2.y
			and pos.z >= area.p1.z and pos.z <= area.p2.z then
			return area, area_name
		end
	end
	return nil
end

local function has_protection_bypass(name)
	if not name or name == "" then return false end
	local privs = core.get_player_privs(name)
	return privs ~= nil and privs.protection_bypass == true
end

local function area_allows(area, name)
	return name == area.owner or (name ~= "" and area.allowed[name] == true)
end

local function area_is_protected_from(area, name)
	return not area_allows(area, name) and not has_protection_bypass(name)
end

local function find_protected_area_overlap(p1, p2, name)
	for area_name, area in pairs(protected_areas) do
		if boxes_overlap(p1, p2, area.p1, area.p2)
			and area_is_protected_from(area, name) then
			return area_name
		end
	end
	return nil
end

local function notify_protection(name, area)
	if not name or name == "" or not area then return end
	local now = core.get_us_time()
	local last = last_protection_message[name]
	if last and now - last < 3000000 then return end
	last_protection_message[name] = now
	core.chat_send_player(name, "This area is protected by " .. area.owner .. ".")
end

local function start_mining(name, pos, area, area_name)
	local state = mining_state[name]
	if not state or state.area ~= area_name then
		state = {
			area = area_name,
			pos = vector.new(pos),
			elapsed = 0,
			next_damage = 1
		}
		mining_state[name] = state
		notify_protection(name, area)
	else
		state.pos = vector.new(pos)
	end
	return state
end

local function save_protection_data()
	if not protection_store or not protection_store.save then
		return false, "Protection storage is not available."
	end
	return protection_store.save(protected_areas)
end

local function get_player_dig_position(player)
	local player_pos = player:get_pos()
	local look_dir = player:get_look_dir()
	if not player_pos or not look_dir then return nil end
	local props = player:get_properties()
	local eye_pos = {
		x = player_pos.x,
		y = player_pos.y + (props.eye_height or 1.625),
		z = player_pos.z
	}
	local end_pos = {
		x = eye_pos.x + look_dir.x * MINING_REACH,
		y = eye_pos.y + look_dir.y * MINING_REACH,
		z = eye_pos.z + look_dir.z * MINING_REACH
	}
	local ok, pointed = pcall(function()
		return core.raycast(eye_pos, end_pos, false, false):next()
	end)
	if ok and pointed and pointed.type == "node" then
		return pointed.under
	end
	return nil
end

local function is_liquid_content_id(content_id)
    local node_name = core.get_name_from_content_id(content_id)
    local def = core.registered_nodes[node_name]
    return def ~= nil and def.liquidtype ~= nil and def.liquidtype ~= "none"
end

local function resolve_target_node(name, arg)
    if arg == "setnode" then
        local node_name = selected_node[name]
        if not node_name then
            return nil, "Use /setnode first."
        end
        return node_name
    end
    if not core.registered_nodes[arg] then
        return nil, "Not a registered node: " .. arg
    end
    return arg
end

local INVERSE_MARKERS = {"~=", "=~", "!=", "=!"}

local function parse_inverse_arg(arg)
    local value = arg:match("^%s*(.-)%s*$")
    for _, marker in ipairs(INVERSE_MARKERS) do
        if value:sub(1, #marker) == marker then
            return value:sub(#marker + 1):match("^%s*(.-)%s*$"), true
        end
    end
    return value, false
end

local function resolve_match_pattern(name, arg)
    local pattern, inverse = parse_inverse_arg(arg)
    if pattern == "" then
        return nil, nil, "Missing node pattern after inverse marker (~=, =~, != or =!)."
    end
    if pattern == "setnode" then
        local node_name = selected_node[name]
        if not node_name then
            return nil, nil, "Use /setnode first."
        end
        return node_name, inverse
    end
    if pattern == "water" then
        return pattern, inverse
    end
    if not pattern:find("*", 1, true) and not core.registered_nodes[pattern] then
        return nil, nil, "Not a registered node: " .. pattern
    end
    return pattern, inverse
end

local function node_name_matches(node_name, pattern)
    if pattern == "*" then
        return true
    end
    if not pattern:find("*", 1, true) then
        return node_name == pattern
    end
    local lua_pattern = "^"
        .. pattern:gsub("([%^%$%(%)%%%.%[%]%+%-%?])", "%%%1"):gsub("%*", ".*")
        .. "$"
    return node_name:match(lua_pattern) ~= nil
end

local function make_node_filter(pattern, include_everything, inverse)
    local filter
    if pattern == "water" then
        filter = function(cid)
            return is_liquid_content_id(cid)
        end
    elseif pattern == nil then
        if include_everything then
            filter = function() return true end
        else
            filter = function(cid)
                local n = core.get_name_from_content_id(cid)
                return n ~= "air" and not is_liquid_content_id(cid)
            end
        end
    else
        filter = function(cid)
            local n = core.get_name_from_content_id(cid)
            return node_name_matches(n, pattern)
        end
    end
    if inverse then
        local matches = filter
        return function(cid)
            local n = core.get_name_from_content_id(cid)
            return not matches(cid) and n ~= "air" and not is_liquid_content_id(cid)
        end
    end
    return filter
end

local function split_comma_list(arg)
    local list = {}
    local start = 1
    while true do
        local comma = arg:find(",", start, true)
        local part = comma and arg:sub(start, comma - 1) or arg:sub(start)
        part = part:match("^%s*(.-)%s*$")
        if part == "" then
            return nil, "Empty entry in comma-separated list."
        end
        list[#list + 1] = part
        if not comma then break end
        start = comma + 1
    end
    return list
end

local function resolve_source_list(name, arg)
    local entries, err = split_comma_list(arg)
    if not entries then return nil, err end
    local positive, negative = {}, {}
    for _, item in ipairs(entries) do
        local pattern, inverse, perr = resolve_match_pattern(name, item)
        if not pattern then return nil, perr end
        if inverse then
            negative[#negative + 1] = pattern
        else
            positive[#positive + 1] = pattern
        end
    end
    return {positive = positive, negative = negative}
end

local function resolve_target_list(name, arg)
    local entries, err = split_comma_list(arg)
    if not entries then return nil, err end
    local targets = {}
    for i, item in ipairs(entries) do
        local node_name, terr = resolve_target_node(name, item)
        if not node_name then return nil, terr end
        targets[i] = node_name
    end
    return targets
end

local function make_multi_node_filter(source)
    local positive_filters, negative_filters = {}, {}
    for _, pattern in ipairs(source.positive) do
        positive_filters[#positive_filters + 1] = make_node_filter(pattern)
    end
    for _, pattern in ipairs(source.negative) do
        negative_filters[#negative_filters + 1] = make_node_filter(pattern)
    end
    return function(cid)
        local node_name = core.get_name_from_content_id(cid)
        if #positive_filters > 0 then
            local matched = false
            for _, filter in ipairs(positive_filters) do
                if filter(cid) then
                    matched = true
                    break
                end
            end
            if not matched then return false end
        elseif node_name == "air" or is_liquid_content_id(cid) then
            return false
        end
        for _, filter in ipairs(negative_filters) do
            if filter(cid) then return false end
        end
        return true
    end
end

local function encode_meta(pos)
	local raw = core.get_meta(pos):to_table()
	if not raw then return nil end
	local has_fields = raw.fields and next(raw.fields) ~= nil
	local has_inv = raw.inventory and next(raw.inventory) ~= nil
	if not has_fields and not has_inv then return nil end

	local fields = {}
	for k, v in pairs(raw.fields or {}) do
		fields[k] = tostring(v)
	end

	local inventory = {}
	for list_name, list in pairs(raw.inventory or {}) do
		local items = {}
		for i, stack in ipairs(list) do
			items[i] = ItemStack(stack):to_string()
		end
		inventory[list_name] = items
	end

	return core.write_json({ fields = fields, inventory = inventory }, false)
end

local function decode_meta(str)
	if type(str) ~= "string" or str == "" then return nil end
	local raw = core.parse_json(str)
	if type(raw) ~= "table" then return nil end
	raw.fields = raw.fields or {}
	raw.inventory = raw.inventory or {}
	return raw
end

local function clear_meta(pos)
	local m = core.get_meta(pos)
	for _, key in ipairs(m:get_keys()) do
		m:set_string(key, "")
	end
	local inv = m:get_inventory()
	for list_name in pairs(inv:get_lists()) do
		inv:set_list(list_name, {})
	end
end

local function apply_meta(pos, encoded)
	local m = core.get_meta(pos)
	local raw = decode_meta(encoded)
	if not raw then
		clear_meta(pos)
		return
	end
	for k, v in pairs(raw.fields) do
		m:set_string(k, tostring(v))
	end
	for list_name, list in pairs(raw.inventory) do
		if type(list) == "table" then
			m:get_inventory():set_list(list_name, list)
		end
	end
end

local function save_node_timer(pos)
	local timer = core.get_node_timer(pos)
	if timer and timer:is_started() then
		return {
			timeout = timer:get_timeout(),
			elapsed = timer:get_elapsed()
		}
	end
	return nil
end

local function restore_node_timer(pos, saved)
	local timer = core.get_node_timer(pos)
	if not timer then return end
	if type(saved) ~= "table" or saved.started == false then
		timer:stop()
		return
	end
	if saved.timeout and saved.elapsed then
		timer:set(saved.timeout, saved.elapsed)
	elseif saved.remaining then
		timer:start(saved.remaining)
	end
end

local function push_action(name, action)
	undo_stack[name] = undo_stack[name] or {}
	undo_stack[name][#undo_stack[name] + 1] = action
	if #undo_stack[name] > MAX_HISTORY then
		table.remove(undo_stack[name], 1)
	end
	redo_stack[name] = {}
end

local ENTITY_COPY_SKIP = {
	["mcl_mobspawners:doll"] = true,
}

local function get_area_objects(p1, p2)
	if core.get_objects_in_area then
		return core.get_objects_in_area(p1, p2)
	end
	local center = vector.multiply(vector.add(p1, p2), 0.5)
	local radius = vector.distance(p1, p2) * 0.5 + 1
	local result = {}
	for _, obj in ipairs(core.get_objects_inside_radius(center, radius)) do
		local pos = obj:get_pos()
		if pos
			and pos.x >= p1.x - 0.5 and pos.x <= p2.x + 0.5
			and pos.y >= p1.y - 0.5 and pos.y <= p2.y + 0.5
			and pos.z >= p1.z - 0.5 and pos.z <= p2.z + 0.5 then
			result[#result + 1] = obj
		end
	end
	return result
end

local function spawn_action_entities(action)
	action.spawned_objects = {}
	for _, entry in ipairs(action.entities or {}) do
		local obj = core.add_entity(entry.pos, entry.name, entry.staticdata or "")
		if obj then
			if entry.yaw then
				obj:set_yaw(entry.yaw)
			end
			local ent = obj:get_luaentity()
			if ent then
				ent._replace_paste_id = action.paste_id
			end
			action.spawned_objects[#action.spawned_objects + 1] = obj
		end
	end
end

local function remove_action_entities(action)
	if not action.paste_id then return end
	if not action.entities or #action.entities == 0 then return end

	for _, obj in ipairs(action.spawned_objects or {}) do
		local ok, pos = pcall(function() return obj:get_pos() end)
		if ok and pos then
			obj:remove()
		end
	end
	action.spawned_objects = {}

	local p1 = vector.subtract(action.entity_p1 or action.p1, vector.new(8, 8, 8))
	local p2 = vector.add(action.entity_p2 or action.p2, vector.new(8, 8, 8))
	for _, obj in ipairs(get_area_objects(p1, p2)) do
		if not obj:is_player() then
			local ent = obj:get_luaentity()
			if ent and ent._replace_paste_id == action.paste_id then
				obj:remove()
			end
		end
	end
end

local function run_on_construct(positions)
	for _, pos in ipairs(positions or {}) do
		local def = core.registered_nodes[core.get_node(pos).name]
		if def and def.on_construct then
			pcall(def.on_construct, pos)
		end
	end
end

local function activate_spawners(positions)
	if not mcl_mobspawners or not mcl_mobspawners.setup_spawner then return end
	for _, pos in ipairs(positions or {}) do
		if core.get_node(pos).name == "mcl_mobspawners:spawner" then
			local meta = core.get_meta(pos)
			if meta:get_string("Mob") == "" then
				pcall(mcl_mobspawners.setup_spawner, pos)
			else
				local timer = core.get_node_timer(pos)
				if timer and not timer:is_started() then
					timer:start(2)
				end
			end
		end
	end
end

local function apply_action(action, use_new)
	local nodes = use_new and action.new_nodes or action.old_nodes
	local param2_values = use_new and action.new_param2 or action.old_param2
	local light_values = use_new and action.new_param1 or action.old_param1
	local metas = use_new and action.new_meta or action.old_meta

	local vm = core.get_voxel_manip()
	vm:read_from_map(action.p1, action.p2)
	local data = vm:get_data()
	local param2 = param2_values and vm:get_param2_data()
	local light = light_values and vm:get_light_data()

	for idx, i in ipairs(action.indices) do
		data[i] = nodes[idx]
		if param2 then param2[i] = param2_values[idx] end
		if light then light[i] = light_values[idx] end
	end

	vm:set_data(data)
	if param2 then vm:set_param2_data(param2) end
	if light then vm:set_light_data(light) end
	vm:update_liquids()
	vm:write_to_map()

	local positions = action.positions
	if not positions and metas then
		positions = {}
		for _, entry in ipairs(metas) do
			positions[#positions + 1] = entry.pos
		end
	end

	if action.action_type ~= "paste" then
		run_on_construct(positions)
	end

	if metas then
		for _, entry in ipairs(metas) do
			clear_meta(entry.pos)
			apply_meta(entry.pos, entry.data)
			restore_node_timer(entry.pos, entry.timer)
		end
	end

	activate_spawners(positions)

	if use_new then
		spawn_action_entities(action)
	else
		remove_action_entities(action)
	end
end

local function make_shape_filter(name, p1, p2)
    if selection_shape[name] ~= "sphere" then
        return function() return true end
    end
    local center_x = (p1.x + p2.x) / 2
    local center_y = (p1.y + p2.y) / 2
    local center_z = (p1.z + p2.z) / 2
    local radius_x = (p2.x - p1.x + 1) / 2
    local radius_y = (p2.y - p1.y + 1) / 2
    local radius_z = (p2.z - p1.z + 1) / 2
    return function(x, y, z)
        local dx = (x - center_x) / radius_x
        local dy = (y - center_y) / radius_y
        local dz = (z - center_z) / radius_z
        return dx * dx + dy * dy + dz * dz <= 1
    end
end

local function replace_area(name, p1, p2, filter, newnode)
    local in_shape = make_shape_filter(name, p1, p2)
    local vm = core.get_voxel_manip()
    local minp, maxp = vm:read_from_map(p1, p2)
    local area = VoxelArea:new({MinEdge = minp, MaxEdge = maxp})
    local data = vm:get_data()
    local param2 = vm:get_param2_data()
    local cid_new = core.get_content_id(newnode)
    local indices = {}
    local old_nodes = {}
    local old_param2 = {}
    local new_nodes = {}
    local new_param2 = {}
    local positions = {}
    for z = p1.z, p2.z do
        for y = p1.y, p2.y do
            for x = p1.x, p2.x do
                local i = area:index(x, y, z)
                local old = data[i]
                if in_shape(x, y, z) and filter(old) then
                    local old_p2 = param2[i]
                    indices[#indices+1] = i
                    old_nodes[#old_nodes+1] = old
                    old_param2[#old_param2+1] = old_p2
                    data[i] = cid_new
                    param2[i] = old_p2
                    new_nodes[#new_nodes+1] = cid_new
                    new_param2[#new_param2+1] = old_p2
                    if old ~= cid_new then
                        positions[#positions+1] = {x = x, y = y, z = z}
                    end
                end
            end
        end
    end
    vm:set_data(data)
    vm:set_param2_data(param2)
    vm:update_liquids()
    vm:write_to_map()
    run_on_construct(positions)
    activate_spawners(positions)
    push_action(name, {
        action_type = "replace",
        p1 = vector.new(p1),
        p2 = vector.new(p2),
        indices = indices,
        old_nodes = old_nodes,
        old_param2 = old_param2,
        new_nodes = new_nodes,
        new_param2 = new_param2,
        positions = positions
    })
end

local function random_replace_area(name, p1, p2, filter, targets)
    local in_shape = make_shape_filter(name, p1, p2)
    local target_cids = {}
    for i, node_name in ipairs(targets) do
        target_cids[i] = core.get_content_id(node_name)
    end
    local vm = core.get_voxel_manip()
    local minp, maxp = vm:read_from_map(p1, p2)
    local area = VoxelArea:new({MinEdge = minp, MaxEdge = maxp})
    local data = vm:get_data()
    local param2 = vm:get_param2_data()
    local indices, old_nodes, old_param2 = {}, {}, {}
    local new_nodes, new_param2 = {}, {}
    local old_meta, new_meta, positions = {}, {}, {}
    for z = p1.z, p2.z do
        for y = p1.y, p2.y do
            for x = p1.x, p2.x do
                local i = area:index(x, y, z)
                local old = data[i]
                if in_shape(x, y, z) and filter(old) then
                    local pos = {x = x, y = y, z = z}
                    local new = target_cids[math.random(#target_cids)]
                    local old_p2 = param2[i]
                    indices[#indices + 1] = i
                    old_nodes[#old_nodes + 1] = old
                    old_param2[#old_param2 + 1] = old_p2
                    old_meta[#old_meta + 1] = {
                        pos = pos,
                        data = encode_meta(pos),
                        timer = save_node_timer(pos)
                    }
                    data[i] = new
                    param2[i] = old_p2
                    new_nodes[#new_nodes + 1] = new
                    new_param2[#new_param2 + 1] = old_p2
                    new_meta[#new_meta + 1] = {pos = pos}
                    if old ~= new or old_p2 ~= 0 then
                        positions[#positions + 1] = pos
                    end
                end
            end
        end
    end
    vm:set_data(data)
    vm:set_param2_data(param2)
    vm:update_liquids()
    vm:write_to_map()
    for _, pos in ipairs(positions) do
        clear_meta(pos)
        restore_node_timer(pos, nil)
    end
    run_on_construct(positions)
    activate_spawners(positions)
    push_action(name, {
        action_type = "randomreplace",
        p1 = vector.new(p1),
        p2 = vector.new(p2),
        indices = indices,
        old_nodes = old_nodes,
        old_param2 = old_param2,
        new_nodes = new_nodes,
        new_param2 = new_param2,
        old_meta = old_meta,
        new_meta = new_meta,
        positions = positions
    })
    return #indices
end

local FOREST_GROW_MARGIN = {x = 16, y = 32, z = 16}
local TREE_SCAN_MARGIN = {x = 16, y_down = 8, y_up = 32, z = 16}
local FOREST_MAX_VOLUME = 26214400
local FOREST_BONE_MEAL_TRIES = 24

local function normalize_tree_name(arg)
	return arg:lower():gsub("[%s%-]+", "_")
end

local TREE_ALIASES = {
	oak = {"mcl_trees:sapling_oak", "mcl_core:sapling"},
	dark_oak = {"mcl_trees:sapling_dark_oak", "mcl_core:darksapling"},
	darkoak = {"mcl_trees:sapling_dark_oak", "mcl_core:darksapling"},
	dark = {"mcl_trees:sapling_dark_oak", "mcl_core:darksapling"},
	big_oak = {"mcl_trees:sapling_dark_oak", "mcl_core:darksapling"},
	bigoak = {"mcl_trees:sapling_dark_oak", "mcl_core:darksapling"},
	spruce = {"mcl_trees:sapling_spruce", "mcl_core:sprucesapling"},
	pine = {"mcl_trees:sapling_spruce", "mcl_core:sprucesapling"},
	fir = {"mcl_trees:sapling_spruce", "mcl_core:sprucesapling"},
	redwood = {"mcl_trees:sapling_spruce", "mcl_core:sprucesapling"},
	evergreen = {"mcl_trees:sapling_spruce", "mcl_core:sprucesapling"},
	birch = {"mcl_trees:sapling_birch", "mcl_core:birchsapling"},
	white_birch = {"mcl_trees:sapling_birch", "mcl_core:birchsapling"},
	jungle = {"mcl_trees:sapling_jungle", "mcl_core:junglesapling"},
	acacia = {"mcl_trees:sapling_acacia", "mcl_core:acaciasapling"},
	cherry = {"mcl_trees:sapling_cherry_blossom", "mcl_cherry_blossom:cherrysapling"},
	cherry_blossom = {"mcl_trees:sapling_cherry_blossom", "mcl_cherry_blossom:cherrysapling"},
	cherryblossom = {"mcl_trees:sapling_cherry_blossom", "mcl_cherry_blossom:cherrysapling"},
	pale_oak = {"mcl_trees:sapling_pale_oak"},
	paleoak = {"mcl_trees:sapling_pale_oak"},
}

local function is_mangrove_sapling(node_name)
    local lower = node_name:lower()
    return lower:find("mangrove", 1, true) ~= nil
        or lower:find("propagule", 1, true) ~= nil
end

local function requires_two_by_two(node_name)
	local lower = normalize_tree_name(node_name)
	return lower:find("dark", 1, true) ~= nil
		or lower:find("pale_oak", 1, true) ~= nil
end

local function resolve_alias(node_name)
    local seen = {}
    while core.registered_aliases and core.registered_aliases[node_name]
        and not seen[node_name] do
        seen[node_name] = true
        node_name = core.registered_aliases[node_name]
    end
    return node_name
end

local function is_sapling_node(node_name)
    if is_mangrove_sapling(node_name) then return false end
    local resolved = resolve_alias(node_name)
    local def = core.registered_nodes[resolved]
    return def ~= nil and def.groups ~= nil and (def.groups.sapling or 0) > 0
end

local function resolve_sapling(arg)
	if not arg or arg == "" then return nil end
	local key = normalize_tree_name(arg)
	local candidates = {}
	for _, node_name in ipairs(TREE_ALIASES[key] or {}) do
		candidates[#candidates + 1] = node_name
	end
	candidates[#candidates + 1] = arg
	local bare = key:match("^[^:]+:(.*)$") or key
	candidates[#candidates + 1] = "mcl_trees:sapling_" .. bare
	candidates[#candidates + 1] = "mcl_core:sapling_" .. bare
	candidates[#candidates + 1] = "mcl_core:" .. bare .. "sapling"
	candidates[#candidates + 1] = "mcl_core:" .. bare
	for _, node_name in ipairs(candidates) do
		if is_sapling_node(node_name) then return node_name end
	end
	return nil
end

local function collect_saplings()
    local list = {}
    for node_name, def in pairs(core.registered_nodes) do
        if not is_mangrove_sapling(node_name)
            and def.groups and (def.groups.sapling or 0) > 0 then
            list[#list + 1] = node_name
        end
    end
    table.sort(list)
    return list
end

local function is_forest_soil(node_name)
    local def = core.registered_nodes[node_name]
    if not def then return false end
    local groups = def.groups or {}
    if (groups.soil_sapling or 0) > 1 or groups.grass_block == 1 then return true end
    return node_name == "mcl_core:dirt"
        or node_name == "mcl_core:coarse_dirt"
        or node_name == "mcl_core:podzol"
        or node_name == "mcl_core:podzol_snow"
        or node_name == "mcl_core:mycelium"
        or node_name == "mcl_core:grass_block"
end

local function is_tree_node(node_name)
	local def = core.registered_nodes[node_name]
	if not def then return false end
	local groups = def.groups or {}
	return (groups.tree or 0) > 0
		or (groups.bark or 0) > 0
		or (groups.leaves or 0) > 0
		or (groups.orphan_leaves or 0) > 0
		or (groups.sapling or 0) > 0
end

local function apply_bonemeal(pos, node, player)
    local def = core.registered_nodes[node.name]
    if def and def._on_bone_meal then
        local pointed = {
            under = pos,
            above = {x = pos.x, y = pos.y + 1, z = pos.z}
        }
        local ok, result = pcall(def._on_bone_meal,
            ItemStack("mcl_bone_meal:bone_meal"), player, pointed, pos, node)
        return ok and result ~= false
    end
    if mcl_bone_meal and mcl_bone_meal.use_bone_meal then
        local pointed = {
            under = {x = pos.x, y = pos.y - 1, z = pos.z},
            above = pos
        }
        local ok = pcall(mcl_bone_meal.use_bone_meal,
            ItemStack("mcl_bone_meal:bone_meal"), player, pointed)
        return ok
    end
    if bonemeal and bonemeal.on_use then
        local ok = pcall(bonemeal.on_use, bonemeal, pos, 1, node)
        return ok
    end
    return false
end

local function grow_sapling(pos, sapling, player)
    local target_name = resolve_alias(sapling)
    for _ = 1, FOREST_BONE_MEAL_TRIES do
        local node = core.get_node(pos)
        if resolve_alias(node.name) ~= target_name then return true end
        local meta = core.get_meta(pos)
        if meta:get("stage") then
            meta:set_int("stage", 2)
        end
        if not apply_bonemeal(pos, node, player) then return false end
    end
    return resolve_alias(core.get_node(pos).name) ~= target_name
end

local function snapshot_forest_area(p1, p2)
    local vm = core.get_voxel_manip()
    local minp, maxp = vm:read_from_map(p1, p2)
    local area = VoxelArea:new({MinEdge = minp, MaxEdge = maxp})
    local indices, positions, metas, timers = {}, {}, {}, {}
    for z = p1.z, p2.z do
        for y = p1.y, p2.y do
            for x = p1.x, p2.x do
                local i = area:index(x, y, z)
                local pos = {x = x, y = y, z = z}
                indices[#indices + 1] = i
                positions[i] = pos
                metas[i] = encode_meta(pos)
                timers[i] = save_node_timer(pos)
            end
        end
    end
    return {
        minp = minp,
        maxp = maxp,
        area = area,
        data = vm:get_data(),
        param1 = vm:get_light_data(),
        param2 = vm:get_param2_data(),
        indices = indices,
        positions = positions,
        metas = metas,
        timers = timers
    }
end

local function push_forest_action(name, before, p1, p2, action_type)
    local vm = core.get_voxel_manip()
    vm:read_from_map(before.minp, before.maxp)
    local data = vm:get_data()
    local param1 = vm:get_light_data()
    local param2 = vm:get_param2_data()
    local indices, old_nodes, old_param1, old_param2 = {}, {}, {}, {}
    local new_nodes, new_param1, new_param2 = {}, {}, {}
    local old_meta, new_meta, positions = {}, {}, {}
    for _, i in ipairs(before.indices) do
        if data[i] ~= before.data[i]
            or param1[i] ~= before.param1[i]
            or param2[i] ~= before.param2[i] then
            local pos = before.positions[i]
            indices[#indices + 1] = i
            old_nodes[#old_nodes + 1] = before.data[i]
            old_param1[#old_param1 + 1] = before.param1[i]
            old_param2[#old_param2 + 1] = before.param2[i]
            old_meta[#old_meta + 1] = {
                pos = pos,
                data = before.metas[i],
                timer = before.timers[i]
            }
            new_nodes[#new_nodes + 1] = data[i]
            new_param1[#new_param1 + 1] = param1[i]
            new_param2[#new_param2 + 1] = param2[i]
            new_meta[#new_meta + 1] = {
                pos = pos,
                data = encode_meta(pos),
                timer = save_node_timer(pos)
            }
            positions[#positions + 1] = pos
        end
    end
    if #indices == 0 then return 0 end
    push_action(name, {
        action_type = action_type,
        p1 = vector.new(p1),
        p2 = vector.new(p2),
        indices = indices,
        old_nodes = old_nodes,
        old_param1 = old_param1,
        old_param2 = old_param2,
        new_nodes = new_nodes,
        new_param1 = new_param1,
        new_param2 = new_param2,
        old_meta = old_meta,
        new_meta = new_meta,
        positions = positions
    })
    return #indices
end

core.register_chatcommand("pos1",{
 privs={server=true},
    params="[<x> <y> <z>]",
    description="Set position 1 to your location or to explicit coordinates",
    func = function(name, param)
        local coords = parse_selection_pos(param)
        if coords == false then return false, "Usage: /pos1 [<x> <y> <z>]" end
        if not coords then
            local p = core.get_player_by_name(name)
            if not p then return end
            coords = vector.round(p:get_pos())
        end
        pos1[name] = coords
        return true, "Position 1 set to " .. core.pos_to_string(pos1[name])
    end
})

core.register_chatcommand("pos2",{
 privs={server=true},
    params="[<x> <y> <z>]",
    description="Set position 2 to your location or to explicit coordinates",
    func = function(name, param)
        local coords = parse_selection_pos(param)
        if coords == false then return false, "Usage: /pos2 [<x> <y> <z>]" end
        if not coords then
            local p = core.get_player_by_name(name)
            if not p then return end
            coords = vector.round(p:get_pos())
        end
        pos2[name] = coords
        return true, "Position 2 set to " .. core.pos_to_string(pos2[name])
    end
})

core.register_chatcommand("fill_type",{
 privs={server=true},
    params="[rectangle|sphere]",
    description="Choose the selection shape used by replace, fill, delete, copy and save",
    func = function(name, param)
        local arg = param:match("^%s*(.-)%s*$")
        if arg == "" then
            local current = selection_shape[name] or "rectangle"
            return true, "Fill type is " .. current .. ". Usage: /fill_type <rectangle|sphere>"
        end
        if arg ~= "rectangle" and arg ~= "sphere" then
            return false, "Usage: /fill_type <rectangle|sphere>"
        end
        selection_shape[name] = arg
        return true, "Fill type set to " .. arg .. "."
    end
})

core.register_chatcommand("setnode",{
 privs={server=true},
 params="[<node_name>]",
 description="Select a replacement node by name or from your hand.",
    func = function(name, param)
        local p = core.get_player_by_name(name)
        if not p then return false, "Player not found." end
        local node_name = param:match("^%s*(.-)%s*$")
        if node_name == "" then
            node_name = p:get_wielded_item():get_name()
            if node_name == "" then return false, "No node in hand." end
        end
        if not core.registered_nodes[node_name] then return false, "Not a placeable node: " .. node_name end
        selected_node[name] = node_name
        return true, "Selected node: " .. node_name
    end
})

core.register_chatcommand("replace",{
 privs={server=true},
 params="[~=|!=|=~|=!][<from>] [<to>]",
 description="Replace selected area. Use * as a wildcard, setnode for the selected node, and ~=, =~, != or =! to invert the match.",
    func = function(name, param)
        if not pos1[name] or not pos2[name] then return false, "Set pos1 and pos2 first." end
        local a, b = param:match("(%S+)%s+(%S+)")
        local from, from_inverse, to, err
        if a and b then
            from, from_inverse, err = resolve_match_pattern(name, a)
            if not from then return false, err end
            to, err = resolve_target_node(name, b)
            if not to then return false, err end
        elseif param:match("%S") then
            local single, single_inverse = parse_inverse_arg(param)
            if single == "water" then
                if not selected_node[name] then return false, "Use /setnode first." end
                from = "water"
                from_inverse = single_inverse
                to = selected_node[name]
            elseif single_inverse then
                return false, "Use an inverse marker (~=, =~, != or =!) before <node> <to>."
            else
                to, err = resolve_target_node(name, single)
                if not to then return false, err end
                selected_node[name] = to
            end
        else
            if not selected_node[name] then return false, "Use /setnode first." end
            to = selected_node[name]
        end
        local p1, p2 = sort_pos(pos1[name], pos2[name])
        local protected_area = find_protected_area_overlap(p1, p2, name)
        if protected_area then
            return false, "Cannot replace nodes in protected area '" .. protected_area .. "'."
        end
        replace_area(name, p1, p2, make_node_filter(from, false, from_inverse), to)
        if from then
            return true, "Replaced nodes " .. (from_inverse and "except " or "matching ")
                .. from .. " with " .. to
        end
        return true, "Replaced area with " .. to
    end
})

core.register_chatcommand("fill",{
 privs={server=true},
 params="[~=|!=|=~|=!][<from>] [<to>]",
 description="Fill selected area, including air. Use * as a wildcard, setnode for the selected node, and ~=, =~, != or =! to invert the match.",
    func = function(name, param)
        if not pos1[name] or not pos2[name] then return false, "Set pos1 and pos2 first." end
        local a, b = param:match("(%S+)%s+(%S+)")
        local from, from_inverse, to, err
        if a and b then
            from, from_inverse, err = resolve_match_pattern(name, a)
            if not from then return false, err end
            to, err = resolve_target_node(name, b)
            if not to then return false, err end
        elseif param:match("%S") then
            local single, single_inverse = parse_inverse_arg(param)
            if single == "water" then
                if not selected_node[name] then return false, "Use /setnode first." end
                from = "water"
                from_inverse = single_inverse
                to = selected_node[name]
            elseif single_inverse then
                return false, "Use an inverse marker (~=, =~, != or =!) before <node> <to>."
            else
                to, err = resolve_target_node(name, single)
                if not to then return false, err end
                selected_node[name] = to
            end
        else
            if not selected_node[name] then return false, "Use /setnode first." end
            to = selected_node[name]
        end
        local p1, p2 = sort_pos(pos1[name], pos2[name])
        replace_area(name, p1, p2, make_node_filter(from, true, from_inverse), to)
        fill[name] = true
        if from then
            return true, "Filled nodes " .. (from_inverse and "except " or "matching ")
                .. from .. " with " .. to
        end
        return true, "Filled area with " .. to
    end
})

core.register_chatcommand("delete",{
 privs={server=true},
 params="[~=|!=|=~|=!][<node_name>]",
 description="Delete blocks within pos1 and pos2. Use * as a wildcard, setnode for the selected node, and ~=, =~, != or =! to invert the match.",
    func = function(name, param)
        if not pos1[name] or not pos2[name] then return false, "Set pos1 and pos2 first." end
        local p1, p2 = sort_pos(pos1[name], pos2[name])
        local arg = param:match("^%s*(.-)%s*$")
        local pattern, inverse, err
        if arg ~= "" then
            pattern, inverse, err = resolve_match_pattern(name, arg)
            if not pattern then return false, err end
        end
        replace_area(name, p1, p2, make_node_filter(pattern, false, inverse), "air")
        delete_mode[name] = true
        if pattern then
            return true, "Deleted nodes " .. (inverse and "except " or "matching ")
                .. pattern .. " within the selected area"
        end
        return true, "Deleted nodes within the selected area"
    end
})

local function resolve_flexible_pattern(name, arg)
    local pattern, inverse = parse_inverse_arg(arg)
    local resolved, _, err = resolve_match_pattern(name, pattern)
    if not resolved and not pattern:find("*", 1, true) then
        resolved, _, err = resolve_match_pattern(name, "*" .. pattern .. "*")
    end
    if not resolved then return nil, nil, err end
    return resolved, inverse, nil
end

core.register_chatcommand("randomreplace",{
 privs={server=true},
 params="[<from_list>] <to_list>",
 description="Replace nodes matching a comma-separated source list with a random node from a comma-separated target list. With no source list, all solid nodes in the selection are used. Prefix a source with ~=, =~, != or =! to exclude it.",
    func = function(name, param)
        if not pos1[name] or not pos2[name] then return false, "Set pos1 and pos2 first." end
        local trimmed = param:match("^%s*(.-)%s*$")
        if trimmed == "" then
            return false, "Usage: /randomreplace [<from1,from2,...>] <to1,to2,...>"
        end
        local a, b = trimmed:match("^(%S+)%s+(.-)%s*$")
        local source_arg, target_arg
        if a and b and b ~= "" then
            source_arg, target_arg = a, b
        else
            target_arg = trimmed
        end
        local source
        if source_arg then
            local serr
            source, serr = resolve_source_list(name, source_arg)
            if not source then return false, serr end
        end
        local targets, terr = resolve_target_list(name, target_arg)
        if not targets then return false, terr end
        local p1, p2 = sort_pos(pos1[name], pos2[name])
        local filter = source and make_multi_node_filter(source)
            or make_node_filter(nil, false, false)
        local count = random_replace_area(name, p1, p2, filter, targets)
        if not source then
            return true, "Randomly replaced " .. count
                .. " nodes in the selected area with " .. table.concat(targets, ", ")
        end
        local description = {}
        for _, pattern in ipairs(source.positive) do
            description[#description + 1] = pattern
        end
        for _, pattern in ipairs(source.negative) do
            description[#description + 1] = "except " .. pattern
        end
        return true, "Randomly replaced " .. count .. " nodes matching "
            .. table.concat(description, ", ") .. " with "
            .. table.concat(targets, ", ")
    end
})

core.register_chatcommand("forest",{
	privs={server=true},
	params="<tree_count> [<tree>]",
	description="Plant the requested number of trees on soil in the selected area and bonemeal them until they grow. Tree is a friendly name such as oak, pine, birch or dark oak; without it each tree is random. Mangroves cannot be planted.",
	func = function(name, param)
		if not pos1[name] or not pos2[name] then return false, "Set pos1 and pos2 first." end
		local count_arg, tree_arg = param:match("^%s*(%S+)%s*(.-)%s*$")
		if not count_arg then
			return false, "Usage: /forest <tree_count> [<tree>]"
		end
		local tree_count = tonumber(count_arg)
		if not tree_count or tree_count ~= math.floor(tree_count) or tree_count < 1 then
			return false, "Tree count must be a positive whole number."
		end
		tree_arg = tree_arg:match("^%s*(.-)%s*$")
		if is_mangrove_sapling(normalize_tree_name(tree_arg)) then
			return false, "Mangroves cannot be planted with /forest."
		end

		local player = core.get_player_by_name(name)
		if not player then return false, "Player not found." end

		local sapling
		local ground_pattern, ground_inverse
		if tree_arg ~= "" then
			sapling = resolve_sapling(tree_arg)
			if not sapling then
				local pattern, inverse, err = resolve_flexible_pattern(name, tree_arg)
				if not pattern then return false, err end
				ground_pattern, ground_inverse = pattern, inverse
			end
		end
		local saplings
		if not sapling then
			saplings = collect_saplings()
			if #saplings == 0 then
				return false, "No sapling nodes are registered in this game."
			end
		end
		local soil_filter = make_node_filter(ground_pattern, false, ground_inverse)
		local function can_plant(node_name)
			return is_forest_soil(node_name)
				and soil_filter(core.get_content_id(node_name))
		end

		local p1, p2 = sort_pos(pos1[name], pos2[name])
		local gp1 = {
			x = p1.x - FOREST_GROW_MARGIN.x,
			y = p1.y,
			z = p1.z - FOREST_GROW_MARGIN.z
		}
		local gp2 = {
			x = p2.x + FOREST_GROW_MARGIN.x,
			y = p2.y + FOREST_GROW_MARGIN.y,
			z = p2.z + FOREST_GROW_MARGIN.z
		}
		local volume = (gp2.x - gp1.x + 1) * (gp2.y - gp1.y + 1)
			* (gp2.z - gp1.z + 1)
		if volume > FOREST_MAX_VOLUME then
			return false, "Forest area too large. Maximum expanded volume is "
				.. FOREST_MAX_VOLUME .. "."
		end

		local before = snapshot_forest_area(gp1, gp2)
		local in_shape = make_shape_filter(name, p1, p2)
		local occupied = {}
		local function column_key(x, z)
			return x .. "," .. z
		end
		local candidates = {}
		for z = p1.z, p2.z do
			for x = p1.x, p2.x do
				for y = p2.y, p1.y, -1 do
					if in_shape(x, y, z)
						and can_plant(core.get_node({x = x, y = y, z = z}).name)
						and core.get_node({x = x, y = y + 1, z = z}).name == "air" then
						candidates[#candidates + 1] = {x = x, z = z}
						break
					end
				end
			end
		end
		for i = #candidates, 2, -1 do
			local j = math.random(i)
			candidates[i], candidates[j] = candidates[j], candidates[i]
		end

		local planted, sapling_count, grew = 0, 0, 0
		for _, candidate in ipairs(candidates) do
			if planted >= tree_count then break end
			local x, z = candidate.x, candidate.z
			if not occupied[column_key(x, z)] then
				local chosen = sapling or saplings[math.random(#saplings)]
				local width = requires_two_by_two(chosen) and 2 or 1
				local base_y
				for y = p2.y, p1.y, -1 do
					local pos = {x = x, y = y, z = z}
					local above = {x = x, y = y + 1, z = z}
					if in_shape(x, y, z)
						and can_plant(core.get_node(pos).name)
						and core.get_node(above).name == "air" then
						base_y = y
						break
					end
				end
				if base_y then
					local spots, fits = {}, true
					for dz = 0, width - 1 do
						for dx = 0, width - 1 do
							local cx, cz = x + dx, z + dz
							if cx > p2.x or cz > p2.z
								or occupied[column_key(cx, cz)] then
								fits = false
							else
								local ground = {x = cx, y = base_y, z = cz}
								local above = {x = cx, y = base_y + 1, z = cz}
								if not in_shape(cx, base_y, cz)
									or not can_plant(core.get_node(ground).name)
									or core.get_node(above).name ~= "air" then
									fits = false
								else
									spots[#spots + 1] = above
								end
							end
						end
					end
					if fits then
						for _, spot in ipairs(spots) do
							core.set_node(spot, {name = chosen})
							occupied[column_key(spot.x, spot.z)] = true
							sapling_count = sapling_count + 1
						end
						if grow_sapling(spots[1], chosen, player) then
							grew = grew + 1
						end
						planted = planted + 1
					end
				end
			end
		end
		local changed = push_forest_action(name, before, gp1, gp2, "forest")
		if planted < tree_count then
			return true, "Planted " .. planted .. " of " .. tree_count
				.. " requested trees (" .. grew .. " grew, " .. sapling_count
				.. " saplings, " .. changed .. " blocks changed)."
		end
		return true, "Planted " .. planted .. " trees (" .. grew .. " grew, "
			.. sapling_count .. " saplings, " .. changed .. " blocks changed)."
	end
})

core.register_chatcommand("deforest",{
	privs={server=true},
	params="[<tree_pattern>]",
	description="Remove connected logs, bark, leaves and saplings in and around the selected area. Accepts wildcards and ~=, =~, != or =! to invert the match.",
	func = function(name, param)
		if not pos1[name] or not pos2[name] then return false, "Set pos1 and pos2 first." end
		local arg = param:match("^%s*(.-)%s*$")
		local pattern, inverse
		if arg ~= "" then
			local err
			pattern, inverse, err = resolve_flexible_pattern(name, arg)
			if not pattern then return false, err end
		end
		local node_filter
		if pattern then
			node_filter = make_node_filter(pattern, false, inverse)
		end
		local p1, p2 = sort_pos(pos1[name], pos2[name])
		local s1 = {
			x = p1.x - TREE_SCAN_MARGIN.x,
			y = p1.y - TREE_SCAN_MARGIN.y_down,
			z = p1.z - TREE_SCAN_MARGIN.z
		}
		local s2 = {
			x = p2.x + TREE_SCAN_MARGIN.x,
			y = p2.y + TREE_SCAN_MARGIN.y_up,
			z = p2.z + TREE_SCAN_MARGIN.z
		}
		local volume = (s2.x - s1.x + 1) * (s2.y - s1.y + 1)
			* (s2.z - s1.z + 1)
		if volume > FOREST_MAX_VOLUME then
			return false, "Deforest area too large. Maximum expanded volume is "
				.. FOREST_MAX_VOLUME .. "."
		end

		local before = snapshot_forest_area(s1, s2)
		local is_tree = {}
		for _, i in ipairs(before.indices) do
			local node_name = core.get_name_from_content_id(before.data[i])
			if is_tree_node(node_name)
				and (not node_filter or node_filter(before.data[i])) then
				is_tree[i] = true
			end
		end

		local in_shape = make_shape_filter(name, p1, p2)
		local queue, seen, remove = {}, {}, {}
		for z = p1.z, p2.z do
			for y = p1.y, p2.y do
				for x = p1.x, p2.x do
					if in_shape(x, y, z) then
						local i = before.area:index(x, y, z)
						if is_tree[i] and not seen[i] then
							seen[i] = true
							queue[#queue + 1] = i
						end
					end
				end
			end
		end

		local head = 1
		while head <= #queue do
			local i = queue[head]
			head = head + 1
			remove[#remove + 1] = i
			local pos = before.positions[i]
			local x, y, z = pos.x, pos.y, pos.z
			local neighbors = {
				{x = x + 1, y = y, z = z},
				{x = x - 1, y = y, z = z},
				{x = x, y = y + 1, z = z},
				{x = x, y = y - 1, z = z},
				{x = x, y = y, z = z + 1},
				{x = x, y = y, z = z - 1}
			}
			for _, n in ipairs(neighbors) do
				if n.x >= s1.x and n.x <= s2.x
					and n.y >= s1.y and n.y <= s2.y
					and n.z >= s1.z and n.z <= s2.z then
					local ni = before.area:index(n.x, n.y, n.z)
					if is_tree[ni] and not seen[ni] then
						seen[ni] = true
						queue[#queue + 1] = ni
					end
				end
			end
		end

		local removed = 0
		for _, i in ipairs(remove) do
			local pos = before.positions[i]
			core.set_node(pos, {name = "air"})
			clear_meta(pos)
			restore_node_timer(pos, nil)
			removed = removed + 1
		end
		local changed = push_forest_action(name, before, s1, s2, "deforest")
		return true, "Removed " .. removed
			.. " tree blocks, including connected parts outside the selection ("
			.. changed .. " blocks changed)."
	end
})

core.register_chatcommand("protect",{
	privs = {server = true},
	params = "<area_name>",
	description = "Protect the selected area under a persistent name",
	func = function(name, param)
		local area_name = param:match("^%s*(.-)%s*$")
		if area_name == "" then
			return false, "Usage: /protect <area_name>"
		end
		if not is_valid_area_name(area_name) then
			return false, "Area names may only use letters, numbers, _, - and ."
		end
		if not pos1[name] or not pos2[name] then
			return false, "Set pos1 and pos2 first."
		end

		local p1, p2 = sort_pos(pos1[name], pos2[name])
		for other_name, other_area in pairs(protected_areas) do
			if other_name ~= area_name
				and boxes_overlap(p1, p2, other_area.p1, other_area.p2) then
				return false, "Area overlaps protected area '" .. other_name .. "'."
			end
		end

		local previous = protected_areas[area_name]
		if previous and previous.owner ~= name then
			return false, "Area '" .. area_name .. "' is owned by " .. previous.owner .. "."
		end

		protected_areas[area_name] = {
			owner = name,
			p1 = p1,
			p2 = p2,
			allowed = previous and previous.allowed or {}
		}
		local saved, err = save_protection_data()
		if not saved then
			protected_areas[area_name] = previous
			return false, err
		end
		return true, "Protected area '" .. area_name .. "' from "
			.. core.pos_to_string(p1) .. " to " .. core.pos_to_string(p2) .. "."
	end
})

local function add_proct(name, param)
	local area_name, target = param:match("^%s*(%S+)%s+(%S+)%s*$")
	if not area_name or not target then
		return false, "Usage: /add_proct <area_name> <player>"
	end
	local area = protected_areas[area_name]
	if not area then
		return false, "No protected area named '" .. area_name .. "'."
	end
	if target == area.owner or area.allowed[target] then
		return true, target .. " already has access to area '" .. area_name .. "'."
	end
	if not core.player_exists(target) then
		return false, "No player named '" .. target .. "'."
	end

	area.allowed[target] = true
	local saved, err = save_protection_data()
	if not saved then
		area.allowed[target] = nil
		return false, err
	end
	return true, "Granted " .. target .. " access to area '" .. area_name .. "'."
end

core.register_chatcommand("add_proct",{
	privs = {server = true},
	params = "<area_name> <player>",
	description = "Grant a player access to a protected area",
	func = add_proct
})

core.register_chatcommand("add_protect",{
	privs = {server = true},
	params = "<area_name> <player>",
	description = "Grant a player access to a protected area",
	func = add_proct
})

core.register_chatcommand("undo",{
 privs={server=true},
    func = function(name)
        local stack = undo_stack[name]
        if not stack or #stack == 0 then return false, "Nothing to undo." end
        local action = table.remove(stack)
        redo_stack[name] = redo_stack[name] or {}
        redo_stack[name][#redo_stack[name] + 1] = action
        if #redo_stack[name] > MAX_HISTORY then
            table.remove(redo_stack[name], 1)
        end
        apply_action(action, false)
        return true, "Nodes changed are reverted."
    end
})

core.register_chatcommand("redo",{
 privs={server=true},
    func = function(name)
        local stack = redo_stack[name]
        if not stack or #stack == 0 then return false, "Nothing to redo." end
        local action = table.remove(stack)
        undo_stack[name] = undo_stack[name] or {}
        undo_stack[name][#undo_stack[name] + 1] = action
        if #undo_stack[name] > MAX_HISTORY then
            table.remove(undo_stack[name], 1)
        end
        apply_action(action, true)
        return true, "Action redone."
    end
})

local ROTATE_STEPS = {[90] = 1, [180] = 2, [270] = 3}

local FACEDIR_ROTATE = {
    [1] = { 1,  2,  3,  0, 13, 14, 15, 12, 17, 18, 19, 16,
            9, 10, 11,  8,  5,  6,  7,  4, 23, 20, 21, 22},
    [2] = { 2,  3,  0,  1, 10, 11,  8,  9,  6,  7,  4,  5,
           18, 19, 16, 17, 14, 15, 12, 13, 22, 23, 20, 21},
    [3] = { 3,  0,  1,  2, 19, 16, 17, 18, 15, 12, 13, 14,
            7,  4,  5,  6, 11,  8,  9, 10, 21, 22, 23, 20},
}

local WALLMOUNTED_ROTATE = {
    [1] = {0, 1, 5, 4, 2, 3, 0, 0},
    [2] = {0, 1, 3, 2, 5, 4, 0, 0},
    [3] = {0, 1, 4, 5, 3, 2, 0, 0},
}

local function get_clipboard_pivots(nodes_list)
    local min_x, max_x = math.huge, -math.huge
    local min_z, max_z = math.huge, -math.huge
    for _, entry in ipairs(nodes_list) do
        min_x = math.min(min_x, entry.offset.x)
        max_x = math.max(max_x, entry.offset.x)
        min_z = math.min(min_z, entry.offset.z)
        max_z = math.max(max_z, entry.offset.z)
    end
    local center_x = (min_x + max_x) / 2
    local center_z = (min_z + max_z) / 2
    local rotate_x, rotate_z = center_x, center_z
    if (rotate_x - math.floor(rotate_x)) ~= (rotate_z - math.floor(rotate_z)) then
        rotate_x = math.floor(rotate_x + 0.5)
        rotate_z = math.floor(rotate_z + 0.5)
    end
    return {
        center_x = center_x,
        center_z = center_z,
        rotate_x = rotate_x,
        rotate_z = rotate_z,
        steps = 0,
    }
end

local function get_rotation_pivot(state, steps)
    if steps % 2 == 0 then
        return {x = state.center_x, z = state.center_z}
    end
    return {x = state.rotate_x, z = state.rotate_z}
end

local function rotate_offset(offset, steps, pivot)
    local dx, dz = offset.x - pivot.x, offset.z - pivot.z
    local x, z
    if steps == 1 then
        x, z = pivot.x + dz, pivot.z - dx
    elseif steps == 2 then
        x, z = pivot.x - dx, pivot.z - dz
    elseif steps == 3 then
        x, z = pivot.x - dz, pivot.z + dx
    else
        x, z = offset.x, offset.z
    end
    return vector.new(x, offset.y, z)
end

local function rotate_param2(param2, paramtype2, steps)
    if steps == 0 then
        return param2
    end
    if paramtype2 == "facedir" or paramtype2 == "colorfacedir" then
        local orient = param2 % 32
        return param2 - orient + (FACEDIR_ROTATE[steps][orient + 1] or orient)
    elseif paramtype2 == "4dir" or paramtype2 == "color4dir" then
        local orient = param2 % 4
        return param2 - orient + ((orient + steps) % 4)
    elseif paramtype2 == "wallmounted" or paramtype2 == "colorwallmounted" then
        local orient = param2 % 8
        return param2 - orient + (WALLMOUNTED_ROTATE[steps][orient + 1] or orient)
    elseif paramtype2 == "degrotate" then
        return (param2 - steps * 60) % 240
    elseif paramtype2 == "colordegrotate" then
        local rotation = param2 % 32
        local color = param2 - rotation
        return color + ((rotation - steps * 6) % 24)
    end
    return param2
end

core.register_chatcommand("rotate", {
    privs = {server = true},
    params = "<90|180|270>",
    description = "Rotate the copied blocks and entities around the Y axis. Rotations add up; run /rotate with no value to see the current rotation.",
    func = function(name, param)
        local arg = param:match("^%s*(.-)%s*$")
        if arg == "" then
            local state = clipboard_state[name]
            local nodes_list = replace[name]
            if state and nodes_list and #nodes_list > 0 then
                return true, "Clipboard rotation is " .. (state.steps * 90)
                    .. " degrees. Usage: /rotate <90|180|270>"
            end
            return false, "Usage: /rotate <90|180|270>"
        end
        local angle = tonumber(arg)
        local steps = angle and ROTATE_STEPS[angle]
        if not steps then
            return false, "Usage: /rotate <90|180|270>"
        end
        local nodes_list = replace[name]
        if not nodes_list or type(nodes_list) ~= "table" or #nodes_list == 0 then
            return false, "Clipboard is empty. Run /copy first."
        end
        local state = clipboard_state[name]
        if not state then
            return false, "Clipboard state is missing. Run /copy again."
        end
        local total_steps = (state.steps + steps) % 4
        state.steps = total_steps
        local pivot = get_rotation_pivot(state, total_steps)
        local registered_nodes = core.registered_nodes
        for _, entry in ipairs(nodes_list) do
            entry.offset = rotate_offset(entry.base_offset or entry.offset, total_steps, pivot)
            local node_name = core.get_name_from_content_id(entry.data)
            local def = node_name and registered_nodes[node_name]
            if def then
                entry.param2 = rotate_param2(entry.base_param2 or entry.param2,
                    def.paramtype2, total_steps)
            end
        end
        for _, entry in ipairs(clipboard_entities[name] or {}) do
            entry.offset = rotate_offset(entry.base_offset or entry.offset, total_steps, pivot)
            entry.yaw = (entry.base_yaw or 0) - total_steps * math.pi / 2
        end
        return true, "Rotated clipboard by " .. (steps * 90)
            .. " degrees; total rotation is " .. (total_steps * 90) .. " degrees."
    end
})

core.register_chatcommand("copy", {
    privs = {server = true},
    description = "Copy blocks, block data and entities in the selected area to the clipboard",
    func = function(name)
        if not pos1[name] or not pos2[name] then return false, "Set /pos1 and /pos2 first." end
        local p = core.get_player_by_name(name)
        if not p then return false, "Player not found." end
        local p1, p2 = sort_pos(pos1[name], pos2[name])
        local origin_pos = pos1[name]
        local vm = core.get_voxel_manip()
        local minp, maxp = vm:read_from_map(p1, p2)
        local area = VoxelArea:new({MinEdge = minp, MaxEdge = maxp})
        local data = vm:get_data()
        local param1 = vm:get_light_data()
        local param2 = vm:get_param2_data()
        local air_cid = core.get_content_id("air")
        local in_shape = make_shape_filter(name, p1, p2)
        local nodes_list = {}
        local count = 0
        for z = p1.z, p2.z do
            for y = p1.y, p2.y do
                for x = p1.x, p2.x do
                    local i = area:index(x, y, z)
                    if in_shape(x, y, z) and data[i] ~= air_cid then
                        local offset = vector.new(x - origin_pos.x, y - origin_pos.y, z - origin_pos.z)
                        count = count + 1
                        nodes_list[count] = {
                            offset = offset,
                            data = data[i],
                            param1 = param1[i],
                            param2 = param2[i],
                            base_param2 = param2[i],
                            meta = encode_meta({x = x, y = y, z = z}),
                            timer = save_node_timer({x = x, y = y, z = z})
                        }
                    end
                end
            end
        end
        if count == 0 then
            return false, "No non-air nodes found in the selected area."
        end
        local min_offset
        for _, entry in ipairs(nodes_list) do
            local o = entry.offset
            if not min_offset then
                min_offset = vector.new(o)
            else
                min_offset.x = math.min(min_offset.x, o.x)
                min_offset.y = math.min(min_offset.y, o.y)
                min_offset.z = math.min(min_offset.z, o.z)
            end
        end
        for _, entry in ipairs(nodes_list) do
            entry.offset = vector.subtract(entry.offset, min_offset)
            entry.base_offset = vector.new(entry.offset)
        end
        local entities_list = {}
        for _, obj in ipairs(get_area_objects(p1, p2)) do
            if not obj:is_player() then
                local pos = obj:get_pos()
                local ent = obj:get_luaentity()
                if pos and ent and ent.name and not ENTITY_COPY_SKIP[ent.name]
                    and in_shape(pos.x, pos.y, pos.z) then
                    local staticdata = ""
                    if type(ent.get_staticdata) == "function" then
                        local ok, data_str = pcall(ent.get_staticdata, ent)
                        if ok and type(data_str) == "string" then
                            staticdata = data_str
                            if staticdata == "remove" then staticdata = "" end
                        end
                    end
                    local offset = vector.subtract(
                        vector.subtract(pos, origin_pos), min_offset)
                    entities_list[#entities_list + 1] = {
                        name = ent.name,
                        offset = offset,
                        base_offset = vector.new(offset),
                        staticdata = staticdata,
                        yaw = obj:get_yaw(),
                        base_yaw = obj:get_yaw()
                    }
                end
            end
        end
        replace[name] = nodes_list
        clipboard_entities[name] = entities_list
        clipboard_state[name] = get_clipboard_pivots(nodes_list)
        return true, "Copied " .. count .. " nodes and " .. #entities_list
            .. " entities to structural clipboard."
    end
})

core.register_chatcommand("paste", {
    privs = {server = true},
    func = function(name)
        local nodes_list = replace[name]
        if not nodes_list or type(nodes_list) ~= "table" or #nodes_list == 0 then
            return false, "Clipboard is empty. Run /copy first."
        end
        local p = core.get_player_by_name(name)
        if not p then return false, "Player not found." end
        local player_pos = vector.round(p:get_pos())
        local min_offset = vector.new(math.huge, math.huge, math.huge)
        local max_offset = vector.new(-math.huge, -math.huge, -math.huge)
        for _, entry in ipairs(nodes_list) do
            min_offset.x = math.min(min_offset.x, entry.offset.x)
            min_offset.y = math.min(min_offset.y, entry.offset.y)
            min_offset.z = math.min(min_offset.z, entry.offset.z)
            max_offset.x = math.max(max_offset.x, entry.offset.x)
            max_offset.y = math.max(max_offset.y, entry.offset.y)
            max_offset.z = math.max(max_offset.z, entry.offset.z)
        end
        local p1 = vector.add(player_pos, min_offset)
        local p2 = vector.add(player_pos, max_offset)
        local vm = core.get_voxel_manip()
        local minp, maxp = vm:read_from_map(p1, p2)
        local area = VoxelArea:new({MinEdge = minp, MaxEdge = maxp})
        local data = vm:get_data()
        local param1 = vm:get_light_data()
        local param2 = vm:get_param2_data()
        local indices = {}
        local old_nodes = {}
        local old_param1 = {}
        local old_param2 = {}
        local new_nodes = {}
        local new_param1 = {}
        local new_param2 = {}
        local old_meta = {}
        local new_meta = {}
        local positions = {}
        for idx, entry in ipairs(nodes_list) do
            local absolute_pos = vector.add(player_pos, entry.offset)
            local pos = {x = absolute_pos.x, y = absolute_pos.y, z = absolute_pos.z}
            positions[idx] = pos
            local i = area:index(absolute_pos.x, absolute_pos.y, absolute_pos.z)
            indices[idx] = i
            old_nodes[idx] = data[i]
            old_param1[idx] = param1[i]
            old_param2[idx] = param2[i]
            old_meta[idx] = {
                pos = pos,
                data = encode_meta(pos),
                timer = save_node_timer(pos)
            }
            data[i] = entry.data
            param1[i] = entry.param1
            param2[i] = entry.param2
            new_nodes[idx] = entry.data
            new_param1[idx] = entry.param1
            new_param2[idx] = entry.param2
            new_meta[idx] = {
                pos = pos,
                data = entry.meta,
                timer = entry.timer
            }
        end
        vm:set_data(data)
        vm:set_light_data(param1)
        vm:set_param2_data(param2)
        vm:update_liquids()
        vm:write_to_map()
        for _, entry in ipairs(new_meta) do
            clear_meta(entry.pos)
            apply_meta(entry.pos, entry.data)
            restore_node_timer(entry.pos, entry.timer)
        end
        activate_spawners(positions)
        local entity_spawns = {}
        local entity_p1 = vector.new(math.huge, math.huge, math.huge)
        local entity_p2 = vector.new(-math.huge, -math.huge, -math.huge)
        for _, entry in ipairs(clipboard_entities[name] or {}) do
            local spawn_pos = vector.add(player_pos, entry.offset)
            entity_spawns[#entity_spawns + 1] = {
                name = entry.name,
                pos = spawn_pos,
                staticdata = entry.staticdata,
                yaw = entry.yaw
            }
            entity_p1.x = math.min(entity_p1.x, spawn_pos.x)
            entity_p1.y = math.min(entity_p1.y, spawn_pos.y)
            entity_p1.z = math.min(entity_p1.z, spawn_pos.z)
            entity_p2.x = math.max(entity_p2.x, spawn_pos.x)
            entity_p2.y = math.max(entity_p2.y, spawn_pos.y)
            entity_p2.z = math.max(entity_p2.z, spawn_pos.z)
        end
        if #entity_spawns == 0 then
            entity_p1, entity_p2 = p1, p2
        else
            entity_p1 = vector.subtract(entity_p1, vector.new(3, 3, 3))
            entity_p2 = vector.add(entity_p2, vector.new(3, 3, 3))
        end
        paste_id_counter = paste_id_counter + 1
        local action = {
            action_type = "paste",
            p1 = p1,
            p2 = p2,
            entity_p1 = entity_p1,
            entity_p2 = entity_p2,
            paste_id = paste_id_counter,
            entities = entity_spawns,
            indices = indices,
            old_nodes = old_nodes,
            old_param1 = old_param1,
            old_param2 = old_param2,
            new_nodes = new_nodes,
            new_param1 = new_param1,
            new_param2 = new_param2,
            old_meta = old_meta,
            new_meta = new_meta,
            positions = positions
        }
        push_action(name, action)
        spawn_action_entities(action)
        return true, "Successfully pasted " .. #nodes_list .. " nodes and "
            .. #entity_spawns .. " entities relative to your location."
    end
})

local previous_is_protected = core.is_protected
function core.is_protected(pos, name)
	name = name or ""
	local area, area_name = find_protected_area(pos)
	if area and area_is_protected_from(area, name) then
		local player = core.get_player_by_name(name)
		if player and player:get_player_control().dig then
			start_mining(name, pos, area, area_name)
		end
		return true
	end
	return previous_is_protected(pos, name)
end

core.register_on_protection_violation(function(pos, name)
	local area = find_protected_area(pos)
	if area and area_is_protected_from(area, name) then
		notify_protection(name, area)
	end
end)

core.register_on_punchnode(function(pos, node, puncher, pointed_thing)
	if not puncher or not puncher:is_player() then return end
	local name = puncher:get_player_name()
	local area, area_name = find_protected_area(pos)
	if area and area_is_protected_from(area, name) then
		start_mining(name, pos, area, area_name)
	else
		mining_state[name] = nil
	end
end)

core.register_globalstep(function(dtime)
	for _, player in ipairs(core.get_connected_players()) do
		local name = player:get_player_name()
		local state = mining_state[name]
		if not player:get_player_control().dig then
			mining_state[name] = nil
		else
			local target_pos = get_player_dig_position(player)
			local area, area_name = target_pos and find_protected_area(target_pos)
			if area and area_is_protected_from(area, name) then
				state = start_mining(name, target_pos, area, area_name)
			elseif target_pos then
				mining_state[name] = nil
				state = nil
			elseif state then
				local player_pos = player:get_pos()
				if not player_pos
					or vector.distance(player_pos, state.pos) > MINING_REACH + 1 then
					mining_state[name] = nil
					state = nil
				end
			end

			if state then
				state.elapsed = state.elapsed + dtime
				while state.elapsed >= state.next_damage do
					local damage = state.next_damage
					state.next_damage = state.next_damage + 1
					if mcl_util and mcl_util.deal_damage then
						mcl_util.deal_damage(player, damage, {type = "generic"})
					else
						player:set_hp(math.max(0, player:get_hp() - damage))
					end
					core.record_protection_violation(state.pos, name)
				end
			end
		end
	end
end)

core.register_on_dieplayer(function(player)
	mining_state[player:get_player_name()] = nil
end)

core.register_on_leaveplayer(function(player)
	local name = player:get_player_name()
	mining_state[name] = nil
	last_protection_message[name] = nil
end)

local register_storage = dofile(core.get_modpath("replace") .. "/storage.lua")
protection_store = register_storage({
    pos1 = pos1,
    pos2 = pos2,
    protected_areas = protected_areas,
    push_action = push_action,
    make_shape_filter = make_shape_filter,
    encode_meta = encode_meta,
    apply_meta = apply_meta,
    clear_meta = clear_meta,
    save_node_timer = save_node_timer,
    restore_node_timer = restore_node_timer,
    activate_spawners = activate_spawners,
})
