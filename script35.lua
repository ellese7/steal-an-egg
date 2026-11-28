--[[
  Search Remote Logger — Delta Executor (UNC / sUNC)
  Mira: identificare RemoteEvent/RemoteFunction usati durante Search sui searchables.

  Dal decompile (Guide / FreezeMeter / BoatClient / place dump):
  - Searchables = CollectionService tag "CW_Search"
  - UI: ProximityPrompt ActionText "Search" (Hold E)
  - Client NON chiama FireServer esplicito per Search
  - Remotes noti in ReplicatedStorage (nessuno "Search"):
      BoatMessage, BoatEscape, Crouch, MonsterCatch, MonsterAlert,
      PassOffer, Goggles, PlayAgain, Jumpscare, BecomeMouse, Revive, AdminAction
  → Il logger correla ogni traffic di rete entro una finestra dopo PromptTriggered/Searched.
]]

local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local PPS = game:GetService("ProximityPromptService")
local CS = game:GetService("CollectionService")
local RS = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")

local LP = Players.LocalPlayer
local PG = LP:WaitForChild("PlayerGui")

-- ── UNC / sUNC helpers ──────────────────────────────────────────────────────
local function resolve(names)
	for _, n in ipairs(names) do
		local ok, fn = pcall(function()
			return rawget(getfenv(), n) or (getgenv and getgenv()[n]) or _G[n]
		end)
		if ok and typeof(fn) == "function" then
			return fn
		end
	end
	return nil
end

local setclipboard = resolve({ "setclipboard", "toclipboard", "set_clipboard" })
	or (Clipboard and Clipboard.set)
local hookmetamethod = resolve({ "hookmetamethod" })
local getnamecallmethod = resolve({ "getnamecallmethod" })
local checkcaller = resolve({ "checkcaller" }) or function()
	return false
end
local newcclosure = resolve({ "newcclosure" }) or function(f)
	return f
end
local cloneref = resolve({ "cloneref" }) or function(x)
	return x
end

-- ── Config ──────────────────────────────────────────────────────────────────
local WINDOW_SEC = 2.0 -- finestra post-Search in cui ogni remote è sospetto
local MAX_LINES = 400

-- Remotes noti dal dump: non sono Search (filtrati fuori dalla finestra)
local KNOWN_NOISE = {
	BoatMessage = true,
	BoatEscape = true,
	Crouch = true,
	MonsterCatch = true,
	MonsterAlert = true,
	PassOffer = true,
	Goggles = true,
	PlayAgain = true,
	Jumpscare = true,
	BecomeMouse = true,
	Revive = true,
	AdminAction = true,
	Toggle = true, -- flashlight tool
}

-- Nomi/path che restano interessanti anche fuori finestra
local INTEREST_PAT = {
	"search",
	"searched",
	"searchable",
	"cw_search",
	"loot",
	"interact",
	"prompt",
	"key",
	"keys",
	"padlock",
	"use",
	"action",
	"hold",
}

-- ── State ───────────────────────────────────────────────────────────────────
local running = false
local lines = {}
local hooks = {}
local conns = {}
local windowUntil = 0
local lastSearchCtx = ""
local origNamecall = nil

-- ── Log / GUI ───────────────────────────────────────────────────────────────
local gui = Instance.new("ScreenGui")
gui.Name = "SearchRemoteLogger"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.DisplayOrder = 2147483647 -- sempre sopra ogni altra GUI
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
pcall(function()
	gui.ScreenInsets = Enum.ScreenInsets.None
end)
pcall(function()
	gui.ClipToDeviceSafeArea = false
end)
-- Prefer CoreGui se l'executor lo permette, altrimenti PlayerGui
do
	local parented = false
	pcall(function()
		local CoreGui = game:GetService("CoreGui")
		gui.Parent = CoreGui
		parented = gui.Parent == CoreGui
	end)
	if not parented then
		gui.Parent = PG
	end
end

-- Modal fullscreen: come Xeno/script.lua — Modal=true sblocca il mouse per cliccare la GUI
local modal = Instance.new("TextButton")
modal.Name = "MouseModal"
modal.Size = UDim2.fromScale(1, 1)
modal.BackgroundTransparency = 1
modal.Text = ""
modal.AutoButtonColor = false
modal.Active = false
modal.Modal = false
modal.Visible = false
modal.Selectable = false
modal.ZIndex = 0
modal.Parent = gui

