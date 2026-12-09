--==================================================
-- LEARNED
-- LEARNED000
-- Persistent Nextbot route-learning system.
-- Learned route data is restored from DataStore key LEARNED000 on startup.
--==================================================

local rig = script.Parent
local DataStoreService = game:GetService("DataStoreService")

--[[
	ARCHITECTURE (all inside this one script)

	Main Nextbot AI        your original chase loop, PivotTo movement, direct chase and waypoint following.
	                       It is the ONLY thing that moves the rig.
	PlayerTracker          watches the player, finds detours / jump sequences, emits "observation" events.
	Learning               turns observations into routes, scores outcomes, loads the built-in memories.
	RouteMemory            stores routes (reliability, alternatives, caps, pruning).
	ObstacleGuidance       recognises obstacles, ranks + validates stored routes and RETURNS DECISIONS.
	                       The main AI adopts a decision as its normal waypoint plan.
	Log / Bus              debug logging ([Nextbot:Category]) and a tiny event bus between the modules.
]]

--==================================================
-- CONFIGURATION
--==================================================

local WALK_SPEED = 80
local STOP_DISTANCE = 7
local REPATH_INTERVAL = 1
local WAYPOINT_REACHED_DISTANCE = 3
local MAX_PATH_DISTANCE = 500

--==================================================
-- LEARNING CONFIGURATION (NEW)
--==================================================

-- Debug logging: one master switch, categories and verbosity below
local DEBUG_LEARNING = true            -- MASTER SWITCH for every [Nextbot:...] log (false = silent)
local DEBUG_VERBOSE = false            -- true = also log per-sample tracking and per-decision details (throttled)
local DEBUG_CATEGORIES = {             -- switch single categories off with `= false`
	Tracking = true,
	Learning = true,
	Memory = true,
	Obstacle = true,
	Navigation = true,
}
local DEBUG_THROTTLE = 1               -- seconds between two verbose messages of the same kind
local DEBUG_DUPLICATE_WINDOW = 3       -- identical event messages inside this window are collapsed into one

-- Adaptive repathing
local TARGET_MOVE_THRESHOLD = 12       -- studs the player must move from the path goal before repathing
local TARGET_TELEPORT_THRESHOLD = 60   -- bigger change = repath immediately (ignores interval)
local PATH_MAX_AGE = 8                 -- seconds before a path is refreshed anyway
local WAYPOINT_TIMEOUT = 4             -- seconds allowed to reach one waypoint before the route is abandoned
local MAX_REPATH_BACKOFF = 8           -- max delay after repeated pathfinding failures

-- Route memory (routes found by PathfindingService)
local ROUTE_CELL_SIZE = 12             -- start/goal quantization (studs) for route lookup
local MAX_ROUTE_KEYS = 48              -- max remembered start->goal pairs
local MAX_ROUTES_PER_KEY = 3           -- alternative routes kept per start->goal pair
local MAX_WAYPOINTS_PER_ROUTE = 64
local MAX_FAILURE_ENTRIES = 64
local ROUTE_START_SCORE = 1
local ROUTE_MAX_SCORE = 3
local ROUTE_MIN_SCORE = 0.3            -- below this a route is forgotten
local ROUTE_SUCCESS_REWARD = 0.35
local ROUTE_FAILURE_PENALTY = 0.6
local ROUTE_INEFFICIENT_RATIO = 2.5    -- actual time / expected time above this = inefficient
local ROUTE_INEFFICIENT_PENALTY = 0.25
local ROUTE_RETRY_COOLDOWN = 20        -- seconds a failed route is not reused
local ROUTE_MIN_FOLLOW_TIME = 0.75     -- route must be followed this long to count as success
local ROUTE_GOAL_TOLERANCE = 10        -- stored route end must be this close to the new target
local ROUTE_REUSE_START_RANGE = 14     -- rig must be this close to the stored route
local ROUTE_MEMORY_LIFETIME = 900
local FAILURE_MEMORY_LIFETIME = 120

-- Obstacle probing / stuck detection
local OBSTACLE_BLOCKS_MOVEMENT = true  -- false = original behaviour (rig phases through geometry)
local LOW_PROBE_HEIGHT = 1             -- obstacles lower than this are ignored (walked over)
local PROBE_LOOKAHEAD = 0.5
local WALKABLE_NORMAL_Y = 0.75         -- surfaces flatter than this count as ground/ramps
local STUCK_CHECK_INTERVAL = 0.2
local STUCK_MIN_PROGRESS_RATIO = 0.2   -- moved < 20% of expected distance = no progress
local STUCK_TIME_THRESHOLD = 0.8       -- seconds without progress before reacting
local STUCK_ATTEMPT_THRESHOLD = 4      -- or this many blocked check intervals
local LEARNED_JUMP_TIME_FACTOR = 0.4   -- known jumpable obstacles react faster
local OBSTACLE_CELL_SIZE = 4
local MAX_OBSTACLES = 128
local OBSTACLE_MEMORY_LIFETIME = 600
local HARD_OBSTACLE_BLOCKS = 8         -- after this many blocks, alternative-route requests are throttled
local HARD_OBSTACLE_RETRY = 5

-- Jumping
local JUMP_ENABLED = true
local JUMP_HEIGHT = 100
local JUMP_DURATION = 6
local JUMP_COOLDOWN = 1.5
local JUMP_MAX_OBSTACLE_HEIGHT = 4.5   -- obstacles taller than this are considered unjumpable
local JUMP_CLEARANCE_CHECK_DISTANCE = 3
local JUMP_EVAL_DELAY = 0.35           -- seconds after landing before judging the jump
local JUMP_SUCCESS_DISTANCE = 3        -- forward progress needed to call a jump successful
local MAX_JUMP_FAILURES = 2
local JUMP_ON_PATH_JUMP_WAYPOINTS = true
local JUMP_WAYPOINT_TRIGGER_DISTANCE = 5
local USE_HUMANOID_JUMP_IF_PRESENT = true
local ENRAGE_JUMP_ATTEMPT = 5          -- attempt number that triggers enraged jump
local ENRAGE_JUMP_MULTIPLIER = 2       -- 2x jump height while enraged

-- Walking around obstacles
local DETOUR_ENABLED = true
local DETOUR_STEP = 5
local DETOUR_MAX_LATERAL = 25
local DETOUR_FORWARD = 10
local DETOUR_RETRY_WINDOW = 4
local MAX_DETOUR_FAILURES = 2
local DIRECT_SUPPRESS_TIME = 2.5       -- how long direct chase is disabled while an alternative is tried

-- Maintenance
local MEMORY_CLEANUP_INTERVAL = 10
local FILTER_REFRESH_INTERVAL = 2

--==================================================
-- PLAYER LEARNING CONFIGURATION (NEW)
--==================================================

local PLAYER_LEARNING_ENABLED = true   -- false = tracking, learned routes and guidance are all off

-- Persistent learned memory. The DataStore record is named/keyed LEARNED000.
local PERSISTENT_LEARNING_ENABLED = true
local LEARNED_DATASTORE_NAME = "NextbotLearnedMemory"
local LEARNED_DATASTORE_KEY = "LEARNED000"
local LEARNED_SCHEMA = "LEARNED000"
local LEARNED_AUTOSAVE_DELAY = 5
local LEARNED_MAX_SAVED_ROUTES = 80

-- Player tracking & curved path imitation
local TRACK_INTERVAL = 0.12            -- seconds between trail samples (tighter for smoother curves)
local TRACK_MAX_SAMPLES = 200          -- longer observation window for multi-stage climbs and curved routes
local TRACK_MIN_STEP = 0.5             -- studs the player must move to add a sample (unless jumping/landing)
local TRACK_TELEPORT_DISTANCE = 40     -- bigger gap between two samples = teleport/respawn, trail is discarded
local ANALYSIS_INTERVAL = 0.35         -- seconds between trail analyses
local ANALYSIS_MAX_PROBES = 14         -- shape casts allowed per analysis (performance cap)

-- What counts as a pattern worth learning
local BYPASS_MIN_DIRECT = 5            -- detour: entry->exit straight distance must be at least this (studs)
local BYPASS_MAX_TRAIL_LENGTH = 160    -- allow longer player-discovered routes around buildings
local BYPASS_MIN_DETOUR_RATIO = 1.03   -- sensitive to curved movement / slight detours
local BYPASS_MAX_DETOUR_RATIO = 4.5    -- beyond this the player was wandering, not routing
local BYPASS_MIN_WIDTH = 0.8           -- capture subtle curves and corner cuts
local BYPASS_CLEAR_MARGIN = 4          -- trail distance recorded past the corner so the rig clears it
local BYPASS_SIMPLIFY_TOLERANCE = 0.4  -- low tolerance preserves the player's curved trajectory
local BYPASS_MAX_WAYPOINTS = 35        -- enough waypoints to trace smooth curves accurately
local LEARNED_ENGAGE_DISTANCE = 40     -- within 40 studs: reward learned route & switch to direct chase
local PLAYER_JUMP_MIN_RISE = 1.5       -- studs the player must rise to count as a jump (not a fall)
local MAX_CHAIN_JUMPS = 16             -- jumps remembered in one jump sequence
local CHAIN_GAP = 1.5                  -- seconds after a landing before a jump sequence counts as finished
local CHAIN_SPLIT_PAUSE = 0.6          -- standing this long on a landing starts a new stage (intermediate platform)
local CHAIN_SPLIT_ANGLE = 0.75         -- hops turning more than ~40 degrees start a new stage (dot product)
local CLIMB_MIN_GAIN = 2.5             -- studs of elevation gain that count as a climb
local JUMP_ROUTE_MIN_PROGRESS = 2.5    -- studs of horizontal progress for a jump sequence to be learned

-- Route memory (knowledge learned from the player / built in)
local MAX_BYPASSES = 80                -- total learned routes
local MAX_ALTERNATIVES_PER_OBSTACLE = 8
local ROUTE_CLUSTER_RADIUS = 20        -- routes starting this close together are alternatives for one obstacle
local BYPASS_MERGE_DISTANCE = 6        -- walk routes: entry/exit this close (same side) = the same route
local JUMP_MERGE_DISTANCE = 10         -- jump routes: start/destination this close = the same route
local ROUTE_BETTER_RATIO = 0.85        -- a re-observed route this much shorter replaces the stored steps
local BYPASS_START_SCORE = 1
local BYPASS_MAX_SCORE = 4
local BYPASS_MIN_SCORE = 0.3           -- below this a route is forgotten (built-in routes are kept at this floor)
local BYPASS_OBSERVED_REWARD = 0.25    -- the player used this route again
local BYPASS_SUCCESS_REWARD = 0.5      -- the rig used it successfully
local BYPASS_FAILURE_PENALTY = 0.7     -- the rig failed on it
local BYPASS_RETRY_COOLDOWN = 15       -- seconds a failed route is not tried again
local BYPASS_REJECT_COOLDOWN = 3       -- seconds before a route that failed validation is re-checked
local BYPASS_STALE_LIMIT = 3           -- validation failures caused by a changed environment before a route is dropped
local BYPASS_MEMORY_LIFETIME = 900

-- Obstacle guidance (using knowledge)
local BYPASS_ENTRY_RANGE = 14          -- rig must be this close to some step of a learned route
local BYPASS_HEIGHT_TOLERANCE = 12     -- tolerate uneven floors / root-height differences near known routes
local BYPASS_OBSTACLE_MATCH_RANGE = 16 -- when stuck: route must belong to the obstacle that stopped the rig
local BYPASS_MIN_ALIGNMENT = 0.3       -- route direction vs direction to the player (dot product)
local LEARNED_DESTINATION_RADIUS = 20  -- player this close to a learned route's end = route is relevant
local BYPASS_MAX_VALIDATIONS = 3       -- candidates validated per request (each costs a few casts)
local BYPASS_PREFERENCE_RATIO = 0.7    -- learned route must be this much shorter than the pathfinder's path
local BYPASS_SHORTCUT_MIN_PATH = 30    -- only consider shortcuts for paths longer than this
local BYPASS_SUPPRESS_TIME = 3         -- direct chase is disabled this long when a route is adopted
local BYPASS_MAX_FOLLOW_TIME = 45      -- allow longer multi-stage climbs and building-top routes
local GUIDANCE_SCAN_INTERVAL = 0.5     -- how often the rig asks "do I know this place?" before getting stuck
local GUIDANCE_PROACTIVE_RANGE = 18    -- include slightly offset approaches to known obstacles
local GUIDANCE_PROACTIVE_MIN_SCORE = 0.8

-- Guided steps (jump / jumprepeat)
local GUIDED_JUMP_TRIGGER_DISTANCE = 10 -- start jumping when this close to the step (or when blocked)
local GUIDED_JUMP_COOLDOWN = 0        -- retrigger on the first Heartbeat after a jump completes; physics still sets the real cadence
local GUIDED_MIN_GAP = 0.75            -- 'jump' steps jump when the step is at least this much higher
local GUIDED_MAX_ATTEMPTS_JUMP = 10
local GUIDED_MAX_ATTEMPTS_REPEAT = 30
local GUIDED_REACH_DISTANCE = 4        -- flat distance that counts as "step reached"
local GUIDED_REACH_HEIGHT = 4          -- height difference that still counts as "step reached"
local GUIDED_GROUND_CHECK = true       -- validate that ground still exists at jump steps
local JUMP_LIFT_MAX = 8                -- max net rise (studs) one guided jump can give the rig
local TARGET_ROOT_HEIGHT = 3           -- player root height above feet (to compare player and rig elevation)

-- Built-in memories
local SEEDED_MEMORIES_ENABLED = true
local SEED_ROOT_HEIGHT = 3             -- the seed coordinates below are character-root positions; feet = Y - this
local SEED_START_SCORE = 2             -- built-in knowledge starts more trusted than a single observation
local SEED_RADIUS = 18                 -- rig must be within this many studs of a built-in route's steps
local SEED_DESTINATION_RADIUS = 30     -- player within this many studs of the destination = route is relevant
local SEED_UPDATABLE = true            -- a clearly shorter player route may refine a built-in route's steps

-- mode: "walk" | "jump" (jump until the step is reached) | "jumprepeat" (keep jumping while progressing)
local SEEDED_MEMORIES = {
	{
		name = "Staircase",
		obstacle = "Staircase",
		start = Vector3.new(1194.481, 727.892, -548.37),
		destination = Vector3.new(1194.404, 743.583, -570.436),
		steps = {
			{mode = "jumprepeat", position = Vector3.new(1194.404, 743.583, -570.436), label = "top of the staircase"},
		},
	},
	{
		name = "Gate",
		obstacle = "Gate",
		start = Vector3.new(1218.761, 727.917, -572.819),
		destination = Vector3.new(1219.473, 727.917, -580.587),
		steps = {
			{mode = "jumprepeat", position = Vector3.new(1219.473, 727.917, -580.587), label = "far side of the gate"},
		},
	},
	{
		name = "Gas Station Roof",
		obstacle = "Elevated terrain / intermediate platform",
		start = Vector3.new(1235.615, 727.917, -511.716),
		destination = Vector3.new(1257.338, 749.76, -501.644),
		steps = {
			{mode = "jump", position = Vector3.new(1240.93, 734.815, -516.402), label = "intermediate platform"},
			{mode = "jump", position = Vector3.new(1257.338, 749.76, -501.644), label = "gas station roof"},
		},
	},
	{
		name = "Long Elevated Route",
		obstacle = "Elevated terrain (multiple jumps)",
		start = Vector3.new(882.549, 727.894, -436.774),
		destination = Vector3.new(885.666, 745.542, -363.518),
		steps = {
			{mode = "jump", position = Vector3.new(889.705, 741.596, -409.47), label = "intermediate area"},
			{mode = "jump", position = Vector3.new(885.666, 745.542, -363.518), label = "final destination"},
		},
	},
}

