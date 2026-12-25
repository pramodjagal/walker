--!strict
-- Coastal Race owned-car selector. Uses the existing Wheel Garage vehicle
-- catalogue and server-generated preview cache; selection never grants ownership.
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local hubModules = ReplicatedStorage:WaitForChild("UI"):WaitForChild("UniversalHub")
local Tokens = require(hubModules:WaitForChild("Tokens"))
local AudioBus = require(hubModules:WaitForChild("AudioBus"))
local TweenBus = require(hubModules:WaitForChild("TweenBus"))
local ModalManager = require(script.Parent:WaitForChild("ModalManager"))

local garageFolder = ReplicatedStorage:WaitForChild("FWWheelGarageV1")
local WheelGarageConfig = require(garageFolder:WaitForChild("WheelGarageConfig"))
local garageControl = garageFolder:WaitForChild("Control") :: RemoteEvent

local evFolder = ReplicatedStorage:WaitForChild("FWEventPads", 20)
if not evFolder then return end
local openRE = evFolder:WaitForChild("OpenPicker", 20) :: RemoteEvent?
local summonRE = evFolder:WaitForChild("SummonChosen", 20) :: RemoteEvent?
local cancelRE = evFolder:WaitForChild("CancelPicker", 20) :: RemoteEvent?
if not openRE or not summonRE or not cancelRE then return end

local DARK = Color3.fromRGB(13, 19, 33)
local DARKER = Color3.fromRGB(9, 14, 25)
local PANEL = Color3.fromRGB(19, 29, 45)
local BORDER = Color3.fromRGB(45, 58, 82)
local CYAN = Color3.fromRGB(65, 231, 255)
local GOLD = Color3.fromRGB(245, 194, 66)
local WHITE = Color3.fromRGB(248, 251, 255)
local MUTED = Color3.fromRGB(165, 179, 198)

local function make(className: string, parent: Instance, props: {[string]: any}?): Instance
	local obj = Instance.new(className)
	for key, value in pairs(props or {}) do
		(obj :: any)[key] = value
	end
	obj.Parent = parent
	return obj
end

local function corner(obj: GuiObject, radius: number)
	make("UICorner", obj, {CornerRadius = UDim.new(0, radius)})
end

local function outline(obj: GuiObject, color: Color3, transparency: number, thickness: number?)
	return make("UIStroke", obj, {
		Color = color,
		Transparency = transparency,
		Thickness = thickness or 1,
		ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
	})
end

local function label(parent: Instance, name: string, value: string, position: UDim2, size: UDim2, textSize: number, color: Color3, bold: boolean?)
	return make("TextLabel", parent, {
		Name = name,
		Position = position,
		Size = size,
		BackgroundTransparency = 1,
		Font = bold == false and Enum.Font.GothamMedium or Enum.Font.GothamBold,
		TextSize = textSize,
		TextColor3 = color,
		Text = value,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Center,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}) :: TextLabel
end

local gui = Instance.new("ScreenGui")
gui.Name = "FWEventPadCarPicker"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = false
gui.DisplayOrder = Tokens.DisplayOrders.ModalStack
gui.Enabled = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
pcall(function() gui.ScreenInsets = Enum.ScreenInsets.CoreUISafeInsets end)
gui.Parent = playerGui

local scrim = make("Frame", gui, {
	Name = "Scrim",
	Size = UDim2.fromScale(1, 1),
	BackgroundColor3 = Color3.fromRGB(3, 7, 13),
	-- Keep the full-screen input shield, but never dim the 3D game behind the picker.
	BackgroundTransparency = 1,
	BorderSizePixel = 0,
	Active = true,
}) :: Frame

local card = make("Frame", scrim, {
	Name = "PickerPanel",
	AnchorPoint = Vector2.new(1, 0.5),
	Position = UDim2.new(1, -20, 0.5, 0),
	Size = UDim2.fromOffset(500, 306),
	BackgroundColor3 = DARK,
	BackgroundTransparency = 0.035,
	BorderSizePixel = 0,
	ClipsDescendants = true,
}) :: Frame
local cardConstraint = make("UISizeConstraint", card, {
	MinSize = Vector2.new(220, 204),
	MaxSize = Vector2.new(500, 306),
}) :: UISizeConstraint
corner(card, 14)
outline(card, BORDER, 0.12, 1)