local frame = Instance.new("Frame")
frame.Name = "Main"
frame.AnchorPoint = Vector2.new(0, 0.5)
frame.Position = UDim2.new(0, 12, 0.5, 0)
frame.Size = UDim2.fromOffset(420, 360)
frame.BackgroundColor3 = Color3.fromRGB(18, 18, 22)
frame.BorderSizePixel = 0
frame.ZIndex = 100
frame.Active = true
frame.Parent = gui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 8)
corner.Parent = frame

local title = Instance.new("TextLabel")
title.BackgroundTransparency = 1
title.Position = UDim2.fromOffset(12, 8)
title.Size = UDim2.new(1, -24, 0, 22)
title.Font = Enum.Font.GothamBold
title.TextSize = 15
title.TextXAlignment = Enum.TextXAlignment.Left
title.TextColor3 = Color3.fromRGB(235, 235, 240)
title.Text = "Search Remote Logger"
title.Parent = frame

local status = Instance.new("TextLabel")
status.BackgroundTransparency = 1
status.Position = UDim2.fromOffset(12, 30)
status.Size = UDim2.new(1, -24, 0, 16)
status.Font = Enum.Font.Gotham
status.TextSize = 12
status.TextXAlignment = Enum.TextXAlignment.Left
status.TextColor3 = Color3.fromRGB(160, 160, 170)
status.Text = "Idle — Alt = mouse libero, poi Start"
status.Parent = frame

local btnRow = Instance.new("Frame")
btnRow.BackgroundTransparency = 1
btnRow.Position = UDim2.fromOffset(12, 52)
btnRow.Size = UDim2.new(1, -24, 0, 30)
btnRow.Parent = frame

local function mkBtn(text, xScale, color)
	local b = Instance.new("TextButton")
	b.Size = UDim2.new(xScale, -4, 1, 0)
	b.BackgroundColor3 = color
	b.BorderSizePixel = 0
	b.Font = Enum.Font.GothamBold
	b.TextSize = 13
	b.TextColor3 = Color3.new(1, 1, 1)
	b.Text = text
	b.AutoButtonColor = true
	b.Parent = btnRow
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, 6)
	c.Parent = b
	return b
end

local layout = Instance.new("UIListLayout")
layout.FillDirection = Enum.FillDirection.Horizontal
layout.Padding = UDim.new(0, 6)
layout.Parent = btnRow

local btnStart = mkBtn("Start", 0.28, Color3.fromRGB(40, 140, 70))
local btnStop = mkBtn("Stop", 0.28, Color3.fromRGB(150, 50, 50))
local btnCopy = mkBtn("Copia Log", 0.36, Color3.fromRGB(50, 90, 160))
btnStop.AutoButtonColor = false

local scroll = Instance.new("ScrollingFrame")
scroll.Position = UDim2.fromOffset(12, 92)
scroll.Size = UDim2.new(1, -24, 1, -104)
scroll.BackgroundColor3 = Color3.fromRGB(10, 10, 14)
scroll.BorderSizePixel = 0
scroll.ScrollBarThickness = 6
scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
scroll.Parent = frame

local sc = Instance.new("UICorner")
sc.CornerRadius = UDim.new(0, 6)
sc.Parent = scroll

local logLabel = Instance.new("TextLabel")
logLabel.BackgroundTransparency = 1
logLabel.Position = UDim2.fromOffset(8, 6)
logLabel.Size = UDim2.new(1, -16, 0, 0)
logLabel.AutomaticSize = Enum.AutomaticSize.Y
logLabel.Font = Enum.Font.Code
logLabel.TextSize = 12
logLabel.TextXAlignment = Enum.TextXAlignment.Left
logLabel.TextYAlignment = Enum.TextYAlignment.Top
logLabel.TextColor3 = Color3.fromRGB(210, 215, 220)
logLabel.TextWrapped = true
logLabel.Text = ""
logLabel.Parent = scroll

local function refreshLog()
	local text = table.concat(lines, "\n")
	logLabel.Text = text
	task.defer(function()
		local h = logLabel.TextBounds.Y + 16
		scroll.CanvasSize = UDim2.fromOffset(0, h)
		scroll.CanvasPosition = Vector2.new(0, math.max(0, h - scroll.AbsoluteSize.Y))
	end)
end

local function stamp()
	return os.date("%H:%M:%S")
end

