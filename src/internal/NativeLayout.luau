--!strict

local FIXED_BYTES = table.freeze({
	robloxEnum = 4,
	UDim = 12,
	UDim2 = 24,
	NumberRange = 16,
	Rect = 32,
	BrickColor = 2,
	Vector2int16 = 4,
	Vector3int16 = 6,
	NumberSequenceKeypoint = 24,
	ColorSequenceKeypoint = 32,
	Color3RGB8 = 3,
	TweenInfo = 29,
	DateTime = 8,
	Ray = 48,
	Axes = 1,
	Faces = 1,
	Region3 = 48,
	Region3int16 = 12,
	PhysicalProperties = 48,
	Font = 9,
})

local density = buffer.create(4)
buffer.writef32(density, 0, 0.0001)

return table.freeze({
	FIXED_BYTES = FIXED_BYTES,
	PATH_WAYPOINT_HEADER_BYTES = 30,
	MINIMUM_SEQUENCE_KEYPOINTS = 2,
	MAXIMUM_ALLOWLIST_VALUES = 32,
	MINIMUM_PHYSICAL_DENSITY = buffer.readf32(density, 0),
})