local header = make("Frame", card, {
	Name = "Header",
	Position = UDim2.fromOffset(0, 0),
	Size = UDim2.new(1, 0, 0, 42),
	BackgroundColor3 = DARKER,
	BackgroundTransparency = 0.12,
	BorderSizePixel = 0,
}) :: Frame
local titleLbl = label(header, "Title", "SELECT VEHICLE", UDim2.fromOffset(18, 0), UDim2.new(1, -68, 1, 0), 15, WHITE, true)

local closeBtn = make("TextButton", header, {
	Name = "Close",
	AnchorPoint = Vector2.new(1, 0.5),
	Position = UDim2.new(1, -12, 0.5, 0),
	Size = UDim2.fromOffset(28, 28),
	BackgroundColor3 = PANEL,
	BorderSizePixel = 0,
	Font = Enum.Font.GothamBold,
	TextSize = 16,
	TextColor3 = WHITE,
	Text = "×",
	AutoButtonColor = true,
}) :: TextButton
corner(closeBtn, 8)
outline(closeBtn, BORDER, 0.2, 1)
TweenBus.BindTapScale(closeBtn)

local content = make("Frame", card, {
	Name = "Content",
	Position = UDim2.fromOffset(14, 49),
	Size = UDim2.new(1, -28, 1, -90),
	BackgroundTransparency = 1,
}) :: Frame

local listPanel = make("Frame", content, {
	Name = "OwnedCarsPanel",
	BackgroundTransparency = 1,
	BorderSizePixel = 0,
}) :: Frame
local listHeading = label(listPanel, "Heading", "OWNED CARS (0)", UDim2.fromOffset(4, 0), UDim2.new(1, -8, 0, 17), 10, CYAN, true)
local headingRule = make("Frame", listPanel, {
	Name = "HeadingRule",
	Position = UDim2.fromOffset(4, 24),
	Size = UDim2.new(1, -8, 0, 1),
	BackgroundColor3 = BORDER,
	BackgroundTransparency = 0.28,
	BorderSizePixel = 0,
})

local list = make("ScrollingFrame", listPanel, {
	Name = "OwnedCarsCarousel",
	Position = UDim2.fromOffset(0, 30),
	Size = UDim2.new(1, 0, 1, -30),
	BackgroundTransparency = 1,
	BorderSizePixel = 0,
	ScrollingDirection = Enum.ScrollingDirection.X,
	ScrollBarThickness = 0,
	ScrollBarImageTransparency = 1,
	ScrollBarImageColor3 = CYAN,
	AutomaticCanvasSize = Enum.AutomaticSize.None,
	CanvasSize = UDim2.new(0, 0, 0, 0),
	ElasticBehavior = Enum.ElasticBehavior.WhenScrollable,
	ClipsDescendants = true,
}) :: ScrollingFrame
local listLayout = make("UIListLayout", list, {
	FillDirection = Enum.FillDirection.Horizontal,
	HorizontalAlignment = Enum.HorizontalAlignment.Left,
	VerticalAlignment = Enum.VerticalAlignment.Center,
	Padding = UDim.new(0, 10),
	SortOrder = Enum.SortOrder.LayoutOrder,
})
local listPadding = make("UIPadding", list, {
	PaddingLeft = UDim.new(0, 8),
	PaddingRight = UDim.new(0, 8),
})
local emptyState = label(listPanel, "EmptyState", "NO OWNED VEHICLES FOUND\nOpen Wheel Garage to check your vehicle ownership.", UDim2.fromScale(0.5, 0.58), UDim2.new(0.8, 0, 0, 48), 11, MUTED, true)
emptyState.AnchorPoint = Vector2.new(0.5, 0.5)
emptyState.TextXAlignment = Enum.TextXAlignment.Center
emptyState.TextYAlignment = Enum.TextYAlignment.Center
emptyState.TextWrapped = true
emptyState.Visible = false