local function push(tag, msg)
	local line = string.format("[%s] [%s] %s", stamp(), tag, msg)
	lines[#lines + 1] = line
	while #lines > MAX_LINES do
		table.remove(lines, 1)
	end
	refreshLog()
	print("[SearchLogger]", line)
end

-- ── Helpers ─────────────────────────────────────────────────────────────────
local function fullPath(inst)
	if typeof(inst) ~= "Instance" then
		return tostring(inst)
	end
	local parts = {}
	local n = inst
	local guard = 0
	while n and n ~= game and guard < 24 do
		table.insert(parts, 1, n.Name)
		n = n.Parent
		guard += 1
	end
	return table.concat(parts, ".")
end

local function isSearchPrompt(prompt)
	if not prompt or not prompt:IsA("ProximityPrompt") then
		return false
	end
	local act = string.lower(tostring(prompt.ActionText or ""))
	if string.find(act, "search", 1, true) then
		return true
	end
	local m = prompt.Parent
	while m do
		if CS:HasTag(m, "CW_Search") then
			return true
		end
		m = m.Parent
	end
	return false
end

local function searchModelFromPrompt(prompt)
	local m = prompt and prompt.Parent
	while m do
		if CS:HasTag(m, "CW_Search") then
			return m
		end
		m = m.Parent
	end
	return prompt and prompt.Parent
end

local function openWindow(ctx)
	windowUntil = os.clock() + WINDOW_SEC
	lastSearchCtx = ctx
	push("WINDOW", string.format("aperta %.1fs — %s", WINDOW_SEC, ctx))
end

local function inWindow()
	return os.clock() <= windowUntil
end

local function interestingName(path)
	local s = string.lower(path)
	for _, pat in ipairs(INTEREST_PAT) do
		if string.find(s, pat, 1, true) then
			return true
		end
	end
	return false
end

local function serializeArg(a, depth)
	depth = depth or 0
	if depth > 3 then
		return "..."
	end
	local t = typeof(a)
	if t == "Instance" then
		return string.format("%s(%s)", a.ClassName, fullPath(a))
	elseif t == "table" then
		local ok, encoded = pcall(function()
			return HttpService:JSONEncode(a)
		end)
		if ok then
			return encoded
		end
		local bits = {}
		local n = 0
		for k, v in pairs(a) do
			n += 1
			if n > 12 then
				bits[#bits + 1] = "..."
				break
			end
			bits[#bits + 1] = tostring(k) .. "=" .. serializeArg(v, depth + 1)
		end
		return "{" .. table.concat(bits, ", ") .. "}"
	elseif t == "string" then
		if #a > 120 then
			return string.format("%q…", a:sub(1, 120))
		end
		return string.format("%q", a)
	elseif t == "Vector3" or t == "CFrame" or t == "Color3" then
		return tostring(a)
	else
		return tostring(a)
	end
end

local function serializeArgs(...)
	local n = select("#", ...)
	if n == 0 then
		return "(no args)"
	end
	local bits = {}
	for i = 1, n do
		bits[i] = "[" .. i .. "]=" .. serializeArg(select(i, ...))
	end
	return table.concat(bits, " | ")
end

local function argsMentionSearch(...)
	local n = select("#", ...)
	for i = 1, n do
		local a = select(i, ...)
		if typeof(a) == "Instance" then
			if CS:HasTag(a, "CW_Search") then
				return true
			end
			if a:IsA("ProximityPrompt") and isSearchPrompt(a) then
				return true
			end
			local p = string.lower(fullPath(a))
			if string.find(p, "search", 1, true) then
				return true
			end
		elseif typeof(a) == "string" then
			local s = string.lower(a)
			if string.find(s, "search", 1, true) or string.find(s, "cw_search", 1, true) then
				return true
			end
		end
	end
	return false
end

local function shouldLogRemote(remote, ...)
	if not running then
		return false
	end
	if inWindow() then
		return true
	end
	local path = fullPath(remote)
	local name = remote.Name
	if interestingName(path) or interestingName(name) then
		return true
	end
	if argsMentionSearch(...) then
		return true
	end
	-- fuori finestra: ignora noise noti
	if KNOWN_NOISE[name] then
		return false
	end
	-- remoto sconosciuto fuori finestra: logga comunque (possibile candidato)
	return true
end

local function logRemote(kind, remote, ...)
	if not shouldLogRemote(remote, ...) then
		return
	end
	local path = fullPath(remote)
	local mark = inWindow() and "HOT" or (KNOWN_NOISE[remote.Name] and "noise" or "remote")
	local win = inWindow() and (" window=" .. lastSearchCtx) or ""
	push(
		mark,
		string.format(
			"%s %s  class=%s  path=%s%s\n      args: %s",
			kind,
			remote.Name,
			remote.ClassName,
			path,
			win,
			serializeArgs(...)
		)
	)
end

-- ── Hooks ───────────────────────────────────────────────────────────────────
local function wrapRemote(remote)
	if hooks[remote] then
		return
	end
	if not (remote:IsA("RemoteEvent") or remote:IsA("RemoteFunction") or remote:IsA("UnreliableRemoteEvent")) then
		return
	end
	hooks[remote] = true

	if remote:IsA("RemoteEvent") or remote:IsA("UnreliableRemoteEvent") then
		local old = remote.FireServer
		remote.FireServer = newcclosure(function(self, ...)
			if self == remote and running and not checkcaller() then
				logRemote("FireServer", remote, ...)
			end
			return old(self, ...)
		end)
	elseif remote:IsA("RemoteFunction") then
		local old = remote.InvokeServer
		remote.InvokeServer = newcclosure(function(self, ...)
			if self == remote and running and not checkcaller() then
				logRemote("InvokeServer", remote, ...)
			end
			return old(self, ...)
		end)
	end
end

local function scanRemotes(root)
	for _, d in ipairs(root:GetDescendants()) do
		pcall(wrapRemote, d)
	end
end

local function installNamecallHook()
	if not hookmetamethod or not getnamecallmethod then
		push("INFO", "hookmetamethod assente — uso solo wrap FireServer/InvokeServer")
		return
	end
	if origNamecall then
		return
	end
	origNamecall = hookmetamethod(
		game,
		"__namecall",
		newcclosure(function(self, ...)
			local method = getnamecallmethod()
			if running and not checkcaller() then
				local m = string.lower(tostring(method))
				if
					(m == "fireserver" or m == "invokeserver")
					and typeof(self) == "Instance"
					and (self:IsA("RemoteEvent") or self:IsA("RemoteFunction") or self:IsA("UnreliableRemoteEvent"))
				then
					logRemote(method, self, ...)
				end
			end
			return origNamecall(self, ...)
		end)
	)
	push("INFO", "hook __namecall attivo (FireServer / InvokeServer)")
end

local function trackSearchable(obj)
	if not obj then
		return
	end
	local c = obj:GetAttributeChangedSignal("Searched"):Connect(function()
		if not running then
			return
		end
		local v = obj:GetAttribute("Searched")
		push("ATTR", string.format("CW_Search.Searched=%s  path=%s", tostring(v), fullPath(obj)))
		if v then
			openWindow("Searched=" .. fullPath(obj))
		end
	end)
	table.insert(conns, c)
end

local function start()
	if running then
		return
	end
	running = true
	status.Text = "Running — Search un oggetto (Hold E)"
	status.TextColor3 = Color3.fromRGB(90, 220, 120)
	push("INFO", "=== START ===")
	push(
		"INFO",
		"Decompile: nessun Remote 'Search' in RS. Candidati noti noise: "
			.. table.concat({
				"BoatMessage",
				"BoatEscape",
				"Crouch",
				"MonsterCatch",
				"MonsterAlert",
				"PassOffer",
				"Goggles",
				"PlayAgain",
				"Jumpscare",
				"BecomeMouse",
				"Revive",
				"AdminAction",
			}, ", ")
	)
	push("INFO", "Correlazione: ogni remote entro " .. WINDOW_SEC .. "s da PromptTriggered/Searched = HOT")

	installNamecallHook()
	scanRemotes(RS)
	scanRemotes(game:GetService("Workspace"))
	pcall(function()
		scanRemotes(LP:WaitForChild("PlayerGui"))
	end)
	pcall(function()
		local bp = LP:FindFirstChild("Backpack")
		if bp then
			scanRemotes(bp)
		end
	end)

	table.insert(
		conns,
		RS.DescendantAdded:Connect(function(d)
			pcall(wrapRemote, d)
		end)
	)

	table.insert(
		conns,
		PPS.PromptTriggered:Connect(function(prompt, player)
			if not running then
				return
			end
			if player and player ~= LP then
				return
			end
			if not isSearchPrompt(prompt) then
				return
			end
			local model = searchModelFromPrompt(prompt)
			local ctx = string.format(
				"PromptTriggered Action=%q hold=%.2f path=%s model=%s",
				tostring(prompt.ActionText),
				prompt.HoldDuration,
				fullPath(prompt),
				model and fullPath(model) or "?"
			)
			push("SEARCH", ctx)
			openWindow(ctx)
		end)
	)

	table.insert(
		conns,
		PPS.PromptButtonHoldBegan:Connect(function(prompt, player)
			if not running then
				return
			end
			if player and player ~= LP then
				return
			end
			if not isSearchPrompt(prompt) then
				return
			end
			push("HOLD", "begin " .. fullPath(prompt))
		end)
	)

	for _, obj in ipairs(CS:GetTagged("CW_Search")) do
		trackSearchable(obj)
	end
	table.insert(conns, CS:GetInstanceAddedSignal("CW_Search"):Connect(trackSearchable))

	for _, attr in ipairs({ "Searches", "Keys", "KeysFound" }) do
		table.insert(
			conns,
			LP:GetAttributeChangedSignal(attr):Connect(function()
				if not running then
					return
				end
				push("PLR", attr .. "=" .. tostring(LP:GetAttribute(attr)))
				if attr == "Searches" or attr == "Keys" or attr == "KeysFound" then
					openWindow("Player." .. attr)
				end
			end)
		)
	end

	-- inventory remotes (flashlight Toggle etc.)
	local function watchChar(char)
		if not char then
			return
		end
		scanRemotes(char)
		table.insert(
			conns,
			char.DescendantAdded:Connect(function(d)
				pcall(wrapRemote, d)
			end)
		)
	end
	watchChar(LP.Character)
	table.insert(conns, LP.CharacterAdded:Connect(watchChar))

	push("INFO", "hooks pronti — esegui Search")
end

local function stop()
	if not running then
		return
	end
	running = false
	windowUntil = 0
	status.Text = "Stopped"
	status.TextColor3 = Color3.fromRGB(220, 160, 90)
	for _, c in ipairs(conns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	table.clear(conns)
	push("INFO", "=== STOP ===")
end

local function copyLog()
	local text = table.concat(lines, "\n")
	if text == "" then
		status.Text = "Log vuoto"
		return
	end
	local ok = false
	if setclipboard then
		ok = pcall(setclipboard, text)
	end
	if not ok then
		ok = pcall(function()
			if typeof(writefile) == "function" then
				writefile("SearchRemoteLog.txt", text)
			else
				error("no clipboard")
			end
		end)
		status.Text = ok and "Salvato SearchRemoteLog.txt" or "Copia fallita (no clipboard)"
	else
		status.Text = "Log copiato negli appunti"
	end
	status.TextColor3 = Color3.fromRGB(140, 180, 255)
end

btnStart.MouseButton1Click:Connect(start)
btnStop.MouseButton1Click:Connect(stop)
btnCopy.MouseButton1Click:Connect(copyLog)

-- Alt = sblocca mouse (stesso trick di Xeno: Modal + BindToRenderStep Camera+2)
local MB_Default = Enum.MouseBehavior.Default
local MB_Lock = Enum.MouseBehavior.LockCenter
local KC_LAlt = Enum.KeyCode.LeftAlt
local KC_RAlt = Enum.KeyCode.RightAlt
local MOUSE_STEP = "SearchLoggerMouseFree"
local mouseFree = false
local mouseBound = false

local function mouseFreeStep()
	UIS.MouseBehavior = MB_Default
	UIS.MouseIconEnabled = true
end

local function setMouse(free)
	mouseFree = free
	modal.Visible = free
	modal.Modal = free
	modal.Active = free
	if free then
		UIS.MouseIconEnabled = true
		UIS.MouseBehavior = MB_Default
		if not mouseBound then
			RunService:BindToRenderStep(MOUSE_STEP, Enum.RenderPriority.Camera.Value + 2, mouseFreeStep)
			mouseBound = true
		end
		status.Text = running and "Running — mouse libero (Alt per richiudere)" or "Mouse libero — clicca Start/Stop"
		status.TextColor3 = Color3.fromRGB(140, 200, 255)
	else
		if mouseBound then
			pcall(function()
				RunService:UnbindFromRenderStep(MOUSE_STEP)
			end)
			mouseBound = false
		end
		UIS.MouseIconEnabled = false
		UIS.MouseBehavior = MB_Lock
		if running then
			status.Text = "Running — Search un oggetto (Hold E)"
			status.TextColor3 = Color3.fromRGB(90, 220, 120)
		else
			status.Text = "Idle — Alt = mouse libero, poi Start"
			status.TextColor3 = Color3.fromRGB(160, 160, 170)
		end
	end
end

UIS.InputBegan:Connect(function(input, gp)
	if input.KeyCode == KC_LAlt or input.KeyCode == KC_RAlt then
		setMouse(not mouseFree)
	end
end)

-- drag (solo con mouse libero)
do
	local dragging = false
	local dragStart, startPos
	title.InputBegan:Connect(function(input)
		if not mouseFree then
			return
		end
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then
					dragging = false
				end
			end)
		end
	end)
	UIS.InputChanged:Connect(function(input)
		if not dragging then
			return
		end
		if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
			local d = input.Position - dragStart
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end)
end

push("INFO", "Alt = sblocca/blocca mouse. Poi Start → Search → leggi [HOT].")
push("INFO", "Se Search usa solo ProximityPrompt nativo, non comparirà FireServer (atteso dal decompile).")
