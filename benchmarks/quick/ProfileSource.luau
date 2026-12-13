--!strict

local luau = require("@lune/luau")

type Span = { first: number, last: number, text: string }
type Token = Span & { pair: number }

-- Keep byte offsets into the original file. Only code tokens can select a profile site.
local function tokenize(source: string, pairCalls: boolean)
	local tokens: { Token } = {}
	local opens: { number } = {}
	local cursor = 1
	while cursor <= #source do
		local start = string.find(source, "%S", cursor)
		if not start then break end
		local comment = string.sub(source, start, start + 1) == "--"
		local first = if comment then start + 2 else start
		local _, bracket, equals = string.find(source, "^%[(=*)%[", first)
		local char = string.sub(source, start, start)
		if bracket and equals then
			local _, finish = string.find(source, "]" .. equals .. "]", bracket + 1, true)
			cursor = assert(finish, "unterminated long string or comment") + 1
		elseif comment then
			cursor = string.find(source, "[\r\n]", first) or (#source + 1)
		elseif char == '"' or char == "'" or char == "`" then
			cursor = start + 1
			while true do
				local nextChar = string.sub(source, cursor, cursor)
				assert(nextChar ~= "", "unterminated quoted string")
				cursor += if nextChar == "\\" then 2 else 1
				if nextChar == char then
					-- A backtick inside an interpolation can start another string.
					if char ~= "`" or pcall(luau.load, "return " .. string.sub(source, start, cursor - 1), nil) then break end
				end
			end
		else
			local _, finish = string.find(source, "^[%w_]+", start)
			cursor = if finish then finish + 1 else start + 1
		end
		if comment then continue end
		local index = #tokens + 1
		local token: Token = { text = string.sub(source, start, cursor - 1), first = start, last = cursor - 1, pair = 0 }
		if char == "'" then token.text = '"' .. string.sub(token.text, 2, -2) .. '"' end
		tokens[index] = token
		if not pairCalls then continue end
		if char == "(" then
			table.insert(opens, index)
		elseif char == ")" then
			token.pair = assert(table.remove(opens), "unmatched closing parenthesis")
			tokens[token.pair].pair = index
		end
	end
	assert(#opens == 0, "unmatched opening parenthesis")
	return tokens
end

local function open(source: string)
	local tokens = tokenize(source, true)
	local edits: { Span } = {}

	local function find(selector: string, first: number?, last: number?): (number, number)
		local parts = tokenize(selector, false)
		local match: number?
		for index = first or 1, (last or #tokens) - #parts + 1 do
			if tokens[index].text ~= parts[1].text then continue end
			local offset = 1
			while offset < #parts and tokens[index + offset].text == parts[offset + 1].text do offset += 1 end
			if offset == #parts then
				assert(not match, `ambiguous profile site: {selector}`)
				match = index
			end
		end
		assert(match, `missing profile site: {selector}`)
		return match, match + #parts - 1
	end

	local function read(first: number, last: number): string
		return string.sub(source, tokens[first].first, tokens[last].last)
	end

	-- The first complete function ends the search, even with nested blocks and Luau if-expressions.
	local function functionRange(selector: string | number): (number, number)
		local first = if type(selector) == "number" then selector else find(selector)
		local prefix = if tokens[first].text == "function" then "return " else ""
		for index = first + 1, #tokens do
			if tokens[index].text == "end" and pcall(luau.load, prefix .. read(first, index), nil) then
				return first, index
			end
		end
		error(`incomplete profile function: {selector}`)
	end

	local function replace(first: number, last: number, text: string)
		table.insert(edits, { first = tokens[first].first, last = tokens[last].last, text = text })
	end

	local function render(prelude: string): string
		table.sort(edits, function(a: Span, b: Span) return a.first < b.first end)
		local cursor = tokens[1].first
		local pieces = { string.sub(source, 1, cursor - 1), prelude }
		for _, edit in edits do
			assert(edit.first >= cursor, "overlapping profile sites")
			table.insert(pieces, string.sub(source, cursor, edit.first - 1))
			table.insert(pieces, edit.text)
			cursor = edit.last + 1
		end
		table.insert(pieces, string.sub(source, cursor))
		local generated = table.concat(pieces)
		luau.load(generated)
		return generated
	end

	return { tokens = tokens, find = find, functionRange = functionRange, read = read, replace = replace, render = render }
end

return table.freeze({ open = open })
