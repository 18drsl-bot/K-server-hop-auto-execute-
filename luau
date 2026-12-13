local CoreGui = game:GetService("CoreGui")
local TS = game:GetService("TeleportService")
local GS = game:GetService("GuiService")
local UIS = game:GetService("UserInputService")
local HS = game:GetService("HttpService")
local player = game:GetService("Players").LocalPlayer

local ASSET = "rbxassetid://115331816771897"
local KEY = Enum.KeyCode.K
local button, credit
local teleporting, building = false, false

local req = request or http_request
    or (syn and syn.request)
    or (http and http.request)
    or (fluxus and fluxus.request)

local function create(class, parent, properties)
    local object = Instance.new(class)
    for property, value in pairs(properties) do
        object[property] = value
    end
    object.Parent = parent
    return object
end

--------------------------------------------------------------------------------
-- Picker icons: put your rbxassetid in here later (empty = blank box)
--------------------------------------------------------------------------------

local ICONS = {
    largest = "",   -- e.g. "rbxassetid://1234567890"
    low     = "",
    ping    = "",
    random  = "",
    cancel  = "",
}

--------------------------------------------------------------------------------
-- Server list: collect open servers, retry on rate limits
--------------------------------------------------------------------------------

local MAX_PAGES      = 5      -- up to 500 servers scanned
local MAX_HOP_TRIES  = 8      -- different servers tried before falling back
local WATCHDOG_TIME  = 12     -- seconds to wait for a teleport before trying the next one

local tried = {}
local queue = {}
local attempts = 0
local watchdogToken = 0
local hopMode = "largest"

local setStatus   -- defined by the picker UI below

local function httpGet(url)
    for try = 1, 4 do
        local ok, body = pcall(function()
            if req then
                local res = req({ Url = url, Method = "GET" })
                if res.StatusCode == 429 then error("rate limited") end
                return res.Body
            end
            return game:HttpGet(url)
        end)
        if ok and body and body ~= "" then
            local decoded, data = pcall(HS.JSONDecode, HS, body)
            if decoded and type(data) == "table" and not data.errors then
                return data
            end
        end
        task.wait(1.5 * try)
    end
    return nil
end

