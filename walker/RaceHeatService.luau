--!strict
-- CoastalRace/Services/RaceHeatService
-- Server-authoritative heat lifecycle and ordered route progression.
--
-- The route manifest is built from the generated CoastalRace route models:
-- Workspace/<RootName>/Segments/Segment_*/RoadSurface/Tar. OrderIndex and
-- segment geometry attributes are authoritative; alphabetical names are not.
-- The adapter supplies actual server-side vehicle position/velocity samples.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Heat = {}
Heat.ImplementationStatus = "SOURCE_IMPLEMENTED_NOT_STUDIO_VERIFIED"

type RouteSegment = {
	OrderIndex: number,
	SegmentId: number,
	SectorIndex: any,
	SectorName: any,
	SegmentLength: number,
	RoadWidth: number,
	IsCheckpoint: boolean,
	IsStartFinish: boolean,
	RouteVersion: any,
	Model: Model,
	Tar: BasePart,
	GateFrame: CFrame,
	GateNormal: Vector3,
}
type RacerEntry = {
	UserId: number,
	Player: Player?,
	[string]: any,
}
type RacerState = {
	Entry: RacerEntry,
	FinishElapsed: number?,
	TerminalResult: any?,
	Status: string?,
	[string]: any,
}
type GateCrossingEvent = {
	T: number,
	OrderIndex: number,
	Direction: string,
	Position: Vector3,
	SegmentId: number,
}

local IDLE = "Idle"
local PREPARED = "Prepared"
local RACING = "Racing"
local ENDED = "Ended"

local settings: any = nil
local config: any = nil
local routeConfig: any = nil
local validation: any = nil
local registration: any = nil
local route: {RouteSegment} = {}
local gateByOrder: {[number]: RouteSegment} = {}
local racers: {[number]: RacerState} = {}
local racerOrder: {RacerState} = {}
local recoveryNextAllowed: {[number]: number} = {}
local heartbeatConnection: RBXScriptConnection? = nil
local state = IDLE
local raceId: string? = nil
local raceStartedAt = 0
local firstFinishDeadline: number? = nil
local hardDeadline = math.huge
local function effectiveDeadline(): number
	return math.min(hardDeadline, firstFinishDeadline or math.huge)
end
local sampleAccumulator = 0
local ending = false
local terminalCommitCount = 0
local checkpoints: {number} = {}
local stationByOrder: {[number]: number} = {}
local trackCells: {[string]: {BasePart}} = {}
local roadCells: {[string]: {RouteSegment}} = {}
local trackLength = 0
local CELL = 128
local nextStandingsAt = 0

local function finite(value: any): boolean
	return type(value) == "number"
		and value == value
		and value > -math.huge
		and value < math.huge
end

local function positiveInteger(value: any): boolean
	return finite(value) and value >= 1 and value % 1 == 0
end

-- StudioTestService simulated clients use zero/negative UserIds.
-- Permit those synthetic integer identities only inside Studio; live servers
-- continue to require a real positive Roblox UserId.
local function validParticipantId(value: any): boolean
	if positiveInteger(value) then return true end
	return finite(value) and value <= 0 and value % 1 == 0 and RunService:IsStudio()
end

local function isVector3(value: any): boolean
	return typeof(value) == "Vector3"
		and finite(value.X)
		and finite(value.Y)
		and finite(value.Z)
end

local function safeCall(callback: any, ...: any): (boolean, any, any?)
	if type(callback) ~= "function" then
		return true, nil
	end
	local ok, first, second = pcall(callback, ...)
	if not ok then
		warn("[CoastalRaceHeat] Callback failed: " .. tostring(first))
		return false, first
	end
	return true, first, second
end

local function clockNow(): number
	local callback = settings and settings.Clock
	if type(callback) == "function" then
		local ok, value = pcall(callback)
		if ok and finite(value) then
			return value
		end
	end
	return os.clock()
end

local function epochNow(): number
	local callback = settings and settings.EpochClock
	if type(callback) == "function" then
		local ok, value = pcall(callback)
		if ok and finite(value) then
			return value
		end
	end
	return DateTime.now().UnixTimestamp
end

local function previousOrder(order: number): number
	if order <= 1 then
		return #route
	end
	return order - 1
end

type RouteManifestSummary = {
	RootName: string,
	RouteId: string,
	SegmentCount: number,
	TotalLength: number,
	OriginOrderIndex: number,
	StartFinishMarkerCount: number,
	StartFinishMarkerOrderIndex: number?,
}