local footer = make("Frame", card, {
	Name = "Footer",
	AnchorPoint = Vector2.new(0, 1),
	Position = UDim2.new(0, 0, 1, 0),
	Size = UDim2.new(1, 0, 0, 34),
	BackgroundColor3 = DARKER,
	BackgroundTransparency = 0.12,
	BorderSizePixel = 0,
}) :: Frame
local footerRule = make("Frame", footer, {
	Name = "FooterRule",
	Position = UDim2.fromOffset(0, 0),
	Size = UDim2.new(1, 0, 0, 1),
	BackgroundColor3 = BORDER,
	BackgroundTransparency = 0.35,
	BorderSizePixel = 0,
})
local footerHint = label(footer, "FooterHint", "Closing uses your Default car.", UDim2.fromOffset(12, 0), UDim2.new(1, -24, 1, 0), 9, MUTED, false)
footerHint.TextXAlignment = Enum.TextXAlignment.Center

playerGui:SetAttribute("FWCoastalRaceCarPickerOpen", false)

local activeEventId = ""
local activePurpose = ""
local activeDefaultVehicleId = ""
local selectedVehicleId = ""
local ownedIds: {string} = {}
local rowWidgets: {[string]: {
	Button: Frame,
	Stroke: UIStroke,
	Preview: ViewportFrame,
	NameLabel: TextLabel,
	EquippedTag: TextButton,
	DefaultTag: TextLabel,
	SelectButton: TextButton,
	WorldModel: WorldModel,
	Camera: Camera,
	PreviewHint: TextLabel,
	PreviewClone: Model?,
}} = {}
local boundCache: Folder? = nil
local previewRequestGeneration = 0

local function clearPreview()
	previewRequestGeneration += 1
	for _, widgets in pairs(rowWidgets) do
		if widgets.PreviewClone then
			widgets.PreviewClone:Destroy()
			widgets.PreviewClone = nil
		end
		for _, child in ipairs(widgets.WorldModel:GetChildren()) do child:Destroy() end
		widgets.PreviewHint.Visible = true
		widgets.PreviewHint.Text = "VEHICLE PREVIEW"
	end
	garageControl:FireServer("ClearPreview")
end

local function getSpec(vehicleId: string): any
	if WheelGarageConfig and type(WheelGarageConfig.getVehicleSpec) == "function" then
		local ok, spec = pcall(WheelGarageConfig.getVehicleSpec, vehicleId)
		if ok then return spec end
	end
	return nil
end

local function mountCardPreview(source: Model, vehicleId: string, widgets)
	if not widgets or not widgets.WorldModel.Parent then return end
	if widgets.PreviewClone then widgets.PreviewClone:Destroy(); widgets.PreviewClone = nil end
	local ok, clone = pcall(function() return source:Clone() end)
	if not ok or not clone then widgets.PreviewHint.Text = "PREVIEW UNAVAILABLE"; return end

	-- Preview clones are display-only. Strip scripts, physics controllers and
	-- fully invisible collision helpers so they cannot inflate the camera bounds.
	for _, descendant in ipairs(clone:GetDescendants()) do
		if descendant:IsA("LuaSourceContainer") or descendant:IsA("LayerCollector")
			or descendant:IsA("Sound") or descendant:IsA("ProximityPrompt")
			or descendant:IsA("Constraint") or descendant:IsA("BodyMover")
			or descendant:IsA("RemoteEvent") or descendant:IsA("RemoteFunction")
			or descendant:IsA("BindableEvent") or descendant:IsA("BindableFunction") then
			descendant:Destroy()
		elseif descendant:IsA("BasePart") then
			if descendant.Transparency >= 0.98 or descendant.LocalTransparencyModifier >= 0.98 then
				descendant:Destroy()
			else
				descendant.Anchored = true
				descendant.CanCollide = false
				descendant.CanTouch = false
				descendant.CanQuery = false
				descendant.CastShadow = false
			end
		end
	end

	local boundsOk, boundsCf, boundsSize = pcall(function() return clone:GetBoundingBox() end)
	if not boundsOk or not boundsSize or boundsSize.Magnitude < 0.1 then
		clone:Destroy()
		widgets.PreviewHint.Text = "PREVIEW UNAVAILABLE"
		return
	end

	-- Centre the visible car and rest it just above the invisible viewport floor.
	local shift = Vector3.new(
		-boundsCf.Position.X,
		-(boundsCf.Position.Y - boundsSize.Y * 0.5) + 0.04,
		-boundsCf.Position.Z
	)
	clone:PivotTo(clone:GetPivot() + shift)
	clone.Parent = widgets.WorldModel
	widgets.PreviewClone = clone

	local _, size = clone:GetBoundingBox()
	local fov = math.rad(widgets.Camera.FieldOfView)
	local aspect = math.max(widgets.Preview.AbsoluteSize.X / math.max(1, widgets.Preview.AbsoluteSize.Y), 1)
	local horizontalFov = 2 * math.atan(math.tan(fov * 0.5) * aspect)
	local horizontalRadius = math.sqrt(size.X * size.X + size.Z * size.Z) * 0.5
	local verticalDistance = (size.Y * 0.5) / math.max(0.01, math.tan(fov * 0.5))
	local horizontalDistance = horizontalRadius / math.max(0.01, math.tan(horizontalFov * 0.5))
	local distance = math.max(verticalDistance, horizontalDistance, 4) * 1.04
	local target = Vector3.new(0, math.max(0.5, size.Y * 0.48), 0)
	local viewDirection = Vector3.new(0.68, 0.30, 1).Unit
	widgets.Camera.CFrame = CFrame.lookAt(target + viewDirection * distance, target)
	widgets.PreviewHint.Visible = false
