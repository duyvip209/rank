-- DUY_DUY_SETTINGS_V1
-- Repo duyvip453/rank: local setting2.lua -> GitHub setting.lua.
-- FARM / AUTOMATIC / MAIL / WEBHOOK / OPTIMIZE: logic nền đóng gói độc lập.
-- Defaults / SetRankMode / Configure / Stop đặt cuối; anti-AFK luôn bật khi Configure.
-- Chức năng nền độc lập; không tải mã từ tài khoản khác.
local resolveItemList=(function()
-- Chuẩn hóa danh sách launcher theo ID/tên trong Directory; không chạy worker.
local roman = {I=1, II=2, III=3, IV=4, V=5, VI=6, VII=7, VIII=8, IX=9, X=10, XI=11, XII=12}
local folders = {Pet="Pets", Consumable="Consumables", Enchant="Enchants", Misc="MiscItems", Currency="Currency",
    Potion="Potions", Fruit="Fruits", Flag="ZoneFlags", Egg="Eggs", Charm="Charms",
    Hoverboard="Hoverboards", Booth="Booths", Ultimate="Ultimates"}
local function trim(value) return tostring(value or ""):match("^%s*(.-)%s*$") end
return function(directory, class, values)
    assert(type(values) == "table", "Danh sách " .. tostring(class) .. " phải là bảng")
    local definitions
    for _, folder in ipairs({folders[class] or class, class .. "s", class}) do
        -- Directory của game có __index ném lỗi khi tên không tồn tại.
        local ok, found = pcall(function() return directory[folder] end)
        if ok and type(found) == "table" then definitions = found; break end
    end
    assert(type(definitions) == "table", "Không có Directory cho Class: " .. tostring(class))
    local function lookup(name)
        if type(rawget(definitions, name)) == "table" then return name end
        local found
        for id, definition in pairs(definitions) do
            if type(definition) == "table" and (definition.Name == name or definition.name == name) then
                assert(not found or found == id, "Tên trùng, hãy dùng ID: " .. name)
                found = id
            end
        end
        return found
    end
    local entries, labels, byName = {}, {}, {}
    for index, value in ipairs(values) do
        local structured = type(value) == "table"
        assert(structured or type(value) == "string", "Mục danh sách phải là chuỗi hoặc {id=..., tier=...}")
        local text = trim(structured and (value.id or value.name) or value)
        assert(text ~= "", "Tên/ID trống tại dòng " .. index)
        local id, tier = lookup(text), nil
        if not id then
            local base, suffix = text:match("^(.-)%s+%[Cấp (%d+)%]$")
            if not base then base, suffix = text:match("^(.-)%s+(%d+)$") end
            if not base then base, suffix = text:match("^(.-)%s+([IVX]+)$") end
            local parsed = suffix and (tonumber(suffix) or roman[suffix])
            if parsed and lookup(base) then id, tier = lookup(base), parsed end
        end
        assert(id, "Không tìm thấy " .. class .. " ID/tên: " .. text)
        if structured and value.tier ~= nil then
            local explicit = tonumber(value.tier) or roman[tostring(value.tier)]
            assert(not tier or tier == explicit, "Cấp mâu thuẫn: " .. text)
            tier = explicit
            assert(tier, "Cấp không hợp lệ: " .. text)
        end
        assert(not tier or (tier >= 1 and tier % 1 == 0 and tier < math.huge), "Cấp phải là số nguyên dương")
        assert(class ~= "Pet" or not tier, "Pet không dùng tier I/II/III")
        local name = structured and (id .. (tier and (" [Cấp " .. tier .. "]") or "")) or text
        if not byName[name] then
            local entry = {name=name, id=id, tier=tier, family=structured and value.family or nil}
            entries[#entries+1], labels[#labels+1], byName[name] = entry, name, entry
        end
    end
    return entries, labels, byName
end

end)()
local moduleFactories={}

-- ==================== FARM ====================
moduleFactories.farm=function()
local features = {}
local player = game:GetService("Players").LocalPlayer
local playerPet = require(game:GetService("ReplicatedStorage").Library.Client.PlayerPet)
local originalSpeedMultiplier = playerPet.CalculateSpeedMultiplier
local client = game:GetService("ReplicatedStorage").Library.Client
local tele = require(client.TeleportMapCmds)
local instancing = require(client.InstancingCmds)
local worlds = require(client.Parent.Util.WorldsUtil)

local dir = require(client.Parent.Directory)
local net = require(client.Network)
local map = require(client.MapCmds)
local zones = require(client.ZoneCmds)
local orb = require(client.OrbCmds.Orb)
local orbDist = orb.CollectDistance
local jobs = {}

-- Quản lý một vòng lặp farm theo khóa tính năng.
local function run(key, on, delay, step)
    if jobs[key] then
        task.cancel(jobs[key])
        jobs[key] = nil
    end
    if on then
        jobs[key] = task.defer(function()
            while true do
                if (key=="buy" or key=="petSlot" or key=="eggSlot") and instancing.GetInstanceID()~=nil then
                    task.wait(delay)
                    continue
                end
                local ok, more = pcall(step)
                if ok and more == false then break end
                task.wait(type(more) == "number" and more or delay)
            end
            jobs[key] = nil
        end)
    end
end

-- Nhân tốc độ di chuyển của pet thuộc người chơi hiện tại.
local function boostedSpeedMultiplier(pet)
    local multiplier = originalSpeedMultiplier(pet)
    return pet.owner == player and multiplier * 100 or multiplier
end
-- Cày / Tốc độ thú cưng vô hạn
features.FarmInfinityPetSpeed = {
    duy = function(enabled)
        playerPet.CalculateSpeedMultiplier = enabled and boostedSpeedMultiplier or originalSpeedMultiplier
    end,
}

-- Fast Farm dùng đội pet mạnh nhất theo Equip Best.
local petCmds = require(client.PetCmds)
local breakableFrontend = require(client.BreakableFrontend)
local zoneParentType = require(client.Parent.Types.Breakables).ParentType.Zone
local fastFarmState
local targetPool:any={models={},pending={},connections={},nextScan=0}
local farmMetrics={scans=0,bulkSends=0,taps=0}
local function resetTargetPool()
    for _,connection in ipairs(targetPool.connections) do connection:Disconnect() end
    targetPool={models={},pending={},connections={},nextScan=0}
end
local function includeTarget(model)
    local parentType,parentId=model:GetAttribute("ParentType"),model:GetAttribute("ParentID")
    if parentType==nil or parentId==nil then targetPool.pending[model]=true
    elseif parentType==zoneParentType and parentId==targetPool.zone then targetPool.models[model]=true end
end

-- Xếp breaker trong vòng farm hiện tại theo chest và lượng máu.
local function fastFarmTargets(zone,skipSort)
    local things = workspace:FindFirstChild("__THINGS")
    local folder = things and things:FindFirstChild("Breakables")
    local targets = {}
    if not folder then
        if targetPool.folder then resetTargetPool() end
        return targets
    end
    if targetPool.folder~=folder or targetPool.zone~=zone then
        resetTargetPool();targetPool.folder=folder;targetPool.zone=zone
        targetPool.connections={folder.ChildAdded:Connect(includeTarget),folder.ChildRemoved:Connect(function(model)
            targetPool.models[model]=nil;targetPool.pending[model]=nil
        end)}
    end
    if os.clock()>=targetPool.nextScan then
        targetPool.nextScan=os.clock()+2;farmMetrics.scans+=1
        table.clear(targetPool.models);table.clear(targetPool.pending)
        for _,model in ipairs(folder:GetChildren()) do includeTarget(model) end
    end
    for model in pairs(targetPool.pending) do
        local parentType,parentId=model:GetAttribute("ParentType"),model:GetAttribute("ParentID")
        if model.Parent~=folder or (parentType~=nil and parentId~=nil) then
            targetPool.pending[model]=nil
            if model.Parent==folder then includeTarget(model) end
        end
    end
    for model in pairs(targetPool.models) do
        if model.Parent~=folder then targetPool.models[model]=nil;continue end
        if model:GetAttribute("ParentType") ~= zoneParentType or model:GetAttribute("ParentID") ~= zone then
            continue
        end
        local uid = model:GetAttribute("BreakableUID")
        local data = uid and breakableFrontend.Get(uid)
        if not data or data.health <= 0 or data.disableDamage then continue end
        local owner = data.modifier and data.modifier.Owner
        if owner and owner ~= player.Name then continue end

        table.insert(targets, { uid = uid, health = data.health, chest = data.class == "Chest" })
    end
    if not skipSort then table.sort(targets, function(a, b)
        if a.chest ~= b.chest then return a.chest end
        if a.health ~= b.health then return a.health < b.health end
        return tostring(a.uid) < tostring(b.uid)
    end) end
    return targets
end

-- Thu hồi pet còn nhắm vào breaker do Fast Farm gán.
local function clearFastFarmTargets(pets, assigned)
    for _, pet in pairs(pets) do
        local uid = pet.euid and assigned[pet.euid]
        if uid and pet:GetTargetType() == "Breakable" and pet:GetTargetValue() == uid then
            pet:ClearTarget()
        end
    end
    table.clear(assigned)
end

-- Gửi cả đội pet theo lô và ưu tiên giữ mục tiêu còn sống.
local function fastFarmStep(state)
    local zone = map.IsInDottedBox() and map.GetCurrentZone() or nil
    local pets = playerPet.GetByPlayer(player) or {}
    if zone ~= state.zone then
        clearFastFarmTargets(pets, state.assigned)
        state.zone = zone
    end
    if not zone then
        if targetPool.folder then resetTargetPool() end
        return
    end

    local now = os.clock()
    if now >= state.nextEquip then
        petCmds.EquipBest()
        state.nextEquip = now + 15
    end

    local targets = fastFarmTargets(zone)
    if #targets == 0 then
        clearFastFarmTargets(pets, state.assigned)
        return
    end

    local assigned, eligible, counts, idle = {}, {}, {}, {}
    for _, target in ipairs(targets) do eligible[target.uid] = true end
    for _, pet in pairs(pets) do
        local id = pet.euid
        if id == nil then continue end
        local uid = state.assigned[id]
        if uid and eligible[uid] then
            assigned[id] = uid
            counts[uid] = (counts[uid] or 0) + 1
        else
            table.insert(idle, id)
        end
    end
    for _, id in ipairs(idle) do
        local best = targets[1].uid
        for _, target in ipairs(targets) do
            if (counts[target.uid] or 0) < (counts[best] or 0) then best = target.uid end
            if not counts[best] then break end
        end
        assigned[id] = best
        counts[best] = (counts[best] or 0) + 1
    end

    if not next(assigned) then
        table.clear(state.assigned)
        return
    end
    local changed, mismatch = false, false
    for id, uid in pairs(assigned) do
        if state.lastSent[id] ~= uid then
            changed = true
            break
        end
    end
    for id in pairs(state.lastSent) do if assigned[id]==nil then changed=true;break end end
    for _,pet in pairs(pets) do
        local uid=pet.euid and assigned[pet.euid]
        if uid and (pet:GetTargetType()~="Breakable" or pet:GetTargetValue()~=uid) then mismatch=true;break end
    end
    if (changed or mismatch) and now >= state.nextSend then
        net.Fire("Breakables_JoinPetBulk", assigned)
        state.lastSent=table.clone(assigned)
        farmMetrics.bulkSends+=1
        state.nextSend = now + 0.25
    end
    state.assigned = assigned
    if not jobs.tap then
        net.UnreliableFire("Breakables_PlayerDealDamage", targets[1].uid)
        farmMetrics.taps+=1
    end
end

-- Bật Fast Farm từ toggle có sẵn trong tab farm.
features.FarmFastFarm = {
    duy = function(on)
        if on then
            if fastFarmState then return end
            local state = { assigned = {}, lastSent={}, nextEquip = 0, nextSend = 0 }
            fastFarmState = state
            run("fastFarm", true, 0.2, function() fastFarmStep(state) end)
        elseif fastFarmState then
            run("fastFarm", false)
            local state = fastFarmState
            fastFarmState = nil
            clearFastFarmTargets(playerPet.GetByPlayer(player) or {}, state.assigned)
            if not jobs.tap then resetTargetPool() end
        end
    end,
}


-- Tự đánh một breakable ngẫu nhiên trong zone hiện tại.
features.FarmAutoTap = {
    duy = function(on)
        run("tap", on, 0.08, function()
            local zone = map.GetCurrentZone()
            if not zone then return end

            local targets=fastFarmTargets(zone,true)
            if #targets > 0 then
                net.UnreliableFire("Breakables_PlayerDealDamage", targets[math.random(#targets)].uid)
                farmMetrics.taps+=1
            end
        end)
        if not on and not jobs.fastFarm then resetTargetPool() end
    end,
}
features.FarmFastFarm.metrics=function()return table.clone(farmMetrics)end


-- Thử mua area kế tiếp mỗi 5 giây.
features.FarmAutoBuyNextArea = {
    duy = function(on)
        run("buy", on, 5, function()
            -- Game lấy khu cao nhất đã mở rồi cộng 1.
            local _, nextZone = zones.GetNextZone()
            if nextZone then
                net.Invoke("Zones_RequestPurchase", nextZone._id)
            end
        end)
    end,
}

-- Mở rộng bán kính nhặt orb khi bật toggle.
features.FarmAutoCollectOrb = {
    duy = function(on)
        -- Dùng luồng nhặt có sẵn của game với bán kính lớn hơn.
        orb.CollectDistance = on and 150 or orbDist
    end,
}

-- Mỗi tính năng có thể yêu cầu dịch chuyển mà không tắt toggle của người dùng.
local function teleportFeature(setEnabled)
    local owners = {}
    local sharedFeatures
    -- Giữ vòng teleport chạy khi còn ít nhất một tính năng yêu cầu.
    local function request(owner, on, shared)
        local previousShared = sharedFeatures
        sharedFeatures = shared or sharedFeatures
        local wasEnabled = next(owners) ~= nil
        owners[owner] = on and true or nil
        local enabled = next(owners) ~= nil
        if enabled ~= wasEnabled or (enabled and sharedFeatures ~= previousShared) then
            setEnabled(enabled, sharedFeatures)
        end
    end
    return {
        duy = function(on, shared) request("farm", on, shared) end,
        request = request,
    }
end

-- Tọa độ cố định được quản lý riêng trong id area.lua.
local areaData
local areaDataWarning
-- Tải bảng tọa độ area từ GitHub và giữ trong phiên.
local function getAreaData()
    if areaData then return areaData end
    local ok, result = pcall(function()
        return (function()
-- Mỗi dòng: [area] = {x, y, z}. Dùng số area toàn game.
-- Dán toàn bộ output của collect areas.lua để thay nội dung file này.
-- Area chưa có tọa độ sẽ không teleport.
return {
    -- Tọa độ các area thuộc World 1.
    [1] = { 
[1] = {219.5340576171875, 13.276992797851562, -205.04571533203125},
  [2] = {371.528015137, 17.277000427, -204.643005371},
    [3] = {530.436218262, 17.276992798, -204.500427246},
      [4] = {689.057922363, 17.276992798, -204.739868164},
    [5] = {847.730773926, 17.276992798, -181.151062012},
  [6] = {847.730773926, 17.276992798, 2.869628906},
[7] = {693.013916016, 17.276992798, 27.527542114},
  [8] = {533.096862793, 17.276992798, 27.832733154},
    [9] = {375.098388672, 17.276992798, 28.332061768},
      [10] = {215.588745117, 17.276992798, 54.348831177},
        [11] = {215.588745117, 17.276992798, 237.495315552},
      [12] = {374.897094727, 17.276992798, 263.911468506},
    [13] = {532.996704102, 17.276992798, 263.911468506},
  [14] = {693.097656250, 17.276992798, 264.493316650},
[15] = {850.236877441, 17.276992798, 289.556304932},
  [16] = {850.511901855, 17.276992798, 472.604492188},
    [17] = {694.143554688, 17.276992798, 498.183349609},
      [18] = {534.148803711, 17.276992798, 498.183349609},
        [19] = {372.869506836, 17.276992798, 498.183349609},
      [20] = {214.070678711, 17.276992798, 498.183349609},
    [21] = {214.069091797, -32.639465332, 758.146118164},
  [22] = {373.324096680, -32.709640503, 784.468322754},
[23] = {534.403137207, -32.709640503, 784.468322754},
  [24] = {810.185791016, 17.276992798, 784.387817383},
    [25] = {970.385620117, 17.276992798, 809.872802734},
      [26] = {970.385620117, 17.276992798, 993.215148926},
        [27] = {824.157043457, 17.276992798, 1018.313049316},
      [28] = {666.257568359, 17.276992798, 1018.313049316},
    [29] = {512.755737305, 17.276992798, 1018.313049316},
  [30] = {361.125732422, 17.276779175, 1042.642456055},
[31] = {361.125976562, 17.276992798, 1231.018798828},
  [32] = {512.836914062, 17.276992798, 1256.832641602},
    [33] = {662.380737305, 17.276992798, 1256.832641602},
      [34] = {811.870361328, 17.276992798, 1256.832641602},
        [35] = {964.750305176, 17.276992798, 1256.832641602},
      [36] = {1121.591796875, 17.276992798, 1281.214721680},
    [37] = {1121.591796875, 17.276992798, 1469.695190430},
  [38] = {968.566772461, 17.276992798, 1494.050659180},
[39] = {819.110046387, 16.585269928, 1494.050659180},
  [40] = {662.719848633, 17.276992798, 1520.254150391},
    [41] = {662.719848633, 17.276992798, 1707.840209961},
      [42] = {815.033752441, 17.276992798, 1733.475341797},
        [43] = {963.786132812, 17.276992798, 1733.475341797},
      [44] = {1112.056762695, 17.276992798, 1733.475341797},
    [45] = {1260.956665039, 17.276992798, 1733.475341797},
  [46] = {1416.591796875, 13.276992797851562, 1757.7147216796875},
[47] = {1417.493164062, 17.276992798, 1928.445312500},
  [48] = {1416.591796875, 17.276992798, 2094.928710938},
    [49] = {1258.331665039, 17.276992798, 2120.725341797},
      [50] = {1093.066650391, 17.276992798, 2118.436523438},
        [51] = {734.831665039, 17.276992798, 2120.725341797},
      [52] = {574.831665039, 17.276992798, 2120.725341797},
    [53] = {416.331665039, 17.276992798, 2120.725341797},
  [54] = {257.166687012, 17.277011871, 2145.090332031},
[55] = {258.016052246, 17.277000427, 2312.022460938},
  [56] = {258.015991211, 17.277000427, 2470.522460938},
    [57] = {257.166687012, 17.277011871, 2639.223632812},
      [58] = {415.762329102, 17.277011871, 2663.613037109},
        [59] = {575.448608398, 17.277000427, 2664.886474609},
      [60] = {733.948608398, 17.277000427, 2664.886474609},
    [61] = {892.448608398, 17.277000427, 2664.886474609},
  [62] = {1050.948608398, 17.277000427, 2664.886474609},
[63] = {1209.842529297, 17.276992798, 2688.714843750},
  [64] = {1209.327148438, 17.277000427, 2862.068847656},
    [65] = {1209.327148438, 17.277000427, 3020.818847656},
      [66] = {1209.841796875, 17.276992798, 3193.695312500},
        [67] = {1050.064941406, 17.277000427, 3218.122070312},
        [68] = {890.464965820, 17.277000427, 3218.122070312},
        [69] = {732.164978027, 17.277000427, 3218.122070312},
        [70] = {573.914978027, 17.277000427, 3218.122070312},
        [71] = {415.414978027, 17.277000427, 3218.122070312},
        [72] = {257.666687012, 17.277011871, 3244.090820312},
        [73] = {257.222534180, 17.277008057, 3411.014648438},
        [74] = {258.877136230, 17.277000427, 3566.609375000},
        [75] = {258.236633301, 17.277015686, 3730.630615234},
        [76] = {412.301391602, 17.277008057, 3739.108398438},
        [77] = {572.801391602, 17.277008057, 3739.108398438},
        [78] = {909.051391602, -32.722991943, 3739.108398438},
        [79] = {1069.843261719, -32.735702515, 3763.714843750},
        [80] = {1069.790771484, -32.678710938, 3936.581787109},
        [81] = {1069.790771484, -32.678710938, 4094.681884766},
        [82] = {1069.843261719, -32.735702515, 4267.762207031},
        [83] = {737.210205078, 17.277008057, 4290.522460938},
        [84] = {577.210205078, 17.277008057, 4290.522460938},
        [85] = {416.210205078, 17.277008057, 4290.522460938},
        [86] = {255.210205078, 17.277008057, 4290.522460938},
        [87] = {95.460205078, 17.277008057, 4290.522460938},
        [88] = {-64.661804199, 17.264293671, 4315.300781250},
        [89] = {-64.787109375, 17.277008057, 4488.111328125},
        [90] = {-64.787109375, 117.277008057, 4850.611328125},
        [91] = {-64.787109375, 117.277008057, 5007.861328125},
        [92] = {-64.787109375, 117.277008057, 5166.111328125},
        [93] = {-64.787109375, 117.277008057, 5327.111328125},
        [94] = {-64.787109375, 117.277008057, 5488.111328125},
        [95] = {-64.787109375, 113.27700805664062, 5647.611328125},
        [96] = {-64.787109375, 117.277008057, 5804.861328125},
        [97] = {-64.787109375, 117.277008057, 5962.111328125},
        [98] = {-64.787109375, 117.277008057, 6119.361328125},
        [99] = {-64.787109375, 160.601669312, 6431.361328125},
    },
    -- Tọa độ các area thuộc World 2.
    [2] = { 
    [100] = {-9886.000000000, 17.271324158, -383.510742188},
        [101] = {-9726.442382812, 17.276992798, -383.490234375},
        [102] = {-9568.442382812, 17.276992798, -383.490234375},
        [103] = {-9410.192382812, 17.276992798, -383.490234375},
        [104] = {-9251.942382812, 17.276992798, -383.490234375},
        [105] = {-9095.041992188, 17.276992798, -383.990234375},
        [106] = {-8936.942382812, 17.276992798, -383.490234375},
        [107] = {-8779.041992188, 17.276992798, -383.490234375},
        [108] = {-8620.442382812, 17.276992798, -383.490234375},
        [109] = {-8463.142578125, 17.276992798, -383.490234375},
        [110] = {-8304.762695312, 17.276992798, -359.443359375},
        [111] = {-8304.954101562, 17.276992798, -188.566406250},
        [112] = {-8304.954101562, 17.276992798, -30.765625000},
        [113] = {-8304.236328125, -32.639457703, 241.896591187},
        [114] = {-8575.572265625, 16.026992798, 266.477539062},
        [115] = {-8734.822265625, 16.026992798, 266.477539062},
        [116] = {-8893.572265625, 16.026992798, 266.477539062},
        [117] = {-9052.572265625, 16.026992798, 266.477539062},
        [118] = {-9211.818359375, 16.026992798, 266.477539062},
        [119] = {-9371.072265625, 16.026992798, 266.477539062},
        [120] = {-9528.97265625, 16.026992797851562, 266.4775390625},
        [121] = {-9782.222656250, 59.026992798, 266.477539062},
        [122] = {-9950.722656250, 59.026992798, 267.477539062},
        [123] = {-9974.249023438, 126.776992798, 577.444335938},
        [124] = {-9974.374023438, 126.776992798, 776.644531250},
        [125] = {-9973.120117188, 126.777000427, 979.146240234},
        [126] = {-9677.972656250, 59.026992798, 1001.227539062},
        [127] = {-9425.880859375, 16.026992798, 1002.509765625},
        [128] = {-9267.031250000, 16.026992798, 1002.509765625},
        [129] = {-9108.281250000, 16.026992798, 1002.509765625},
        [130] = {-8948.481445312, 16.026992798, 1002.509765625},
        [131] = {-8778.181640625, 16.026992798, 1001.809753418},
        [132] = {-8753.578125000, 16.026992798, 1160.041015625},
        [133] = {-8753.578125000, 16.026992798, 1319.641113281},
        [134] = {-8753.578125000, 16.026992798, 1478.541015625},
        [135] = {-8753.578125000, 16.026992798, 1637.291015625},
        [136] = {-8753.578125000, 16.026992798, 1795.221191406},
        [137] = {-8753.578125000, 16.026992798, 1955.630859375},
        [138] = {-8753.578125000, 16.026992798, 2114.090332031},
        [139] = {-8777.709960938, 15.986244202, 2272.175781250},
        [140] = {-8949.942382812, 16.026992798, 2267.829101562},
        [141] = {-9108.482421875, 16.026992798, 2267.829101562},
        [142] = {-9267.232421875, 16.026992798, 2267.829101562},
        [143] = {-9425.831054688, 16.026992798, 2267.829101562},
        [144] = {-9584.532226562, 16.026992798, 2267.829101562},
        [145] = {-9743.40234375, 16.026992797851562, 2267.8291015625},
        [146] = {-9901.852539062, 16.026992798, 2267.829101562},
        [147] = {-10060.062500000, 16.026992798, 2267.829101562},
        [148] = {-10218.663085938, 16.026992798, 2267.829101562},
        [149] = {-10377.403320312, 16.026992798, 2267.829101562},
        [150] = {-10547.336914062, 15.986244202, 2270.480957031},
        [151] = {-10570.601562500, 16.026992798, 2428.558837891},
        [152] = {-10570.601562500, 16.026992798, 2587.458740234},
        [153] = {-10584.871093750, 15.986244202, 2758.940673828},
        [154] = {-10427.095703125, 16.026992798, 2777.791259766},
        [155] = {-10269.496093750, 16.026992798, 2777.791259766},
        [156] = {-10110.795898438, 16.026992798, 2777.791259766},
        [157] = {-9952.895507812, 16.026992798, 2777.791259766},
        [158] = {-9793.668945312, 15.986244202, 2779.391113281},
        [159] = {-9782.799804688, 16.026992798, 2949.748535156},
        [160] = {-9782.597656250, 16.026992798, 3109.801269531},
        [161] = {-9777.918945312, 15.986244202, 3284.740966797},
        [162] = {-9935.546875000, 16.026992798, 3282.021484375},
        [163] = {-10095.778320312, 16.026992798, 3282.604980469},
        [164] = {-10254.778320312, 16.026992798, 3282.604980469},
        [165] = {-10413.877929688, 16.026992798, 3282.604980469},
        [166] = {-10570.778320312, 16.026992798, 3282.604980469},
        [167] = {-10729.578125000, 16.026992798, 3282.604980469},
        [168] = {-10888.578125000, 16.026992798, 3282.604980469},
        [169] = {-11046.978515625, 16.026992798, 3282.604980469},
        [170] = {-11218.607421875, 15.986244201660156, 3267.993896484375},
        [171] = {-11238.144531250, 16.026992798, 3425.878417969},
        [172] = {-11238.144531250, 16.026992798, 3582.678466797},
        [173] = {-11238.144531250, 16.026992798, 3740.478515625},
        [174] = {-11238.144531250, 16.026992798, 3898.438476562},
        [175] = {-11235.371093750, 15.986244202, 4069.440429688},
        [176] = {-11077.531250000, 16.026992798, 4089.509765625},
        [177] = {-10918.630859375, 16.026992798, 4089.509765625},
        [178] = {-10759.531250000, 16.026992798, 4089.509765625},
        [179] = {-10600.630859375, 16.026992798, 4089.009765625},
        [180] = {-10441.870117188, 16.026992798, 4088.366943359},
        [181] = {-10282.969726562, 16.026992798, 4087.867919922},
        [182] = {-10111.319335938, 15.986244202, 4088.007080078},
        [183] = {-10083.375000000, 16.026992798, 4246.471679688},
        [184] = {-10083.375000000, 16.026992798, 4406.004882812},
        [185] = {-10084.463867188, 15.986244202, 4577.757812500},
        [186] = {-10242.582031250, 16.026992798, 4605.658203125},
        [187] = {-10401.196289062, 16.026992798, 4605.658203125},
        [188] = {-10559.916992188, 16.026992798, 4605.658203125},
        [189] = {-10718.716796875, 16.026992798, 4605.658203125},
        [190] = {-10877.732421875, 16.026992798, 4605.908203125},
        [191] = {-11048.620117188, 15.986244202, 4604.682617188},
        [192] = {-11068.301757812, 16.027000427, 4760.956054688},
        [193] = {-11067.877929688, 16.026992798, 4919.374023438},
        [194] = {-11067.8779296875, 12.026992797851562, 5078.3740234375},
        [195] = {-11067.877929688, 16.026992798, 5236.374023438},
        [196] = {-11067.877929688, 16.026992798, 5394.374023438},
        [197] = {-11067.877929688, 16.026992798, 5553.273437500},
        [198] = {-11067.877929688, 16.026992798, 5712.073242188},
        [199] = {-11067.877929688, 16.026992798, 5871.073242188},
    },
    -- Tọa độ các area thuộc World 3.
    [3] = { 
        [200] = {-2794.683105469, 17.441467285, -8503.563476562},
        [201] = {-2631.645019531, 17.441467285, -8503.762695312},
        [202] = {-2467.703613281, 17.441467285, -8503.820312500},
        [203] = {-2305.400878906, 18.191467285, -8505.840820312},
        [204] = {-2141.62109375, 14.19146728515625, -8505.990234375},
        [205] = {-2684.145019531, 234.822799683, -12964.686523438},
        [206] = {-3304.645019531, 294.822814941, -12966.936523438},
        [207] = {-3894.145019531, 413.916870117, -12968.737304688},
        [208] = {-4295.795410156, 595.767395020, -12942.186523438},
        [209] = {-4758.545410156, 706.367431641, -12955.386718750},
        [210] = {-2684.79345703125, 221.35311889648438, -22099.36328125},
        [211] = {-2308.027343750, 201.535705566, -22096.976562500},
        [212] = {-2689.240722656, 200.785705566, -21726.455078125},
        [213] = {-3062.263671875, 199.410705566, -22093.687500000},
        [214] = {-2685.490234375, 198.860702515, -22473.281250000},
        [215] = {779.854736328, 17.441467285, -14305.637695312},
        [216] = {942.104736328, 17.441467285, -14305.637695312},
        [217] = {1103.979736328, 17.441467285, -14305.637695312},
        [218] = {1265.479736328, 17.441467285, -14305.637695312},
        [219] = {1427.479736328, 17.441467285, -14305.637695312},
        [220] = {779.854736328125, 17.44146728515625, -36305.63671875},
        [221] = {942.104736328, 17.441467285, -36305.636718750},
        [222] = {1103.979736328, 17.441467285, -36305.636718750},
        [223] = {1265.479736328, 17.441467285, -36305.636718750},
        [224] = {1427.479736328125, 17.44146728515625, -36305.63671875},
        [225] = {779.854736328, 17.441467285, -24948.794921875},
        [226] = {942.104736328, 17.441467285, -24948.794921875},
        [227] = {1103.979736328, 17.441467285, -24948.794921875},
        [228] = {1265.479736328, 17.441467285, -24948.794921875},
        [229] = {1427.479736328125, 14.44146728515625, -24948.794921875},
        [230] = {5457.054687500, 17.441467285, -20569.093750000},
        [231] = {5806.284179688, 102.638389587, -20569.093750000},
        [232] = {6156.297851562, 198.691513062, -20569.093750000},
        [233] = {6605.690429688, 317.441467285, -20569.093750000},
        [234] = {6986.8046875, 417.44146728515625, -20569.09375},
        [235] = {8684.754882812, 212.441467285, -11318.494140625},
        [236] = {8855.354492188, 212.441467285, -11318.494140625},
        [237] = {9023.304687500, 212.441467285, -11318.494140625},
        [238] = {9182.754882812, 212.441467285, -11318.494140625},
        [239] = {9345.304687500, 212.441467285, -11318.494140625},
    },
    -- Tọa độ các area thuộc World 4.
    [4] = { 
        [240] = {-15715.000000000, 17.271324158, -383.510742188},
        [241] = {-15555.442382812, 17.276992798, -383.490234375},
        [242] = {-15397.442382812, 17.276992798, -383.490234375},
        [243] = {-15239.192382812, 17.276992798, -383.490234375},
        [244] = {-15080.942382812, 17.276992798, -383.490234375},
        [245] = {-14924.041992188, 17.276992798, -383.990234375},
        [246] = {-14765.942382812, 17.276992798, -383.490234375},
        [247] = {-14608.041992188, 17.276992798, -383.490234375},
        [248] = {-14449.442382812, 17.276992798, -383.490234375},
        [249] = {-14290.768554688, 17.276992798, -359.901062012},
        [250] = {-14289.756835938, 17.276992798, -188.457199097},
        [251] = {-14289.756835938, 17.276992798, -29.837184906},
        [252] = {-14289.756835938, 17.276992798, 128.282806396},
        [253] = {-14289.756835938, 17.276992798, 286.172790527},
        [254] = {-14290.768554688, 17.276992798, 456.386169434},
        [255] = {-14450.633789062, 17.276992798, 481.905181885},
        [256] = {-14609.523437500, 17.276992798, 481.905181885},
        [257] = {-14767.483398438, 17.276992798, 481.905181885},
        [258] = {-14923.703125000, 17.276992798, 481.905181885},
        [259] = {-15083.518554688, 17.276992798, 505.542907715},
        [260] = {-15081.930664062, 17.276992798, 676.655090332},
        [261] = {-15081.930664062, 17.276992798, 835.455078125},
        [262] = {-15081.930664062, 17.276992798, 993.455078125},
        [263] = {-15081.930664062, 17.276992798, 1152.455078125},
        [264] = {-15058.228515625, 17.276992798, 1313.508789062},
        [265] = {-14885.829101562, 17.981407166, 1312.447143555},
        [266] = {-14727.206054688, 18.440612793, 1312.447143555},
        [267] = {-14567.705078125, 18.041351318, 1312.227905273},
        [268] = {-14409.354492188, 18.041351318, 1312.227905273},
        [269] = {-14251.768554688, 17.276992798, 1338.098876953},
        [270] = {-14250.506835938, 17.276992798, 1509.042724609},
        [271] = {-14250.506835938, 17.276992798, 1667.662841797},
        [272] = {-14250.506835938, 17.276992798, 1825.782714844},
        [273] = {-14250.506835938, 17.276992798, 1983.672851562},
        [274] = {-14251.518554688, 17.276992798, 2153.886230469},
        [275] = {-14411.460937500, 17.276992798, 2179.477539062},
        [276] = {-14569.460937500, 17.276992798, 2179.477539062},
        [277] = {-14726.960937500, 17.276992798, 2179.477539062},
        [278] = {-14885.210937500, 17.276992798, 2179.477539062},
        [279] = {-15044.768554688, 17.276992798, 2202.792724609},
    },
}


        end)()
    end)
    if ok and type(result) == "table" and type(result[1]) == "table" then
        areaData = result
        return areaData
    end
    local reason = ok and "File phải return bảng tọa độ theo world, ví dụ [1] = {...}." or tostring(result)
    if areaDataWarning ~= reason then
        areaDataWarning = reason
        warn("[Auto Tele] id area.lua: " .. reason)
    end
end

-- Area mục tiêu = best area đã mở, giới hạn theo world đang đứng.
local function getTargetArea(world)
    local best, maxArea = 0, 0
    for id, zone in pairs(dir.Zones) do
        if zone.WorldNumber == world then
            maxArea = math.max(maxArea, zone.ZoneNumber)
        end
        if zone.ZoneNumber > best and zones.Owns(id) then
            best = zone.ZoneNumber
        end
    end
    if world == 1 then maxArea = math.min(maxArea, 99) end
    if best == 0 or maxArea == 0 then return end
    return math.min(best, maxArea)
end

-- Chỉ so X/Z; dung sai nhỏ tránh tele lại do sai số tọa độ.
local areaXZTolerance = 0.1

-- Đưa nhân vật về tọa độ đã lưu của area mục tiêu.
features.FarmTeleToBestArea = teleportFeature(function(on, shared)
    local eventTele = shared and shared.EventTeleToBestArea
    if eventTele then eventTele.duy(on, shared) end
    run("area", on, 3, function()
        -- Không kéo nhân vật từ một instance về tọa độ overworld.
        if instancing.GetInstanceID() ~= nil then return end
        local char = player.Character
        local world = worlds.GetWorldNumber()
        if not char or not char:FindFirstChild("HumanoidRootPart") or not world then return end
        local target = getTargetArea(world)
        if not target then return end

        local data = getAreaData()
        local entry = data and data[world]
        if not entry then return end
        local position = entry[target]
        -- Chưa điền tọa độ: chờ, không tự dò map hoặc teleport của game.
        if type(position) == "table" and type(position[1]) == "number" and type(position[2]) == "number" and type(position[3]) == "number" then
            -- HttpGet có thể yield: kiểm tra lại trước khi dịch chuyển.
            if instancing.GetInstanceID() ~= nil then return end
            if player.Character ~= char or worlds.GetWorldNumber() ~= world then return end
            if getTargetArea(world) ~= target then return end
            local current = char:GetPivot().Position
            if math.abs(current.X - position[1]) <= areaXZTolerance
                and math.abs(current.Z - position[3]) <= areaXZTolerance then return end
            char:PivotTo(CFrame.new(position[1], position[2], position[3]))
        end
    end)
end)

-- Dịch chuyển tới world cao nhất đã mở.
features.FarmTeleToBestWorld = teleportFeature(function(on)
    run("world", on, 5, function()
        local cur = worlds.GetWorldNumber()
        if not cur then return end

        for id = 4, cur + 1, -1 do
            if tele.CanTeleportToWorldRaw(id) then
                net.Invoke("World" .. id .. "Teleport")
                break
            end
        end
    end)
end)

-- Chỉ mua slot kế tiếp được rank cho phép; không quét remote ID 1..99 mãi.
local function updSlot(key, on, remote)
    local slotSave=require(client.Save)
    local slotRanks=require(client.RankCmds)
    local slotBundles=require(client.Parent.Util.EggSlotBundles)
    local slotBalance=require(client.Parent.Balancing)
    local slotCurrency=require(client.CurrencyCmds)
    local lastId,nextRetry=nil,0
    run(key, on, 0.5, function()
        local data=slotSave.Get()
        if not data then return 3 end
        local id,cost
        if key=="petSlot" then
            local purchased=data.PetSlotsPurchased
            if type(purchased)~="number" then return 3 end
            id=purchased+1
            if id>slotRanks.GetMaxPurchasableEquipSlots() then return 5 end
            cost=slotBalance.CalcPetSlotPrice(id)
        else
            local purchased=data.EggSlotsPurchased
            if type(purchased)~="number" then return 3 end
            for _,bundle in pairs(slotBundles.All()) do
                if bundle.Start==purchased+1 then
                    id=bundle.End;cost=0
                    for number=bundle.Start,bundle.End do cost+=slotBalance.CalcEggSlotPrice(number) end
                    break
                end
            end
            if not id or id>slotRanks.GetMaxPurchasableEggSlots() then return 5 end
        end
        if not slotCurrency.CanAfford("Diamonds",cost) then return 3 end
        if id==lastId and os.clock()<nextRetry then return end
        -- Chờ Save xác nhận; timeout trước khi thử lại kết quả chưa rõ.
        lastId,nextRetry=id,os.clock()+10
        net.Invoke(remote,id)
    end)
end

-- Gọi máy mua thêm slot trang bị pet.
features.FarmAutoPetSlot = {
    duy = function(on)
        updSlot("petSlot", on, "EquipSlotsMachine_RequestPurchase")
    end,
}

-- Gọi máy mua thêm slot mở trứng.
features.FarmAutoEggSlot = {
    duy = function(on)
        updSlot("eggSlot", on, "EggHatchSlotsMachine_RequestPurchase")
    end,
}

return features

end

-- ==================== AUTOMATIC ====================
moduleFactories.automatic=function()
local features = {}

-- Phần dùng chung
local lib = game:GetService("ReplicatedStorage").Library
local net = require(lib.Client.Network)
local save = require(lib.Client.Save)
local dir = require(lib.Directory)
local job
-- Khai báo ID quà theo thứ tự Auto Open xử lý.
local giftOrder = {
    "Gift Bag","Large Gift Bag","Mini Chest","Enchant Bundle","Large Enchant Bundle","Potion Bundle","Large Potion Bundle","Toy Bundle",
    "Flag Bundle",
    "Fruit Bundle",
    "Rainbow Mini Chest",
    "",
    "",
    
}

-- Điền ID tên enchant tại đây, mỗi dòng một ID đúng như trong game.
local enchantOrder = {
    "Tap Power","Criticals","Treasure Hunter","Strong Pets","Lucky Eggs","Coins","Diamonds","Magnet","Walkspeed","Chest Breaker","Large Taps","Tap Teamwork","Swift Taps","Explosive","Shiny Supercharge","Shiny Hunter","Angelic",
    "Demonic","Corruption","Fruity","Boss Chest Mimic",
    "Chest Mimic",
    "Lucky Block",
    "Fireworks",
    "Party Time",
    "Magic Orb",
    "Fortune",
    "Huge Hunter",
    "Super Lightning",
    "Happy Pets",
    "Massive Comet",
    "Boss Lucky Block",
    "Super Magnet",
    "Super Treasure Hunter",
    "Lucky Block Breaker",
    
}

local resolveCatalog
local enchantRules = {}
local giftByName = {}
local selectedGifts = {}
local openingGifts = false
local giftJob

-- Automatic / Tự nhận quà online
features.AutoClaimFreeGift = {
    duy = function(on)
        if job then task.cancel(job); job = nil end
        if not on then return end

        job = task.defer(function()
            while true do
                local data = save.Get()
                if data then
                    for _, gift in pairs(dir.FreeGifts) do
                        if gift.WaitTime <= data.FreeGiftsTime
                            and not table.find(data.FreeGiftsRedeemed, gift.Id) then
                            pcall(net.Invoke, "Redeem Free Gift", gift.Id)
                            break
                        end
                    end
                end
                task.wait(3)
            end
        end)
    end,
}

-- Automatic / Mở hết từng loại quà đã chọn.
-- Đếm số lượng còn lại của từng loại quà đã chọn.
local function readGiftAmounts()
    local data = save.Get()
    if not data then return nil end
    local misc = data.Misc or (data.Inventory and data.Inventory.Misc)
    if type(misc) ~= "table" then return nil end

    local amounts = {}
    for _, item in pairs(misc) do
        if selectedGifts[item.id] then
            amounts[item.id] = (amounts[item.id] or 0) + (item._am or 1)
        end
    end
    return amounts
end

-- Mở từng món cho tới khi hết loại quà đang xử lý.
local function openSelectedGifts()
    local current
    local retryDelay = 0.25
    while openingGifts do
        local amounts = readGiftAmounts()
        if amounts then
            if not current or not amounts[current] or amounts[current] <= 0 then
                current = nil
                for _, name in ipairs(giftOrder) do
                    local id = giftByName[name] and giftByName[name].id or name
                    if (amounts[id] or 0) > 0 then
                        current = id
                        retryDelay = 0.25
                        break
                    end
                end
            end

            if current then
                local before = amounts[current]
                local ok, success, reason = pcall(net.Invoke, "GiftBag_Open", current, 1)
                if ok and success then
                    retryDelay = 0.25
                    -- Chờ inventory xác nhận để lần kế tiếp đọc đúng số quà còn lại.
                    while openingGifts and selectedGifts[current] do
                        local live = readGiftAmounts()
                        if live and (live[current] or 0) < before then break end
                        task.wait(0.15)
                    end
                else
                    local message = tostring((ok and reason or (not ok and success)) or ""):lower()
                    local seconds = tonumber(message:match("([%d.]+)%s*second")) or 0
                    retryDelay = math.max(seconds, math.min(retryDelay * 2, 30))
                    task.wait(retryDelay)
                end
            else
                task.wait(2)
            end
        else
            task.wait(2)
        end
    end
    giftJob = nil
end

-- Xuất tính năng tự mở quà cho tab Automatic.
features.AutoOpenGifts = {
    configureCatalog = function(values, resolve)
        local entries, labels, byName = resolve(dir, "Misc", values)
        for _, entry in ipairs(entries) do
            assert(not entry.tier, "GiftBag_Open nhận ID quà, không chọn được tier; dùng đúng ID quà riêng")
        end
        giftOrder, giftByName = labels, byName
    end,
    getOptions = function() return table.clone(giftOrder) end,
    setSelection = function(values)
        selectedGifts = {}
        for _, name in ipairs(values or {}) do
            local id = giftByName[name] and giftByName[name].id or name
            selectedGifts[id] = true
        end
    end,
    duy = function(on)
        openingGifts = on
        if on and not giftJob then
            giftJob = task.defer(openSelectedGifts)
        end
    end,
}

-- Automatic / Enchant: thứ tự Add là thứ tự equip, tên trùng là nhiều quyển.
local enchantItems = require(lib.Items.EnchantItem)
local enchantCmds = require(lib.Client.EnchantCmds)
-- Giữ danh sách sách theo thứ tự Add.
local enchantWanted = {}
local enchantRevision = 0
local appliedEnchantRevision
local enchantJob

-- Đọc UID đang trang bị ở một slot enchant.
local function equippedAt(data, slot)
    local equipped = data.EquippedEnchants or {}
    return equipped[tostring(slot)] or equipped[slot]
end

-- Liệt kê slot enchant đã mở theo thứ tự equip.
local function enchantSlots(data)
    local slots = {}
    for slot = 1, enchantCmds.GetMaxEquippedEnchants() do slots[#slots + 1] = slot end
    for slot = 7, 6 + (data.MaxPaidEnchantsEquipped or 0) do slots[#slots + 1] = slot end
    return slots
end

-- Xếp các stack enchant trong kho từ cấp cao xuống thấp.
local function enchantCandidates()
    local items = {}
    for uid, item in pairs(enchantItems:All()) do
        items[#items + 1] = {
            uid = uid, name = item:GetId(), tier = item:GetTier(), amount = item:GetAmount(),
        }
    end
    table.sort(items, function(a, b)
        if a.tier == b.tier then return a.uid < b.uid end
        return a.tier > b.tier
    end)
    return items
end

-- Chọn từ cấp cao xuống thấp, trừ số bản sao đã dành cho các mục trước.
-- Hết sách hoặc mọi cấp đều bị từ chối: bỏ qua mục đó, tiếp tục mục kế.
local function enchantPlan(items, slots, rejected)
    local plan, used = {}, {}
    for index, name in ipairs(enchantWanted) do
        if #plan >= #slots then break end
        for _, item in ipairs(items) do
            if item.name == (enchantRules[name] and enchantRules[name].id or name)
                and (not enchantRules[name] or not enchantRules[name].tier or item.tier == enchantRules[name].tier)
                and not rejected[index .. ":" .. item.uid]
                and (used[item.uid] or 0) < item.amount then
                plan[#plan + 1] = {uid = item.uid, index = index}
                used[item.uid] = (used[item.uid] or 0) + 1
                break
            end
        end
    end
    return plan
end

-- Xuất tính năng trang bị theo danh sách Add Enchant.
features.AutoEquipEnchant = {
    configureCatalog = function(values, resolve)
        local _, labels, byName = resolve(dir, "Enchant", values)
        enchantOrder, enchantRules, resolveCatalog = labels, byName, resolve
    end,
    getNames = function() return table.clone(enchantOrder) end,
    getList = function() return table.clone(enchantWanted) end,
    add = function(name)
        if resolveCatalog then
            local entries = resolveCatalog(dir, "Enchant", {name})
            local entry = entries[1]
            enchantRules[entry.name] = entry
            name = entry.name
        elseif not table.find(enchantOrder, name) then return false end
        enchantWanted[#enchantWanted + 1] = name
        enchantRevision += 1
        return true
    end,
    clear = function()
        table.clear(enchantWanted)
        enchantRevision += 1
    end,
    duy = function(on)
        if enchantJob then task.cancel(enchantJob); enchantJob = nil end
        if not on then return end
        local rejected, pending = {}, nil
        local revision = enchantRevision
        local rebuild = appliedEnchantRevision ~= nil and appliedEnchantRevision ~= revision
        local rank
        local lastError
        local cachedCandidates,nextCandidates,candidateRevision=nil,0,nil

        -- Đồng bộ bộ enchant đang đeo với danh sách yêu cầu.
        local function step()
            local data = save.Get()
            if not data then return end
            -- Mỗi request chờ data xác nhận tối đa 3s trước khi thao tác tiếp.
            if pending then
                local actual = equippedAt(data, pending.slot)
                local done = pending.clear and actual == nil or not pending.clear and actual == pending.uid
                if not done and os.clock() < pending.deadline then return end
                if not done and not pending.clear and pending.revision == enchantRevision then
                    rejected[pending.index .. ":" .. pending.uid] = true
                end
                pending = nil
            end
            if revision ~= enchantRevision then
                revision = enchantRevision
                rebuild = true
                table.clear(rejected)
            end
            if rank ~= data.Rank then
                rank = data.Rank
                table.clear(rejected)
                nextCandidates=0
            end
            -- Clear button reset danh sách yêu cầu; danh sách rỗng thì dừng equip.
            if #enchantWanted == 0 then return end
            local slots = enchantSlots(data)
            if not cachedCandidates or os.clock()>=nextCandidates or candidateRevision~=enchantRevision then
                cachedCandidates=enchantCandidates()
                nextCandidates=os.clock()+3;candidateRevision=enchantRevision
            end
            local plan = enchantPlan(cachedCandidates, slots, rejected)
            if #plan == 0 then return end

            -- Gửi một thao tác slot và đánh dấu đang chờ xác nhận.
            local function send(clear, slot, entry)
                if clear then net.Fire("Enchants_ClearSlot", slot)
                else net.Fire("Enchants_Equip", entry.uid) end
                pending = {
                    clear = clear, slot = slot, uid = entry and entry.uid,
                    index = entry and entry.index, revision = revision, deadline = os.clock() + 3,
                }
            end

            -- Đổi danh sách thì tháo từng ô trước khi gắn lại theo thứ tự mới.
            -- Mở thêm slot không đổi revision, nên giữ nguyên các ô đã đúng.
            -- Tháo lần lượt các ô khi danh sách yêu cầu thay đổi.
            if rebuild then
                for _, slot in ipairs(slots) do
                    if equippedAt(data, slot) then
                        send(true, slot)
                        return
                    end
                end
                rebuild = false
            end
            appliedEnchantRevision = revision

            -- Game tự lấp ô trống đầu tiên. Xử lý từ trái sang phải để giữ
            -- đúng thứ tự Add và tránh tháo lại các quyển đã gắn đúng ô.
            for index, slot in ipairs(slots) do
                local entry = plan[index]
                local actual = equippedAt(data, slot)
                if actual ~= (entry and entry.uid) then
                    if actual then
                        send(true, slot)
                    elseif entry then
                        send(false, slot, entry)
                    end
                    return
                end
            end
        end

        enchantJob = task.defer(function()
            while true do
                local ok, err = pcall(step)
                if not ok and tostring(err) ~= lastError then
                    lastError = tostring(err)
                    warn("[Auto Enchant] " .. lastError)
                elseif ok then lastError = nil end
                task.wait(1)
            end
        end)
    end,
}

return features

end

-- ==================== MAIL ====================
moduleFactories.mail=function()
local features = {}

local lib = game:GetService("ReplicatedStorage").Library
local net = require(lib.Client.Network)
local save = require(lib.Client.Save)
local items = require(lib.Items)
local constants = require(lib.Balancing.Constants)
local mailbox = require(lib.Types.Mailbox)
local flags = require(lib.Client.FFlags)
local player = game:GetService("Players").LocalPlayer
local mailJob

-- Tự nhận toàn bộ thư; khi server báo cooldown thì đợi 30 giây.
features.MailAutoClaim = {
    duy = function(on)
        if mailJob then
            task.cancel(mailJob)
            mailJob = nil
        end
        if not on then return end

        mailJob = task.defer(function()
            while true do
                local ok, result, message = pcall(net.Invoke, "Mailbox: Claim All")
                local responseText = string.lower(tostring(message or result or ""))
                local cooldown = responseText:find("wait") and responseText:find("second")
                task.wait(cooldown and 30 or 5)
            end
        end)
    end,
}

-- Auto Gift / Mỗi dòng là một món, có thể gửi qua nhiều stack cùng tên.
-- Sửa Class và ID nội bộ của món tại đây. Thứ tự ID trong mỗi nhóm là thứ tự dropdown.
local giftCatalog = {
    Currency = { "Diamonds" },
    Pet = { "Stingray" },
    Consumable = { "Patch Coin Boost II", "Pumpkin Damage Boost II", "Island Luck Boost II" },
}

-- Ghép tên boost cấp II với ID gốc và cấp trong inventory.
local configuredItems
local resolveConfigured
local directory = require(lib.Directory)
local tierTwoBoostIds = {
    ["Patch Coin Boost II"] = "Patch Coin Boost",
    ["Pumpkin Damage Boost II"] = "Pumpkin Damage Boost",
    ["Island Luck Boost II"] = "Island Luck Boost",
}

-- Giữ các dòng Auto Gift theo thứ tự Add Item.
local rules = {}
local recipient = ""
local giftEnabled = false
local giftJob
local giftRevision = 0
-- Quy đổi hậu tố k, m, b và t sang hệ số.
local suffixes = { [""] = 1, k = 1e3, m = 1e6, b = 1e9, t = 1e12 }

-- Đổi Amount hoặc Keep thành số nguyên hợp lệ.
local function parseAmount(text)
    local number, suffix = tostring(text or ""):lower():gsub(",", ""):match("^%s*(%d+%.?%d*)%s*([kmbt]?)%s*$")
    if not number then return nil end
    local amount = tonumber(number) * suffixes[suffix]
    if amount > 2^53 - 1 or amount % 1 ~= 0 then return nil end
    return amount
end

-- Kiểm tra stack có đủ điều kiện gửi qua mail.
local function canGiftItem(class, entry)
    if entry._lk then return false end
    local ok, tradable = pcall(function()
        return items.From(class, table.clone(entry)):IsTradable()
    end)
    return ok and tradable
end

-- Lấy kho hiện tại từ Save của client.
local function giftInventory()
    local data = save.Get()
    return data and data.Inventory or {}, data
end

-- Tính phí gửi thư theo dữ liệu mailbox của game.
local function mailFee(data)
    local multiplier = flags.Get(flags.Keys.DiamondSink_MailboxFee_Mult)
    if type(multiplier) ~= "number" or multiplier <= 0 then multiplier = 1 end
    local base = math.floor(constants.MailboxDiamondCost * multiplier)
    if not data.MailboxResetTime or data.MailboxResetTime < workspace:GetServerTimeNow()
        or (data.Gamepasses and data.Gamepasses.VIP) or player:GetAttribute("Partner") then
        return base
    end
    return math.min(math.floor(base * mailbox.DiamondCostGrowthRate^(data.MailboxSendsSinceReset or 0)),
        math.floor(mailbox.DiamondCostCap * multiplier))
end

-- Đếm Diamonds có thể dùng để kiểm tra phí.
local function countDiamonds(inventory)
    local count = 0
    for _, entry in pairs(inventory.Currency or {}) do
        if entry.id == "Diamonds" then count += entry._am or 1 end
    end
    return count
end

-- Tìm số lượng và stack lớn nhất theo đúng Class và Item ID.
local function findGiftStock(inventory, rule)
    local stock, largestUid, largest = 0, nil, 0
    for uid, entry in pairs(inventory[rule.class] or {}) do
        if entry.id == rule.id and (not rule.tier or (entry.tn or 1) == rule.tier) and canGiftItem(rule.class, entry) then
            local amount = entry._am or 1
            stock += amount
            if amount > largest then largestUid, largest = uid, amount end
        end
    end
    return stock, largestUid, largest
end

-- Gửi đúng Amount trong một thư khi stack và phần Keep đều đủ.
local function sendRule(rule, revision)
    local inventory, data = giftInventory()
    if not data then return end
    local stock, uid, stack = findGiftStock(inventory, rule)
    local quantity = rule.amount
    if not uid or stack < quantity then return end
    local fee = mailFee(data)
    if countDiamonds(inventory) < fee then return end
    local isDiamonds = rule.class == "Currency" and rule.id == "Diamonds"
    local available = stock - rule.keep - (isDiamonds and fee or 0)
    if available < quantity or not giftEnabled or revision ~= giftRevision then return end

    -- Chờ trước khi đọc lại kho nếu server báo gửi lỗi.
    local ok, accepted = pcall(net.Invoke, "EF_Relay", recipient, "", rule.class, uid, quantity)
    if not ok or not accepted then
        task.wait(5)
        return
    end

    -- Đợi kho xác nhận trừ stack trước khi gửi thư kế tiếp.
    repeat
        task.wait(0.25)
        local live, liveData = giftInventory()
        local entry = live[rule.class] and live[rule.class][uid]
        if liveData and (not entry or (entry._am or 1) < stack) then break end
    until not giftEnabled or revision ~= giftRevision
end

-- Duyệt lần lượt các quy tắc gửi quà khi Auto Gift đang bật.
local function autoGift()
    while giftEnabled do
        local revision = giftRevision
        if recipient ~= "" and recipient:lower() ~= player.Name:lower() then
            for _, rule in ipairs(rules) do
                if not giftEnabled or revision ~= giftRevision then break end
                sendRule(rule, revision)
            end
        end
        task.wait(2)
    end
    giftJob = nil
end

-- Xuất chức năng cấu hình Auto Gift cho tab Mail.
features.MailAutoGift = {
    configureCatalog = function(values, resolve)
        assert(type(values) == "table", "lists.mail phải là bảng Class -> danh sách")
        local catalog, resolved = {}, {}
        for class, names in pairs(values) do
            assert(items.Types[class], "Mail Class không hợp lệ: " .. tostring(class))
            local _, labels, byName = resolve(directory, class, names)
            catalog[class], resolved[class] = labels, byName
        end
        giftCatalog, configuredItems, resolveConfigured = catalog, resolved, resolve
    end,
    getFee = mailFee,
    setRecipient = function(value)
        local name = value:match("^%s*(.-)%s*$")
        if recipient ~= name then recipient = name; giftRevision += 1 end
    end,
    -- Liệt kê Class từ bảng giftCatalog.
    getClasses = function()
        local classes = {}
        for class in pairs(giftCatalog) do classes[#classes + 1] = class end
        table.sort(classes)
        return classes
    end,
    -- Lấy riêng các Item ID của Class đã chọn.
    getNames = function(class)
        return table.clone(giftCatalog[class] or {})
    end,
    add = function(class, name, amountText, keepText)
        local ids = giftCatalog[class]
        local selected
        if configuredItems and ids and name then
            local ok, entries = pcall(resolveConfigured, directory, class, {name})
            if not ok then return false, tostring(entries) end
            selected = entries[1]
            name = selected.name
        end
        if not ids or not name or (not selected and not table.find(ids, name)) then
            return false, "Chọn Item Class và Item ID trong cùng nhóm"
        end
        local amount, keep = parseAmount(amountText), parseAmount(keepText)
        if not amount or amount <= 0 or keep == nil then
            return false, "Amount phải lớn hơn 0 và Keep từ 0 trở lên"
        end
        local boostId = not configuredItems and class == "Consumable" and tierTwoBoostIds[name]
        rules[#rules + 1] = {
            class = class,
            name = name,
            id = selected and selected.id or boostId or name,
            tier = selected and selected.tier or (boostId and 2 or nil),
            amount = amount,
            keep = keep,
        }
        giftRevision += 1
        return true
    end,
    -- Xóa quy tắc Auto Gift được thêm gần nhất.
    removeLast = function()
        if #rules > 0 then table.remove(rules); giftRevision += 1 end
    end,
    getList = function() return table.clone(rules) end,
    duy = function(enabled)
        if giftEnabled ~= enabled then giftRevision += 1 end
        giftEnabled = enabled
        if enabled and not giftJob then giftJob = task.defer(autoGift) end
    end,
}

return features

end

-- ==================== WEBHOOK ====================
moduleFactories.webhook=function()
local features = {}
local library = game:GetService("ReplicatedStorage").Library
local http = game:GetService("HttpService")
local player = game:GetService("Players").LocalPlayer
local save = require(library.Client.Save)
local inventoryCmds = require(library.Client.InventoryCmds)
local petItem = require(library.Items.PetItem)
local exist = require(library.Client.GlobalExistCmds)
local rap = require(library.Client.RAPCmds)

-- Khai báo các loại pet có thể chọn để nhận thông báo.
local eventOptions = { "Huge", "Titanic", "Gargantuan" }
local selected = {}
local webhookUrl = ""
local watchJob
-- Giữ URL ảnh đã tra theo ID asset Roblox.
local thumbnails = {}

-- Phân loại pet theo cờ Huge, Titanic hoặc Gargantuan.
local function petCategory(item)
    if item:IsGargantuan() then return "Gargantuan" end
    if item:IsTitanic() then return "Titanic" end
    if item:IsHuge() then return "Huge" end
end

-- So sánh theo ID và biến thể để việc gộp stack hoặc đổi UID không tạo báo giả.
local function readPets()
    local data = save.Get()
    if not data or type(data.Inventory) ~= "table" then return nil end
    local container = inventoryCmds.Container()
    if not container then return nil end
    local inventory = petItem:All()
    local snapshot = {}
    for _, item in pairs(inventory) do
        local category = petCategory(item)
        if category then
            local id = item:GetId()
            local petType = item:GetType()
            local shiny = item:IsShiny()
            local key = id .. ":" .. petType .. ":" .. tostring(shiny)
            local record = snapshot[key]
            if not record then
                record = { id = id, petType = petType, shiny = shiny, category = category, amount = 0 }
                snapshot[key] = record
            end
            record.amount += item:GetAmount()
        end
    end
    return snapshot, container
end

-- Định dạng số Exist và RAP có dấu phân cách hàng nghìn.
local function formatNumber(value)
    if type(value) ~= "number" then return "Chưa có dữ liệu" end
    local digits = string.format("%.0f", value)
    return (digits:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

-- Đổi ID asset của pet sang URL ảnh dùng trong Discord.
local function thumbnailUrl(icon)
    local id = type(icon) == "string" and icon:match("^rbxassetid://(%d+)$")
    if not id then return nil end
    if thumbnails[id] then return thumbnails[id] end
    local ok, result = pcall(function()
        local source = game:HttpGet("https://thumbnails.roblox.com/v1/assets?assetIds=" .. id
            .. "&size=150x150&format=Png&isCircular=false")
        local row = http:JSONDecode(source).data[1]
        return row and row.state == "Completed" and row.imageUrl or nil
    end)
    if ok and type(result) == "string" and result:match("^https://") then
        thumbnails[id] = result
        return result
    end
end

-- Dựng embed thông báo pet với dữ liệu theo biến thể.
local function buildDropPayload(record)
    local item = petItem(record.id):SetType(record.petType):SetShiny(record.shiny)
    local embed = {
        title = record.category:upper() .. " DROP",
        description = ("**Name Pet: %s**\n**Exist: %s**\n**Rap: %s**\n**Account:**\n||%s||"):format(
            item:GetName(), formatNumber(exist.Get(item)), formatNumber(rap.Get(item)), player.Name),
        color = 16769288,
    }
    local image = thumbnailUrl(item:GetIcon())
    if image then embed.thumbnail = { url = image } end
    return { embeds = { embed }, allowed_mentions = { parse = {} } }
end

-- Gửi payload JSON tới URL Discord và kiểm tra mã HTTP.
local function postWebhook(url, buildPayload, value)
    if not url:match("^https://discord%.com/api/webhooks/%d+/[%w_-]+$") then
        return false, "Hãy nhập URL webhook Discord hợp lệ"
    end
    local send = request or http_request
    if type(send) ~= "function" then return false, "Executor không hỗ trợ HTTP request" end

    local ok, result = pcall(function()
        return send({
            Url = url .. "?wait=true",
            Method = "POST",
            Headers = { ["Content-Type"] = "application/json" },
            Body = http:JSONEncode(buildPayload(value)),
        })
    end)
    -- Không đưa URL/token vào Output khi request lỗi.
    if not ok or type(result) ~= "table" then return false, "Không gửi được tới Discord" end
    local status = tonumber(result.StatusCode)
    if not status or status < 200 or status >= 300 then
        return false, "Discord HTTP " .. tostring(status or "không rõ")
    end
    return true
end

-- Chia sẻ luồng gửi Discord với tab Trading.
features.WebhookDelivery = { post = postWebhook, thumbnail = thumbnailUrl }

-- Gửi thông báo pet tới URL webhook chung.
local function postDrop(record)
    return postWebhook(webhookUrl, buildDropPayload, record)
end

-- Lấy kho đã tải làm mốc rồi chỉ báo lượng pet tăng sau đó.
local function watchDrops()
    local previous, previousContainer
    while true do
        local current, container = readPets()
        if current then
            local baseline = container == previousContainer and previous
            previous, previousContainer = current, container
            if baseline then
                for key, record in pairs(current) do
                    local oldAmount = baseline[key] and baseline[key].amount or 0
                    if record.amount > oldAmount and selected[record.category] then
                        local ok, reason = postDrop(record)
                        if not ok then warn("[Webhook] " .. reason) end
                    end
                end
            end
        else
            previous, previousContainer = nil, nil
        end
        task.wait(1)
    end
end

-- Xuất chức năng cấu hình và bật webhook báo pet.
features.WebhookEnabled = {
    getOptions = function() return table.clone(eventOptions) end,
    setUrl = function(value) webhookUrl = value:match("^%s*(.-)%s*$") end,
    setSelection = function(values)
        selected = {}
        for _, value in ipairs(values or {}) do selected[value] = true end
    end,
    duy = function(enabled)
        if enabled and not watchJob then
            watchJob = task.defer(watchDrops)
        elseif not enabled and watchJob then
            task.cancel(watchJob)
            watchJob = nil
        end
    end,
    test = function()
        task.defer(function()
            if next(selected) == nil then
                warn("[Webhook] Chọn Huge, Titanic hoặc Gargantuan trước khi test")
                return
            end
            local snapshot = readPets()
            if not snapshot then
                warn("[Webhook] Chưa đọc được kho pet")
                return
            end
            -- Kho không có thứ tự cố định. Chọn ID/biến thể đầu tiên theo thứ tự tên.
            local firstKey, firstPet
            for key, record in pairs(snapshot) do
                if selected[record.category] and record.amount > 0 and (not firstKey or key < firstKey) then
                    firstKey, firstPet = key, record
                end
            end
            if not firstPet then
                warn("[Webhook] Kho chưa có pet thuộc các loại đã chọn")
                return
            end
            local ok, reason = postDrop(firstPet)
            if ok then print("[Webhook] Discord đã nhận tin test")
            else warn("[Webhook] " .. reason) end
        end)
    end,
}

-- Webhook Rank dùng URL, mốc và vòng theo dõi riêng.
local rankWebhookUrl = ""
local targetRank
local rankJob
local observedRank
-- Ghi nhớ các cặp URL và mốc rank đã báo trong phiên.
local notifiedRanks = {}

-- Dựng embed báo mốc rank theo mẫu đã chọn.
local function buildRankPayload(rank)
    return {
        embeds = {{
            title = "Rank quest completed",
            description = ("||%s|| **has reached rank %s**"):format(player.Name, rank),
            color = 65464,
        }},
        allowed_mentions = { parse = {} },
    }
end

-- Theo dõi rank hiện tại để gửi khi đạt mốc.
local function watchRank()
    while true do
        local url, target = rankWebhookUrl, targetRank
        local data = save.Get()
        local currentRank = data and tonumber(data.Rank)
        local delay = 1
        local reached=target and currentRank and currentRank>=target
        local advanced=not target and observedRank and currentRank and currentRank>observedRank
        if currentRank and observedRank==nil then observedRank=currentRank end
        if url ~= "" and currentRank and (reached or advanced) then
            local key = url .. ":" .. tostring(target or currentRank)
            if not notifiedRanks[key] then
                local ok, reason = postWebhook(url, buildRankPayload, currentRank)
                if ok then
                    notifiedRanks[key] = true
                    observedRank=currentRank
                else
                    warn("[Webhook Rank] " .. reason)
                    delay = 10
                end
            end
        end
        task.wait(delay)
    end
end

-- Xuất chức năng cấu hình và bật Webhook Rank.
features.RankWebhookEnabled = {
    setUrl = function(value) rankWebhookUrl = value:match("^%s*(.-)%s*$") end,
    -- Nhận rank mục tiêu là số nguyên dương.
    setTarget = function(value)
        local number = tonumber(value)
        targetRank = number and number >= 1 and number < math.huge and number % 1 == 0 and number or nil
    end,
    duy = function(enabled)
        if enabled and not rankJob then
            local data=save.Get()
            observedRank=data and tonumber(data.Rank)
            rankJob = task.defer(watchRank)
        elseif not enabled and rankJob then
            task.cancel(rankJob)
            rankJob = nil
        end
    end,
    test = function()
        local url, target = rankWebhookUrl, targetRank
        if not target then
            warn("[Webhook Rank] Nhập Target Rank là số nguyên dương để test")
            return
        end
        task.defer(function()
            local ok, reason = postWebhook(url, buildRankPayload, target)
            if ok then print("[Webhook Rank] Discord đã nhận tin test")
            else warn("[Webhook Rank] " .. reason) end
        end)
    end,
}

return features

end

-- ==================== OPTIMIZE ====================
moduleFactories.optimize=function()
local features = {}
local lighting = game:GetService("Lighting")
local players = game:GetService("Players")
local localPlayer = players.LocalPlayer
local tweenService = game:GetService("TweenService")
local runService = game:GetService("RunService")
local environment = type(getgenv) == "function" and getgenv() or _G
local previous = environment.DuyDuyRankOptimize
if type(previous) == "table" and type(previous.stop) == "function" then previous.stop() end
local session = type(previous) == "table" and type(previous.session) == "table" and previous.session or {}
session.renderOwners = session.renderOwners or {}
if session.renderDisabled == nil then session.renderDisabled = false end
local controller = {active=true, session=session, renderError=false, refreshEvent=false}
local connections = {}
local queue, pending = {}, setmetatable({}, {__mode="k"})
local scanStack = {}
local first, last = 1, 0
local processing = false
local syncItemPopups
local deepJob
local nativeVariables
local nativeOrb
local orbVisualOverrides
local nativeWorldFX
local worldFXOverrides
local pendingCosmetics=setmetatable({}, {__mode="k"})
local parkedGeometry = {}
-- Kho cảnh nằm ngoài DataModel: một nơi quản lý các nhánh đã tách và phục hồi.
local sceneVault = Instance.new("Folder")
sceneVault.Name = "DuyDuyRankSceneVault"
sceneVault.Parent = game:GetService("ReplicatedStorage")
local eggSceneRoots={CustomEggs=true,RenderedEggs=true,ZoneEggs=true,InfinityEggs=true}
local sceneProxies=setmetatable({}, {__mode="k"})
local parkedProxies={}
local sceneInstancing = require(game:GetService("ReplicatedStorage").Library.Client.InstancingCmds)
local sceneEnterConnection
local suspendedCallbacks = {}
local deepMetrics = {parked=0, suspended=0}
deepMetrics.blockedWorldFX=0
deepMetrics.expiredCosmetics=0

-- Giữ cây dữ liệu và vùng tương tác; tách cảnh khỏi Workspace khi Super bật.
local states = {
    lootBoxes = false,
    objects = false,
    super = false,
}
local originals = setmetatable({}, { __mode = "k" })
local applied = setmetatable({}, { __mode = "k" })
local watchedEffects = setmetatable({}, { __mode = "k" })
local effectGuards = {}
-- Theo dõi khối thay thế của từng vật thể trong zone.
local objectBoxes = {}
local damageConnection
local boxSize = Vector3.new(1.75, 1.75, 1.75)
local bounceInfo = TweenInfo.new(0.11, Enum.EasingStyle.Quad, Enum.EasingDirection.Out, 0, true)
local invisibleParticles = NumberSequence.new(1)

-- Khai báo các nhóm vật thể được thay bằng khối xám.
local objectFolders = {
    Breakables = true,
    AnimatedBreakables = true,
    Chests = true,
    RandomEvents = true,
}

-- Tìm vật thể gốc thuộc nhóm đối tượng trong zone.
local function getZoneObject(instance)
    local current = instance
    while current and current ~= workspace do
        local parent = current.Parent
        local things = parent and parent.Parent
        if things and things.Name == "__THINGS" and things.Parent == workspace then
            if objectFolders[parent.Name] and (current:IsA("Model") or current:IsA("BasePart")) then
                return current
            end
            return nil
        end
        current = parent
    end
    return nil
end

-- Nhận diện nhân vật của người chơi khác.
local function isOtherCharacter(instance)
    if instance.Parent~=workspace or not instance:IsA("Model") then return false end
    local player = players:GetPlayerFromCharacter(instance)
    return player ~= nil and player ~= localPlayer
end

-- Gắn khối xám hiển thị vào part của vật thể.
local function ensureObjectBox(object)
    local record = objectBoxes[object]
    if record and record.box.Parent then return end
    local anchor = object:IsA("BasePart") and object
        or object.PrimaryPart or object:FindFirstChildWhichIsA("BasePart", true)
    if not anchor then return end
    local box = Instance.new("BoxHandleAdornment")
    box.Name = "OptimizeObjectBox"
    box.Adornee = anchor
    box.Size = boxSize
    box.Color3 = Color3.fromRGB(128, 128, 128)
    objectBoxes[object] = { box = box, nextBounce = 0 }
    box.Parent = anchor
end

-- Dọn khối xám do script tạo cho vật thể.
local function removeObjectBox(object)
    local record = objectBoxes[object]
    if not record then return end
    objectBoxes[object] = nil
    record.box:Destroy()
end

-- Làm khối xám nảy khi vật thể nhận sát thương.
local function connectObjectDamage()
    if damageConnection then return end
    local client = game:GetService("ReplicatedStorage").Library.Client
    local breakables = require(client.BreakableCmds)
    if not controller.active or not states.objects or states.super or damageConnection then return end
    damageConnection = breakables.DamageDealt:Connect(function(data)
        if not controller.active or not states.objects or states.super or not data.model then return end
        local object = getZoneObject(data.model)
        local record = object and objectBoxes[object]
        local now = os.clock()
        if not record or not record.box.Parent or now < record.nextBounce then return end
        record.nextBounce = now + 0.24
        record.box.CFrame = CFrame.identity
        tweenService:Create(record.box, bounceInfo, { CFrame = CFrame.new(0, 0.55, 0) }):Play()
    end)
end

-- Nhận diện tên các thư mục chứa đồ rơi.
local dropFolderNames = {
    coins = true,
    orbs = true,
    lootbags = true,
    lootboxes = true,
    lootbox = true,
}

-- Chỉ ẩn hình khối trong các nhóm render đã xác nhận dưới Workspace.__THINGS.
local superVisualFolders = {
    pets = true,
    shinyrelics = true,
    hoverboards = true,
}

-- Liệt kê nhóm map đặc biệt nằm trực tiếp dưới Workspace.
local mapRoots = {
    ["PSX Hall"] = true,
    ["PSX Portal"] = true,
    GREYBOX_WIP = true,
}

-- Liệt kê nhóm map nằm trong Workspace.__THINGS.
local mapThings = {
    Ornaments = true,
    __FAKE_GROUND = true,
    __FAKE_INSTANCE_GROUND = true,
    __FAKE_INSTANCE_BREAK_ZONES = true,
}

-- Nhận diện hình khối map có thể ẩn trong Super Optimize.
local function isMapGeometry(instance)
    if not (instance:IsA("BasePart") or instance:IsA("Decal") or instance:IsA("Texture")) then
        return false
    end
    local current = instance
    while current and current ~= workspace do
        local name = current.Name
        local lowerName = string.lower(name)
        if lowerName:find("chest", 1, true) or lowerName:find("breakable", 1, true) then
            return false
        end
        local parent = current.Parent
        if parent == workspace then
            return mapRoots[name] == true or name:match("^Map%d*$") ~= nil
                or name:match("^Border%d+$") ~= nil or name:match("^ALWAYS_RENDERING_%d+$") ~= nil
                or name:match("^Zone %d+$") ~= nil
        end
        if parent and parent.Parent == workspace and parent.Name == "__THINGS" then
            return mapThings[name] == true
        end
        current = parent
    end
    return false
end

-- Nhận diện thư mục hiển thị theo đúng cây object của game.
local function getVisualFolderName(instance)
    local parent = instance.Parent
    if not parent or parent.Parent ~= workspace then return nil end
    if not (instance:IsA("Folder") or instance:IsA("Model")) then return nil end
    local name = string.lower(instance.Name)
    if parent.Name == "__THINGS" and (dropFolderNames[name] or superVisualFolders[name]) then
        return name
    end
    if parent.Name == "__DEBRIS" and name == "currency" then return name end
    return nil
end

-- Nhận diện thư mục túi quà và hộp quà.
local function isLootBoxFolder(name)
    name = string.lower(name)
    return name == "lootbags" or name == "lootboxes" or name == "lootbox"
end

-- Kiểm tra toggle hiện tại có yêu cầu ẩn nhóm đó không.
local function isFolderDisabled(name)
    if states.super then return true end
    if states.lootBoxes and isLootBoxFolder(name) then return true end
    return states.objects and (name == "coins" or name == "orbs" or name == "currency")
end

-- Chọn thuộc tính hiển thị cần đổi theo loại instance.
local noVisualChanges = {}
local hiddenPart = {LocalTransparencyModifier=1}
local hiddenSuperPart = {LocalTransparencyModifier=1, CastShadow=false, Material=Enum.Material.Plastic, Reflectance=0}
local hiddenTexture = {Transparency=1}
local hiddenSky = {CelestialBodiesShown=false, StarCount=0}
local hiddenAtmosphere = {Density=0, Haze=0, Glare=0}
local hiddenParticles = {Enabled=false, Transparency=invisibleParticles}
local hiddenPortalParticles = {Rate=0, Transparency=invisibleParticles}
local hiddenEffect = {Enabled=false}
local function isPortalParticle(instance)
    if not instance:IsA("ParticleEmitter") or instance.Name~="sparkles" then return false end
    local portal=instance.Parent
    local teleports=portal and portal.Parent
    local model=teleports and teleports.Parent
    local instances=model and model.Parent
    return teleports~=nil and teleports.Name=="Teleports" and instances~=nil
        and instances.Name=="Instances" and instances.Parent==workspace:FindFirstChild("__THINGS")
end
local function getHiddenProperties(instance)
    if instance:IsA("BasePart") then
        return states.super and hiddenSuperPart or hiddenPart
    elseif instance:IsA("Decal") or instance:IsA("Texture") then
        return hiddenTexture
    elseif instance:IsA("Sky") then
        return hiddenSky
    elseif instance:IsA("Atmosphere") then
        return hiddenAtmosphere
    elseif instance:IsA("ParticleEmitter") then
        -- Native Instance Portals dùng Enabled biểu thị cổng dùng được.
        -- Rate=0 chặn hạt mà không tranh bật/tắt với vòng cập nhật của game.
        if states.super and isPortalParticle(instance) then return hiddenPortalParticles end
        return hiddenParticles
    elseif instance:IsA("Trail")
        or instance:IsA("Beam") or instance:IsA("BillboardGui")
        or instance:IsA("SurfaceGui") or instance:IsA("Highlight")
        or instance:IsA("Smoke") or instance:IsA("Fire")
        or instance:IsA("Sparkles") or instance:IsA("PostEffect")
        or instance:IsA("Clouds") or instance:IsA("PointLight")
        or instance:IsA("SpotLight") or instance:IsA("SurfaceLight") then
        return hiddenEffect
    end
    return nil
end

-- Lưu từng thuộc tính theo trạng thái mong muốn để các toggle không khôi phục đè nhau.
local function readProperty(instance, property)
    local ok, value = pcall(function() return instance[property] end)
    if not ok and type(gethiddenproperty) == "function" then ok, value = pcall(gethiddenproperty, instance, property) end
    return ok and value ~= nil, value
end

local function writeProperty(instance, property, value)
    local ok = pcall(function() instance[property] = value end)
    if not ok and type(sethiddenproperty) == "function" then ok = pcall(sethiddenproperty, instance, property, value) end
    return ok
end

local function applyProperties(instance, desired)
    local saved = originals[instance]
    local written = applied[instance]
    if saved then
        for property, value in pairs(saved) do
            if desired[property] == nil then
                local ok, current = readProperty(instance, property)
                -- Không ghi đè thay đổi mới của game hoặc Optimize Event.
                if ok and current == written[property] then writeProperty(instance, property, value) end
                saved[property] = nil
                written[property] = nil
            end
        end
    end
    for property, value in pairs(desired) do
        local ok, current = readProperty(instance, property)
        if ok and current ~= value and writeProperty(instance, property, value) then
            saved = saved or {}
            written = written or {}
            if saved[property] == nil then saved[property] = current end
            written[property] = value
        end
    end
    if saved and next(saved) then originals[instance], applied[instance] = saved, written
    else originals[instance], applied[instance] = nil, nil end
end

local function setLocalHidden(instance, hidden)
    local desired = (hidden and getHiddenProperties(instance)) or noVisualChanges
    if instance:IsA("Terrain") and states.super then
        desired = table.clone(desired)
        desired.WaterWaveSize, desired.WaterWaveSpeed = 0, 0
        desired.WaterReflectance, desired.WaterTransparency, desired.Decoration = 0, 1, false
    end
    applyProperties(instance, desired)
end

local function removeEffectGuard(instance)
    local guard=effectGuards[instance]
    if not guard then return end
    effectGuards[instance]=nil
    guard.changed:Disconnect()
    guard.destroyed:Disconnect()
end

local function guardReactivatedEffect(instance)
    if not effectGuards[instance] then
        local guard={}
        effectGuards[instance]=guard
        guard.changed=instance:GetPropertyChangedSignal("Enabled"):Connect(function()
            if controller.active and states.super and instance.Enabled then
                setLocalHidden(instance,true)
            end
        end)
        guard.destroyed=instance.Destroying:Connect(function()removeEffectGuard(instance)end)
    end
    setLocalHidden(instance,true)
end

-- Chỉ nhận host chữ thưởng/sát thương đã xác minh từ WorldFX; không dọn cả __DEBRIS.
local function trackCosmeticHost(instance)
    local root=instance:IsA("BillboardGui") and instance.Parent or instance
    if not root or root.Name~="RewardBillboard" or not root:IsA("BasePart") then return end
    local debris=root.Parent
    if debris and debris.Name=="__DEBRIS" and debris.Parent==workspace
        and root.Anchored and not root.CanCollide
        and root:FindFirstChildWhichIsA("BillboardGui") then
        if not pendingCosmetics[root] then pendingCosmetics[root]=os.clock() end
    end
end

-- Nhận diện các instance thuộc nhóm hiệu ứng hiển thị.
local function isWorldEffect(instance)
    return instance:IsA("BillboardGui") or instance:IsA("SurfaceGui")
        or instance:IsA("ParticleEmitter") or instance:IsA("Trail")
        or instance:IsA("Beam") or instance:IsA("Highlight")
        or instance:IsA("Smoke") or instance:IsA("Fire")
        or instance:IsA("Sparkles") or instance:IsA("PostEffect")
        or instance:IsA("Clouds") or instance:IsA("PointLight")
        or instance:IsA("SpotLight") or instance:IsA("SurfaceLight")
        or instance:IsA("Atmosphere")
end

-- Kiểm tra instance có nằm trong nhóm đang bị ẩn không.
local function hasDisabledFolderAncestor(instance)
    local current = instance
    while current and current ~= workspace do
        local name = getVisualFolderName(current)
        if name and isFolderDisabled(name) then
            return true
        end
        current = current.Parent
    end
    return false
end

-- Xác định instance có cần ẩn theo cấu hình hiện tại không.
local function shouldHide(instance)
    if states.super then
        -- Giữ ScreenGui và UI có nút tương tác; không sửa dữ liệu/collision/Transparency của part.
        if instance:IsA("BillboardGui") or instance:IsA("SurfaceGui") then
            return not instance:FindFirstChildWhichIsA("GuiButton", true)
        end
        return instance:IsDescendantOf(workspace) or instance:IsDescendantOf(lighting)
    end
    if states.objects then
        if getZoneObject(instance) then return true end
        if isWorldEffect(instance) then
            local current = instance
            while current and current.Parent ~= workspace do
                local parent = current.Parent
                if parent and parent.Name == "__DEBRIS" and parent.Parent == workspace then
                    if current.Name:match("^ParticleHost_") or current.Name == "RewardBillboard" then return true end
                    break
                end
                current = parent
            end
        end
    end
    if states.super and isMapGeometry(instance) then return true end
    if instance:IsA("BasePart") and instance.CanCollide then return false end
    return hasDisabledFolderAncestor(instance)
        or ((states.lootBoxes or states.super) and isWorldEffect(instance))
end

-- [RANK-SUPER-SCENE] Danh sách phụ thuộc tập trung, đối chiếu native v640.
-- MapCmds raycast INTERACT.BREAK_ZONES + __FAKE_GROUND; MapUtil/WorldsUtil
-- còn tra MapN/zone trực tiếp. Giữ nguyên các đường đó, không chuyển cả MapN.
-- Native Potato Mode cũng giữ các nhánh sau khi cất cảnh của zone xa.
local requiredZoneBranches = {INTERACT=true, PERSISTENT=true, SPAWNS=true, PARTS=true, PARTS_LOD=true}
local requiredSceneryChildren = {Ground=true, GROUND=true, TradingPlazaPortal=true}
local function isMapZone(instance)
    local root=instance and instance.Parent
    return root~=nil and root.Parent==workspace and root.Name:match("^Map%d*$")~=nil
end
local function isRankSceneryRoot(instance)
    local parent=instance.Parent
    if not parent or sceneProxies[instance] then return false end
    if parent.Name=="__THINGS" and parent.Parent==workspace and eggSceneRoots[instance.Name] then
        return instance:IsA("Folder") or instance:IsA("Model")
    end
    -- BreakableFrontend giữ tham chiếu trực tiếp tới particleHost/HUDAdornee.
    -- Cất nguyên object để giữ CFrame/children; không Destroy đối tượng game còn giữ.
    if parent.Name=="__DEBRIS" and parent.Parent==workspace then
        return instance:IsA("BasePart") and instance.Name:match("^ParticleHost_%d+$")~=nil
            and instance.Anchored and not instance.CanCollide
    end
    if isMapZone(parent) then return not requiredZoneBranches[instance.Name] end
    if (parent.Name=="PARTS" or parent.Name=="PARTS_LOD") and isMapZone(parent.Parent) then
        return not requiredSceneryChildren[instance.Name]
    end
    -- Rank map thường không dùng mô hình nhà event. Giữ folder Plots cho native lookup.
    if parent.Name=="Plots" and parent.Parent==workspace:FindFirstChild("__THINGS") then
        return sceneInstancing.GetInstanceID()==nil and (instance:IsA("Model") or instance:IsA("Folder"))
    end
    return false
end
local protectedGeometryNames = {
    "zone","spawn","tele","bound","trigger","portal","egg","gate","break",
    "chest","dotted","marker","landing","center","prompt","interact","merchant",
    "machine","orb","sign","ground","floor","wall","collision","limit","pad",
}
local function isExteriorRoot(instance)
    local parent=instance.Parent
    if parent and parent.Name=="__THINGS" and parent.Parent==workspace
        and (instance.Name=="Ornaments" or instance.Name=="ShinyRelics") then
        return instance:IsA("Model") or instance:IsA("Folder")
    end
    if instance.Parent~=workspace or not (instance:IsA("Model") or instance:IsA("Folder")) then return false end
    local name=instance.Name
    -- Cảnh ngoài map; không cất MapN, zone, nhân vật hoặc __THINGS.
    return name=="ALWAYS_RENDERING" or name:match("^ALWAYS_RENDERING_%d+$")~=nil
        or name:match("^Border%d+$")~=nil or name:match("^FlyBorder%d+$")~=nil
        or name=="PSX Hall" or name=="PSX Portal"
end
local function canParkGeometry(instance)
    if states.super and (isExteriorRoot(instance) or isRankSceneryRoot(instance) or isOtherCharacter(instance)) then return true end
    if not states.super or not instance:IsA("BasePart") or not instance.Anchored
        or instance.CanCollide or #instance:GetChildren()>0 or not isMapGeometry(instance) then return false end
    local node=instance
    while node and node~=workspace do
        local name=string.lower(node.Name)
        for _,word in ipairs(protectedGeometryNames) do
            if name:find(word,1,true) then return false end
        end
        node=node.Parent
    end
    -- Loại cả part là PrimaryPart dù không có con: native có thể dùng làm điểm đến.
    local parent=instance.Parent
    if parent and parent:IsA("Model") and parent.PrimaryPart==instance then return false end
    return true
end
local function parkGeometry(instance)
    if not canParkGeometry(instance) then return false end
    local parent=instance.Parent
    local ok=pcall(function()instance.Parent=sceneVault end)
    if ok and instance.Parent==sceneVault then
        parkedGeometry[instance]=parent
        if parent.Name=="__THINGS" and parent.Parent==workspace and eggSceneRoots[instance.Name] then
            -- Native đã giữ tham chiếu vẫn đọc được root gốc trong storage.
            -- Giữ đường dẫn để caller tải muộn không mắc WaitForChild vô hạn.
            local proxy=Instance.new("Folder")
            proxy.Name=instance.Name
            sceneProxies[proxy]=true
            parkedProxies[instance]=proxy
            proxy.Parent=parent
        end
        deepMetrics.parked+=1
        return true
    end
    return false
end
local function releaseSceneProxy(instance)
    local proxy=parkedProxies[instance]
    if not proxy then return end
    if proxy.Parent then
        for _,child in ipairs(proxy:GetChildren()) do pcall(function()child.Parent=instance end) end
        if #proxy:GetChildren()==0 then proxy:Destroy() end
    end
    sceneProxies[proxy]=nil
    parkedProxies[instance]=nil
end
local function hasLiveSceneParent(parent)
    -- Một nhánh cha cũng có thể đã được cất. Lần theo parent gốc thay vì
    -- hiểu nhầm mọi parent ngoài Workspace là world đã unload.
    local current=parent
    while current and current~=sceneVault do
        if current==workspace or current:IsDescendantOf(workspace) then return true end
        current=parkedGeometry[current] or current.Parent
    end
    return false
end
local function restoreGeometry(plotsOnly)
    for instance,parent in pairs(parkedGeometry) do
        if plotsOnly and parent.Name~="Plots" then continue end
        releaseSceneProxy(instance)
        -- Map/world cũ đã unload: không dựng lại geometry của world đó.
        if instance.Parent==sceneVault then
            if hasLiveSceneParent(parent) then
                pcall(function()instance.Parent=parent end)
            else pcall(function()instance:Destroy()end) end
        end
        parkedGeometry[instance]=nil
    end
    if plotsOnly then
        local count=0;for _ in pairs(parkedGeometry) do count+=1 end
        deepMetrics.parked=count
    else deepMetrics.parked=0 end
end

-- [RANK-SUPER-CALLBACKS] Danh sách callback chỉ hiển thị; không tắt cả LocalScript.
-- Chỉ thêm nguồn sau khi đã đọc callback của game, không dùng tên gần giống.
local cosmeticCallbackSources = {
    -- Dòng khai báo callback native v1216; khác phiên bản thì bỏ qua thay vì đoán.
    ["Scripts.Game.Lighting Manager"]={[78]=true},
    ["Scripts.Game.Machine Animations.Gold Machine Anim"]={[43]=true},
    ["Scripts.Game.Machine Animations.Index Machine Anim"]={[76]=true},
    ["Scripts.Game.Machine Animations.Item Creator Anim"]={[41]=true},
}
local cosmeticModuleSources = {
    -- Chỉ phần màu/particle/serial FX. Giữ exportParallel, bulkMove và PlayerPet.
    ["ReplicatedStorage.Library.Client.CustomPet"]={[3866]=true},
}
local function restoreCallbacks()
    for connection in pairs(suspendedCallbacks) do
        if connection.Connected~=false then pcall(function()connection:Enable()end) end
        suspendedCallbacks[connection]=nil
    end
    deepMetrics.suspended=0
end
local function suspendCosmeticCallbacks()
    if type(getconnections)~="function" or not debug or type(debug.info)~="function" then return end
    local prefix="Players."..localPlayer.Name..".PlayerScripts."
    for _,signal in ipairs({runService.Heartbeat,runService.RenderStepped}) do
        local ok,items=pcall(getconnections,signal)
        if ok then for _,connection in ipairs(items) do
            local fn=connection.Function
            if connection.Enabled==true and not suspendedCallbacks[connection] and type(fn)=="function" then
                local got,source=pcall(function()return debug.info(fn,"s")end)
                local suffix=got and source:sub(1,#prefix)==prefix and source:sub(#prefix+1)
                local allowed=suffix and cosmeticCallbackSources[suffix] or (got and cosmeticModuleSources[source])
                if allowed and allowed[debug.info(fn,"l")] then
                    local disabled=pcall(function()connection:Disable()end)
                    if disabled then suspendedCallbacks[connection]=true;deepMetrics.suspended+=1 end
                end
            end
        end end
    end
end
local function stopDeepOptimize()
    if deepJob then pcall(task.cancel,deepJob);deepJob=nil end
    if sceneEnterConnection then sceneEnterConnection:Disconnect();sceneEnterConnection=nil end
    for instance in pairs(effectGuards) do removeEffectGuard(instance) end
    restoreCallbacks()
    restoreGeometry()
    table.clear(watchedEffects)
    if nativeVariables then applyProperties(nativeVariables,{}) end
    if nativeOrb then applyProperties(nativeOrb,{}) end
    if nativeWorldFX then applyProperties(nativeWorldFX,{}) end
    table.clear(pendingCosmetics)
    deepMetrics.nativePotato=false
end
local function startDeepOptimize()
    if deepJob then return end
    -- Trả nhà event khi vào instance; không bắt native chờ mô hình đã cất.
    if sceneInstancing.InstanceGlobalEnter then
        sceneEnterConnection=sceneInstancing.InstanceGlobalEnter:Connect(function()restoreGeometry(true)end)
    end
    deepJob=task.defer(function()
        local ok,value=pcall(function()
            return require(game:GetService("ReplicatedStorage").Library.Variables)
        end)
        if ok and type(value)=="table" then nativeVariables=value end
        local fxOK,fx=pcall(function()
            return require(game:GetService("ReplicatedStorage").Library.Client.WorldFX)
        end)
        if fxOK and type(fx)=="table" then
            nativeWorldFX=fx
            local function skipWorldFX()deepMetrics.blockedWorldFX+=1 end
            worldFXOverrides={}
            -- v639: chỉ tạo Billboard/Tween, không gửi network hay cấp tiền/vật phẩm.
            for _,name in ipairs({"AddCurrency","Damage","RewardBillboard","Poof","SmallPuff"}) do
                if type(fx[name])=="function" then worldFXOverrides[name]=skipWorldFX end
            end
        end
        local orbOK,orbClass=pcall(function()
            return require(game:GetService("ReplicatedStorage").Library.Client.OrbCmds.Orb)
        end)
        if orbOK and type(orbClass)=="table" and type(orbClass.Collect)=="function"
            and type(orbClass.RenderParticles)=="function" then
            nativeOrb=orbClass
            local originalCollect=orbClass.Collect
            -- Native v639: tham số cuối chỉ bỏ reward billboard/sound.
            -- Giữ nguyên Collect, RenderStepped, physics, combine và ack của OrbCmds.
            orbVisualOverrides={RenderParticles=function()end,Collect=function(self,target,position,silent)
                return originalCollect(self,target,position,states.super or silent)
            end}
        end
        while controller.active and states.super do
            if nativeOrb then applyProperties(nativeOrb,orbVisualOverrides) end
            if nativeWorldFX then applyProperties(nativeWorldFX,worldFXOverrides) end
            local now=os.clock()
            for root,proxy in pairs(parkedProxies) do
                if root.Parent==sceneVault and proxy.Parent then
                    for _,child in ipairs(proxy:GetChildren()) do child.Parent=root end
                end
            end
            -- Native đặt tên ParticleHost sau khi Parent; DescendantAdded có thể thấy tên cũ.
            -- Sửa các root tải muộn theo nhịp5s, không GetDescendants toàn cảnh.
            local debris=workspace:FindFirstChild("__DEBRIS")
            if debris then for _,host in ipairs(debris:GetChildren()) do
                if host.Name:match("^ParticleHost_%d+$") then parkGeometry(host) end
            end end
            local things=workspace:FindFirstChild("__THINGS")
            local portals=things and things:FindFirstChild("Instances")
            if portals then for _,model in ipairs(portals:GetChildren()) do
                local teleports=model:FindFirstChild("Teleports")
                if teleports then for _,portal in ipairs(teleports:GetChildren()) do
                    local emitter=portal:FindFirstChild("sparkles")
                    if emitter and isPortalParticle(emitter) then
                        if emitter.Rate~=0 then emitter:Clear() end
                        applyProperties(emitter,hiddenPortalParticles)
                    end
                end end
            end end
            for host,created in pairs(pendingCosmetics) do
                if not host:IsDescendantOf(workspace) then pendingCosmetics[host]=nil
                elseif now-created>=10 then
                    pendingCosmetics[host]=nil
                    if host.Name=="RewardBillboard" and host.Anchored and not host.CanCollide then
                        host:Destroy();deepMetrics.expiredCosmetics+=1
                    end
                end
            end
            -- Chỉ nhân vật local được giữ để di chuyển, farm và nhận dữ liệu.
            -- Nhịp chậm còn bắt được Character đã Parent trước khi Player.Character cập nhật.
            for _,player in ipairs(players:GetPlayers()) do
                local character=player.Character
                if player~=localPlayer and character and character.Parent==workspace then parkGeometry(character) end
            end
            if sceneInstancing.GetInstanceID()~=nil then restoreGeometry(true)
            else
                local things=workspace:FindFirstChild("__THINGS")
                local plots=things and things:FindFirstChild("Plots")
                if plots then for _,plot in ipairs(plots:GetChildren()) do parkGeometry(plot) end end
            end
            -- Dùng nhánh low-detail sẵn của game: bỏ pet người khác, particle,
            -- frontend trứng/máy; vẫn giữ PlayerPet/Networking/ack hatch.
            if nativeVariables then
                applyProperties(nativeVariables,{PotatoMode=true})
                deepMetrics.nativePotato=nativeVariables.PotatoMode==true
            end
            suspendCosmeticCallbacks()
            -- Một số bộ dựng cảnh bật lại emitter cũ sau lượt quét ban đầu.
            -- Kiểm tra theo nhịp chậm, không tạo listener cho từng hiệu ứng.
            for instance in pairs(watchedEffects) do
                if not instance:IsDescendantOf(workspace) and not instance:IsDescendantOf(lighting) then
                    watchedEffects[instance]=nil
                else
                    local ok,value=readProperty(instance,"Enabled")
                    if ok and value==true then guardReactivatedEffect(instance) end
                end
            end
            -- Không giữ geometry của world cũ sau khi map đã được dỡ.
            for instance,parent in pairs(parkedGeometry) do
                if instance.Parent~=sceneVault then
                    releaseSceneProxy(instance)
                    -- Native đã Destroy hoặc tự nhận lại object: bỏ tham chiếu của phiên.
                    parkedGeometry[instance]=nil;deepMetrics.parked-=1
                elseif not hasLiveSceneParent(parent) then
                    releaseSceneProxy(instance)
                    parkedGeometry[instance]=nil;deepMetrics.parked-=1
                    if instance.Parent==sceneVault then pcall(function()instance:Destroy()end) end
                end
            end
            for connection in pairs(suspendedCallbacks) do
                if connection.Connected==false then
                    suspendedCallbacks[connection]=nil;deepMetrics.suspended-=1
                end
            end
            task.wait(5)
        end
    end)
end
controller.deepMetrics=deepMetrics

-- Dùng chung quyền tắt cảnh 3D giữa Super và Stats Event.
local function requestRendering(owner, off)
    if not controller.active then
        local current = environment.DuyDuyRankOptimize
        if current and current ~= controller then return current.requestRendering(owner, off) end
        return false
    end
    session.renderOwners[owner] = off and true or nil
    local disabled = next(session.renderOwners) ~= nil
    if session.renderDisabled == disabled then return true end
    local ok, problem = pcall(function() runService:Set3dRenderingEnabled(not disabled) end)
    if ok then session.renderDisabled = disabled
    elseif controller.renderError ~= tostring(problem) then
        controller.renderError = tostring(problem)
        warn("[Super Optimize] Tắt cảnh 3D không khả dụng, dùng bộ lọc hiển thị: " .. controller.renderError)
    end
    return ok
end
controller.requestRendering = requestRendering

local function applyGlobalSettings()
    local values = {}
    if states.super or states.lootBoxes then values.FogStart, values.FogEnd = 0, 1000000 end
    if states.super then
        values.GlobalShadows, values.ShadowSoftness = false, 0
        values.EnvironmentDiffuseScale, values.EnvironmentSpecularScale = 0, 0
    end
    applyProperties(lighting, values)
    local ok, rendering = pcall(function() return settings().Rendering end)
    if ok then
        applyProperties(rendering, states.super and {
            QualityLevel=Enum.QualityLevel.Level01,
            MeshPartDetailLevel=Enum.MeshPartDetailLevel.Level01,
        } or {})
    end
    local got, userSettings = pcall(function() return UserSettings():GetService("UserGameSettings") end)
    if got then
        applyProperties(userSettings, states.super and {SavedQualityLevel=Enum.SavedQualitySetting.QualityLevel1} or {})
    end
end

local function anyVisual()
    return states.super or states.objects or states.lootBoxes
end

local function enqueue(instance)
    if pending[instance] then return end
    last += 1
    pending[instance], queue[last] = true, instance
end

local function nextQueuedVisual()
    if first>last then return nil end
    local instance=queue[first]
    queue[first]=nil
    pending[instance]=nil
    first+=1
    if first>last then first,last=1,0 end
    return instance
end

-- Duyệt theo nhánh, chỉ giữ các danh sách con ở những tầng đang đi qua.
-- Vật thể đi qua trong lượt đầu không cần bản ghi riêng trong hàng đợi.
local function nextScanVisual()
    while #scanStack>0 do
        local children=scanStack[#scanStack]
        local instance=table.remove(children)
        if #children==0 then table.remove(scanStack) end
        if instance then return instance end
    end
    return nil
end

local visualClasses={}
local function hasVisualProperties(instance)
    local class=instance.ClassName
    local supported=visualClasses[class]
    if supported==nil then
        supported=instance:IsA("BasePart") or instance:IsA("Terrain") or instance:IsA("Decal")
            or instance:IsA("Texture") or instance:IsA("Sky") or isWorldEffect(instance)
        visualClasses[class]=supported
    end
    return supported
end

local function processOne(instance)
    -- Lighting có bộ thuộc tính toàn cục riêng, không phục hồi trong lượt quét cảnh.
    if instance == lighting then return false end
    if states.super then trackCosmeticHost(instance) end
    if parkGeometry(instance) then return true end
    if not originals[instance] and not hasVisualProperties(instance) then return false end
    if states.objects and not states.super and instance:IsA("BasePart") then
        local object = getZoneObject(instance)
        if object then ensureObjectBox(object) end
    end
    setLocalHidden(instance, shouldHide(instance))
    if states.super and isWorldEffect(instance) then
        local ok=readProperty(instance,"Enabled")
        if ok and not isPortalParticle(instance) then watchedEffects[instance]=true end
    end
    return false
end

local function refreshEventVisuals()
    local shared = controller.shared
    local feature = shared and shared.EventOptimize
    if feature and type(feature.refresh) == "function" then feature.refresh() end
end

local function processVisualEntry(object, walk)
    if walk and object~=workspace and object~=lighting
        and not object:IsDescendantOf(workspace) and not object:IsDescendantOf(lighting) then return end
    if object.Parent then
        local parked=processOne(object)
        if walk and not parked then
            local children=object:GetChildren()
            if #children>0 then scanStack[#scanStack+1]=children end
        end
    elseif originals[object] then
        applyProperties(object,noVisualChanges)
    end
end

local function startProcessing()
    if processing then return end
    processing = true
    task.defer(function()
        local lastError
        while controller.active and (first<=last or #scanStack>0) do
            local deadline = os.clock()+0.00075
            for step=1,64 do
                if os.clock()>=deadline then break end
                -- Dành lượt định kỳ cho thay đổi mới trong khi quét cảnh ban đầu.
                local object,walk
                if step%4==1 then object=nextQueuedVisual() end
                if not object then object=nextScanVisual();walk=object~=nil end
                if not object then object=nextQueuedVisual() end
                if not object then break end
                local ok, problem=pcall(processVisualEntry,object,walk)
                if not ok and tostring(problem)~=lastError then
                    lastError=tostring(problem)
                    warn("[Optimize] " .. lastError)
                end
            end
            if first<=last or #scanStack>0 then runService.Heartbeat:Wait() end
        end
        table.clear(queue);table.clear(pending);table.clear(scanStack)
        first,last,processing=1,0,false
        if controller.active and controller.refreshEvent and not states.super then
            controller.refreshEvent = false
            refreshEventVisuals()
        end
    end)
end

local function disconnectWatches()
    for _, connection in ipairs(connections) do connection:Disconnect() end
    table.clear(connections)
end

-- ScreenGui được quản lý riêng trong suppressGameUI. Bộ lọc cảnh chỉ dùng Workspace và Lighting.
local visualRoots={workspace,lighting}
local function watchRoots()
    if #connections>0 or not anyVisual() then return end
    for _, root in ipairs(visualRoots) do
        connections[#connections+1]=root.DescendantAdded:Connect(function(instance)
            if not controller.active or not anyVisual() then return end
            if not originals[instance] and not hasVisualProperties(instance)
                and not (states.super and (isExteriorRoot(instance) or isRankSceneryRoot(instance) or isOtherCharacter(instance))) then return end
            enqueue(instance)
            startProcessing()
        end)
    end
    connections[#connections+1]=workspace.DescendantRemoving:Connect(function(instance)
        removeEffectGuard(instance)
        watchedEffects[instance]=nil
        if objectBoxes[instance] then removeObjectBox(instance) end
        if originals[instance] then
            -- Trả thuộc tính ngay khi object rời scope, không giữ object đã bị game dọn.
            applyProperties(instance,{})
        end
    end)
end

-- Chỉ quét khi đổi trạng thái; xử lý theo lô, không quét lại toàn map mỗi frame.
local function refreshVisuals()
    table.clear(scanStack)
    if anyVisual() then
        watchRoots()
        scanStack[1]=table.clone(visualRoots)
    else
        disconnectWatches()
        for instance in pairs(originals) do enqueue(instance) end
    end
    applyGlobalSettings()
    startProcessing()
end

-- Đồng bộ tùy chọn Item Popups theo Super Optimize.
syncItemPopups = function()
    if session.popupBusy then return end
    if not states.super and session.itemPopupOriginal == nil then return end
    session.popupBusy = true
    task.defer(function()
        local ok, err = pcall(function()
            local library = game:GetService("ReplicatedStorage").Library
            local settings = require(library.Client.SettingsCmds)
            local save = require(library.Client.Save)
            local network = require(library.Client.Network)
            local key = "ItemNotifications"
            local options = require(library.Shared.Variables).SettingsInfo[key].options
            local off = assert(table.find(options, "Off"), "Không tìm thấy tùy chọn Off")
            local current = settings.GetValue(key)
            assert(options[current], "Chưa đọc được Item Popups")

            -- Remote của menu chỉ chuyển sang lựa chọn kế tiếp trong vòng.
            local attempts = 0
            local lastTarget
            while true do
                local owner=environment.DuyDuyRankOptimize
                local on=owner and owner.active and owner.states.super
                if on and session.itemPopupOriginal == nil then session.itemPopupOriginal = current end
                local target = on and off or session.itemPopupOriginal
                if not target or current == target then
                    if not on then session.itemPopupOriginal = nil end
                    return
                end
                if target ~= lastTarget then
                    lastTarget = target
                    attempts = 0
                end
                assert(attempts < #options, "Không chuyển được Item Popups tới lựa chọn yêu cầu")
                attempts += 1
                local success, reason, newValue = network.Invoke("Toggle Setting", key)
                assert(success and options[newValue], reason or "Game từ chối đổi Item Popups")
                current = newValue
                local data = save.Get()
                if data and data.Settings then data.Settings[key] = current end
                if current ~= target then task.wait(0.2) end
            end
        end)
        session.popupBusy = false
        if not ok then warn("[Super Optimize] Item Popups: " .. tostring(err)) end
    end)
end

-- Áp dụng thay đổi trạng thái của một toggle Optimize.
local function updateState(key, enabled)
    if not controller.active then return end
    enabled = enabled == true
    if states[key] == enabled then return end
    states[key] = enabled
    -- Super đã bao phủ hai bộ lọc nhẹ. Áp lựa chọn đó khi tắt Super.
    if states.super and key ~= "super" then return end
    if key == "objects" or key == "super" then
        if states.objects and not states.super then
            task.defer(connectObjectDamage)
        else
            if damageConnection then damageConnection:Disconnect(); damageConnection = nil end
            for object in pairs(objectBoxes) do removeObjectBox(object) end
        end
    end
    if key == "super" then
        if enabled then startDeepOptimize() else stopDeepOptimize() end
        controller.refreshEvent = not enabled
        requestRendering("super", enabled)
        syncItemPopups()
    end
    refreshVisuals()
end

-- Xuất toggle ẩn loot box và hiệu ứng liên quan.
features.OptimizeDisableLootBoxes = {
    duy = function(enabled)
        updateState("lootBoxes", enabled)
    end,
}

-- Xuất toggle thay vật thể trong zone bằng khối xám.
features.OptimizeDisableObjects = {
    duy = function(enabled)
        updateState("objects", enabled)
    end,
}

-- Xuất toggle tối ưu hiển thị tổng hợp.
features.OptimizeSuper = {
    requestRendering = requestRendering,
    duy = function(enabled, shared)
        if shared then controller.shared = shared end
        updateState("super", enabled)
    end,
}

-- Lưu giới hạn FPS của client trước khi bật toggle.
local fpsTarget = 30
local previousFpsCap
local fpsEnabled = false
local setFpsCap = setfpscap or set_fps_cap
local getFpsCap = getfpscap or get_fps_cap

-- Áp dụng giới hạn FPS qua API của executor.
local function applyFpsCap(value)
    if type(setFpsCap) ~= "function" then
        warn("[FPS Limit] Executor không hỗ trợ giới hạn FPS")
        return false
    end
    local ok, err = pcall(setFpsCap, value)
    if not ok then warn("[FPS Limit] " .. tostring(err)) end
    return ok
end

features.OptimizeFpsLimit = {
    setTarget = function(value)
        if not controller.active then return false end
        local fps = tonumber(value)
        if not fps or fps < 1 or fps > 2000 or fps % 1 ~= 0 then
            warn("[FPS Limit] Nhập số nguyên từ 1 đến 2000")
            return false
        end
        fpsTarget = fps
        if fpsEnabled then applyFpsCap(fpsTarget) end
        return true
    end,
    duy = function(enabled)
        if not controller.active or enabled == fpsEnabled then return end
        if enabled then
            local saved = 0
            if type(getFpsCap) == "function" then
                local ok, value = pcall(getFpsCap)
                if ok and type(value) == "number" then saved = value end
            end
            if applyFpsCap(fpsTarget) then
                previousFpsCap = saved
                fpsEnabled = true
            end
        elseif applyFpsCap(previousFpsCap) then
            previousFpsCap = nil
            fpsEnabled = false
        end
    end,
}

controller.states=states
controller.stop=function()
    if not controller.active then return end
    states.super,states.objects,states.lootBoxes=false,false,false
    disconnectWatches()
    stopDeepOptimize()
    if #sceneVault:GetChildren()==0 then sceneVault:Destroy() end
    if damageConnection then damageConnection:Disconnect();damageConnection=nil end
    for object in pairs(objectBoxes) do removeObjectBox(object) end
    for instance in pairs(originals) do applyProperties(instance,{}) end
    refreshEventVisuals()
    table.clear(queue);table.clear(pending);table.clear(scanStack)
    first,last=1,0
    requestRendering("super",false)
    syncItemPopups()
    features.OptimizeFpsLimit.duy(false)
    controller.active=false
end
environment.DuyDuyRankOptimize=controller

return features

end

-- ==================== CẤU HÌNH / VÒNG ĐỜI ====================
-- ANTI-AFK: luôn bật, không có control/launcher flag để tắt.
local antiAfkStop
local function startAntiAfk()
 local env=getgenv()
 if type(env.DuyDuyRankAntiAfk)=="function" then env.DuyDuyRankAntiAfk() end
 local input=game:GetService("UserInputService")
 local player=game:GetService("Players").LocalPlayer
 local active=true
 local connections={}
 local pulse,release
 local methods={}
 local status={attempts=0,confirmed=0,lastInputAt=os.clock(),lastEngineIdle=0}
 env.DuyDuyRankAntiAfkStatus=status
 local function add(name,prepare)
  methods[#methods+1]={name=name,prepare=prepare}
 end
 -- Ưu tiên input bên trong client, kể cả mobile/cửa sổ nền.
 local ok,virtual=pcall(function()return input:CreateVirtualInput()end)
 if ok and virtual then
  add("VirtualInput",function()
   if input:GetFocusedTextBox() then return end
   return function(down)virtual:SendKey(down,Enum.KeyCode.Space,false)end
  end)
 end
 local managerOk,manager=pcall(function()return game:GetService("VirtualInputManager")end)
 if managerOk and manager then
  add("VirtualInputManager",function()
   if input:GetFocusedTextBox() then return end
   return function(down)manager:SendKeyEvent(down,Enum.KeyCode.Space,false,game)end
  end)
 end
 local userOk,user=pcall(function()return game:GetService("VirtualUser")end)
 if userOk and user then
  add("VirtualUser",function()
   local camera=workspace.CurrentCamera
   if not camera then return end
   user:CaptureController()
   return function(down)
    if down then user:Button2Down(Vector2.new(0,0),camera.CFrame)
    else user:Button2Up(Vector2.new(0,0),camera.CFrame) end
   end
  end)
 end
 if type(keypress)=="function" and type(keyrelease)=="function" then
  add("Native",function()
   if input:GetFocusedTextBox() or (type(isrbxactive)=="function" and not isrbxactive()) then return end
   return function(down)if down then keypress(0x20) else keyrelease(0x20) end end
  end)
 end
 local function observed(event)
  -- Cùng nhóm input mà EngineIdleRule của game chấp nhận; không tính di chuột.
  local kind=event.UserInputType
  if kind==Enum.UserInputType.Keyboard or kind==Enum.UserInputType.Touch
   or kind==Enum.UserInputType.MouseButton1 or kind==Enum.UserInputType.MouseButton2
   or kind==Enum.UserInputType.MouseButton3 then
   status.lastInputAt=os.clock()
   status.confirmed+=1
  end
 end
 connections[#connections+1]=input.InputBegan:Connect(observed)
 local nextInput=os.clock()+30
 local function cleanup()
  active=false
  for _,connection in ipairs(connections)do connection:Disconnect()end
  table.clear(connections)
  if pulse then pcall(task.cancel,pulse);pulse=nil end
  if release then pcall(release,false);release=nil end
  status.stopped=true
  if env.DuyDuyRankAntiAfk==cleanup then env.DuyDuyRankAntiAfk=nil end
 end
 antiAfkStop=cleanup;env.DuyDuyRankAntiAfk=cleanup
 connections[#connections+1]=player.Idled:Connect(function(seconds)
  status.lastEngineIdle=seconds
  nextInput=0 -- Cần thử lại dù API lần trước không ném lỗi.
 end)
 local preferred=1
 local warned=false
 connections[#connections+1]=game:GetService("RunService").Heartbeat:Connect(function()
  if not active or pulse or os.clock()<nextInput then return end
  nextInput=os.clock()+30
  pulse=task.defer(function()
   if release then
    local released=pcall(release,false)
    if not released then nextInput=os.clock()+10;pulse=nil;return end
    release=nil
   end
   local confirmed=false
   for offset=0,#methods-1 do
    if not active then break end
    local index=(preferred+offset-1)%#methods+1
    local method=methods[index]
    local ready,send=pcall(method.prepare)
    if ready and send then
     local before=status.confirmed
     status.attempts+=1;status.method=method.name
     release=send
     local down=pcall(send,true)
     if down then task.wait(0.08)end
     local up=pcall(send,false)
     if up or not down then release=nil end
     if down and up then
      task.wait(0.25)
      if status.confirmed>before then
       preferred=index;confirmed=true;warned=false;break
      end
     end
     if down and not up then break end -- Không chồng phương thức khi chưa nhả được phím.
    end
   end
   status.inputConfirmed=confirmed
   if not confirmed then
    nextInput=os.clock()+10
    if not warned then
     warned=true
     warn("[Duy Duy / Anti-AFK] Chưa xác nhận input được Roblox ghi nhận; executor có thể không hỗ trợ. Sẽ thử lại.")
    end
   end
   pulse=nil
  end)
 end)
end
local api={}
api.Defaults={FarmAutoTap=true,FarmInfinityPetSpeed=true,FarmFastFarm=true,
 FarmAutoCollectOrb=true,OptimizeDisableLootBoxes=true,OptimizeDisableObjects=true,
 OptimizeSuper=true,OptimizeFpsLimit=false,AutoOpenGifts=true,AutoClaimFreeGift=true,AutoEquipEnchant=true,
 WebhookEnabled=true,RankWebhookEnabled=true,MailAutoClaim=true,
 FarmAutoPetSlot=true,FarmAutoEggSlot=true,FarmAutoBuyNextArea=true}
local loaded,all={},{}
local rankMode=false
local rankSettings={"FarmAutoPetSlot","FarmAutoEggSlot","FarmAutoBuyNextArea"}
local desiredRankSettings={}
function api.SetRankMode(on)
 rankMode=on==true
 for _,id in ipairs(rankSettings) do
  if desiredRankSettings[id] then desiredRankSettings[id].original(rankMode and desiredRankSettings[id].wanted) end
 end
end
local hidden=setmetatable({},{__mode="k"})
local uiConnections={}
local uiAddedConnection
local protectedGui
-- [RANK-CORE-UI] Super xóa UI gốc; rejoin mới khôi phục các Instance đã Destroy.
local coreStates={}
local topbarState
local coreAddedConnection
local coreCleanupGeneration=0
local function clearCoreObject(object)
 if protectedGui and (object==protectedGui or object:IsDescendantOf(protectedGui)) then return end
 if protectedGui and protectedGui:IsDescendantOf(object) then
  -- Giữ đường dẫn tới stats, chỉ dọn những nhánh khác.
  for _,child in ipairs(object:GetChildren()) do clearCoreObject(child) end
  return
 end
 local ok,problem=pcall(function()object:Destroy()end)
 if not ok then warn("[Super Optimize] Không xóa được CoreGui child: "..tostring(problem)) end
end
local function restoreCoreUI(reveal)
 coreCleanupGeneration+=1
 if coreAddedConnection then coreAddedConnection:Disconnect();coreAddedConnection=nil end
 local starter=game:GetService("StarterGui")
 for kind,enabled in pairs(coreStates) do pcall(function()starter:SetCoreGuiEnabled(kind,enabled)end) end
 table.clear(coreStates)
 if topbarState~=nil then pcall(function()starter:SetCore("TopbarEnabled",topbarState)end);topbarState=nil end
 if reveal then pcall(function()starter:SetCore("TopbarEnabled",true)end) end
end
local function suppressCoreUI()
 local starter=game:GetService("StarterGui")
 for _,kind in ipairs({Enum.CoreGuiType.Chat,Enum.CoreGuiType.PlayerList,Enum.CoreGuiType.Backpack,
  Enum.CoreGuiType.Health,Enum.CoreGuiType.EmotesMenu}) do
  local ok,enabled=pcall(function()return starter:GetCoreGuiEnabled(kind)end)
  if ok then
   coreStates[kind]=enabled
   pcall(function()starter:SetCoreGuiEnabled(kind,false)end)
  end
 end
 local ok,value=pcall(function()return starter:GetCore("TopbarEnabled")end)
 if ok and type(value)=="boolean" then
  topbarState=value
  pcall(function()starter:SetCore("TopbarEnabled",false)end)
 end
 local gotCore,core=pcall(function()return game:GetService("CoreGui")end)
 if not gotCore or typeof(core)~="Instance" then
  gotCore,core=pcall(function()return game:FindFirstChildOfClass("CoreGui")end)
 end
 if not gotCore or typeof(core)~="Instance" then
  warn("[Super Optimize] Executor không cung cấp CoreGui; bỏ qua xóa CoreGui, tiếp tục rank.")
  return
 end
 coreCleanupGeneration+=1
 local generation=coreCleanupGeneration
 local setupOK,setupError=pcall(function()
 coreAddedConnection=core.DescendantAdded:Connect(function(object)
  if protectedGui and (object==protectedGui or object:IsDescendantOf(protectedGui)) then return end
  task.defer(function()
   if generation~=coreCleanupGeneration then return end
   pcall(function()
    if not object:IsDescendantOf(core) then return end
    local parent=object.Parent
    if parent==core or (protectedGui and parent and protectedGui:IsDescendantOf(parent)) then clearCoreObject(object) end
   end)
  end)
 end)
 for _,object in ipairs(core:GetChildren()) do clearCoreObject(object) end
 end)
 if not setupOK then
  coreCleanupGeneration+=1
  if coreAddedConnection then coreAddedConnection:Disconnect();coreAddedConnection=nil end
  warn("[Super Optimize] CoreGui không truy cập được; tiếp tục rank: "..tostring(setupError))
 end
end
local function restoreGameUI()
 restoreCoreUI()
 if uiAddedConnection then uiAddedConnection:Disconnect();uiAddedConnection=nil end
 for _,record in pairs(uiConnections) do record.enabled:Disconnect();record.destroying:Disconnect() end
 table.clear(uiConnections)
 for gui,enabled in pairs(hidden) do if gui.Parent and gui.Enabled==false then gui.Enabled=enabled end end
 table.clear(hidden)
end
local function suppressGameUI(on)
 restoreGameUI()
 if not on then return end
 suppressCoreUI()
 local pg=game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
 local function hide(gui)
  if gui==protectedGui or not gui:IsA("ScreenGui") or hidden[gui]~=nil then return end
  hidden[gui]=gui.Enabled
  gui.Enabled=false
  local record={}
  uiConnections[gui]=record
  record.enabled=gui:GetPropertyChangedSignal("Enabled"):Connect(function()
   if gui.Enabled then gui.Enabled=false end
  end)
  record.destroying=gui.Destroying:Connect(function()
   record.enabled:Disconnect();record.destroying:Disconnect()
   uiConnections[gui]=nil;hidden[gui]=nil
  end)
 end
 for _,gui in ipairs(pg:GetChildren()) do hide(gui) end
 uiAddedConnection=pg.ChildAdded:Connect(hide)
end
function api.Stop()
 if antiAfkStop then antiAfkStop();antiAfkStop=nil end
 restoreGameUI()
 for flag in pairs(api.Defaults) do
  if all[flag] then pcall(all[flag].duy,false,all) end
 end
 local opt=getgenv().DuyDuyRankOptimize
 if loaded.optimize and opt and opt.stop then pcall(opt.stop) end
end
function api.Configure(config,gui)
 config=config or {}
 protectedGui=gui
 for _,name in ipairs({"farm","automatic","mail","webhook","optimize"}) do
  loaded[name]=moduleFactories[name]()
  for flag,feature in pairs(loaded[name]) do all[flag]=feature end
 end
 if config.fpsTarget~=nil then assert(all.OptimizeFpsLimit.setTarget(config.fpsTarget),"Invalid fpsTarget") end
 for _,id in ipairs(rankSettings) do
  local feature=all[id]
  local choice={original=feature.duy,wanted=true}
  desiredRankSettings[id]=choice
  feature.duy=function(on)choice.wanted=on==true;choice.original(rankMode and choice.wanted)end
 end
 local wanted=config.enchants or {"Explosive","Strong Pets","Strong Pets","Criticals","Criticals"}
 all.AutoEquipEnchant.configureCatalog(wanted,resolveItemList)
 all.AutoEquipEnchant.clear()
 for _,name in ipairs(wanted) do assert(all.AutoEquipEnchant.add(name),"Unknown enchant: "..tostring(name)) end
 local gifts=config.gifts or "all"
 if gifts=="all" then
  gifts={}
  for _,name in ipairs(all.AutoOpenGifts.getOptions()) do if name~="" then table.insert(gifts,name) end end
 end
 all.AutoOpenGifts.setSelection(gifts)
 local webhook=config.petWebhook or {}
 all.WebhookEnabled.setUrl(webhook.url or "")
 all.WebhookEnabled.setSelection(webhook.events or {"Huge","Titanic","Gargantuan"})
 local rankWebhook=config.rankWebhook or {}
 all.RankWebhookEnabled.setUrl(rankWebhook.url or "")
 all.RankWebhookEnabled.setTarget(rankWebhook.target or rankWebhook.targetRank)
 local super=all.OptimizeSuper
 super.restoreCoreUI=function()restoreCoreUI(true)end
 local original=super.duy
 super.duy=function(on,shared) original(on,shared);suppressGameUI(on) end
 if config.mode=="normal" then
  for id,feature in pairs(all) do
   if type(id)=="string" and id:match("^Optimize") and type(feature)=="table" and type(feature.duy)=="function" then
    local disable=feature.duy
    feature.duy=function(_,shared)return disable(false,shared)end
   end
  end
 end
 -- Nội bộ: rank.lua điều phối các worker phụ thuộc AutoRank, UI chỉ nối control.
 all.RankBackground={duy=function(on)api.SetRankMode(on)end}
 startAntiAfk()
 return all
end
return api