-- mode: "largest" (most players), "low" (fewest players), "ping" (lowest ping), "random"
local function fetchServers(mode)
    local found = {}
    local cursor
    local base = "https://games.roblox.com/v1/games/"
        .. game.PlaceId .. "/servers/Public?sortOrder=Desc&excludeFullGames=true&limit=100"

    for _ = 1, MAX_PAGES do
        local data = httpGet(base .. (cursor and "&cursor=" .. HS:UrlEncode(cursor) or ""))
        if not data then break end

        for _, server in ipairs(data.data or {}) do
            local id = server.id
            local playing, max = tonumber(server.playing) or 0, tonumber(server.maxPlayers) or 0
            if id and id ~= game.JobId and not tried[id] and playing < max - 1 then
                found[#found+1] = {
                    id = id,
                    playing = playing,
                    ping = tonumber(server.ping) or math.huge,
                }
            end
        end

        cursor = data.nextPageCursor
        if not cursor or cursor == "" then break end
    end

    if mode == "random" then
        for i = #found, 2, -1 do
            local j = math.random(i)
            found[i], found[j] = found[j], found[i]
        end
    else
    table.sort(found, function(a, b)
        if mode == "largest" then
            return a.playing > b.playing
        elseif mode == "low" then
            -- fewest players, but skip totally empty servers when possible
            local ae, be = a.playing == 0, b.playing == 0
            if ae ~= be then return be end
            return a.playing < b.playing
        else -- ping
            if a.ping ~= b.ping then return a.ping < b.ping end
            return a.playing > b.playing
        end
    end)
    end

    local ids = {}
    for _, s in ipairs(found) do ids[#ids+1] = s.id end
    return ids
end

--------------------------------------------------------------------------------
-- Hop with fallbacks:
--   1. best server for the chosen mode (next best if one fails, up to MAX_HOP_TRIES)
--   2. normal Teleport (Roblox picks)
--   3. rejoin the same server
--------------------------------------------------------------------------------

local stage = "hop"
local nextAttempt

local function status(text)
    if setStatus then setStatus(text) end
end

local function startWatchdog()
    watchdogToken = watchdogToken + 1
    local token = watchdogToken
    task.delay(WATCHDOG_TIME, function()
        if teleporting and token == watchdogToken then
            nextAttempt()
        end
    end)
end

function nextAttempt()
    if not teleporting then return end
    attempts = attempts + 1

    if stage == "hop" then
        if #queue == 0 then
            status("Finding servers...")
            queue = fetchServers(hopMode)
        end
        local server = table.remove(queue, 1)
        if server and attempts <= MAX_HOP_TRIES then
            tried[server] = true
            status("Joining... (" .. attempts .. ")")
            local ok = pcall(TS.TeleportToPlaceInstance, TS, game.PlaceId, server, player)
            if ok then startWatchdog() return end
            task.wait(0.5)
            return nextAttempt()
        end
        stage = "random"
    end

    if stage == "random" then
        stage = "rejoin"
        status("Joining any server...")
        local ok = pcall(TS.Teleport, TS, game.PlaceId, player)
        if ok then startWatchdog() return end
    end

    if stage == "rejoin" then
        stage = "done"
        status("Rejoining...")
        local ok = pcall(TS.TeleportToPlaceInstance, TS, game.PlaceId, game.JobId, player)
        if ok then startWatchdog() return end
    end

    status("Retrying...")
    task.wait(3)
    stage, attempts, queue, tried = "hop", 0, {}, {}
    return nextAttempt()
end

local function hop(mode)
    if teleporting then return end
    teleporting = true
    hopMode = mode or "largest"
    stage, attempts, queue, tried = "hop", 0, {}, {}
    task.spawn(nextAttempt)
end

TS.TeleportInitFailed:Connect(function(p, result, message)
    if p ~= player or not teleporting then return end
    warn("[Server Hop] teleport failed:", tostring(result), tostring(message))
    watchdogToken = watchdogToken + 1
    task.delay(1, nextAttempt)
end)

--------------------------------------------------------------------------------
-- Picker page (styled like Roblox's respawn popup)
--------------------------------------------------------------------------------

local pickerGui, pickerOpen = nil, false
local fakeEscape = false   -- true while we press Escape ourselves

local function font(bold)
    local ok, f = pcall(function()
        return bold and Enum.Font.BuilderSansBold or Enum.Font.BuilderSansMedium
    end)
    return ok and f or (bold and Enum.Font.GothamBold or Enum.Font.GothamMedium)
end

local function closeEscMenu()
    if not GS.MenuIsOpen then return end
    -- try the direct way first, then press Escape for you
    local ok = pcall(function() GS:SetMenuIsOpen(false) end)
    if ok and not GS.MenuIsOpen then return end
    fakeEscape = true
    task.delay(0.3, function() fakeEscape = false end)
    pcall(function()
        local vim = game:GetService("VirtualInputManager")
        vim:SendKeyEvent(true, Enum.KeyCode.Escape, false, game)
        task.wait()
        vim:SendKeyEvent(false, Enum.KeyCode.Escape, false, game)
    end)
end

local function closePicker()
    pickerOpen = false
    setStatus = nil
    if pickerGui then pickerGui:Destroy(); pickerGui = nil end
end

local function openPicker()
    if pickerOpen or teleporting then return end
    pickerOpen = true
    closeEscMenu()

    local parent = (gethui and gethui()) or CoreGui
    pickerGui = create("ScreenGui", parent, {
        Name = "ServerHopPicker",
        IgnoreGuiInset = true,
        ResetOnSpawn = false,
        DisplayOrder = 2147483000,
        ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
    })

    -- dim the game behind it
    create("Frame", pickerGui, {
        Size = UDim2.fromScale(1, 1),
        BackgroundColor3 = Color3.new(0, 0, 0),
        BackgroundTransparency = 0.45,
        BorderSizePixel = 0,
    })

    -- free the mouse (shift lock / first person)
    create("TextButton", pickerGui, {
        Text = "", Modal = true, BackgroundTransparency = 1,
        Size = UDim2.fromOffset(1, 1),
    })

    local panel = create("Frame", pickerGui, {
        AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.fromScale(0.5, 0.5),
        Size = UDim2.fromOffset(460, 460),
        BackgroundColor3 = Color3.new(0, 0, 0),
        BorderSizePixel = 0,
    })
    create("UICorner", panel, { CornerRadius = UDim.new(0, 10) })

    create("TextLabel", panel, {
        Text = "Which server do you want to join?",
        Font = font(true),
        TextSize = 24,
        TextColor3 = Color3.fromRGB(225, 225, 225),
        BackgroundTransparency = 1,
        Position = UDim2.fromOffset(0, 34),
        Size = UDim2.new(1, 0, 0, 30),
    })

    local statusLbl = create("TextLabel", panel, {
        Text = "",
        Font = font(false),
        TextSize = 15,
        TextColor3 = Color3.fromRGB(170, 170, 170),
        BackgroundTransparency = 1,
        Position = UDim2.new(0, 0, 1, -38),
        Size = UDim2.new(1, 0, 0, 22),
    })

    local list = create("Frame", panel, {
        BackgroundTransparency = 1,
        AnchorPoint = Vector2.new(0.5, 0),
        Position = UDim2.new(0.5, 0, 0, 90),
        Size = UDim2.new(0, 300, 0, 310),
    })
    create("UIListLayout", list, {
        Padding = UDim.new(0, 12),
        SortOrder = Enum.SortOrder.LayoutOrder,
        HorizontalAlignment = Enum.HorizontalAlignment.Center,
    })

    local NAVY = Color3.fromRGB(22, 38, 104)
    local buttons = {}

    local function option(order, text, icon, primary, onClick, thin)
        local bold = primary and not thin
        local b = create("TextButton", list, {
            LayoutOrder = order,
            Text = "",
            AutoButtonColor = false,
            Size = UDim2.new(1, 0, 0, 48),
            BackgroundColor3 = primary and NAVY or Color3.new(0, 0, 0),
            BorderSizePixel = 0,
        })
        create("UICorner", b, { CornerRadius = UDim.new(0, 8) })
        local st = create("UIStroke", b, {
            Color = Color3.new(1, 1, 1),
            Thickness = bold and 2.5 or 1,
            Transparency = bold and 0 or 0.15,
            ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
        })

        -- icon slot (invisible until you set an image in ICONS at the top)
        local box = create("ImageLabel", b, {
            Name = "Icon",
            Image = icon or "",
            BackgroundTransparency = 1,
            ScaleType = Enum.ScaleType.Fit,
            AnchorPoint = Vector2.new(0, 0.5),
            Position = UDim2.new(0, 12, 0.5, 0),
            Size = UDim2.fromOffset(28, 28),
        })
        create("UICorner", box, { CornerRadius = UDim.new(0, 4) })

        create("TextLabel", b, {
            Text = text,
            Font = font(false),
            TextSize = 18,
            TextColor3 = Color3.new(1, 1, 1),
            BackgroundTransparency = 1,
            Size = UDim2.fromScale(1, 1),
        })

        b.MouseEnter:Connect(function()
            b.BackgroundColor3 = primary and Color3.fromRGB(32, 52, 130) or Color3.fromRGB(30, 30, 30)
            st.Thickness = 2.5; st.Transparency = 0
        end)
        b.MouseLeave:Connect(function()
            b.BackgroundColor3 = primary and NAVY or Color3.new(0, 0, 0)
            st.Thickness = bold and 2.5 or 1; st.Transparency = bold and 0 or 0.15
        end)
        b.Activated:Connect(onClick)
        buttons[#buttons+1] = b
        return b
    end

    local function choose(mode)
        return function()
            if teleporting then return end
            for _, b in ipairs(buttons) do b.Active = false end
            hop(mode)
        end
    end

    option(1, "Largest Server",  ICONS.largest, true,  choose("largest"))
    option(2, "Low Members",     ICONS.low,     true,  choose("low"),  true)
    option(3, "Best Ping",       ICONS.ping,    true,  choose("ping"), true)
    option(4, "Random Server",   ICONS.random,  true,  choose("random"), true)
    option(5, "Cancel",          ICONS.cancel,  false, function()
        teleporting = false
        watchdogToken = watchdogToken + 1
        closePicker()
    end)

    setStatus = function(text)
        if statusLbl and statusLbl.Parent then statusLbl.Text = text end
    end
end

local function createButtonUnsafe()
    if building or (button and button.Parent) then return end
    building = true

    local shield = CoreGui:FindFirstChild("SettingsShield", true)
    local frame = shield and shield:FindFirstChild("MenuButtons", true)

    if not frame then
        building = false
        return
    end

    local template = frame:FindFirstChild("MenuButtonContainer1")
        or frame:FindFirstChild("MenuButtonContainer2")

    if not template then
        building = false
        return
    end

    local duplicate = frame:FindFirstChild("IntegratedServerHopButton")
    if duplicate then duplicate:Destroy() end

    button = template:Clone()
    button.Name = "IntegratedServerHopButton"
    button.LayoutOrder = 4   -- after Rejoin (3), before Resume (5)

    local existing = frame:FindFirstChild("MenuButtonContainer3")
    if existing then existing.LayoutOrder = 5 end

    local label = button:FindFirstChildWhichIsA("TextLabel", true)
    if label then label.Text = "Server Hop" end

    local hint = button:FindFirstChild("Hint", true)

    if hint and (hint:IsA("ImageLabel") or hint:IsA("ImageButton")) then
        hint.Size = UDim2.fromOffset(24, 24)
        hint.ImageTransparency = 1
        hint.BackgroundTransparency = 1
        hint.ClipsDescendants = false

        local keycap = create("Frame", hint, {
            Name = "CustomKeycap",
            Size = UDim2.fromScale(1, 1),
            BackgroundTransparency = 1,
            BorderSizePixel = 0,
            ZIndex = hint.ZIndex + 1
        })

        create("UIStroke", keycap, {
            Color = Color3.new(1, 1, 1),
            Thickness = 1.8,
            ApplyStrokeMode = Enum.ApplyStrokeMode.Border
        })

        create("UICorner", keycap, {
            CornerRadius = UDim.new(0, 1)
        })

        create("ImageLabel", keycap, {
            Image = ASSET,
            Size = UDim2.new(1, -6, 1, -6),
            Position = UDim2.fromScale(0.5, 0.5),
            AnchorPoint = Vector2.new(0.5, 0.5),
            BackgroundTransparency = 1,
            ScaleType = Enum.ScaleType.Fit,
            ZIndex = keycap.ZIndex + 1
        })

        create("TextLabel", keycap, {
            Text = KEY.Name,
            Size = UDim2.fromScale(1, 1),
            BackgroundTransparency = 1,
            TextColor3 = Color3.new(1, 1, 1),
            Font = Enum.Font.GothamMedium,
            TextSize = 14,
            ZIndex = keycap.ZIndex + 2
        })
    end

    local click = button:FindFirstChild("MenuButton", true)
        or button:FindFirstChildWhichIsA("GuiButton", true)

    if click and click:IsA("GuiButton") then
        click.Activated:Connect(openPicker)

        local function hover(value)
            click.BackgroundTransparency = value
            if click:IsA("ImageButton") then
                click.ImageTransparency = value
            end
        end

        click.MouseEnter:Connect(function() hover(0.81) end)
        click.MouseLeave:Connect(function() hover(0.88) end)
    end

    local channel = shield:FindFirstChild("ServerChannelLabel", true)

    if channel and not credit then
        credit = channel:Clone()
        credit.Name = "IntegratedServerHopCreditLabel"
        credit.Text = "Integrated Server Hop by <b><font color='#69aee5'>Bases</font></b>"
        credit.RichText = true
        credit.Size = UDim2.fromOffset(190, 26)
        credit.LayoutOrder = 7
        credit.Parent = channel.Parent
    end

    button.Parent = frame
    building = false
end

UIS.InputBegan:Connect(function(input)
    if UIS:GetFocusedTextBox() then return end
    if input.KeyCode == KEY then
        if pickerOpen then
            if not teleporting then closePicker() end   -- K again closes it
        elseif GS.MenuIsOpen then
            openPicker()                                -- K in the Esc menu opens it
        end
    elseif input.KeyCode == Enum.KeyCode.Escape and pickerOpen and not teleporting
        and not fakeEscape then
        closePicker()
    end
end)

-- Wrapper: if anything errors while building, unlock so the next try works
local function createButton()
    local ok, err = pcall(createButtonUnsafe)
    if not ok then
        building = false
        if button and not button.Parent then button = nil end
        warn("[Server Hop] button build failed:", err)
    end
end

-- While the Esc menu is open, keep checking that our button is still there.
-- Roblox sometimes builds the menu late or rebuilds it (tab switch, resize),
-- which used to make the Server Hop button disappear.
local watching = false
local function watchMenu()
    if watching then return end
    watching = true
    task.spawn(function()
        while GS.MenuIsOpen do
            if not (button and button.Parent) then
                button = nil
                if credit and not credit.Parent then credit = nil end
                createButton()
            end
            task.wait(0.4)
        end
        watching = false
    end)
end

GS.MenuOpened:Connect(watchMenu)

GS.MenuClosed:Connect(function()
    if button then button:Destroy(); button = nil end
    if credit then credit:Destroy(); credit = nil end
end)

if GS.MenuIsOpen then watchMenu() end
