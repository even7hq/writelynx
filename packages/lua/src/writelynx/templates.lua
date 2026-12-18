local M = {}

--- Extracts digits from a string.
--- @param value string
--- @return string
local function extract_digits(value)
    return (value:gsub("%D", ""))
end

--- Slices a string with Python-style indices.
--- An open end ("$d[-4:]") slices to the end of the value; an open start ("$0[:3]") starts at 0.
--- @param value string Value to slice.
--- @param start number|nil Start index (negative counts from the end), nil for 0.
--- @param end_ number|nil End index, exclusive (negative counts from the end), nil for the length.
--- @returns string The slice.
local function slice_value(value, start, end_)
    local len = #value
    start = start or 0
    end_ = end_ or len
    local s = start < 0 and math.max(0, len + start) or start
    local e = end_ < 0 and math.max(0, len + end_) or end_

    if s >= e then
        return ""
    end

    return value:sub(s + 1, e)
end

--- Finds the next "$N" / "$d" token, with an optional "[start:end]" slice, from pos.
--- Lua patterns have no alternation, so "(%d+|d)" cannot express the token in one find;
--- the token and the slice are read in two steps instead.
--- @param template string Replacement template.
--- @param pos number Position to search from.
--- @returns number|nil Token start, or nil when there is no further token.
--- @returns number|nil Token end (including the slice).
--- @returns string|nil Group index digits, or "d" for the digits-only token.
--- @returns string|nil Slice start ("" when absent).
--- @returns string|nil Slice end ("" when absent).
local function find_token(template, pos)
    local s = template:find("%$[%dd]", pos)

    if not s then
        return nil
    end

    local token = template:match("^%d+", s + 1) or "d"
    local e = s + #token
    local slice_start, slice_end = template:match("^%[(-?%d*):(-?%d*)%]", e + 1)

    if slice_start then
        e = e + #slice_start + #slice_end + 3
    else
        slice_start, slice_end = "", ""
    end

    return s, e, token, slice_start, slice_end
end

--- Compiles a replacement template.
--- @param template string
--- @return fun(match: string, ...: string): string
function M.compile(template)
    local parts = {}
    local pos = 1

    while pos <= #template do
        local s, e, token, slice_start, slice_end = find_token(template, pos)

        if not s then
            table.insert(parts, { literal = template:sub(pos) })
            break
        end

        if s > pos then
            table.insert(parts, { literal = template:sub(pos, s - 1) })
        end

        local part = {}

        if token == "d" then
            part.use_digits = true
        else
            part.group_index = tonumber(token)
        end

        -- Same rule as TemplateEngine.resolvePart in the JS engine: a slice only applies when
        -- it has a start ("$d[-4:]", "$0[0:3]"); "$0[:3]" keeps the whole value in both engines.
        if slice_start ~= "" then
            part.has_slice = true
            part.slice_start = tonumber(slice_start)
            part.slice_end = tonumber(slice_end)
        end

        table.insert(parts, part)
        pos = e + 1
    end

    return function(match, ...)
        local captures = { ... }
        local out = {}

        for _, part in ipairs(parts) do
            if part.literal then
                table.insert(out, part.literal)
            else
                local value

                if part.use_digits then
                    value = extract_digits(match)
                elseif part.group_index == 0 then
                    value = match
                else
                    value = captures[part.group_index] or ""
                end

                if part.has_slice then
                    value = slice_value(value, part.slice_start, part.slice_end)
                end

                table.insert(out, value)
            end
        end

        return table.concat(out)
    end
end

return M
