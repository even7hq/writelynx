-- Compiles a writelynx ruleset (builtin + overlays) into the tables the engine walks.
--
-- The rules JSON is shared with the JavaScript engine, so flags arrive in JS syntax
-- ("gi"); compile_regex also keeps them as ngx.re options, which reject "g" and "y" outright.

local templates = require("writelynx.templates")
local validators = require("writelynx.validators")

local M = {}

--- JS regex flags that have an ngx.re (PCRE) option with the same meaning.
--- "g" is implicit in ngx.re.gsub and "y" (sticky) has no equivalent.
local NGX_FLAG_FOR_JS_FLAG = {
    i = "i",
    m = "m",
    s = "s",
    u = "u",
}

--- Converts JS regex flags into an ngx.re option string, always compiled once and JIT-ed ("jo").
--- @param flags string|nil JS flags from the rules JSON.
--- @returns string Options for ngx.re.gsub and ngx.re.find.
local function to_ngx_options(flags)
    local out = {}

    for flag in (flags or ""):gmatch(".") do
        local mapped = NGX_FLAG_FOR_JS_FLAG[flag]

        if mapped then
            out[#out + 1] = mapped
        end
    end

    return table.concat(out) .. "jo"
end

--- Builds the regex entry kept on each compiled rule.
--- @param pattern string PCRE pattern.
--- @param flags string|nil JS flags from the rules JSON.
--- @returns table Pattern, original flags and the ngx.re options.
local function compile_regex(pattern, flags)
    return {
        pattern = pattern,
        flags = flags or "",
        ngx_options = to_ngx_options(flags),
    }
end

--- Returns whether a pattern rule takes part in redaction (rules may be validation-only).
--- @param uses table|nil The rule "uses" list; nil means redaction.
--- @returns boolean True when "redaction" is in the list.
local function uses_redaction(uses)
    if uses == nil then
        return true
    end

    for _, use in ipairs(uses) do
        if use == "redaction" then
            return true
        end
    end

    return false
end

--- Returns whether a pattern refers to its own capture groups (backreference, named group,
--- subroutine call or conditional).
--- Such a pattern cannot be joined with others: group numbers and names would shift or clash.
--- @param pattern string PCRE pattern.
--- @return boolean
local function refers_to_groups(pattern)
    return pattern:find("\\%d") ~= nil
        or pattern:find("\\[kg]") ~= nil
        or pattern:find("%(%?P?<[%a_]") ~= nil
        or pattern:find("%(%?'") ~= nil
        -- Subroutine calls and conditionals: (?1), (?+1), (?-1), (?R), (?&name), (?P>name), (?P=name), (?(1)...)
        or pattern:find("%(%?[%+%-]?%d") ~= nil
        or pattern:find("%(%?R") ~= nil
        or pattern:find("%(%?&") ~= nil
        or pattern:find("%(%?P[>=]") ~= nil
        or pattern:find("%(%?%(") ~= nil
end

--- Joins the field rules into one alternation per ngx.re option string.
--- redact_object checks every key of every decoded body, so one regex per key
--- instead of one per rule (60+ builtin) keeps the log phase cheap.
--- @param field_rules table Compiled field rules.
--- @returns table List of { pattern, ngx_options } matchers.
local function build_field_matchers(field_rules)
    local matchers = {}
    local by_options = {}
    local order = {}

    for _, rule in ipairs(field_rules) do
        local options = rule.regex.ngx_options

        if refers_to_groups(rule.regex.pattern) then
            -- Joined into an alternation, "\1" would point at another rule's group
            matchers[#matchers + 1] = { pattern = rule.regex.pattern, ngx_options = options }
        else
            -- Other rules share one alternation per option string
            if not by_options[options] then
                by_options[options] = {}
                order[#order + 1] = options
            end

            table.insert(by_options[options], "(?:" .. rule.regex.pattern .. ")")
        end
    end

    for _, options in ipairs(order) do
        matchers[#matchers + 1] = {
            pattern = table.concat(by_options[options], "|"),
            ngx_options = options,
        }
    end

    return matchers
end

--- Compiles a ruleset for redaction/validation.
--- @param ruleset table Merged ruleset (validators, field.rules, pattern.rules).
--- @param options table|nil Optional categories map to keep only some rule categories.
--- @returns table Compiled field_rules, field_matchers, pattern_rules and validators.
function M.compile(ruleset, options)
    options = options or {}
    local categories = options.categories
    local compiled_validators = {}

    for id, spec in pairs(ruleset.validators or {}) do
        compiled_validators[id] = validators.compile(spec)
    end

    local field_rules = {}

    for _, rule in ipairs(ruleset.field.rules or {}) do
        if rule.enabled ~= false then
            if not categories or (rule.category and categories[rule.category]) then
                table.insert(field_rules, {
                    id = rule.id,
                    regex = compile_regex(rule.pattern, rule.flags),
                    builtin = rule.builtin,
                })
            end
        end
    end

    local pattern_rules = {}

    for _, rule in ipairs(ruleset.pattern.rules or {}) do
        if rule.enabled ~= false then
            if not categories or (rule.category and categories[rule.category]) then
                local entry = {
                    id = rule.id,
                    regex = compile_regex(rule.pattern, rule.flags),
                    uses = rule.uses or { "redaction" },
                    redacts = uses_redaction(rule.uses),
                    builtin = rule.builtin,
                }

                if rule.validator and compiled_validators[rule.validator] then
                    local fn = compiled_validators[rule.validator]
                    entry.validator = function(value)
                        return fn(validators.extract_digits(value))
                    end
                end

                if rule.replacement then
                    entry.replacement = templates.compile(rule.replacement)
                end

                table.insert(pattern_rules, entry)
            end
        end
    end

    return {
        field_rules = field_rules,
        field_matchers = build_field_matchers(field_rules),
        pattern_rules = pattern_rules,
        validators = compiled_validators,
    }
end

return M