--==================================================
-- SERVICES
--==================================================

local Players = game:GetService("Players")
local PathfindingService = game:GetService("PathfindingService")
local RunService = game:GetService("RunService")

--==================================================
-- ANIMATION
--==================================================

local animationController = rig:WaitForChild("AnimationController")

local animator = animationController:FindFirstChildOfClass("Animator")

if not animator then
	animator = Instance.new("Animator")
	animator.Parent = animationController
end

local animation = Instance.new("Animation")
animation.AnimationId = "rbxassetid://123765482660825"

local track = animator:LoadAnimation(animation)
track.Looped = true

--==================================================
-- PATHFINDING
--==================================================

local path = PathfindingService:CreatePath({
	AgentRadius = 2,
	AgentHeight = 5,
	AgentCanJump = true,
	WaypointSpacing = 4
})

--==================================================
-- AI STATE
--==================================================

local currentTarget = nil

local waypoints = {}
local currentWaypoint = 1

local lastRepath = 0
local calculatingPath = false

local directChase = false

--==================================================
-- LEARNING STATE (NEW)
--==================================================

local pathState = {
	route = nil,              -- route currently being followed (learning candidate)
	routeStart = 0,
	goal = nil,               -- target position the current path was built for
	failedGoal = nil,
	createdAt = 0,
	nextAllowed = 0,          -- repath backoff after failures
	force = false,            -- force a repath on the next opportunity
	serial = 0,               -- bumps when the plan is replaced; discards stale async results
	waypointStartedAt = 0,
	suppressUntil = 0,        -- direct chase disabled until this time
	detour = false,
}

local stuckState = {
	accumulator = 0,
	lastPosition = nil,
	time = 0,
	attempts = 0,
	blocked = false,
	blockedAt = nil,          -- last time the movement probe was blocked
	hit = nil,
	detourObstacle = nil,
	detourTime = 0,
}

local jumpState = {
	active = false,
	usesArc = true,
	elapsed = 0,
	prevOffset = 0,
	lastEnd = -math.huge,
	pending = false,
	evalAt = 0,
	startPosition = nil,
	direction = nil,
	obstacle = nil,
	enraged = false,
	baseJumpHeight = nil,
	baseJumpPower = nil,
}

local maintenanceState = {
	lastCleanup = os.clock(),
	lastFilter = os.clock(),
}

local routeMemory, routeKeyCount = {}, 0         -- [key] = {routes = {...}, lastUsed}
local pathFailures, pathFailureCount = {}, 0     -- [key] = {count, lastUsed}
local obstacleMemory, obstacleCount = {}, 0      -- [cellKey] = obstacle record

--==================================================
-- PLAYER LEARNING STATE (NEW)
--==================================================

local trackState = {
	character = nil,          -- player currently being observed
	samples = {},             -- ring buffer of trail samples
	count = 0,
	head = 0,                 -- ring index of the newest sample
	accumulator = 0,
	analysisAccumulator = 0,
	dirty = false,            -- new samples since the last analysis
	minAnchorTime = 0,        -- trail older than this was already learned from
	jumpBase = nil,           -- last grounded sample before the player left the ground
	jumpRise = 0,
	jumpStartTime = 0,
	chain = {},               -- consecutive jumps of the player (finished by CHAIN_GAP)
}

local bypassState = {
	current = nil,            -- learned/built-in route the rig is following right now
	startedAt = 0,
	startPosition = nil,
	startDistance = 1,
	finalPosition = nil,
	approach = nil,           -- direction the rig approached from (remembered when the route works)
}

local guidanceState = {
	lastScan = 0,
}

--==================================================
-- GET RIG POSITION
--==================================================

local function getPosition()
	return rig:GetPivot().Position
end

--==================================================
-- FIND NEAREST PLAYER
--==================================================

local function getNearestPlayer()
	local nearestCharacter = nil
	local shortestDistance = math.huge

	for _, player in ipairs(Players:GetPlayers()) do
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local root = character and character:FindFirstChild("HumanoidRootPart")

		if humanoid and root and humanoid.Health > 0 then
			local distance = (root.Position - getPosition()).Magnitude

			if distance < shortestDistance then
				shortestDistance = distance
				nearestCharacter = character
			end
		end
	end

	return nearestCharacter, shortestDistance
end

--==================================================
-- LINE OF SIGHT
--==================================================

local raycastParams = RaycastParams.new()
raycastParams.FilterType = Enum.RaycastFilterType.Exclude
raycastParams.FilterDescendantsInstances = {rig}
raycastParams.IgnoreWater = true

local function hasLineOfSight(target)
	local origin = getPosition() + Vector3.new(0, 2, 0)
	local destination = target.Position + Vector3.new(0, 2, 0)

	local direction = destination - origin

	local result = workspace:Raycast(
		origin,
		direction,
		raycastParams
	)

	if not result then
		return true
	end

	return result.Instance:IsDescendantOf(target.Parent)
end

--==================================================
-- LEARNING SYSTEM (NEW)
--==================================================

-- ---------- Debug logging: [Nextbot:Tracking|Learning|Memory|Obstacle|Navigation] ----------

local Log = {}
local logState = {recent = {}, recentCount = 0, lastVerbose = {}}

local function formatValue(value)
	local valueType = typeof(value)

	if valueType == "Vector3" then
		return string.format("(%.1f, %.1f, %.1f)", value.X, value.Y, value.Z)
	elseif valueType == "number" then
		if value == math.floor(value) then
			return tostring(value)
		end

		return string.format("%.2f", value)
	end

	return tostring(value)
end

local function buildMessage(...)
	local packed = table.pack(...)
	local parts = {}

	for i = 1, packed.n do
		parts[i] = formatValue(packed[i])
	end

	return table.concat(parts, " ")
end

local function logEnabled(category)
	return DEBUG_LEARNING and DEBUG_CATEGORIES[category] ~= false
end

-- Important state changes. Identical messages inside DEBUG_DUPLICATE_WINDOW are collapsed.
function Log.event(category, ...)
	if not logEnabled(category) then
		return
	end

	local message = buildMessage(...)
	local now = os.clock()
	local key = category .. "|" .. message
	local recent = logState.recent[key]

	if recent and now - recent.time < DEBUG_DUPLICATE_WINDOW then
		recent.suppressed += 1
		return
	end

	local suffix = ""

	if recent and recent.suppressed > 0 then
		suffix = string.format(" (+%d identical messages hidden)", recent.suppressed)
	end

	if not recent then
		logState.recentCount += 1

		if logState.recentCount > 96 then
			logState.recent = {}
			logState.recentCount = 1
		end
	end

	logState.recent[key] = {time = now, suppressed = 0}
	print(string.format("[Nextbot:%s] %s%s", category, message, suffix))
end

-- Detail messages: only when DEBUG_VERBOSE is on, and at most once per `interval` seconds per key.
function Log.verbose(category, key, interval, ...)
	if not (DEBUG_LEARNING and DEBUG_VERBOSE) or not logEnabled(category) then
		return
	end

	local now = os.clock()
	local last = logState.lastVerbose[key]

	if last and now - last < (interval or DEBUG_THROTTLE) then
		return
	end

	logState.lastVerbose[key] = now
	print(string.format("[Nextbot:%s] %s", category, buildMessage(...)))
end

-- original debug helper, kept: now forwards to the Navigation category
local function debugPrint(...)
	Log.event("Navigation", ...)
end

-- ---------- Event bus + module tables ----------
-- Modules are tables of functions, so they can call each other regardless of definition order.

local Bus = {handlers = {}}