end

local function bindPreviewCache(cache: Folder)
	if boundCache == cache then return end
	boundCache = cache
	cache.ChildAdded:Connect(function(child)
		if not child:IsA("Model") then return end
		local id = tostring(child:GetAttribute("FWPreviewVehId") or child.Name)
		local widgets = rowWidgets[id]
		if widgets then mountCardPreview(child, id, widgets) end
	end)
	for _, child in ipairs(cache:GetChildren()) do
		if child:IsA("Model") then
			local id = tostring(child:GetAttribute("FWPreviewVehId") or child.Name)
			local widgets = rowWidgets[id]
			if widgets then mountCardPreview(child, id, widgets) end
		end
	end
end

playerGui.ChildAdded:Connect(function(child)
	if child.Name == "WheelGaragePreviewCache" and child:IsA("Folder") then bindPreviewCache(child) end
end)
local existingCache = playerGui:FindFirstChild("WheelGaragePreviewCache")
if existingCache and existingCache:IsA("Folder") then bindPreviewCache(existingCache) end

local function refreshRows()
	for id, widgets in pairs(rowWidgets) do
		local isDefault = id == activeDefaultVehicleId
		widgets.Button.BackgroundColor3 = isDefault and Color3.fromRGB(28, 48, 66) or PANEL
		widgets.Stroke.Color = isDefault and CYAN or BORDER
		widgets.Stroke.Transparency = isDefault and 0.04 or 0.42
		widgets.Stroke.Thickness = isDefault and 1.8 or 1
		widgets.EquippedTag.Visible = isDefault
		widgets.DefaultTag.Visible = isDefault
		widgets.SelectButton.Visible = not isDefault
	end
end

local function confirmVehicle(vehicleId: string)
	if activeEventId == "" or not table.find(ownedIds, vehicleId) then return end
	local eventId = activeEventId
	local keepDashboardHidden = eventId == "CoastalRace" and activePurpose == "QueueChange"
	gui.Enabled = false
	ModalManager.Pop("FWEventPadCarPicker")
	clearPreview()
	playerGui:SetAttribute("FWCoastalRaceCarPickerOpen", keepDashboardHidden)
	summonRE:FireServer(eventId, vehicleId)
	activeEventId = ""
	activePurpose = ""
	AudioBus.Play("ui_action_confirm")
end

local function clearRows()
	for _, child in ipairs(list:GetChildren()) do
		if child:IsA("Frame") or child:IsA("TextButton") then child:Destroy() end
	end
	list.CanvasPosition = Vector2.zero
	table.clear(rowWidgets)
end

