local builtin_rules = require("writelynx.builtin_rules")
local ruleset_merge = require("writelynx.ruleset_merge")
local compiler = require("writelynx.compiler")

local M = {}

local enabled = true
local custom_overlays = {}
local active_ruleset
local compiled

-- ngx.re.gsub callback per compiled pattern rule, built once per rebuild instead of per call.
local replacers = {}

--- Builds the ngx.re.gsub callback for one pattern rule.
--- Matches that fail the rule validator (e.g. an 11-digit number that is not a valid CPF) are kept.
--- @param rule table Compiled pattern rule.
--- @return function
local function replacer_for(rule)
    return function(m)
        local match = m[0]

        if rule.validator and not rule.validator(match) then
            return match
        end

        if rule.replacement then
            -- Every numbered capture, so "$10" and later resolve like in the JS engine.
            -- ngx.re marks a group that did not take part as false; templates read it as "".
            return rule.replacement(match, unpack(m, 1, table.maxn(m)))
        end

        return "[REDACTED]"
    end
end

--- @return table
local function rebuild()
    local merged = {
        validators = {},
        field = { rules = {} },
        pattern = { rules = {} }
    }

    for k, v in pairs(builtin_rules.validators) do
        merged.validators[k] = v
    end

    for _, rule in ipairs(builtin_rules.field.rules) do
        table.insert(merged.field.rules, rule)
    end

    for _, rule in ipairs(builtin_rules.pattern.rules) do
        table.insert(merged.pattern.rules, rule)
    end

    for _, overlay in ipairs(custom_overlays) do
        merged = ruleset_merge.merge(merged, overlay)
    end

    active_ruleset = merged
    compiled = compiler.compile(active_ruleset)
    replacers = {}

    for _, rule in ipairs(compiled.pattern_rules) do
        replacers[rule] = replacer_for(rule)
    end

    return merged
end

rebuild()

--- Loads JSON rules from file path (requires cjson in OpenResty).
--- @param path string
function M.load(path)
    local file = io.open(path, "r")

    if not file then
        error("Cannot open rules file: " .. path)
    end

    local content = file:read("*a")
    file:close()

    local cjson = require("cjson")
    local overlay = cjson.decode(content)
    table.insert(custom_overlays, overlay)
    rebuild()
end

--- Merges a Lua table ruleset overlay.
--- @param overlay table
function M.load_json(overlay)
    table.insert(custom_overlays, overlay)
    rebuild()
end

--- Redacts every sensitive value found in free text (pattern rules).
--- In OpenResty it uses ngx.re.gsub with a function replacement; outside it (plain Lua
--- specs) it falls back to ngx_re_mock. ngx.re.gmatch does not report match positions,
--- so the previous gmatch + m._from/m._to loop only worked with the mock.
--- @param input string
--- @return string
function M.redact_string(input)
    if not enabled or input == "" then
        return input
    end

    local ngx_re = ngx and ngx.re
    local output = input

    for _, rule in ipairs(compiled.pattern_rules) do
        if rule.redacts then
            if ngx_re then
                local replaced, _, err = ngx_re.gsub(output, rule.regex.pattern, replacers[rule], rule.regex.ngx_options)

                if not replaced then
                    error("writelynx rule " .. tostring(rule.id) .. ": " .. tostring(err))
                end

                output = replaced
            else
                local mock = require("ngx_re_mock")
                output = mock.gsub(output, rule)
            end
        end
    end

    return output
end

--- Returns whether a key name is sensitive (password, cpf, telefone, ...).
--- In OpenResty all field rules are checked with one alternation per option string.
--- @param key string
--- @return boolean
function M.is_sensitive_field(key)
    if ngx and ngx.re then
        for _, matcher in ipairs(compiled.field_matchers) do
            if ngx.re.find(key, matcher.pattern, matcher.ngx_options) then
                return true
            end
        end

        return false
    end

    local mock = require("ngx_re_mock")

    for _, rule in ipairs(compiled.field_rules) do
        if mock.match(key, rule.regex) then
            return true
        end
    end

    return false
end

--- @param value any
--- @param depth number|nil
--- @return any
function M.redact_object(value, depth)
    depth = depth or 0

    if not enabled or depth > 10 then
        return "[REDACTED]"
    end

    local t = type(value)

    if t == "string" then
        return M.redact_string(value)
    end

    -- A JSON number can carry a CPF or a card (52998224725). The masked text replaces
    -- the number only when a pattern rule fired.
    if t == "number" and value == math.floor(value) and math.abs(value) < 1e17 then
        local text = string.format("%d", value)
        local redacted = M.redact_string(text)

        if redacted ~= text then
            return redacted
        end

        return value
    end

    if t ~= "table" then
        return value
    end

    local result = {}

    for k, v in pairs(value) do
        if M.is_sensitive_field(tostring(k)) then
            result[k] = "[REDACTED]"
        else
            result[k] = M.redact_object(v, depth + 1)
        end
    end

    -- Keeps cjson's array metatable, so an empty [] is not encoded back as {}
    return setmetatable(result, getmetatable(value))
end

--- @param rule_id string
--- @param value string
--- @return table
function M.validate(rule_id, value)
    for _, rule in ipairs(compiled.pattern_rules) do
        if rule.id == rule_id then
            if not rule.validator then
                return { valid = false, ruleId = rule_id, message = "Rule has no validator" }
            end

            return {
                valid = rule.validator(value),
                ruleId = rule_id
            }
        end
    end

    return { valid = false, ruleId = rule_id, message = "Unknown rule" }
end

--- @param rule_id string
--- @param value string
--- @return table
function M.test(rule_id, value)
    local mock = require("ngx_re_mock")

    for _, rule in ipairs(compiled.pattern_rules) do
        if rule.id == rule_id then
            local m = mock.match(value, rule.regex)

            if not m then
                return { matched = false, validatorPassed = false, ruleId = rule_id }
            end

            local matched = m[0]
            local passed = rule.validator and rule.validator(matched) or true

            return {
                matched = true,
                validatorPassed = passed,
                ruleId = rule_id,
                redactedPreview = passed and M.redact_string(matched) or nil
            }
        end
    end

    return { matched = false, validatorPassed = false, ruleId = rule_id }
end

--- @param rule_id string
--- @param text string
--- @return table
function M.extract(rule_id, text)
    local mock = require("ngx_re_mock")
    local matches = {}

    for _, rule in ipairs(compiled.pattern_rules) do
        if rule.id == rule_id then
            local from = 1

            while from <= #text do
                local slice = text:sub(from)
                local m = mock.match(slice, rule.regex)

                if not m then
                    break
                end

                local match = m[0]

                if not rule.validator or rule.validator(match) then
                    table.insert(matches, match)
                end

                from = from + (m._to or #match)
            end

            return { matches = matches, ruleId = rule_id }
        end
    end

    return { matches = {}, ruleId = rule_id }
end

function M.reload()
    rebuild()
end

--- @param flag boolean
function M.set_enabled(flag)
    enabled = flag
end

--- @return boolean
function M.is_enabled()
    return enabled
end

return M
