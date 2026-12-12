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
-- Server list: collect lots of open servers, retry on rate limits
--------------------------------------------------------------------------------

local MAX_PAGES      = 5      -- up to 500 servers scanned
local MAX_HOP_TRIES  = 8      -- different servers tried before falling back
local WATCHDOG_TIME  = 12     -- seconds to wait for a teleport before trying the next one

local tried = {}              -- server ids already attempted this hop
local queue = {}              -- shuffled candidate server ids
local attempts = 0
local watchdogToken = 0

local function setLabel(text)
    if button and button.Parent then
        local label = button:FindFirstChildWhichIsA("TextLabel", true)
        if label then label.Text = text end
    end
end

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
        task.wait(1.5 * try)   -- back off: 1.5s, 3s, 4.5s...
    end
    return nil
end

local function shuffle(t)
    for i = #t, 2, -1 do
        local j = math.random(i)
        t[i], t[j] = t[j], t[i]
    end
end

local function fetchServers()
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
            -- leave a free slot so it isn't full by the time we arrive
            if id and id ~= game.JobId and not tried[id] and playing < max - 1 then
                found[#found+1] = id
            end
        end

        cursor = data.nextPageCursor
        if not cursor or cursor == "" or #found >= 60 then break end
    end

    shuffle(found)
    return found
end

--------------------------------------------------------------------------------
-- Hop logic with fallbacks:
--   1. random open server (tries up to MAX_HOP_TRIES different ones)
--   2. normal Teleport (Roblox picks a server)
--   3. rejoin the same server
--------------------------------------------------------------------------------

local stage = "hop"
local nextAttempt

local function startWatchdog()
    watchdogToken = watchdogToken + 1
    local token = watchdogToken
    task.delay(WATCHDOG_TIME, function()
        -- still here and nothing reported a failure: assume it stalled and move on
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
            setLabel("Finding servers...")
            queue = fetchServers()
        end
        local server = table.remove(queue, 1)
        if server and attempts <= MAX_HOP_TRIES then
            tried[server] = true
            setLabel("Joining... (" .. attempts .. ")")
            local ok = pcall(TS.TeleportToPlaceInstance, TS, game.PlaceId, server, player)
            if ok then startWatchdog() return end
            task.wait(0.5)
            return nextAttempt()
        end
        stage = "random"
    end

    if stage == "random" then
        stage = "rejoin"
        setLabel("Joining any server...")
        local ok = pcall(TS.Teleport, TS, game.PlaceId, player)
        if ok then startWatchdog() return end
    end

    if stage == "rejoin" then
        stage = "done"
        setLabel("Rejoining...")
        local ok = pcall(TS.TeleportToPlaceInstance, TS, game.PlaceId, game.JobId, player)
        if ok then startWatchdog() return end
    end

    -- everything failed: start over from the top after a short break
    setLabel("Retrying...")
    task.wait(3)
    stage, attempts, queue, tried = "hop", 0, {}, {}
    return nextAttempt()
end

local function hop()
    if teleporting then return end
    teleporting = true
    stage, attempts, queue, tried = "hop", 0, {}, {}
    task.spawn(nextAttempt)
end

TS.TeleportInitFailed:Connect(function(p, result, message)
    if p ~= player or not teleporting then return end
    warn("[Server Hop] teleport failed:", tostring(result), tostring(message))
    watchdogToken = watchdogToken + 1   -- cancel the pending watchdog
    task.delay(1, nextAttempt)          -- try the next server
end)

local function createButton()
    if building then return end
    if button and button.Parent then
        button.Visible = true
        button.LayoutOrder = 4
        return
    end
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
    button.LayoutOrder = 4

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
        click.Activated:Connect(hop)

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
        credit.LayoutOrder = 8
        credit.Parent = channel.Parent
    end

    button.Parent = frame
    building = false
end

UIS.InputBegan:Connect(function(input)
    if input.KeyCode == KEY and GS.MenuIsOpen
        and not UIS:GetFocusedTextBox() then
        hop()
    end
end)

GS.MenuOpened:Connect(function()
    while GS.MenuIsOpen do
        createButton()
        task.wait(0.25)
    end
end)

GS.MenuClosed:Connect(function()
    if button then button:Destroy(); button = nil end
    if credit then credit:Destroy(); credit = nil end
end)

if GS.MenuIsOpen then task.spawn(createButton) end
