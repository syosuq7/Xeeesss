-- Luau, client-side (executor).
-- UI: WindUI (https://github.com/Footagesus/WindUI)
-- tabs: Места / Предметы / Кулдаун / Настройки.
-- modes: run (WalkSpeed+MoveTo) / tp (PivotTo) / dash (CFrame-шаг под скорость).
-- v11: поиск флага кулдауна diff-снимками (до/после ограбления), заморозка на исходное значение.
-- touch: кнопка открытия окна от WindUI (EditOpenButton), красный СТОП пока идёт движение.
-- pc: RightShift = show/hide, F6 / WASD / arrows cancel a run.

local kToggleKey      = Enum.KeyCode.RightShift
local kStopKey        = Enum.KeyCode.F6
local kSpeedMin       = 16
local kSpeedMax       = 300
local kDashMin        = 10
local kDashMax        = 300
local kStepDt         = 0.1
local kStuckSec       = 0.8
local kNoProgressSec  = 8
local kMaxStuck       = 3
local kRunTimeout     = 60
local kPauseMin       = 3
local kPauseMax       = 9
local kLiftStuds      = 4
local kMinTextLen     = 1
local kMaxLineLen     = 60
local kMaxRows        = 40
local kSkipHidden     = false
local kAlsoSurfaceGui = false
local kScanPlayerGui  = true
local kAutoRescan     = false   -- каждый рескан дёргал Dropdown:Refresh; скан теперь по кнопке
local kRescanDelay    = 5
local kSweepCache     = 3       -- сек: повторный «Скан» в этом окне берёт готовый проход
local kSliceSec       = 0.003   -- бюджет скана на кадр, дальше yield (не вешает игру)
local kStartDelay     = 2       -- первый скан через N сек после загрузки окна
local kSaveFile       = "place_tp_cfg.json"
local kPlaceArriveMax = 3
local kSnapNoiseSec   = 1.5
local kSnapBudget     = 30000
local kWindUIUrl      = "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"
local kManualKeys     = {
	[Enum.KeyCode.W] = true, [Enum.KeyCode.A] = true, [Enum.KeyCode.S] = true, [Enum.KeyCode.D] = true,
	[Enum.KeyCode.Up] = true, [Enum.KeyCode.Down] = true, [Enum.KeyCode.Left] = true, [Enum.KeyCode.Right] = true,
}

local kRobKeywords = { "ограб", "rob", "heist", "steal", "краж", "взлом", "hack", "vault", "сейф", "atm", "банк", "bank", "loot" }
local kCdStrong    = { "cooldown", "cool_down", "debounce", "кулдаун", "откат", "перезаряд", "oncd", "incd", "lastrob", "last_rob", "nextrob", "next_rob", "robbedat" }
local kCdWeak      = { "cd", "delay", "timer", "reload", "wait", "last", "next" }

local cfg = {
	mode           = "run",
	runSpeed       = 80,
	dashSpeed      = 30,
	arriveDist     = 6,
	pauses         = true,
	pauseSec       = 2,
	autoHide       = true,
	interact       = false,
	onlyEnabled    = true,
	-- кулдаун: мастер выключен по умолчанию — скрипт не трогает промпты
	noCooldown     = false,
	instantPrompts = true,
	unlockPrompts  = true,
	freezeValues   = true,
	allPrompts     = false,
	forceRemote    = false,
	logRemotes     = false,
}
local defaults = {}
for k, v in pairs(cfg) do defaults[k] = v end

local Players            = game:GetService("Players")
local UIS                = game:GetService("UserInputService")
local RunService         = game:GetService("RunService")
local PathfindingService = game:GetService("PathfindingService")
local HttpService        = game:GetService("HttpService")
local ReplicatedStorage  = game:GetService("ReplicatedStorage")
local lp                 = Players.LocalPlayer
local rng                = Random.new()
local conns              = {}

-- повторный запуск: убираем прошлый экземпляр
do
	local genv = getgenv and getgenv() or _G
	if genv.__PlaceTP_Cleanup then pcall(genv.__PlaceTP_Cleanup) end
end

local function lowerU(s)
	s = s:lower()
	if not s:find("[\128-\255]") then return s end -- ASCII: без дорогого gsub+pcall на каждый символ
	return (s:gsub(utf8.charpattern, function(ch)
		local ok, cp = pcall(utf8.codepoint, ch)
		if not ok then return ch end
		if cp >= 0x410 and cp <= 0x42F then return utf8.char(cp + 32) end
		if cp >= 0x400 and cp <= 0x40F then return utf8.char(cp + 80) end
		return ch
	end))
end

-- time-slicer: длинные циклы отдают кадр каждые kSliceSec
local function newSlicer()
	local t = os.clock()
	return function()
		if os.clock() - t > kSliceSec then
			RunService.Heartbeat:Wait()
			t = os.clock()
		end
	end
end

-- GetDescendants — одна атомарная операция (на огромной карте = фриз). это — обход пачками с yield
local function descendants(root, slice)
	local out, n, stack, top = {}, 0, { root }, 1
	while top > 0 do
		local inst = stack[top]
		stack[top] = nil
		top -= 1
		for _, c in ipairs(inst:GetChildren()) do
			n += 1; out[n] = c
			top += 1; stack[top] = c
		end
		slice()
	end
	return out
end

local function loadCfg()
	local ok, data = pcall(function() return HttpService:JSONDecode(readfile(kSaveFile)) end)
	if ok and type(data) == "table" then
		for k, v in pairs(data) do
			if cfg[k] ~= nil and type(v) == type(cfg[k]) then cfg[k] = v end
		end
	end
	if cfg.mode ~= "run" and cfg.mode ~= "tp" and cfg.mode ~= "dash" then cfg.mode = "run" end
	cfg.runSpeed  = math.clamp(cfg.runSpeed,  kSpeedMin, kSpeedMax)
	cfg.dashSpeed = math.clamp(cfg.dashSpeed, kDashMin,  kDashMax)
end

local function saveCfg()
	pcall(function() writefile(kSaveFile, HttpService:JSONEncode(cfg)) end)
end

loadCfg()

local function new(cls, props, parent)
	local o = Instance.new(cls)
	for k, v in pairs(props) do o[k] = v end
	o.Parent = parent
	return o
end

local function guiParent()
	local ok, h = pcall(function() return gethui and gethui() or game:GetService("CoreGui") end)
	if ok and h then return h end
	return lp:WaitForChild("PlayerGui")
end

-- ---------- WindUI ----------
local okUI, WindUI = pcall(function() return loadstring(game:HttpGet(kWindUIUrl))() end)
if not okUI or type(WindUI) ~= "table" then
	warn("[place_tp] WindUI не загрузился: " .. tostring(WindUI))
	return
end

local function notify(title, content)
	pcall(function() WindUI:Notify({ Title = title, Content = content, Duration = 5 }) end)
end

-- ---------- scan: places ----------
local function isGui(d)
	return d:IsA("BillboardGui") or (kAlsoSurfaceGui and d:IsA("SurfaceGui"))
end

local function clean(s)
	s = s:gsub("<[^>]+>", "")
	s = s:gsub("%s+", " ")
	return s:match("^%s*(.-)%s*$")
end

local function posOf(i)
	if not i then return nil end
	if i:IsA("BasePart") then return i.Position end
	if i:IsA("Attachment") then return i.WorldPosition end
	if i:IsA("Model") then return i:GetPivot().Position end
end

local function anchorOf(g)
	local a = g.Adornee
	if a and posOf(a) then return a end
	a = g.Parent
	while a and a ~= workspace do
		if posOf(a) then return a end
		a = a.Parent
	end
end

local function collectLines(g, lines)
	local offY = math.floor((g.StudsOffset.Y + g.ExtentsOffset.Y + g.StudsOffsetWorldSpace.Y) * 100 + 0.5)
	for _, t in ipairs(g:GetDescendants()) do
		if t:IsA("TextLabel") or t:IsA("TextButton") or t:IsA("TextBox") then
			local skip = kSkipHidden and (not t.Visible or t.TextTransparency >= 1)
			if not skip then
				local raw = t.Text:gsub("<br%s*/?>", "\n")
				for line in (raw .. "\n"):gmatch("(.-)\n") do
					line = clean(line)
					local len = utf8.len(line) or #line
					if len >= kMinTextLen and len <= kMaxLineLen then
						table.insert(lines, { text = line, offY = offY, absY = t.AbsolutePosition.Y, idx = #lines + 1 })
					end
				end
			end
		end
	end
end

local spots = {}

-- ОДИН проход по карте вместо трёх: сразу собирает BillboardGui и ProximityPrompt.
-- без больших массивов (GetDescendants/descendants), сравнение по ClassName, yield каждые kSliceSec.
local bbList, ppList = {}, {}
local sweeping, sweepAt = false, -1e9

local function sweep(force)
	if sweeping then
		while sweeping do RunService.Heartbeat:Wait() end
		return
	end
	if not force and os.clock() - sweepAt < kSweepCache then return end
	sweeping = true
	local t0 = os.clock()
	local slice = newSlicer()
	local bbs, pps = {}, {}
	local stack, top = { workspace }, 1
	local pg = lp:FindFirstChildOfClass("PlayerGui")
	if kScanPlayerGui and pg then top = 2; stack[2] = pg end
	local ok, err = pcall(function()
		while top > 0 do
			local inst = stack[top]
			stack[top] = nil
			top -= 1
			local kids = inst:GetChildren()
			for i = 1, #kids do
				local c = kids[i]
				local cn = c.ClassName
				if cn == "ProximityPrompt" then
					pps[#pps + 1] = c
				elseif cn == "BillboardGui" or (kAlsoSurfaceGui and cn == "SurfaceGui") then
					bbs[#bbs + 1] = c
				end
				if cn ~= "Terrain" and cn ~= "Camera" then
					top += 1
					stack[top] = c
				end
			end
			slice()
		end
	end)
	sweeping = false
	if not ok then warn("[place_tp] sweep: " .. tostring(err)); return end
	bbList, ppList, sweepAt = bbs, pps, os.clock()
	print(("[place_tp] sweep: billboard %d, prompt %d, %.1fs"):format(#bbs, #pps, os.clock() - t0))
end

local scanning = false
local function scanImpl()
	sweep()
	local slice = newSlicer()
	local groups, order = {}, {}
	local roots = { bbList }

	for _, root in ipairs(roots) do
		for _, g in ipairs(root) do
			slice()
			if g.Parent and isGui(g) then
				local m = g:FindFirstAncestorOfClass("Model")
				if not (m and Players:GetPlayerFromCharacter(m)) then
					local anchor = anchorOf(g)
					if anchor then
						local grp = groups[anchor]
						if not grp then
							grp = { anchor = anchor, lines = {} }
							groups[anchor] = grp
							table.insert(order, grp)
						end
						collectLines(g, grp.lines)
					end
				end
			end
		end
	end

	local out, seen = {}, {}
	for _, grp in ipairs(order) do
		slice()
		local L = grp.lines
		if #L > 0 then
			table.sort(L, function(a, b)
				if a.offY ~= b.offY then return a.offY > b.offY end
				if a.absY ~= b.absY then return a.absY < b.absY end
				return a.idx < b.idx
			end)
			local texts, dup = {}, {}
			for _, l in ipairs(L) do
				if not dup[l.text] then dup[l.text] = true; table.insert(texts, l.text) end
			end
			local pos = posOf(grp.anchor)
			local all = table.concat(texts, " ")
			local key = ("%s:%d:%d:%d"):format(all, pos.X, pos.Y, pos.Z)
			if not seen[key] then
				seen[key] = true
				table.insert(out, {
					name = texts[1],
					sub = table.concat(texts, "  ·  ", 2),
					find = lowerU(all),
					pos = pos,
					dist = 0,
				})
			end
		end
	end
	table.sort(out, function(a, b)
		if a.name ~= b.name then return a.name < b.name end
		if a.sub ~= b.sub then return a.sub < b.sub end
		return a.pos.Y < b.pos.Y
	end)
	spots = out
end

local function scan()
	if scanning then return end
	scanning = true
	local t = os.clock()
	print("[place_tp] scan places: start")
	local ok, err = pcall(scanImpl)
	scanning = false
	if not ok then warn("[place_tp] scan: " .. tostring(err)) end
	print(("[place_tp] scan places: %d, %.2fs"):format(#spots, os.clock() - t))
end

-- ---------- scan: items ----------
local items = {}

local scanningItems = false
local function scanItemsImpl()
	sweep()
	local slice = newSlicer()
	local out = {}
	for _, p in ipairs(ppList) do
		slice()
		if p.Parent and (p.Enabled or not cfg.onlyEnabled) then
			local m = p:FindFirstAncestorOfClass("Model")
			if not (m and Players:GetPlayerFromCharacter(m)) then
				local par = p.Parent
				local pos
				local a = par
				while a and a ~= workspace do
					pos = posOf(a)
					if pos then break end
					a = a.Parent
				end
				if pos then
					local obj, act = clean(p.ObjectText), clean(p.ActionText)
					local pname = par and par.Name or "?"
					local name = obj ~= "" and obj or pname
					local sub = act
					if name ~= pname then sub = (sub ~= "" and (sub .. "  ·  ") or "") .. pname end
					table.insert(out, {
						name = name,
						sub = sub,
						find = lowerU(name .. " " .. sub),
						pos = pos,
						dist = 0,
						prompt = p,
					})
				end
			end
		end
	end
	table.sort(out, function(a, b)
		if a.name ~= b.name then return a.name < b.name end
		if a.sub ~= b.sub then return a.sub < b.sub end
		if a.pos.Y ~= b.pos.Y then return a.pos.Y < b.pos.Y end
		return a.pos.X < b.pos.X
	end)
	items = out
end

local function scanItems()
	if scanningItems then return end
	scanningItems = true
	local t = os.clock()
	print("[place_tp] scan items: start")
	local ok, err = pcall(scanItemsImpl)
	scanningItems = false
	if not ok then warn("[place_tp] scanItems: " .. tostring(err)) end
	print(("[place_tp] scan items: %d, %.2fs"):format(#items, os.clock() - t))
end

-- ---------- движения ----------
local function moveTowards(hrp, goal, speed, arriveDist, timeout)
	local t0 = os.clock()
	hrp.AssemblyLinearVelocity = Vector3.zero
	while (hrp.Position - goal).Magnitude > arriveDist and os.clock() - t0 < timeout do
		local delta = goal - hrp.Position
		local dist  = delta.Magnitude
		if dist < 0.5 then break end
		local step = math.min(speed * kStepDt, dist)
		hrp.CFrame = CFrame.new(hrp.Position + delta.Unit * step)
		task.wait(kStepDt)
	end
	hrp.AssemblyLinearVelocity = Vector3.zero
end

local function tp(pos)
	local char = lp.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not hrp then return end
	pcall(function() lp:RequestStreamAroundAsync(pos) end)
	hrp.AssemblyLinearVelocity = Vector3.zero
	char:PivotTo(CFrame.new(pos + Vector3.new(0, kLiftStuds, 0)))
end

-- ---------- общий run-двигатель ----------
local runId     = 0
local active    = false
local baseSpeed = 16
local onRunState = function(_on) end

local function halt(h)
	if not h then return end
	pcall(function()
		h:Move(Vector3.zero)
		if h.RootPart then h:MoveTo(h.RootPart.Position) end
	end)
end

local function restore()
	if not active then return end
	active = false
	onRunState(false)
	local h = lp.Character and lp.Character:FindFirstChildOfClass("Humanoid")
	if h then
		h.WalkSpeed = baseSpeed
		halt(h)
	end
end

local function stopRun() runId += 1; restore() end

local function flat(a, b) return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude end

local function tryPath(from, to, radii)
	for _, r in ipairs(radii) do
		local p = PathfindingService:CreatePath({ AgentRadius = r, AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 4 })
		local ok = pcall(function() p:ComputeAsync(from, to) end)
		if ok and p.Status == Enum.PathStatus.Success then return p end
	end
end

local function ringSearch(from, goal, rp)
	for _, rad in ipairs({ 8, 16, 28, 40 }) do
		for k = 0, 7 do
			local a = k * math.pi / 4
			local c = goal + Vector3.new(math.cos(a) * rad, 0, math.sin(a) * rad)
			local h = workspace:Raycast(c + Vector3.new(0, 60, 0), Vector3.new(0, -200, 0), rp)
			if h then
				local p = tryPath(from, h.Position, { 2 })
				if p then return p, h.Position end
			end
		end
	end
end

local function runTo(pos, arriveDist, useDash, isPlace)
	runId += 1
	local my = runId
	local char = lp.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not (hum and hrp) then return false end
	local arriveD = arriveDist or cfg.arriveDist
	local speed = useDash and cfg.dashSpeed or cfg.runSpeed

	active = true
	onRunState(true)
	local hb
	if not useDash then
		hb = RunService.Heartbeat:Connect(function()
			if runId == my and hum.Parent then hum.WalkSpeed = cfg.runSpeed end
		end)
	end
	local function alive() return runId == my and hum.Parent ~= nil and hum.Health > 0 end

	pcall(function() lp:RequestStreamAroundAsync(pos) end)
	local rp = RaycastParams.new()
	rp.FilterDescendantsInstances = { char }
	local hit = workspace:Raycast(pos, Vector3.new(0, -500, 0), rp)
	local goal = hit and hit.Position or pos
	local pgoal = goal

	local function arrived()
		local d
		if isPlace then
			d = (hrp.Position - goal).Magnitude
		else
			d = flat(hrp.Position, goal)
		end
		if d <= arriveD then return true end
		if pgoal ~= goal then
			local d2 = isPlace and (hrp.Position - pgoal).Magnitude or flat(hrp.Position, pgoal)
			return d2 <= arriveD
		end
		return false
	end

	local nextPause = os.clock() + rng:NextNumber(kPauseMin, kPauseMax)
	local function maybePause()
		if not cfg.pauses or os.clock() < nextPause or flat(hrp.Position, goal) < 15 then return 0 end
		if useDash then
			local t = os.clock()
			while alive() and os.clock() - t < cfg.pauseSec do task.wait(0.1) end
			nextPause = os.clock() + rng:NextNumber(kPauseMin, kPauseMax)
			return os.clock() - t
		end
		hum:MoveTo(hrp.Position)
		local t = os.clock()
		while alive() and os.clock() - t < cfg.pauseSec do RunService.Heartbeat:Wait() end
		nextPause = os.clock() + rng:NextNumber(kPauseMin, kPauseMax)
		return os.clock() - t
	end

	local lastTgt = pgoal
	local bestD, bestT, stuckN, gaveUp = flat(hrp.Position, pgoal), os.clock(), 0, false
	local function progress()
		if lastTgt ~= pgoal then lastTgt, bestD, bestT = pgoal, flat(hrp.Position, pgoal), os.clock() end
		local d = flat(hrp.Position, pgoal)
		if d < bestD - 1 then bestD, bestT, stuckN = d, os.clock(), 0 end
		return os.clock() - bestT < kNoProgressSec
	end

	local function unstick(wp)
		local back = Vector3.new(hrp.Position.X - wp.Position.X, 0, hrp.Position.Z - wp.Position.Z)
		if back.Magnitude < 0.1 then back = -hrp.CFrame.LookVector end
		if useDash then
			moveTowards(hrp, hrp.Position + back.Unit * 8, speed, 1, 1)
		else
			hum:MoveTo(hrp.Position + back.Unit * 8)
		end
		hum.Jump = true
		if useDash then task.wait(0.2) else
			local t = os.clock()
			while alive() and os.clock() - t < 0.4 do RunService.Heartbeat:Wait() end
		end
		bestT += 0.4
	end

	local t0 = os.clock()
	while alive() and not gaveUp and not arrived() and os.clock() - t0 < kRunTimeout do
		local path = tryPath(hrp.Position, pgoal, { 3, 2, 1 })
		if not path then
			local p2, g2 = ringSearch(hrp.Position, goal, rp)
			if p2 then path, pgoal = p2, g2 end
		end

		local wps, blocked, bc = nil, false, nil
		if path then
			wps = path:GetWaypoints()
			bc = path.Blocked:Connect(function() blocked = true end)
		else
			pgoal = goal
			wps = { { Position = goal, Action = Enum.PathWaypointAction.Walk } }
		end

		for _, wp in ipairs(wps) do
			if not alive() or arrived() or blocked then break end
			if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
			local bestWp, bestWpT, stuck = flat(hrp.Position, wp.Position), os.clock(), false
			while alive() and flat(hrp.Position, wp.Position) > 3 and not arrived() and not blocked do
				local paused = maybePause()
				if paused > 0 then
					if not alive() then break end
					bestWpT += paused
					bestT += paused
					t0 += paused
				end
				if not progress() then gaveUp = true; break end
				if useDash then
					local delta = wp.Position - hrp.Position
					local step = math.min(speed * kStepDt, delta.Magnitude)
					hrp.CFrame = CFrame.new(hrp.Position + delta.Unit * step)
					task.wait(kStepDt)
				else
					hum:MoveTo(wp.Position)
					RunService.Heartbeat:Wait()
				end
				local d = flat(hrp.Position, wp.Position)
				if d < bestWp - 0.8 then
					bestWp, bestWpT = d, os.clock()
				elseif os.clock() - bestWpT > kStuckSec then
					hum.Jump = true
					if os.clock() - bestWpT > kStuckSec * 2 then
						stuck = true
						stuckN += 1
						if stuckN >= kMaxStuck then gaveUp = true end
						break
					end
				end
			end
			if stuck and alive() and not gaveUp then unstick(wp) end
			if stuck or gaveUp or blocked then break end
		end
		if bc then bc:Disconnect() end
	end
	if hb then hb:Disconnect() end
	local success = alive() and arrived()
	if runId == my then restore() end
	return success
end

local function goTo(entry)
	local prompt = entry.prompt
	local arrive
	local isPlace = not prompt
	if prompt then
		arrive = math.max(2, math.min(cfg.arriveDist, prompt.MaxActivationDistance * 0.7))
	else
		arrive = math.min(cfg.arriveDist, kPlaceArriveMax)
	end
	local ok
	if cfg.mode == "tp" then
		stopRun(); tp(entry.pos); ok = true; task.wait(0.25)
	elseif cfg.mode == "dash" then
		ok = runTo(entry.pos, arrive, true, isPlace)
	else
		ok = runTo(entry.pos, arrive, false, isPlace)
	end
	if ok and prompt and cfg.interact and prompt.Parent and fireproximityprompt then
		pcall(fireproximityprompt, prompt)
	end
end

-- ---------- СТОП-кнопка (отдельный мини-гуй, WindUI такого не умеет) ----------
local parent = guiParent()
local prev = parent:FindFirstChild("PlaceTP_Stop")
if prev then prev:Destroy() end

local sg = new("ScreenGui", { Name = "PlaceTP_Stop", ResetOnSpawn = false, IgnoreGuiInset = true,
	DisplayOrder = 1000, ZIndexBehavior = Enum.ZIndexBehavior.Sibling }, parent)

local stopFloat = new("TextButton", { Size = UDim2.fromOffset(160, 52), AnchorPoint = Vector2.new(0.5, 0),
	Position = UDim2.new(0.5, 0, 0, 56), BackgroundColor3 = Color3.fromRGB(220, 60, 60), BorderSizePixel = 0,
	Text = "СТОП", TextColor3 = Color3.new(1, 1, 1), Font = Enum.Font.GothamBold, TextSize = 20,
	Visible = false, ZIndex = 10 }, sg)
new("UICorner", { CornerRadius = UDim.new(0, 12) }, stopFloat)
stopFloat.Activated:Connect(function() stopRun() end)
onRunState = function(on) stopFloat.Visible = on end

-- ---------- cooldown engine (изолированный) ----------
local cdList, cdState, cdPrompts = {}, {}, {}
local mutationLog = {}
local hooksOn = false
local savedNamecall = nil

local function mlog(kind, target, detail)
	table.insert(mutationLog, { t = os.clock(), kind = kind, target = target, detail = detail })
	if #mutationLog > 500 then table.remove(mutationLog, 1) end
	if cfg.logRemotes then
		print(("[mut] %s | %s | %s"):format(kind, target, detail))
	end
end

local function isRobPrompt(p)
	if cfg.allPrompts then return true end
	local hay = lowerU(p.ActionText .. " " .. p.ObjectText .. " " .. p.Name)
	local a = p.Parent
	for _ = 1, 3 do
		if not a or a == workspace then break end
		hay = hay .. " " .. lowerU(a.Name)
		a = a.Parent
	end
	for _, k in ipairs(kRobKeywords) do
		if hay:find(k, 1, true) then return true end
	end
	return false
end

local function rebuildPrompts()
	sweep()
	local slice, out = newSlicer(), {}
	for _, p in ipairs(ppList) do
		slice()
		if p.Parent and isRobPrompt(p) then table.insert(out, p) end
	end
	cdPrompts = out
end

local function nameScore(n)
	n = lowerU(n)
	for _, k in ipairs(kCdStrong) do
		if n:find(k, 1, true) then return 2 end
	end
	for _, k in ipairs(kCdWeak) do
		if n:find(k, 1, true) then return 1 end
	end
	return 0
end

local function cdOn(e)
	local v = cdState[e.key]
	if v == nil then return e.score >= 2 end
	return v
end

local function frozenValue(name, cur)
	if type(cur) == "number" then return 0 end
	local n = lowerU(name)
	if n:find("can", 1, true) or n:find("ready", 1, true) or n:find("avail", 1, true) or n:find("allow", 1, true) then
		return true
	end
	return false
end

-- v11: если у записи есть want (значение до ограбления из diff) — морозим на него.
local function applyFreeze(e)
	pcall(function()
		if e.kind == "attr" then
			local cur = e.inst:GetAttribute(e.name)
			if cur ~= nil then
				local want = e.want
				if want == nil then want = frozenValue(e.name, cur) end
				if cur ~= want then
					e.inst:SetAttribute(e.name, want)
					mlog("attr", e.inst:GetFullName(), ("%s=%s (was %s)"):format(e.name, tostring(want), tostring(cur)))
				end
			end
		else
			local cur = e.inst.Value
			local want = e.want
			if want == nil then want = frozenValue(e.name, cur) end
			if cur ~= want then
				e.inst.Value = want
				mlog("val", e.inst:GetFullName(), ("%s=%s (was %s)"):format(e.name, tostring(want), tostring(cur)))
			end
		end
	end)
end

local function curValue(e)
	local ok, v = pcall(function()
		if e.kind == "attr" then return e.inst:GetAttribute(e.name) end
		return e.inst.Value
	end)
	return ok and v or nil
end

local function scanCooldowns()
	rebuildPrompts()
	local out, seen, rootSeen = {}, {}, {}
	local budget = kSnapBudget
	local slice = newSlicer()

	local function addCand(inst, kind, name, value)
		if type(value) ~= "number" and type(value) ~= "boolean" then return end
		local sc = nameScore(name)
		if sc == 0 then return end
		local key = inst:GetFullName() .. "|" .. kind .. "|" .. name
		if seen[key] then return end
		seen[key] = true
		table.insert(out, { inst = inst, kind = kind, name = name, key = key, score = sc })
	end

	local function look(inst)
		budget -= 1
		if inst:IsDescendantOf(sg) then return end
		for n, v in pairs(inst:GetAttributes()) do addCand(inst, "attr", n, v) end
		if inst:IsA("ValueBase") then
			local ok, v = pcall(function() return inst.Value end)
			if ok then addCand(inst, "val", inst.Name, v) end
		end
	end

	local function walk(root)
		if not root or rootSeen[root] then return end
		rootSeen[root] = true
		look(root)
		for _, d in ipairs(descendants(root, slice)) do
			if budget <= 0 then return end
			slice()
			look(d)
		end
	end

	walk(lp)
	walk(lp.Character)
	walk(ReplicatedStorage)
	for _, p in ipairs(cdPrompts) do
		walk(p:FindFirstAncestorOfClass("Model"))
	end

	table.sort(out, function(a, b)
		if a.score ~= b.score then return a.score > b.score end
		return a.key < b.key
	end)

	-- сохраняем записи из diff (с want), они не находятся по имени
	local keep = {}
	for _, e in ipairs(cdList) do
		if e.want ~= nil and e.inst and e.inst.Parent then table.insert(keep, e) end
	end
	local have = {}
	for _, e in ipairs(keep) do have[e.key] = true end
	for _, e in ipairs(out) do
		if not have[e.key] then table.insert(keep, e) end
	end
	cdList = keep
end

-- ---------- v11: diff-снимки (поиск реального флага кулдауна) ----------
local snapBefore, snapNoise = nil, {}

local function snapshot()
	local snap, rootSeen = {}, {}
	local budget = kSnapBudget
	local slice = newSlicer()

	local function put(inst, kind, name, v)
		local t = type(v)
		if t ~= "number" and t ~= "boolean" and t ~= "string" then return end
		local key = inst:GetFullName() .. "|" .. kind .. "|" .. name
		snap[key] = { inst = inst, kind = kind, name = name, key = key, value = v }
	end

	local function look(inst)
		budget -= 1
		if inst:IsDescendantOf(sg) then return end
		for n, v in pairs(inst:GetAttributes()) do put(inst, "attr", n, v) end
		if inst:IsA("ValueBase") then
			local ok, v = pcall(function() return inst.Value end)
			if ok then put(inst, "val", inst.Name, v) end
		end
	end

	local function walk(root)
		if not root or rootSeen[root] then return end
		rootSeen[root] = true
		look(root)
		for _, d in ipairs(descendants(root, slice)) do
			if budget <= 0 then return end
			slice()
			look(d)
		end
	end

	walk(lp)
	walk(lp.Character)
	walk(ReplicatedStorage)
	for _, p in ipairs(cdPrompts) do
		walk(p:FindFirstAncestorOfClass("Model"))
	end
	return snap
end

local renderCd -- forward

local function snapStepBefore()
	rebuildPrompts()
	local a = snapshot()
	notify("Снимок ДО", ("снял %s, жду %.1f с для фильтра шума…"):format("значения", kSnapNoiseSec))
	task.wait(kSnapNoiseSec)
	local a2 = snapshot()
	snapNoise = {}
	local n = 0
	for k, v in pairs(a2) do
		local o = a[k]
		if o and o.value ~= v.value then snapNoise[k] = true; n += 1 end
	end
	snapBefore = a2
	print(("[snap] ДО: %d значений, шум отфильтрован: %d. Теперь ограбь вручную и жми «2. Снимок ПОСЛЕ»"):format(
		(function() local c = 0 for _ in pairs(a2) do c += 1 end return c end)(), n))
	notify("Снимок ДО готов", "теперь ограбь вручную, потом жми «2. Снимок ПОСЛЕ»")
end

local function snapStepAfter()
	if not snapBefore then
		notify("Нет снимка ДО", "сначала жми «1. Снимок ДО»")
		return
	end
	local b = snapshot()
	local diffs, created = {}, {}
	for k, v in pairs(b) do
		local o = snapBefore[k]
		if not o then
			table.insert(created, v)
		elseif o.value ~= v.value and not snapNoise[k] then
			v.want = o.value
			v.after = v.value
			v.score = 2
			table.insert(diffs, v)
		end
	end
	table.sort(diffs, function(x, y) return x.key < y.key end)

	print(("[snap] ПОСЛЕ: изменилось %d, новых %d"):format(#diffs, #created))
	for _, e in ipairs(diffs) do
		print(("[snap] CHANGED %s | %s %s: %s -> %s"):format(e.inst:GetFullName(), e.kind, e.name, tostring(e.want), tostring(e.after)))
	end
	for _, e in ipairs(created) do
		print(("[snap] NEW %s | %s %s = %s"):format(e.inst:GetFullName(), e.kind, e.name, tostring(e.value)))
	end

	if #diffs == 0 then
		notify("Diff пустой", "на клиенте ничего не поменялось — кд, скорее всего, на сервере. См. «Хук remotes»")
		return
	end

	-- вливаем в cdList (diff-записи вперёд), заменяя одноимённые
	local byKey = {}
	for _, e in ipairs(diffs) do byKey[e.key] = e end
	local merged = {}
	for _, e in ipairs(diffs) do
		table.insert(merged, e)
		cdState[e.key] = nameScore(e.name) > 0
	end
	for _, e in ipairs(cdList) do
		if not byKey[e.key] then table.insert(merged, e) end
	end
	cdList = merged
	renderCd()
	notify("Diff готов", ("изменилось %d. Отметь флаг кд в списке «Морозить», включи мастер"):format(#diffs))
end

local remoteLog = {}

local function hookRemotes()
	if hooksOn then return end
	if not hookmetamethod or not getnamecallmethod then
		print("[place_tp] hookmetamethod недоступен — перехват RemoteEvent отключён")
		return
	end
	local mt = getrawmetatable(game)
	savedNamecall = mt.__namecall
	setreadonly(mt, false)
	mt.__namecall = newcclosure(function(self, ...)
		local method = getnamecallmethod()
		if method == "FireServer" or method == "InvokeServer" then
			if typeof(self) == "Instance" and (self:IsA("RemoteEvent") or self:IsA("RemoteFunction")) then
				local args = { ... }
				if cfg.logRemotes then
					local ok, enc = pcall(function() return HttpService:JSONEncode(args) end)
					print(("[remote] %s:%s %s"):format(self:GetFullName(), method, ok and enc or "<unencodable>"))
				end
				table.insert(remoteLog, { name = self:GetFullName(), method = method, args = args, time = os.clock() })
				if #remoteLog > 200 then table.remove(remoteLog, 1) end
			end
		end
		return savedNamecall(self, ...)
	end)
	setreadonly(mt, true)
	hooksOn = true
	print("[place_tp] RemoteEvent перехвачен (кнопкой)")
end

local function unhookRemotes()
	if not hooksOn then return end
	local mt = getrawmetatable(game)
	setreadonly(mt, false)
	mt.__namecall = savedNamecall
	setreadonly(mt, true)
	hooksOn = false
	savedNamecall = nil
	print("[place_tp] хук remote снят")
end

local function replayRemotes()
	if #remoteLog == 0 then
		print("[place_tp] нет записанных remote-вызовов. Сначала включи хук и ограбь вручную")
		return
	end
	local last = {}
	for _, r in ipairs(remoteLog) do last[r.name .. "|" .. r.method] = r end
	for _, r in pairs(last) do
		local inst
		pcall(function()
			for _, d in ipairs(game:GetDescendants()) do
				if (d:IsA("RemoteEvent") or d:IsA("RemoteFunction")) and d:GetFullName() == r.name then inst = d; break end
			end
		end)
		if inst then
			pcall(function()
				inst:FireServer(unpack(r.args))
				print(("[place_tp] replay: %s"):format(r.name))
			end)
		end
	end
end

-- мастер-цикл. Если noCooldown = false — выходит сразу, ничего не трогает.
local cdAcc = 0
table.insert(conns, RunService.Heartbeat:Connect(function(dt)
	if not cfg.noCooldown then return end
	if cfg.freezeValues then
		for _, e in ipairs(cdList) do
			if cdOn(e) and e.inst.Parent then applyFreeze(e) end
		end
	end
	cdAcc += dt
	if cdAcc >= 0.25 then
		cdAcc = 0
		for i = #cdPrompts, 1, -1 do
			local p = cdPrompts[i]
			if not p.Parent then
				table.remove(cdPrompts, i)
			else
				if cfg.instantPrompts and p.HoldDuration ~= 0 then
					p.HoldDuration = 0
					mlog("prompt", p:GetFullName(), "HoldDuration=0")
				end
				if cfg.unlockPrompts and not p.Enabled then
					p.Enabled = true
					mlog("prompt", p:GetFullName(), "Enabled=true")
				end
			end
		end
	end
end))

local function dumpCooldowns()
	print(("[place_tp] cooldown candidates: %d, prompts: %d"):format(#cdList, #cdPrompts))
	for _, e in ipairs(cdList) do
		print(("[cd] %s | %s %s = %s | want=%s | %s"):format(e.inst:GetFullName(), e.kind, e.name,
			tostring(curValue(e)), tostring(e.want), cdOn(e) and "FROZEN" or "off"))
	end
	for _, p in ipairs(cdPrompts) do
		print(("[prompt] %s | action=%q object=%q enabled=%s hold=%s"):format(
			p:GetFullName(), p.ActionText, p.ObjectText, tostring(p.Enabled), tostring(p.HoldDuration)))
	end
	print(("[place_tp] remote log: %d entries, hooksOn=%s"):format(#remoteLog, tostring(hooksOn)))
end

local function dumpMutations()
	print(("[place_tp] мутаций записано: %d"):format(#mutationLog))
	for _, m in ipairs(mutationLog) do
		print(("[mut] %.2f %s | %s | %s"):format(m.t, m.kind, m.target, m.detail))
	end
end

local function diagnose()
	rebuildPrompts()
	print(("[diag] промптов найдено: %d, кандидатов: %d, мутаций: %d, hooksOn=%s"):format(
		#cdPrompts, #cdList, #mutationLog, tostring(hooksOn)))
	print(("[diag] noCooldown=%s instant=%s unlock=%s freeze=%s"):format(
		tostring(cfg.noCooldown), tostring(cfg.instantPrompts), tostring(cfg.unlockPrompts), tostring(cfg.freezeValues)))
	if #cdPrompts == 0 then
		print("[diag] промптов нет — нечего проверять")
		return
	end
	local p = cdPrompts[1]
	print(("[diag] тест-промпт: %s | Enabled=%s Hold=%s"):format(
		p:GetFullName(), tostring(p.Enabled), tostring(p.HoldDuration)))
	local savedEnabled, savedHold = p.Enabled, p.HoldDuration
	p.Enabled = true
	p.HoldDuration = 0
	local ok = pcall(function()
		if fireproximityprompt then fireproximityprompt(p) else error("fireproximityprompt недоступен") end
	end)
	print(("[diag] fireproximityprompt: %s"):format(ok and "OK" or "FAIL"))
	p.Enabled = savedEnabled
	p.HoldDuration = savedHold
	print("[diag] исходные значения промпта восстановлены")
	local model = p:FindFirstAncestorOfClass("Model")
	if model then
		print("[diag] атрибуты модели-родителя:")
		for n, v in pairs(model:GetAttributes()) do
			print(("  %s = %s"):format(n, tostring(v)))
		end
	end
	print("[diag] если fireproximityprompt OK, а в игре не грабится — проблема в серверной логике или в гейте скрипта QuestsClient")
end

local function scanScripts()
	local found = {}
	local pats = {
		{ "cooldown", "кулдаун" }, { "debounce", "дебаунс" }, { "lastRob", "последнее ограбление" },
		{ "nextRob", "следующее ограбление" }, { "os.clock", "время" }, { "tick", "время" },
		{ "wait(", "ожидание" }, { "FireServer", "remote-вызов" },
	}
	local budget = 500
	for _, d in ipairs(game:GetDescendants()) do
		if budget <= 0 then break end
		if d:IsA("LocalScript") or d:IsA("ModuleScript") or d:IsA("Script") then
			budget -= 1
			local ok, src = pcall(function() return d.Source end)
			if ok and src and #src > 0 then
				local low = lowerU(src)
				local hits = {}
				for _, p in ipairs(pats) do
					if low:find(lowerU(p[1]), 1, true) then table.insert(hits, p[2]) end
				end
				if #hits > 0 then table.insert(found, { script = d, hits = hits }) end
			end
		end
	end
	if #found == 0 then
		print("[place_tp] скрипты: ничего не найдено (Source недоступен или паттернов нет)")
	else
		print(("[place_tp] скрипты с кулдаун-паттернами: %d"):format(#found))
		for _, f in ipairs(found) do
			print(("[script] %s | %s"):format(f.script:GetFullName(), table.concat(f.hits, ", ")))
		end
	end
end

-- ---------- ui: WindUI window ----------
local Window = WindUI:CreateWindow({
	Title = "place tp",
	Icon = "map-pin",
	Author = "v11",
	Folder = "PlaceTP",
	Size = UDim2.fromOffset(540, 430),
	Theme = "Dark",
	Transparent = true,
	SideBarWidth = 150,
	HasOutline = false,
})

pcall(function() Window:SetToggleKey(kToggleKey) end)
pcall(function()
	Window:EditOpenButton({
		Title = "TP",
		Icon = "map-pin",
		CornerRadius = UDim.new(1, 0),
		StrokeThickness = 0,
		Color = ColorSequence.new(Color3.fromRGB(70, 130, 255), Color3.fromRGB(70, 130, 255)),
		Draggable = true,
		Enabled = true,
	})
end)

local function closeWindow()
	pcall(function() Window:Close() end)
end

local TabPlaces   = Window:Tab({ Title = "Места",     Icon = "map" })
local TabItems    = Window:Tab({ Title = "Предметы",  Icon = "package" })
local TabCooldown = Window:Tab({ Title = "Кулдаун",   Icon = "timer" })
local TabSettings = Window:Tab({ Title = "Настройки", Icon = "settings" })

local widgets = {}   -- key -> элемент, для сброса настроек

local function modeLabel(m)
	if m == "run" then return "бег" end
	if m == "tp" then return "тп" end
	return "рывок"
end
local labelToMode = { ["бег"] = "run", ["тп"] = "tp", ["рывок"] = "dash" }

local function fmtDist(d)
	if d >= 1000 then return ("%.1fk"):format(d / 1000) end
	return ("%dm"):format(math.floor(d))
end

-- ---------- list tabs (places / items) ----------
local sortMode = "name"
local listUI = {}   -- key -> { dd, query, map }

local function buildView(src, q)
	local hrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
	local view = {}
	for _, s in ipairs(src) do
		if q == "" or s.find:find(q, 1, true) then
			s.dist = hrp and (hrp.Position - s.pos).Magnitude or 0
			table.insert(view, s)
		end
	end
	if sortMode == "near" then
		table.sort(view, function(a, b) return a.dist < b.dist end)
	end
	local labels, map = {}, {}
	for i = 1, math.min(#view, kMaxRows) do
		local s = view[i]
		local text = ("%d. %s"):format(i, s.name)
		if s.sub ~= "" then text = text .. " · " .. s.sub end
		text = text .. "  [" .. fmtDist(s.dist) .. "]"
		table.insert(labels, text)
		map[text] = s
	end
	return labels, map
end

local function renderList(key)
	local u = listUI[key]
	if not u then return end
	local src = (key == "items") and items or spots
	local labels, map = buildView(src, lowerU(u.query))
	u.map = map
	if #labels == 0 then
		labels = { "— пусто, жми «Скан» —" }
	end
	print(("[place_tp] render %s: %d rows"):format(key, #labels))
	pcall(function() u.dd:Refresh(labels) end)
	print(("[place_tp] render %s: done"):format(key))
end

local function renderAll()
	renderList("places")
	renderList("items")
end

local function makeListTab(tabObj, key, title)
	listUI[key] = { query = "", map = {} }
	local u = listUI[key]

	tabObj:Input({
		Title = "Поиск",
		Placeholder = "введи и нажми Enter",
		Callback = function(text)
			u.query = text or ""
			renderList(key)
		end,
	})
	tabObj:Dropdown({
		Title = "Сортировка",
		Values = { "имя", "рядом" },
		Value = "имя",
		Callback = function(v)
			sortMode = (v == "рядом") and "near" or "name"
			renderAll()
		end,
	})
	tabObj:Button({
		Title = "Скан",
		Desc = key == "items" and "ProximityPrompt в workspace" or "BillboardGui с текстом",
		Callback = function()
			if key == "items" then scanItems() else scan() end
			renderList(key)
		end,
	})
	u.dd = tabObj:Dropdown({
		Title = title,
		Values = { "— пусто, жми «Скан» —" },
		Callback = function(label)
			local e = u.map[label]
			if e then
				if cfg.autoHide then closeWindow() end
				task.spawn(goTo, e)
			end
			task.delay(0.15, function() renderList(key) end)
		end,
	})
end

makeListTab(TabPlaces, "places", "Места")
makeListTab(TabItems,  "items",  "Предметы")

-- ---------- cooldown tab ----------
local function addToggle(tabObj, text, key, onChange, desc)
	widgets[key] = tabObj:Toggle({
		Title = text,
		Desc = desc,
		Value = cfg[key],
		Callback = function(v)
			cfg[key] = v
			saveCfg()
			if onChange then onChange() end
		end,
	})
end

addToggle(TabCooldown, "Убрать кулдаун (мастер)", "noCooldown", nil, "выкл = скрипт ничего не трогает")
addToggle(TabCooldown, "Мгновенный промпт (Hold = 0)", "instantPrompts")
addToggle(TabCooldown, "Держать промпт включённым", "unlockPrompts")
addToggle(TabCooldown, "Морозить значения кулдауна", "freezeValues")
addToggle(TabCooldown, "Все промпты, не только ограбление", "allPrompts", function() rebuildPrompts() end)
addToggle(TabCooldown, "Логировать RemoteEvent", "logRemotes")

local cdDropdown
local cdLabelToEntry = {}

local function cdLabel(i, e)
	local where = (e.inst.Parent and (e.inst.Parent.Name .. ".") or "") .. e.inst.Name
	local s = ("%d. %s · %s · %s"):format(i, e.name, where, tostring(curValue(e)))
	if e.want ~= nil then s = s .. (" (было %s)"):format(tostring(e.want)) end
	return s
end

renderCd = function()
	cdLabelToEntry = {}
	local labels, selected = {}, {}
	for i = 1, math.min(#cdList, kMaxRows) do
		local e = cdList[i]
		local l = cdLabel(i, e)
		table.insert(labels, l)
		cdLabelToEntry[l] = e
		if cdOn(e) then table.insert(selected, l) end
	end
	if #labels == 0 then labels = { "— пусто, жми «Скан значений» у места ограбления —" } end
	pcall(function() cdDropdown:Refresh(labels) end)
	pcall(function() cdDropdown:Select(selected) end)
end

TabCooldown:Section({ Title = "Поиск флага кулдауна (diff)" })
TabCooldown:Button({
	Title = "1. Снимок ДО",
	Desc = "встань у места ограбления, жми, потом ограбь вручную",
	Callback = function() task.spawn(snapStepBefore) end,
})
TabCooldown:Button({
	Title = "2. Снимок ПОСЛЕ",
	Desc = "сразу после ограбления: покажет, что поменялось",
	Callback = function() task.spawn(snapStepAfter) end,
})

TabCooldown:Section({ Title = "Скан и отладка" })
TabCooldown:Button({ Title = "Скан значений", Callback = function() scanCooldowns(); renderCd() end })
TabCooldown:Button({ Title = "В консоль", Callback = dumpCooldowns })
TabCooldown:Button({ Title = "Хук remotes", Callback = hookRemotes })
TabCooldown:Button({ Title = "Снять хук", Callback = unhookRemotes })
TabCooldown:Button({ Title = "Replay remotes", Callback = replayRemotes })
TabCooldown:Button({ Title = "Диагностика", Callback = diagnose })
TabCooldown:Button({ Title = "Скан скриптов", Callback = scanScripts })
TabCooldown:Button({ Title = "Лог мутаций", Callback = dumpMutations })

TabCooldown:Section({ Title = "Найденные значения" })
cdDropdown = TabCooldown:Dropdown({
	Title = "Морозить (отмеченные)",
	Desc = "мультивыбор: отмечено = заморозка включена",
	Values = { "— пусто, жми «Скан значений» у места ограбления —" },
	Multi = true,
	AllowNone = true,
	Callback = function(sel)
		local on = {}
		if type(sel) == "table" then
			for _, v in pairs(sel) do
				local name = type(v) == "table" and (v.Title or v[1]) or v
				on[name] = true
			end
		end
		for l, e in pairs(cdLabelToEntry) do
			cdState[e.key] = on[l] == true
		end
	end,
})

-- ---------- settings tab ----------
widgets.mode = TabSettings:Dropdown({
	Title = "Режим перемещения",
	Values = { "бег", "тп", "рывок" },
	Value = modeLabel(cfg.mode),
	Callback = function(v)
		cfg.mode = labelToMode[v] or "run"
		saveCfg()
	end,
})

local function addSlider(text, key, lo, hi, step)
	widgets[key] = TabSettings:Slider({
		Title = text,
		Step = step,
		Value = { Min = lo, Max = hi, Default = cfg[key] },
		Callback = function(v)
			cfg[key] = v
			saveCfg()
		end,
	})
end

addSlider("Скорость бега",             "runSpeed",   kSpeedMin, kSpeedMax, 1)
addSlider("Скорость рывка (студ/с)",   "dashSpeed",  kDashMin,  kDashMax,  1)
addSlider("Дистанция остановки (ст.)", "arriveDist", 2, 30, 1)
addToggle(TabSettings, "Случайные остановки", "pauses")
addSlider("Длина остановки (с)",       "pauseSec",   0.5, 10, 0.5)
addToggle(TabSettings, "Прятать окно после выбора", "autoHide")
addToggle(TabSettings, "Брать предмет на месте", "interact")
addToggle(TabSettings, "Только активные предметы", "onlyEnabled", function()
	scanItems()
	renderList("items")
end)

TabSettings:Button({
	Title = "Сбросить настройки",
	Callback = function()
		for k, v in pairs(defaults) do cfg[k] = v end
		for k, w in pairs(widgets) do
			pcall(function()
				if k == "mode" then
					w:Select(modeLabel(cfg.mode))
				else
					w:Set(cfg[k])
				end
			end)
		end
		saveCfg()
		scanItems()
		rebuildPrompts()
		renderList("items")
	end,
})

-- ---------- keys / autorescan ----------
table.insert(conns, UIS.InputBegan:Connect(function(i, gp)
	if gp then return end
	if i.KeyCode == kStopKey or (active and kManualKeys[i.KeyCode]) then stopRun() end
end))

local function refresh(kind)
	if kind ~= "items" then scan() end
	if kind ~= "places" then scanItems() end
	if kind == "places" then renderList("places")
	elseif kind == "items" then renderList("items")
	else renderAll() end
end

if kAutoRescan then
	local pend = { places = false, items = false }
	local function queue(kind)
		if pend[kind] then return end
		pend[kind] = true
		task.delay(kRescanDelay, function() pend[kind] = false; refresh(kind) end)
	end
	table.insert(conns, workspace.DescendantAdded:Connect(function(d)
		if isGui(d) then
			queue("places")
		elseif d:IsA("ProximityPrompt") then
			queue("items")
			if isRobPrompt(d) then table.insert(cdPrompts, d) end
		end
	end))
	table.insert(conns, workspace.DescendantRemoving:Connect(function(d)
		if d:IsA("ProximityPrompt") then queue("items") end
	end))
end

-- ---------- cleanup ----------
local function cleanup()
	stopRun()
	unhookRemotes()
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	pcall(function() Window:Destroy() end)
	pcall(function() sg:Destroy() end)
end
do
	local genv = getgenv and getgenv() or _G
	genv.__PlaceTP_Cleanup = cleanup
end

pcall(function() Window:SelectTab(1) end)
-- первый скан уже после показа окна, в своём потоке, с yield по кадрам
-- на старте ничего тяжёлого: списки заполняет кнопка «Скан»
print("[place_tp] ready")
if cfg.noCooldown then
	task.spawn(function()
		task.wait(kStartDelay)
		scanCooldowns()
		renderCd()
	end)
end