function Bus.on(eventName, handler)
	local list = Bus.handlers[eventName]

	if not list then
		list = {}
		Bus.handlers[eventName] = list
	end

	list[#list + 1] = handler
end

function Bus.emit(eventName, ...)
	local list = Bus.handlers[eventName]

	if not list then
		return
	end

	for _, handler in ipairs(list) do
		handler(...)
	end
end

local PlayerTracker = {}     -- observes the player
local RouteMemory = {}       -- stores navigation knowledge
local Learning = {}          -- turns observations / outcomes into knowledge
local ObstacleGuidance = {}  -- provides navigation decisions to the main AI

-- ---------- Rig geometry & obstacle probing ----------

local rigHumanoid = rig:FindFirstChildOfClass("Humanoid")

-- [NEW] Setup for Bot Respawn
if rigHumanoid then
	rigHumanoid.BreakJointsOnDeath = false -- Prevent the rig from shattering if it dies
end
local initialSpawnCFrame = rig:GetPivot() -- Save the starting location for respawns

local RIG_HEIGHT, RIG_RADIUS, FEET_OFFSET
do
	local boxCFrame, boxSize = rig:GetBoundingBox()
	RIG_HEIGHT = math.max(boxSize.Y, 2)
	RIG_RADIUS = math.max((boxSize.X + boxSize.Z) / 4, 1)
	FEET_OFFSET = math.max(getPosition().Y - (boxCFrame.Position.Y - boxSize.Y / 2), 0)
end

local PROBE_BLOCK_HEIGHT = math.max(RIG_HEIGHT - LOW_PROBE_HEIGHT - 0.2, 0.5)
local PROBE_SIZE = Vector3.new(RIG_RADIUS * 1.6, PROBE_BLOCK_HEIGHT, RIG_RADIUS * 2)

local obstacleParams = RaycastParams.new()
obstacleParams.FilterType = Enum.RaycastFilterType.Exclude
obstacleParams.RespectCanCollide = true
obstacleParams.IgnoreWater = true

local function refreshObstacleFilter()
	local ignore = {rig}

	for _, player in ipairs(Players:GetPlayers()) do
		if player.Character then
			table.insert(ignore, player.Character)
		end
	end

	obstacleParams.FilterDescendantsInstances = ignore
end

refreshObstacleFilter()

-- One rig-sized shape cast. bottomOffset = height above the feet where the block starts.
local function castBody(position, direction, distance, bottomOffset)
	local centerY = position.Y - FEET_OFFSET + bottomOffset + PROBE_BLOCK_HEIGHT / 2
	local center = Vector3.new(position.X, centerY, position.Z)

	return workspace:Blockcast(
		CFrame.lookAt(center, center + direction),
		PROBE_SIZE,
		direction * distance,
		obstacleParams
	)
end

local function castBlocked(position, direction, distance)
	local hit = castBody(position, direction, distance, LOW_PROBE_HEIGHT)
	return hit ~= nil and hit.Normal.Y <= WALKABLE_NORMAL_Y
end

local function segmentBlocked(fromPosition, toPosition)
	local delta = Vector3.new(toPosition.X - fromPosition.X, 0, toPosition.Z - fromPosition.Z)
	local distance = delta.Magnitude

	if distance < 0.5 then
		return false
	end

	return castBlocked(fromPosition, delta.Unit, distance)
end

-- Called from moveTowards. Records what blocked the rig for the stuck detector.
local function isMovementBlocked(position, direction, step)
	local flat = Vector3.new(direction.X, 0, direction.Z)

	if flat.Magnitude < 0.01 then
		return false
	end

	local hit = castBody(position, flat.Unit, step + PROBE_LOOKAHEAD, LOW_PROBE_HEIGHT)

	if hit and hit.Normal.Y <= WALKABLE_NORMAL_Y then
		stuckState.blocked = true
		stuckState.blockedAt = os.clock() -- [GUIDANCE] guided jump steps react to this
		stuckState.hit = hit
		return true
	end

	return false
end

-- ---------- Memory utilities ----------

local function cellKey(position, cellSize)
	return string.format(
		"%d,%d,%d",
		math.floor(position.X / cellSize),
		math.floor(position.Y / cellSize),
		math.floor(position.Z / cellSize)
	)
end

local function routeKeyFor(startPosition, goalPosition)
	return cellKey(startPosition, ROUTE_CELL_SIZE) .. ">" .. cellKey(goalPosition, ROUTE_CELL_SIZE)
end

-- Removes expired entries, then evicts the oldest ones if still over the cap.
-- Returns the new entry count.
local function pruneMemory(tbl, maxEntries, maxAge, stampField)
	local now = os.clock()
	local count = 0

	for key, entry in pairs(tbl) do
		if now - entry[stampField] > maxAge then
			tbl[key] = nil
		else
			count += 1
		end
	end

	if count > maxEntries then
		local keys = {}

		for key in pairs(tbl) do
			keys[#keys + 1] = key
		end

		table.sort(keys, function(a, b)
			return tbl[a][stampField] < tbl[b][stampField]
		end)

		local removeCount = count - math.floor(maxEntries * 0.75)

		for i = 1, removeCount do
			tbl[keys[i]] = nil
		end

		count -= removeCount
	end

	return count
end

-- ---------- Obstacle memory ----------

local function getObstacle(position, create)
	local key = cellKey(position, OBSTACLE_CELL_SIZE)
	local obstacle = obstacleMemory[key]

	if not obstacle and create then
		if obstacleCount >= MAX_OBSTACLES then
			obstacleCount = pruneMemory(obstacleMemory, MAX_OBSTACLES - 1, OBSTACLE_MEMORY_LIFETIME, "lastSeen")
		end

		obstacle = {
			blocks = 0,
			jumpSuccess = 0,
			jumpFail = 0,
			detourFail = 0,
			lastSeen = os.clock(),
			lastAlternative = -math.huge,
			-- jumpable = nil (unknown until measured)
		}

		obstacleMemory[key] = obstacle
		obstacleCount += 1
	end

	return key, obstacle
end

local function canJumpOver(obstacle)
	if obstacle.jumpable == false then
		return false
	end

	-- learned: repeated failures with no better success record = don't try again
	return not (obstacle.jumpFail >= MAX_JUMP_FAILURES and obstacle.jumpFail > obstacle.jumpSuccess)
end

-- Obstacle is low enough if the space above max jump height is free.
local function checkJumpable(position, direction)
	local blocker = castBody(
		position,
		direction,
		RIG_RADIUS + JUMP_CLEARANCE_CHECK_DISTANCE,
		JUMP_MAX_OBSTACLE_HEIGHT
	)

	return blocker == nil or blocker.Normal.Y > WALKABLE_NORMAL_Y
end

-- ---------- Route memory (routes found by PathfindingService) ----------

local function copyWaypoints(source, fromIndex)
	local copy = {}

	for i = fromIndex, #source do
		local waypoint = source[i]
		copy[#copy + 1] = {Position = waypoint.Position, Action = waypoint.Action}
	end

	return copy
end

local function pathLength(list)
	local total = 0

	for i = 2, #list do
		total += (list[i].Position - list[i - 1].Position).Magnitude
	end

	return total
end

local SIMILARITY_RATIOS = {0.25, 0.5, 0.75, 1}

local function routesSimilar(a, b)
	if #a == 0 or #b == 0 or math.abs(#a - #b) > 2 then
		return false
	end

	for _, ratio in ipairs(SIMILARITY_RATIOS) do
		local pa = a[math.max(1, math.floor(#a * ratio))].Position
		local pb = b[math.max(1, math.floor(#b * ratio))].Position

		if (pa - pb).Magnitude > 4 then
			return false
		end
	end

	return true
end

local function storeRoute(route)
	if #route.waypoints < 2 or #route.waypoints > MAX_WAYPOINTS_PER_ROUTE then
		return
	end

	local bucket = routeMemory[route.key]

	if not bucket then
		if routeKeyCount >= MAX_ROUTE_KEYS then
			routeKeyCount = pruneMemory(routeMemory, MAX_ROUTE_KEYS - 1, ROUTE_MEMORY_LIFETIME, "lastUsed")
		end

		bucket = {routes = {}, lastUsed = os.clock()}
		routeMemory[route.key] = bucket
		routeKeyCount += 1
	end

	bucket.lastUsed = os.clock()

	for _, existing in ipairs(bucket.routes) do
		if existing == route then
			return
		end
	end

	table.insert(bucket.routes, route)

	if #bucket.routes > MAX_ROUTES_PER_KEY then
		local worstIndex, worstScore = 1, math.huge

		for i, existing in ipairs(bucket.routes) do
			if existing.score < worstScore then
				worstScore = existing.score
				worstIndex = i
			end
		end

		table.remove(bucket.routes, worstIndex)
	end
end

local function removeRoute(route)
	local bucket = routeMemory[route.key]

	if not bucket then
		return
	end

	for i = #bucket.routes, 1, -1 do
		if bucket.routes[i] == route then
			table.remove(bucket.routes, i)
		end
	end
end

-- Ends the current route. success = reward + store, failure = penalise, neutral = forget silently.
local function finishRoute(success, neutral)
	local route = pathState.route

	if not route then
		return
	end

	pathState.route = nil

	if neutral then
		return
	end

	local now = os.clock()
	local elapsed = now - pathState.routeStart

	if success then
		if elapsed < ROUTE_MIN_FOLLOW_TIME then
			return -- barely followed: not enough evidence either way
		end

		route.successes += 1
		route.score = math.min(ROUTE_MAX_SCORE, route.score + ROUTE_SUCCESS_REWARD)

		local expected = route.length / WALK_SPEED

		if expected > 1 and elapsed > expected * ROUTE_INEFFICIENT_RATIO then
			route.score -= ROUTE_INEFFICIENT_PENALTY -- slow route: learn it is inefficient
		end

		storeRoute(route)
		Log.event("Learning", "pathfinder route", route.key, "worked (score", route.score, ", successes", route.successes, ")")
	else
		route.failures += 1
		route.score -= ROUTE_FAILURE_PENALTY
		route.blockedUntil = now + ROUTE_RETRY_COOLDOWN

		if route.score < ROUTE_MIN_SCORE then
			removeRoute(route)
			Log.event("Memory", "pathfinder route", route.key, "discarded (score", route.score, "too low)")
		else
			storeRoute(route)
		end

		Log.event("Learning", "pathfinder route", route.key, "failed (score", route.score, ", failures", route.failures, ")")
	end
end

local function beginRoute(key, routeWaypoints, goal)
	local now = os.clock()
	local route = nil
	local bucket = routeMemory[key]

	if bucket then
		for _, existing in ipairs(bucket.routes) do
			if routesSimilar(existing.waypoints, routeWaypoints) then
				route = existing -- same route as one already known: keep learning on that record
				break
			end
		end
	end

	if not route then
		route = {
			key = key,
			waypoints = routeWaypoints,
			goal = goal,
			score = ROUTE_START_SCORE,
			successes = 0,
			failures = 0,
			uses = 0,
			length = pathLength(routeWaypoints),
			lastUsed = now,
			blockedUntil = 0,
		}
	end

	route.lastUsed = now
	pathState.route = route
	pathState.routeStart = now
end

local function validateRoute(route, position, targetPosition)
	local list = route.waypoints
	local count = #list

	if count < 2 then
		return nil
	end

	if (list[count].Position - targetPosition).Magnitude > ROUTE_GOAL_TOLERANCE then
		return nil
	end

	local nearestIndex, nearestDistance = nil, math.huge

	for i = 1, count do
		local distance = (list[i].Position - position).Magnitude

		if distance < nearestDistance then
			nearestDistance = distance
			nearestIndex = i
		end
	end

	if not nearestIndex or nearestDistance > ROUTE_REUSE_START_RANGE then
		return nil
	end

	-- already passed the nearest waypoint? then start from the next one
	if nearestIndex < count then
		local nearestPosition = list[nearestIndex].Position
		local nextPosition = list[nearestIndex + 1].Position

		if (nextPosition - nearestPosition):Dot(position - nearestPosition) > 0 then
			nearestIndex += 1
		end
	end

	if segmentBlocked(position, list[nearestIndex].Position) then
		return nil
	end

	return nearestIndex
end

-- Tries remembered routes (best score first). Returns true if one was applied.
local function tryReuseRoute(targetPosition)
	local now = os.clock()
	local position = getPosition()
	local bucket = routeMemory[routeKeyFor(position, targetPosition)]

	if not bucket then
		return false
	end

	local candidates = {}

	for _, route in ipairs(bucket.routes) do
		if route.score >= ROUTE_MIN_SCORE and route.blockedUntil <= now then
			candidates[#candidates + 1] = route
		end
	end

	table.sort(candidates, function(a, b)
		return a.score > b.score
	end)

	for _, route in ipairs(candidates) do
		local startIndex = validateRoute(route, position, targetPosition)

		if startIndex then
			finishRoute(false, true)

			local list = copyWaypoints(route.waypoints, startIndex)
			local lastPosition = route.waypoints[#route.waypoints].Position

			if (lastPosition - targetPosition).Magnitude > 1 then
				list[#list + 1] = {Position = targetPosition, Action = Enum.PathWaypointAction.Walk}
			end

			waypoints = list
			currentWaypoint = 1

			route.uses += 1
			route.lastUsed = now
			bucket.lastUsed = now

			pathState.route = route
			pathState.routeStart = now
			pathState.goal = targetPosition
			pathState.createdAt = now
			pathState.waypointStartedAt = now
			pathState.detour = false
			pathState.serial += 1

			Log.event("Navigation", "using a remembered PathfindingService route", route.key, "(score", route.score, ", used", route.uses, "times)")
			return true
		end
	end

	return false
end

-- ---------- Shared helpers for the player-learning modules (NEW) ----------

local ORIENTATIONS = {false, true} -- a learned walk route can be used forwards and backwards

local function flatDistance(a, b)
	local dx = a.X - b.X
	local dz = a.Z - b.Z

	return math.sqrt(dx * dx + dz * dz)
end

local function flatUnit(vector)
	local flat = Vector3.new(vector.X, 0, vector.Z)

	if flat.Magnitude < 0.1 then
		return nil
	end

	return flat.Unit
end

-- Trail and route points are stored at feet level (like PathfindingService waypoints).
-- The obstacle probes work with the rig's pivot, which sits FEET_OFFSET higher.
local function toRigLevel(groundPosition)
	return groundPosition + Vector3.new(0, FEET_OFFSET, 0)
end

-- Safely distinguish custom learned waypoint tables from Roblox PathWaypoint objects
local function isLearnedWaypoint(waypoint)
	return typeof(waypoint) == "table" and waypoint.Route ~= nil
end

-- Player-learned and seeded route points are stored at FEET level, while the
-- main movement loop moves the rig pivot. Convert only those learned points.
local function waypointMovementPosition(waypoint)
	if isLearnedWaypoint(waypoint) then
		return toRigLevel(waypoint.Position)
	end

	return waypoint and waypoint.Position or nil
end

local function getTargetPosition()
	local root = currentTarget and currentTarget:FindFirstChild("HumanoidRootPart")

	return root and root.Position or nil
end

-- Rig-sized probe from a rig-level position towards a point.
-- Returns the blocking hit, or nil when the rig could walk that line.
local function probeSegment(fromPosition, toPosition)
	local delta = Vector3.new(toPosition.X - fromPosition.X, 0, toPosition.Z - fromPosition.Z)
	local distance = delta.Magnitude

	if distance < 0.5 then
		return nil
	end

	local hit = castBody(fromPosition, delta.Unit, distance, LOW_PROBE_HEIGHT)

	if hit and hit.Normal.Y <= WALKABLE_NORMAL_Y then
		return hit
	end

	return nil
end

-- Is there still ground at a (feet-level) position? Used to detect that the environment changed.
local function hasGroundNear(position)
	local result = workspace:Raycast(position + Vector3.new(0, 4, 0), Vector3.new(0, -12, 0), obstacleParams)

	return result ~= nil and math.abs(result.Position.Y - position.Y) <= 5
end

local function stepAt(steps, count, reversed, index)
	if reversed then
		return steps[count + 1 - index]
	end

	return steps[index]
end

-- ---------- Adapters between the main AI and the modules (NEW) ----------
-- These keep the names the existing code already calls.

local function resetTrail()
	PlayerTracker.reset()
end

local function updatePlayerTracking(character, root, deltaTime)
	PlayerTracker.update(character, root, deltaTime)
end

-- Ends the learned route being followed. success = reward, failure = penalise, neutral = forget silently.
local function finishBypass(success, neutral, reason)
	Learning.settleActive(success, neutral, reason)
end

-- The rig saw / reached / got within 40 studs of the player while following a learned route: reward it.
local function settleBypassOnSight()
	if not bypassState.current then
		return
	end

	local progress = Learning.progress()
	finishBypass(true, false, string.format("target engaged/acquired at %d%% route progress", math.floor(progress * 100)))
end

-- Main AI adopts a decision from ObstacleGuidance as its normal waypoint plan.
local function applyBypass(decision, targetPosition)
	local now = os.clock()
	local route = decision.route
	local position = getPosition()
	local plan = decision.plan
	local finalPosition = plan[#plan].Position

	finishRoute(false, true)
	finishBypass(false, true, "replaced by another route")

	waypoints = plan
	currentWaypoint = 1

	route.uses += 1
	route.lastUsed = now

	bypassState.current = route
	bypassState.startedAt = now
	bypassState.startPosition = position
	bypassState.finalPosition = finalPosition
	bypassState.startDistance = math.max((toRigLevel(finalPosition) - position).Magnitude, 1)
	bypassState.approach = flatUnit(plan[1].Position - position)

	pathState.detour = false
	pathState.suppressUntil = now + BYPASS_SUPPRESS_TIME
	pathState.goal = targetPosition
	pathState.failedGoal = nil
	pathState.createdAt = now
	pathState.waypointStartedAt = now
	pathState.force = false
	pathState.serial += 1
end

-- Asks ObstacleGuidance for a route and adopts it. Returns true if the plan was replaced.
local function tryLearnedBypass(position, targetPosition, hit, requireClearExit, maxCost, reason)
	if not PLAYER_LEARNING_ENABLED or not targetPosition then
		return false
	end

	local decision = ObstacleGuidance.suggest({
		position = position,
		target = targetPosition,
		hit = hit,
		requireClearExit = requireClearExit,
		maxCost = maxCost,
		reason = reason or "requested",
	})

	if not decision then
		return false
	end

	applyBypass(decision, targetPosition)
	return true
end

-- A fresh pathfinder path exists. If a learned route is much shorter, use that instead.
local function considerLearnedShortcut(targetPosition)
	if not PLAYER_LEARNING_ENABLED or #RouteMemory.routes == 0 then
		return
	end

	local length = pathLength(waypoints)

	if length < BYPASS_SHORTCUT_MIN_PATH then
		return
	end

	local adopted = tryLearnedBypass(
		getPosition(),
		targetPosition,
		nil,
		true,
		length * BYPASS_PREFERENCE_RATIO,
		string.format("learned route is shorter than the %.0f stud pathfinder path", length)
	)

	if not adopted then
		Log.verbose("Navigation", "shortcut", 2, "no learned route beats the PathfindingService path of", length, "studs")
	end
end

local function pruneBypassMemory()
	RouteMemory.prune()
end

-- ---------- Path state hooks ----------

local function onPathComputed(routeKey, targetPosition)
	local now = os.clock()

	finishRoute(false, true) -- previous route is simply replaced
	finishBypass(false, true, "replaced by a new pathfinder path") -- [PLAYER-LEARNING]

	pathState.goal = targetPosition
	pathState.failedGoal = nil
	pathState.createdAt = now
	pathState.waypointStartedAt = now
	pathState.nextAllowed = 0
	pathState.detour = false

	if pathFailures[routeKey] then
		pathFailures[routeKey] = nil
		pathFailureCount -= 1
	end

	beginRoute(routeKey, copyWaypoints(waypoints, 1), targetPosition)

	-- [PLAYER-LEARNING] the pathfinder found a way; knowledge from the player may be a lot shorter
	considerLearnedShortcut(targetPosition)

	if not bypassState.current then
		Log.event("Navigation", "using PathfindingService path:", #waypoints, "waypoints,", pathLength(waypoints), "studs long (no better learned route)")
	end
end

local function onPathFailed(routeKey, targetPosition)
	local now = os.clock()
	local failure = pathFailures[routeKey]

	if not failure then
		if pathFailureCount >= MAX_FAILURE_ENTRIES then
			pathFailureCount = pruneMemory(pathFailures, MAX_FAILURE_ENTRIES - 1, FAILURE_MEMORY_LIFETIME, "lastUsed")
		end

		failure = {count = 0, lastUsed = now}
		pathFailures[routeKey] = failure
		pathFailureCount += 1
	end

	failure.count = math.min(failure.count + 1, 8)
	failure.lastUsed = now

	-- exponential backoff for destinations that keep failing
	pathState.nextAllowed = now + math.min(REPATH_INTERVAL * 2 ^ failure.count, MAX_REPATH_BACKOFF)
	pathState.failedGoal = targetPosition
	Log.event("Navigation", "PathfindingService found no route (attempt", failure.count, ") - asking obstacle guidance")

	-- [PLAYER-LEARNING] the pathfinder has no route: knowledge from the player may still work
	tryLearnedBypass(getPosition(), targetPosition, nil, false, nil, "PathfindingService found no route")
end

local function onPathCompleted()
	if bypassState.current then
		-- [PLAYER-LEARNING] reached the end of a learned route: it worked
		finishBypass(true, false, "reached the end of the route")
		pathState.suppressUntil = 0 -- allow direct chase again
		pathState.nextAllowed = 0 -- and don't wait out an old pathfinding backoff
	elseif pathState.detour then
		pathState.detour = false
		pathState.suppressUntil = 0 -- detour done: allow direct chase again
	else
		finishRoute(true)
	end
end

local function shouldRepath(targetPosition)
	if calculatingPath then
		return false
	end

	if pathState.force then
		return true
	end

	local now = os.clock()

	-- [PLAYER-LEARNING] a learned route is being followed: don't let a normal repath cut it short
	if bypassState.current
		and waypoints[currentWaypoint]
		and now - bypassState.startedAt < BYPASS_MAX_FOLLOW_TIME
		and not (pathState.goal and (targetPosition - pathState.goal).Magnitude > TARGET_TELEPORT_THRESHOLD) then
		return false
	end

	if pathState.goal and (targetPosition - pathState.goal).Magnitude > TARGET_TELEPORT_THRESHOLD then
		return true -- player changed area completely
	end

	if now - lastRepath < REPATH_INTERVAL then
		return false
	end

	if now < pathState.nextAllowed then
		if pathState.failedGoal and (targetPosition - pathState.failedGoal).Magnitude > TARGET_MOVE_THRESHOLD then
			pathState.nextAllowed = 0 -- player left the unreachable spot
		else
			return false
		end
	end

	if not waypoints[currentWaypoint] or not pathState.goal then
		return true
	end

	if (targetPosition - pathState.goal).Magnitude > TARGET_MOVE_THRESHOLD then
		return true
	end

	if now - pathState.createdAt > PATH_MAX_AGE then
		return true
	end

	return false
end

-- Penalises the current route and forces a fresh/alternative one.
local function requestAlternativeRoute()
	finishBypass(false, false, "route abandoned (timeout, stuck or jump failed)") -- [PLAYER-LEARNING]
	finishRoute(false)

	waypoints = {}
	currentWaypoint = 1

	pathState.force = true
	pathState.nextAllowed = 0
	pathState.suppressUntil = os.clock() + DIRECT_SUPPRESS_TIME
	pathState.detour = false
	pathState.serial += 1

	Log.event("Navigation", "abandoning the current route - requesting an alternative")
end

-- ---------- Walking around obstacles ----------

local function findDetour(position, direction, obstacle)
	local right = Vector3.new(-direction.Z, 0, direction.X)
	local lateral = DETOUR_STEP * (1 + obstacle.detourFail * 2)

	while lateral <= DETOUR_MAX_LATERAL do
		for side = 1, -1, -2 do
			local sidePosition = position + right * (side * lateral)

			if not segmentBlocked(position, sidePosition)
				and not castBlocked(sidePosition, direction, DETOUR_FORWARD) then
				return {sidePosition, sidePosition + direction * DETOUR_FORWARD}
			end
		end

		lateral += DETOUR_STEP
	end

	return nil
end

local function applyDetour(points)
	local now = os.clock()

	finishRoute(false, true)

	local list = {}

	for i, point in ipairs(points) do
		list[i] = {Position = point, Action = Enum.PathWaypointAction.Walk}
	end

	waypoints = list
	currentWaypoint = 1

	pathState.detour = true
	pathState.suppressUntil = now + DIRECT_SUPPRESS_TIME
	pathState.createdAt = now
	pathState.waypointStartedAt = now
	pathState.serial += 1

	local root = currentTarget and currentTarget:FindFirstChild("HumanoidRootPart")

	if root then
		pathState.goal = root.Position
	end

	Log.event("Obstacle", "strategy: walking around the obstacle (detour of", #points, "points)")
end

-- ---------- Jump system ----------
local function setEnraged(state, reason)
	if jumpState.enraged == state then
		return
	end

	jumpState.enraged = state
	local mult = state and ENRAGE_JUMP_MULTIPLIER or 1

	if rigHumanoid then
		if jumpState.baseJumpHeight == nil then
			jumpState.baseJumpHeight = rigHumanoid.JumpHeight
			jumpState.baseJumpPower = rigHumanoid.JumpPower
		end

		if rigHumanoid.UseJumpPower then
			rigHumanoid.JumpPower = jumpState.baseJumpPower * mult
		else
			rigHumanoid.JumpHeight = jumpState.baseJumpHeight * mult
		end
	end

	if state then
		Log.event("Obstacle", "ENRAGED:", reason, "- jump height doubled (x" .. ENRAGE_JUMP_MULTIPLIER .. ")")
	else
		Log.event("Obstacle", "calmed down:", reason, "- jump height back to normal")
	end
end
-- [GUIDANCE] cooldown can be overridden (guided steps jump repeatedly with a shorter cooldown)
local function canStartJump(now, cooldown)
	if not JUMP_ENABLED then
		return false
	end

	if jumpState.active or jumpState.pending then
		return false
	end

	return now - jumpState.lastEnd >= (cooldown or JUMP_COOLDOWN)
end

-- [GUIDANCE] `lift` = net rise (studs) of this jump, used by guided climbing jumps. 0 = original behaviour.
local function startJump(direction, obstacle, lift)
	local mult = jumpState.enraged and ENRAGE_JUMP_MULTIPLIER or 1

	jumpState.active = true
	jumpState.elapsed = 0
	jumpState.prevOffset = 0
	jumpState.startPosition = getPosition()
	jumpState.direction = direction
	jumpState.obstacle = obstacle
	jumpState.pending = false
	jumpState.lift = (lift or 0) * mult

	if rigHumanoid and USE_HUMANOID_JUMP_IF_PRESENT then
		jumpState.usesArc = false
		rigHumanoid.Jump = true
	else
		jumpState.usesArc = true
	end

	Log.event(
		"Obstacle",
		jumpState.enraged and "ENRAGED jump started" or "jump started",
		jumpState.lift > 0 and ("(lift " .. string.format("%.1f", jumpState.lift) .. " studs)") or ""
	)
end

local function evaluateJump()
	jumpState.pending = false

	local obstacle = jumpState.obstacle
	jumpState.obstacle = nil

	if not obstacle then
		return
	end

	local progress = (getPosition() - jumpState.startPosition):Dot(jumpState.direction)
	obstacle.lastSeen = os.clock()

	if progress >= JUMP_SUCCESS_DISTANCE then
		obstacle.jumpSuccess += 1
		setEnraged(false, "cleared the obstacle")
		Log.event("Learning", "jump over this obstacle worked (progress", progress, "studs) - obstacle is jumpable")
	else
		obstacle.jumpFail += 1
		Log.event("Learning", "jump over this obstacle failed (progress", progress, "studs)")

		if not canJumpOver(obstacle) then
			setEnraged(false, "obstacle marked unjumpable")
			Log.event("Learning", "obstacle marked as NOT jumpable - choosing another route")
			requestAlternativeRoute()
		end
	end
end

local function updateJump(deltaTime)
	if jumpState.active then
		jumpState.elapsed += deltaTime

		local t = math.min(jumpState.elapsed / JUMP_DURATION, 1)

		if jumpState.usesArc then
			local mult = jumpState.enraged and ENRAGE_JUMP_MULTIPLIER or 1
			local offset = 4 * (JUMP_HEIGHT * mult) * t * (1 - t) + (jumpState.lift or 0) * t
			local delta = offset - jumpState.prevOffset
			jumpState.prevOffset = offset

			if delta ~= 0 then
				rig:PivotTo(rig:GetPivot() + Vector3.new(0, delta, 0))
			end
		end

		if t >= 1 then
			jumpState.active = false
			jumpState.lastEnd = os.clock()

			if jumpState.obstacle then
				jumpState.pending = true
				jumpState.evalAt = jumpState.lastEnd + JUMP_EVAL_DELAY
			end
		end
	elseif jumpState.pending and os.clock() >= jumpState.evalAt then
		evaluateJump()
	end
end

-- Jump requested by PathfindingService itself (Jump waypoint)
local function tryPathJump(waypoint)
	if not (JUMP_ENABLED and JUMP_ON_PATH_JUMP_WAYPOINTS) then
		return
	end

	if waypoint.Action ~= Enum.PathWaypointAction.Jump then
		return
	end

	local position = getPosition()
	local flat = Vector3.new(waypoint.Position.X - position.X, 0, waypoint.Position.Z - position.Z)

	if flat.Magnitude > JUMP_WAYPOINT_TRIGGER_DISTANCE or flat.Magnitude < 0.01 then
		return
	end

	if canStartJump(os.clock()) then
		startJump(flat.Unit, nil)
	end
end

--==================================================
-- PLAYER TRACKING SYSTEM (NEW)
-- Observes the player. Never controls the rig. Emits "observation" events.
--==================================================

-- Movement states the rig cannot imitate: a trail containing them is thrown away.
local UNSUPPORTED_STATES = {
	[Enum.HumanoidStateType.Climbing] = true,
	[Enum.HumanoidStateType.Swimming] = true,
	[Enum.HumanoidStateType.Seated] = true,
	[Enum.HumanoidStateType.Flying] = true,
	[Enum.HumanoidStateType.Dead] = true,
	[Enum.HumanoidStateType.Ragdoll] = true,
	[Enum.HumanoidStateType.FallingDown] = true,
	[Enum.HumanoidStateType.PlatformStanding] = true,
}

function PlayerTracker.reset()
	trackState.count = 0
	trackState.head = 0
	trackState.accumulator = 0
	trackState.analysisAccumulator = 0
	trackState.minAnchorTime = 0
	trackState.jumpBase = nil
	trackState.jumpRise = 0
	trackState.chain = {}
	trackState.dirty = false
end

-- index 1 = oldest sample, index trackState.count = newest
local function trailSample(index)
	return trackState.samples[(trackState.head - trackState.count + index - 1) % TRACK_MAX_SAMPLES + 1]
end

local function getPlayerFeetOffset(humanoid, root)
	if humanoid.RigType == Enum.HumanoidRigType.R15 then
		return humanoid.HipHeight + root.Size.Y / 2
	end

	return humanoid.HipHeight + 3 -- R6: legs (2) + half the torso (1)
end

-- Ramer-Douglas-Peucker on the horizontal plane over a list of Vector3 points.
local function simplifyPositions(points, tolerance)
	local count = #points

	if count <= 2 then
		return points
	end

	local keep = {}
	keep[1] = true
	keep[count] = true

	local stack = {{1, count}}

	while #stack > 0 do
		local range = table.remove(stack)
		local first, last = range[1], range[2]

		local a = points[first]
		local b = points[last]
		local ab = Vector3.new(b.X - a.X, 0, b.Z - a.Z)
		local abLength = ab.Magnitude
		local abUnit = abLength > 0.001 and ab / abLength or nil

		local maxDistance, maxIndex = 0, nil

		for i = first + 1, last - 1 do
			local p = points[i]
			local ap = Vector3.new(p.X - a.X, 0, p.Z - a.Z)
			local distance

			if abUnit then
				distance = (ap - abUnit * ap:Dot(abUnit)).Magnitude
			else
				distance = ap.Magnitude
			end

			if distance > maxDistance then
				maxDistance = distance
				maxIndex = i
			end
		end

		if maxIndex and maxDistance > tolerance then
			keep[maxIndex] = true
			stack[#stack + 1] = {first, maxIndex}
			stack[#stack + 1] = {maxIndex, last}
		end
	end

	local result = {}

	for i = 1, count do
		if keep[i] then
			result[#result + 1] = points[i]
		end
	end

	return result
end

-- Captures one position / heading / jump sample of the player.
function PlayerTracker.record(character, root)
	local humanoid = character:FindFirstChildOfClass("Humanoid")

	if not humanoid then
		return
	end

	local state = humanoid:GetState()

	if UNSUPPORTED_STATES[state] then
		if trackState.count > 0 then
			Log.event("Tracking", "trail discarded: player is", tostring(state), "(movement the rig cannot imitate)")
		end

		PlayerTracker.reset()
		return
	end

	local feet = root.Position - Vector3.new(0, getPlayerFeetOffset(humanoid, root), 0)
	local airborne = humanoid.FloorMaterial == Enum.Material.Air
	local previous = trackState.count > 0 and trackState.samples[trackState.head] or nil
	local direction = Vector3.zero

	if previous then
		local delta = Vector3.new(feet.X - previous.p.X, 0, feet.Z - previous.p.Z)
		local step = delta.Magnitude

		if step > TRACK_TELEPORT_DISTANCE then
			Log.event("Tracking", "trail discarded: player moved", step, "studs at once (teleport/respawn)")
			PlayerTracker.reset()
			previous = nil
		elseif step < TRACK_MIN_STEP and airborne == previous.air then
			return -- standing still: no new information
		elseif step > 0.01 then
			direction = delta.Unit
		end
	end

	local now = os.clock()
	local sample = {p = feet, t = now, air = airborne, dir = direction}

	-- jump bookkeeping: a real jump rises noticeably above its take-off point (a fall does not)
	if previous then
		if airborne then
			if not previous.air then
				trackState.jumpBase = previous
				trackState.jumpRise = 0
				trackState.jumpStartTime = now
			end

			if trackState.jumpBase then
				trackState.jumpRise = math.max(trackState.jumpRise, feet.Y - trackState.jumpBase.p.Y)
			end
		elseif previous.air and trackState.jumpBase then
			if trackState.jumpRise >= PLAYER_JUMP_MIN_RISE then
				local chain = trackState.chain

				chain[#chain + 1] = {
					takeoff = trackState.jumpBase,
					landing = sample,
					rise = trackState.jumpRise,
					startTime = trackState.jumpStartTime,
				}

				if #chain > MAX_CHAIN_JUMPS then
					table.remove(chain, 1)
				end

				Log.verbose("Tracking", "jump", 0.5, "player jump captured: rose", trackState.jumpRise, "studs, from", trackState.jumpBase.p, "to", feet)
			end

			trackState.jumpBase = nil
		end
	end

	trackState.head = trackState.head % TRACK_MAX_SAMPLES + 1
	trackState.samples[trackState.head] = sample
	trackState.count = math.min(trackState.count + 1, TRACK_MAX_SAMPLES)
	trackState.dirty = true

	Log.verbose("Tracking", "sample", DEBUG_THROTTLE, "player at", feet, "heading", direction, airborne and "(airborne)" or "(grounded)", "| trail samples:", trackState.count)
end

-- The player walked round something: the straight (rig-sized) line to where they ended up is blocked.
function PlayerTracker.detectDetour(n)
	local newestPosition = trailSample(n).p
	local minTime = trackState.minAnchorTime

	local accumulated = 0
	local previousPosition = newestPosition
	local probes = 0
	local entryIndex, entryHit = nil, nil

	-- walk back along the trail: the oldest anchor whose straight line to the player is still blocked = entry
	for i = n - 1, 1, -1 do
		local sample = trailSample(i)

		if sample.t <= minTime then
			break
		end

		accumulated += flatDistance(sample.p, previousPosition)
		previousPosition = sample.p

		if accumulated > BYPASS_MAX_TRAIL_LENGTH then
			break
		end

		local direct = flatDistance(sample.p, newestPosition)
		local ratio = accumulated / math.max(direct, 0.001)

		if direct >= BYPASS_MIN_DIRECT
			and ratio >= BYPASS_MIN_DETOUR_RATIO
			and ratio <= BYPASS_MAX_DETOUR_RATIO then

			probes += 1

			if probes > ANALYSIS_MAX_PROBES then
				break
			end

			local hit = probeSegment(toRigLevel(sample.p), newestPosition)

			if hit then
				entryIndex = i
				entryHit = entryHit or hit
			elseif entryIndex then
				break -- the obstacle no longer sits between this anchor and the player
			end
		elseif entryIndex and ratio > BYPASS_MAX_DETOUR_RATIO then
			break
		end
	end

	if not entryIndex then
		return
	end

	local entrySample = trailSample(entryIndex)

	Log.event(
		"Tracking",
		"potential movement pattern: the straight line from", entrySample.p,
		"to", newestPosition, "is blocked, but the player got there by walking",
		accumulated, "studs"
	)

	-- exit = first trail point from which the player's current position is directly reachable again
	local low, high = entryIndex, n

	while high - low > 1 do
		local mid = math.floor((low + high) / 2)

		if probeSegment(toRigLevel(trailSample(mid).p), newestPosition) then
			low = mid
		else
			high = mid
		end
	end

	local exitIndex = high

	-- keep a little trail past the corner so the rig clears it
	local extra = 0

	while exitIndex < n and extra < BYPASS_CLEAR_MARGIN do
		extra += flatDistance(trailSample(exitIndex).p, trailSample(exitIndex + 1).p)
		exitIndex += 1
	end

	-- never learn from the same stretch of trail twice
	trackState.minAnchorTime = trailSample(exitIndex).t

	local positions = {}
	local hasJump = false

	for i = entryIndex, exitIndex do
		local sample = trailSample(i)
		positions[#positions + 1] = sample.p

		if sample.air then
			hasJump = true
		end
	end

	if hasJump then
		Log.verbose("Tracking", "detourjump", 2, "pattern ignored as a detour: it contains a jump (handled as a jump sequence)")
		return
	end

	local entry = positions[1]
	local exit = positions[#positions]
	local chord = Vector3.new(exit.X - entry.X, 0, exit.Z - entry.Z)
	local chordLength = chord.Magnitude

	if chordLength < 0.5 then
		return
	end

	-- which side of the straight line did the player go round? (signed widest offset)
	local lateral = 0

	for i = 2, #positions - 1 do
		local p = positions[i]
		local offset = (chord.X * (p.Z - entry.Z) - chord.Z * (p.X - entry.X)) / chordLength

		if math.abs(offset) > math.abs(lateral) then
			lateral = offset
		end
	end

	if math.abs(lateral) < BYPASS_MIN_WIDTH then
		Log.verbose("Tracking", "narrow", 2, "pattern ignored: the player barely left the straight line")
		return
	end

	local tolerance = BYPASS_SIMPLIFY_TOLERANCE
	local simplified = simplifyPositions(positions, tolerance)
	local attempts = 0

	while #simplified > BYPASS_MAX_WAYPOINTS and attempts < 6 do
		tolerance *= 1.6
		simplified = simplifyPositions(positions, tolerance)
		attempts += 1
	end

	if #simplified > BYPASS_MAX_WAYPOINTS or #simplified < 2 then
		return
	end

	local side = lateral > 0 and 1 or -1

	Log.event(
		"Tracking",
		"player successfully navigated AROUND an obstacle near", entryHit.Position,
		"- passed on the", side == 1 and "right" or "left", "(entry to exit), detour width",
		math.abs(lateral), "studs,", #simplified, "key points captured"
	)

	Bus.emit("observation", {
		kind = "around",
		points = simplified,
		side = side,
		obstaclePos = entryHit.Position,
	})
end

-- Jump sequence finished (the player stopped hopping): is it a route worth learning?
function PlayerTracker.finalizeChain(now)
	local chain = trackState.chain
	local count = #chain

	if count == 0 or now - chain[count].landing.t < CHAIN_GAP then
		return
	end

	trackState.chain = {}

	local startPosition = chain[1].takeoff.p
	local endPosition = chain[count].landing.p
	local gain = endPosition.Y - startPosition.Y
	local progress = flatDistance(startPosition, endPosition)

	Log.event(
		"Tracking",
		"potential movement pattern: jump sequence of", count, "jump(s) from", startPosition,
		"to", endPosition, "- elevation gain", gain, "studs, horizontal progress", progress, "studs"
	)

	if progress < JUMP_ROUTE_MIN_PROGRESS and gain < CLIMB_MIN_GAIN then
		Log.event("Tracking", "pattern ignored: the player was hopping in place")
		return
	end

	local hit = probeSegment(toRigLevel(startPosition), endPosition)

	if not hit and gain < CLIMB_MIN_GAIN then
		Log.event("Tracking", "pattern ignored: nothing solid between start and end (jump over a gap, not an obstacle)")
		return
	end

	local obstaclePosition = hit and hit.Position or startPosition:Lerp(endPosition, 0.5)

	-- group hops into stages: a pause or a sharp turn on a landing starts a new stage
	local stages = {}
	local first = chain[1]
	local stage = {
		count = 1,
		position = first.landing.p,
		direction = flatUnit(first.landing.p - first.takeoff.p),
	}

	for i = 2, count do
		local previousEpisode = chain[i - 1]
		local episode = chain[i]
		local pause = episode.startTime - previousEpisode.landing.t
		local direction = flatUnit(episode.landing.p - episode.takeoff.p)
		local turned = stage.direction and direction and stage.direction:Dot(direction) < CHAIN_SPLIT_ANGLE

		if pause >= CHAIN_SPLIT_PAUSE or turned then
			stages[#stages + 1] = stage
			stage = {count = 1, position = episode.landing.p, direction = direction}
		else
			stage.count += 1
			stage.position = episode.landing.p
			stage.direction = direction or stage.direction
		end
	end

	stages[#stages + 1] = stage

	local steps = {}

	for _, entry in ipairs(stages) do
		steps[#steps + 1] = {
			mode = entry.count >= 2 and "jumprepeat" or "jump",
			position = entry.position,
		}
	end

	Log.event(
		"Tracking",
		"player successfully navigated OVER an obstacle near", obstaclePosition,
		"-", #steps, "stage(s) captured, net elevation gain", gain, "studs"
	)

	Bus.emit("observation", {
		kind = "jump",
		start = startPosition,
		destination = endPosition,
		steps = steps,
		gain = gain,
		obstaclePos = obstaclePosition,
	})
end

function PlayerTracker.analyze()
	PlayerTracker.finalizeChain(os.clock())

	if not trackState.dirty then
		return
	end

	local n = trackState.count

	if n < 3 then
		return
	end

	if trailSample(n).air then
		return -- wait until the player has landed
	end

	trackState.dirty = false
	PlayerTracker.detectDetour(n)
end

-- Called every frame for the player being chased; sampling and analysis are throttled internally.
function PlayerTracker.update(character, root, deltaTime)
	if not PLAYER_LEARNING_ENABLED then
		return
	end

	if trackState.character ~= character then
		PlayerTracker.reset()
		trackState.character = character

		Log.event(
			"Tracking", "started tracking", character.Name,
			"- capturing position, heading and jumps every", TRACK_INTERVAL, "s (analysis every", ANALYSIS_INTERVAL, "s)"
		)
	end

	trackState.accumulator += deltaTime

	if trackState.accumulator >= TRACK_INTERVAL then
		trackState.accumulator = 0
		PlayerTracker.record(character, root)
	end

	trackState.analysisAccumulator += deltaTime

	if trackState.analysisAccumulator >= ANALYSIS_INTERVAL then
		trackState.analysisAccumulator = 0
		PlayerTracker.analyze()
	end
end

--==================================================
-- ROUTE MEMORY SYSTEM (NEW)
-- Stores navigation knowledge. A route = where it applies (start / destination / obstacle),
-- what to do (ordered steps: walk | jump | jumprepeat) and how reliable it has proven to be.
--==================================================

RouteMemory.routes = {}
RouteMemory.nextId = 1

local function stepsLength(steps)
	local total = 0

	for i = 2, #steps do
		total += (steps[i].position - steps[i - 1].position).Magnitude
	end

	return total
end

function RouteMemory.describe(route)
	return string.format(
		"%s '%s' [%s %s, %d steps, reliability %.2f, %d ok / %d failed]",
		route.id, route.name, route.source, route.kind, #route.steps, route.score, route.successes, route.failures
	)
end

function RouteMemory.finalize(route, source, name, score)
	local now = os.clock()

	route.id = "R" .. RouteMemory.nextId
	RouteMemory.nextId += 1

	route.source = source
	route.name = name or route.obstacle
	route.score = score or BYPASS_START_SCORE
	route.successes = 0
	route.failures = 0
	route.uses = 0
	route.observed = source == "player" and 1 or 0
	route.lastSeen = now
	route.lastUsed = now
	route.blockedUntil = 0
	route.rejectedUntil = 0
	route.stale = 0
	route.length = stepsLength(route.steps)
	route.gain = route.destination.Y - route.start.Y
	route.side = route.side or 0
	route.radius = route.radius or BYPASS_ENTRY_RANGE
	route.destinationRadius = route.destinationRadius or LEARNED_DESTINATION_RADIUS

	return route
end

function RouteMemory.fromSeed(seed)
	local function toFeet(position)
		return Vector3.new(position.X, position.Y - SEED_ROOT_HEIGHT, position.Z)
	end

	local steps = {{mode = "walk", position = toFeet(seed.start), label = "known starting position"}}
	local hasJump = false

	for _, step in ipairs(seed.steps) do
		local mode = step.mode or "jump"

		if mode ~= "walk" then
			hasJump = true
		end

		steps[#steps + 1] = {
			mode = mode,
			position = toFeet(step.position),
			label = step.label,
			maxAttempts = step.maxAttempts,
		}
	end

	if #steps < 2 then
		steps[2] = {mode = "jump", position = toFeet(seed.destination), label = "destination"}
		hasJump = true
	end

	local route = {
		kind = hasJump and "jump" or "around",
		obstacle = seed.obstacle,
		obstaclePos = toFeet(seed.start),
		start = steps[1].position,
		destination = steps[#steps].position,
		steps = steps,
		reversible = seed.reversible == true and not hasJump,
		side = 0,
		radius = seed.radius or SEED_RADIUS,
		destinationRadius = seed.destinationRadius or SEED_DESTINATION_RADIUS,
	}

	return RouteMemory.finalize(route, "seed", seed.name, SEED_START_SCORE)
end

function RouteMemory.fromObservation(obs)
	if obs.kind == "around" then
		local points = obs.points
		local side = obs.side

		if #points < 2 then
			return nil
		end

		-- canonical direction, so the same route seen from either end is one memory
		local first, last = points[1], points[#points]

		if first.X > last.X or (first.X == last.X and first.Z > last.Z) then
			local reversed = {}

			for i = #points, 1, -1 do
				reversed[#reversed + 1] = points[i]
			end

			points = reversed
			side = -side
		end

		local steps = {}

		for i, point in ipairs(points) do
			steps[i] = {mode = "walk", position = point}
		end

		local route = {
			kind = "around",
			obstacle = "Wall / corner (walk around)",
			obstaclePos = obs.obstaclePos,
			start = points[1],
			destination = points[#points],
			steps = steps,
			reversible = true,
			side = side,
		}

		return RouteMemory.finalize(route, "player", nil, BYPASS_START_SCORE)
	end

	if obs.kind == "jump" then
		local steps = {{mode = "walk", position = obs.start, label = "where the player started jumping"}}

		for _, step in ipairs(obs.steps) do
			steps[#steps + 1] = {mode = step.mode, position = step.position}
		end

		local label = obs.gain >= CLIMB_MIN_GAIN and "Elevated terrain (climb)" or "Barrier (jump over)"

		local route = {
			kind = "jump",
			obstacle = label,
			obstaclePos = obs.obstaclePos,
			start = obs.start,
			destination = obs.destination,
			steps = steps,
			reversible = false,
			side = 0,
		}

		return RouteMemory.finalize(route, "player", nil, BYPASS_START_SCORE)
	end

	return nil
end

-- Routes that start close together are alternatives for the same obstacle.
function RouteMemory.siblings(route)
	local result = {}

	for _, other in ipairs(RouteMemory.routes) do
		if other ~= route
			and flatDistance(other.start, route.start) <= ROUTE_CLUSTER_RADIUS
			and flatDistance(other.destination, route.destination) <= ROUTE_CLUSTER_RADIUS * 2 then
			result[#result + 1] = other
		end
	end

	return result
end

function RouteMemory.findSimilar(route)
	local mergeDistance = route.kind == "jump" and JUMP_MERGE_DISTANCE or BYPASS_MERGE_DISTANCE

	for _, existing in ipairs(RouteMemory.routes) do
		if existing.kind == route.kind
			and existing.side == route.side
			and flatDistance(existing.start, route.start) <= mergeDistance
			and flatDistance(existing.destination, route.destination) <= mergeDistance
			and math.abs(existing.destination.Y - route.destination.Y) <= 6 then
			return existing
		end
	end

	return nil
end

local function worstRoute(list)
	local worst, worstValue = nil, math.huge

	for _, route in ipairs(list) do
		-- built-in knowledge is evicted last; otherwise lowest reliability, then oldest
		local value = route.score + (route.source == "seed" and 100 or 0) + math.min(route.lastSeen, route.lastUsed) * 1e-7

		if value < worstValue then
			worstValue = value
			worst = route
		end
	end

	return worst
end

function RouteMemory.remove(route, reason)
	local routes = RouteMemory.routes

	for i = #routes, 1, -1 do
		if routes[i] == route then
			table.remove(routes, i)
			Log.event("Memory", "route discarded:", RouteMemory.describe(route), "- reason:", reason)
			return
		end
	end
end

function RouteMemory.add(route)
	local siblings = RouteMemory.siblings(route)

	if #siblings >= MAX_ALTERNATIVES_PER_OBSTACLE then
		RouteMemory.remove(worstRoute(siblings), "too many alternatives for this obstacle")
	end

	if #RouteMemory.routes >= MAX_BYPASSES then
		RouteMemory.remove(worstRoute(RouteMemory.routes), "memory full")
	end

	table.insert(RouteMemory.routes, route)

	Log.event(
		"Memory", "route saved:", RouteMemory.describe(route),
		"| obstacle:", route.obstacle, "at", route.obstaclePos,
		"| start", route.start, "-> destination", route.destination,
		"|", #route.steps, "waypoints stored |", #RouteMemory.siblings(route), "alternative(s) for this obstacle"
	)
end

-- Replaces the steps of a stored route with a clearly better observed one.
function RouteMemory.updateSteps(existing, better)
	local oldSteps, oldLength = #existing.steps, existing.length

	existing.steps = better.steps
	existing.start = better.start
	existing.destination = better.destination
	existing.length = better.length
	existing.gain = better.gain

	Log.event(
		"Memory", "route updated:", existing.id, "'" .. existing.name .. "' -",
		"waypoints", oldSteps, "->", #better.steps, ", length", oldLength, "->", better.length, "studs (the player found a shorter way)"
	)
end

function RouteMemory.prune()
	local now = os.clock()
	local routes = RouteMemory.routes

	for i = #routes, 1, -1 do
		local route = routes[i]

		if route.source ~= "seed" then -- built-in knowledge is never aged out
			local lastTouched = math.max(route.lastSeen, route.lastUsed)

			if route.score < BYPASS_MIN_SCORE then
				RouteMemory.remove(route, "reliability too low")
			elseif now - lastTouched > BYPASS_MEMORY_LIFETIME then
				RouteMemory.remove(route, "not seen or used for a long time")
			end
		end
	end
end

--==================================================
-- PERSISTENT LEARNED MEMORY (LEARNED000)
-- Stores player-discovered routes between Roblox server sessions.
--==================================================

local LearnedStore = nil
local learnedSaveQueued = false
local learnedLoaded = false
local learnedDirty = false

if PERSISTENT_LEARNING_ENABLED then
	local ok, result = pcall(function()
		return DataStoreService:GetDataStore(LEARNED_DATASTORE_NAME)
	end)
	if ok then
		LearnedStore = result
	else
		warn("[LEARNED000] Could not access DataStore:", result)
	end
end

local function packPosition(position)
	return {x = position.X, y = position.Y, z = position.Z}
end

local function unpackPosition(value)
	if type(value) ~= "table" or type(value.x) ~= "number"
		or type(value.y) ~= "number" or type(value.z) ~= "number" then
		return nil
	end
	return Vector3.new(value.x, value.y, value.z)
end

local function packLearnedRoute(route)
	local packedSteps = {}
	for _, step in ipairs(route.steps or {}) do
		local position = packPosition(step.position)
		packedSteps[#packedSteps + 1] = {
			mode = step.mode or "walk",
			position = position,
			label = step.label,
			maxAttempts = step.maxAttempts,
		}
	end
	return {
		id = route.id, name = route.name, source = "player", kind = route.kind,
		obstacle = route.obstacle, obstaclePos = packPosition(route.obstaclePos),
		start = packPosition(route.start), destination = packPosition(route.destination),
		steps = packedSteps, reversible = route.reversible == true, side = route.side or 0,
		radius = route.radius, destinationRadius = route.destinationRadius,
		score = route.score, successes = route.successes or 0, failures = route.failures or 0,
		uses = route.uses or 0, observed = route.observed or 0, length = route.length, gain = route.gain,
	}
end

local function unpackLearnedRoute(data)
	if type(data) ~= "table" or type(data.steps) ~= "table" or #data.steps < 2 then
		return nil
	end
	local start = unpackPosition(data.start)
	local destination = unpackPosition(data.destination)
	local obstaclePos = unpackPosition(data.obstaclePos)
	if not start or not destination or not obstaclePos then return nil end
	local steps = {}
	for _, step in ipairs(data.steps) do
		local position = unpackPosition(step.position)
		if not position then return nil end
		local mode = step.mode
		if mode ~= "walk" and mode ~= "jump" and mode ~= "jumprepeat" then mode = "walk" end
		steps[#steps + 1] = {mode = mode, position = position, label = step.label, maxAttempts = step.maxAttempts}
	end
	local route = {
		id = type(data.id) == "string" and data.id or ("R" .. RouteMemory.nextId),
		name = type(data.name) == "string" and data.name or tostring(data.obstacle or "Learned route"),
		source = "player", kind = data.kind == "jump" and "jump" or "around",
		obstacle = type(data.obstacle) == "string" and data.obstacle or "Unknown obstacle",
		obstaclePos = obstaclePos, start = start, destination = destination, steps = steps,
		reversible = data.reversible == true, side = tonumber(data.side) or 0,
		radius = tonumber(data.radius) or BYPASS_ENTRY_RANGE,
		destinationRadius = tonumber(data.destinationRadius) or LEARNED_DESTINATION_RADIUS,
		score = math.clamp(tonumber(data.score) or BYPASS_START_SCORE, BYPASS_MIN_SCORE, BYPASS_MAX_SCORE),
		successes = math.max(0, tonumber(data.successes) or 0),
		failures = math.max(0, tonumber(data.failures) or 0),
		uses = math.max(0, tonumber(data.uses) or 0),
		observed = math.max(0, tonumber(data.observed) or 0),
		lastSeen = os.clock(), lastUsed = os.clock(), blockedUntil = 0, rejectedUntil = 0, stale = 0,
	}
	route.length = tonumber(data.length) or stepsLength(steps)
	route.gain = tonumber(data.gain) or (destination.Y - start.Y)
	return route
end

local function saveLearnedMemory()
	if not LearnedStore or not learnedLoaded then return end
	local packedRoutes = {}
	for _, route in ipairs(RouteMemory.routes) do
		if route.source ~= "seed" then
			packedRoutes[#packedRoutes + 1] = packLearnedRoute(route)
		end
	end
	while #packedRoutes > LEARNED_MAX_SAVED_ROUTES do
		table.remove(packedRoutes, 1)
	end
	local payload = {format = LEARNED_SCHEMA, updatedAt = os.time(), routes = packedRoutes}
	local ok, err = pcall(function()
		LearnedStore:SetAsync(LEARNED_DATASTORE_KEY, payload)
	end)
	if ok then
		learnedDirty = false
		Log.event("Memory", "[LEARNED000] saved", #packedRoutes, "learned route(s) to persistent memory")
	else
		warn("[LEARNED000] Save failed; memory remains in this server:", err)
	end
end

local function queueLearnedSave()
	if not LearnedStore or not learnedLoaded then return end
	learnedDirty = true
	if learnedSaveQueued then return end
	learnedSaveQueued = true
	task.delay(LEARNED_AUTOSAVE_DELAY, function()
		learnedSaveQueued = false
		if learnedDirty then saveLearnedMemory() end
	end)
end

local function loadLearnedMemory()
	if not LearnedStore then
		learnedLoaded = true
		return
	end
	local ok, data = pcall(function()
		return LearnedStore:GetAsync(LEARNED_DATASTORE_KEY)
	end)
	if not ok then
		warn("[LEARNED000] Load failed; starting with built-in memories only:", data)
		learnedLoaded = true
		return
	end
	if type(data) == "table" and type(data.routes) == "table" then
		for _, saved in ipairs(data.routes) do
			local route = unpackLearnedRoute(saved)
			if route then
				RouteMemory.add(route)
				local numericId = tonumber(string.match(route.id, "^R(%d+)$"))
				if numericId then RouteMemory.nextId = math.max(RouteMemory.nextId, numericId + 1) end
			end
		end
		Log.event("Memory", "[LEARNED000] restored", #RouteMemory.routes, "route(s); format", tostring(data.format or "legacy"))
	else
		Log.event("Memory", "[LEARNED000] no previous memory found; creating a new learning record")
	end
	learnedLoaded = true
end

--==================================================
-- LEARNING SYSTEM (NEW)
-- Turns observations and outcomes into knowledge and reliability.
--==================================================

function Learning.loadSeeds()
	if not SEEDED_MEMORIES_ENABLED then
		return
	end

	for _, seed in ipairs(SEEDED_MEMORIES) do
		local route = RouteMemory.fromSeed(seed)

		RouteMemory.add(route)

		Log.event(
			"Learning", "loaded built-in memory '" .. seed.name .. "': obstacle =", seed.obstacle,
			"| start", seed.start, "-> destination", seed.destination, "|", #seed.steps, " step(s)"
		)
	end
end

-- A new movement pattern was observed: record it, merge it with known routes, or improve a known route.
function Learning.ingest(obs)
	local route = RouteMemory.fromObservation(obs)

	if not route then
		return
	end

	local existing = RouteMemory.findSimilar(route)

	if existing then
		local before = existing.score

		existing.observed += 1
		existing.lastSeen = os.clock()
		existing.score = math.min(BYPASS_MAX_SCORE, existing.score + BYPASS_OBSERVED_REWARD)

		Log.event(
			"Learning", "the player used a known route again:", existing.id, "'" .. existing.name .. "'",
			"(observed", existing.observed, "times) - reliability", before, "->", existing.score
		)

		if route.length < existing.length * ROUTE_BETTER_RATIO
			and (existing.source ~= "seed" or SEED_UPDATABLE) then
			RouteMemory.updateSteps(existing, route)
			Log.event("Learning", "better route learned for", existing.obstacle, "- future navigation will use the shorter steps")
		end
		queueLearnedSave()
		return
	end

	RouteMemory.add(route)
	queueLearnedSave()

	Log.event(
		"Learning", "NEW knowledge learned from the player:", route.kind, "route around/over", route.obstacle,
		"| side", route.side == 1 and "right" or (route.side == -1 and "left" or "n/a"),
		"|", #route.steps, "steps, length", route.length, ", elevation gain", route.gain
	)

	local siblings = RouteMemory.siblings(route)

	if #siblings > 0 then
		Log.event("Learning", "this is an additional alternative for the obstacle (now", #siblings + 1, "known routes) - the rig can pick whichever proves most reliable")
	end
end

-- How far along the active route the rig got (0..1), measured towards the route's last step.
function Learning.progress()
	if not bypassState.finalPosition then
		return 0
	end

	local feet = getPosition() - Vector3.new(0, FEET_OFFSET, 0)
	local remaining = (feet - bypassState.finalPosition).Magnitude

	return math.clamp(1 - remaining / math.max(bypassState.startDistance, 1), 0, 1)
end

-- Obstacle memory learns from route outcomes: which obstacles can be jumped / bypassed.
function Learning.recordObstacleOutcome(route, success)
	if not route.obstaclePos then
		return
	end

	local _, obstacle = getObstacle(route.obstaclePos, true)
	obstacle.lastSeen = os.clock()

	if route.kind == "jump" then
		if success then
			obstacle.jumpSuccess += 1
			obstacle.jumpable = true
		else
			obstacle.jumpFail += 1
		end
	else
		if success then
			obstacle.bypassSuccess = (obstacle.bypassSuccess or 0) + 1
		else
			obstacle.bypassFail = (obstacle.bypassFail or 0) + 1
		end
	end
end

-- Called by the main AI when it stops following a learned route.
function Learning.settleActive(success, neutral, reason)
	local route = bypassState.current

	if not route then
		return
	end

	local info = {
		progress = Learning.progress(),
		elapsed = os.clock() - bypassState.startedAt,
		approach = bypassState.approach,
	}

	bypassState.current = nil

	if neutral then
		Log.event(
			"Learning", "route", route.id, "'" .. route.name .. "' ended inconclusively (" .. tostring(reason or "interrupted") .. ") - reliability unchanged,",
			math.floor(info.progress * 100), "% progress"
		)
		return
	end

	Bus.emit("outcome", route, success, reason, info)
end

function Learning.onOutcome(route, success, reason, info)
	local now = os.clock()
	local before = route.score

	route.lastUsed = now

	if success then
		route.successes += 1
		route.score = math.min(BYPASS_MAX_SCORE, route.score + BYPASS_SUCCESS_REWARD)
		route.blockedUntil = now + 10 -- prevent infinite re-trigger loop right after completing`
		route.stale = 0

		if info.approach then
			route.approach = info.approach -- remember the approach direction that worked
		end

		Learning.recordObstacleOutcome(route, true)

		Log.event(
			"Learning", "route SUCCESSFUL:", route.id, "'" .. route.name .. "' -", tostring(reason),
			"| took", info.elapsed, "s | reliability", before, "->", route.score,
			"| record", route.successes, "ok /", route.failures, "failed"
		)
		Log.event("Learning", "decision: route", route.id, "now ranks higher for", route.obstacle, "- the rig will prefer it next time")
		queueLearnedSave()
	else
		route.failures += 1
		route.score -= BYPASS_FAILURE_PENALTY
		route.blockedUntil = now + BYPASS_RETRY_COOLDOWN

		Learning.recordObstacleOutcome(route, false)

		Log.event(
			"Learning", "route FAILED:", route.id, "'" .. route.name .. "' -", tostring(reason),
			"| progress", math.floor(info.progress * 100), "% | reliability", before, "->", route.score,
			"| record", route.successes, "ok /", route.failures, "failed"
		)

		if route.score < BYPASS_MIN_SCORE then
			if route.source == "seed" then
				route.score = BYPASS_MIN_SCORE
				route.blockedUntil = now + BYPASS_RETRY_COOLDOWN * 4

				Log.event("Memory", "built-in route", route.id, "demoted to the lowest priority (kept, retried after", BYPASS_RETRY_COOLDOWN * 4, "s)")
			else
				RouteMemory.remove(route, "failed too often")
			end
		end

		local available = 0

		for _, sibling in ipairs(RouteMemory.siblings(route)) do
			if sibling.blockedUntil <= now and sibling.score >= BYPASS_MIN_SCORE then
				available += 1
			end
		end

		Log.event(
			"Learning", "decision: route", route.id, "is on cooldown for", BYPASS_RETRY_COOLDOWN, "s;",
			available, "alternative route(s) remain; otherwise the rig falls back to PathfindingService"
		)
		queueLearnedSave()
	end
end

--==================================================
-- OBSTACLE GUIDANCE SYSTEM (NEW)
-- Recognises obstacles and RETURNS navigation decisions. The main AI adopts them
-- (see applyBypass); guided jump steps are issued through the existing jump system.
--==================================================

-- What does the rig know about the obstacle that stopped it?
function ObstacleGuidance.recognize(obstacle, hit, position)
	local at = hit and hit.Position or position
	local jumpRoutes, aroundRoutes = 0, 0

	for _, route in ipairs(RouteMemory.routes) do
		if route.score >= BYPASS_MIN_SCORE
			and (flatDistance(route.obstaclePos, at) <= BYPASS_OBSTACLE_MATCH_RANGE
				or flatDistance(route.start, at) <= BYPASS_OBSTACLE_MATCH_RANGE) then
			if route.kind == "jump" then
				jumpRoutes += 1
			else
				aroundRoutes += 1
			end
		end
	end

	local class

	if jumpRoutes > 0 then
		class = "JUMPABLE (a known jump route exists)"
	elseif aroundRoutes > 0 then
		class = "BYPASSABLE (a known route goes around it)"
	elseif obstacle.jumpSuccess > obstacle.jumpFail then
		class = "JUMPABLE (jumped successfully before)"
	elseif obstacle.detourFail >= MAX_DETOUR_FAILURES and obstacle.jumpFail >= MAX_JUMP_FAILURES then
		class = "NEEDS AN ALTERNATIVE ROUTE (walking around and jumping both failed)"
	else
		class = "unknown"
	end

	Log.event(
		"Obstacle", "obstacle recognised near", at, "- class:", class,
		"| blocked", obstacle.blocks, "times | jumps ok/failed", obstacle.jumpSuccess, "/", obstacle.jumpFail,
		"| known routes nearby:", jumpRoutes + aroundRoutes
	)

	return class
end

-- Works out how the rig could use one stored route from where it stands (no casts yet).
-- Returns a candidate, or nil plus the reason it does not apply.
function ObstacleGuidance.buildCandidate(route, reversed, position, targetPosition)
	if reversed and not route.reversible then
		return nil, "route cannot be used backwards"
	end

	local steps = route.steps
	local count = #steps
	local feetY = position.Y - FEET_OFFSET

	-- the rig may join the route at any step it is close to
	local nearestIndex, nearestDistance = nil, math.huge

	for i = 1, count do
		local point = stepAt(steps, count, reversed, i).position

		if math.abs(point.Y - feetY) <= BYPASS_HEIGHT_TOLERANCE then
			local distance = flatDistance(point, position)

			if distance < nearestDistance then
				nearestDistance = distance
				nearestIndex = i
			end
		end
	end

	if not nearestIndex or nearestDistance > route.radius then
		return nil, "rig is not near the route"
	end

	local startIndex = nearestIndex
	local nearestStep = stepAt(steps, count, reversed, nearestIndex)

	if startIndex < count then
		if nearestDistance <= GUIDED_REACH_DISTANCE then
			startIndex += 1 -- already standing at that step: continue with the next one
		elseif nearestStep.mode == "walk" then
			local following = stepAt(steps, count, reversed, startIndex + 1).position
			local ahead = Vector3.new(following.X - nearestStep.position.X, 0, following.Z - nearestStep.position.Z)
			local toRig = Vector3.new(position.X - nearestStep.position.X, 0, position.Z - nearestStep.position.Z)

			if ahead:Dot(toRig) > 0 then
				startIndex += 1 -- already past this waypoint
			end
		end
	end

	local startStep = stepAt(steps, count, reversed, startIndex)
	local lastStep = stepAt(steps, count, reversed, count)
	local destination = lastStep.position

	if startIndex == count and nearestDistance <= GUIDED_REACH_DISTANCE then
		return nil, "rig is already at the end of the route"
	end

	-- is this route relevant to where the player is?
	local targetFeetY = targetPosition.Y - TARGET_ROOT_HEIGHT
	local why

	if flatDistance(destination, targetPosition) <= route.destinationRadius
		and math.abs(targetFeetY - destination.Y) <= 12 then
		why = string.format("the player is near the route's destination (%.0f studs away)", flatDistance(destination, targetPosition))
	else
		local routeDirection = Vector3.new(destination.X - startStep.position.X, 0, destination.Z - startStep.position.Z)
		local goalDirection = Vector3.new(targetPosition.X - position.X, 0, targetPosition.Z - position.Z)

		if routeDirection.Magnitude < 0.5 or goalDirection.Magnitude < 0.5 then
			return nil, "route and goal directions are undefined"
		end

		local alignment = routeDirection.Unit:Dot(goalDirection.Unit)

		if alignment < BYPASS_MIN_ALIGNMENT then
			return nil, "route does not lead towards the player"
		end

		why = string.format("the route heads towards the player (alignment %.2f)", alignment)
	end

	-- a climbing route is only relevant if the player really is up there (and a descending one down there)
	if math.abs(route.gain) >= CLIMB_MIN_GAIN then
		local rise = targetFeetY - feetY

		if rise * route.gain <= 0 or math.abs(rise) < math.abs(route.gain) * 0.5 then
			return nil, "player is not at the elevation this route leads to"
		end
	end

	local currentDistToPlayer = (targetPosition - position).Magnitude
	local endDistToPlayer = (targetPosition - destination).Magnitude
	if endDistToPlayer >= currentDistToPlayer - 4 then
		return nil, "route destination does not bring the rig closer to the player"
	end

	local plan = {}
	local cost = (startStep.position - position).Magnitude
	local previousPosition = startStep.position
	local hasJump = false

	for i = startIndex, count do
		local step = stepAt(steps, count, reversed, i)
		local item = {
			Position = step.position,
			Action = Enum.PathWaypointAction.Walk,
			Route = route,
			StepIndex = i,
			Label = step.label,
		}

		if step.mode ~= "walk" then
			hasJump = true
			item.Action = Enum.PathWaypointAction.Custom -- handled by guidance, not by tryPathJump
			item.Guided = {
				mode = step.mode,
				attempts = 0,
				maxAttempts = step.maxAttempts
					or (step.mode == "jumprepeat" and GUIDED_MAX_ATTEMPTS_REPEAT or GUIDED_MAX_ATTEMPTS_JUMP),
			}
		end

		plan[#plan + 1] = item
		cost += (step.position - previousPosition).Magnitude
		previousPosition = step.position
	end

	if hasJump and not JUMP_ENABLED then
		return nil, "route needs jumping but jumping is disabled"
	end

	cost += (destination - targetPosition).Magnitude

	-- trusted routes rank as if they were shorter; the approach direction that worked before is preferred
	local rank = cost * (2 / (1 + route.score))
	local approach = flatUnit(startStep.position - position)

	if route.approach and approach then
		rank *= 1.15 - 0.15 * math.max(0, route.approach:Dot(approach))
	end

	return {
		route = route,
		reversed = reversed,
		plan = plan,
		cost = cost,
		rank = rank,
		why = why,
	}
end

-- Checks the route with the rig's own body and the current environment before relying on it.
-- Returns ok, reason, isStale (stale = the environment no longer matches the stored route).
function ObstacleGuidance.validate(candidate, position, targetPosition, requireClearExit)
	local previousRig = position
	local previousFeetY = position.Y - FEET_OFFSET

	for index, item in ipairs(candidate.plan) do
		local point = item.Position

		if item.Guided then
			local gap = point.Y - previousFeetY
			local allowed = JUMP_LIFT_MAX * item.Guided.maxAttempts

			if gap > allowed then
				return false, string.format("step %d needs a %.1f stud climb, more than the rig can jump", index, gap), false
			end

			if GUIDED_GROUND_CHECK and not hasGroundNear(point) then
				return false, string.format("no ground found at step %d (the environment changed?)", index), true
			end
		else
			local hit = probeSegment(previousRig, point)

			if hit then
				return false, string.format("the rig-sized probe is blocked before step %d (hit %s)", index, hit.Instance.Name), false
			end
		end

		previousRig = toRigLevel(point)
		previousFeetY = point.Y
	end

	if requireClearExit and probeSegment(previousRig, targetPosition) then
		return false, "the player still could not be reached directly from the end of the route", false
	end

	return true
end

-- DECISION: normal pathfinding or learned navigation? Returns a decision for the main AI, or nil.
--   ctx = {position, target, hit?, reason, requireClearExit?, maxCost?, proactive?, directClear?}
function ObstacleGuidance.suggest(ctx)
	local routes = RouteMemory.routes

	if not PLAYER_LEARNING_ENABLED or #routes == 0 or not ctx.target then
		return nil
	end

	local now = os.clock()
	local position = ctx.position
	local candidates = {}
	local onCooldown = 0

	for _, route in ipairs(routes) do
		local relevantHere = not ctx.hit
			or flatDistance(route.obstaclePos, ctx.hit.Position) <= BYPASS_OBSTACLE_MATCH_RANGE
			or flatDistance(route.start, ctx.hit.Position) <= BYPASS_OBSTACLE_MATCH_RANGE

		if route.score >= BYPASS_MIN_SCORE
			and route.rejectedUntil <= now
			and relevantHere
			and not (ctx.proactive and route.score < GUIDANCE_PROACTIVE_MIN_SCORE)
			and not (ctx.proactive and ctx.directClear and route.kind == "around") then

			if route.blockedUntil > now then
				onCooldown += 1
			else
				for _, reversed in ipairs(ORIENTATIONS) do
					local candidate = ObstacleGuidance.buildCandidate(route, reversed, position, ctx.target)

					if candidate and (not ctx.maxCost or candidate.cost < ctx.maxCost) then
						candidates[#candidates + 1] = candidate
					end
				end
			end
		end
	end

	if #candidates == 0 then
		if onCooldown > 0 then
			Log.verbose("Navigation", "cooldown", 2, "known routes exist but", onCooldown, "are on cooldown after failing - using PathfindingService")
		end

		return nil
	end

	table.sort(candidates, function(a, b)
		return a.rank < b.rank
	end)

	for i = 1, math.min(#candidates, BYPASS_MAX_VALIDATIONS) do
		local candidate = candidates[i]
		local route = candidate.route
		local ok, reason, stale = ObstacleGuidance.validate(candidate, position, ctx.target, ctx.requireClearExit)

		if ok then
			route.stale = 0

			Log.event("Memory", "route retrieved:", RouteMemory.describe(route), "for obstacle", route.obstacle, "at", route.obstaclePos)
			Log.event(
				"Navigation", "using LEARNED navigation instead of plain PathfindingService |",
				"trigger:", ctx.reason, "| chosen because", candidate.why,
				"| estimated cost", candidate.cost, "studs | rank", candidate.rank
			)

			if route.source == "player" then
				Log.event("Navigation", "following a movement pattern learned from the player (", route.kind, "route, side", route.side, ")")
			else
				Log.event("Navigation", "applying built-in memory", "'" .. route.name .. "'", "-", #candidate.plan, "step(s) to execute")
			end

			if i > 1 or onCooldown > 0 then
				Log.event(
					"Navigation", "ALTERNATIVE route selected -", onCooldown, "better-known route(s) on cooldown,",
					i - 1, "candidate(s) rejected by validation"
				)
			end

			for _, item in ipairs(candidate.plan) do
				if item.Guided then
					Log.event("Obstacle", "strategy:", item.Guided.mode, "to", item.Position, item.Label and ("(" .. item.Label .. ")") or "", "- up to", item.Guided.maxAttempts, "attempts")
				end
			end

			return candidate
		end

		route.rejectedUntil = now + BYPASS_REJECT_COOLDOWN

		Log.event("Memory", "route", route.id, "'" .. route.name .. "' not usable now:", reason)

		if stale then
			route.stale += 1

			if route.stale >= BYPASS_STALE_LIMIT then
				route.stale = 0

				if route.source == "seed" then
					route.score = math.max(BYPASS_MIN_SCORE, route.score - BYPASS_FAILURE_PENALTY)
					Log.event("Memory", "built-in route", route.id, "invalidated repeatedly (environment changed) - priority lowered to", route.score)
				else
					RouteMemory.remove(route, "outdated: the environment no longer matches the route")
				end
			end
		end
	end

	return nil
end

-- Issues the repeated / lifted jumps of a guided step through the EXISTING jump system.
-- Returns "jumped", "waiting", "exhausted" or nil (nothing to do).
function ObstacleGuidance.driveJumps(now, force)
	if not bypassState.current then
		return nil
	end

	local waypoint = waypoints[currentWaypoint]
	local guided = type(waypoint) == "table" and waypoint.Guided or nil

	if not guided then
		return nil
	end

	if jumpState.active or jumpState.pending then
		return "waiting"
	end

	-- Humanoid jumps must wait for a real landing. Setting Jump every frame while
	-- airborne does not create faster jumps; it is usually ignored by Roblox.
	if rigHumanoid and USE_HUMANOID_JUMP_IF_PRESENT
		and rigHumanoid.FloorMaterial == Enum.Material.Air then
		return "waiting"
	end

	local position = getPosition()
	local flat = Vector3.new(waypoint.Position.X - position.X, 0, waypoint.Position.Z - position.Z)
	local currentDistance = flat.Magnitude
	local blockedRecently = now - (stuckState.blockedAt or -math.huge) < 0.5

	-- Progress resets the no-progress attempt budget, so a long climb can use
	-- many jumps while a genuinely stuck jump still has a finite limit.
	if guided.bestDistance == nil then
		guided.bestDistance = currentDistance
	elseif currentDistance <= guided.bestDistance - 1.5 then
		guided.bestDistance = currentDistance
		guided.attempts = 0
		Log.event("Learning", "guided jump is making progress; retry budget refreshed", "distance to step", currentDistance)
	end

	if not (force or blockedRecently) and currentDistance > GUIDED_JUMP_TRIGGER_DISTANCE then
		return nil -- still approaching the obstacle
	end

	if not canStartJump(now, GUIDED_JUMP_COOLDOWN) then
		return "waiting"
	end

	if guided.attempts >= guided.maxAttempts then
		return "exhausted"
	end

	local gap = waypoint.Position.Y - (position.Y - FEET_OFFSET)

	if not (force or blockedRecently or guided.mode == "jumprepeat" or gap > GUIDED_MIN_GAP) then
		return nil
	end

	guided.attempts += 1

	if guided.attempts >= ENRAGE_JUMP_ATTEMPT then
		setEnraged(true, "reached jump attempt " .. guided.attempts)
	end

	local lift = math.clamp(gap, 0, JUMP_LIFT_MAX)
	local direction = flat.Magnitude > 0.01 and flat.Unit or rig:GetPivot().LookVector

	startJump(direction, nil, lift)
	pathState.waypointStartedAt = now -- jumping is progress: don't time the step out

	Log.event(
		"Obstacle", "guided", guided.mode, "attempt", guided.attempts, "/", guided.maxAttempts,
		"toward", waypoint.Position, waypoint.Label and ("(" .. waypoint.Label .. ")") or "",
		"- height gap", gap, "studs, lift", lift
	)

	return "jumped"
end

-- A guided step counts as reached by its own test (flat distance + height), which suits climbs.
-- Returns true if the plan advanced this frame (the caller skips the rest of the frame).
function ObstacleGuidance.advanceGuidedStep()
	if not bypassState.current then
		return false
	end

	local waypoint = waypoints[currentWaypoint]

	if not isLearnedWaypoint(waypoint) then
		return false
	end

	if waypoint.Guided and jumpState.active then
		return false -- don't count a position in mid-air
	end

	local position = getPosition()
	local flatDist = flatDistance(waypoint.Position, position)
	local heightDiff = math.abs((position.Y - FEET_OFFSET) - waypoint.Position.Y)

	if flatDist > GUIDED_REACH_DISTANCE or heightDiff > GUIDED_REACH_HEIGHT then
		return false
	end

	local total = #waypoints

	Log.event(
		"Navigation", "route", waypoint.Route.id, "step", currentWaypoint, "/", total, "reached",
		waypoint.Label and ("(" .. waypoint.Label .. ")") or "", "at", waypoint.Position
	)

	setEnraged(false, "reached guided step")
	currentWaypoint += 1
	pathState.waypointStartedAt = os.clock()

	if not waypoints[currentWaypoint] then
		finishBypass(true, false, "all steps reached - success condition met")
		pathState.suppressUntil = 0
		pathState.nextAllowed = 0
	end

	return true
end

function ObstacleGuidance.failRoute(reason)
	finishBypass(false, false, reason)
	requestAlternativeRoute()
end

-- The rig is stuck while following a learned route. Guided jump steps keep trying; anything else fails.
function ObstacleGuidance.onStuck(position, hit)
	local result = ObstacleGuidance.driveJumps(os.clock(), true)

	return result == "jumped" or result == "waiting"
end

-- Before getting stuck: does the rig stand at a place it knows how to handle?
function ObstacleGuidance.scan(targetRoot)
	if #RouteMemory.routes == 0 or jumpState.active or jumpState.pending then
		return
	end

	local now = os.clock()
	local position = getPosition()
	local nearKnownObstacle = false

	for _, route in ipairs(RouteMemory.routes) do
		if route.blockedUntil <= now and flatDistance(route.start, position) <= GUIDANCE_PROACTIVE_RANGE then
			nearKnownObstacle = true
			break
		end
	end

	if not nearKnownObstacle then
		return
	end

	local targetPosition = targetRoot.Position
	local directClear = hasLineOfSight(targetRoot) and not segmentBlocked(position, targetPosition)

	local decision = ObstacleGuidance.suggest({
		position = position,
		target = targetPosition,
		reason = "rig is standing at a known obstacle (proactive lookup)",
		proactive = true,
		directClear = directClear,
	})

	if decision then
		applyBypass(decision, targetPosition)
	end
end

-- Every frame (cheap): keeps an adopted route running, drives guided jumps, does the proactive lookup.
function ObstacleGuidance.update(deltaTime, targetRoot)
	if not PLAYER_LEARNING_ENABLED then
		return
	end

	local now = os.clock()

	if bypassState.current then
		pathState.suppressUntil = math.max(pathState.suppressUntil, now + 0.5)

		if now - bypassState.startedAt > BYPASS_MAX_FOLLOW_TIME then
			ObstacleGuidance.failRoute("took longer than " .. BYPASS_MAX_FOLLOW_TIME .. " s")
			return
		end

		if ObstacleGuidance.driveJumps(now, false) == "exhausted" then
			ObstacleGuidance.failRoute("jump attempts exhausted without reaching the step")
		end

		return
	end

	if now - guidanceState.lastScan < GUIDANCE_SCAN_INTERVAL then
		return
	end

	guidanceState.lastScan = now
	ObstacleGuidance.scan(targetRoot)
end

-- ---------- Wire the modules together ----------

Bus.on("observation", Learning.ingest)
Bus.on("outcome", Learning.onOutcome)

-- Load the existing LEARNED000 record before adding this script's built-in seeds.
loadLearnedMemory()
Learning.loadSeeds()

game:BindToClose(function()
	if learnedDirty then
		saveLearnedMemory()
	end
end)

-- ---------- Stuck detection ----------

local function resetStuckDetection()
	stuckState.accumulator = 0
	stuckState.lastPosition = nil
	stuckState.time = 0
	stuckState.attempts = 0
	stuckState.blocked = false
	stuckState.hit = nil
end

-- Decision ladder: learned / built-in route -> walk around -> jump -> alternative route
-- Returns true if the current plan (waypoints) was replaced.
local function handleStuck(direction, hit)
	local now = os.clock()
	local position = getPosition()

	if not hit then
		-- physically blocked without our probe noticing: look on demand
		hit = castBody(position, direction, PROBE_LOOKAHEAD + 1, LOW_PROBE_HEIGHT)

		if hit and hit.Normal.Y > WALKABLE_NORMAL_Y then
			hit = nil
		end
	end

	local obstaclePosition = hit and hit.Position or (position + direction * (RIG_RADIUS + 1))
	local _, obstacle = getObstacle(obstaclePosition, true)

	obstacle.blocks += 1
	obstacle.lastSeen = now
	stuckState.time = 0
	stuckState.attempts = 0

	-- did the previous detour at this obstacle fail to get us past it?
	if stuckState.detourObstacle == obstacle and now - stuckState.detourTime <= DETOUR_RETRY_WINDOW then
		obstacle.detourFail += 1
	end

	stuckState.detourObstacle = nil

	-- [GUIDANCE] what does the rig know about this obstacle?
	ObstacleGuidance.recognize(obstacle, hit, position)

	-- [GUIDANCE] stuck while following a route: guided jump steps keep trying, anything else means the route failed
	if bypassState.current then
		if ObstacleGuidance.onStuck(position, hit) then
			return false
		end

		finishBypass(false, false, "stuck while following the route")
	end

	-- [GUIDANCE] first choice: knowledge about this obstacle (built-in or learned from the player)
	if tryLearnedBypass(position, getTargetPosition(), hit, false, nil, "the rig is stuck at an obstacle") then
		return true
	end

	local planChanged = false

	local function attemptDetour()
		if not DETOUR_ENABLED or obstacle.detourFail >= MAX_DETOUR_FAILURES then
			return false
		end

		local points = findDetour(position, direction, obstacle)

		if not points then
			return false
		end

		applyDetour(points)
		stuckState.detourObstacle = obstacle
		stuckState.detourTime = now
		planChanged = true
		return true
	end

	local function attemptJump()
		if not JUMP_ENABLED then
			return false
		end

		if obstacle.jumpable == nil then
			obstacle.jumpable = checkJumpable(position, direction)
		end

		if not canJumpOver(obstacle) then
			return false
		end

		if canStartJump(now) then
			Log.event("Obstacle", "strategy: jumping over the obstacle (own attempt, no learned route)")
			startJump(direction, obstacle)
		end

		return true -- jumping (or waiting for cooldown)
	end

	local provenJumpable = obstacle.jumpSuccess > obstacle.jumpFail
	local handled

	if provenJumpable then
		handled = attemptJump() or attemptDetour()
	else
		handled = attemptDetour() or attemptJump() -- prefer walking around over jumping
	end

	if handled then
		return planChanged
	end

	-- nothing works here: throttle hopeless obstacles, otherwise try another route
	if obstacle.blocks > HARD_OBSTACLE_BLOCKS and now - obstacle.lastAlternative < HARD_OBSTACLE_RETRY then
		return false
	end

	obstacle.lastAlternative = now
	Log.event("Obstacle", "strategy: no walk-around, jump or learned route works here - falling back to an alternative PathfindingService route")
	requestAlternativeRoute()
	return true
end

-- Returns true if the plan changed this frame.
local function updateStuckDetection(deltaTime, destination)
	if jumpState.active or jumpState.pending then
		resetStuckDetection()
		return false
	end

	stuckState.accumulator += deltaTime

	if stuckState.accumulator < STUCK_CHECK_INTERVAL then
		return false
	end

	local interval = stuckState.accumulator
	stuckState.accumulator = 0

	local position = getPosition()
	local lastPosition = stuckState.lastPosition
	local blocked = stuckState.blocked
	local hit = stuckState.hit

	stuckState.lastPosition = position
	stuckState.blocked = false
	stuckState.hit = nil

	if not lastPosition then
		return false
	end

	local toDestination = Vector3.new(destination.X - position.X, 0, destination.Z - position.Z)
	local moved = Vector3.new(position.X - lastPosition.X, 0, position.Z - lastPosition.Z).Magnitude
	local expected = WALK_SPEED * interval

	if toDestination.Magnitude <= 1.5 or moved >= expected * STUCK_MIN_PROGRESS_RATIO then
		stuckState.time = 0
		stuckState.attempts = 0
		return false
	end

	stuckState.time += interval

	if blocked then
		stuckState.attempts += 1
	end

	local threshold = STUCK_TIME_THRESHOLD

	if hit then
		local _, known = getObstacle(hit.Position, false)

		if known and known.jumpSuccess > 0 and canJumpOver(known) then
			threshold *= LEARNED_JUMP_TIME_FACTOR -- known jumpable: react sooner
		end
	end

	if stuckState.time >= threshold or stuckState.attempts >= STUCK_ATTEMPT_THRESHOLD then
		return handleStuck(toDestination.Unit, hit)
	end

	return false
end

-- ---------- Maintenance ----------

local function updateLearningSystems(deltaTime)
	updateJump(deltaTime)

	local now = os.clock()

	if now - maintenanceState.lastFilter >= FILTER_REFRESH_INTERVAL then
		maintenanceState.lastFilter = now
		refreshObstacleFilter()
	end

	if now - maintenanceState.lastCleanup >= MEMORY_CLEANUP_INTERVAL then
		maintenanceState.lastCleanup = now

		for key, bucket in pairs(routeMemory) do
			for i = #bucket.routes, 1, -1 do
				if bucket.routes[i].score < ROUTE_MIN_SCORE then
					table.remove(bucket.routes, i)
				end
			end

			if #bucket.routes == 0 then
				routeMemory[key] = nil
			end
		end

		routeKeyCount = pruneMemory(routeMemory, MAX_ROUTE_KEYS, ROUTE_MEMORY_LIFETIME, "lastUsed")
		obstacleCount = pruneMemory(obstacleMemory, MAX_OBSTACLES, OBSTACLE_MEMORY_LIFETIME, "lastSeen")
		pathFailureCount = pruneMemory(pathFailures, MAX_FAILURE_ENTRIES, FAILURE_MEMORY_LIFETIME, "lastUsed")
		pruneBypassMemory() -- [PLAYER-LEARNING]
	end
end

--==================================================
-- COMPUTE PATH
--==================================================

local function calculatePath(targetPosition)
	if calculatingPath then
		return
	end

	calculatingPath = true

	-- [LEARNING] remember which plan this request belongs to
	local serial = pathState.serial
	local routeKey = routeKeyFor(getPosition(), targetPosition)

	task.spawn(function()
		local success = pcall(function()
			path:ComputeAsync(
				getPosition(),
				targetPosition
			)
		end)

		if pathState.serial ~= serial then
			-- [LEARNING] plan changed while computing (detour / alternative request): discard stale result
		elseif success and path.Status == Enum.PathStatus.Success then
			waypoints = copyWaypoints(path:GetWaypoints(), 1)
			currentWaypoint = 2
			onPathComputed(routeKey, targetPosition) -- [LEARNING]
		else
			onPathFailed(routeKey, targetPosition) -- [LEARNING]
		end

		calculatingPath = false
	end)
end

-- [LEARNING] Memory-first path request: reuse a remembered route if valid, otherwise compute.
local function requestPath(targetPosition)
	if calculatingPath then
		return
	end

	finishBypass(false, true, "a normal repath replaced it") -- [PLAYER-LEARNING] a normal repath ends any learned route still followed

	if tryReuseRoute(targetPosition) then
		return
	end

	calculatePath(targetPosition)
end

--==================================================
-- MOVE RIG
--==================================================

local function moveTowards(destination, deltaTime)
	local position = getPosition()

	local direction = destination - position
	local distance = direction.Magnitude

	if distance < 0.01 then
		return
	end

	local step = math.min(WALK_SPEED * deltaTime, distance)

	local newPosition = position + direction.Unit * step

	-- [LEARNING] while a jump arc is running it owns the Y axis
	if jumpState.active and jumpState.usesArc then
		newPosition = Vector3.new(newPosition.X, position.Y, newPosition.Z)
	end

	-- [LEARNING] hold position (but still turn) when a solid obstacle is in the way
	if OBSTACLE_BLOCKS_MOVEMENT and isMovementBlocked(position, direction, step) then
		newPosition = position
	end

	local lookDirection = Vector3.new(
		direction.X,
		0,
		direction.Z
	)

	if lookDirection.Magnitude > 0.01 then
		rig:PivotTo(
			CFrame.lookAt(
				newPosition,
				newPosition + lookDirection
			)
		)
	else
		rig:PivotTo(
			CFrame.new(newPosition) * rig:GetPivot().Rotation
		)
	end
end

--==================================================
-- KILL SYSTEM (PLAYER RESPAWN)
--==================================================
for _, part in ipairs(rig:GetDescendants()) do
	if part:IsA("BasePart") then
		part.Touched:Connect(function(otherPart)
			local character = otherPart.Parent
			if character and character ~= rig then
				local humanoid = character:FindFirstChildOfClass("Humanoid")
				if humanoid and humanoid.Health > 0 then
					humanoid.Health = 0 -- Instantly kills the player, triggering their respawn
				end
			end
		end)
	end
end

--==================================================
-- MAIN AI LOOP
--==================================================

RunService.Heartbeat:Connect(function(deltaTime)

	-- [NEW] BOT RESPAWN SYSTEM
	-- Check if the rig died or fell out of the world
	if rigHumanoid and (rigHumanoid.Health <= 0 or getPosition().Y <= workspace.FallenPartsDestroyHeight + 10) then
		rigHumanoid.Health = rigHumanoid.MaxHealth
		rig:PivotTo(initialSpawnCFrame)

		-- Reset navigation & learning states to avoid glitching after respawning
		waypoints = {}
		currentWaypoint = 1
		calculatingPath = false
		directChase = false
		jumpState.active = false
		jumpState.pending = false
		finishRoute(false, true)
		finishBypass(false, true, "rig respawned")
		resetStuckDetection()
		PlayerTracker.reset()

		if track.IsPlaying then
			track:Stop()
		end

		Log.event("Navigation", "Rig died or fell. Respawning at initial location.")
		return -- Skip this frame to allow physics to settle
	end

	-- [LEARNING] jump arc, jump evaluation, memory upkeep
	updateLearningSystems(deltaTime)

	-- ... (the rest of your heartbeat loop continues below)

	-- Find nearest player
	local character, distance = getNearestPlayer()

	if not character then
		waypoints = {}
		finishRoute(false, true) -- [LEARNING]
		finishBypass(false, true, "no player to chase") -- [PLAYER-LEARNING]
		resetTrail() -- [PLAYER-LEARNING]
		trackState.character = nil -- [PLAYER-LEARNING]
		resetStuckDetection() -- [LEARNING]

		if track.IsPlaying then
			track:Stop()
		end

		return
	end

	local target = character:FindFirstChild("HumanoidRootPart")

	if not target then
		return
	end

	currentTarget = character

	-- [PLAYER-LEARNING] watch how the player moves and learn routes from it
	updatePlayerTracking(character, target, deltaTime)

	-- Reward learned route as soon as the rig closes within 40 studs of the player
	if bypassState.current and distance <= LEARNED_ENGAGE_DISTANCE then
		settleBypassOnSight()
		waypoints = {}
		currentWaypoint = 1
		pathState.suppressUntil = 0
	end

	-- Stop when close enough
	if distance <= STOP_DISTANCE then
		settleBypassOnSight() -- [PLAYER-LEARNING] reached the player while following a learned route
		waypoints = {}
		finishRoute(true) -- [LEARNING] reached the player: the followed route worked
		resetStuckDetection() -- [LEARNING]

		if track.IsPlaying then
			track:Stop()
		end

		return
	end

	-- [GUIDANCE] keeps an adopted route running, drives guided jumps, looks up known obstacles
	ObstacleGuidance.update(deltaTime, target)

	-- Check direct visibility
	-- Keep tracing the player's learned curved route until within LEARNED_ENGAGE_DISTANCE (40 studs)
	local closeEnoughToDirectChase = distance <= LEARNED_ENGAGE_DISTANCE
	directChase = hasLineOfSight(target)
		and os.clock() >= pathState.suppressUntil
		and (not bypassState.current or closeEnoughToDirectChase)

	local destination

	if directChase then

		-- No obstacles: chase directly
		destination = target.Position

		-- Discard old path
		settleBypassOnSight() -- [PLAYER-LEARNING] judge a learned route when the player comes into view
		waypoints = {}
		currentWaypoint = 1

		finishRoute(true) -- [LEARNING] route led to visibility of the player

	else

		-- Obstacles: calculate path only when actually needed
		if shouldRepath(target.Position) then -- [LEARNING] was: os.clock() - lastRepath >= REPATH_INTERVAL
			lastRepath = os.clock()
			pathState.force = false
			requestPath(target.Position) -- [LEARNING] memory first, then PathfindingService
		end

		local waypoint = waypoints[currentWaypoint]

		if waypoint then
			destination = waypointMovementPosition(waypoint)
		end
	end

	-- No available destination
	if not destination then
		return
	end

	-- [GUIDANCE] guided steps (climbs, jumps) use their own "step reached" test
	if not directChase and ObstacleGuidance.advanceGuidedStep() then
		return
	end

	-- Advance waypoints
	if not directChase then
		local waypoint = waypoints[currentWaypoint]

		-- Learned route points are stored at feet level and already use their
		-- own feet-aware reach test above. Keep the original pivot-level test for
		-- PathfindingService and detour waypoints only.
		if waypoint and not isLearnedWaypoint(waypoint) then
			if (getPosition() - waypoint.Position).Magnitude
				<= WAYPOINT_REACHED_DISTANCE then

				currentWaypoint += 1
				pathState.waypointStartedAt = os.clock() -- [LEARNING]

				waypoint = waypoints[currentWaypoint]

				if not waypoint then
					onPathCompleted() -- [LEARNING]
					return
				end

				destination = waypointMovementPosition(waypoint)
			end
		end

		-- Learned route progress is governed by its route timeout and stuck logic;
		-- the short ordinary waypoint timeout is only for normal pathfinding.
		if waypoints[currentWaypoint] and not isLearnedWaypoint(waypoints[currentWaypoint])
			and os.clock() - pathState.waypointStartedAt > WAYPOINT_TIMEOUT then
			requestAlternativeRoute()
			return
		end

		-- [LEARNING] jump requested by the pathfinder itself
		local nextWaypoint = waypoints[currentWaypoint]

		if nextWaypoint then
			tryPathJump(nextWaypoint)
		end
	end

	-- [LEARNING] stuck detection (learned route / walk around / jump / alternative route)
	if updateStuckDetection(deltaTime, destination) then
		return
	end

	-- Play walking animation
	if not track.IsPlaying then
		track:Play()
	end

	-- Move!
	moveTowards(destination, deltaTime)

end)
