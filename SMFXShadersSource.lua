return {
	Client = [=====[
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")

local Renderer = require(script:WaitForChild("SMFXGlowRenderer"))
local Shadows = require(script:WaitForChild("SMFXShadows"))
local Reflections = require(script:WaitForChild("SMFXReflections"))
local SurfaceLight = require(script:WaitForChild("SMFXSurfaceLight"))

local MAX_GLOWS = 24
local MAX_NEON_LIGHTS = 16
local RAYS_PER_FRAME = 6
local SCAN_PER_FRAME = 400
local SELECT_INTERVAL = 0.2
local GLOW_DISTANCE = 220
local NEON_DISTANCE = 140
local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")
local flag = ReplicatedStorage:WaitForChild("SMFX"):WaitForChild("SMShaders")

local active = false
local connection = nil
local renderer, folder, bloom, sunRays
local shadows = nil
local shadowsFailed = false
local reflections = nil
local reflectionsFailed = false
local surfaceLight = nil
local surfaceFailed = false
local sources = {}
local glows = {}
local sunAlpha = 0
local occluderSet = {}
local neonPool = {}
local neonSlots = {}
local scanList = {}
local scanIndex = 1
local nextScan = 0
local nextSelect = 0
local rayIndex = 0

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude

local function register(object)
	if folder and object:IsDescendantOf(folder) then
		return
	end
	if object:IsA("PointLight") or object:IsA("SurfaceLight") then
		sources[object] = "light"
	elseif object:IsA("BasePart") and object.Material == Enum.Material.Neon then
		sources[object] = "neon"
	elseif sources[object] then
		sources[object] = nil
	end
end

local function scan(now)
	if scanIndex > #scanList then
		if now < nextScan then
			return
		end
		nextScan = now + 1
		scanList = workspace:GetDescendants()
		scanIndex = 1
	end
	local last = math.min(scanIndex + SCAN_PER_FRAME - 1, #scanList)
	for i = scanIndex, last do
		register(scanList[i])
	end
	scanIndex = last + 1
end

local function describe(object, kind)
	if not object:IsDescendantOf(workspace) then
		return nil
	end
	if kind == "neon" then
		if object.Material ~= Enum.Material.Neon or object.Transparency >= 0.95 then
			return nil
		end
		local size = object.Size
		return object.Position, object.Color, math.clamp(6 + math.min(size.X, size.Y, size.Z) * 0.8, 6, 16), (1 - object.Transparency) * 1.7, object, nil
	end
	if not object.Enabled or object.Brightness <= 0 or object.Range <= 0 then
		return nil
	end
	local parent = object.Parent
	local position, part, normal
	if parent:IsA("Attachment") then
		position = parent.WorldPosition
		part = parent.Parent
	elseif parent:IsA("BasePart") then
		position = parent.Position
		part = parent
		if object:IsA("SurfaceLight") then
			local axis = Vector3.FromNormalId(object.Face)
			normal = parent.CFrame:VectorToWorldSpace(axis)
			position = parent.CFrame:PointToWorldSpace(axis * (parent.Size / 2 + Vector3.new(0.05, 0.05, 0.05)))
		end
	else
		return nil
	end
	local worldSize = math.max(object.Range * 0.5, 0.5)
	local strength = math.clamp(0.5 + object.Brightness * 0.35, 0.5, 1.8)
	return position, object.Color, worldSize, strength, part, normal, object:IsA("SurfaceLight") and object.Angle or nil
end

local function getNeonLight(index)
	local proxy = neonPool[index]
	if proxy then
		return proxy
	end
	local part = Instance.new("Part")
	part.Name = "NeonLight"
	part.Size = Vector3.new(0.05, 0.05, 0.05)
	part.Transparency = 1
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	local light = Instance.new("PointLight")
	light.Shadows = false
	light.Parent = part
	part.Parent = folder
	proxy = {part = part, light = light}
	neonPool[index] = proxy
	return proxy
end

local function assignNeon(list)
	table.clear(neonSlots)
	local used = 0
	for _, item in ipairs(list) do
		if used >= MAX_NEON_LIGHTS or item.distance > NEON_DISTANCE then
			break
		end
		local part = item.object
		if item.kind == "neon" and not part:FindFirstChildWhichIsA("Light", true) then
			local size = part.Size
			local axis = Vector3.xAxis
			local length = size.X
			if size.Y > length then
				axis = Vector3.yAxis
				length = size.Y
			end
			if size.Z > length then
				axis = Vector3.zAxis
				length = size.Z
			end
			local count = math.clamp(math.ceil(length / 12), 1, 3)
			count = math.min(count, MAX_NEON_LIGHTS - used)
			for i = 1, count do
				used = used + 1
				local proxy = getNeonLight(used)
				proxy.light.Color = part.Color
				proxy.light.Brightness = 1.5 * (1 - part.Transparency)
				proxy.light.Range = math.clamp(10 + length / count, 10, 40)
				proxy.light.Enabled = true
				neonSlots[used] = {source = part, offset = axis * (length * ((i - 0.5) / count - 0.5))}
			end
		end
	end
	for i = used + 1, #neonPool do
		neonPool[i].light.Enabled = false
	end
end

local function select(camera)
	local origin = camera.CFrame.Position
	local list = {}
	for object, kind in pairs(sources) do
		local position = describe(object, kind)
		if position then
			local distance = (position - origin).Magnitude
			if distance <= GLOW_DISTANCE then
				table.insert(list, {object = object, kind = kind, distance = distance})
			end
		elseif not object:IsDescendantOf(workspace) then
			sources[object] = nil
		end
	end
	table.sort(list, function(a, b)
		return a.distance < b.distance
	end)
	local previous = {}
	for _, glow in ipairs(glows) do
		previous[glow.object] = glow
	end
	table.clear(glows)
	for i = 1, math.min(MAX_GLOWS, #list) do
		local item = list[i]
		glows[i] = previous[item.object] or {object = item.object, kind = item.kind, alpha = 0, blocked = false}
	end
	assignNeon(list)
	table.clear(occluderSet)
	local extra = {}
	for i = 1, math.min(#glows, 10) do
		local glow = glows[i]
		local position, _, reach, _, source = describe(glow.object, glow.kind)
		if position then
			for _, part in ipairs(workspace:GetPartBoundsInRadius(position, math.min(reach, 16))) do
				if #extra >= 16 then
					break
				end
				if not occluderSet[part] and part ~= source and part:IsA("Part") and part.Shape == Enum.PartType.Block and part.Transparency < 0.5 and part.Material ~= Enum.Material.Neon and not (part.Parent and part.Parent:FindFirstChildOfClass("Humanoid")) then
					local offset = part.CFrame:PointToObjectSpace(position)
					local half = part.Size / 2
					if math.abs(offset.X) > half.X + 0.6 or math.abs(offset.Y) > half.Y + 0.6 or math.abs(offset.Z) > half.Z + 0.6 then
						occluderSet[part] = true
						table.insert(extra, part)
					end
				end
			end
		end
	end
	renderer.extra = extra
end

local function isBlocked(origin, direction, part)
	local ignore = {folder}
	if part then
		table.insert(ignore, part)
	end
	if player.Character then
		table.insert(ignore, player.Character)
	end
	rayParams.FilterDescendantsInstances = ignore
	local hit = workspace:Raycast(origin, direction, rayParams)
	return hit ~= nil and hit.Instance.Transparency < 0.5 and hit.Instance or nil
end

local function boxPoints(part, normalId)
	local half = part.Size / 2
	local axis = normalId and Vector3.FromNormalId(normalId)
	local points = {}
	for x = -1, 1, 2 do
		for y = -1, 1, 2 do
			for z = -1, 1, 2 do
				local sign = Vector3.new(x, y, z)
				if not axis or sign:Dot(axis) > 0 then
					table.insert(points, part.CFrame:PointToWorldSpace(half * sign))
				end
			end
		end
	end
	return points
end

local function addSun(camera, blend, result)
	local direction = Lighting:GetSunDirection()
	local origin = camera.CFrame.Position
	local target = 0
	if direction.Y > 0 and camera.CFrame.LookVector:Dot(direction) > 0 then
		if not isBlocked(origin, direction * 1000, nil) then
			target = math.clamp(direction.Y * 6, 0, 1) * 0.8
		end
	end
	sunAlpha = sunAlpha + (target - sunAlpha) * blend
	sunRays.Enabled = direction.Y > 0
	if sunAlpha > 0.02 then
		local point = origin + direction * 1000
		table.insert(result, {points = {point}, color = Color3.new(1, 1, 1), strength = sunAlpha, radius = renderer.height * 0.35})
	end
end

local function collect(camera, dt)
	local result = {}
	local origin = camera.CFrame.Position
	local blend = math.min(dt * 12, 1)
	local count = #glows
	local checks = {}
	for _ = 1, math.min(RAYS_PER_FRAME, count) do
		rayIndex = rayIndex % count + 1
		checks[rayIndex] = true
	end
	addSun(camera, blend, result)
	for index, glow in ipairs(glows) do
		local position, color, worldSize, strength, part, normal = describe(glow.object, glow.kind)
		if position then
			local points = {position}
			local ball, closest
			if glow.kind == "neon" then
				if part:IsA("Part") and part.Shape == Enum.PartType.Ball then
					ball = math.min(part.Size.X, part.Size.Y, part.Size.Z) / 2
				else
					points = boxPoints(part)
					local half = part.Size / 2
					local lens = part.CFrame:PointToObjectSpace(origin)
					closest = part.CFrame:PointToWorldSpace(Vector3.new(
						math.clamp(lens.X, -half.X, half.X),
						math.clamp(lens.Y, -half.Y, half.Y),
						math.clamp(lens.Z, -half.Z, half.Z)
					))
				end
			elseif glow.object:IsA("SurfaceLight") and glow.object.Parent == part then
				points = boxPoints(part, glow.object.Face)
			end
			if checks[index] then
				glow.blocked = isBlocked(origin, position - origin, part)
			end
			local distance = (position - origin).Magnitude
			local target = strength * math.clamp((GLOW_DISTANCE - distance) / (GLOW_DISTANCE * 0.4), 0, 1)
			target = target * math.clamp(distance / 3, 0, 1)
			if normal then
				target = target * 1.6 * math.clamp(normal:Dot((origin - position).Unit) * 1.5, 0.25, 1)
			end
			if glow.blocked then
				target = occluderSet[glow.blocked] and target * 0.9 or 0
			end
			glow.alpha = glow.alpha + (target - glow.alpha) * blend
			if glow.alpha > 0.02 then
				table.insert(result, {points = points, color = color, reach = worldSize, strength = glow.alpha, ball = ball, closest = closest})
			end
		end
	end
	return result
end

local function createEffects()
	folder = Instance.new("Folder")
	folder.Name = "SMShaders"
	bloom = Instance.new("BloomEffect")
	bloom.Intensity = 1
	bloom.Size = 40
	bloom.Threshold = 1.1
	sunRays = Instance.new("SunRaysEffect")
	sunRays.Intensity = 0.08
	sunRays.Spread = 0.8
end

local function step(dt)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	if folder.Parent ~= camera or bloom.Parent ~= camera or sunRays.Parent ~= camera then
		folder:Destroy()
		bloom:Destroy()
		sunRays:Destroy()
		table.clear(neonPool)
		table.clear(neonSlots)
		createEffects()
		folder.Parent = camera
		bloom.Parent = camera
		sunRays.Parent = camera
		nextSelect = 0
	end
	local now = os.clock()
	scan(now)
	if now >= nextSelect then
		nextSelect = now + SELECT_INTERVAL
		select(camera)
	end
	for i, slot in ipairs(neonSlots) do
		neonPool[i].part.CFrame = CFrame.new(slot.source.CFrame:PointToWorldSpace(slot.offset))
	end
	renderer:step(camera, dt, function(interval)
		return collect(camera, interval)
	end)
end

local lightCache, lightTime = {}, 0

local function shadowLights()
	local now = os.clock()
	if now - lightTime < 0.066 then
		return lightCache
	end
	lightTime = now
	local list = {}
	for _, glow in ipairs(glows) do
		local position, color, reach, strength, part, normal, angle = describe(glow.object, glow.kind)
		if position then
			table.insert(list, {object = glow.object, position = position, color = color, range = reach * (glow.kind == "neon" and 6 or 2), strength = math.min(strength, 1), part = part, dir = normal, angle = angle})
		end
	end
	lightCache = list
	return list
end

local function updateShadows()
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	if not shadows then
		shadows = Shadows.new()
	end
	if not shadows:step(camera, shadowLights()) then
		shadows:destroy()
		shadows = nil
	end
end

local function updateReflections()
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	if not reflections then
		reflections = Reflections.new()
	end
	if not reflections:step(camera) then
		reflections:destroy()
		reflections = nil
	end
end

local function updateSurfaceLight()
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	if not surfaceLight then
		surfaceLight = SurfaceLight.new()
	end
	if not surfaceLight:step(camera, shadowLights()) then
		surfaceLight:destroy()
		surfaceLight = nil
	end
end

local function stop()
	if not active then
		return
	end
	active = false
	if connection then
		connection:Disconnect()
		connection = nil
	end
	renderer:destroy()
	if surfaceLight then
		surfaceLight:destroy()
		surfaceLight = nil
	end
	if reflections then
		reflections:destroy()
		reflections = nil
	end
	if shadows then
		shadows:destroy()
		shadows = nil
	end
	folder:Destroy()
	bloom:Destroy()
	sunRays:Destroy()
	table.clear(sources)
	table.clear(glows)
	table.clear(neonPool)
	table.clear(neonSlots)
	table.clear(scanList)
	scanIndex = 1
	nextScan = 0
	nextSelect = 0
	rayIndex = 0
	sunAlpha = 0
end

local function start()
	if active then
		return
	end
	active = true
	renderer = Renderer.new(playerGui)
	createEffects()
	local failed = false
	connection = RunService.RenderStepped:Connect(function(dt)
		local ok, message = pcall(step, dt)
		if not ok and not failed then
			failed = true
			warn("[SMShaders] Frame update failed: " .. tostring(message))
		end
		local reflectionOk, reflectionMessage = pcall(updateReflections)
		if not reflectionOk and not reflectionsFailed then
			reflectionsFailed = true
			warn("[SMShaders] Reflection update failed: " .. tostring(reflectionMessage))
		end
		local surfaceOk, surfaceMessage = pcall(updateSurfaceLight)
		if not surfaceOk and not surfaceFailed then
			surfaceFailed = true
			warn("[SMShaders] Surface light update failed: " .. tostring(surfaceMessage))
		end
		local shadowOk, shadowMessage = pcall(updateShadows)
		if not shadowOk and not shadowsFailed then
			shadowsFailed = true
			warn("[SMShaders] Shadow update failed: " .. tostring(shadowMessage))
		end
	end)
end

local function refresh()
	if flag.Value then
		start()
	else
		stop()
	end
end

if flag:IsA("BoolValue") then
	flag.Changed:Connect(refresh)
	refresh()
else
	warn("[SMShaders] ReplicatedStorage.SMFX.SMShaders must be a BoolValue.")
end
]=====],
	Renderer = [=====[
local AssetService = game:GetService("AssetService")
local Players = game:GetService("Players")

local SPREAD = 1
local MAX_RADIUS = 0.8
local MASKED_LIGHT = 0.15

local LEVELS = {
	{height = 96, rate = 1 / 30, budget = 100000},
	{height = 80, rate = 1 / 24, budget = 65000},
	{height = 64, rate = 1 / 15, budget = 40000},
}
local LUT_SIZE = 512

local falloff = table.create(LUT_SIZE + 1, 0)
for i = 0, LUT_SIZE do
	local edge = 1 - i / LUT_SIZE
	falloff[i + 1] = 0.6 * edge ^ 1.8 + 0.4 * edge ^ 7
end

local Renderer = {}
Renderer.__index = Renderer

function Renderer.new(playerGui)
	return setmetatable({
		playerGui = playerGui,
		level = 1,
		frameTime = 1 / 60,
		levelTimer = 0,
		elapsed = 1,
		width = 0,
		height = 0,
		failed = false,
	}, Renderer)
end

function Renderer:destroy()
	if self.gui then
		self.gui:Destroy()
		self.gui = nil
	end
	if self.image then
		self.image:Destroy()
		self.image = nil
	end
	self.width = 0
	self.height = 0
end

function Renderer:buildGui()
	local gui = Instance.new("ScreenGui")
	gui.Name = "SMFXShadersGui"
	gui.IgnoreGuiInset = true
	gui.ScreenInsets = Enum.ScreenInsets.None
	gui.ResetOnSpawn = false
	gui.DisplayOrder = -10
	local canvas = Instance.new("Frame")
	canvas.Name = "Canvas"
	canvas.Size = UDim2.fromScale(1, 1)
	canvas.BackgroundTransparency = 1
	canvas.Parent = gui
	local label = Instance.new("ImageLabel")
	label.Name = "Glow"
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.Parent = canvas
	gui.Parent = self.playerGui
	self.gui = gui
	self.canvas = canvas
	self.label = label
end

function Renderer:resize(width, height)
	local ok, image = pcall(function()
		return AssetService:CreateEditableImage({Size = Vector2.new(width, height)})
	end)
	if not ok or not image then
		if not self.failed then
			self.failed = true
			warn("[SMShaders] EditableImage is unavailable. Enable Mesh and Image APIs in the experience security settings. " .. tostring(image or ""))
		end
		return false
	end
	if self.image then
		self.image:Destroy()
	end
	self.image = image
	self.width = width
	self.height = height
	local count = width * height
	self.red = table.create(count, 0)
	self.green = table.create(count, 0)
	self.blue = table.create(count, 0)
	self.pixels = buffer.create(count * 4)
	self.mask = table.create(count, math.huge)
	self.masked = false
	self.cover = table.create(count, 0)
	self.near = table.create(count, math.huge)
	self.label.ImageContent = Content.fromObject(image)
	return true
end

function Renderer:ensure()
	if not self.gui or self.gui.Parent ~= self.playerGui or not self.label:IsDescendantOf(self.gui) then
		if self.gui then
			self.gui:Destroy()
		end
		self:buildGui()
		self.width = 0
	end
	self.gui.Enabled = true
	local size = self.canvas.AbsoluteSize
	if self.failed or size.X < 1 or size.Y < 1 then
		return false
	end
	local height = LEVELS[self.level].height
	local width = math.clamp(math.floor(height * size.X / size.Y + 0.5), 32, 512)
	if width ~= self.width or height ~= self.height then
		return self:resize(width, height)
	end
	return true
end

function Renderer:updateLevel(dt)
	self.frameTime += (dt - self.frameTime) * 0.05
	self.levelTimer += dt
	if self.levelTimer < 3 then
		return
	end
	if self.frameTime > 1 / 40 and self.level < #LEVELS then
		self.level += 1
		self.levelTimer = 0
	elseif self.frameTime < 1 / 55 and self.level > 1 then
		self.level -= 1
		self.levelTimer = 0
	end
end

function Renderer:project(camera, position)
	local point = camera:WorldToScreenPoint(position)
	local origin = self.canvas.AbsolutePosition
	local size = self.canvas.AbsoluteSize
	return (point.X - origin.X) / size.X * self.width, (point.Y - origin.Y) / size.Y * self.height, point.Z
end

local function cross(o, a, b)
	return (a.X - o.X) * (b.Y - o.Y) - (a.Y - o.Y) * (b.X - o.X)
end

local function convexHull(points)
	table.sort(points, function(a, b)
		if a.X == b.X then
			return a.Y < b.Y
		end
		return a.X < b.X
	end)
	local hull = {}
	for pass = 1, 2 do
		local start = #hull
		for i = 1, #points do
			local point = points[pass == 1 and i or #points - i + 1]
			while #hull >= start + 2 and cross(hull[#hull - 1], hull[#hull], point) <= 0 do
				table.remove(hull)
			end
			table.insert(hull, point)
		end
		table.remove(hull)
	end
	return hull
end

function Renderer:fill(hull, depth)
	local minY, maxY = math.huge, -math.huge
	for _, point in ipairs(hull) do
		minY = math.min(minY, point.Y)
		maxY = math.max(maxY, point.Y)
	end
	local mask, width = self.mask, self.width
	for y = math.max(math.floor(minY), 0), math.min(math.ceil(maxY), self.height - 1) do
		local center = y + 0.5
		local left, right = math.huge, -math.huge
		for i, a in ipairs(hull) do
			local b = hull[i % #hull + 1]
			if (a.Y <= center and b.Y > center) or (b.Y <= center and a.Y > center) then
				local x = a.X + (center - a.Y) / (b.Y - a.Y) * (b.X - a.X)
				left = math.min(left, x)
				right = math.max(right, x)
			end
		end
		for x = math.max(math.floor(left + 0.5), 0), math.min(math.floor(right - 0.5), width - 1) do
			local i = y * width + x + 1
			if depth < mask[i] then
				mask[i] = depth
				self.masked = true
			end
		end
	end
end

function Renderer:soften()
	local width, height = self.width, self.height
	local mask, cover, near = self.mask, self.cover, self.near
	local box = self.box
	for y = math.max(box[3] - 1, 0), math.min(box[4] + 1, height - 1) do
		for x = math.max(box[1] - 1, 0), math.min(box[2] + 1, width - 1) do
			local hits, closest = 0, math.huge
			for ny = math.max(y - 1, 0), math.min(y + 1, height - 1) do
				for nx = math.max(x - 1, 0), math.min(x + 1, width - 1) do
					local value = mask[ny * width + nx + 1]
					if value < math.huge then
						hits += 1
						closest = math.min(closest, value)
					end
				end
			end
			local i = y * width + x + 1
			cover[i] = hits / 9
			near[i] = closest
		end
	end
end

function Renderer:buildMask(camera)
	if self.masked then
		for i = 1, self.width * self.height do
			self.mask[i] = math.huge
			self.cover[i] = 0
			self.near[i] = math.huge
		end
		self.masked = false
	end
	self.box = {self.width, 0, self.height, 0}
	for _, player in ipairs(Players:GetPlayers()) do
		local character = player.Character
		if character then
			for _, part in ipairs(character:GetDescendants()) do
				if part:IsA("BasePart") and part.Name ~= "HumanoidRootPart" and part.Transparency < 0.9 and part.LocalTransparencyModifier < 0.9 then
					self:maskPart(camera, part)
				end
			end
		end
	end
	for _, part in ipairs(self.extra or {}) do
		if part.Parent then
			self:maskPart(camera, part)
		end
	end
	if self.masked then
		self:soften()
	end
end

function Renderer:maskPart(camera, part)
	local frame, half = part.CFrame, part.Size / 2
	local accessory = part.Parent:IsA("Accessory")
	local rounded = accessory or part.Name == "Head"
	if accessory then
		half *= 0.7
	end
	local offsets = {}
	for x = -1, 1, 2 do
		for y = -1, 1, 2 do
			for z = -1, 1, 2 do
				table.insert(offsets, Vector3.new(x, y, z) * (rounded and 0.6 or 1))
			end
		end
	end
	if rounded then
		for _, axis in ipairs({Vector3.xAxis, Vector3.yAxis, Vector3.zAxis}) do
			table.insert(offsets, axis)
			table.insert(offsets, -axis)
		end
	end
	local points = table.create(#offsets)
	local box = self.box
	local nearest = math.huge
	for i, offset in ipairs(offsets) do
		local px, py, depth = self:project(camera, frame:PointToWorldSpace(half * offset))
		if depth < 0.5 then
			return
		end
		points[i] = Vector2.new(px, py)
		nearest = math.min(nearest, depth)
		box[1] = math.clamp(math.floor(px), 0, box[1])
		box[2] = math.max(box[2], math.min(math.ceil(px), self.width - 1))
		box[3] = math.clamp(math.floor(py), 0, box[3])
		box[4] = math.max(box[4], math.min(math.ceil(py), self.height - 1))
	end
	self:fill(convexHull(points), math.max(nearest, 0.5))
end

function Renderer:shape(hull, radius, color, strength, budget, depth, core)
	local width = self.width
	local count = #hull
	local minX, maxX, minY, maxY = math.huge, -math.huge, math.huge, -math.huge
	local edges = table.create(count)
	for i, a in ipairs(hull) do
		local b = hull[i % count + 1]
		local dx, dy = b.X - a.X, b.Y - a.Y
		local lengthSquared = dx * dx + dy * dy
		edges[i] = {a.X, a.Y, dx, dy, lengthSquared > 0.01 and 1 / lengthSquared or 0}
		minX = math.min(minX, a.X)
		maxX = math.max(maxX, a.X)
		minY = math.min(minY, a.Y)
		maxY = math.max(maxY, a.Y)
	end
	local outer = radius + core
	minX = math.max(math.floor(minX - outer), 0)
	maxX = math.min(math.ceil(maxX + outer), width - 1)
	minY = math.max(math.floor(minY - outer), 0)
	maxY = math.min(math.ceil(maxY + outer), self.height - 1)
	if minX > maxX or minY > maxY then
		return budget
	end
	local area = (maxX - minX + 1) * (maxY - minY + 1)
	local step = area > 5000 and 3 or area > 1200 and 2 or 1
	local function sample(cx, cy)
		local best = math.huge
		local positive, negative = false, false
		for i = 1, count do
			local edge = edges[i]
			local px, py = cx - edge[1], cy - edge[2]
			local dx, dy = edge[3], edge[4]
			local side = dx * py - dy * px
			if side > 0 then
				positive = true
			elseif side < 0 then
				negative = true
			end
			local t = (px * dx + py * dy) * edge[5]
			t = t < 0 and 0 or t > 1 and 1 or t
			local ox, oy = px - dx * t, py - dy * t
			local distance = ox * ox + oy * oy
			if distance < best then
				best = distance
			end
		end
		if count > 2 and not (positive and negative) then
			return falloff[1]
		end
		local ratio = (math.sqrt(best) - core) / radius
		if ratio >= 1 then
			return 0
		end
		return falloff[math.floor(math.max(ratio, 0) * LUT_SIZE) + 1]
	end
	local columns = math.ceil((maxX - minX) / step) + 1
	local upper = table.create(columns + 1, 0)
	local lower = table.create(columns + 1, 0)
	local function sampleRow(target, y)
		for column = 0, columns do
			target[column + 1] = sample(minX + column * step + 0.5, y + 0.5)
		end
	end
	local red, green, blue = self.red, self.green, self.blue
	local cover, near = self.cover, self.near
	local limit = depth - 1.5
	local r, g, b = color.R * strength, color.G * strength, color.B * strength
	sampleRow(lower, minY)
	for top = minY, maxY, step do
		upper, lower = lower, upper
		sampleRow(lower, top + step)
		for y = top, math.min(top + step - 1, maxY) do
			local v = (y - top) / step
			local row = y * width + 1
			for x = minX, maxX do
				local offset = x - minX
				local column = offset // step + 1
				local u = offset % step / step
				local a = upper[column] + (upper[column + 1] - upper[column]) * u
				local c = lower[column] + (lower[column + 1] - lower[column]) * u
				local value = a + (c - a) * v
				if value > 0 then
					local i = row + x
					if near[i] < limit then
						value *= 1 - cover[i] * (1 - MASKED_LIGHT)
					end
					red[i] += r * value
					green[i] += g * value
					blue[i] += b * value
				end
			end
		end
	end
	return budget - area // step
end

function Renderer:outline(camera, points)
	local frame = camera.CFrame
	local depths = table.create(#points)
	local visible = {}
	local total = 0
	for i, point in ipairs(points) do
		depths[i] = -frame:PointToObjectSpace(point).Z
		total += depths[i]
		if depths[i] >= 0.5 then
			table.insert(visible, point)
		end
	end
	if #visible == 0 then
		return nil
	end
	if #visible < #points then
		for i = 1, #points do
			for j = i + 1, #points do
				local a, b = depths[i], depths[j]
				if (a < 0.5) ~= (b < 0.5) then
					table.insert(visible, points[i]:Lerp(points[j], (0.5 - a) / (b - a)))
				end
			end
		end
	end
	local projected = table.create(#visible)
	for i, point in ipairs(visible) do
		local x, y = self:project(camera, point)
		projected[i] = Vector2.new(x, y)
	end
	if #projected > 2 then
		projected = convexHull(projected)
	end
	return projected, math.max(total / #points, 2)
end

function Renderer:flush()
	local red, green, blue = self.red, self.green, self.blue
	local pixels = self.pixels
	for i = 1, self.width * self.height do
		local r, g, b = red[i], green[i], blue[i]
		local peak = math.max(r, g, b)
		local offset = (i - 1) * 4
		if peak > 0.004 then
			local alpha = 1 - math.exp(-peak * 1.7)
			local scale = 255 / peak
			buffer.writeu32(pixels, offset, bit32.bor(
				math.floor(r * scale),
				bit32.lshift(math.floor(g * scale), 8),
				bit32.lshift(math.floor(b * scale), 16),
				bit32.lshift(math.floor(alpha * 235), 24)
			))
			red[i] = 0
			green[i] = 0
			blue[i] = 0
		else
			buffer.writeu32(pixels, offset, 0)
		end
	end
	self.image:WritePixelsBuffer(Vector2.zero, Vector2.new(self.width, self.height), pixels)
end

function Renderer:follow(camera)
	if not self.drawLook then
		return
	end
	local current = camera.CFrame
	if self.masked then
		self.label.Position = UDim2.new()
		return
	end
	if current.LookVector:Dot(self.drawLook) < 0.9 then
		self.label.Position = UDim2.new()
		return
	end
	local point = camera:WorldToViewportPoint(current.Position + self.drawLook * 100)
	local view = camera.ViewportSize
	self.label.Position = UDim2.fromScale(point.X / view.X - 0.5, point.Y / view.Y - 0.5)
end

function Renderer:step(camera, dt, sources)
	self:updateLevel(dt)
	if not self:ensure() then
		return
	end
	self.elapsed += dt
	local level = LEVELS[self.level]
	if self.elapsed < level.rate then
		self:follow(camera)
		return
	end
	local interval = self.elapsed
	self.elapsed = 0
	local view = camera.ViewportSize
	local focal = view.Y / (2 * math.tan(math.rad(camera.FieldOfView) / 2))
	local pixelScale = self.height / self.canvas.AbsoluteSize.Y
	local budget = level.budget
	local cameraFrame = camera.CFrame
	local list = sources(interval)
	if #list == 0 and self.empty == self.image then
		return
	end
	self.empty = #list == 0 and self.image or nil
	if #list > 0 then
		self:buildMask(camera)
	end
	for _, source in ipairs(list) do
		if budget <= 0 then
			break
		end
		local hull, depth = self:outline(camera, source.points)
		if hull and #hull > 0 then
			if source.closest then
				depth = math.max(-cameraFrame:PointToObjectSpace(source.closest).Z, 4)
			end
			local core = 1 + (source.ball or 0) * focal / depth * pixelScale
			local radius = source.radius or source.reach * SPREAD * focal / depth * pixelScale
			radius = math.clamp(radius, 3, self.height * MAX_RADIUS)
			budget = self:shape(hull, radius, source.color, source.strength, budget, depth, math.min(core, self.height))
		end
	end
	self:flush()
	self.drawLook = cameraFrame.LookVector
	self.label.Position = UDim2.new()
end

return Renderer
]=====],
	Shadows = [=====[
local AssetService = game:GetService("AssetService")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")

local RESOLUTION = 48
local OPACITY = 0.4
local SOFTNESS = 0.45
local SOFTNESS_PER_STUD = 0.045
local MAX_SHADOWS = 40
local MAX_SLOTS = 90
local MAX_RECEIVERS = 2
local LIGHT_OPACITY = 0.55
local SUN_FADE = 0.9
local CONTACT_OPACITY = 0.25
local CONTACT_DISTANCE = 1.5
local CONTACT_SOFTNESS = 0.45
local CASTER_RADIUS = 140
local MAX_CASTER_SIZE = 60
local MAX_LENGTH = 200
local UPDATES_PER_FRAME = 4
local CHARACTER_RATE = 1 / 15
local FRAME_BUDGET = 0.003
local SHADE_OPACITY = 0.45

local Shadows = {}
Shadows.__index = Shadows

local overlap = OverlapParams.new()
overlap.MaxParts = 600

function Shadows.new()
	local folder = Instance.new("Folder")
	folder.Name = "SMFXShadows"
	folder.Archivable = false
	folder.Parent = workspace
	local self = setmetatable({
		folder = folder,
		entries = {},
		pool = {},
		created = 0,
		lights = {},
		highlights = {},
		queue = {},
		cursor = 1,
		nextSelect = 0,
		wanted = Lighting.GlobalShadows,
		failed = false,
		mask = table.create(RESOLUTION * RESOLUTION, 0),
		temp = table.create(RESOLUTION * RESOLUTION, 0),
		pixels = buffer.create(RESOLUTION * RESOLUTION * 4),
	}, Shadows)
	Lighting.GlobalShadows = false
	self.connection = Lighting:GetPropertyChangedSignal("GlobalShadows"):Connect(function()
		if Lighting.GlobalShadows then
			self.wanted = true
			Lighting.GlobalShadows = false
		end
	end)
	return self
end

function Shadows:destroy()
	self.connection:Disconnect()
	Lighting.GlobalShadows = self.wanted
	for _, entry in pairs(self.entries) do
		self:release(entry)
	end
	for _, slot in ipairs(self.pool) do
		slot.image:Destroy()
		slot.part:Destroy()
	end
	table.clear(self.entries)
	table.clear(self.pool)
	table.clear(self.highlights)
	self.folder:Destroy()
end

function Shadows:createSlot()
	if self.created >= MAX_SLOTS then
		return nil
	end
	local ok, image = pcall(function()
		return AssetService:CreateEditableImage({Size = Vector2.new(RESOLUTION, RESOLUTION)})
	end)
	if not ok or not image then
		if not self.failed then
			self.failed = true
			warn("[SMShaders] Unable to allocate a shadow image. " .. tostring(image or ""))
		end
		return nil
	end
	local part = Instance.new("Part")
	part.Name = "Shadow"
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.Archivable = false
	local gui = Instance.new("SurfaceGui")
	gui.Face = Enum.NormalId.Back
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(RESOLUTION * 4, RESOLUTION * 4)
	gui.LightInfluence = 0
	local label = Instance.new("ImageLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.ImageContent = Content.fromObject(image)
	label.Parent = gui
	gui.Parent = part
	self.created += 1
	return {part = part, image = image}
end

function Shadows:recycle(slot)
	slot.part.Parent = nil
	table.insert(self.pool, slot)
end

function Shadows:release(entry)
	if entry.slots then
		for _, slot in pairs(entry.slots) do
			self:recycle(slot)
		end
		entry.slots = nil
	end
	entry.signature = nil
end

local function isCaster(part)
	if not part:IsA("BasePart") or part:IsA("Terrain") then
		return false
	end
	if not part.CastShadow or part.Transparency >= 0.5 or part.Material == Enum.Material.Neon then
		return false
	end
	local size = part.Size
	return math.max(size.X, size.Y, size.Z) <= MAX_CASTER_SIZE
end

local function findCharacter(part)
	local model = part:FindFirstAncestorOfClass("Model")
	while model do
		if model:FindFirstChildOfClass("Humanoid") then
			return model
		end
		model = model:FindFirstAncestorOfClass("Model")
	end
	return nil
end

function Shadows:select(camera)
	local focus = camera.CFrame.Position
	local found = {}
	local list = {}
	local function add(key, position, character)
		if not found[key] then
			found[key] = true
			table.insert(list, {key = key, distance = (position - focus).Magnitude, character = character})
		end
	end
	for _, player in ipairs(Players:GetPlayers()) do
		local character = player.Character
		if character and character:IsDescendantOf(workspace) then
			add(character, character:GetPivot().Position, true)
		end
	end
	for _, part in ipairs(workspace:GetPartBoundsInRadius(focus, CASTER_RADIUS, overlap)) do
		local character = (part.Parent:IsA("Model") or part.Parent:IsA("Accessory")) and findCharacter(part)
		if character then
			add(character, character:GetPivot().Position, true)
		elseif isCaster(part) then
			add(part, part.Position, false)
		end
	end
	table.sort(list, function(a, b)
		return a.distance < b.distance
	end)
	local entries = {}
	table.clear(self.queue)
	for i = 1, math.min(MAX_SHADOWS, #list) do
		local item = list[i]
		local entry = self.entries[item.key] or {key = item.key, character = item.character, nextUpdate = 0}
		entries[item.key] = entry
		table.insert(self.queue, entry)
	end
	for key, entry in pairs(self.entries) do
		if not entries[key] then
			self:release(entry)
		end
	end
	self.entries = entries
	self.cursor = 1
end

local function casterParts(entry)
	if not entry.character then
		if entry.key:IsDescendantOf(workspace) and isCaster(entry.key) then
			return {entry.key}
		end
		return {}
	end
	local parts = {}
	for _, part in ipairs(entry.key:GetChildren()) do
		if part:IsA("BasePart") and part.Name ~= "HumanoidRootPart" and part.Transparency < 0.5 then
			table.insert(parts, part)
		end
	end
	return parts
end

local function shapePoints(part, sun)
	local frame, half = part.CFrame, part.Size / 2
	local points = {}
	if part.Name == "Head" or (part:IsA("Part") and part.Shape == Enum.PartType.Ball) then
		local side = sun:Cross(math.abs(sun.Y) < 0.9 and Vector3.yAxis or Vector3.xAxis).Unit
		local other = sun:Cross(side)
		local radius = math.min(half.X, half.Y, half.Z)
		for i = 1, 12 do
			local angle = i / 12 * math.pi * 2
			table.insert(points, frame.Position + (side * math.cos(angle) + other * math.sin(angle)) * radius)
		end
		return points
	end
	if part.Parent:IsA("Accessory") then
		half *= 0.7
	end
	for x = -1, 1, 2 do
		for y = -1, 1, 2 do
			for z = -1, 1, 2 do
				table.insert(points, frame:PointToWorldSpace(half * Vector3.new(x, y, z)))
			end
		end
	end
	return points
end

local function cross(o, a, b)
	return (a.X - o.X) * (b.Y - o.Y) - (a.Y - o.Y) * (b.X - o.X)
end

local function convexHull(points)
	table.sort(points, function(a, b)
		if a.X == b.X then
			return a.Y < b.Y
		end
		return a.X < b.X
	end)
	local hull = {}
	for pass = 1, 2 do
		local start = #hull
		for i = 1, #points do
			local point = points[pass == 1 and i or #points - i + 1]
			while #hull >= start + 2 and cross(hull[#hull - 1], hull[#hull], point) <= 0 do
				table.remove(hull)
			end
			table.insert(hull, point)
		end
		table.remove(hull)
	end
	return hull
end

local function fill(mask, hull)
	for y = 0, RESOLUTION - 1 do
		local center = y + 0.5
		local left, right = math.huge, -math.huge
		for i, a in ipairs(hull) do
			local b = hull[i % #hull + 1]
			if (a.Y <= center and b.Y > center) or (b.Y <= center and a.Y > center) then
				local x = a.X + (center - a.Y) / (b.Y - a.Y) * (b.X - a.X)
				left = math.min(left, x)
				right = math.max(right, x)
			end
		end
		if left < right then
			for x = math.max(math.floor(left + 0.5), 0), math.min(math.floor(right - 0.5), RESOLUTION - 1) do
				mask[y * RESOLUTION + x + 1] = 1
			end
		end
	end
end

local function blur(source, target, radius, step, stride)
	local window = radius * 2 + 1
	for line = 0, RESOLUTION - 1 do
		local first = line * stride + 1
		local sum = 0
		for i = 0, radius - 1 do
			sum += source[first + i * step]
		end
		for i = 0, RESOLUTION - 1 do
			if i + radius < RESOLUTION then
				sum += source[first + (i + radius) * step]
			end
			if i - radius - 1 >= 0 then
				sum -= source[first + (i - radius - 1) * step]
			end
			target[first + i * step] = sum / window
		end
	end
end

function Shadows:cast(origin, direction, ignore)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local list = table.clone(ignore)
	for _ = 1, 3 do
		params.FilterDescendantsInstances = list
		local hit = workspace:Raycast(origin, direction, params)
		if not hit then
			return nil
		end
		if hit.Instance:IsA("Terrain") or hit.Instance.Transparency < 0.5 then
			return hit
		end
		table.insert(list, hit.Instance)
	end
	return nil
end

function Shadows:ignoreList(entry)
	local ignore = {self.folder, entry.key}
	for _, player in ipairs(Players:GetPlayers()) do
		if player.Character then
			table.insert(ignore, player.Character)
		end
	end
	return ignore
end

local function faceAxis(part, normal)
	if not part:IsA("Part") or part.Shape ~= Enum.PartType.Block then
		return nil
	end
	local frame = part.CFrame
	local matched, tangent = false, nil
	for _, axis in ipairs({frame.RightVector, frame.UpVector, frame.LookVector}) do
		local amount = math.abs(axis:Dot(normal))
		if amount > 0.99 then
			matched = true
		elseif amount < 0.1 then
			tangent = axis
		end
	end
	return matched and tangent or nil
end

local function canReceive(hit)
	if hit.Instance:IsA("Terrain") then
		return true
	end
	local model = hit.Instance:FindFirstAncestorOfClass("Model")
	if model and model:FindFirstChildOfClass("Humanoid") then
		return false
	end
	return faceAxis(hit.Instance, hit.Normal) ~= nil
end

function Shadows:receivers(entry, center, radius, toLight)
	local ignore = self:ignoreList(entry)
	local side = toLight:Cross(math.abs(toLight.Y) < 0.9 and Vector3.yAxis or Vector3.xAxis).Unit
	local other = toLight:Cross(side)
	local found = {}
	local list = {}
	for i = 0, 8 do
		local offset = Vector3.zero
		if i > 0 then
			local angle = i / 8 * math.pi * 2
			offset = (side * math.cos(angle) + other * math.sin(angle)) * radius
		end
		local start = center + offset + toLight * (i > 0 and radius or 0)
		local hit = self:cast(start, -toLight * MAX_LENGTH, ignore)
		if hit and canReceive(hit) and hit.Normal:Dot(toLight) >= 0.15 and (hit.Position - center):Dot(toLight) <= radius * 0.25 then
			local normal = hit.Normal
			local key = string.format("%d:%d:%d:%d", math.floor(normal.X * 10 + 0.5), math.floor(normal.Y * 10 + 0.5), math.floor(normal.Z * 10 + 0.5), math.floor(hit.Position:Dot(normal) * 5 + 0.5))
			if not found[hit.Instance] then
				found[hit.Instance] = {}
			end
			if not found[hit.Instance][key] and #list < MAX_RECEIVERS then
				found[hit.Instance][key] = true
				table.insert(list, hit)
			end
		end
	end
	return list
end

function Shadows:pickLight(entry, center, radius)
	local best, bestPower, previous, previousPower = nil, 0.05, nil, 0
	for _, light in ipairs(self.lights) do
		local distance = (light.position - center).Magnitude
		if light.part ~= entry.key and distance > radius and distance < light.range then
			local power = math.clamp((1 - distance / light.range) * light.strength * 2, 0, 1)
			if light.dir then
				local cosHalf = math.cos(math.rad(math.clamp(light.angle or 90, 1, 180) / 2))
				local d = (center - light.position).Unit:Dot(light.dir)
				power *= math.clamp((d - cosHalf) / math.max(1 - cosHalf, 0.05) * 2, 0, 1)
			end
			if light.object == entry.lightObject then
				previous, previousPower = light, power
			end
			if power > bestPower then
				best, bestPower = light, power
			end
		end
	end
	if previous and previousPower > 0.05 and previousPower >= bestPower * 0.75 then
		best, bestPower = previous, previousPower
	end
	entry.lightObject = best and best.object
	if not best then
		return nil, 0
	end
	local ignore = self:ignoreList(entry)
	table.insert(ignore, best.part)
	if self:cast(center, best.position - center, ignore) then
		return nil, 0
	end
	return best, bestPower
end

local function receiverBounds(hit, origin, u, v)
	local receiver = hit.Instance
	if not receiver:IsA("Part") or receiver.Shape ~= Enum.PartType.Block then
		return nil
	end
	local frame, half = receiver.CFrame, receiver.Size / 2
	local minU, maxU, minV, maxV = math.huge, -math.huge, math.huge, -math.huge
	for x = -1, 1, 2 do
		for y = -1, 1, 2 do
			for z = -1, 1, 2 do
				local offset = frame:PointToWorldSpace(half * Vector3.new(x, y, z)) - origin
				local a, b = offset:Dot(u), offset:Dot(v)
				minU = math.min(minU, a)
				maxU = math.max(maxU, a)
				minV = math.min(minV, b)
				maxV = math.max(maxV, b)
			end
		end
	end
	return minU, maxU, minV, maxV
end

local function abovePlane(points, origin, normal)
	local heights = table.create(#points)
	local result = {}
	local top = -math.huge
	for i, point in ipairs(points) do
		heights[i] = (point - origin):Dot(normal)
		top = math.max(top, heights[i])
		if heights[i] >= -0.05 then
			table.insert(result, point)
		end
	end
	if top <= 0.1 then
		return nil
	end
	if #result < #points then
		for i = 1, #points do
			for j = i + 1, #points do
				local a, b = heights[i], heights[j]
				if (a < -0.05) ~= (b < -0.05) then
					table.insert(result, points[i]:Lerp(points[j], a / (a - b)))
				end
			end
		end
	end
	return result
end

local function isBuried(part)
	local frame, half = part.CFrame, part.Size / 2
	local covers = {}
	for _, other in ipairs(workspace:GetPartBoundsInBox(frame, part.Size)) do
		if other ~= part and other:IsA("Part") and other.Shape == Enum.PartType.Block and other.Transparency < 0.5 then
			table.insert(covers, other)
		end
	end
	for _, other in ipairs(covers) do
		local limit = other.Size / 2
		local contained = true
		for x = -1, 1, 2 do
			for y = -1, 1, 2 do
				for z = -1, 1, 2 do
					local offset = other.CFrame:PointToObjectSpace(frame:PointToWorldSpace(half * Vector3.new(x, y, z)))
					if math.abs(offset.X) > limit.X + 0.05 or math.abs(offset.Y) > limit.Y + 0.05 or math.abs(offset.Z) > limit.Z + 0.05 then
						contained = false
					end
				end
			end
		end
		if contained then
			return true
		end
	end
	return false
end

function Shadows:shade(entry, center, size, sun)
	if sun.Y <= 0 then
		return 0
	end
	local ignore = self:ignoreList(entry)
	if not entry.character then
		local up = Vector3.new(0, size.Magnitude * 0.05, 0)
		return self:cast(center + up, sun * MAX_LENGTH, ignore) and 1 or 0
	end
	local blocked = 0
	for i = -1, 1 do
		if self:cast(center + Vector3.new(0, size.Y * 0.35 * i, 0), sun * MAX_LENGTH, ignore) then
			blocked += 1
		end
	end
	return blocked / 3
end

function Shadows:darken(character, amount)
	local highlight = self.highlights[character]
	if not highlight or highlight.Parent ~= self.folder then
		if amount <= 0 then
			return
		end
		highlight = Instance.new("Highlight")
		highlight.FillColor = Color3.new(0, 0, 0)
		highlight.FillTransparency = 1
		highlight.OutlineTransparency = 1
		highlight.DepthMode = Enum.HighlightDepthMode.Occluded
		highlight.Adornee = character
		highlight.Parent = self.folder
		self.highlights[character] = highlight
	end
	local target = 1 - SHADE_OPACITY * amount
	highlight.FillTransparency += (target - highlight.FillTransparency) * 0.35
	if amount <= 0 and highlight.FillTransparency > 0.97 then
		highlight:Destroy()
		self.highlights[character] = nil
	end
end

function Shadows:contact(entry, center, size)
	local hit = self:cast(center, Vector3.new(0, -(size.Magnitude / 2 + CONTACT_DISTANCE), 0), self:ignoreList(entry))
	if not hit or hit.Normal.Y < 0.7 or not canReceive(hit) then
		return nil
	end
	local half
	if entry.character then
		half = size.Y / 2
	else
		local frame = entry.key.CFrame
		half = (math.abs(frame.RightVector.Y) * size.X + math.abs(frame.UpVector.Y) * size.Y + math.abs(frame.LookVector.Y) * size.Z) / 2
	end
	local gap = math.max(center.Y - half - hit.Position.Y, 0)
	if gap >= CONTACT_DISTANCE then
		return nil
	end
	return hit, CONTACT_OPACITY * (1 - gap / CONTACT_DISTANCE)
end

function Shadows:paint(slot, parts, hit, toLight, reach, strength, fixedSoftness)
	local normal, origin = hit.Normal, hit.Position
	local u = not hit.Instance:IsA("Terrain") and faceAxis(hit.Instance, normal)
	if not u then
		u = normal:Cross(math.abs(normal.Y) < 0.9 and Vector3.yAxis or Vector3.zAxis).Unit
	end
	local v = normal:Cross(u).Unit
	local shapes = {}
	local minU, maxU, minV, maxV = math.huge, -math.huge, math.huge, -math.huge
	local travel, samples = 0, 0
	for _, part in ipairs(parts) do
		local projected = {}
		local points = abovePlane(shapePoints(part, toLight(part.Position)), origin, normal)
		for _, point in ipairs(points or {}) do
			local direction = toLight(point)
			local facing = direction:Dot(normal)
			local t = facing > 0.03 and math.clamp((point - origin):Dot(normal) / facing, 0, reach) or reach
			local offset = point - direction * t - origin
			local a, b = offset:Dot(u), offset:Dot(v)
			minU = math.min(minU, a)
			maxU = math.max(maxU, a)
			minV = math.min(minV, b)
			maxV = math.max(maxV, b)
			travel += t
			samples += 1
			table.insert(projected, Vector2.new(a, b))
		end
		if #projected > 2 then
			table.insert(shapes, projected)
		end
	end
	if samples == 0 then
		return false
	end
	local softness = fixedSoftness or SOFTNESS + travel / samples * SOFTNESS_PER_STUD
	minU -= softness * 2
	maxU += softness * 2
	minV -= softness * 2
	maxV += softness * 2
	local width, height = maxU - minU, maxV - minV
	if width > 500 or height > 500 then
		return false
	end
	local clipMinU, clipMaxU, clipMinV, clipMaxV = receiverBounds(hit, origin, u, v)
	if clipMinU and (maxU < clipMinU or minU > clipMaxU or maxV < clipMinV or minV > clipMaxV) then
		return false
	end
	local mask, temp = self.mask, self.temp
	for i = 1, RESOLUTION * RESOLUTION do
		mask[i] = 0
	end
	for _, shape in ipairs(shapes) do
		for i, point in ipairs(shape) do
			shape[i] = Vector2.new((point.X - minU) / width * RESOLUTION, (maxV - point.Y) / height * RESOLUTION)
		end
		fill(mask, convexHull(shape))
	end
	local radiusX = math.clamp(math.floor(softness / width * RESOLUTION * 0.7 + 0.5), 1, 10)
	local radiusY = math.clamp(math.floor(softness / height * RESOLUTION * 0.7 + 0.5), 1, 10)
	for _ = 1, 2 do
		blur(mask, temp, radiusX, 1, RESOLUTION)
		blur(temp, mask, radiusY, RESOLUTION, 1)
	end
	local pixels = self.pixels
	for y = 0, RESOLUTION - 1 do
		local b = maxV - (y + 0.5) / RESOLUTION * height
		for x = 0, RESOLUTION - 1 do
			local i = y * RESOLUTION + x
			local value = mask[i + 1]
			if clipMinU then
				local a = minU + (x + 0.5) / RESOLUTION * width
				if a < clipMinU or a > clipMaxU or b < clipMinV or b > clipMaxV then
					value = 0
				end
			end
			if x == 0 or y == 0 or x == RESOLUTION - 1 or y == RESOLUTION - 1 then
				value = 0
			end
			local alpha = math.floor(math.clamp(value * strength, 0, 1) * 255)
			buffer.writeu32(pixels, i * 4, bit32.lshift(alpha, 24))
		end
	end
	slot.image:WritePixelsBuffer(Vector2.zero, Vector2.new(RESOLUTION, RESOLUTION), pixels)
	local position = origin + u * (minU + width / 2) + v * (minV + height / 2) + normal * 0.03
	slot.part.Size = Vector3.new(width, height, 0.02)
	slot.part.CFrame = CFrame.fromMatrix(position, u, v, normal)
	slot.part.Parent = self.folder
	return true
end

function Shadows:draw(entry, sun, sunStrength)
	local parts = casterParts(entry)
	if #parts == 0 or (not entry.character and isBuried(entry.key)) then
		self:release(entry)
		return
	end
	local center, size
	if entry.character then
		local frame, extents = entry.key:GetBoundingBox()
		center, size = frame.Position, extents
	else
		center, size = entry.key.Position, entry.key.Size
	end
	local radius = math.clamp(size.Magnitude / 2, 0.5, 30)
	local light, power = self:pickLight(entry, center, radius)
	local casts = {}
	local shade = entry.character and self:shade(entry, center, size, sun) or 0
	if entry.character then
		self:darken(entry.key, sunStrength > 0 and shade or 0)
	end
	local fadedSun = sunStrength * (1 - power * SUN_FADE) * (1 - shade)
	if fadedSun > 0.02 then
		table.insert(casts, {
			name = "sun",
			strength = fadedSun,
			reach = MAX_LENGTH,
			direction = sun,
			toLight = function()
				return sun
			end,
		})
	end
	if light then
		local source = light.position
		table.insert(casts, {
			name = "light",
			strength = LIGHT_OPACITY * power,
			reach = math.min(light.range, radius * 10),
			direction = (source - center).Unit,
			toLight = function(point)
				return (source - point).Unit
			end,
		})
	end
	local jobs = {}
	local signature = {}
	for _, cast in ipairs(casts) do
		for index, hit in ipairs(self:receivers(entry, center, radius, cast.direction)) do
			table.insert(jobs, {cast = cast, hit = hit, key = cast.name .. index})
			table.insert(signature, table.concat({cast.name, tostring(cast.direction), tostring(math.floor(cast.strength * 25)), tostring(hit.Instance.Name), tostring(hit.Normal), tostring(math.floor(hit.Position:Dot(hit.Normal) * 10))}, ","))
			if not hit.Instance:IsA("Terrain") then
				table.insert(signature, tostring(hit.Instance.CFrame) .. tostring(hit.Instance.Size))
			end
		end
	end
	local contactHit, contactStrength = self:contact(entry, center, size)
	if contactHit then
		local cast = {
			name = "contact",
			strength = contactStrength,
			reach = MAX_LENGTH,
			softness = CONTACT_SOFTNESS,
			toLight = function()
				return Vector3.yAxis
			end,
		}
		table.insert(jobs, {cast = cast, hit = contactHit, key = "contact"})
		table.insert(signature, tostring(contactHit.Position) .. tostring(math.floor(contactStrength * 25)))
	end
	if entry.character then
		for _, part in ipairs(parts) do
			local position, look = part.Position, part.CFrame.LookVector
			table.insert(signature, string.format("%.1f,%.1f,%.1f,%.1f,%.1f", position.X, position.Y, position.Z, look.X, look.Z))
		end
	else
		table.insert(signature, tostring(entry.key.CFrame) .. tostring(entry.key.Size))
	end
	local joined = table.concat(signature, "|")
	if entry.signature == joined then
		return
	end
	entry.signature = joined
	local previous = entry.slots or {}
	local slots = {}
	for _, job in ipairs(jobs) do
		local slot = previous[job.key] or table.remove(self.pool) or self:createSlot()
		previous[job.key] = nil
		if slot then
			if self:paint(slot, parts, job.hit, job.cast.toLight, job.cast.reach, job.cast.strength, job.cast.softness) then
				slots[job.key] = slot
			else
				self:recycle(slot)
			end
		end
	end
	for _, slot in pairs(previous) do
		self:recycle(slot)
	end
	entry.slots = slots
end

function Shadows:step(camera, lights)
	if self.folder.Parent ~= workspace then
		return false
	end
	local sun = Lighting:GetSunDirection()
	local strength = OPACITY * math.clamp((sun.Y - 0.05) * 5, 0, 1)
	if not self.wanted then
		for _, highlight in pairs(self.highlights) do
			highlight:Destroy()
		end
		table.clear(self.highlights)
		for _, entry in pairs(self.entries) do
			self:release(entry)
		end
		return true
	end
	self.lights = lights
	for character, highlight in pairs(self.highlights) do
		if not character:IsDescendantOf(workspace) then
			highlight:Destroy()
			self.highlights[character] = nil
		end
	end
	local now = os.clock()
	if now >= self.nextSelect then
		self.nextSelect = now + 0.5
		self:select(camera)
	end
	for _, entry in ipairs(self.queue) do
		if entry.character and now >= entry.nextUpdate then
			entry.nextUpdate = now + CHARACTER_RATE
			self:draw(entry, sun, strength)
			if os.clock() - now > FRAME_BUDGET then
				return true
			end
		end
	end
	local count = #self.queue
	for _ = 1, math.min(UPDATES_PER_FRAME, count) do
		if os.clock() - now > FRAME_BUDGET then
			break
		end
		self.cursor = self.cursor % count + 1
		local entry = self.queue[self.cursor]
		if not entry.character then
			self:draw(entry, sun, strength)
		end
	end
	return true
end

return Shadows
]=====],
	Reflections = [=====[
local AssetService = game:GetService("AssetService")
local Players = game:GetService("Players")
local Lighting = game:GetService("Lighting")

local overlap = OverlapParams.new()
overlap.MaxParts = 400
local BALL_RES = 40
local MAX_BALLS = 3

local RESOLUTION = 64
local MAX_SURFACES = 5
local MAX_OBJECTS = 24
local SURFACE_RADIUS = 60
local OBJECT_RADIUS = 60
local RATE = 1 / 12
local BLUR = 1
local MATERIALS = {
	[Enum.Material.Metal] = 0.3,
	[Enum.Material.DiamondPlate] = 0.22,
	[Enum.Material.CorrodedMetal] = 0.12,
	[Enum.Material.Foil] = 0.4,
	[Enum.Material.Glass] = 0.3,
	[Enum.Material.Ice] = 0.3,
}

local TEXTURE_SIZE = 64

local textures = {}

local function loadTexture(id)
	if textures[id] ~= nil then
		return textures[id]
	end
	textures[id] = false
	task.spawn(function()
		local ok, result = pcall(function()
			local image = AssetService:CreateEditableImageAsync(Content.fromUri(id))
			local size = image.Size
			local source = image:ReadPixelsBuffer(Vector2.zero, size)
			local small = buffer.create(TEXTURE_SIZE * TEXTURE_SIZE * 4)
			for y = 0, TEXTURE_SIZE - 1 do
				local sy = math.floor(y / TEXTURE_SIZE * size.Y)
				for x = 0, TEXTURE_SIZE - 1 do
					local sx = math.floor(x / TEXTURE_SIZE * size.X)
					buffer.copy(small, (y * TEXTURE_SIZE + x) * 4, source, (sy * size.X + sx) * 4, 4)
				end
			end
			image:Destroy()
			return small
		end)
		if ok then
			textures[id] = result
		else
			warn("[SMShaders] A decal could not be read for reflections: " .. tostring(result))
		end
	end)
	return false
end

local function decalFrame(part, normalId)
	local axis = Vector3.FromNormalId(normalId)
	local up = Vector3.yAxis
	if normalId == Enum.NormalId.Top then
		up = -Vector3.zAxis
	elseif normalId == Enum.NormalId.Bottom then
		up = Vector3.zAxis
	end
	local frame, half = part.CFrame, part.Size / 2
	local right = up:Cross(axis)
	return {
		normal = frame:VectorToWorldSpace(axis),
		center = frame:PointToWorldSpace(axis * half),
		right = frame:VectorToWorldSpace(right),
		up = frame:VectorToWorldSpace(up),
		width = math.abs(right:Dot(part.Size)),
		height = math.abs(up:Dot(part.Size)),
	}
end

local Reflections = {}
Reflections.__index = Reflections

function Reflections.new()
	local folder = Instance.new("Folder")
	folder.Name = "SMFXReflections"
	folder.Archivable = false
	folder.Parent = workspace
	local count = RESOLUTION * RESOLUTION
	local channels = {}
	for i = 1, 4 do
		channels[i] = table.create(count, 0)
	end
	return setmetatable({
		folder = folder,
		slots = {},
		ballSlots = {},
		balls = {},
		surfaces = {},
		channels = channels,
		temp = table.create(count, 0),
		pixels = buffer.create(count * 4),
		nextSelect = 0,
		nextDraw = 0,
		failed = false,
	}, Reflections)
end

function Reflections:destroy()
	for _, slot in ipairs(self.slots) do
		slot.image:Destroy()
		slot.part:Destroy()
	end
	for _, slot in ipairs(self.ballSlots) do
		slot.image:Destroy()
		slot.part:Destroy()
	end
	table.clear(self.ballSlots)
	table.clear(self.slots)
	self.folder:Destroy()
end

function Reflections:slot(index)
	if self.slots[index] then
		return self.slots[index]
	end
	local ok, image = pcall(function()
		return AssetService:CreateEditableImage({Size = Vector2.new(RESOLUTION, RESOLUTION)})
	end)
	if not ok or not image then
		if not self.failed then
			self.failed = true
			warn("[SMShaders] Unable to allocate a reflection image. " .. tostring(image or ""))
		end
		return nil
	end
	local part = Instance.new("Part")
	part.Name = "Reflection"
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.Archivable = false
	local gui = Instance.new("SurfaceGui")
	gui.Face = Enum.NormalId.Back
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(RESOLUTION * 4, RESOLUTION * 4)
	gui.LightInfluence = 0
	local label = Instance.new("ImageLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.ImageContent = Content.fromObject(image)
	label.Parent = gui
	gui.Parent = part
	local slot = {part = part, image = image}
	self.slots[index] = slot
	return slot
end

local function reflectivity(part)
	if part.Transparency >= 0.9 then
		return 0
	end
	local value = MATERIALS[part.Material] or 0
	if part.Reflectance > 0 then
		value = math.max(value, 0.2 + part.Reflectance * 0.6)
	end
	return math.min(value, 0.75)
end

local function findFace(part, eye)
	local frame, half = part.CFrame, part.Size / 2
	local axes = {
		{frame.RightVector, half.X, frame.UpVector, half.Y, frame.LookVector, half.Z},
		{frame.UpVector, half.Y, frame.RightVector, half.X, frame.LookVector, half.Z},
		{frame.LookVector, half.Z, frame.RightVector, half.X, frame.UpVector, half.Y},
	}
	local best, bestArea = nil, 0
	for _, axis in ipairs(axes) do
		local side = (eye - frame.Position):Dot(axis[1]) >= 0 and 1 or -1
		local normal = axis[1] * side
		local center = frame.Position + normal * axis[2]
		local area = axis[4] * axis[6]
		if (eye - center):Dot(normal) > 0.1 and area > bestArea then
			best = {part = part, normal = normal, center = center, u = axis[3], halfU = axis[4], halfV = axis[6]}
			bestArea = area
		end
	end
	if best then
		best.v = best.normal:Cross(best.u)
	end
	return best
end

function Reflections:select(camera)
	local eye = camera.CFrame.Position
	local blocks, balls, seen = {}, {}, {}
	for _, part in ipairs(workspace:GetPartBoundsInRadius(eye, SURFACE_RADIUS, overlap)) do
		if not seen[part] and part:IsA("Part") and reflectivity(part) > 0 then
			seen[part] = true
			local model = part:FindFirstAncestorOfClass("Model")
			if not (model and model:FindFirstChildOfClass("Humanoid")) then
				local offset = part.CFrame:PointToObjectSpace(eye)
				local half = part.Size / 2
				local closest = Vector3.new(math.clamp(offset.X, -half.X, half.X), math.clamp(offset.Y, -half.Y, half.Y), math.clamp(offset.Z, -half.Z, half.Z))
				local item = {part = part, distance = (offset - closest).Magnitude}
				if part.Shape == Enum.PartType.Block then
					table.insert(blocks, item)
				elseif part.Shape == Enum.PartType.Ball then
					table.insert(balls, item)
				end
			end
		end
	end
	local function byDistance(a, b)
		return a.distance < b.distance
	end
	table.sort(blocks, byDistance)
	table.sort(balls, byDistance)
	table.clear(self.surfaces)
	table.clear(self.balls)
	for i = 1, math.min(MAX_SURFACES, #blocks) do
		self.surfaces[i] = blocks[i].part
	end
	for i = 1, math.min(MAX_BALLS, #balls) do
		self.balls[i] = balls[i].part
	end
end

function Reflections:gather(camera)
	local eye = camera.CFrame.Position
	local list, added = {}, {}
	local function add(part)
		if added[part] or part.Name == "HumanoidRootPart" or part.Transparency >= 0.5 then
			return
		end
		added[part] = true
		table.insert(list, {part = part, distance = math.max((part.Position - eye).Magnitude - part.Size.Magnitude / 2, 0)})
	end
	for _, player in ipairs(Players:GetPlayers()) do
		if player.Character then
			for _, part in ipairs(player.Character:GetDescendants()) do
				if part:IsA("BasePart") then
					add(part)
				end
			end
		end
	end
	for _, part in ipairs(workspace:GetPartBoundsInRadius(eye, OBJECT_RADIUS, overlap)) do
		add(part)
	end
	table.sort(list, function(a, b)
		return a.distance < b.distance
	end)
	for i = #list, MAX_OBJECTS + 1, -1 do
		list[i] = nil
	end
	return list
end

local function cross(o, a, b)
	return (a.X - o.X) * (b.Y - o.Y) - (a.Y - o.Y) * (b.X - o.X)
end

local function convexHull(points)
	table.sort(points, function(a, b)
		if a.X == b.X then
			return a.Y < b.Y
		end
		return a.X < b.X
	end)
	local hull = {}
	for pass = 1, 2 do
		local start = #hull
		for i = 1, #points do
			local point = points[pass == 1 and i or #points - i + 1]
			while #hull >= start + 2 and cross(hull[#hull - 1], hull[#hull], point) <= 0 do
				table.remove(hull)
			end
			table.insert(hull, point)
		end
		table.remove(hull)
	end
	return hull
end

local function project(part, face, eye)
	local frame, half = part.CFrame, part.Size / 2
	local eyeHeight = (eye - face.center):Dot(face.normal)
	if eyeHeight <= 0.05 then
		return nil
	end
	local ball = part:IsA("Part") and part.Shape == Enum.PartType.Ball
	local corners, heights = {}, {}
	if ball then
		if (part.Position - face.center):Dot(face.normal) <= 0 then
			return nil
		end
		local view = (part.Position - eye).Unit
		local side = view:Cross(math.abs(view.Y) < 0.9 and Vector3.yAxis or Vector3.xAxis).Unit
		local radius = math.min(half.X, half.Y, half.Z)
		for i = 0, 11 do
			local angle = i / 12 * math.pi * 2
			corners[i + 1] = part.Position + (side * math.cos(angle) + view:Cross(side) * math.sin(angle)) * radius
		end
	else
		for i = 0, 7 do
			corners[i + 1] = frame:PointToWorldSpace(half * Vector3.new(i % 2 * 2 - 1, i // 2 % 2 * 2 - 1, i // 4 * 2 - 1))
		end
	end
	for i, point in ipairs(corners) do
		heights[i] = (point - face.center):Dot(face.normal)
	end
	local points = {}
	local function add(point, height)
		height = math.max(height, 0)
		local mirrored = point - face.normal * (2 * height)
		local hit = eye + (mirrored - eye) * (eyeHeight / (eyeHeight + height))
		local offset = hit - face.center
		table.insert(points, Vector2.new(offset:Dot(face.u), offset:Dot(face.v)))
	end
	for i, point in ipairs(corners) do
		if heights[i] >= 0 then
			add(point, heights[i])
		end
	end
	if not ball then
		for i = 0, 7 do
			for _, bit in ipairs({1, 2, 4}) do
				if bit32.band(i, bit) == 0 then
					local a, b = heights[i + 1], heights[i + bit + 1]
					if (a < 0) ~= (b < 0) then
						add(corners[i + 1]:Lerp(corners[i + bit + 1], a / (a - b)), 0)
					end
				end
			end
		end
	end
	if #points < 3 then
		return nil
	end
	return points
end

local function blur(source, target, step, stride)
	for line = 0, RESOLUTION - 1 do
		local first = line * stride + 1
		for i = 0, RESOLUTION - 1 do
			local index = first + i * step
			local sum = source[index] * 2
			if i >= BLUR then
				sum += source[index - step]
			end
			if i < RESOLUTION - BLUR then
				sum += source[index + step]
			end
			target[index] = sum / 4
		end
	end
end

function Reflections:decals(parts, face, eye, power, minU, maxV, width, height)
	local red, green, blue, alpha = table.unpack(self.channels)
	for _, part in ipairs(parts) do
		for _, decal in ipairs(part:GetChildren()) do
			if decal.ClassName == "Decal" and decal.Transparency < 1 and decal.Texture ~= "" then
				local texture = loadTexture(decal.Texture)
				local side = texture and decalFrame(part, decal.Face)
				if side then
					local opacity = power * (1 - decal.Transparency) / 255
					local tint = decal.Color3
					for y = 0, RESOLUTION - 1 do
						local v = maxV - (y + 0.5) / RESOLUTION * height
						for x = 0, RESOLUTION - 1 do
							local u = minU + (x + 0.5) / RESOLUTION * width
							local point = face.center + face.u * u + face.v * v
							local ray = point - eye
							ray -= face.normal * (2 * ray:Dot(face.normal))
							local approach = ray:Dot(side.normal)
							if approach < -0.001 then
								local t = (side.center - point):Dot(side.normal) / approach
								if t > 0 then
									local offset = point + ray * t - side.center
									local tx = offset:Dot(side.right) / side.width + 0.5
									local ty = 0.5 - offset:Dot(side.up) / side.height
									if tx >= 0 and tx < 1 and ty >= 0 and ty < 1 then
										local at = (math.floor(ty * TEXTURE_SIZE) * TEXTURE_SIZE + math.floor(tx * TEXTURE_SIZE)) * 4
										local a = buffer.readu8(texture, at + 3) * opacity
										local i = y * RESOLUTION + x + 1
										local keep = 1 - a
										red[i] = red[i] * keep + buffer.readu8(texture, at) / 255 * tint.R * a
										green[i] = green[i] * keep + buffer.readu8(texture, at + 1) / 255 * tint.G * a
										blue[i] = blue[i] * keep + buffer.readu8(texture, at + 2) / 255 * tint.B * a
										alpha[i] = alpha[i] * keep + a
									end
								end
							end
						end
					end
				end
			end
		end
	end
end

function Reflections:draw(camera, surface, slot, shared)
	local eye = camera.CFrame.Position
	local face = findFace(surface, eye)
	local power = reflectivity(surface)
	if not face or power <= 0 or surface.Shape ~= Enum.PartType.Block then
		return false
	end
	local shapes = {}
	local minU, maxU, minV, maxV = math.huge, -math.huge, math.huge, -math.huge
	local list = shared
	local eyeHeight = (eye - face.center):Dot(face.normal)
	local reflected = {}
	for i = #list, 1, -1 do
		local part = list[i].part
		local points = part ~= surface and project(part, face, eye)
		if points then
			local lowU, highU, lowV, highV = math.huge, -math.huge, math.huge, -math.huge
			for _, point in ipairs(points) do
				lowU = math.min(lowU, point.X)
				highU = math.max(highU, point.X)
				lowV = math.min(lowV, point.Y)
				highV = math.max(highV, point.Y)
			end
			if highU > -face.halfU and lowU < face.halfU and highV > -face.halfV and lowV < face.halfV then
				minU = math.min(minU, lowU)
				maxU = math.max(maxU, highU)
				minV = math.min(minV, lowV)
				maxV = math.max(maxV, highV)
				local glow = part.Material == Enum.Material.Neon
				table.insert(reflected, part)
				table.insert(shapes, {points = points, color = part.Color, alpha = glow and math.min(power * 2, 1) or power})
			end
		end
	end
	local sun = Lighting:GetSunDirection()
	local facing = sun:Dot(face.normal)
	if sun.Y > 0 and facing > 0.05 and eyeHeight > 0.05 then
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = {self.folder, surface}
		local blocker = workspace:Raycast(face.center + face.normal * 0.3, sun * 500, params)
		if not blocker or blocker.Instance.Transparency >= 0.5 then
			local t = eyeHeight / facing
			local offset = eye + (sun - face.normal * (2 * facing)) * t - face.center
			local cu, cv = offset:Dot(face.u), offset:Dot(face.v)
			local radius = math.clamp(t * 0.07, 0.3, 6)
			if cu > -face.halfU - radius and cu < face.halfU + radius and cv > -face.halfV - radius and cv < face.halfV + radius then
				local disc = {}
				for i = 0, 9 do
					local angle = i / 10 * math.pi * 2
					table.insert(disc, Vector2.new(cu + math.cos(angle) * radius, cv + math.sin(angle) * radius))
				end
				minU, maxU = math.min(minU, cu - radius), math.max(maxU, cu + radius)
				minV, maxV = math.min(minV, cv - radius), math.max(maxV, cv + radius)
				table.insert(shapes, {points = disc, color = Color3.new(1, 1, 1), alpha = math.min(power * 2.2, 0.9)})
			end
		end
	end
	if #shapes == 0 then
		slot.signature = nil
		return false
	end
	local parts = {tostring(surface), tostring(surface.CFrame), tostring(surface.Size), power}
	for _, shape in ipairs(shapes) do
		table.insert(parts, tostring(shape.color))
		for _, point in ipairs(shape.points) do
			table.insert(parts, math.floor(point.X * 8))
			table.insert(parts, math.floor(point.Y * 8))
		end
	end
	local signature = table.concat(parts, ",")
	if slot.signature == signature and slot.part.Parent == self.folder then
		return true
	end
	slot.signature = signature
	minU = math.max(minU - 0.3, -face.halfU)
	maxU = math.min(maxU + 0.3, face.halfU)
	minV = math.max(minV - 0.3, -face.halfV)
	maxV = math.min(maxV + 0.3, face.halfV)
	local width, height = maxU - minU, maxV - minV
	if width < 0.05 or height < 0.05 then
		return false
	end
	local red, green, blue, alpha = table.unpack(self.channels)
	for i = 1, RESOLUTION * RESOLUTION do
		red[i] = 0
		green[i] = 0
		blue[i] = 0
		alpha[i] = 0
	end
	for _, shape in ipairs(shapes) do
		local points = shape.points
		for i, point in ipairs(points) do
			points[i] = Vector2.new((point.X - minU) / width * RESOLUTION, (maxV - point.Y) / height * RESOLUTION)
		end
		local hull = convexHull(points)
		local a = shape.alpha
		local r, g, b = shape.color.R * a, shape.color.G * a, shape.color.B * a
		for y = 0, RESOLUTION - 1 do
			local center = y + 0.5
			local left, right = math.huge, -math.huge
			for i, p in ipairs(hull) do
				local q = hull[i % #hull + 1]
				if (p.Y <= center and q.Y > center) or (q.Y <= center and p.Y > center) then
					local x = p.X + (center - p.Y) / (q.Y - p.Y) * (q.X - p.X)
					left = math.min(left, x)
					right = math.max(right, x)
				end
			end
			if left < right then
				for x = math.max(math.floor(left + 0.5), 0), math.min(math.floor(right - 0.5), RESOLUTION - 1) do
					local i = y * RESOLUTION + x + 1
					red[i] = r
					green[i] = g
					blue[i] = b
					alpha[i] = a
				end
			end
		end
	end
	self:decals(reflected, face, eye, power, minU, maxV, width, height)
	for _, channel in ipairs(self.channels) do
		blur(channel, self.temp, 1, RESOLUTION)
		blur(self.temp, channel, RESOLUTION, 1)
	end
	local pixels = self.pixels
	for i = 1, RESOLUTION * RESOLUTION do
		local a = alpha[i]
		local value = 0
		if a > 0.004 then
			local scale = 255 / a
			value = bit32.bor(
				math.min(math.floor(red[i] * scale), 255),
				bit32.lshift(math.min(math.floor(green[i] * scale), 255), 8),
				bit32.lshift(math.min(math.floor(blue[i] * scale), 255), 16),
				bit32.lshift(math.floor(a * 255), 24)
			)
		end
		buffer.writeu32(pixels, (i - 1) * 4, value)
	end
	slot.image:WritePixelsBuffer(Vector2.zero, Vector2.new(RESOLUTION, RESOLUTION), pixels)
	local position = face.center + face.u * (minU + width / 2) + face.v * (minV + height / 2) + face.normal * 0.045
	slot.part.Size = Vector3.new(width, height, 0.02)
	slot.part.CFrame = CFrame.fromMatrix(position, face.u, face.v, face.normal)
	slot.part.Parent = self.folder
	return true
end

function Reflections:ballSlot(index)
	if self.ballSlots[index] then
		return self.ballSlots[index]
	end
	local ok, image = pcall(function()
		return AssetService:CreateEditableImage({Size = Vector2.new(BALL_RES, BALL_RES)})
	end)
	if not ok or not image then
		return nil
	end
	local part = Instance.new("Part")
	part.Name = "BallReflection"
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.Archivable = false
	local gui = Instance.new("SurfaceGui")
	gui.Face = Enum.NormalId.Back
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(BALL_RES * 4, BALL_RES * 4)
	gui.LightInfluence = 0
	local label = Instance.new("ImageLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.ImageContent = Content.fromObject(image)
	label.Parent = gui
	gui.Parent = part
	local slot = {part = part, image = image, pixels = buffer.create(BALL_RES * BALL_RES * 4)}
	self.ballSlots[index] = slot
	return slot
end

function Reflections:drawBall(camera, part, slot)
	local power = reflectivity(part)
	local eye = camera.CFrame.Position
	local center = part.Position
	local radius = math.min(part.Size.X, part.Size.Y, part.Size.Z) / 2
	local offset = eye - center
	local distance = offset.Magnitude
	if power <= 0 or distance <= radius * 1.2 then
		return false
	end
	local view = offset / distance
	local side = (math.abs(view.Y) < 0.99 and Vector3.yAxis or Vector3.xAxis):Cross(view).Unit
	local up = view:Cross(side)
	slot.part.Size = Vector3.new(radius * 1.9, radius * 1.9, 0.02)
	slot.part.CFrame = CFrame.fromMatrix(center + view * (radius + 0.02), side, up, view)
	slot.part.Parent = self.folder
	local sun = Lighting:GetSunDirection()
	local signature = string.format("%d,%d,%d,%d,%.2f", math.floor(view.X * 20), math.floor(view.Y * 20), math.floor(view.Z * 20), math.floor(sun.Y * 20), power)
	if slot.signature == signature and slot.source == part then
		return true
	end
	slot.signature, slot.source = signature, part
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = {self.folder, part}
	local below = workspace:Raycast(center, Vector3.new(0, -300, 0), params)
	local ground = below and below.Instance.Color or Color3.fromRGB(120, 125, 130)
	local day = math.clamp(sun.Y * 3 + 0.3, 0.15, 1)
	local pixels = slot.pixels
	for y = 0, BALL_RES - 1 do
		local ny = 1 - (y + 0.5) / BALL_RES * 2
		for x = 0, BALL_RES - 1 do
			local nx = (x + 0.5) / BALL_RES * 2 - 1
			local r2 = nx * nx + ny * ny
			local value = 0
			if r2 < 1 then
				local nz = math.sqrt(1 - r2)
				local normal = side * nx + up * ny + view * nz
				local reflected = -view - normal * (2 * (-view):Dot(normal))
				local r, g, b
				if reflected.Y > 0 then
					local k = math.sqrt(reflected.Y)
					r, g, b = 0.75 + (0.37 - 0.75) * k, 0.85 + (0.59 - 0.85) * k, 0.95 + (0.86 - 0.95) * k
				else
					local k = math.min(-reflected.Y * 4, 1)
					r, g, b = 0.75 + (ground.R - 0.75) * k, 0.85 + (ground.G - 0.85) * k, 0.95 + (ground.B - 0.95) * k
				end
				local spec = sun.Y > 0 and math.max(reflected:Dot(sun), 0) ^ 48 or 0
				r, g, b = math.min(r * day + spec, 1), math.min(g * day + spec, 1), math.min(b * day + spec, 1)
				local alpha = math.clamp(power * (0.55 + 1.3 * (1 - nz) ^ 2), 0, 0.85) * math.clamp((1 - math.sqrt(r2)) * 6, 0, 1)
				value = bit32.bor(math.floor(r * 255), bit32.lshift(math.floor(g * 255), 8), bit32.lshift(math.floor(b * 255), 16), bit32.lshift(math.floor(alpha * 255), 24))
			end
			buffer.writeu32(pixels, (y * BALL_RES + x) * 4, value)
		end
	end
	slot.image:WritePixelsBuffer(Vector2.zero, Vector2.new(BALL_RES, BALL_RES), pixels)
	return true
end

function Reflections:step(camera)
	if self.folder.Parent ~= workspace then
		return false
	end
	local now = os.clock()
	if now >= self.nextSelect then
		self.nextSelect = now + 0.5
		self:select(camera)
	end
	if now < self.nextDraw then
		return true
	end
	self.nextDraw = now + RATE
	local shared = self:gather(camera)
	for i = 1, MAX_SURFACES do
		local surface = self.surfaces[i]
		local drawn = false
		if surface and surface:IsDescendantOf(workspace) then
			local slot = self:slot(i)
			drawn = slot ~= nil and self:draw(camera, surface, slot, shared)
		end
		if not drawn and self.slots[i] then
			self.slots[i].part.Parent = nil
		end
	end
	for i = 1, MAX_BALLS do
		local ball = self.balls[i]
		local drawn = false
		if ball and ball:IsDescendantOf(workspace) then
			local slot = self:ballSlot(i)
			drawn = slot ~= nil and self:drawBall(camera, ball, slot)
		end
		if not drawn and self.ballSlots[i] then
			self.ballSlots[i].part.Parent = nil
		end
	end
	return true
end

return Reflections
]=====],
	SurfaceLight = [=====[
local AssetService = game:GetService("AssetService")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")

local RESOLUTION = 48
local MAX_POOLS = 12
local MAX_LIGHTS = 6
local MAX_RECEIVERS = 3
local POOL_STRENGTH = 0.8
local MAX_LINES = 120
local RIM_RADIUS = 50
local RIM_MAX_SIZE = 60
local RIM_THICKNESS = 3
local RIM_STRENGTH = 1
local RIM_CHARACTERS = true
local RIM_RATE = 1 / 20
local BALL_SEGMENTS = 20
local RATE = 1 / 6

local SurfaceLight = {}
SurfaceLight.__index = SurfaceLight

local function overlay(name)
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.Archivable = false
	local gui = Instance.new("SurfaceGui")
	gui.Face = Enum.NormalId.Back
	gui.LightInfluence = 0
	gui.Parent = part
	return part, gui
end

function SurfaceLight.new()
	local folder = Instance.new("Folder")
	folder.Name = "SMFXSurfaceLight"
	folder.Archivable = false
	folder.Parent = workspace
	return setmetatable({
		folder = folder,
		pools = {},
		lines = {},
		used = 0,
		nextRim = 0,
		pixels = buffer.create(RESOLUTION * RESOLUTION * 4),
		nextUpdate = 0,
		failed = false,
	}, SurfaceLight)
end

function SurfaceLight:destroy()
	for _, pool in ipairs(self.pools) do
		pool.image:Destroy()
		pool.part:Destroy()
	end
	for _, line in ipairs(self.lines) do
		line:Destroy()
	end
	self.folder:Destroy()
end

function SurfaceLight:pool(index)
	if self.pools[index] then
		return self.pools[index]
	end
	local ok, image = pcall(function()
		return AssetService:CreateEditableImage({Size = Vector2.new(RESOLUTION, RESOLUTION)})
	end)
	if not ok or not image then
		if not self.failed then
			self.failed = true
			warn("[SMShaders] Unable to allocate a surface light image. " .. tostring(image or ""))
		end
		return nil
	end
	local part, gui = overlay("LightPool")
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(RESOLUTION * 4, RESOLUTION * 4)
	local label = Instance.new("ImageLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.ImageContent = Content.fromObject(image)
	label.Parent = gui
	local pool = {part = part, image = image}
	self.pools[index] = pool
	return pool
end

local function faces(part)
	local frame, half = part.CFrame, part.Size / 2
	local axes = {
		{frame.RightVector, half.X, frame.LookVector, half.Z, half.Y},
		{frame.UpVector, half.Y, frame.RightVector, half.X, half.Z},
		{frame.LookVector, half.Z, frame.RightVector, half.X, half.Y},
	}
	local list = {}
	for _, axis in ipairs(axes) do
		for side = -1, 1, 2 do
			local normal = axis[1] * side
			table.insert(list, {
				normal = normal,
				center = frame.Position + normal * axis[2],
				u = axis[3],
				v = normal:Cross(axis[3]),
				halfU = axis[4],
				halfV = axis[5],
			})
		end
	end
	return list
end

local function isBlock(part)
	return part:IsA("Part") and part.Shape == Enum.PartType.Block and part.Transparency < 0.5 and part.Material ~= Enum.Material.Neon
end

local function facing(part, position)
	local best, bestHeight = nil, 0.05
	for _, face in ipairs(faces(part)) do
		local height = (position - face.center):Dot(face.normal)
		if height > bestHeight then
			best, bestHeight = face, height
		end
	end
	return best, bestHeight
end

function SurfaceLight:paint(pool, face, height, light)
	local range = math.min(light.range, 40)
	local reach = math.sqrt(range * range - height * height)
	local offset = light.position - face.center
	local lu, lv = offset:Dot(face.u), offset:Dot(face.v)
	local minU, maxU = math.max(lu - reach, -face.halfU), math.min(lu + reach, face.halfU)
	local minV, maxV = math.max(lv - reach, -face.halfV), math.min(lv + reach, face.halfV)
	local width, tall = maxU - minU, maxV - minV
	if width < 0.1 or tall < 0.1 then
		return false
	end
	local signature = table.concat({tostring(light.position), tostring(light.color), range, tostring(light.dir), light.angle or 0, light.strength, tostring(face.center), tostring(face.normal), face.halfU, face.halfV}, "|")
	if pool.signature ~= signature then
		pool.signature = signature
		local color = light.color
		local rgb = bit32.bor(
			math.floor(color.R * 255),
			bit32.lshift(math.floor(color.G * 255), 8),
			bit32.lshift(math.floor(color.B * 255), 16)
		)
		local power = POOL_STRENGTH * math.min(light.strength, 1.4) * 255
		for y = 0, RESOLUTION - 1 do
			local dv = maxV - (y + 0.5) / RESOLUTION * tall - lv
			for x = 0, RESOLUTION - 1 do
				local du = minU + (x + 0.5) / RESOLUTION * width - lu
				local distance = math.sqrt(du * du + dv * dv + height * height)
				local fade = math.max(1 - distance / range, 0)
				local lambert = 0.35 + 0.65 * height / math.max(distance, 0.01)
				local cone = 1
				if light.dir then
					local cosHalf = math.cos(math.rad(math.clamp(light.angle or 90, 1, 180) / 2))
					local toPixel = (face.u * du + face.v * dv - face.normal * height).Unit
					cone = math.clamp((toPixel:Dot(light.dir) - cosHalf) / math.max(1 - cosHalf, 0.05) * 2, 0, 1)
				end
				local alpha = math.min(math.floor(fade * fade * lambert * cone * power), 255)
				buffer.writeu32(self.pixels, (y * RESOLUTION + x) * 4, bit32.bor(rgb, bit32.lshift(alpha, 24)))
			end
		end
		pool.image:WritePixelsBuffer(Vector2.zero, Vector2.new(RESOLUTION, RESOLUTION), self.pixels)
	end
	local position = face.center + face.u * (minU + width / 2) + face.v * (minV + tall / 2) + face.normal * 0.015
	pool.part.Size = Vector3.new(width, tall, 0.01)
	pool.part.CFrame = CFrame.fromMatrix(position, face.u, face.v, face.normal)
	pool.part.Parent = self.folder
	return true
end

local function nearest(camera, lights)
	local origin = camera.CFrame.Position
	local list = table.clone(lights)
	table.sort(list, function(a, b)
		return (a.position - origin).Magnitude < (b.position - origin).Magnitude
	end)
	for i = #list, MAX_LIGHTS + 1, -1 do
		list[i] = nil
	end
	return list
end

function SurfaceLight:occluded(light, face, part)
	local offset = light.position - face.center
	local target = face.center + face.u * math.clamp(offset:Dot(face.u), -face.halfU, face.halfU) + face.v * math.clamp(offset:Dot(face.v), -face.halfV, face.halfV) + face.normal * 0.05
	local direction = target - light.position
	if light.dir and direction.Magnitude > 0.01 then
		local cosHalf = math.cos(math.rad(math.clamp(light.angle or 90, 1, 180) / 2))
		if direction.Unit:Dot(light.dir) < cosHalf - 0.15 then
			return true
		end
	end
	if not self.params then
		self.params = RaycastParams.new()
		self.params.FilterType = Enum.RaycastFilterType.Exclude
	end
	self.params.FilterDescendantsInstances = {self.folder, light.part}
	local hit = workspace:Raycast(light.position, direction, self.params)
	return hit ~= nil and hit.Instance ~= part and hit.Instance.Transparency < 0.5
end

function SurfaceLight:updatePools(lights)
	local used = 0
	for _, light in ipairs(lights) do
		local receivers = 0
		for _, part in ipairs(workspace:GetPartBoundsInRadius(light.position, math.min(light.range, 40))) do
			if used >= MAX_POOLS or receivers >= MAX_RECEIVERS then
				break
			end
			if part ~= light.part and isBlock(part) then
				local face, height = facing(part, light.position)
				if face and height < math.min(light.range, 40) and not self:occluded(light, face, part) then
					local pool = self:pool(used + 1)
					if pool and self:paint(pool, face, height, light) then
						used += 1
						receivers += 1
					end
				end
			end
		end
	end
	for i = used + 1, #self.pools do
		self.pools[i].part.Parent = nil
	end
end

function SurfaceLight:line(a, b, color, power)
	if self.used >= MAX_LINES then
		return
	end
	self.used += 1
	local line = self.lines[self.used]
	if not line then
		line = Instance.new("LineHandleAdornment")
		line.Adornee = workspace.Terrain
		line.Thickness = RIM_THICKNESS
		line.Archivable = false
		line.Parent = self.folder
		self.lines[self.used] = line
	end
	line.CFrame = CFrame.lookAt(a, b)
	line.Length = (b - a).Magnitude
	line.Color3 = color
	line.Transparency = 1 - math.min(power, 0.9)
	line.Visible = true
end

local function rimPower(normal, position, view, sun, lights, part)
	local best, color = 0, Color3.new(1, 1, 1)
	if sun.Y > 0 then
		best = math.max(normal:Dot(sun), 0) * (0.25 + 0.75 * math.max(-sun:Dot(view), 0))
	end
	for _, light in ipairs(lights) do
		local offset = light.position - position
		local distance = offset.Magnitude
		if light.part ~= part and distance < light.range and distance > 0.01 then
			local direction = offset / distance
			local value = (1 - distance / light.range) * light.strength * 1.5 * math.max(normal:Dot(direction), 0) * (0.35 + 0.65 * math.max(-direction:Dot(view), 0))
			if value > best then
				best, color = value, light.color
			end
		end
	end
	return best * RIM_STRENGTH, color
end

function SurfaceLight:rimBall(part, eye, sun, lights)
	local center = part.Position
	local radius = math.min(part.Size.X, part.Size.Y, part.Size.Z) / 2
	local offset = eye - center
	local distance = offset.Magnitude
	if distance <= radius * 1.05 then
		return
	end
	local view = offset / distance
	local side = view:Cross(math.abs(view.Y) < 0.9 and Vector3.yAxis or Vector3.xAxis).Unit
	local other = view:Cross(side)
	local middle = center + view * (radius * radius / distance)
	local ring = radius * math.sqrt(1 - (radius / distance) ^ 2) * 1.01
	local function direction(angle)
		return side * math.cos(angle) + other * math.sin(angle)
	end
	for i = 0, BALL_SEGMENTS - 1 do
		local a = i / BALL_SEGMENTS * math.pi * 2
		local b = (i + 1) / BALL_SEGMENTS * math.pi * 2
		local normal = direction((a + b) / 2)
		local power, color = rimPower(normal, center + normal * radius, view, sun, lights, part)
		if power > 0.08 then
			self:line(middle + direction(a) * ring, middle + direction(b) * ring, color, power)
		end
	end
end

function SurfaceLight:rimBox(part, eye, sun, lights)
	local frame, half = part.CFrame, part.Size / 2
	local axes = {frame.RightVector, frame.UpVector, -frame.LookVector}
	local sizes = {half.X, half.Y, half.Z}
	for along = 1, 3 do
		local i, j = along % 3 + 1, (along + 1) % 3 + 1
		for si = -1, 1, 2 do
			for sj = -1, 1, 2 do
				local first, second = axes[i] * si, axes[j] * sj
				local middle = frame.Position + first * sizes[i] + second * sizes[j]
				local firstVisible = (eye - middle):Dot(first) > 0
				local secondVisible = (eye - middle):Dot(second) > 0
				if firstVisible ~= secondVisible then
					local hidden = firstVisible and second or first
					local view = (eye - middle).Unit
					local power, color = rimPower(hidden, middle, view, sun, lights, part)
					if power > 0.08 then
						local reach = axes[along] * sizes[along]
						local lift = (first + second) * 0.01
						self:line(middle - reach + lift, middle + reach + lift, color, power)
					end
				end
			end
		end
	end
end

local rimCache, rimTime = nil, 0

local function rimTargets(camera)
	if rimCache and os.clock() - rimTime < 0.4 then
		return rimCache
	end
	local focus = camera.CFrame.Position
	local list = {}
	local seen = {}
	local function add(part)
		local size = part.Size
		if seen[part] or part.Transparency >= 0.5 or part.Material == Enum.Material.Neon or math.max(size.X, size.Y, size.Z) > RIM_MAX_SIZE then
			return
		end
		seen[part] = true
		table.insert(list, {part = part, distance = (part.Position - focus).Magnitude})
	end
	local characters = {}
	for _, player in ipairs(Players:GetPlayers()) do
		local character = player.Character
		if character then
			characters[character] = true
			if RIM_CHARACTERS then
				for _, part in ipairs(character:GetChildren()) do
					if part:IsA("BasePart") and part.Name ~= "HumanoidRootPart" and part.Name ~= "Head" then
						add(part)
					end
				end
			end
		end
	end
	for _, part in ipairs(workspace:GetPartBoundsInRadius(focus, RIM_RADIUS)) do
		local model = part:FindFirstAncestorOfClass("Model")
		if part:IsA("Part") and (part.Shape == Enum.PartType.Block or part.Shape == Enum.PartType.Ball) and not (model and characters[model]) then
			add(part)
		end
	end
	table.sort(list, function(a, b)
		return a.distance < b.distance
	end)
	rimCache, rimTime = list, os.clock()
	return list
end

function SurfaceLight:updateRim(camera, lights)
	local eye = camera.CFrame.Position
	local sun = Lighting:GetSunDirection()
	self.used = 0
	for _, item in ipairs(rimTargets(camera)) do
		if self.used >= MAX_LINES then
			break
		end
		local part = item.part
		if part:IsA("Part") and part.Shape == Enum.PartType.Ball then
			self:rimBall(part, eye, sun, lights)
		else
			self:rimBox(part, eye, sun, lights)
		end
	end
	for i = self.used + 1, #self.lines do
		self.lines[i].Visible = false
	end
end

function SurfaceLight:step(camera, lights)
	if self.folder.Parent ~= workspace then
		return false
	end
	local now = os.clock()
	if now >= self.nextUpdate then
		self.nextUpdate = now + RATE
		self.nearby = nearest(camera, lights)
		self:updatePools(self.nearby)
	end
	if now >= self.nextRim then
		self.nextRim = now + RIM_RATE
		self:updateRim(camera, self.nearby or {})
	end
	return true
end

return SurfaceLight
]=====],
}
