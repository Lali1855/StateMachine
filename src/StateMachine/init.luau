-- StateMachine.lua
local RunService = game:GetService("RunService")
local Signal = require(script.Utility.Signal)
local Janitor = require(script.Utility.Janitor)

local DefaultOptions = { UseHeartbeat = false, HeartbeatInterval = 0, Debug = false }

local StateMachine = {}
StateMachine.__index = StateMachine

StateMachine.State = require(script.Classes.State)
StateMachine.Transition = require(script.Classes.Transition)

-- Options: { UseHeartbeat = true/false, HeartbeatInterval = number (seconds), Debug = true/false }
function StateMachine.new(InitialStateName, StateFactories, Data, Options)
	assert(type(InitialStateName) == "string", "InitialStateName must be string")
	assert(type(StateFactories) == "table", "StateFactories must be table of factory functions")

	local self = setmetatable({}, StateMachine)
	self._Janitor = Janitor.new()
	self._States = {} -- Name -> instance
	self._Current = nil -- Name
	self._Previous = nil
	self._IsChangingState = false -- Reentrancy guard
	self._Destroyed = false

	-- Deep copy Options with defaults
	self._Options = { UseHeartbeat = false, HeartbeatInterval = 0, Debug = false }
	if Options then
		for K, V in pairs(Options) do
			self._Options[K] = V
		end
	end
	self._Debug = self._Options.Debug
	self._WarnErrors = self._Options.WarnErrors or false -- New: always log errors

	-- Deep copy Data to avoid external mutation
	self.Data = {}
	if Data then
		for K, V in pairs(Data) do
			self.Data[K] = V
		end
	end

	self.StateChanged = Signal.new()
	self.DataChanged = Signal.new()

	-- Build instances from factories
	for _, Factory in ipairs(StateFactories) do
		assert(type(Factory) == "function", "StateFactories must be functions")
		local State = Factory() -- Fresh instance

		assert(type(State.Name) == "string", "State factory must define State.Name")
		assert(self._States[State.Name] == nil, "Duplicate state name: " .. State.Name)

		State._Machine = self
		State._Janitor = Janitor.new()

		-- Transitions should be factories too; convert to instances
		local Instances = {}
		if type(State.Transitions) == "table" then
			for _, TFactory in ipairs(State.Transitions) do
				assert(type(TFactory) == "function", "Transition must be a factory function")
				local T = TFactory() -- Fresh transition instance
				T._State = State
				table.insert(Instances, T)
			end
		end
		State._Transitions = Instances
		self._States[State.Name] = State
	end

	-- Validate transition targets
	for _, State in pairs(self._States) do
		for _, T in ipairs(State._Transitions) do
			if type(T.Target) == "string" then
				assert(
					self._States[T.Target],
					string.format("Transition target '%s' not found in state '%s'", T.Target, State.Name)
				)
			end
		end
	end

	assert(self._States[InitialStateName], "Initial state not found: " .. InitialStateName)

	-- Heartbeat handling
	if self._Options.UseHeartbeat then
		local Last = 0
		local Conn = RunService.Heartbeat:Connect(function(Dt)
			if self._Destroyed then
				return
			end
			Last = Last + Dt
			local Interval = self._Options.HeartbeatInterval or 0
			if Interval == 0 or Last >= Interval then
				Last = 0
				self:_OnHeartbeat(Dt)
			end
		end)
		self._Janitor:Add(Conn)
	end

	-- Start at initial
	self:_changeStateInternal(InitialStateName, true)

	return self
end

function StateMachine:_OnHeartbeat(Dt)
	if self._Destroyed then
		return
	end
	local State = self._States[self._Current]
	if not State then
		return
	end

	if type(State.OnUpdate) == "function" then
		State.OnUpdate(State, self.Data, Dt)
	end

	for _, T in ipairs(State._Transitions) do
		if type(T.ShouldTrigger) == "function" then
			local Ok, Should = pcall(T.ShouldTrigger, T, State, self.Data)
			if Ok and Should then
				if type(T.Target) == "string" and self._States[T.Target] then
					self:ChangeState(T.Target)
					return
				end
			elseif not Ok then
				local ErrorMsg =
					string.format("StateMachine error in ShouldTrigger for state '%s': %s", State.Name, Should)
				if self._Debug then
					warn(ErrorMsg)
				elseif self._WarnErrors then
					warn(ErrorMsg) -- Always log in production if enabled
				end
			end
		end
	end