local function buildRows()
	clearRows()
	listHeading.Text = string.format("OWNED CARS (%d)", #ownedIds)
	emptyState.Visible = #ownedIds == 0
	for index, vehicleId in ipairs(ownedIds) do
		local spec = getSpec(vehicleId)
		local vehicleName = spec and tostring(spec.Name or vehicleId) or vehicleId
		local row = make("Frame", list, {
			Name = "Car_" .. vehicleId,
			LayoutOrder = index,
			Size = UDim2.fromOffset(145, 164),
			BackgroundColor3 = PANEL,
			BackgroundTransparency = 0.03,
			BorderSizePixel = 0,
			ClipsDescendants = true,
		}) :: Frame
		corner(row, 12)
		local rowStroke = outline(row, BORDER, 0.42, 1) :: UIStroke

		-- Transparent viewport: the 3D vehicle is rendered directly over the card.
		local preview = make("ViewportFrame", row, {
			Name = "CarPreview",
			Position = UDim2.fromOffset(7, 18),
			Size = UDim2.new(1, -14, 0, 78),
			BackgroundTransparency = 1,
			BorderSizePixel = 0,
			Ambient = Color3.fromRGB(190, 198, 210),
			LightColor = Color3.fromRGB(255, 249, 235),
			LightDirection = Vector3.new(-0.45, -0.8, -0.55),
		}) :: ViewportFrame
		local previewWorld = make("WorldModel", preview, {Name = "PreviewWorld"}) :: WorldModel
		local camera = make("Camera", preview, {Name = "PreviewCamera", FieldOfView = 32}) :: Camera
		preview.CurrentCamera = camera
		local previewHint = label(preview, "PreviewHint", "LOADING", UDim2.fromScale(0.5, 0.5), UDim2.new(1, -12, 0, 18), 7, MUTED, true)
		previewHint.AnchorPoint = Vector2.new(0.5, 0.5)
		previewHint.TextXAlignment = Enum.TextXAlignment.Center
		previewHint.BackgroundTransparency = 1

		local nameLabel = label(row, "CarName", vehicleName, UDim2.fromOffset(6, 100), UDim2.new(1, -12, 0, 20), 11, WHITE, true)
		nameLabel.TextXAlignment = Enum.TextXAlignment.Center
		nameLabel.TextTruncate = Enum.TextTruncate.AtEnd

		local selectButton = make("TextButton", row, {
			Name = "SelectVehicle",
			AnchorPoint = Vector2.new(0.5, 0),
			Position = UDim2.new(0.5, 0, 1, -38),
			Size = UDim2.fromOffset(121, 28),
			BackgroundColor3 = Color3.fromRGB(54, 71, 94),
			BorderSizePixel = 0,
			Font = Enum.Font.GothamBold,
			Text = "Select",
			TextSize = 10,
			TextColor3 = WHITE,
			AutoButtonColor = true,
			Visible = true,
		}) :: TextButton
		corner(selectButton, 7)
		outline(selectButton, Color3.fromRGB(91, 111, 138), 0.35, 1)
		TweenBus.BindTapScale(selectButton)

		local equippedTag = make("TextButton", row, {
			Name = "EquippedTag",
			AnchorPoint = Vector2.new(0.5, 0),
			Position = UDim2.new(0.5, 0, 0, 136),
			Size = UDim2.new(1, -16, 0, 20),
			BackgroundTransparency = 1,
			BorderSizePixel = 0,
			Font = Enum.Font.GothamBold,
			Text = "EQUIPPED",
			AutoButtonColor = false,
			TextSize = 11,
			TextColor3 = Color3.fromRGB(65, 221, 155),
			Visible = false,
			ZIndex = 5,
		}) :: TextLabel

		local defaultTag = make("TextLabel", row, {
			Name = "DefaultTag",
			Position = UDim2.fromOffset(7, 7),
			Size = UDim2.fromOffset(52, 16),
			BackgroundColor3 = Color3.fromRGB(245, 194, 66),
			BorderSizePixel = 0,
			Font = Enum.Font.GothamBold,
			Text = "DEFAULT",
			TextSize = 8,
			TextColor3 = Color3.fromRGB(48, 39, 20),
			Visible = false,
			ZIndex = 5,
		}) :: TextLabel
		corner(defaultTag, 5)

		rowWidgets[vehicleId] = {
			Button = row,
			Stroke = rowStroke,
			Preview = preview,
			NameLabel = nameLabel,
			EquippedTag = equippedTag,
			DefaultTag = defaultTag,
			SelectButton = selectButton,
			WorldModel = previewWorld,
			Camera = camera,
			PreviewHint = previewHint,
			PreviewClone = nil,
		}
		selectButton.Activated:Connect(function()
			AudioBus.Play("ui_action_confirm")
			confirmVehicle(vehicleId)
		end)
		equippedTag.Activated:Connect(function()
			AudioBus.Play("ui_action_confirm")
			confirmVehicle(vehicleId)
		end)
	end
	refreshRows()
end

local function requestPickerPreviews()
	if #ownedIds == 0 then return end
	previewRequestGeneration += 1
	local generation = previewRequestGeneration
	local requestIds = {}
	local function addPreviewId(vehicleId)
		if vehicleId ~= "" and table.find(ownedIds, vehicleId) and not table.find(requestIds, vehicleId)
			and #requestIds < 8 then
			table.insert(requestIds, vehicleId)
		end
	end
	addPreviewId(selectedVehicleId)
	addPreviewId(activeDefaultVehicleId)
	for _, vehicleId in ipairs(ownedIds) do
		addPreviewId(vehicleId)
	end
	garageControl:FireServer("RequestPickerPreviews", requestIds)
	task.delay(0.9, function()
		if generation ~= previewRequestGeneration then return end
		local cache = playerGui:FindFirstChild("WheelGaragePreviewCache")
		if cache and cache:IsA("Folder") then bindPreviewCache(cache) end
		for _, widgets in pairs(rowWidgets) do
			if not widgets.PreviewClone then widgets.PreviewHint.Text = "PREVIEW UNAVAILABLE" end
		end
	end)
end

local function layoutResponsive()
	listPanel.Position = UDim2.fromOffset(0, 0)
	listPanel.Size = UDim2.new(1, 0, 1, 0)
	local viewportSize = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or Vector2.new(1280, 720)
	local width = math.max(220, math.min(500, viewportSize.X - 24))
	local height = math.max(204, math.min(306, viewportSize.Y - 20))
	local narrow = viewportSize.X < 620
	card.AnchorPoint = narrow and Vector2.new(0.5, 0.5) or Vector2.new(1, 0.5)
	card.Position = narrow and UDim2.new(0.5, 0, 0.5, 0) or UDim2.new(1, -20, 0.5, 0)
	cardConstraint.MinSize = Vector2.new(math.min(220, width), math.min(204, height))
	cardConstraint.MaxSize = Vector2.new(500, 306)
	local targetSize = UDim2.fromOffset(width, height)
	if card.Size ~= targetSize then card.Size = targetSize end

	local compact = viewportSize.X < 380
	local cardGap = 10
	local cardWidth = math.clamp(math.floor((list.AbsoluteSize.X - 36) / 3), compact and 78 or 92, 145)
	local cardHeight = math.clamp(list.AbsoluteSize.Y - 24, 104, 162)
	local previewHeight = math.max(48, cardHeight - 84)
	for _, widgets in pairs(rowWidgets) do
		widgets.Button.Size = UDim2.fromOffset(cardWidth, cardHeight)
		widgets.Preview.Position = UDim2.fromOffset(7, 18)
		widgets.Preview.Size = UDim2.new(1, -14, 0, previewHeight)
		widgets.NameLabel.Position = UDim2.fromOffset(6, previewHeight + 22)
		widgets.NameLabel.Size = UDim2.new(1, -12, 0, 20)
		widgets.NameLabel.TextSize = compact and 9 or 11
		widgets.SelectButton.Position = UDim2.new(0.5, 0, 1, -38)
		widgets.SelectButton.Size = UDim2.new(1, -24, 0, 28)
		widgets.SelectButton.TextSize = compact and 9 or 10
		widgets.EquippedTag.Position = UDim2.new(0.5, 0, 1, -29)
		widgets.EquippedTag.Size = UDim2.new(1, -16, 0, 20)
		widgets.EquippedTag.TextSize = compact and 9 or 11
	end
	local contentWidth = 16 + (#ownedIds * cardWidth) + (math.max(0, #ownedIds - 1) * cardGap)
	list.CanvasSize = UDim2.fromOffset(contentWidth, 0)
	list.CanvasPosition = Vector2.new(
		math.clamp(list.CanvasPosition.X, 0, math.max(0, list.CanvasSize.X.Offset - list.AbsoluteSize.X)),
		0
	)
end

card:GetPropertyChangedSignal("AbsoluteSize"):Connect(layoutResponsive)
local pickerCameraConnection: RBXScriptConnection? = nil
local function bindPickerCamera()
	if pickerCameraConnection then pickerCameraConnection:Disconnect(); pickerCameraConnection = nil end
	local camera = workspace.CurrentCamera
	if camera then
		pickerCameraConnection = camera:GetPropertyChangedSignal("ViewportSize"):Connect(layoutResponsive)
	end
	layoutResponsive()
end
workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(bindPickerCamera)
bindPickerCamera()

local function closePicker()
	local eventId = activeEventId
	local purpose = activePurpose
	gui.Enabled = false
	ModalManager.Pop("FWEventPadCarPicker")
	clearPreview()
	playerGui:SetAttribute("FWCoastalRaceCarPickerOpen", false)
	if eventId == "CoastalRace" and purpose == "RaceInvitation"
		and player:GetAttribute("FWCoastalRaceCarSelectionPending") == true
		and activeDefaultVehicleId ~= "" then
		-- Invitation registration already exists. Closing selects the default.
		summonRE:FireServer(eventId, activeDefaultVehicleId)
	elseif eventId == "CoastalRace" and purpose == "QueueChange" then
		-- Cancel only the optional car-change prompt, never the queue entry.
		cancelRE:FireServer(eventId)
	elseif eventId == "CoastalRace" and (purpose == "HostRace" or purpose == "JoinRace") then
		if activeDefaultVehicleId ~= "" then summonRE:FireServer(eventId, activeDefaultVehicleId) end
	end
	activeEventId = ""
	activePurpose = ""
end

closeBtn.Activated:Connect(function()
	AudioBus.Play("ui_drawer_close")
	closePicker()
end)

openRE.OnClientEvent:Connect(function(eventId: string, purpose: string?)
	local incomingEventId = tostring(eventId or "")
	local incomingPurpose = tostring(purpose or "")
	if incomingEventId == "CoastalRace" and incomingPurpose == "DashboardResume" then
		gui.Enabled = false
		playerGui:SetAttribute("FWCoastalRaceCarPickerOpen", false)
		return
	end
	activeEventId = incomingEventId
	activePurpose = incomingPurpose
	if activeEventId == "CoastalRace" and activePurpose == "Close" then
		playerGui:SetAttribute("FWCoastalRaceCarPickerOpen", false)
		gui.Enabled = false
		ModalManager.Pop("FWEventPadCarPicker")
		clearPreview()
		activeEventId = ""
		activePurpose = ""
		return
	end

	playerGui:SetAttribute("FWCoastalRaceCarPickerOpen", activeEventId == "CoastalRace")

	if activeEventId == "CarBomb" then
		titleLbl.Text = "CAR BOMB / SELECT VEHICLE"
	else
		titleLbl.Text = "SELECT VEHICLE"
	end

	local defaultId = tostring(player:GetAttribute("FWDefaultVehicleId") or WheelGarageConfig.StarterVehicleId or "buggy_starter")
	activeDefaultVehicleId = defaultId
	local csv = tostring(player:GetAttribute("FWOwnedVehiclesCsv") or "")
	local ids: {string} = {}
	local seen: {[string]: boolean} = {}
	for id in string.gmatch(csv, "[^,]+") do
		id = string.gsub(id, "^%s*(.-)%s*$", "%1")
		if id ~= "" and not seen[id] and getSpec(id) then
			seen[id] = true
			table.insert(ids, id)
		end
	end
	-- Only the server-owned CSV is authoritative; never inject an unverified default ID.
	ownedIds = ids
	if #ownedIds == 0 then
		selectedVehicleId = ""
		buildRows()
	else
		local preferred = tostring(player:GetAttribute("FWCoastalRaceSelectedVehicleId") or "")
		if activePurpose ~= "QueueChange" or not table.find(ownedIds, preferred) then preferred = defaultId end
		if not table.find(ownedIds, preferred) then preferred = ownedIds[1] end
		selectedVehicleId = preferred
		buildRows()
		refreshRows()
		requestPickerPreviews()
	end

	footerHint.Text = activePurpose == "QueueChange"
		and "Close keeps your current car and place."
		or "Closing uses your Default car."
	list.CanvasPosition = Vector2.zero
	gui.Enabled = true
	layoutResponsive()
	ModalManager.Push("FWEventPadCarPicker", closePicker)
	AudioBus.Play("ui_drawer_open")
end)

return
