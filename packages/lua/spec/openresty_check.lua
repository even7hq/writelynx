-- Checks the engine inside OpenResty, where ngx.re is the real PCRE engine.
-- Plain `busted spec` only covers the ngx_re_mock fallback, which does not support the
-- lookbehind in the CPF/CNPJ rules. Usage (from packages/lua): resty spec/openresty_check.lua
package.path = "./src/?.lua;./src/?/init.lua;" .. package.path

local writelynx = require("writelynx")
local cjson = require("cjson.safe").new()
cjson.decode_array_with_array_mt(true)

local failures = 0

--- Compares two values and prints the result.
--- @param label string
--- @param got any
--- @param expected any
local function check(label, got, expected)
    if got == expected then
        print("ok   " .. label)
    else
        failures = failures + 1
        print("FAIL " .. label .. ": got " .. tostring(got) .. ", expected " .. tostring(expected))
    end
end

check("cpf masked", writelynx.redact_string("doc 529.982.247-25"), "doc ***.982.247-**")
check("cpf without punctuation", writelynx.redact_string("52998224725"), "***.982.247-**")
check("invalid cpf kept", writelynx.redact_string("11111111111"), "11111111111")
check("cnpj masked", writelynx.redact_string("11.222.333/0001-81"), "**.***.***/****-**")
check("card keeps last 4", writelynx.redact_string("4111 1111 1111 1111"), "****-****-****-1111")
check("email masked", writelynx.redact_string("joao.silva@gmail.com"), "jo***@gmail.com")
check("phone masked", writelynx.redact_string("+55 11 91234-5678"), "+55*****78")
check("bearer masked", writelynx.redact_string("Bearer abcdefghijklmnop"), "Bearer abcd***REDACTED***")
check("sensitive field", writelynx.is_sensitive_field("userPassword"), true)
check("ordinary field", writelynx.is_sensitive_field("nome"), false)

local out = writelynx.redact_object(cjson.decode('{"cpf":"1","doc":52998224725,"nome":"Ana","items":[]}'))
check("object sensitive key", out.cpf, "[REDACTED]")
check("object cpf number", out.doc, "***.982.247-**")
check("object plain value", out.nome, "Ana")
check("empty array stays array", cjson.encode(out.items), "[]")

-- Replacement templates: tenth capture and open-start slice (same result as the JS engine)
local templates = require("writelynx.templates")
check("tenth capture", templates.compile("$10")("abcdefghij", "a", "b", "c", "d", "e", "f", "g", "h", "i", "j"), "j")
check("open-start slice keeps the value", templates.compile("$0[:3]")("abcdef"), "abcdef")

-- Custom rules with ten groups and with backreferences
writelynx.load_json({
    field = { rules = { { id = "pair_a", pattern = "^(a)\\1$", flags = "i" }, { id = "pair_b", pattern = "^(b)\\1$", flags = "i" } } },
    pattern = { rules = { { id = "ten", pattern = "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)", flags = "g", replacement = "<$10>" } } },
})
check("custom rule with $10", writelynx.redact_string("abcdefghij"), "<j>")
check("backreference rule aa", writelynx.is_sensitive_field("aa"), true)
check("backreference rule bb", writelynx.is_sensitive_field("bb"), true)
check("backreference rule ab", writelynx.is_sensitive_field("ab"), false)

-- Subroutine calls keep their own matcher too: (?1) re-runs group 1 of the same rule
writelynx.load_json({
    field = { rules = { { id = "sub_x", pattern = "^(x)(?1)$", flags = "i" }, { id = "sub_y", pattern = "^(y)(?1)$", flags = "i" } } },
})
check("subroutine rule xx", writelynx.is_sensitive_field("xx"), true)
check("subroutine rule yy", writelynx.is_sensitive_field("yy"), true)

if failures > 0 then
    print(failures .. " failure(s)")
    os.exit(1)
end

print("all checks passed")