end

function StateMachine:GetCurrentState()
	return self._Current or ""
end

function StateMachine:GetPreviousState()
	return self._Previous or ""
end

function StateMachine:ChangeData(Key, NewValue)
	if self._Destroyed then
		return
	end
	local Old = self.Data[Key]
	if Old == NewValue then
		return
	end
	self.Data[Key] = NewValue

	local State = self._States[self._Current]
	if State and type(State.OnDataChanged) == "function" then
		task.spawn(State.OnDataChanged, State, self.Data, Key, NewValue, Old)
	end
	self.DataChanged:Fire(self.Data, Key, NewValue, Old)
end

function StateMachine:ChangeState(NewState)
	if self._Destroyed then
		return
	end
	assert(type(NewState) == "string", "ChangeState expects string")
	assert(self._States[NewState], "State not found: " .. tostring(NewState))

	if self._IsChangingState then
		if self._Debug then
			warn(string.format("StateMachine:ChangeState('%s') called during state transition, ignoring", NewState))
		end
		return
	end

	local Current = self._States[self._Current]
	if Current and type(Current.CanChangeState) == "function" then
		local Ok, Allowed = pcall(Current.CanChangeState, Current, NewState)
		if Ok and not Allowed then
			return
		elseif not Ok then
			local ErrorMsg =
				string.format("StateMachine error in CanChangeState for state '%s': %s", Current.Name, Allowed)
			if self._Debug then
				warn(ErrorMsg)
			elseif self._WarnErrors then
				warn(ErrorMsg)
			end
		end
	end

	self._IsChangingState = true
	local Success, Error = pcall(function()
		self:_changeStateInternal(NewState, false)
	end)
	self._IsChangingState = false

	if not Success then
		local ErrorMsg = string.format("StateMachine error during state change to '%s': %s", NewState, Error)
		if self._Debug then
			warn(ErrorMsg)
		elseif self._WarnErrors then
			warn(ErrorMsg)
		end
	end
end

function StateMachine:_changeStateInternal(NewState, _IsInitial)
	local Prev = self._States[self._Current]
	local NextState = self._States[NewState]

	if Prev then
		if type(Prev.OnLeave) == "function" then
			Prev.OnLeave(Prev, self.Data)
		end
		for _, T in ipairs(Prev._Transitions) do
			if type(T.OnLeave) == "function" then
				T.OnLeave(T, Prev, self.Data)
			end
		end
		Prev._Janitor:Destroy()
		Prev._Janitor = nil
	end

	self._Previous = self._Current
	self._Current = NewState

	for _, T in ipairs(NextState._Transitions) do
		if type(T.OnEnter) == "function" then
			T.OnEnter(T, NextState, self.Data)
		end
	end

	if type(NextState.OnEnter) == "function" then
		NextState.OnEnter(NextState, self.Data)
	end

	local PrevName = Prev and Prev.Name or ""
	self.StateChanged:Fire(NewState, PrevName)
end

function StateMachine:Destroy()
	if self._Destroyed then
		return
	end
	self._Destroyed = true

	local Cur = self._States[self._Current]
	if Cur and type(Cur.OnLeave) == "function" then
		Cur.OnLeave(Cur, self.Data)
	end

	self._Janitor:Destroy()

	-- Cleanup all states and transitions
	for _, State in pairs(self._States) do
		if State then
			State._Machine = nil -- Break circular reference
			if State._Transitions then
				for _, T in ipairs(State._Transitions) do
					if T then
						T._State = nil -- Break transition circular reference
					end
				end
			end
			if State._Janitor then
				State._Janitor:Destroy()
			end
		end
	end

	self._States = {}
	self.StateChanged:Destroy()
	self.DataChanged:Destroy()
end

function StateMachine.LoadFromFolder(Folder)
	local Factories = {}
	for _, Child in ipairs(Folder:GetChildren()) do
		if Child:IsA("ModuleScript") then
			local Ok, F = pcall(require, Child)
			if Ok and type(F) == "function" then
				table.insert(Factories, F)
			end
		end
	end
	return Factories
end

return StateMachine