local function buildRouteManifest(): (boolean, RouteManifestSummary | string)
	local workspaceRoot = workspace:FindFirstChild(routeConfig.RootName)
	if not workspaceRoot or not workspaceRoot:IsA("Model") then
		return false, "RouteRootNotFound:" .. tostring(routeConfig.RootName)
	end

	local segmentsFolder = workspaceRoot:FindFirstChild("Segments")
	if not segmentsFolder or not segmentsFolder:IsA("Folder") then
		return false, "RouteSegmentsFolderNotFound"
	end

	local expectedCount = routeConfig.SegmentCount
	if not positiveInteger(expectedCount) or expectedCount < 20 then
		return false, "ConfiguredSegmentCountInvalid"
	end
	if not positiveInteger(routeConfig.OriginOrderIndex)
		or routeConfig.OriginOrderIndex > expectedCount then
		return false, "ConfiguredOriginOrderIndexInvalid"
	end

	local byOrder: {[number]: RouteSegment} = {}
	local built: {RouteSegment} = {}
	local seen = 0
	local totalLength = 0
	local startFinishMarkers: {number} = {}

	for _, model in ipairs(segmentsFolder:GetChildren()) do
		if model:IsA("Model") then
			local modelRouteId = model:GetAttribute("RouteId")
			if modelRouteId == routeConfig.Id then
				local order = model:GetAttribute("OrderIndex")
				local segmentId = model:GetAttribute("SegmentId")
				local length = model:GetAttribute("SegmentLength")
				local width = model:GetAttribute("RoadWidth")
				local gateRequired = model:GetAttribute("GateRequired")

				if not positiveInteger(order) or order > expectedCount then
					return false, "InvalidOrderIndex:" .. model:GetFullName()
				end
				if byOrder[order] then
					return false, "DuplicateOrderIndex:" .. tostring(order)
				end
				if not positiveInteger(segmentId) then
					return false, "InvalidSegmentId:" .. model:GetFullName()
				end
				if not finite(length) or length < 4 or length > 256 then
					return false, "InvalidSegmentLength:" .. tostring(order)
				end
				if not finite(width) or width < 20 or width > 256 then
					return false, "InvalidRoadWidth:" .. tostring(order)
				end
				if gateRequired ~= true then
					return false, "MandatoryGateNotConfigured:" .. tostring(order)
				end

				local roadSurface = model:FindFirstChild("RoadSurface")
				local tar = roadSurface and roadSurface:FindFirstChild("Tar")
				if not tar or not tar:IsA("BasePart") then
					return false, "DriveableTarNotFound:" .. tostring(order)
				end
				if tar:GetAttribute("DriveableRoadSurface") ~= true then
					return false, "TarNotMarkedDriveable:" .. tostring(order)
				end
				if not tar.Anchored or tar.Size.X < width - 0.5 then
					return false, "TarGeometryInvalid:" .. tostring(order)
				end

				local gateFrame = tar.CFrame * CFrame.new(0, 0, -length * 0.5)
				local gateNormal = tar.CFrame.LookVector.Unit
				local item: RouteSegment = {
					OrderIndex = order,
					SegmentId = segmentId,
					SectorIndex = model:GetAttribute("SectorIndex"),
					SectorName = model:GetAttribute("SectorName"),
					SegmentLength = length,
					RoadWidth = width,
					IsCheckpoint = model:GetAttribute("IsCheckpoint") == true,
					IsStartFinish = model:GetAttribute("IsStartFinish") == true,
					RouteVersion = model:GetAttribute("RouteVersion"),
					Model = model,
					Tar = tar,
					GateFrame = gateFrame,
					GateNormal = gateNormal,
				}
				byOrder[order] = item
				built[#built + 1] = item
				if item.IsStartFinish then
					table.insert(startFinishMarkers, order)
				end
				seen += 1
				totalLength += length
			end
		end
	end

	if seen ~= expectedCount then
		return false, string.format("SegmentCountMismatch:expected=%d actual=%d", expectedCount, seen)
	end
	local declaredCount = workspaceRoot:GetAttribute("RoadSegmentCount")
	if declaredCount ~= nil and declaredCount ~= expectedCount then
		return false, "RootRoadSegmentCountMismatch:" .. tostring(declaredCount)
	end
	local declaredLength = workspaceRoot:GetAttribute("RouteLength")
	if finite(declaredLength) and finite(routeConfig.ExpectedLength) then
		local declaredTolerance = math.max(20, routeConfig.ExpectedLength * 0.01)
		if math.abs(declaredLength - routeConfig.ExpectedLength) > declaredTolerance then
			return false, "RootRouteLengthMismatch:" .. tostring(declaredLength)
		end
	end

	for order = 1, expectedCount do
		if not byOrder[order] then
			return false, "MissingOrderIndex:" .. tostring(order)
		end
	end

	local expectedLength = routeConfig.ExpectedLength
	if finite(expectedLength) and expectedLength > 0 then
		local tolerance = math.max(20, expectedLength * 0.01)
		if math.abs(totalLength - expectedLength) > tolerance then
			return false, string.format(
				"RouteLengthMismatch:expected=%.1f actual=%.1f tolerance=%.1f",
				expectedLength,
				totalLength,
				tolerance
			)
		end
	end

	table.sort(built, function(a: RouteSegment, b: RouteSegment)
		return a.OrderIndex < b.OrderIndex
	end)

	route = built
	gateByOrder = byOrder
	return true, {
		RootName = workspaceRoot.Name,
		RouteId = routeConfig.Id,
		SegmentCount = seen,
		TotalLength = totalLength,
		OriginOrderIndex = routeConfig.OriginOrderIndex,
		StartFinishMarkerCount = #startFinishMarkers,
		StartFinishMarkerOrderIndex = startFinishMarkers[1],
	}
end

local function findRacer(player: Player): any?
	return racers[player.UserId]
end

local function getVehicleSample(entry: any): (any?, string?)
	local callback = settings and settings.GetVehicleState
	if type(callback) ~= "function" then
		return nil, "VehicleStateAdapterUnavailable"
	end
	local ok, sample, detail = pcall(callback, entry)
	if not ok then
		return nil, "VehicleStateAdapterError:" .. tostring(sample)
	end
	if type(sample) ~= "table" then
		return nil, tostring(detail or "VehicleStateUnavailable")
	end
	if sample.IsValid == false then
		return nil, tostring(sample.Reason or detail or "VehicleStateInvalid")
	end
	if not isVector3(sample.Position) or not isVector3(sample.Velocity) then
		return nil, "VehicleStateMissingServerPositionOrVelocity"
	end
	if sample.Vehicle ~= nil and (typeof(sample.Vehicle) ~= "Instance" or not sample.Vehicle:IsA("Model")) then
		return nil, "VehicleStateVehicleMustBeModel"
	end
	return sample, nil
end

local function getRacerProgress(racer: any)
	local completed = racer.GatesCompleted or 0
	local lap = racer.CompletedLaps or 0
	local perLap = #checkpoints + 1
	local totalRequired = perLap * routeConfig.LapsPerHeat
	local earned = lap * perLap + completed
	local percentage = totalRequired > 0 and math.clamp(earned / totalRequired, 0, 1) or 0
	-- Waypoint follows the outer route, not a straight line across the island.
	local guide: Vector3?=nil
	local returnDirection=false
	local station=racer.RouteStation
	local target=stationByOrder[racer.ExpectedOrder]
	if target and racer.ExpectedOrder==routeConfig.OriginOrderIndex and racer.MissedCheckpoint then target=(target-55)%trackLength end
	if station and target and trackLength>0 then
		local delta=(target-station+trackLength/2)%trackLength-trackLength/2
		returnDirection=delta<0
		local waypoint=(station+math.clamp(delta,-100,100))%trackLength
		local nearest=math.huge
		for order,at in pairs(stationByOrder) do
			local d=math.abs((at-waypoint+trackLength/2)%trackLength-trackLength/2)
			if d<nearest then nearest=d;guide=gateByOrder[order].Tar.Position end
		end
	end
	-- Presentation distance: accepted checkpoint station plus bounded progress
	-- within its next interval. Never use total wheel travel or straight-line
	-- player separation; neither represents the competitive route gap.
	local routeDistance: number? = nil
	if trackLength>0 then
		local originStation=stationByOrder[routeConfig.OriginOrderIndex]
		local last=if completed==0 then originStation else stationByOrder[checkpoints[completed]]
		local nextStation=stationByOrder[racer.ExpectedOrder]
		if racer.Status=="Finished" then
			routeDistance=trackLength*routeConfig.LapsPerHeat
		elseif racer.GridApproach then
			routeDistance=0
		elseif originStation and last and nextStation then
			local interval=(nextStation-last)%trackLength
			local fraction=math.clamp((racer.RankProgress or earned)-earned,0,.99)
			routeDistance=lap*trackLength+(last-originStation)%trackLength+interval*fraction
		end
	end
	return {
		RaceId = raceId,
		UserId = racer.Entry.UserId,
		DisplayName = racer.Entry.DisplayName or racer.Entry.Name,
		RouteDistance = routeDistance,
		Status = racer.Status,
		NextCheckpoint = if racer.GridApproach then 0 else math.min(#checkpoints+1, completed+1),
		CheckpointCount = #checkpoints,
		MissedCheckpoint = racer.MissedCheckpoint == true,
		GuidePosition = guide,
		ReturnDirection = returnDirection,
		Driving = racer.Driving ~= false,
		Speed = math.max(0,tonumber(racer.LastSpeed) or 0),
		RankProgress = racer.RankProgress or earned,
		OffRoadSeconds = if racer.OffRoadSince then math.max(0,clockNow()-racer.OffRoadSince) else 0,
		CheckpointFrame = if gateByOrder[racer.ExpectedOrder] then (if racer.ExpectedOrder==routeConfig.OriginOrderIndex then gateByOrder[racer.ExpectedOrder].GateFrame else gateByOrder[racer.ExpectedOrder].Tar.CFrame) else nil,
		Lap = math.min(routeConfig.LapsPerHeat, lap + (racer.Status == "Finished" and 0 or 1)),
		LapsCompleted = lap,
		LapsRequired = routeConfig.LapsPerHeat,
		ExpectedOrderIndex = racer.ExpectedOrder,
		LastAcceptedOrderIndex = racer.LastAcceptedOrder,
		LastCheckpointOrderIndex = racer.LastCheckpointOrder,
		GatesCompletedThisLap = completed,
		TotalGatesCompleted = earned,
		TotalGatesRequired = totalRequired,
		Progress = percentage,
		CurrentSectorIndex = racer.CurrentSectorIndex,
		LastLapTime = racer.LastLapTime,
		BestLapTime = racer.BestLapTime,
		TotalRaceTime = racer.TotalRaceTime,
		TotalDistance = racer.TotalDistance,
		FinishPosition = racer.FinishPosition,
		TerminalReason = racer.TerminalReason,
		OffRoad = racer.OffRoadSince ~= nil,
		RecoveryAvailable = not racer.GridApproach and racer.Driving ~= false and (racer.MissedCheckpoint == true or (racer.OffRoadSince ~= nil and clockNow()-racer.OffRoadSince >= validation.OffRoadGraceSeconds)),
	}
end

local function buildResult(racer: any, status: string, reason: string?)
	local elapsed = racer.TotalRaceTime
	if status == "Finished" and racer.FinishElapsed then
		elapsed = racer.FinishElapsed
	elseif not racer.TerminalAt and state == RACING and racer.StartedAt then
		elapsed = math.max(0, clockNow() - racer.StartedAt)
	end

	local resultId = tostring(raceId or "unassigned") .. ":" .. tostring(racer.Entry.UserId)
	return {
		ResultId = resultId,
		RaceId = raceId,
		RouteId = routeConfig.Id,
		RouteVersion = route[1] and route[1].RouteVersion or nil,
		UserId = racer.Entry.UserId,
		PlayerName = racer.Entry.Name,
		DisplayName = racer.Entry.DisplayName,
		Status = status,
		Reason = reason,
		FinishPosition = status == "Finished" and racer.FinishPosition or nil,
		Placement = status == "Finished" and racer.FinishPosition or nil,
		LapsCompleted = racer.CompletedLaps,
		LapsRequired = routeConfig.LapsPerHeat,
		LastAcceptedOrderIndex = racer.LastAcceptedOrder,
		LastCheckpointOrderIndex = racer.LastCheckpointOrder,
		TotalRaceTime = elapsed,
		RaceTimeSeconds = elapsed,
		LastLapTime = racer.LastLapTime,
		BestLapTime = racer.BestLapTime,
		LapTimes = table.clone(racer.LapTimes),
		TotalDistance = racer.TotalDistance,
		CreatedAt = epochNow(),
	}
end

local function getTerminalEntries()
	local results = {}
	for _, racer in ipairs(racerOrder) do
		if racer.TerminalResult then
			table.insert(results, {
				Entry = racer.Entry,
				Result = racer.TerminalResult,
				Reason = racer.TerminalReason,
				CommitPending = racer.TerminalCommitPending == true,
			})
		end
	end
	return results
end

local function getPendingTerminalResults()
	local pending = {}
	for _, racer in ipairs(racerOrder) do
		if racer.TerminalResult and racer.TerminalCommitPending == true then
			table.insert(pending, {
				Entry = racer.Entry,
				Result = racer.TerminalResult,
				Reason = racer.TerminalReason,
			})
		end
	end
	return pending
end

local function reconcileFinishPositions()
	local finishers: {RacerState} = {}
	for _, candidate in ipairs(racerOrder) do
		if candidate.TerminalResult and candidate.Status == "Finished" then
			table.insert(finishers, candidate)
		end
	end
	table.sort(finishers, function(a: RacerState, b: RacerState)
		local aTime = finite(a.FinishElapsed) and a.FinishElapsed or math.huge
		local bTime = finite(b.FinishElapsed) and b.FinishElapsed or math.huge
		if aTime ~= bTime then
			return aTime < bTime
		end
		return a.Entry.UserId < b.Entry.UserId
	end)

	local rewards = config and config.Rewards
	local participation = type(rewards) == "table" and rewards.ParticipationPoints or 0
	if not finite(participation) or participation < 0 then participation = 0 end
	local podium = type(rewards) == "table" and rewards.PodiumPoints or nil

	for position, finisher in ipairs(finishers) do
		finisher.FinishPosition = position
		if position == 1 then -- staff tools: announce the winner; repeats with the same value are ignored
			local who = game:GetService("Players"):GetPlayerByUserId(finisher.Entry.UserId)
			if who then workspace:SetAttribute("FWLastRaceResult", who.UserId .. "|" .. who.Name .. "|" .. tostring(finisher.FinishElapsed)) end
		end
		local result = finisher.TerminalResult
		if result then
			local bonus = 0
			if type(podium) == "table" then
				if position == 1 then bonus = podium.FirstPlace or 0
				elseif position == 2 then bonus = podium.SecondPlace or 0
				elseif position == 3 then bonus = podium.ThirdPlace or 0 end
			end
			if not finite(bonus) or bonus < 0 then bonus = 0 end
			result.FinishPosition = position
			result.Placement = position
			result.TotalRaceTime = finisher.FinishElapsed
			result.RaceTimeSeconds = finisher.FinishElapsed
			result.RewardPoints = math.floor(participation + bonus)
		end
	end
end

local function markTerminal(
	racer: any,
	status: string,
	reason: string?,
	terminalTime: number?
)
	if racer.TerminalResult then
		return false, "AlreadyTerminal"
	end

	local now = finite(terminalTime) and terminalTime or clockNow()
	racer.Status = status
	racer.TerminalAt = now
	racer.TerminalReason = reason or status
	racer.TotalRaceTime = racer.StartedAt and math.max(0, now - racer.StartedAt) or 0
	if status ~= "Finished" then
		warn(string.format("[FW-RACE-TERMINAL] race=%s user=%s status=%s reason=%s elapsed=%.2f expected=%s last=%s", tostring(raceId), tostring(racer.Entry.UserId), status, racer.TerminalReason, racer.TotalRaceTime, tostring(racer.ExpectedOrder), tostring(racer.LastAcceptedOrder)))
	end
	if status == "Finished" then
		-- Use the interpolated server-observed gate-crossing time, not the later
		-- Heartbeat sample time, for lap/race timing and podium ordering.
		racer.FinishElapsed = racer.TotalRaceTime
		local grace = math.max(1, tonumber(validation.FirstFinisherGraceSeconds) or 120)
		local candidate = now + grace
		firstFinishDeadline = math.min(firstFinishDeadline or candidate, candidate)
	end
	racer.TerminalResult = buildResult(racer, status, reason)
	racer.TerminalCommitPending = true

	if status == "Finished" then
		reconcileFinishPositions()
	elseif status == "DNF" then
		-- A driver who completes at least half the route before a genuine DNF
		-- receives a small participation award. DQ and Forfeit remain zero.
		local rewards = config and config.Rewards
		local partialPoints = type(rewards) == "table" and rewards.PartialParticipationPoints or 0
		local minimumProgress = type(rewards) == "table" and rewards.PartialParticipationProgress or 0.5
		local segmentCount = #checkpoints + 1
		local requiredLaps = config and config.Route and config.Route.LapsPerHeat or 0
		local progress = 0
		if segmentCount > 0 and finite(requiredLaps) and requiredLaps > 0 then
			local completedGates = (racer.CompletedLaps or 0) * segmentCount
				+ (racer.GatesCompleted or 0)
			progress = completedGates / (segmentCount * requiredLaps)
		end
		if finite(partialPoints) and partialPoints > 0
			and finite(minimumProgress) and progress >= minimumProgress then
			racer.TerminalResult.RewardPoints = math.floor(partialPoints)
		else
			racer.TerminalResult.RewardPoints = 0
		end
	else
		racer.TerminalResult.RewardPoints = 0
	end

	local commitCallback = settings and settings.CommitParticipantResult
	if type(commitCallback) == "function" then
		local capturedResult = racer.TerminalResult
		terminalCommitCount += 1
		task.defer(function()
			local ok, committed, commitStatus, detail = pcall(
				commitCallback,
				racer.Entry,
				capturedResult,
				reason
			)
			if ok and committed == true and commitStatus ~= "CommittedPendingProjection" then
				racer.TerminalCommitPending = false
				racer.TerminalCommitStatus = commitStatus or "Committed"
				racer.TerminalCommitError = nil
				Heat.ConfirmTerminalCommitted(racer.Entry, capturedResult, commitStatus)
			else
				racer.TerminalCommitPending = true
				racer.TerminalCommitError = tostring(
					ok and (detail or commitStatus or "CommitPending") or committed
				)
			end
			terminalCommitCount = math.max(0, terminalCommitCount - 1)
		end)
	end

	safeCall(settings and settings.OnRacerTerminal, racer.Entry, racer.TerminalResult, reason)
	safeCall(settings and settings.OnProgress, racer.Entry, getRacerProgress(racer), status, {
		Reason = reason,
		Result = racer.TerminalResult,
	})

	return true, racer.TerminalResult
end

local function maybeEndHeat(reason: string?)
	if ending or state ~= RACING then
		return
	end
	for _, racer in ipairs(racerOrder) do
		if not racer.TerminalResult then
			return
		end
	end

	ending = true
	local terminalEntries = getTerminalEntries()
	local pending = getPendingTerminalResults()
	local waitlist: {any} = {}
	local getWaitlistEntries = registration and registration.GetWaitlistEntries
	if type(getWaitlistEntries) == "function" then
		local waitlistOk, waitlistResult = pcall(getWaitlistEntries)
		if waitlistOk and type(waitlistResult) == "table" then
			waitlist = waitlistResult
		end
	end

	if registration and type(registration.EndHeat) == "function" then
		local ok, result, detail = pcall(
			registration.EndHeat,
			reason or "AllRacersTerminal",
			terminalEntries,
			waitlist,
			pending
		)
		if not ok or result ~= true then
			warn("[CoastalRaceHeat] RegistrationService.EndHeat failed: "
				.. tostring(ok and detail or result))
		end
	else
		warn("[CoastalRaceHeat] Registration service cannot finalize the heat.")
	end
end

-- Build a spatial index once from actual outer road and promenade geometry.
-- The warning buffer never grants checkpoint evidence.
local function indexPart(part: BasePart, insert: (string)->())
	local cf, size = part.CFrame, part.Size
	local x = (math.abs(cf.RightVector.X)*size.X+math.abs(cf.UpVector.X)*size.Y+math.abs(cf.LookVector.X)*size.Z)/2+96
	local z = (math.abs(cf.RightVector.Z)*size.X+math.abs(cf.UpVector.Z)*size.Y+math.abs(cf.LookVector.Z)*size.Z)/2+96
	for ix=math.floor((part.Position.X-x)/CELL),math.floor((part.Position.X+x)/CELL) do
		for iz=math.floor((part.Position.Z-z)/CELL),math.floor((part.Position.Z+z)/CELL) do insert(tostring(ix)..":"..tostring(iz)) end
	end
end
local function buildCheckpointPolicy(): (boolean,string?)
	table.clear(checkpoints);table.clear(stationByOrder);table.clear(trackCells);table.clear(roadCells)
	trackLength=0
	local origin=routeConfig.OriginOrderIndex
	for i=0,#route-1 do
		local order=(origin-1+i)%#route+1
		local seg=gateByOrder[order]
		stationByOrder[order]=trackLength+seg.SegmentLength/2
		trackLength+=seg.SegmentLength
		indexPart(seg.Tar,function(key)
			if not roadCells[key] then roadCells[key]={} end
			table.insert(roadCells[key],seg)
			if not trackCells[key] then trackCells[key]={} end
			table.insert(trackCells[key],seg.Tar)
		end)
	end
	local root=workspace:FindFirstChild(routeConfig.RootName)
	if not root then return false,"MissingRouteRoot" end
	for _,name in ipairs({"PromenadeSegments","InlandPromenadeSegments"}) do
		local folder=root:FindFirstChild(name)
		if not folder then return false,"MissingPavement:"..name end
		local count=0
		for _,part in ipairs(folder:GetDescendants()) do
			if part:IsA("BasePart") and part.Name=="RaisedStoneWalkwaySurface" and part.Anchored then
				count+=1
				indexPart(part,function(key)
					if not trackCells[key] then trackCells[key]={} end
					table.insert(trackCells[key],part)
				end)
			end
		end
		if count==0 then return false,"NoPavementDecks:"..name end
	end
	local last=0
	for _,order in ipairs(validation.CheckpointOrders) do
		local station=stationByOrder[order]
		if not station or order==origin or station<=last then return false,"InvalidCheckpointOrder" end
		table.insert(checkpoints,order);last=station
	end
	if #checkpoints~=19 then return false,"CheckpointCountMismatch" end
	return true,nil
end
local function surfaceState(p: Vector3): (boolean,boolean,number?)
	local on,near=false,false
	local key=tostring(math.floor(p.X/CELL))..":"..tostring(math.floor(p.Z/CELL))
	local parts: {BasePart}=trackCells[key] or {}
	for _,part in ipairs(parts) do
		local lp: Vector3=part.CFrame:PointToObjectSpace(p)
		local dx=math.max(0,math.abs(lp.X)-part.Size.X/2)
		local dz=math.max(0,math.abs(lp.Z)-part.Size.Z/2)
		local d=math.sqrt(dx*dx+dz*dz)
		local y=lp.Y-part.Size.Y/2
		if d<=2 and y>=-5 and y<=24 then on=true end
		if d<=(validation.OffRoadWarningBuffer or 20) and y>=-8 and y<=30 then near=true end
	end
	local best: number?=nil
	local bestDist=math.huge
	local segments: {RouteSegment}=roadCells[key] or {}
	for _,seg in ipairs(segments) do
		local lp: Vector3=seg.Tar.CFrame:PointToObjectSpace(p)
		local dz=math.max(0,math.abs(lp.Z)-seg.SegmentLength/2)
		local d=lp.X*lp.X+dz*dz
		if d<bestDist then
			bestDist=d
			best=(stationByOrder[seg.OrderIndex]+math.clamp(-lp.Z,-seg.SegmentLength/2,seg.SegmentLength/2))%trackLength
		end
	end
	return on,near,best
end
local function circularDelta(a: number,b: number): number
	return (a-b+trackLength/2)%trackLength-trackLength/2
end
local function inBand(order: number,p: Vector3): boolean
	local on,_,station=surfaceState(p)
	return on and station~=nil and math.abs(circularDelta(station,stationByOrder[order]))<=(validation.CheckpointHalfDepth or 40)
end
local function initialGridOrder(sample: any): number?
	local origin=routeConfig.OriginOrderIndex
	local _,near,station=surfaceState(sample.Position)
	if near and station and math.abs(circularDelta(station,stationByOrder[origin]))<180 then return origin end
	return nil
end
local function diagnostic(racer: any,event: string,detail: any?)
	if validation.RaceDebug==true then
		print(string.format("[FW-RACE-QA] race=%s user=%s event=%s next=%s detail=%s",tostring(raceId),tostring(racer.Entry.UserId),event,tostring(racer.ExpectedOrder),tostring(detail or "")))
	end
end
local function notify(racer: any,event: string)
	diagnostic(racer,event,nil)
	safeCall(settings and settings.OnProgress,racer.Entry,getRacerProgress(racer),event)
end
local function acceptGate(racer: any,gate: RouteSegment,atTime: number)
	-- Interpolated crossings after the authoritative deadline cannot finish.
	if atTime > effectiveDeadline() then return end
	racer.LastAcceptedOrder=gate.OrderIndex
	racer.LastCheckpointOrder=gate.OrderIndex
	racer.LastCheckpointCFrame=gate.GateFrame
	racer.CurrentSectorIndex=gate.SectorIndex
	racer.MissedCheckpoint=false
	local origin=routeConfig.OriginOrderIndex
	if racer.GridApproach then
		racer.GridApproach=false;racer.LapStartedAt=atTime;racer.ExpectedOrder=checkpoints[1]
	elseif gate.OrderIndex==origin then
		local lapTime=math.max(0,atTime-racer.LapStartedAt)
		racer.CompletedLaps+=1;racer.LastLapTime=lapTime
		table.insert(racer.LapTimes,lapTime)
		if not racer.BestLapTime or lapTime<racer.BestLapTime then racer.BestLapTime=lapTime end
		racer.GatesCompleted=0
		safeCall(settings and settings.OnLapCompleted,racer.Entry,lapTime,racer.BestLapTime,racer.CompletedLaps)
		if racer.CompletedLaps>=routeConfig.LapsPerHeat then
			markTerminal(racer,"Finished","RaceCompleted",atTime)
			maybeEndHeat("RacerFinished");return
		end
		racer.LapStartedAt=atTime;racer.ExpectedOrder=checkpoints[1]
	else
		racer.GatesCompleted+=1
		racer.ExpectedOrder=checkpoints[racer.GatesCompleted+1] or origin
	end
	notify(racer,"GateAccepted")
end
local function sampleRacer(racer: any,now: number,_delta: number)
	if racer.TerminalResult then return end
	if racer.Entry.Player and racer.Entry.Player.Parent~=Players then
		markTerminal(racer,"DNF","PlayerDisconnected");maybeEndHeat("PlayerDisconnected");return
	end
	local sample,why=getVehicleSample(racer.Entry)
	if not sample then
		if why=="VehicleOrDriverSeatUnavailable" or why=="DriverDisconnected" then
			markTerminal(racer,"DNF",why);maybeEndHeat(why);return
		end
		if racer.SampleFailures==0 then diagnostic(racer,"SampleUnavailable",why) end
		racer.SampleFailures+=1;racer.PreviousPosition=nil;racer.LastSampleAt=nil
		return
	end
	racer.SampleFailures=0
	-- Physical rollover correction cannot produce checkpoint or distance evidence.
	local generation=sample.UprightGeneration or 0
	if sample.UprightRecovering or generation~=(racer.UprightGeneration or 0) then
		racer.UprightGeneration=generation
		racer.UprightBaseline=sample.Position
		racer.PreviousPosition=nil;racer.LastSampleAt=nil
		return
	end
	if racer.UprightBaseline then
		local delta=sample.Position-racer.UprightBaseline
		if Vector3.new(delta.X,0,delta.Z).Magnitude<2 then return end
		racer.UprightBaseline=nil
		racer.PreviousPosition=nil;racer.LastSampleAt=nil
	end
	local p=sample.Position
	local prior=racer.PreviousPosition
	local priorAt=racer.LastSampleAt
	local velocity=sample.Velocity
	local driving=sample.Driving~=false
	local wasDriving=racer.Driving~=false
	racer.Driving=driving
	local elapsed=if priorAt then now-priorAt else math.huge
	local displacement=if prior then (p-prior).Magnitude else 0
	local speed=velocity.Magnitude
	local continuous=prior~=nil and driving and wasDriving and elapsed>0 and elapsed<=(validation.MaxSampleGapSeconds or .75)
		and displacement<=math.min(250,math.max(35,math.max(speed,racer.LastSpeed or 0)*elapsed*2.25+24))
	racer.PreviousPosition=if driving then p else nil
	racer.LastSampleAt=if driving then now else nil
	racer.PreviousVelocity=velocity;racer.LastPosition=p;racer.LastSpeed=speed
	if driving~=wasDriving then notify(racer,if driving then "DriverReseated" else "DriverPaused") end
	if not driving then return end
	local on,near,station=surfaceState(p)
	racer.RouteStation=station
	if not near then
		if not racer.OffRoadSince then racer.OffRoadSince=now;notify(racer,"OffRoadDetected") end
		if now-racer.OffRoadSince>=validation.OffRoadGraceSeconds and not racer.RecoveryPrompted then racer.RecoveryPrompted=true;notify(racer,"RecoveryOffered") end
	elseif racer.OffRoadSince then
		racer.OffRoadSince=nil;racer.RecoveryPrompted=false;notify(racer,"CourseReentered")
	end
	if not continuous then
		if prior and not racer.GapLogged then diagnostic(racer,"SampleRebaseline",string.format("dt=%.2f distance=%.1f",elapsed,displacement));racer.GapLogged=true end
		return
	end
	racer.GapLogged=false
	racer.TotalDistance+=displacement
	local expected=racer.ExpectedOrder
	local gate=gateByOrder[expected]
	local origin=routeConfig.OriginOrderIndex
	if expected==origin then
		-- Forward finish plane, bounded to the actual origin, never a remote plane crossing.
		local a=(prior-gate.GateFrame.Position):Dot(gate.GateNormal)
		local b=(p-gate.GateFrame.Position):Dot(gate.GateNormal)
		if a<0 and b>=0 then
			local t=a/(a-b)
			local hit=prior:Lerp(p,t)
			local lp=gate.GateFrame:PointToObjectSpace(hit)
			local legal=surfaceState(hit)
			if legal and math.abs(lp.X)<=75 and math.abs(lp.Y)<=30 then acceptGate(racer,gate,priorAt+elapsed*t) end
		end
		if racer.ExpectedOrder==origin and station and on and circularDelta(station,stationByOrder[origin])>65 and not racer.MissedCheckpoint then racer.MissedCheckpoint=true;notify(racer,"StartFinishMissed") end
	else
		-- Intermediate bands accept an ordered observed visit from either direction,
		-- so a driver can return to a missed band. The finish remains forward-only.
		local accepted=inBand(expected,p)
		if not accepted and (p-gate.Tar.Position).Magnitude<=350 then
			local steps=math.clamp(math.ceil(displacement/8),1,32)
			for i=1,steps-1 do
				if inBand(expected,prior:Lerp(p,i/steps)) then accepted=true;break end
			end
		end
		if accepted then acceptGate(racer,gate,now)
		elseif station and on and circularDelta(station,stationByOrder[expected])>(validation.CheckpointHalfDepth or 40)+35 and not racer.MissedCheckpoint then
			racer.MissedCheckpoint=true;notify(racer,"CheckpointMissed")
		end
	end
	if racer.TerminalResult then return end
	local earned=racer.CompletedLaps*(#checkpoints+1)+racer.GatesCompleted
	local fraction=0
	if not racer.GridApproach and station and on then
		local last=if racer.GatesCompleted==0 then stationByOrder[origin] else stationByOrder[checkpoints[racer.GatesCompleted]]
		local nextStation=stationByOrder[racer.ExpectedOrder]
		local interval=(nextStation-last)%trackLength
		local ahead=circularDelta(station,last)
		if interval>0 and ahead>=0 and ahead<=interval then fraction=math.clamp(ahead/interval,0,.99) end
	end
	racer.RankProgress=earned+fraction
end

local function heartbeatStep(deltaTime: number)
	if state ~= RACING then
		return
	end
	sampleAccumulator += deltaTime
	local interval = validation.SampleIntervalSeconds or 0.1
	if sampleAccumulator < interval then
		return
	end
	local delta = sampleAccumulator
	sampleAccumulator = 0
	local now = clockNow()

	for _, racer in ipairs(racerOrder) do
		if state ~= RACING then break end
		if not racer.TerminalResult then sampleRacer(racer, now, delta) end
	end
	if state==RACING and now>=effectiveDeadline() then
		local deadline=effectiveDeadline()
		local reason=if hardDeadline<= (firstFinishDeadline or math.huge) then "RaceTimeLimit" else "FirstFinisherGraceExpired"
		for _,racer in ipairs(racerOrder) do
			if not racer.TerminalResult then markTerminal(racer,"DNF",reason,deadline) end
		end
		maybeEndHeat(reason)
		return
	end
	if state==RACING and now>=nextStandingsAt then
		nextStandingsAt=now+.5
		safeCall(settings and settings.OnStandings,Heat.GetState(),Heat.GetActiveEntries())
	end
end

local function clearHeatState(nextState: string)
	if heartbeatConnection then
		heartbeatConnection:Disconnect()
		heartbeatConnection = nil
	end
	state = nextState
	firstFinishDeadline = nil
	hardDeadline = math.huge
	sampleAccumulator = 0
	ending = false
	table.clear(racers)
	table.clear(racerOrder)
	table.clear(recoveryNextAllowed)
end

function Heat.Start(startSettings: any)
	if state ~= IDLE and state ~= ENDED then
		return true, "AlreadyStarted"
	end
	if type(startSettings) ~= "table" then
		return false, "Start requires a settings table"
	end
	if type(startSettings.GetVehicleState) ~= "function" then
		return false, "GetVehicleStateAdapterRequired"
	end
	if type(startSettings.RegistrationService) ~= "table" then
		return false, "RegistrationServiceRequired"
	end
	if type(startSettings.RegistrationService.EndHeat) ~= "function"
		or type(startSettings.RegistrationService.GetWaitlistEntries) ~= "function" then
		return false, "RegistrationServiceLifecycleContractInvalid"
	end

	local raceFolder = ReplicatedStorage:FindFirstChild("CoastalRace")
	local configFolder = raceFolder and raceFolder:FindFirstChild("Config")
	local configModule = configFolder and configFolder:FindFirstChild("RaceConfig")
	if not configModule or not configModule:IsA("ModuleScript") then
		return false, "MissingCoastalRaceConfig"
	end
	local configOk, loadedConfig = pcall(require, configModule)
	if not configOk or type(loadedConfig) ~= "table" then
		return false, "CouldNotLoadCoastalRaceConfig:" .. tostring(loadedConfig)
	end
	if type(loadedConfig.Route) ~= "table" or type(loadedConfig.Validation) ~= "table" then
		return false, "RouteOrValidationConfigMissing"
	end
	if not positiveInteger(loadedConfig.Route.LapsPerHeat) or loadedConfig.Route.LapsPerHeat > 10 then
		return false, "LapsPerHeatOutOfRange"
	end

	config = loadedConfig
	routeConfig = loadedConfig.Route
	validation = loadedConfig.Validation
	settings = startSettings
	registration = startSettings.RegistrationService

	local manifestOk, manifestResult = buildRouteManifest()
	if not manifestOk then
		config = nil
		routeConfig = nil
		validation = nil
		settings = nil
		registration = nil
		table.clear(route)
		table.clear(gateByOrder)
		return false, "RouteManifestRejected:" .. tostring(manifestResult)
	end

	local policyOk,policyError=buildCheckpointPolicy()
	if not policyOk then return false,policyError or "CheckpointPolicyRejected" end
	if type(manifestResult) == "table" then
		if manifestResult.StartFinishMarkerCount ~= 1 then
			warn("[CoastalRaceHeat] Route has " .. tostring(manifestResult.StartFinishMarkerCount)
				.. " IsStartFinish markers; configured OriginOrderIndex="
				.. tostring(routeConfig.OriginOrderIndex) .. " remains the official lap line.")
		elseif manifestResult.StartFinishMarkerOrderIndex ~= routeConfig.OriginOrderIndex then
			warn("[CoastalRaceHeat] Route IsStartFinish marker is OrderIndex "
				.. tostring(manifestResult.StartFinishMarkerOrderIndex)
				.. " but RaceConfig.OriginOrderIndex is "
				.. tostring(routeConfig.OriginOrderIndex)
				.. "; configured origin is used for lap timing.")
		end
	end

	state = IDLE
	raceId = nil
	clearHeatState(IDLE)
	return true, "Started"
end

function Heat.PrepareHeat(snapshot: any, activeEntries: {any})
	if state ~= IDLE and state ~= ENDED then
		return false, "HeatAlreadyPrepared"
	end
	if type(snapshot) ~= "table" or type(snapshot.RaceId) ~= "string" or #snapshot.RaceId < 1 then
		return false, "InvalidRaceSnapshot"
	end
	if type(activeEntries) ~= "table" or #activeEntries < 1 or #activeEntries > 6 then
		return false, "ActiveEntryCountOutOfRange"
	end
	if #activeEntries > (config.Capacity.DriversPerHeat or 6) then
		return false, "ConfiguredDriverLimitExceeded"
	end

	table.clear(racers)
	table.clear(racerOrder)
	raceId = snapshot.RaceId
	raceStartedAt = 0
	ending = false

	local seenUsers: {[number]: boolean} = {}
	for _, entry in ipairs(activeEntries) do
		if type(entry) ~= "table" or not validParticipantId(entry.UserId) or seenUsers[entry.UserId] then
			clearHeatState(IDLE)
			raceId = nil
			return false, "ActiveEntryIdentityInvalidOrDuplicate"
		end
		seenUsers[entry.UserId] = true

		local sample, detail = getVehicleSample(entry)
		if not sample then
			clearHeatState(IDLE)
			raceId = nil
			return false, "InitialVehicleSampleFailed:" .. tostring(detail)
		end

		local firstOrder = initialGridOrder(sample)
		if not firstOrder then
			clearHeatState(IDLE)
			raceId = nil
			return false, "GridPositionOutsideValidatedApproach:" .. tostring(entry.UserId)
		end
		local racer = {
			Entry = entry,
			GridApproach = true,
			Status = "GridLocked",
			StartedAt = nil,
			LapStartedAt = nil,
			CompletedLaps = 0,
			GatesCompleted = 0,
			ExpectedOrder = firstOrder,
			LastAcceptedOrder = previousOrder(firstOrder),
			LastCheckpointOrder = previousOrder(firstOrder),
			LastCheckpointCFrame = gateByOrder[previousOrder(firstOrder)].GateFrame,
			Driving = true,
			MissedCheckpoint = false,
			CurrentSectorIndex = nil,
			LastLapTime = nil,
			BestLapTime = nil,
			LapTimes = {},
			TotalDistance = 0,
			TotalRaceTime = 0,
			FinishPosition = nil,
			FinishElapsed = nil,
			TerminalResult = nil,
			TerminalCommitPending = false,
			SampleFailures = 0,
			OffRoadSince = nil,
			OffRoadDistance = 0,
			OffRoadEpisodeDistance = 0,
			OffRoadViolationPending = false,
			PreviousPosition = sample.Position,
			PreviousVelocity = sample.Velocity,
			LastPosition = sample.Position,
			LastSpeed = sample.Velocity.Magnitude,
			LastSampleAt = clockNow(),
		}
		racers[entry.UserId] = racer
		table.insert(racerOrder, racer)
	end

	state = PREPARED
	safeCall(settings and settings.OnHeatPrepared, snapshot, activeEntries, {
		RouteId = routeConfig.Id,
		SegmentCount = #route,
		LapsPerHeat = routeConfig.LapsPerHeat,
	})
	return true, "Prepared"
end

function Heat.ArmAndStart()
	if state ~= PREPARED then
		return false, "HeatNotPrepared"
	end
	local now = clockNow()
	raceStartedAt = now
	firstFinishDeadline = nil
	hardDeadline = now + math.max(1, tonumber(validation.MaximumSecondsPerLap) or 180) * routeConfig.LapsPerHeat
	for _, racer in ipairs(racerOrder) do
		racer.Status = "Racing"
		-- Resample at GO: do not sweep from the pre-countdown position/time.
		local sample=getVehicleSample(racer.Entry)
		racer.RouteStation=nil
		racer.PreviousPosition=sample and sample.Position or nil
		racer.LastSampleAt=sample and now or nil
		racer.Driving=sample~=nil and sample.Driving~=false
		racer.StartedAt = now
		racer.LapStartedAt = now
		racer.SampleFailures = 0
		racer.OffRoadSince = nil
		racer.OffRoadDistance = 0
		racer.OffRoadEpisodeDistance = 0
		racer.OffRoadViolationPending = false
	end

	state = RACING
	nextStandingsAt=0
	sampleAccumulator = 0
	if heartbeatConnection then heartbeatConnection:Disconnect() end
	heartbeatConnection = RunService.Heartbeat:Connect(heartbeatStep)

	safeCall(settings and settings.OnHeatStarted, {
		RaceId = raceId,
		RouteId = routeConfig.Id,
		StartedAt = now,
		LapsPerHeat = routeConfig.LapsPerHeat,
		SegmentCount = #route,
	}, Heat.GetActiveEntries())
	return true, "Started"
end

function Heat.GetActiveEntries(): {any}
	local result = {}
	for _, racer in ipairs(racerOrder) do
		if not racer.TerminalResult then
			table.insert(result, racer.Entry)
		end
	end
	return result
end

function Heat.GetState()
	local summaries: {any} = {}
	local finished = 0
	local terminal = 0
	for _, racer in ipairs(racerOrder) do
		local progress = getRacerProgress(racer)
		table.insert(summaries, progress)
		if racer.Status == "Finished" then finished += 1 end
		if racer.TerminalResult then terminal += 1 end
	end
	table.sort(summaries,function(a,b)
		if a.Status=="Finished" or b.Status=="Finished" then
			if a.Status~=b.Status then return a.Status=="Finished" end
			return (a.FinishPosition or 999)<(b.FinishPosition or 999)
		end
		if (a.Status=="Racing")~=(b.Status=="Racing") then return a.Status=="Racing" end
		if a.RankProgress~=b.RankProgress then return a.RankProgress>b.RankProgress end
		return a.UserId<b.UserId
	end)
	for i,summary in ipairs(summaries) do summary.Position=i end
	return {
		State = state,
		RaceId = raceId,
		RouteId = routeConfig and routeConfig.Id or nil,
		SegmentCount = #route,
		LapsPerHeat = routeConfig and routeConfig.LapsPerHeat or nil,
		StartedAt = raceStartedAt > 0 and raceStartedAt or nil,
		Elapsed = state == RACING and math.max(0, clockNow() - raceStartedAt) or nil,
		TimeRemaining = state == RACING and math.max(0,effectiveDeadline()-clockNow()) or nil,
		FinishGraceActive = state == RACING and firstFinishDeadline ~= nil,
		DeadlineServerTime = state == RACING and workspace:GetServerTimeNow()+math.max(0,effectiveDeadline()-clockNow()) or nil,
		ActiveCount = #racerOrder - terminal,
		FinishedCount = finished,
		TerminalCount = terminal,
		Racers = summaries,
	}
end

function Heat.GetProgress(player: Player)
	local racer = findRacer(player)
	return racer and getRacerProgress(racer) or nil
end

function Heat.GetRecoveryTransform(player: Player): (CFrame?, string?)
	if state ~= RACING then
		return nil, "HeatNotRacing"
	end
	local racer = findRacer(player)
	if not racer or racer.TerminalResult then
		return nil, "RacerNotActive"
	end
	if racer.GridApproach then return nil, "InitialStartLineNotCrossed" end
	if not racer.LastCheckpointCFrame then
		return nil, "NoAcceptedCheckpoint"
	end
	if racer.Driving==false or (not racer.MissedCheckpoint and (not racer.OffRoadSince or clockNow()-racer.OffRoadSince<validation.OffRoadGraceSeconds)) then
		return nil, "RecoveryNotRequired"
	end
	local now = clockNow()
	local nextAllowed = recoveryNextAllowed[player.UserId] or 0
	if now < nextAllowed then
		return nil, "RecoveryCooldown"
	end
	local frame = racer.LastCheckpointCFrame
	local position = frame.Position + frame.UpVector * 8
	return CFrame.lookAt(position, position + frame.LookVector, frame.UpVector), nil
end

function Heat.CommitRecovery(player: Player): (boolean, string?)
	local racer = findRacer(player)
	if state ~= RACING or not racer or racer.TerminalResult then
		return false, "RacerNotActive"
	end

	-- The adapter has already pivoted the registered car to its last accepted gate.
	-- Resample that exact entry and reset the sweep baseline before the next heartbeat,
	-- otherwise the intentional recovery teleport is misclassified as an exploit.
	local sample, sampleError = getVehicleSample(racer.Entry)
	if not sample or sample.IsValid ~= true or not isVector3(sample.Position)
		or not isVector3(sample.Velocity) then
		return false, "RecoverySampleUnavailable:" .. tostring(sampleError or (sample and sample.Reason))
	end

	local now = clockNow()
	racer.RouteStation=nil
	racer.PreviousPosition = sample.Position
	racer.PreviousVelocity = sample.Velocity
	racer.LastSampleAt = now
	racer.LastPosition = sample.Position
	racer.LastSpeed = sample.Velocity.Magnitude
	racer.OffRoadSince = nil
	racer.OffRoadDistance = 0
	racer.OffRoadEpisodeDistance = 0
	racer.OffRoadViolationPending = false
	racer.RecoveryPrompted = false
	racer.MissedCheckpoint = false
	racer.SampleFailures = 0
	safeCall(settings and settings.OnProgress, racer.Entry, getRacerProgress(racer), "RecoveryCommitted")

	local cooldown = validation.RecoveryCooldownSeconds or 15
	if not finite(cooldown) or cooldown < 0 or cooldown > 120 then
		cooldown = 15
	end
	recoveryNextAllowed[player.UserId] = now + cooldown
	return true, "RecoveryCommitted"
end

function Heat.RemovePreparedRacer(player: Player)
	local racer = findRacer(player)
	if not racer then
		return false, "RacerNotFound"
	end
	if state == RACING then
		return Heat.MarkDNF(player, "PlayerRemovedDuringHeat")
	end
	if state ~= PREPARED then
		return false, "HeatNotGridLocked"
	end

	racers[player.UserId] = nil
	for index = #racerOrder, 1, -1 do
		if racerOrder[index] == racer then
			table.remove(racerOrder, index)
		end
	end
	return true, "RemovedPreparedRacer"
end

function Heat.MarkDNF(player: Player, reason: string?)
	local racer = findRacer(player)
	if not racer then return false, "RacerNotFound" end
	local ok, result = markTerminal(racer, "DNF", reason or "DNFByServer")
	if ok then maybeEndHeat(reason or "DNF") end
	return ok, result
end

function Heat.MarkForfeit(player: Player, reason: string?)
	local racer=findRacer(player)
	if not racer then return false,"RacerNotFound" end
	local ok,result=markTerminal(racer,"Forfeit",reason or "ParticipantForfeit")
	if ok then maybeEndHeat(reason or "ParticipantForfeit") end
	return ok,result
end

function Heat.MarkDisqualified(player: Player, reason: string?)
	local racer = findRacer(player)
	if not racer then return false, "RacerNotFound" end
	local ok, result = markTerminal(racer, "Disqualified", reason or "DisqualifiedByServer")
	if ok then maybeEndHeat(reason or "Disqualified") end
	return ok, result
end

function Heat.BuildForfeitResult(entry: any, snapshot: any, reason: string?)
	local racer = type(entry) == "table" and racers[entry.UserId] or nil
	if racer and racer.TerminalResult then
		return racer.TerminalResult
	end
	if not racer then
		racer = {
			Entry = entry,
			CompletedLaps = 0,
			LastAcceptedOrder = routeConfig and routeConfig.OriginOrderIndex or nil,
			LastCheckpointOrder = routeConfig and routeConfig.OriginOrderIndex or nil,
			TotalDistance = 0,
			LapTimes = {},
			BestLapTime = nil,
			TotalRaceTime = 0,
		}
	end
	return buildResult(racer, "Forfeit", reason or "ParticipantForfeit")
end

function Heat.BuildDisconnectResult(entry: any, snapshot: any)
	return Heat.BuildForfeitResult(entry, snapshot, "PlayerDisconnected")
end

function Heat.MarkTerminalCommitFailed(entry: any, result: any, reason: string?)
	local racer = type(entry) == "table" and racers[entry.UserId] or nil
	if not racer then return false, "RacerNotFound" end
	-- Durable writes for an earlier heat may complete after the next queue opens.
	if type(result)~="table" or result.RaceId~=raceId or result.ResultId~=tostring(raceId)..":"..tostring(entry.UserId) then
		return false,"StaleRaceResult"
	end
	racer.TerminalCommitPending = true
	racer.TerminalCommitError = tostring(reason or "CommitFailed")
	if result then racer.TerminalResult = result end
	return true, "CommitPending"
end

function Heat.ConfirmTerminalCommitted(entry: any, result: any, reason: string?)
	local racer = type(entry) == "table" and racers[entry.UserId] or nil
	if not racer then return false, "RacerNotFound" end
	-- Durable writes for an earlier heat may complete after the next queue opens.
	if type(result)~="table" or result.RaceId~=raceId or result.ResultId~=tostring(raceId)..":"..tostring(entry.UserId) then
		return false,"StaleRaceResult"
	end
	racer.TerminalCommitPending = false
	racer.TerminalCommitError = nil
	racer.TerminalCommitStatus = "Committed"
	if result then racer.TerminalResult = result end
	return true, "Committed"
end

function Heat.EndHeat(reason: string?)
	if state == IDLE or state == ENDED then
		return true, "AlreadyEnded"
	end
	if heartbeatConnection then
		heartbeatConnection:Disconnect()
		heartbeatConnection = nil
	end
	state = ENDED
	sampleAccumulator = 0
	ending = true
	return true, reason or "HeatEnded"
end

function Heat.Stop(reason: string?)
	if heartbeatConnection then
		heartbeatConnection:Disconnect()
		heartbeatConnection = nil
	end
	if state == RACING then
		for _, racer in ipairs(racerOrder) do
			if not racer.TerminalResult then
				markTerminal(racer, "DNF", reason or "RuntimeStopped")
			end
		end
		maybeEndHeat(reason or "RuntimeStopped")
	end

	-- Keep DataStore services alive until this module's active terminal commits
	-- finish. RuntimeService calls Persistence.Stop only after Heat.Stop returns.
	local drainStarted = os.clock()
	while terminalCommitCount > 0 and os.clock() - drainStarted < 32 do
		task.wait(0.1)
	end
	if terminalCommitCount > 0 then
		warn("[CoastalRaceHeat] Terminal result commits still pending after shutdown drain timeout: "
			.. tostring(terminalCommitCount))
	end

	clearHeatState(IDLE)
	raceId = nil
	table.clear(route)
	table.clear(gateByOrder)
	config = nil
	routeConfig = nil
	validation = nil
	settings = nil
	registration = nil
	return true
end

return table.freeze(Heat)
