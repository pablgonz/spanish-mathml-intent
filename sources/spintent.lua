--[[
     Lua module spintent.lua for spanish-mathml-intent package - v1.5 [2026-11-16]
--]]

-- ÍNDICE DE SECCIONES (cada una empieza con su título en mayúsculas)
--   CACHÉ, LPEG Y HERRAMIENTAS GLOBALES
--   ANOTACIÓN INTENT/ARG Y SEPARADOR INVISIBLE
--   FUENTES: \mathcal CLÁSICO Y \right_angle_sqr
--   MOTOR CENTRAL Y NÚMEROS (\spnum y \spunit)
--   UNIDADES FÍSICAS Y CIENTÍFICAS (\spunit)
--   DIVISAS Y MONEDAS (\spmoney)
--   ABREVIATURAS Y ORDINALES (\spshort)
--   SIGLOS Y NÚMEROS ROMANOS (\spsiglo)
--   FECHA Y HORA (\spdate, \sptime)
--   MATEMÁTICAS: MCM Y MCD (\spmcm, \spmcd)
--   SISTEMA SEXAGESIMAL (\spang)
--   MATEMÁTICAS: MÚLTIPLOS Y DIVISORES (\spnM, \spnD)
--   NÚMEROS MIXTOS (\spmQ)
--   GEOMETRÍA PLANA
--   FUNCIONES: \spfun, \spdom, \sprec, \spcod

-- CACHÉ, LPEG Y HERRAMIENTAS GLOBALES

local tonumber   = tonumber
local tostring   = tostring
local math_floor = math.floor
local spintent_ordinal_words  -- ordinal en palabras (se asigna en \spshort)
local math_sqrt  = math.sqrt
local math_min   = math.min
local t_sort     = table.sort
local s_format   = string.format
local t_concat   = table.concat
local t_unpack   = table.unpack or unpack
local s_match    = string.match
local s_gmatch   = string.gmatch
local s_sub      = string.sub
local s_gsub     = string.gsub
local s_lower    = string.lower
local s_upper    = string.upper
local s_byte     = string.byte
local d_todirect = node.direct.todirect
local d_tonode   = node.direct.tonode
local d_traverse = node.direct.traverse_glyph
local d_getfield = node.direct.getfield
local d_new      = node.direct.new
local d_setfield = node.direct.setfield
local token_set_macro = token.set_macro

-- Todas las variables que Lua entrega a TeX comparten el prefijo l__spintent_
local function spintent_set_macro(name, value)
    token_set_macro("l__spintent_" .. name, value)
end

-- Valor booleano en la forma que TeX espera
local function spintent_bool_str(cond)
    return cond and "true" or "false"
end

local function spintent_set_bool(name, cond)
    spintent_set_macro(name, spintent_bool_str(cond))
end

local document_cctab = luatexbase.registernumber("c_document_cctab")

local lpeg_base = lpeg or require("lpeg")
local P, R, S, Cs, Ct, Cg, C, Cc =
    lpeg_base.P,
    lpeg_base.R,
    lpeg_base.S,
    lpeg_base.Cs,
    lpeg_base.Ct,
    lpeg_base.Cg,
    lpeg_base.C,
    lpeg_base.Cc

local spintent_spshort_V  = lpeg_base.V
local spintent_digit = R"09"

local spintent_math_space =
    P"\\," + P"\\-" + P"\\;" + P"\\:" + P"\\!" +
    P"\\>" + P"\\quad" + P"\\qquad" + P"~" +
    P"\\ " + P"\\thinspace" + P"\\nobreakspace"

local spintent_discard_space = (S" \t\r\n" + spintent_math_space) / ""
local spintent_opt_spaces = spintent_discard_space^0

-- Trim de espacios centralizado en LPeg (sin backtracking)
local spintent_ws = S" \t\r\n"
local spintent_trim_pattern =
    spintent_ws^0 * C((P(1) - spintent_ws^0 * P(-1))^0) * spintent_ws^0
local function spintent_trim(str)
    return spintent_trim_pattern:match(str)
end

-- Combina trim + minúsculas para los casos que no necesitan conservar
-- el case original después.
local function spintent_normalize_key(str)
    return str and s_lower(spintent_trim(str)) or ""
end

-- Eliminación de espacios matemáticos para cálculos
local spintent_num_chunk = Cs(
    spintent_digit * (spintent_opt_spaces * spintent_digit)^0
)

local spintent_num_chunk_keep = Cs(
    spintent_digit * (
        ((S" \t\r\n" + spintent_math_space)^0 * #spintent_digit) * spintent_digit
    )^0
)

-- luaotfload workaround (https://github.com/latex3/luaotfload/pull/342)
do
    local original = luatexbase.remove_from_callback(
        "luaotfload.patch_font", "luaotfload.rewrite_fontname"
    )
    if original then
        luatexbase.add_to_callback(
            "luaotfload.patch_font", function(tfmdata, specification)
                if type(specification) == "string" then
                    return original(tfmdata, specification)
                else
                    tfmdata.name = specification.name
                end
            end, "luaotfload.rewrite_fontname"
        )
    end
end

-- Registro de las funciones para expl3

local function register_tex_cmd(name, func, args)
    name = "__spintent_" .. name .. ":" .. string.rep("n", #args)
    local scanners = {}
    for i = 1, #args do
        local scan_type = (args[i] == "string" and "scan_argument") or "scan_" .. args[i]
        scanners[i] = token[scan_type]
    end

    local scanning_func
    if #scanners == 0 then
        scanning_func = func
    elseif #scanners == 1 then
        local s1 = scanners[1]
        scanning_func = function() func(s1()) end
    elseif #scanners == 2 then
        local s1, s2 = scanners[1], scanners[2]
        scanning_func = function() func(s1(), s2()) end
    else
        scanning_func = function()
            local values = {}
            for i = 1, #scanners do values[i] = scanners[i]() end
            func(t_unpack(values))
        end
    end

    local index = luatexbase.new_luafunction(name)
    lua.get_functions_table()[index] = scanning_func
    token.set_lua(name, index, "global", "protected")
end

-- ANOTACIÓN INTENT/ARG Y SEPARADOR INVISIBLE

do
-- spintent: anotación de MathML con 'intent'/'arg' sin token
-- fantasma. Aplica cuando el contenido es un noad simple o
-- compuesto (mi, msub, msup, radical, fraction) cuyo 'nucleus'
-- es alcanzable directamente en la lista de nivel superior, o
-- anidado dentro de un accent/contenedor con múltiples items
-- (el callback recursa para encontrarlo).

local spintent_sub_mlist_t = node.id("sub_mlist")

local spintent_pending_mrow_intent_queue = {}

-- El segundo argumento es una lista estilo Lua (key = val), evaluada
-- con load(); mismo mecanismo que \luamml_annotate:en usa para su propio
-- core=/mathml=.
register_tex_cmd("luafun_mrow_intent_arg", function(concept_intent, kv_string)
    local opts = load('return {' .. kv_string .. '}')()

    spintent_pending_mrow_intent_queue[#spintent_pending_mrow_intent_queue + 1] = {
        concept_intent = (concept_intent ~= "") and concept_intent or nil,
        arg_name       = opts.arg,
        child_intent   = opts.intent,
    }
end, { "string", "string" })

-- Numero de atributo asignado por el propio kernel de LuaTeX (sin
-- riesgo de colision con otro paquete).
local spintent_scope_attr = luatexbase.new_attribute("spintent_scope")
spintent_set_macro("luaset_scope_attr_str", tostring(spintent_scope_attr))

-- Reclama 'target' con la siguiente entrada de la cola. Solo si
-- tiene spintent_scope_attr=1 (tipografiado dentro de un comando
-- de spintent) y todavia no tiene mathml_filter propio.
local function spintent_claim_target(target, properties)
    if node.has_attribute(target, spintent_scope_attr) ~= 1 then return end
    local existing = properties[target]
    if existing and existing.mathml_filter then return end

    local entry = table.remove(spintent_pending_mrow_intent_queue, 1)

    local concept_intent, arg_name, child_intent
    if type(entry) == "table" then
        concept_intent = entry.concept_intent
        arg_name       = entry.arg_name
        child_intent   = entry.child_intent
    else
        concept_intent = entry
    end

    local p = properties[target] or {}
    p.mathml_filter = function(result, core)
        if arg_name then result.arg = arg_name end
        if child_intent then result.intent = child_intent end
        if result[0] == "mrow" then
            if concept_intent then result.intent = concept_intent end
            return result, core
        end
        if concept_intent then
            return { [0] = "mrow", intent = concept_intent, result }, nil
        end
        return result, core
    end
    properties[target] = p
end

-- Recursa dentro de cualquier sub_mlist encontrado en .nucleus O EN
-- .sub (subíndice) -- \c_math_subscript_token pone el contenido ahí,
-- no en .nucleus, así que sin esto la cola nunca alcanza nada
-- dentro de un subíndice.
local function spintent_try_annotate(n, properties)
    if #spintent_pending_mrow_intent_queue == 0 then return end

    if n.nucleus then
        local nucleus = n.nucleus
        if nucleus.id == spintent_sub_mlist_t and nucleus.head then
            for inner in node.traverse(nucleus.head) do
                spintent_try_annotate(inner, properties)
                if #spintent_pending_mrow_intent_queue == 0 then return end
            end
        else
            spintent_claim_target(nucleus, properties)
        end
    end

    if #spintent_pending_mrow_intent_queue == 0 then return end

    if n.sub then
        local sub = n.sub
        if sub.id == spintent_sub_mlist_t and sub.head then
            for inner in node.traverse(sub.head) do
                spintent_try_annotate(inner, properties)
                if #spintent_pending_mrow_intent_queue == 0 then return end
            end
        else
            spintent_claim_target(sub, properties)
        end
    end
end

luatexbase.add_to_callback("pre_mlist_to_hlist_filter", function(mlist)
    if #spintent_pending_mrow_intent_queue == 0 then return true end
    local properties = node.get_properties_table()
    for n in node.traverse(mlist) do
        if #spintent_pending_mrow_intent_queue == 0 then break end
        spintent_try_annotate(n, properties)
    end
    -- Cualquier entrada sobrante (un comando pidio mas anotaciones de
    -- las que encontro hojas libres) se descarta aca -- si no, se
    -- queda esperando y puede terminar aplicandose, sin aviso, a una
    -- formula completamente distinta mas adelante en el documento.
    if #spintent_pending_mrow_intent_queue > 0 then
        spintent_pending_mrow_intent_queue = {}
    end
    return true
end, "spintent.wrap_mrow_intent")

luatexbase.declare_callback_rule("pre_mlist_to_hlist_filter",
    "spintent.wrap_mrow_intent", "before", "luamml.to_mathml")

-- Recibe "true"/"false" desde expl3, una sola vez, justo despues de
-- cargar el modulo -- activa/desactiva la marca sptmp="inner"/"outer"
-- en las dos funciones fantasma.
local spintent_debug_ghost = false

register_tex_cmd("luafun_set_debug_ghost", function(state)
    spintent_debug_ghost = (state == "true")
end, { "string" })

-- Reemplaza \c__spintent_invisible_sep_int cuando se usa junto a
-- \MathMLintent nativo (necesita un segundo hermano para no
-- colapsar). Se auto-anota con su propio mathml_filter al
-- crearse -- por eso la recursión de wrap_mrow_intent_arg lo
-- reconoce como "ya reclamado" y lo salta, en vez de confundirlo
-- con un objetivo libre de la cola. A diferencia del fantasma
-- exterior, este NO se deduplica: puede hacer falta más de una
-- vez por fórmula (una por cada \MathMLintent anidado).
register_tex_cmd("luafun_inner_sep", function()
    local kernel = node.new("math_char")
    kernel.char  = 0x2063
    kernel.fam   = 0
    local noad   = node.new("noad")
    noad.subtype = 6   -- noad_open, igual que el fantasma exterior
    noad.nucleus = kernel

    local properties = node.get_properties_table()
    local p = properties[kernel] or {}
    p.mathml_table = {
        [0]          = "mo",
        "\u{2063}",
        intent       = ":silent",
        mathvariant  = "normal",
        sptmp        = spintent_debug_ghost and "inner" or nil,
        [":nodes"]   = { kernel },
    }
    p.mathml_filter = function(result, core) return result, core end
    properties[kernel] = p

    node.write(noad)
end, {})

-- \__spintent_pause_sep: escribe <mo intent=":silent:pause-short"
-- mathvariant="normal">U+2063</mo>: no lee nada y MathCAT mete una pausa
-- corta (coma de coordenadas, para que A(1,2) no suene como "1 coma 2").
-- El noad es open: un signo que sigue al separador queda unario y no
-- recibe espacio de operador binario. Con mathml_table, sin mathml_core,
-- luamml usa el elemento tal cual; :nodes enlaza el glifo con el elemento
-- en el modo mathml-SE y mathml_filter queda solo como marca de "ya
-- reclamado" para spintent_claim_target. Contenido real de la formula:
-- sin marca sptmp.
register_tex_cmd("luafun_pause_sep", function()
    local kernel = node.new("math_char")
    kernel.char  = 0x2063
    kernel.fam   = 0
    local noad   = node.new("noad")
    noad.subtype = 6   -- noad_open, igual que los fantasmas
    noad.nucleus = kernel

    local properties = node.get_properties_table()
    local p = properties[kernel] or {}
    p.mathml_table = {
        [0]          = "mo",
        "\u{2063}",
        intent       = ":silent:pause-short",
        mathvariant  = "normal",
        [":nodes"]   = { kernel },
    }
    p.mathml_filter = function(result, core) return result, core end
    properties[kernel] = p

    node.write(noad)
end, {})

-- \__spintent_invisible_sep: (fantasma exterior, <mo intent=":silent">).
-- Necesario cuando el resultado anotado es el único elemento de
-- nivel superior de la fórmula: sin un segundo hermano, to_math
-- renombra el <mrow> resultante directamente a <math intent=...>
-- en vez de dejarlo como hijo (luamml issue #26).
local spintent_ghost_injected = false

register_tex_cmd("luafun_invisible_sep", function()
    if spintent_ghost_injected then return end
    spintent_ghost_injected = true

    local kernel = node.new("math_char")
    kernel.char  = 0x2063
    kernel.fam   = 0
    local noad   = node.new("noad")
    noad.subtype = 6   -- noad_open: un signo (+, -) que sigue al fantasma
                       -- queda unario y no recibe espacio de operador
                       -- binario. luamml usa mathml_table tal cual, como
                       -- <mo>, sin lspace ni rspace.
    noad.nucleus = kernel

    local properties = node.get_properties_table()
    local p = properties[kernel] or {}
    p.mathml_table = {
        [0]          = "mo",
        "\u{2063}",
        intent       = ":silent",
        mathvariant  = "normal",
        sptmp        = spintent_debug_ghost and "outer" or nil,
        [":nodes"]   = { kernel },
    }
    p.mathml_filter = function(result, core) return result, core end
    properties[kernel] = p

    node.write(noad)
end, {})

-- Marca el fantasma exterior como ya colocado, sin escribirlo: lo usa
-- \spmQ para que \spnZ no lo escriba dentro de la fraccion y los
-- comandos siguientes de la formula se comporten como antes.
register_tex_cmd("luafun_invisible_sep_mark", function()
    spintent_ghost_injected = true
end, {})

luatexbase.add_to_callback("pre_mlist_to_hlist_filter", function()
    spintent_ghost_injected = false
    return true
end, "spintent.reset_ghost")
end

-- FUENTES: \mathcal CLÁSICO Y \right_angle_sqr

do
local function spintent_find_free_family()
    for i = 15, 1, -1 do
        local ok, id = pcall(tex.getfontoffamily, i)
        if ok and (not id or id == 0) then return i end
    end
    return nil
end

local function spintent_load_scaled(filename, size, features)
    return luaotfload.define_font {
        lookup = "file",
        name = filename,
        size = size,
        features = { normal = features },
    }
end

local function spintent_load_family(fontfile, features, fam)
    features = table.merged(features, {
        mode = "base",
        script = "math",
        language = "dflt",
    })

    local main_id = tex.getfontoffamily(0)
    local main_fd = main_id and font.getfont(main_id)
    if not main_fd then
        luatexbase.module_error("spintent", "familia matematica 0 sin fuente \z
            -- llama a \\setmathfont antes de \\begin{document}")
        return false
    end
    local cur_size = main_fd.size

    local text_id = spintent_load_scaled(fontfile, cur_size, features)
    if not text_id then return false end
    local mc = font.getfont(text_id).MathConstants
    local script_pct    = (mc and mc.ScriptPercentScaleDown or 70) / 100
    local scriptscr_pct = (mc and mc.ScriptScriptPercentScaleDown or 50) / 100
    local script_id       = spintent_load_scaled(fontfile, math_floor(cur_size * script_pct), features)
    local scriptscript_id = spintent_load_scaled(fontfile, math_floor(cur_size * scriptscr_pct), features)
    if not script_id or not scriptscript_id then return false end

    tex.definefont(true, "MathFBtmpText",      text_id)
    tex.definefont(true, "MathFBtmpScript",    script_id)
    tex.definefont(true, "MathFBtmpScriptScr", scriptscript_id)

    tex.runtoks(function()
        tex.sprint(document_cctab, s_format(
            "\\global\\textfont%d=\\MathFBtmpText\z
            \\global\\scriptfont%d=\\MathFBtmpScript\z
            \\global\\scriptscriptfont%d=\\MathFBtmpScriptScr",
            fam, fam, fam))
    end)
    return true
end

local spintent_cal_slots = {
  A=0x1D49C, B=0x212C,  C=0x1D49E, D=0x1D49F, E=0x2130,  F=0x2131,  G=0x1D4A2,
  H=0x210B,  I=0x2110,  J=0x1D4A5, K=0x1D4A6, L=0x2112,  M=0x2133,  N=0x1D4A9,
  O=0x1D4AA, P=0x1D4AB, Q=0x1D4AC, R=0x211B,  S=0x1D4AE, T=0x1D4AF, U=0x1D4B0,
  V=0x1D4B1, W=0x1D4B2, X=0x1D4B3, Y=0x1D4B4, Z=0x1D4B5,
}

-- spintent_init_math_fallbacks, diferida a \AtBeginDocument.
local spintent_cal_fam, spintent_cal_fam_ok
local spintent_sym_fam, spintent_sym_fam_ok

local function spintent_classic_mathcal(letters)
    if not spintent_cal_fam_ok then tex.sprint(document_cctab, letters); return end
    local parts = {}
    for i = 1, #letters do
        local ch = letters:sub(i,i)
        local cp = spintent_cal_slots[ch]
        parts[#parts+1] = cp and s_format([[\Umathchar 0 %d "%X ]], spintent_cal_fam, cp) or ch
    end
    tex.sprint(document_cctab, parts)
end
register_tex_cmd("luafun_classic_mathcal", spintent_classic_mathcal, {"string"})

local function spintent_right_angle_sqr()
    if not spintent_sym_fam_ok then return end
    tex.sprint(document_cctab, s_format([[\Umathchar 0 %d "299C ]], spintent_sym_fam))
end
register_tex_cmd("luafun_right_angle_sqr", spintent_right_angle_sqr, {})

-- Se llama desde \AtBeginDocument en spanish-mathml-intent.sty, no al cargar el modulo
-- Si no hay fuente matematica cargada, degrada con un aviso..
local function spintent_init_math_fallbacks()
    spintent_cal_fam = spintent_find_free_family()
    spintent_cal_fam_ok = spintent_cal_fam and spintent_load_family("NewCMMath-Regular.otf", {}, spintent_cal_fam)
    spintent_set_bool("luaset_cal_fam_ok_str", spintent_cal_fam_ok)

    spintent_sym_fam = spintent_find_free_family()
    spintent_sym_fam_ok = spintent_sym_fam and spintent_load_family("NewCMMath-Regular.otf", {}, spintent_sym_fam)
    spintent_set_bool("luaset_sym_fam_ok_str", spintent_sym_fam_ok)
end
register_tex_cmd("luafun_init_math_fallbacks", spintent_init_math_fallbacks, {})
end

-- Locales compartidos entre secciones; se asignan dentro de sus bloques do … end
local spintent_number_pattern, spintent_custom_spunit_aliases, spintent_sanitize_for_screen_reader

-- MOTOR CENTRAL Y NÚMEROS (\spnum y \spunit)

do
local spintent_num_sign = S "+-"
local spintent_num_decimal = S ".," + P "{.}" + P "{,}"
local spintent_num_semi = P ";"
local spintent_forbidden_in_extra = spintent_num_decimal + spintent_num_semi
spintent_custom_spunit_aliases = {}

local spintent_extra_char = P(1) - spintent_forbidden_in_extra

spintent_number_pattern = Ct(
    Cg(spintent_num_sign^-1, "sign")
    * spintent_opt_spaces
    * Cg(spintent_num_chunk_keep^-1, "integer")
    * (
        spintent_opt_spaces
        * Cg(C(spintent_num_decimal), "decimal")
        * spintent_opt_spaces
        * Cg(spintent_num_chunk_keep, "fraction")
    )^-1
    * (
        spintent_opt_spaces
        * spintent_num_semi
        * spintent_opt_spaces
        * Cg(spintent_num_chunk_keep, "period")
    )^-1
    * (
        spintent_opt_spaces
        * S"eE"
        * spintent_opt_spaces
        * Cg(Cs(spintent_num_sign^-1 * spintent_num_chunk), "exponent")
    )^-1
    * spintent_opt_spaces
    * Cg(Cs(spintent_extra_char^0), "extra")
    * P(-1)
)

local function spintent_rae_format_digits(str_num, reverse)
    if not str_num or str_num == "" then return "" end

    str_num = tostring(str_num)
    local len = #str_num -- Los números en Lua son 1 byte por carácter (ASCII)
    if len <= 4 then return str_num end

    local chunks = {}
    if reverse then
        for i = 1, len, 3 do
            chunks[#chunks + 1] = s_sub(str_num, i, i + 2)
        end
    else
        local first = len % 3
        if first == 0 then first = 3 end
        chunks[#chunks + 1] = s_sub(str_num, 1, first)

        for i = first + 1, len, 3 do
            chunks[#chunks + 1] = s_sub(str_num, i, i + 2)
        end
    end

    return t_concat(chunks, "\\,")
end

local spintent_strip_math_spaces = Cs((spintent_discard_space + P(1)) ^ 0)

-- Entrada Unicode de las unidades: el signo menos (U+2212), el punto medio
-- (·, ⋅, ∙) como producto, la barra de división (∕, ⁄), los exponentes en
-- superíndice (m², s⁻¹) y º, ˚, ∘ como el símbolo de grado.
local spintent_sup_digit =
      P("⁰") / "0" + P("¹") / "1" + P("²") / "2" + P("³") / "3"
    + P("⁴") / "4" + P("⁵") / "5" + P("⁶") / "6" + P("⁷") / "7"
    + P("⁸") / "8" + P("⁹") / "9"
local spintent_sup_exp =
    Cs((P("⁻") / "-") ^ -1 * spintent_sup_digit ^ 1)
    / function(e) return "^{" .. e .. "}" end
local spintent_unit_input_unicode = Cs((
      spintent_sup_exp
    + P("−") / "-"
    + (P("·") + P("⋅") + P("∙")) / "*"
    + (P("∕") + P("⁄")) / "/"
    + (P("º") + P("˚") + P("∘")) / "°"
    + P(1)
) ^ 0)

register_tex_cmd("luafun_clean_split_and_set", function(raw_string)
    raw_string = spintent_trim(raw_string)

    local result = spintent_number_pattern:match(raw_string)

    -- Prevención de creación de tabla si falla el match (nil or {})
    local r_sign = (result and result.sign) or ""
    local r_int  = (result and result.integer) or ""
    local r_frac = (result and result.fraction) or ""

    local r_int_clean  = spintent_strip_math_spaces:match(r_int)
    local r_frac_clean = spintent_strip_math_spaces:match(r_frac)

    local r_dec    = (result and result.decimal) or ""
    local r_period = (result and result.period) or ""
    local r_extra  = (result and result.extra)
    local r_exp    = (result and result.exponent) or ""

    local has_exponent = spintent_bool_str(r_exp ~= "")
    local above = ""
    local below = ""
    local unit_status = "valid"
    local has_units = "false"
    local denom_has_numeric = "false"

    if r_extra then
        local extra = spintent_unit_input_unicode:match(spintent_trim(r_extra))

        if spintent_custom_spunit_aliases[extra] then
            extra = spintent_custom_spunit_aliases[extra]
        end

        if extra ~= "" then
            has_units = "true"
            local parts = {}
            for part in s_gmatch(extra, "[^/]+") do
                parts[#parts + 1] = part
            end

            if #parts > 2 or s_match(extra, "/%s*/") then
                unit_status = "multislash"
            else
                above = parts[1] or ""
                below = parts[2] or ""

                if below ~= "" and s_match(below, "^%s*%d") then
                    denom_has_numeric = "true"
                end
            end
        end
    end

    local is_million_clean = "false"
    if r_int_clean ~= "" then
        local int_value = tonumber(r_int_clean)
        if int_value and int_value > 999999 and (int_value % 1000000 == 0) then
            is_million_clean = "true"
        end
    end

    local has_dec = r_dec ~= ""
    local has_per = r_period ~= ""

    local dec_and_per      = "false"
    local not_dec_and_per  = "false"
    local not_dec_not_per  = "false"

    if has_dec and has_per then
        dec_and_per = "true"
    elseif not has_dec and has_per then
        not_dec_and_per = "true"
    elseif not has_dec and not has_per then
        not_dec_not_per = "true"
    end

    local has_integer = "false"

    if r_int_clean ~= "" and r_dec == "" and r_frac_clean == "" and r_period == "" and has_exponent == "false" and has_units == "false" then
        has_integer = "true"
    end

    spintent_set_macro("luaset_part_int_tl", r_int)
    spintent_set_macro("luaset_part_dec_tl", r_frac)
    spintent_set_macro("luaset_sign_tl", r_sign)
    spintent_set_macro("luaset_dec_sep_tl", r_dec)
    spintent_set_macro("luaset_part_period_tl", r_period)
    spintent_set_macro("luaset_only_part_int_str", r_int_clean)
    spintent_set_macro("luaset_only_part_dec_str", r_frac_clean)
    spintent_set_macro("luaset_only_part_period_str", (result and result.period) or "")
    spintent_set_macro("luaset_format_part_int_str", spintent_rae_format_digits(r_int_clean, false))
    spintent_set_macro("luaset_format_part_dec_str", spintent_rae_format_digits(r_frac_clean, true))
    spintent_set_macro("luaset_millons_str", is_million_clean)
    spintent_set_macro("luaset_decimal_period_str", dec_and_per)
    spintent_set_macro("luaset_not_decimal_period_str", not_dec_and_per)
    spintent_set_macro("luaset_not_decimal_not_period_str", not_dec_not_per)
    spintent_set_macro("luaset_has_exponent_str", has_exponent)
    spintent_set_macro("luaset_exponent_tl", r_exp)
    spintent_set_macro("luaset_has_units_str", has_units)
    spintent_set_macro("luaset_status_str", unit_status)
    spintent_set_macro("luaset_arg_above_tl", above)
    spintent_set_macro("luaset_arg_below_tl", below)
    spintent_set_macro("luaset_denom_has_number_str", denom_has_numeric)
    spintent_set_macro("luaset_has_integer_str", has_integer)

    if r_frac_clean ~= "" and s_match(r_frac_clean, "^0+$") then
        spintent_set_macro("luaset_dec_is_all_zeros_str", "true")
    else
        spintent_set_macro("luaset_dec_is_all_zeros_str", "false")
    end
end, { "string" })
end

-- UNIDADES FÍSICAS Y CIENTÍFICAS (\spunit)

do
local spintent_units = {
    ["°K"]   = "°K",
    ["A"]    = "A",    ["B"]    = "B",     ["Bq"]   = "Bq",   ["C"]    = "C",
    ["Da"]   = "Da",   ["F"]    = "F",     ["Gy"]   = "Gy",   ["H"]    = "H",
    ["Hz"]   = "Hz",   ["J"]    = "J",     ["K"]    = "K",    ["l"]    = "l",
    ["L"]    = "L",    ["ℓ"]    = "ℓ",     ["N"]    = "N",    ["Np"]   = "Np",
    ["Pa"]   = "Pa",   ["S"]    = "S",     ["Sv"]   = "Sv",   ["T"]    = "T",
    ["V"]    = "V",    ["W"]    = "W",     ["Wb"]   = "Wb",   ["a"]    = "a",
    ["atm"]  = "atm",  ["au"]   = "au",    ["b"]    = "b",    ["bar"]  = "bar",
    ["cal"]  = "cal",  ["cd"]   = "cd",    ["d"]    = "d",    ["dB"]   = "dB",
    ["dyn"]  = "dyn",  ["eV"]   = "eV",    ["erg"]  = "erg",  ["g"]    = "g",
    ["h"]    = "h",    ["ha"]   = "ha",    ["kat"]  = "kat",  ["kg"]   = "kg",
    ["km"]   = "km",   ["lm"]   = "lm",    ["lx"]   = "lx",   ["m"]    = "m",
    ["cm"]   = "cm",   ["min"]  = "min",   ["mm"]   = "mm",   ["mol"]  = "mol",
    ["pc"]   = "pc",   ["rad"]  = "rad",   ["rpm"]  = "rpm",  ["s"]    = "s",
    ["sr"]   = "sr",   ["t"]    = "t",     ["u"]    = "u",    ["w"]    = "W",
    ["y"]    = "y",    ["°"]    = "°",     ["°C"]   = "°C",   ["°F"]   = "°F",
    ["Ω"]    = "Ω",    ["℧"]    = "℧",     ["′"]    = "′",    ["″"]    = "″",
    ["Å"]    = "Å",    ["µ"]    = "µ",
    ["in"]  = "in",    ["pulgada"]  = "in",   ["pulgadas"]  = "in",
    ["ft"]  = "ft",    ["pie"]      = "ft",   ["pies"]    = "ft",
    ["yd"]  = "yd",    ["yarda"]    = "yd",   ["yardas"]  = "yd",
    ["mi"]  = "mi",    ["milla"]    = "mi",   ["millas"]  = "mi",
    ["lb"]  = "lb",    ["libra"]    = "lb",   ["libras"]  = "lb",
    ["oz"]  = "oz",    ["onza"]     = "oz",   ["onzas"]   = "oz",
    ["gal"] = "gal",   ["galon"]    = "gal",  ["galones"] = "gal",
    ["hora"]     = "h",   ["horas"]      = "h",
    ["dia"]      = "d",   ["dias"]       = "d",
    ["caloria"]  = "cal", ["calorias"]   = "cal",
    ["faradio"]  = "F",   ["culombio"]   = "C",
    ["bit"]      = "b",   ["byte"]       = "B",
    ["bytes"]    = "B",   ["fahrenheit"] = "°F",
    ["kelvin"]   = "K",   ["Kelvin"]   = "K",
    ["ohmio"]    = "Ω",   ["ohm"]      = "Ω",   ["Omega"]    = "Ω",
    ["amperio"]  = "A",   ["ampere"]   = "A",
    ["voltio"]   = "V",   ["volt"]     = "V",
    ["vatio"]    = "W",   ["watt"]     = "W",
    ["julio"]    = "J",   ["joule"]    = "J",
    ["newton"]   = "N",
    ["pascal"]   = "Pa",
    ["hercio"]   = "Hz",  ["hertz"]    = "Hz",
    ["metro"]    = "m",   ["metros"]   = "m",
    ["segundo"]  = "s",   ["segundos"] = "s",
    ["litro"]    = "l",   ["l-litro"]  = "l",
    ["gramo"]    = "g",   ["gramos"]   = "g",
    ["angstrom"] = "Å",   ["ángstrom"] = "Å",   ["ångström"] = "Å",
    ["celsius"]  = "°C",  ["degC"]     = "°C",  ["℃"]        = "°C",
    ["degF"]     = "°F",  ["℉"]        = "°F",  ["micro"]    = "µ",
    ["minmin"]   = "′",   ["segseg"]   = "″",   ["u-masa"]   = "u",
    ["mho"]      = "℧",
    -- Unidades legales (Real Decreto 2032/2009) que MathCAT no conoce: se
    -- escriben por el nombre y se leen con un nombre propio (ver abajo).
    ["belio"]    = "B",    ["area"]     = "a",    ["área"]     = "a",
    ["barn"]     = "barn", ["tex"]      = "tex",  ["gon"]      = "gon",
    ["milla-nautica"] = "M",   ["milla-náutica"] = "M",
    ["dioptria"] = "dioptría", ["dioptría"] = "dioptría",
    ["quilate"]  = "quilate",  ["vuelta"]   = "vuelta",
    -- Uso corriente en español e informática: MathCAT las conoce y concuerda
    -- el número con el nombre («un kilovatio hora», «5 kilovatios hora»).
    ["kcal"]  = "kcal",   ["Wh"]    = "Wh",     ["kWh"]   = "kWh",    ["MWh"]   = "MWh",
    ["GWh"]   = "GWh",    ["Ah"]    = "Ah",     ["mAh"]   = "mAh",    ["mmHg"]  = "mmHg",
    ["Torr"]  = "Torr",   ["mbar"]  = "mbar",   ["cc"]    = "cc",     ["kn"]    = "kn",
    ["CV"]    = "CV",     ["kgf"]   = "kgf",    ["ppm"]   = "ppm",    ["uma"]   = "uma",
    ["ua"]    = "ua",     ["psi"]   = "psi",    ["KB"]    = "KB",     ["kbit"]  = "kbit",
    ["Mbit"]  = "Mbit",   ["Gbit"]  = "Gbit",   ["Tbit"]  = "Tbit",   ["bps"]   = "bps",
    ["kbps"]  = "kbps",   ["Mbps"]  = "Mbps",   ["Gbps"]  = "Gbps",   ["Tbps"]  = "Tbps",
    ["Bps"]   = "Bps",    ["kBps"]  = "kBps",   ["MBps"]  = "MBps",   ["GBps"]  = "GBps",
    ["dpi"]   = "dpi",    ["ppp"]   = "ppp",    ["px"]    = "px",     ["fps"]   = "fps",
    ["FLOPS"] = "FLOPS",  ["GFLOPS"]= "GFLOPS", ["TFLOPS"]= "TFLOPS", ["PFLOPS"]= "PFLOPS",
    ["MIPS"]  = "MIPS",   ["dBm"]   = "dBm",
    ["㎡"]   = "m^2",      ["㎢"]   = "km^2",     ["㎠"]   = "cm^2",     ["㎜²"]  = "mm^2",
    ["㎥"]   = "m^3",      ["㎦"]   = "km^3",     ["㎤"]   = "cm^3",     ["㎜³"]  = "mm^3",
    ["㎐"]   = "Hz",       ["㎑"]   = "kHz",      ["㎒"]   = "MHz",      ["㎓"]   = "GHz",      ["㎔"]   = "THz",
    ["㎽"]   = "mW",       ["㎾"]   = "kW",       ["㎿"]   = "MW",       ["㎴"]   = "pV",       ["㎵"]   = "nV",
    ["㎶"]   = "µV",       ["㎷"]   = "mV",       ["㎸"]   = "kV",       ["㎀"]   = "pA",       ["㎁"]   = "nA",
    ["㎂"]   = "µA",       ["㎃"]   = "mA",       ["㎄"]   = "kA",       ["㎫"]   = "MPa",      ["㎬"]   = "GPa",
    ["㎺"]   = "pW",       ["㎻"]   = "nW",       ["㎼"]   = "µW",
    ["㎍"]   = "µg",       ["㎎"]   = "mg",       ["㎏"]   = "kg",
    ["㎜"]   = "mm",       ["㎝"]   = "cm",       ["㎞"]   = "km",       ["㎛"]   = "µm",       ["㎕"]   = "µL",
    ["㎖"]   = "mL",       ["㎗"]   = "dL",       ["㎘"]   = "kL",       ["㎭"]   = "rad",
    ["㎅"]   = "KB",       ["㎆"]   = "MB",       ["㎇"]   = "GB",       ["㎈"]   = "cal",      ["㎉"]   = "kcal",
    ["㎊"]   = "pF",       ["㎋"]   = "nF",       ["㎌"]   = "µF",       ["㎙"]   = "fm",       ["㎚"]   = "nm",
    ["㎟"]   = "mm^2",     ["㎣"]   = "mm^3",     ["㎩"]   = "Pa",       ["㎪"]   = "kPa",      ["㎰"]   = "ps",
    ["㎱"]   = "ns",       ["㎲"]   = "µs",       ["㎳"]   = "ms",       ["㎹"]   = "MV",       ["㏀"]   = "kΩ",
    ["㏁"]   = "MΩ",       ["㏃"]   = "Bq",       ["㏄"]   = "cc",       ["㏅"]   = "cd",       ["㏈"]   = "dB",
    ["㏉"]   = "Gy",       ["㏊"]   = "ha",       ["㏌"]   = "in",       ["㏐"]   = "lm",       ["㏓"]   = "lx",
    ["㏖"]   = "mol",      ["㏛"]   = "sr",       ["㏜"]   = "Sv",       ["㏝"]   = "Wb",       ["㍱"]   = "hPa",
    ["㍴"]   = "bar",      ["㍶"]   = "pc",       ["㍷"]   = "dm",       ["㍸"]   = "dm^2",     ["㍹"]   = "dm^3"
}

-- Los símbolos compactos con barra son alias: la barra y el exponente pasan
-- por el mismo camino que "m/s^{2}", así MathCAT lee el denominador en
-- singular y el exponente queda solo en la unidad que lo lleva.
spintent_custom_spunit_aliases["㎧"] = "m/s"
spintent_custom_spunit_aliases["㎨"] = "m/s^2"
spintent_custom_spunit_aliases["㏆"] = "C/kg"
spintent_custom_spunit_aliases["㏞"] = "V/m"
spintent_custom_spunit_aliases["㏟"] = "A/m"
spintent_custom_spunit_aliases["㎮"] = "rad/s"
spintent_custom_spunit_aliases["㎯"] = "rad/s^2"

-- Lectura propia de los símbolos sexagesimales. Las demás unidades, también
-- las compactas (㎡, ℃…), se leen con :unit, para que MathCAT concuerde
-- con el número («un grado Celsius», «23 metros al cuadrado»).
local spintent_unit_compact_spoken_names = {
    ["'"]      = "minutos",
    ["''"]     = "segundos",
    ['"']      = "segundos",
    ["minmin"] = "minutos",
    ["segseg"] = "segundos",
    ["′"]      = "minutos",
    ["″"]      = "segundos",
    -- µ suelta: con :unit MathCAT la deletrea («µs»); como literal se lee
    -- «micro». Pegada a una unidad se trata aparte (prefijo, ver abajo).
    ["µ"]      = "_micro",
    -- Nombre fijo, sin concordar con el número: su símbolo lo usa otra unidad
    -- en MathCAT (B, a, M).
    ["belio"]  = "_belio",   ["area"]   = "_área",    ["área"]   = "_área",
    ["milla-nautica"] = "_milla-náutica", ["milla-náutica"] = "_milla-náutica",
}

local spintent_custom_spunit_spoken_names = {}

local spintent_normalizations = {
    ["\u{212A}"] = "K", ["\u{2126}"] = "Ω", ["ℓ"] = "\\ell", ["μ"] = "µ",
    ["°\u{212A}"] = "°K",
    ["\u{212B}"] = "Å",
    ["'"]  = "′", ["''"] = "″", ['"']  = "″", ["minmin"] = "′", ["segseg"] = "″",
    ["\u{2019}"] = "′", ["\u{201D}"] = "″"
}

local spintent_tex_accents = {
    ["\\'a"] = "á", ["\\'e"] = "é", ["\\'i"] = "í", ["\\'o"] = "ó", ["\\'u"] = "ú",
    ["\\'A"] = "Á", ["\\'E"] = "É", ["\\'I"] = "Í", ["\\'O"] = "Ó", ["\\'U"] = "Ú",
    ["\\\"u"] = "ü", ["\\\"U"] = "Ü", ["\\~n"] = "ñ", ["\\~N"] = "Ñ"
}

function spintent_sanitize_for_screen_reader(raw_string)
    if not raw_string then return "" end
    local clean = s_gsub(raw_string, "[{}]", "")
    clean = s_gsub(clean, "\\[\'~\x22].", spintent_tex_accents)
    clean = s_gsub(clean, "%s+", "-")
    return clean
end

register_tex_cmd("luafun_define_custom_unit", function(unit_symbol, spoken_name)
    if spintent_units[unit_symbol] or spintent_custom_spunit_spoken_names[unit_symbol] or spintent_custom_spunit_aliases[unit_symbol] then
        spintent_set_macro("spunit_luaset_status_str", "duplicate")
        return
    end

    -- Sanitizamos y aglutinamos para MathCAT
    local clean_spoken_name = spintent_sanitize_for_screen_reader(spoken_name)

    -- El prefijo _ marca un intent propio, no reconocido por MathCAT
    spintent_custom_spunit_spoken_names[unit_symbol] = "_" .. clean_spoken_name
    spintent_units[unit_symbol] = unit_symbol

    spintent_set_macro("spunit_luaset_status_str", "success")
end, { "string", "string" })

-- °, ′, ″ son los tres símbolos sexagesimales reconocidos -- chequeo
-- compartido por las dos ramas de spintent_spunit_lookup.
local function spintent_is_sexagesimal_symbol(s)
    return s == "°" or s == "′" or s == "″"
end

-- Busca una unidad con exponente opcional ("m", "m^2", "㎡"). Devuelve
-- nil si no existe; si existe, { canonical, read, exp, sexagesimal } con
-- 'exp' vacío cuando la unidad no lleva exponente.
local function spintent_spunit_lookup(raw_unit_name)
    raw_unit_name = s_gsub(raw_unit_name, "%s+", "")
    local clean_exp_format = s_gsub(raw_unit_name, "[{}]", "")

    local search_name = spintent_normalizations[clean_exp_format] or spintent_normalizations[raw_unit_name] or raw_unit_name
    local canonical = spintent_units[search_name] or spintent_units[clean_exp_format]

    if canonical then
        local base_clean = s_gsub(canonical, "%^%-?%d+", "")
        local spoken = spintent_custom_spunit_spoken_names[base_clean]
            or spintent_unit_compact_spoken_names[raw_unit_name]
            or spintent_unit_compact_spoken_names[clean_exp_format]
            or spintent_unit_compact_spoken_names[search_name]
            or ":unit"

        local base, exp = s_match(canonical, "([^%^]+)%^(%-?%d+)")
        if not (base and exp) then
            base, exp = canonical, ""
        end
        return {
            canonical   = base,
            read        = spoken,
            exp         = exp,
            sexagesimal = spintent_is_sexagesimal_symbol(canonical),
        }
    end

    local literal_base, literal_exp = s_match(clean_exp_format, "([^%^]+)%^(%-?%d+)")
    if literal_base and literal_exp then
        local canonical_base = spintent_units[spintent_normalizations[literal_base] or literal_base]
        if canonical_base then
            return {
                canonical   = canonical_base,
                read        = spintent_custom_spunit_spoken_names[canonical_base] or ":unit",
                exp         = literal_exp,
                sexagesimal = spintent_is_sexagesimal_symbol(canonical_base),
            }
        end
    end

    -- µ (o μ) pegada a una unidad conocida ("µm", "µg", "µs^2"): una sola
    -- unidad con prefijo, para que MathCAT lea el prefijo junto con la
    -- unidad y no el símbolo µ suelto. Solo si la unidad se lee con :unit
    -- (sin lectura propia) y no es sexagesimal ni lleva otro µ delante.
    local rest = s_match(clean_exp_format, "^µ(.+)$")
        or s_match(clean_exp_format, "^μ(.+)$")
    if rest then
        local inner = spintent_spunit_lookup(rest)
        if inner and inner.read == ":unit" and not inner.sexagesimal
           and not s_match(inner.canonical, "^µ") then
            inner.canonical = "µ" .. inner.canonical
            return inner
        end
    end
    return nil
end

-- \spunit: parte un producto de unidades ("u1*u2^n*...") en sus términos
-- y busca cada uno. Para el término <i> deja en
--   l__spintent_spunit_luaset_<which>_<i>_{canonical,read}_str y _exp_tl
-- sus datos, y en l__spintent_spunit_luaset_<which>_{n,found,sexa}_str el
-- número de términos, si todos existen y si es una única unidad
-- sexagesimal. 'which' es "above" o "below".
register_tex_cmd("luafun_spunit_parse_product", function(which, product)
    local prefix = "spunit_luaset_" .. which .. "_"
    local n, all_found, sexagesimal = 0, true, false
    for term in s_gmatch(product .. "*", "([^*]*)%*") do
        n = n + 1
        local info = spintent_spunit_lookup(term)
        if info then
            spintent_set_macro(prefix .. n .. "_canonical_str", info.canonical)
            spintent_set_macro(prefix .. n .. "_read_str", info.read)
            spintent_set_macro(prefix .. n .. "_exp_tl", info.exp)
            sexagesimal = info.sexagesimal
        else
            all_found = false
        end
    end
    spintent_set_macro(prefix .. "n_str", tostring(n))
    spintent_set_bool(prefix .. "found_str", all_found)
    spintent_set_bool(prefix .. "sexa_str", all_found and n == 1 and sexagesimal)
end, { "string", "string" })

register_tex_cmd("luafun_define_spunit_alias", function(alias_name, unit_expression)
    alias_name = s_gsub(alias_name, "%s+", "")
    unit_expression = spintent_trim(unit_expression)
    if spintent_units[alias_name] or spintent_normalizations[alias_name] or spintent_custom_spunit_aliases[alias_name] then
        spintent_set_macro("spunit_luaset_status_str", "duplicate")
        return
    end
    local is_valid = true
    local _, slash_count = s_gsub(unit_expression, "/", "")
    if slash_count > 1 then is_valid = false end

    if s_match(unit_expression, "[^%a°ΩµÅℓ′″℧%*%/%^%-%d%s%'%\x22{}]") then is_valid = false end
    if is_valid then
        for unit_base in s_gmatch(unit_expression, "[%a°ΩµÅℓ′″℧%'%\x22]+") do
            if not (spintent_units[unit_base] or spintent_normalizations[unit_base]) then is_valid = false; break end
        end
    end
    if not is_valid then
        spintent_set_macro("spunit_luaset_status_str", "invalid-expr")
    else
        spintent_custom_spunit_aliases[alias_name] = unit_expression
        spintent_set_macro("spunit_luaset_status_str", "success")
    end
end, { "string", "string" })
end

-- DIVISAS Y MONEDAS (\spmoney)

do
local spintent_internal_currencies = {
    ["$"]        = "$",         ["€"]        = "€",         ["£"]        = "£",         ["¥"]        = "¥",
    ["¢"]        = "¢",         ["₩"]        = "₩",         ["₪"]        = "₪",         ["₹"]        = "₹",
    ["₽"]        = "₽",         ["₺"]        = "₺",         ["₴"]        = "₴",
    ["dolar"]    = "$",         ["dolares"]  = "$",         ["usd"]      = "$",
    ["peso"]     = "$",         ["pesos"]    = "$",         ["clp"]      = "$",         ["mxn"]      = "$",
    ["euro"]     = "€",         ["euros"]    = "€",         ["eur"]      = "€",
    ["libra"]    = "£",         ["libras"]   = "£",         ["gbp"]      = "£",
    ["yen"]      = "¥",         ["yenes"]    = "¥",         ["yuan"]     = "¥",         ["yuanes"]   = "¥",
    ["jpy"]      = "¥",         ["cny"]      = "¥",         ["centavo"]  = "¢",         ["centavos"] = "¢",
    ["won"]      = "₩",         ["wons"]     = "₩",         ["krw"]      = "₩",
    ["shekel"]   = "₪",         ["shekels"]  = "₪",         ["sequel"]   = "₪",         ["sequeles"] = "₪",
    ["ils"]      = "₪",         ["rupia"]    = "₹",         ["rupias"]   = "₹",         ["inr"]      = "₹",
    ["rublo"]    = "₽",         ["rublos"]   = "₽",         ["rub"]      = "₽",
    ["lira"]     = "₺",         ["liras"]    = "₺",         ["try"]      = "₺",
    ["grivna"]   = "₴",         ["grivnas"]  = "₴",         ["uah"]      = "₴",
}

local spintent_currency_grammatical_dict = {
    ["$"]        = { sing = "peso",                  plur = "pesos",                  conde = "de-pesos" },
    ["peso"]     = { sing = "peso",                  plur = "pesos",                  conde = "de-pesos" },
    ["pesos"]    = { sing = "peso",                  plur = "pesos",                  conde = "de-pesos" },
    ["clp"]      = { sing = "peso-chileno",          plur = "pesos-chilenos",          conde = "de-pesos-chilenos" },
    ["mxn"]      = { sing = "peso-mexicano",         plur = "pesos-mexicanos",         conde = "de-pesos-mexicanos" },
    ["dolar"]    = { sing = "dólar",                 plur = "dólares",                conde = "de-dólares" },
    ["dolares"]  = { sing = "dólar",                 plur = "dólares",                conde = "de-dólares" },
    ["usd"]      = { sing = "dólar-estadounidense",  plur = "dólares-estadounidenses", conde = "de-dólares-estadounidenses" },
    ["euro"]     = { sing = "euro",                  plur = "euros",                  conde = "de-euros" },
    ["euros"]    = { sing = "euro",                  plur = "euros",                  conde = "de-euros" },
    ["eur"]      = { sing = "euro",                  plur = "euros",                  conde = "de-euros" },
    ["libra"]    = { sing = "libra",                 plur = "libras",                 conde = "de-libras" },
    ["libras"]   = { sing = "libra",                 plur = "libras",                 conde = "de-libras" },
    ["gbp"]      = { sing = "libra",                 plur = "libras",                 conde = "de-libras" },
    ["yen"]      = { sing = "yen",                   plur = "yenes",                  conde = "de-yenes" },
    ["yenes"]    = { sing = "yen",                   plur = "yenes",                  conde = "de-yenes" },
    ["jpy"]      = { sing = "yen",                   plur = "yenes",                  conde = "de-yenes" },
    ["yuan"]     = { sing = "yuan",                  plur = "yuanes",                 conde = "de-yuanes" },
    ["yuanes"]   = { sing = "yuan",                  plur = "yuanes",                 conde = "de-yuanes" },
    ["cny"]      = { sing = "yuan",                  plur = "yuanes",                 conde = "de-yuanes" },
    ["won"]      = { sing = "won",                   plur = "wons",                   conde = "de-wons" },
    ["krw"]      = { sing = "won",                   plur = "wons",                   conde = "de-wons" },
    ["shekel"]   = { sing = "séquel",                plur = "séqueles",               conde = "de-séqueles" },
    ["ils"]      = { sing = "séquel",                plur = "séqueles",               conde = "de-séqueles" },
    ["rupia"]    = { sing = "rupia",                 plur = "rupias",                 conde = "de-rupias" },
    ["inr"]      = { sing = "rupia",                 plur = "rupias",                 conde = "de-rupias" },
    ["rublo"]    = { sing = "rublo",                 plur = "rublos",                 conde = "de-rublos" },
    ["rub"]      = { sing = "rublo",                 plur = "rublos",                 conde = "de-rublos" },
    ["lira"]     = { sing = "lira",                  plur = "liras",                  conde = "de-liras" },
    ["try"]      = { sing = "lira",                  plur = "liras",                  conde = "de-liras" },
    ["grivna"]   = { sing = "grivna",                plur = "grivnas",                conde = "de-grivnas" },
    ["uah"]      = { sing = "grivna",                plur = "grivnas",                conde = "de-grivnas" },
    ["€"]        = { sing = "euro",                  plur = "euros",                  conde = "de-euros" },
    ["£"]        = { sing = "libra",                 plur = "libras",                 conde = "de-libras" },
    ["¥"]        = { sing = "yen",                   plur = "yenes",                  conde = "de-yenes" },
    ["₩"]        = { sing = "won",                   plur = "wons",                   conde = "de-wons" },
    ["₪"]        = { sing = "séquel",                plur = "séqueles",               conde = "de-séqueles" },
    ["₹"]        = { sing = "rupia",                 plur = "rupias",                 conde = "de-rupias" },
    ["₽"]        = { sing = "rublo",                 plur = "rublos",                 conde = "de-rublos" },
    ["₺"]        = { sing = "lira",                  plur = "liras",                  conde = "de-liras" },
    ["₴"]        = { sing = "grivna",                plur = "grivnas",                conde = "de-grivnas" },
    ["¢"]        = { sing = "centavo",               plur = "centavos",               conde = "de-centavos" },
    ["centavo"]  = { sing = "centavo",               plur = "centavos",               conde = "de-centavos" },
    ["centavos"] = { sing = "centavo",               plur = "centavos",               conde = "de-centavos" },
}

local spintent_currency_subunits_matrix = {
    ["pesos"]                   = { sing = "centavo", plur = "centavos" },
    ["pesos-chilenos"]          = nil,
    ["pesos-colombianos"]       = nil,
    ["pesos-mexicanos"]         = { sing = "centavo", plur = "centavos" },
    ["dólares"]                 = { sing = "centavo", plur = "centavos" },
    ["dólares-estadounidenses"] = { sing = "centavo", plur = "centavos" },
    ["euros"]                   = { sing = "céntimo", plur = "céntimos" },
    ["libras"]                  = { sing = "penique", plur = "peniques" },
    ["yenes"]                   = nil,
    ["yuanes"]                  = { sing = "fen",     plur = "fen" },
    ["wons"]                    = nil,
    ["séqueles"]                = { sing = "ágora",   plur = "agorot" },
    ["rupias"]                  = { sing = "paisa",   plur = "paisas" },
    ["rublos"]                  = { sing = "kopek",   plur = "kopeks" },
    ["liras"]                   = { sing = "kuruş",   plur = "kuruş" },
    ["grivnas"]                 = { sing = "kopek",   plur = "kopeks" }
}

local spintent_currency_spoken_names = {
    ["$"]        = "pesos",                    ["peso"]    = "pesos",                    ["pesos"]   = "pesos",
    ["clp"]      = "pesos-chilenos",           ["mxn"]     = "pesos-mexicanos",
    ["dolar"]    = "dólares-estadounidenses",  ["dolares"] = "dólares-estadounidenses",  ["usd"]     = "dólares-estadounidenses",
    ["euro"]     = "euros",                    ["euros"]   = "euros",                    ["eur"]     = "euros",
    ["libra"]    = "libras",                   ["libras"]  = "libras",                   ["gbp"]     = "libras",
    ["yen"]      = "yenes",                    ["yenes"]   = "yenes",                    ["jpy"]     = "yenes",
    ["yuan"]     = "yuanes",                   ["yuanes"]  = "yuanes",                   ["cny"]     = "yuanes",
    ["centavo"]  = "centavos",                 ["centavos"]= "centavos",
    ["won"]      = "wons",                     ["krw"]     = "wons",
    ["shekel"]   = "séqueles",                 ["ils"]     = "séqueles",
    ["rupia"]    = "rupias",                   ["inr"]     = "rupias",
    ["rublo"]    = "rublos",                   ["rub"]     = "rublos",
    ["lira"]     = "liras",                    ["try"]     = "liras",
    ["grivna"]   = "grivnas",                  ["uah"]     = "grivnas",
    ["€"]        = "euros",
    ["£"]        = "libras",
    ["¥"]        = "yenes",
    ["¢"]        = "centavos",
    ["₩"]        = "wons",
    ["₪"]        = "séqueles",
    ["₹"]        = "rupias",
    ["₽"]        = "rublos",
    ["₺"]        = "liras",
    ["₴"]        = "grivnas",
}

-- Clave de búsqueda de una moneda: sin espacios en los extremos, \$ igual
-- que $, sin acentos y en minúsculas
local spintent_money_accents = {
    ["á"] = "a", ["é"] = "e", ["í"] = "i", ["ó"] = "o", ["ú"] = "u", ["ü"] = "u",
    ["Á"] = "a", ["É"] = "e", ["Í"] = "i", ["Ó"] = "o", ["Ú"] = "u", ["Ü"] = "u",
}

local function spintent_money_key(str)
    local key = spintent_trim(str)
    key = s_gsub(key, "^\\%$", "$")
    key = s_gsub(key, "[\xC3][\x80-\xBF]", spintent_money_accents)
    return s_lower(key)
end

-- Códigos ISO 4217 que se imprimen como código cuando se escriben en mayúsculas
local spintent_money_iso_codes = {
    clp = true, mxn = true, usd = true, eur = true, gbp = true, jpy = true, cny = true,
    krw = true, ils = true, inr = true, rub = true, ["try"] = true, uah = true,
}

-- Escritura válida de una moneda: sin mayúsculas (símbolos y alias) o un
-- código ISO escrito todo en mayúsculas; cualquier otra mezcla no es válida
local function spintent_money_valid_case(raw, clean)
    local trimmed = spintent_trim(raw)
    if not (s_match(trimmed, "%u") or s_match(trimmed, "\xC3[\x80-\x9E]")) then
        return true
    end
    return spintent_money_iso_codes[clean] and trimmed == s_upper(trimmed)
end

register_tex_cmd("luafun_spmoney_lookup_data", function(currency_name)
    local trimmed = spintent_trim(currency_name)
    local clean = spintent_money_key(currency_name)
    local resolved_symbol = spintent_internal_currencies[clean] or "$"

    local gram_entry = spintent_currency_grammatical_dict[clean] or spintent_currency_grammatical_dict[resolved_symbol]
        or { sing = "peso", plur = "pesos", conde = "de-pesos" }

    local position = "pre"
    if resolved_symbol == "€" or resolved_symbol == "¢" then position = "post" end

    if spintent_money_iso_codes[clean] and trimmed == s_upper(trimmed) then
        spintent_set_macro("spmoney_luaset_print_iso_str", "true")
    else
        spintent_set_macro("spmoney_luaset_print_iso_str", "false")
    end

    local sub_db = spintent_currency_subunits_matrix[gram_entry.plur]

    spintent_set_macro("spmoney_luaset_symbol_str", resolved_symbol)
    spintent_set_macro("spmoney_luaset_position_str", position)
    spintent_set_macro("spmoney_luaset_sing_str", gram_entry.sing)
    spintent_set_macro("spmoney_luaset_plur_str", gram_entry.plur)
    spintent_set_macro("spmoney_luaset_conde_str", gram_entry.conde)

    if sub_db then
        spintent_set_macro("spmoney_luaset_subsing_str", sub_db.sing)
        spintent_set_macro("spmoney_luaset_subplur_str", sub_db.plur)
    else
        spintent_set_macro("spmoney_luaset_subsing_str", "")
        spintent_set_macro("spmoney_luaset_subplur_str", "")
    end
end, { "string" })

register_tex_cmd("luafun_spmoney_normalize_key", function(raw_input)
    local clean = spintent_money_key(raw_input)
    local resolved_symbol = spintent_internal_currencies[clean]
    local resolved_spoken = spintent_currency_spoken_names[clean]
        or (resolved_symbol and spintent_currency_spoken_names[resolved_symbol])

    if resolved_spoken and spintent_money_valid_case(raw_input, clean) then
        spintent_set_macro("spmoney_luaset_currency_arg_str", resolved_spoken)
        spintent_set_macro("spmoney_luaset_status_str", "found")
    else
        spintent_set_macro("spmoney_luaset_currency_arg_str", raw_input)
        spintent_set_macro("spmoney_luaset_status_str", "notfound")
    end
end, { "string" })

-- Dígitos, signos, espacios, separadores numéricos y espacios matemáticos
local spintent_money_num_item = spintent_math_space + S"0123456789 \t\r\n+-.,{}:;"

-- Extrae solo la moneda (borra la parte numérica)
local spintent_money_curr_only = Cs(((spintent_money_num_item / "") + P(1))^0)

-- Extrae solo el número matemático puro (conserva los espacios matemáticos)
local spintent_money_num_only = Cs((spintent_money_num_item + (P(1) / ""))^0)

register_tex_cmd("luafun_spmoney_prepare_input", function(raw_input)
    local curr_part = spintent_money_curr_only:match(raw_input)
    local num_part  = spintent_money_num_only:match(raw_input)

    spintent_set_macro("spmoney_luaset_extracted_curr_str", curr_part)
    spintent_set_macro("spmoney_luaset_extracted_num_tl", num_part)
end, { "string" })
end

-- ABREVIATURAS Y ORDINALES (\spshort)

do
local spintent_spshort_dict = {
  ["dr.a"]   = { expand = "doctora",   layout_type = "superscript", base = "Dr.", suffix = "a" },
  ["dr.as"]  = { expand = "doctoras",  layout_type = "superscript", base = "Dr.", suffix = "as" },
  ["prof.a"] = { expand = "profesora", layout_type = "superscript", base = "Prof.", suffix = "a" },
  ["d.a"]    = { expand = "doña",      layout_type = "superscript", base = "D.", suffix = "a" },
  ["m.a"]    = { expand = "maría",     layout_type = "superscript", base = "M.", suffix = "a" },
  ["n.o"]    = { expand = "número",    layout_type = "superscript", base = "N.", suffix = "o" },
  ["n.os"]   = { expand = "números",   layout_type = "superscript", base = "N.", suffix = "os" },
  ["c.ia"]   = { expand = "compañía",  layout_type = "superscript", base = "C.", suffix = "ia" },

  ["dr.ª"] = { expand = "doctora", layout_type = "superscript", base = "Dr.", suffix = "a" },
  ["d.ª"]  = { expand = "doña",    layout_type = "superscript", base = "D.", suffix = "a" },
  ["n.º"]  = { expand = "número",  layout_type = "superscript", base = "N.", suffix = "o" },

  ["pág."] = { expand = "página",   layout_type = "linear_regular", output = "pág." },
  ["pag."] = { expand = "página",   layout_type = "linear_regular", output = "pág." },
  ["vol."] = { expand = "volumen",  layout_type = "linear_regular", output = "vol." },
  ["etc."] = { expand = "etcétera", layout_type = "linear_regular", output = "etc." },

  ["et al."]    = { expand = "y otros",      layout_type = "linear_regular", output = "et\u{00A0}al." },
  ["et. al."]   = { expand = "y otros",      layout_type = "linear_regular", output = "et\u{00A0}al." },
  ["ibíd."]     = { expand = "ibídem",       layout_type = "linear_regular", output = "ibíd." },
  ["ibid."]     = { expand = "ibídem",       layout_type = "linear_regular", output = "ibíd." },
  ["op. cit."]  = { expand = "obra citada",  layout_type = "linear_regular", output = "op.\u{00A0}cit." },
  ["op.cit."]   = { expand = "obra citada",  layout_type = "linear_regular", output = "op.\u{00A0}cit." },
  ["loc. cit."] = { expand = "lugar citado", layout_type = "linear_regular", output = "loc.\u{00A0}cit." },
  ["loc.cit."]  = { expand = "lugar citado", layout_type = "linear_regular", output = "loc.\u{00A0}cit." },
  ["v. gr."]    = { expand = "verbigracia",  layout_type = "linear_regular", output = "v.\u{00A0}gr." },
  ["v.gr."]     = { expand = "verbigracia",  layout_type = "linear_regular", output = "v.\u{00A0}gr." },
  ["i. e."]     = { expand = "esto es",      layout_type = "linear_regular", output = "i.\u{00A0}e." },
  ["i.e."]      = { expand = "esto es",      layout_type = "linear_regular", output = "i.\u{00A0}e." },
  ["e. g."]     = { expand = "por ejemplo",  layout_type = "linear_regular", output = "e.\u{00A0}g." },
  ["e.g."]      = { expand = "por ejemplo",  layout_type = "linear_regular", output = "e.\u{00A0}g." },
  ["p. ej."]    = { expand = "por ejemplo",  layout_type = "linear_regular", output = "p.\u{00A0}ej." },
  ["p.ej."]     = { expand = "por ejemplo",  layout_type = "linear_regular", output = "p.\u{00A0}ej." },

  ["sr."]    = { expand = "señor",       layout_type = "linear_regular", output = "Sr." },
  ["sra."]   = { expand = "señora",      layout_type = "linear_regular", output = "Sra." },
  ["srta."]  = { expand = "señorita",    layout_type = "linear_regular", output = "Srta." },
  ["dr."]    = { expand = "doctor",      layout_type = "linear_regular", output = "Dr." },
  ["dra."]   = { expand = "doctora",     layout_type = "linear_regular", output = "Dra." },
  ["dres."]  = { expand = "doctores",    layout_type = "linear_regular", output = "Dres." },
  ["dras."]  = { expand = "doctoras",    layout_type = "linear_regular", output = "Dras." },
  ["prof."]  = { expand = "profesor",    layout_type = "linear_regular", output = "Prof." },
  ["profa."] = { expand = "profesora",   layout_type = "linear_regular", output = "Profa." },
  ["profs."] = { expand = "profesores",  layout_type = "linear_regular", output = "Profs." },
  ["ing."]   = { expand = "ingeniero",   layout_type = "linear_regular", output = "Ing." },
  ["ings."]  = { expand = "ingenieros",  layout_type = "linear_regular", output = "Ings." },
  ["lic."]   = { expand = "licenciado",  layout_type = "linear_regular", output = "Lic." },
  ["v. b."]  = { expand = "visto bueno", layout_type = "linear_regular", output = "V.\u{00A0}B." },
  ["v.b."]   = { expand = "visto bueno", layout_type = "linear_regular", output = "V.\u{00A0}B." },

  ["s. a."]    = { expand = "sociedad anónima",      layout_type = "linear_caps",    output = "S.\u{00A0}A." },
  ["s.a."]     = { expand = "sociedad anónima",      layout_type = "linear_caps",    output = "S.\u{00A0}A." },
  ["ee. uu."]  = { expand = "estados unidos",        layout_type = "linear_caps",    output = "EE.\u{00A0}UU." },
  ["ee.uu."]   = { expand = "estados unidos",        layout_type = "linear_caps",    output = "EE.\u{00A0}UU." },
  ["dd. hh."]  = { expand = "derechos humanos",      layout_type = "linear_caps",    output = "DD.\u{00A0}HH." },
  ["dd.hh."]   = { expand = "derechos humanos",      layout_type = "linear_caps",    output = "DD.\u{00A0}HH." },
  ["jj. oo."]  = { expand = "juegos olímpicos",      layout_type = "linear_caps",    output = "JJ.\u{00A0}OO." },
  ["jj.oo."]   = { expand = "juegos olímpicos",      layout_type = "linear_caps",    output = "JJ.\u{00A0}OO." },
  ["ff. aa."]  = { expand = "fuerzas armadas",       layout_type = "linear_caps",    output = "FF.\u{00A0}AA." },
  ["ff.aa."]   = { expand = "fuerzas armadas",       layout_type = "linear_caps",    output = "FF.\u{00A0}AA." },
  ["rr. ee."]  = { expand = "relaciones exteriores", layout_type = "linear_caps",    output = "RR.\u{00A0}EE." },
  ["rr.ee."]   = { expand = "relaciones exteriores", layout_type = "linear_caps",    output = "RR.\u{00A0}EE." },
  ["cc. aa."]  = { expand = "comunidades autónomas", layout_type = "linear_caps",    output = "CC.\u{00A0}AA." },
  ["cc.aa."]   = { expand = "comunidades autónomas", layout_type = "linear_caps",    output = "CC.\u{00A0}AA." },
  ["p. d."]    = { expand = "posdata",               layout_type = "linear_caps",    output = "P.\u{00A0}D." },
  ["p.d."]     = { expand = "posdata",               layout_type = "linear_caps",    output = "P.\u{00A0}D." },

-- Solo por compatibilidad (no deben llevar punto acorde a la RAE)
  ["d. n. i."] = { expand = "documento nacional de identidad", layout_type = "linear_caps", output = "D.\u{00A0}N.\u{00A0}I." },
  ["d.n.i."]   = { expand = "documento nacional de identidad", layout_type = "linear_caps", output = "D.\u{00A0}N.\u{00A0}I." },
  ["r. u. t."] = { expand = "rol único tributario", layout_type = "linear_caps", output = "R.\u{00A0}U.\u{00A0}T." },
  ["r.u.t."]   = { expand = "rol único tributario", layout_type = "linear_caps", output = "R.\u{00A0}U.\u{00A0}T." },
  ["r. u. n."] = { expand = "rol único nacional", layout_type = "linear_caps", output = "R.\u{00A0}U.\u{00A0}N." },
  ["r.u.n."]   = { expand = "rol único nacional", layout_type = "linear_caps", output = "R.\u{00A0}U.\u{00A0}N." },

  ["a. c."]    = { expand = "antes de Cristo",          layout_type = "linear_mixed",   output = "a.\u{00A0}C." },
  ["a.c."]     = { expand = "antes de Cristo",          layout_type = "linear_mixed",   output = "a.\u{00A0}C." },
  ["d. c."]    = { expand = "después de Cristo",        layout_type = "linear_mixed",   output = "d.\u{00A0}C." },
  ["d.c."]     = { expand = "después de Cristo",        layout_type = "linear_mixed",   output = "d.\u{00A0}C." },

  ["dni"]      = { expand = "documento nacional de identidad",     layout_type = "small_caps_pure", output = "DNI" },
  ["run"]      = { expand = "rol único nacional",                  layout_type = "small_caps_pure", output = "RUN" },
  ["rut"]      = { expand = "rol único tributario",                layout_type = "small_caps_pure", output = "RUT" },
  ["onu"]      = { expand = "organización de las naciones unidas", layout_type = "small_caps_pure", output = "ONU" },
  ["rae"]      = { expand = "real academia española",             layout_type = "small_caps_pure", output = "RAE" },
  ["ong"]      = { expand = "organización no gubernamental",      layout_type = "small_caps_pure", output = "ONG" },
  ["ongs"]     = { expand = "organizaciones no gubernamentales",  layout_type = "small_caps_pure", output = "ONGs" },
  ["urss"]     = { expand = "unión de repúblicas socialistas soviéticas", layout_type = "small_caps_pure", output = "URSS" },
  ["oea"]      = { expand = "organización de los estados americanos", layout_type = "small_caps_pure", output = "OEA" },
  ["oms"]      = { expand = "organización mundial de la salud",    layout_type = "small_caps_pure", output = "OMS" },
  ["fmi"]      = { expand = "fondo monetario internacional",      layout_type = "small_caps_pure", output = "FMI" },
  ["bid"]      = { expand = "banco interamericano de desarrollo", layout_type = "small_caps_pure", output = "BID" },
  ["otan"]     = { expand = "organización del tratado del atlántico norte", layout_type = "small_caps_pure", output = "OTAN" },
  ["unam"]     = { expand = "universidad nacional autónoma de méxico", layout_type = "small_caps_pure", output = "UNAM" },
  ["pib"]      = { expand = "producto interno bruto",             layout_type = "small_caps_pure", output = "PIB" },
  ["ue"]       = { expand = "unión europea",                       layout_type = "small_caps_pure", output = "UE" },
  ["eau"]      = { expand = "emiratos árabes unidos",              layout_type = "small_caps_pure", output = "EAU" },
  ["ru"]       = { expand = "reino unido",                         layout_type = "small_caps_pure", output = "RU" },
  ["rca"]      = { expand = "república centroafricana",            layout_type = "small_caps_pure", output = "RCA" },
  ["rdc"]      = { expand = "república democrática del congo",     layout_type = "small_caps_pure", output = "RDC" },
  ["rfa"]      = { expand = "república federal alemana",           layout_type = "small_caps_pure", output = "RFA" },
  ["rda"]      = { expand = "república democrática alemana",       layout_type = "small_caps_pure", output = "RDA" },

  ["unicef"]   = { expand = "fondo de las naciones unidas para la infancia", layout_type = "acronym_long",   output = "Unicef" },
  ["unesco"]   = { expand = "organización de las naciones unidas para la educación, la ciencia y la cultura", layout_type = "acronym_long",   output = "Unesco" },
  ["mercosur"] = { expand = "mercado común del sur",               layout_type = "acronym_long",   output = "Mercosur" },
  ["cepal"]    = { expand = "comisión económica para américa latina", layout_type = "acronym_long",  output = "Cepal" },
  ["celac"]    = { expand = "comunidad de estados latinoamericanos", layout_type = "acronym_long",  output = "Celac" },
  ["unasur"]   = { expand = "unión de naciones suramericanas",     layout_type = "acronym_long",   output = "Unasur" },
  ["acnur"]    = { expand = "alto comisionado de las naciones unidas", layout_type = "acronym_long",  output = "Acnur" },
  ["mineduc"]  = { expand = "ministerio de educación",            layout_type = "acronym_long",   output = "Mineduc" },
  ["senadis"]  = { expand = "servicio nacional de la discapacidad", layout_type = "acronym_long",  output = "Senadis" },
  ["conicet"]  = { expand = "consejo nacional de investigaciones", layout_type = "acronym_long",   output = "Conicet" }
}

local spintent_spshort_ord_suffixes = {
  ["a"]  = "ª",
  ["o"]  = "º",
  ["er"] = "er",
  ["os"] = "os",
  ["as"] = "as"
}

local spintent_ord_units = {
  [1] = "primer", [2] = "segund", [3] = "tercer", [4] = "cuart", [5] = "quint",
  [6] = "sext",   [7] = "séptim", [8] = "octav",  [9] = "noven"
}

local spintent_ord_tens = {
  [1] = "décim",       [2] = "vigésim",     [3] = "trigésim",    [4] = "cuadragésim",
  [5] = "quincuagésim",[6] = "sexagésim",   [7] = "septuagésim", [8] = "octogésim",
  [9] = "nonagésim"
}

local function spintent_get_semantic_ordinal(val, suffix)
    if val < 1 or val > 99 then
        return val .. (spintent_spshort_ord_suffixes[suffix] or suffix)
    end

    local end_char = (suffix == "a" or suffix == "as") and "a" or "o"
    local plural = (suffix == "as" or suffix == "os") and "s" or ""

    if suffix == "er" then
        end_char = "o"
        plural = ""
    end

    local ten_val = math_floor(val / 10)
    local unit_val = val % 10

    if val == 11 and suffix ~= "er" then return "undécim" .. end_char .. plural end
    if val == 12 then return "duodécim" .. end_char .. plural end

    local result = ""
    if ten_val > 0 then
        result = spintent_ord_tens[ten_val] .. end_char .. plural
    end

    if unit_val > 0 then
        local unit_str = spintent_ord_units[unit_val]

        if unit_val == 1 and suffix ~= "er" then unit_str = "primer" end
        if unit_val == 3 and suffix ~= "er" then unit_str = "tercer" end

        local unit_end = (suffix == "er") and "" or (end_char .. plural)
        local full_unit = unit_str .. unit_end

        if ten_val > 0 then
            result = result .. " " .. full_unit
        else
            result = full_unit
        end
    end

    return result
end

spintent_ordinal_words = spintent_get_semantic_ordinal

local spintent_spshort_digits       = spintent_digit^1
local spintent_spshort_dot          = P(".")
local spintent_spshort_raw_suffix   = C(P("er") + P("os") + P("as") + P("a") + P("o"))
                                    + (P("ª") / "a") + (P("º") / "o")
local spintent_spshort_illegal_suff = C((R("az") + R("AZ"))^1)

local spintent_spshort_ord_grammar = P({
  "Entry",
  Entry  = #spintent_digit * spintent_spshort_V("Main"),
  Main   = C(spintent_spshort_digits) * spintent_spshort_dot * (spintent_spshort_raw_suffix + spintent_spshort_illegal_suff * Cg(Cc(true)))
})

local function spintent_spshort_execute_analysis(raw_input)
    local clean_input = spintent_normalize_key(raw_input)

    local dict_match = spintent_spshort_dict[clean_input]
    if not dict_match then
        if s_sub(clean_input, -1) == "." then
            dict_match = spintent_spshort_dict[s_sub(clean_input, 1, -2)]
        else
            dict_match = spintent_spshort_dict[clean_input .. "."]
        end
    end

    if dict_match then
        spintent_set_macro("spshort_luaset_status_str", "success")
        spintent_set_macro("spshort_luaset_layout_str", dict_match.layout_type)
        spintent_set_macro("spshort_luaset_expand_str", dict_match.expand)

        if dict_match.layout_type == "superscript" then
            spintent_set_macro("spshort_luaset_base_str", dict_match.base)
            spintent_set_macro("spshort_luaset_suffix_str", dict_match.suffix)
        else
            spintent_set_macro("spshort_luaset_output_str", dict_match.output)
        end
        return
    end

    local ordinal_input = clean_input
    if s_sub(ordinal_input, -1) == "." and not s_match(ordinal_input, "%d+%.%a+$") and not s_match(ordinal_input, "^%d+%.") then
        ordinal_input = s_sub(ordinal_input, 1, -2)
    end

    local num_part, suffix_part, is_illegal = spintent_spshort_ord_grammar:match(ordinal_input)

    if num_part and not is_illegal and spintent_spshort_ord_suffixes[suffix_part] then

        if suffix_part == "er" then
            local val = tonumber(num_part)
            local last_digit = val % 10
            if last_digit ~= 1 and last_digit ~= 3 then
                spintent_set_macro("spshort_luaset_status_str", "error")
                return
            end
        end

        local semantic_read = spintent_get_semantic_ordinal(tonumber(num_part), suffix_part)

        spintent_set_macro("spshort_luaset_status_str", "success")
        spintent_set_macro("spshort_luaset_layout_str", "superscript")
        spintent_set_macro("spshort_luaset_expand_str", semantic_read)
        spintent_set_macro("spshort_luaset_base_str", num_part .. ".")
        spintent_set_macro("spshort_luaset_suffix_str", spintent_spshort_ord_suffixes[suffix_part])
        return
    end

    if s_match(raw_input, "^%a+$") then
        spintent_set_macro("spshort_luaset_status_str", "fallback")
        spintent_set_macro("spshort_luaset_layout_str", "none")
        spintent_set_macro("spshort_luaset_expand_str", raw_input)
        spintent_set_macro("spshort_luaset_output_str", raw_input)
    else
        spintent_set_macro("spshort_luaset_status_str", "error")
    end
end

register_tex_cmd("luafun_spshort_process", function(raw_input)
    spintent_spshort_execute_analysis(raw_input)
end, { "string" })

-- \spnord: solo numeros ordinales del 1 al 99, sin el diccionario de
-- abreviaturas. Entrega el numero con su punto (base) y el sufijo tal cual
-- lo pide la regla ordinal de MathCAT: o, a, er, os, as.
register_tex_cmd("luafun_spnord_process", function(raw_input)
    local clean_input = spintent_normalize_key(raw_input)
    local num_part, suffix_part, is_illegal =
        (spintent_spshort_ord_grammar * -P(1)):match(clean_input)

    if num_part and not is_illegal and spintent_spshort_ord_suffixes[suffix_part] then
        local val = tonumber(num_part)
        local last_digit = val % 10
        if val >= 1 and val <= 99
           and (suffix_part ~= "er" or last_digit == 1 or last_digit == 3) then
            spintent_set_macro("spnord_luaset_status_str", "success")
            spintent_set_macro("spnord_luaset_base_str", num_part .. ".")
            spintent_set_macro("spnord_luaset_suffix_str", suffix_part)
            return
        end
    end
    spintent_set_macro("spnord_luaset_status_str", "error")
end, { "string" })
end

-- SIGLOS Y NÚMEROS ROMANOS (\spsiglo)

do
local spintent_arab_to_roman_map = {
  {1000, "m"}, {900, "cm"}, {500, "d"}, {400, "cd"},
  {100, "c"}, {90, "xc"}, {50, "l"}, {40, "xl"},
  {10, "x"}, {9, "ix"}, {5, "v"}, {4, "iv"}, {1, "i"}
}

local spintent_roman_to_arab_byte_map = {
  [105] = 1,   -- 'i'
  [118] = 5,   -- 'v'
  [120] = 10,  -- 'x'
  [108] = 50,  -- 'l'
  [99]  = 100, -- 'c'
  [100] = 500, -- 'd'
  [109] = 1000 -- 'm'
}

local function spintent_arabic_to_roman(num)
    local result = {}
    for i = 1, #spintent_arab_to_roman_map do
        local pair = spintent_arab_to_roman_map[i]
        while num >= pair[1] do
            result[#result + 1] = pair[2]
            num = num - pair[1]
        end
    end
    return t_concat(result)
end

local function spintent_roman_to_arabic(str_roman)
    local total = 0
    local i = 1
    local len = #str_roman

    while i <= len do
        local v1 = spintent_roman_to_arab_byte_map[s_byte(str_roman, i)] or 0

        if i + 1 <= len then
            local v2 = spintent_roman_to_arab_byte_map[s_byte(str_roman, i + 1)] or 0

            if v1 < v2 then
                total = total + (v2 - v1)
                i = i + 2
            else
                total = total + v1
                i = i + 1
            end
        else
            total = total + v1
            i = i + 1
        end
    end
    return total
end

register_tex_cmd("luafun_spsiglo_parse", function(raw_siglo_input)
    local clean = s_lower(s_gsub(raw_siglo_input, "%s+", ""))
    local arabic_val = nil
    local roman_val = nil
    local is_error = false

    if s_match(clean, "^%d+$") then
        arabic_val = tonumber(clean)
        if arabic_val > 0 and arabic_val < 4000 then
            roman_val = spintent_arabic_to_roman(arabic_val)
        else
            is_error = true
        end
    elseif s_match(clean, "^[ivxlcdm]+$") and clean ~= "" then
        roman_val = clean
        arabic_val = spintent_roman_to_arabic(clean)

        if arabic_val >= 4000 or spintent_arabic_to_roman(arabic_val) ~= clean then
            is_error = true
        end
    else
        is_error = true
    end

    if is_error then
        spintent_set_macro("spsiglo_luaset_error_str", "true")
        spintent_set_macro("spsiglo_luaset_arabic_str", "")
        spintent_set_macro("spsiglo_luaset_roman_min_str", "")
    else
        spintent_set_macro("spsiglo_luaset_error_str", "false")
        spintent_set_macro("spsiglo_luaset_arabic_str", tostring(arabic_val))
        spintent_set_macro("spsiglo_luaset_roman_min_str", roman_val)
    end
end, { "string" })
end

-- \spsiglo[ordinal]: lectura ordinal (1 a 99) del numero ya validado.
-- Entrega "true" en ord_error si el numero pasa de 99.
register_tex_cmd("luafun_spsiglo_ordinal", function(arabic, gender)
    local val = tonumber(arabic)
    if not val or val < 1 or val > 99 then
        spintent_set_macro("spsiglo_luaset_ord_error_str", "true")
        spintent_set_macro("spsiglo_luaset_ord_words_str", "")
        return
    end
    local suffix = (gender == "f") and "a" or "o"
    spintent_set_macro("spsiglo_luaset_ord_error_str", "false")
    spintent_set_macro("spsiglo_luaset_ord_words_str",
        spintent_ordinal_words(val, suffix))
end, { "string", "string" })

-- FECHA Y HORA (\spdate, \sptime)

do
local spintent_date_sep = C(S"/-.")

-- Patrón neutro: 3 partes numéricas divididas por 2 separadores
local spintent_date_pattern = Ct(
    Cg(spintent_num_chunk, "p1") * Cg(spintent_date_sep, "sep1") * Cg(spintent_num_chunk, "p2") * Cg(spintent_date_sep, "sep2") * Cg(spintent_num_chunk, "p3") * P(-1)
)

-- Función auxiliar: Validar que el día y mes existan (¡incluyendo bisiestos!)
local days_in_month = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}

local function spintent_is_valid_date(d, m, y)
    if m < 1 or m > 12 then return false end
    if d < 1 then return false end

    -- Ajuste para febrero en años bisiestos
    if m == 2 then
        local is_leap = (y % 4 == 0 and y % 100 ~= 0) or (y % 400 == 0)
        if is_leap then
            return d <= 29
        end
    end
    return d <= days_in_month[m]
end

register_tex_cmd("luafun_spdate_parse", function(raw_date_input)
    if not raw_date_input then return end
    local clean_str = s_gsub(raw_date_input, "%s+", "")
    local result = spintent_date_pattern:match(clean_str)

    -- Si no encaja el patrón, o si el usuario mezcla separadores (ej. 2024-01/02) -> error
    if not result or result.sep1 ~= result.sep2 then
        spintent_set_macro("spdate_luaset_error_str", "true")
        return
    end

    local p1, p2, p3 = result.p1, result.p2, result.p3
    local sep = result.sep1
    local year, month, day

    -- Como spintent_num_chunk elimina espacios, las longitudes son exactas
    local p1_len = #p1
    local p3_len = #p3

    -- Detección del Año
    if p1_len == 4 and p3_len <= 2 then
        year, month, day = p1, p2, p3
    elseif p3_len == 4 and p1_len <= 2 then
        day, month, year = p1, p2, p3
    else
        -- Si ninguno tiene 4 dígitos (ej. 12-10-81) o ambos lo tienen, hay ambigüedad
        spintent_set_macro("spdate_luaset_error_str", "true")
        return
    end

    local num_y, num_m, num_d = tonumber(year), tonumber(month), tonumber(day)

    -- Validación de calendario real
    if not (num_y and num_m and num_d) or not spintent_is_valid_date(num_d, num_m, num_y) then
        spintent_set_macro("spdate_luaset_error_str", "true")
        return
    end

    -- Reglas de renderizado visual
    local output_str
    if p1_len == 4 and sep == "/" then
        -- Único caso a corregir: YYYY/MM/DD se invierte a DD/MM/YYYY
        output_str = day .. "/" .. month .. "/" .. year
    else
        -- Para el resto, se devuelve EXACTAMENTE el mismo formato que ingresó
        output_str = p1 .. sep .. p2 .. sep .. p3
    end

    -- Si sobrevivió a todo, pasamos el resultado a TeX
    spintent_set_macro("spdate_luaset_error_str", "false")
    spintent_set_macro("spdate_luaset_output_str", output_str)
end, { "string" })

local spintent_time_pattern = Ct(
    Cg(spintent_num_chunk, "h") * P":" * Cg(spintent_num_chunk, "m") * (P":" * Cg(spintent_num_chunk, "s"))^-1 * P(-1)
)

register_tex_cmd("luafun_sptime_parse", function(raw_time_input)
    if not raw_time_input then return end
    local clean_str = s_gsub(raw_time_input, "%s+", "")
    local result = spintent_time_pattern:match(clean_str)

    if not result then
        spintent_set_macro("sptime_luaset_error_str", "true")
        return
    end

    local h = tonumber(result.h)
    local m = tonumber(result.m)
    local s = result.s and tonumber(result.s) or nil

    if not h or not m or h >= 24 or m >= 60 or (s and s >= 60) then
        spintent_set_macro("sptime_luaset_error_str", "true")
        return
    end

    spintent_set_macro("sptime_luaset_error_str", "false")
    spintent_set_macro("sptime_luaset_base_str", result.h .. ":" .. result.m)

    -- Solo es "fracción especial" si la hora es < 13 y los minutos son 15 o 30
    if h < 13 and (m == 15 or m == 30) then
        spintent_set_macro("sptime_luaset_is_fraction_str", "true")
    else
        spintent_set_macro("sptime_luaset_is_fraction_str", "false")
    end

    if result.s then
        spintent_set_macro("sptime_luaset_has_seconds_str", "true")
        spintent_set_macro("sptime_luaset_seconds_str", result.s)
    else
        spintent_set_macro("sptime_luaset_has_seconds_str", "false")
        spintent_set_macro("sptime_luaset_seconds_str", "")
    end
end, { "string" })
end

-- MATEMÁTICAS: MCM Y MCD (\spmcm, \spmcd)

do
local function spintent_gcd_algorithm(val_a, val_b)
    while val_b ~= 0 do val_a, val_b = val_b, val_a % val_b end
    return val_a
end

local function spintent_lcm_algorithm(val_a, val_b)
    if val_a == 0 or val_b == 0 then return 0 end
    return math_floor((val_a * val_b) / spintent_gcd_algorithm(val_a, val_b))
end

local function spintent_execute_mcm_mcd_result(raw_csv_list, tl_out, operation_fn)
    local numbers = {}

    for item in s_gmatch(raw_csv_list, "([^,]+)") do
        local clean_item = spintent_trim(item)
        local result = spintent_number_pattern:match(clean_item) or {}

        local r_int  = result.integer
        local r_sign = result.sign
        local r_dec  = result.decimal
        local r_per  = result.period
        local r_ext  = result.extra

        local es_natural = r_int and (not r_sign or r_sign == "")
            and (not r_dec or r_dec == "") and (not r_per or r_per == "")
            and (not r_ext or s_gsub(r_ext, "%s+", "") == "")

        if es_natural then
            numbers[#numbers + 1] = tonumber(r_int)
        else
            return
        end
    end
    if #numbers == 0 then return end
    local final_result = numbers[1]
    for i = 2, #numbers do final_result = operation_fn(final_result, numbers[i]) end
    token_set_macro(tl_out, s_format("%d", final_result))
end

register_tex_cmd("luafun_calculate_mcd", function(raw_csv_list)
    spintent_execute_mcm_mcd_result(raw_csv_list, "l__spintent_spmcd_luaset_mcd_value_tl", spintent_gcd_algorithm)
end, { "string" })

register_tex_cmd("luafun_calculate_mcm", function(raw_csv_list)
    spintent_execute_mcm_mcd_result(raw_csv_list, "l__spintent_spmcm_luaset_mcm_value_tl", spintent_lcm_algorithm)
end, { "string" })

-- Clasifica CADA argumento de la lista (sin abortar en el primero no
-- numerico, a diferencia de spintent_execute_mcm_mcd_result)
register_tex_cmd("luafun_mc_classify_args", function(raw_csv_list)
    local types = {}
    local all_numeric = true
    for item in s_gmatch(raw_csv_list, "([^,]+)") do
        local clean_item = spintent_trim(item)
        local result = spintent_number_pattern:match(clean_item) or {}

        local es_natural = result.integer and (not result.sign or result.sign == "")
            and (not result.decimal or result.decimal == "") and (not result.period or result.period == "")
            and (not result.extra or s_gsub(result.extra, "%s+", "") == "")

        if es_natural then
            types[#types + 1] = "number"
        else
            types[#types + 1] = "other"
            all_numeric = false
        end
    end
    spintent_set_macro("mc_luaset_types_clist", t_concat(types, ","))
    spintent_set_bool("mc_luaset_all_numeric_str", all_numeric)
end, { "string" })

-- Clasifica un solo argumento (mismo chequeo que
-- spintent_execute_mcm_mcd_result) -- para \spnD/\spnM. Un cero se
-- marca como error: el argumento debe ser un entero positivo.
register_tex_cmd("luafun_spnmd_classify", function(raw_arg)
    local clean_item = spintent_trim(raw_arg)
    local result = spintent_number_pattern:match(clean_item) or {}

    local es_natural = result.integer and (not result.sign or result.sign == "")
        and (not result.decimal or result.decimal == "") and (not result.period or result.period == "")
        and (not result.extra or s_gsub(result.extra, "%s+", "") == "")

    local es_cero = es_natural and s_match(result.integer, "^0+$") ~= nil

    spintent_set_bool("spnmd_luaset_is_number_str", es_natural and not es_cero)
    spintent_set_bool("spnM_spnD_luaset_error_str", es_cero)
end, { "string" })
end

-- SISTEMA SEXAGESIMAL (\spang)

do
-- Los minutos y los segundos son opcionales: "45", "45:30" y "45:30:15"
-- son válidos; una entrada vacía no.
local spintent_angle_sexag_pattern = Ct(
    -P(-1) * Cg(spintent_num_chunk^-1, "a")
    * (P ":" * Cg(spintent_num_chunk^-1, "b") * (P ":" * Cg(spintent_num_chunk^-1, "c"))^-1)^-1
    * P(-1)
)

register_tex_cmd("luafun_spang_parse", function(raw_sexag_str)
    raw_sexag_str = s_gsub(raw_sexag_str, "%s+", "")
    local result = spintent_angle_sexag_pattern:match(raw_sexag_str)

    if not result then
        spintent_set_macro("spang_luaset_error_str", "true")
        return
    end

    spintent_set_macro("spang_luaset_error_str", "false")
    spintent_set_macro("spang_luaset_grado_str", result.a or "")
    spintent_set_macro("spang_luaset_minuto_str", result.b or "")
    spintent_set_macro("spang_luaset_segundo_str", result.c or "")
end, { "string" })
end

-- MATEMÁTICAS: MÚLTIPLOS Y DIVISORES (\spnM, \spnD)

do
local function spintent_calculate_multiples(n_val, count)
    local results = {}
    for i = 1, count do
        results[#results + 1] = tostring(n_val * i)
    end
    return t_concat(results, ", ")
end

local function spintent_calculate_divisors(n_val, limit)
    local divisors = {}
    -- Algoritmo optimizado de raíz cuadrada para divisores rápidos
    for i = 1, math_floor(math_sqrt(n_val)) do
        if n_val % i == 0 then
            divisors[#divisors + 1] = i
            -- Si el cociente es diferente, agregarlo también
            local quotient = n_val // i
            if i ~= quotient then
                divisors[#divisors + 1] = quotient
            end
        end
    end
    -- Ordenar los divisores de menor a mayor
    t_sort(divisors)

    local results = {}
    local actual_count = #divisors
    local count_to_show = (limit > 0) and math_min(limit, actual_count) or actual_count

    for i = 1, count_to_show do
        results[#results + 1] = tostring(divisors[i])
    end

    local is_truncated = spintent_bool_str(count_to_show < actual_count)
    return t_concat(results, ", "), is_truncated
end

local function spintent_execute_spnM_spnD_result(raw_n, raw_limit, is_multiple)
    spintent_set_macro("spnM_spnD_luaset_error_str", "false")

    local num_n = tonumber(raw_n)
    if not num_n or num_n < 1 then
        spintent_set_macro("spnM_spnD_luaset_error_str", "true")
        return
    end

    local clean_limit = spintent_normalize_key(raw_limit)
    local num_limit = tonumber(clean_limit) or 0
    if clean_limit == "all" or clean_limit == "" then
        num_limit = 0
    end

    if is_multiple then
        if num_limit <= 0 then num_limit = 5 end -- 5 múltiplos por defecto
        local result_str = spintent_calculate_multiples(num_n, num_limit)

        spintent_set_macro("spnM_luaset_result_tl", result_str)
        spintent_set_macro("spnM_luaset_is_truncated_str", "true") -- Siempre infinitos
    else
        local result_str, is_truncated = spintent_calculate_divisors(num_n, num_limit)

        spintent_set_macro("spnD_luaset_result_tl", result_str)
        spintent_set_macro("spnD_luaset_is_truncated_str", is_truncated)
    end
end

register_tex_cmd("luafun_calcular_nM", function(raw_n, raw_limit)
    spintent_execute_spnM_spnD_result(raw_n, raw_limit, true)
end, { "string", "string" })

register_tex_cmd("luafun_calcular_nD", function(raw_n, raw_limit)
    spintent_execute_spnM_spnD_result(raw_n, raw_limit, false)
end, { "string", "string" })

-- Diccionario simbolo/comando -> lectura para \spnewread/\spread

local spintent_spread_dict = {}

register_tex_cmd("luafun_spread_new", function(sym, reading)
    if spintent_spread_dict[sym] then
        spintent_set_macro("spread_luaset_status_str", "duplicate")
    else
        spintent_spread_dict[sym] = reading
        spintent_set_macro("spread_luaset_status_str", "success")
    end
end, { "string", "string" })

register_tex_cmd("luafun_spread_lookup", function(sym)
    local reading = spintent_spread_dict[sym]
    if reading then
        spintent_set_macro("spread_luaset_status_str", "found")
        spintent_set_macro("spread_luaset_reading_str", reading)
    else
        spintent_set_macro("spread_luaset_status_str", "notfound")
    end
end, { "string" })
end

-- NÚMEROS MIXTOS (\spmQ); ver https://tex.stackexchange.com/q/764828

do
local spintent_font_cache = {}

-- Tabla constante: nunca cambia entre llamadas, se construye una sola vez
-- en vez de en cada invocación de \spmQ.
local spintent_mathstyle_names = {
    [0] = "display",      [1] = "display",
    [2] = "text",         [3] = "text",
    [4] = "script",       [5] = "script",
    [6] = "scriptscript", [7] = "scriptscript",
}

local function spintent_get_scaled_font(id, factor)
    local key = tostring(id) .. ":" .. tostring(factor)
    if spintent_font_cache[key] then return spintent_font_cache[key] end

    local old_font = font.getfont(id)
    if not old_font or not old_font.specification then return id end

    local specification = old_font.specification
    specification.size = math_floor(old_font.size * factor)

    local new_id = luaotfload.define_font(specification)
    spintent_font_cache[key] = new_id
    return new_id
end

local function spintent_build_char_noads(str)
    local head, tail
    for i = 1, #str do
        local kernel = node.new("math_char")
        kernel.char  = str:byte(i)
        kernel.fam   = 0
        local n      = node.new("noad")
        n.subtype    = 0
        n.nucleus    = kernel
        if not head then head = n tail = n
        else tail.next = n tail = n end
    end
    return head
end

local function spintent_build_submlist_noad(str)
    local mlist  = node.new("sub_mlist")
    mlist.head   = spintent_build_char_noads(str)
    local noad   = node.new("noad")
    noad.subtype = 0
    noad.nucleus = mlist
    return noad
end

local function spintent_medir_frac(dt, cmd)
    tex.runtoks(function()
        tex.sprint(document_cctab,
            s_format([[\setbox0\hbox{$\%sstyle\%s{0}{0}$}]], dt, cmd)
        )
    end)
    local h  = tex.box[0].height
    local dp = tex.box[0].depth
    tex.box[0] = nil
    return h, dp
end

register_tex_cmd("luafun_spmQ_scale_int", function(entero, frac_cmd)
    local display_type = (frac_cmd == "dfrac") and "display" or
        (spintent_mathstyle_names[tonumber(tex.mathstyle)] or "text")

    -- 1. Medir fracción
    local frac_height, frac_depth = spintent_medir_frac(display_type, frac_cmd)
    local ht_frac_real = frac_height + frac_depth

    -- 2. Construir y medir la hlist del entero UNA sola vez, antes de
    --    escalarla.
    local h_esc = node.mlist_to_hlist(spintent_build_submlist_noad(entero), display_type, false)
    local ht_entero = h_esc.height + h_esc.depth

    -- 3. Factor
    local factor = (ht_entero == 0) and 1.0 or (ht_frac_real / ht_entero)

    -- 4. Escalado + ancho + glyphs físicos en una sola pasada node.direct

    local ancho = 0
    local glyph_nodes = {}

    for n in d_traverse(d_todirect(h_esc.list)) do
        local ch = d_getfield(n, "char")
        if ch >= 48 and ch <= 57 then
            local new_id = spintent_get_scaled_font(d_getfield(n, "font"), factor)
            d_setfield(n, "font", new_id)
            local f = font.getfont(new_id)
            if f and f.characters then
                local c = f.characters[ch]
                if c then
                    d_setfield(n, "width",  c.width)
                    d_setfield(n, "height", c.height)
                    d_setfield(n, "depth",  c.depth)
                end
            end
            ancho = ancho + d_getfield(n, "width")
            glyph_nodes[#glyph_nodes + 1] = d_tonode(n)
        else
            ancho = ancho + d_getfield(n, "width")
        end
    end

    h_esc.width  = ancho
    h_esc.height = frac_height
    h_esc.depth  = frac_depth
    h_esc.shift  = math_floor(frac_depth + 0.5)

    -- 5. sub_box con mathml_filter usando node.direct
    local sub = d_new("sub_box")
    d_setfield(sub, "head", d_todirect(h_esc))

    local noad = d_new("noad")
    d_setfield(noad, "subtype", 0)
    d_setfield(noad, "nucleus", sub)

    -- 6. Devolvemos a userdata para interactuar con las properties de luamml y node.write
    local sub_user = d_tonode(sub)
    local noad_user = d_tonode(noad)

    local mml_mn = {
        [0]         = 'mn',
        entero,
        [':nodes']  = glyph_nodes,
        [':actual'] = entero,
    }

    local properties = node.get_properties_table()
    local p = properties[sub_user] or {}
    p.mathml_filter = function(_mml, _core)
        return mml_mn, mml_mn
    end
    properties[sub_user] = p

    -- 7. Inyectar el noad con luamml deshabilitado temporalmente.
    --    node.write aquí solo deposita el noad en la lista matemática
    --    actual; el callback de luamml se dispara al CERRAR el grupo
    --    matemático (al final de $ o \]). Por tanto deshabilitar el
    --    flag aquí NO suprime el procesamiento del noad — luamml lo
    --    verá igual cuando procese la lista completa.
    --    Lo que sí suprime es cualquier callback intermedio espurio
    --    que pudiera dispararse durante el node.write mismo.
    node.write(noad_user)

end, {"string", "string"})
end

-- Locales compartidos con la sección FUNCIONES; se asignan dentro del bloque de GEOMETRÍA PLANA
local spintent_geo_primas, spintent_geo_normalize_primes, spintent_geo_build_body_nombre, spintent_geo_build_visual_nombre
local spintent_fun_prima_ordinal

-- GEOMETRÍA PLANA

do
local spintent_geo_cont_sub = C((1 - P"}")^1)
spintent_geo_primas   = C(P"'"^1)

local spintent_geo_punto = Ct(
    C(R"AZ") *
    (
        P"_{" * spintent_geo_cont_sub * P"}" * Cc"sub"
        + spintent_geo_primas             * Cc"prima"
        + Cc""                            * Cc""
    )
)

-- No usa spintent_opt_spaces: su "/ ''" (captura de sustitución),
-- usada dentro de un Ct externo, no se descarta — se inserta como
-- elemento string "" suelto en la tabla, duplicando el conteo real
-- de puntos.
local spintent_geo_ws     = S" \t\r\n"
local spintent_geo_ws_opt = spintent_geo_ws^0
local spintent_geo_sep    = spintent_geo_ws_opt * P"," * spintent_geo_ws_opt

local spintent_geo_grammar =
    Ct( spintent_geo_punto * (spintent_geo_sep * spintent_geo_punto)^0 * P(-1) )

-- Sin anclaje final: se re-chequea la cardinalidad exacta después
-- (\spPoly, \spAfig, \spPfig).
local spintent_geo_poly_grammar =
    Ct( spintent_geo_punto * (spintent_geo_sep * spintent_geo_punto)^0 )

-- Puntos concatenados sin separador (p.ej. "AB", "ABC", "A_{1}B_{2}").
-- Misma forma de tabla de salida que spintent_geo_grammar/poly_grammar,
-- así que spintent_geo_build_intent/build_visual la consumen sin
-- cambios. Usada como alternativa a la lista separada por comas en
-- \sprecta, \sprayo, \spside, \spmside, \sparc, \spmarc, \spPoly,
-- \spAfig, \spPfig.
local spintent_geo_puntos_concat = Ct( spintent_geo_punto^1 ) * P(-1)

-- Gramática para nombre propio de recta (mayúsculas Y minúsculas).
-- IMPORTANTE: se prueba SIEMPRE antes que spintent_geo_puntos_concat
-- en luafun_geo_parse_and_set, para que una sola letra sin coma
-- ("A") siga interpretándose como nombre de recta en \sprecta (no
-- como lista de 1 punto).
local spintent_geo_nombre_recta = Ct(
    C(R"AZ" + R"az") *
    (
        P"_{" * spintent_geo_cont_sub * P"}" * Cc"sub"
        + spintent_geo_primas             * Cc"prima"
        + Cc""                            * Cc""
    )
) * P(-1)

local spintent_geo_num_a_texto = {
    ["0"] = "cero",  ["1"] = "uno",   ["2"] = "dos",
    ["3"] = "tres",  ["4"] = "cuatro",["5"] = "cinco",
    ["6"] = "seis",  ["7"] = "siete", ["8"] = "ocho",
    ["9"] = "nueve",
}

local spintent_geo_prima_prefijo = {
    "prima", "doble-prima", "triple-prima", "cuádruple-prima"
}

-- En las funciones las primas son derivadas: "f segunda", como en el
-- CMU y en MathCAT; los puntos siguen con "A doble prima".
spintent_fun_prima_ordinal = {
    "prima", "segunda", "tercera", "cuarta"
}

-- Normaliza Unicode (′″‴) y comandos (^{\prime}, ^{\dprime}, ...) a
-- comillas rectas, único formato que spintent_geo_primas reconoce.
function spintent_geo_normalize_primes(str)
    str = s_gsub(str, "‴", "'''")
    str = s_gsub(str, "″", "''")
    str = s_gsub(str, "′", "'")

    -- Los espacios que TeX deja tras un comando (\prime }) no cuentan.
    str = s_gsub(str, "%^%{([^%}]*)%}", function(inner)
        local compact = (s_gsub(inner, "%s+", ""))
        if compact == "\\prime" then return "'" end
        if compact == "\\prime\\prime" then return "''" end
        if compact == "\\prime\\prime\\prime" then return "'''" end
        if compact == "\\dprime" then return "''" end
        if compact == "\\trprime" then return "'''" end
        return "^{" .. inner .. "}"
    end)

    return str
end

-- cmd == "" (silent en modo school) envuelve el resultado en
-- guiones bajos ("_...-") para que MathCAT lo trate como literal por
-- default-text y no aplique sus reglas de mayúsculas a un <mi> suelto.
local function spintent_geo_build_intent(cmd, puntos, primas)
    local partes = {}
    if cmd ~= "" then
        partes[#partes + 1] = cmd
    end
    for _, pt in ipairs(puntos) do
        local letra, mod, tipo = pt[1], pt[2], pt[3]
        partes[#partes + 1] = letra
        if tipo == "sub" then
            partes[#partes + 1] = "sub"
            partes[#partes + 1] = spintent_geo_num_a_texto[mod] or mod
        elseif tipo == "prima" then
            local n = #mod
            partes[#partes + 1] = (primas or spintent_geo_prima_prefijo)[n] or (n .. "-prima")
        end
    end
    local resultado = t_concat(partes, "-")
    if cmd == "" then
        resultado = "_" .. resultado .. "-"
    end
    return resultado
end

-- Constructores "puros": solo el cuerpo (puntos convertidos a texto),
-- sin concepto ni envoltorio "_...-" — usados por las funciones que ya
-- no reciben "cmd"/"read_arg" desde expl3 (se antepone/envuelve del
-- lado expl3, después de la llamada).
local function spintent_geo_build_body(puntos, primas)
    return spintent_geo_build_intent("", puntos, primas):match("^_(.-)-$")
end

function spintent_geo_build_body_nombre(nombre, primas)
    return spintent_geo_build_body({ nombre }, primas)
end

-- Un solo punto {letra, contenido, tipo}: usada tanto para el texto
-- visual (TeX) como para reconstruir el crudo sin combinar de
-- "points_clist" -- el mismo formato sirve para las dos cosas, ya que
-- para "prima" el contenido ya trae las comillas ("'", "''", ...)
-- listas para pegar, sin necesidad de reconstruirlas caracter por
-- caracter.
function spintent_geo_build_visual_nombre(nombre)
    local letra, mod, tipo = nombre[1], nombre[2], nombre[3]
    if tipo == "sub" then
        return letra .. "_{" .. mod .. "}"
    elseif tipo == "prima" then
        return letra .. mod
    else
        return letra
    end
end

local function spintent_geo_build_visual(puntos)
    local partes = {}
    for _, pt in ipairs(puntos) do
        partes[#partes + 1] = spintent_geo_build_visual_nombre(pt)
    end
    return t_concat(partes)
end

-- Arma "l__spintent_geo_luaset_points_clist" (la lista de puntos SIN
-- combinar, separada por comas) a partir de una tabla 'puntos', para
-- que expl3 pueda referenciar cada uno por separado (__spintent_mathmlarg_point:nnn).
local function spintent_geo_set_points_clist(puntos)
    local raw_parts = {}
    for i, punto in ipairs(puntos) do
        raw_parts[i] = spintent_geo_build_visual_nombre(punto)
    end
    spintent_set_macro("geo_luaset_points_clist", t_concat(raw_parts, ","))
end

-- Punto: \spPoint
local spintent_geo_single_point_grammar = spintent_geo_punto * P(-1)

register_tex_cmd("luafun_geo_point_parse_and_set",
    function(csv)
    csv = spintent_trim(csv)
    csv = spintent_geo_normalize_primes(csv)

    local punto = spintent_geo_single_point_grammar:match(csv)
    if not punto then
        spintent_set_macro("geo_luaset_error_str",  "true")
        spintent_set_macro("geo_luaset_intent_str", "")
        spintent_set_macro("geo_luaset_print_tl",   "")
        spintent_set_macro("geo_luaset_letra_str",  "")
        spintent_set_macro("geo_luaset_sub_str",    "")
        spintent_set_macro("geo_luaset_tipo_str",   "")
        return
    end

    spintent_set_macro("geo_luaset_error_str", "false")
    spintent_set_macro("geo_luaset_intent_str",
                    spintent_geo_build_body_nombre(punto))
    spintent_set_macro("geo_luaset_print_tl",
                    spintent_geo_build_visual_nombre(punto))

    -- letra/sub/tipo por separado: así \__spintent_mathmlarg_point:nnn puede
    -- silenciar el subíndice VISUAL aparte de la base; pegado en una sola
    -- cadena quedaría sin proteger y la cola compartida podría
    -- asignárselo a otro comando (\spPoint{A_{1}}\spPoint{B}).
    spintent_set_macro("geo_luaset_letra_str", punto[1])
    spintent_set_macro("geo_luaset_sub_str",   punto[2] or "")
    spintent_set_macro("geo_luaset_tipo_str",  punto[3] or "")
end, { "string" })

-- Recta, rayo, segmento y arco
-- Orden de intentos en la rama sin coma: nombre de recta primero
-- (preserva la semántica de \sprecta con una sola letra), luego
-- puntos concatenados sin separador, luego error.
local function spintent_geo_set_error_recta()
    spintent_set_macro("geo_luaset_error_str",    "true")
    spintent_set_macro("geo_luaset_intent_str",   "")
    spintent_set_macro("geo_luaset_print_tl",     "")
    spintent_set_macro("geo_luaset_is_name_str",  "false")
    spintent_set_macro("geo_luaset_points_clist", "")
    spintent_set_macro("geo_luaset_letra_str",    "")
    spintent_set_macro("geo_luaset_sub_str",      "")
    spintent_set_macro("geo_luaset_tipo_str",     "")
end

register_tex_cmd("luafun_geo_parse_and_set", function(csv)
    csv = spintent_trim(csv)
    csv = spintent_geo_normalize_primes(csv)

    local tiene_coma = s_match(csv, ",")

    if tiene_coma then
        local puntos = spintent_geo_grammar:match(csv)
        if not puntos or #puntos == 0 then
            spintent_geo_set_error_recta()
            return
        end
        spintent_set_macro("geo_luaset_error_str",    "false")
        spintent_set_macro("geo_luaset_is_name_str",  "false")
        spintent_set_macro("geo_luaset_intent_str",
                        spintent_geo_build_body(puntos))
        spintent_set_macro("geo_luaset_print_tl",
                        spintent_geo_build_visual(puntos))
        spintent_geo_set_points_clist(puntos)
        return
    end

    local nombre = spintent_geo_nombre_recta:match(csv)
    if nombre then
        spintent_set_macro("geo_luaset_error_str",    "false")
        spintent_set_macro("geo_luaset_is_name_str",  "true")
        spintent_set_macro("geo_luaset_intent_str",
                        spintent_geo_build_body_nombre(nombre))
        spintent_set_macro("geo_luaset_print_tl",
                        spintent_geo_build_visual_nombre(nombre))
        spintent_set_macro("geo_luaset_points_clist", "") -- nombre = 1 solo punto, no aplica
        -- letra/sub/tipo por separado -- mismo motivo que en
        -- luafun_geo_point_parse_and_set: permite silenciar el
        -- subíndice VISUAL aparte de la base.
        spintent_set_macro("geo_luaset_letra_str", nombre[1])
        spintent_set_macro("geo_luaset_sub_str",   nombre[2] or "")
        spintent_set_macro("geo_luaset_tipo_str",  nombre[3] or "")
        return
    end

    local puntos = spintent_geo_puntos_concat:match(csv)
    if puntos and #puntos > 0 then
        spintent_set_macro("geo_luaset_error_str",    "false")
        spintent_set_macro("geo_luaset_is_name_str",  "false")
        spintent_set_macro("geo_luaset_intent_str",
                        spintent_geo_build_body(puntos))
        spintent_set_macro("geo_luaset_print_tl",
                        spintent_geo_build_visual(puntos))
        spintent_geo_set_points_clist(puntos)
        return
    end

    spintent_geo_set_error_recta()
end, { "string" })

-- Ángulo: \spangle, \spmangle
local spintent_geo_angulo_un_punto = spintent_geo_punto * P(-1)

local function spintent_geo_build_body_angulo(csv)
    local tiene_coma = s_match(csv, ",")

    if tiene_coma then
        local puntos = spintent_geo_grammar:match(csv)
        if not puntos or #puntos == 0 then
            return nil, nil, nil
        end
        local cuerpo = spintent_geo_build_body(puntos)
        local visual = spintent_geo_build_visual(puntos)
        spintent_geo_set_points_clist(puntos)
        return cuerpo, visual, "tres-puntos"
    end

    local un_punto = spintent_geo_angulo_un_punto:match(csv)
    if un_punto then
        local base = spintent_geo_build_body_nombre(un_punto)
        local cuerpo = "en-" .. base
        local visual = spintent_geo_build_visual_nombre(un_punto)
        spintent_geo_set_points_clist({ un_punto })
        return cuerpo, visual, "un-punto"
    end

    -- Concatenado sin coma ("AOB"): reutiliza la misma
    -- gramática ya compartida con el resto de la familia geo.
    local puntos_concat = spintent_geo_puntos_concat:match(csv)
    if puntos_concat and #puntos_concat >= 2 then
        local cuerpo = spintent_geo_build_body(puntos_concat)
        local visual = spintent_geo_build_visual(puntos_concat)
        spintent_geo_set_points_clist(puntos_concat)
        return cuerpo, visual, "tres-puntos"
    end

    -- Si llegó hasta aquí con un "_" en el texto, es un intento
    -- fallido de notación de punto (p.ej. "A_1" sin llaves) — Lua no
    -- sabe leer nada con "_" salvo el patrón letra+"_{...}" ya
    -- descartado arriba. Se rechaza en vez de aceptarlo como nombre.
    if s_match(csv, "_") then
        return nil, nil, nil
    end

    local nombre = spintent_trim(csv)
    if nombre == "" then return nil, nil, nil end
    local es_numero = s_match(nombre, "^%d+$") ~= nil
    local cuerpo = es_numero and nombre or spintent_sanitize_for_screen_reader(nombre)
    spintent_set_macro("geo_luaset_points_clist", "")
    spintent_set_bool("geo_luaset_nombre_es_num_str", es_numero)
    return cuerpo, nombre, "nombre"
end

register_tex_cmd("luafun_geo_angulo_parse_and_set",
    function(csv)
    csv = spintent_trim(csv)
    csv = spintent_geo_normalize_primes(csv)

    local cuerpo, visual, caso = spintent_geo_build_body_angulo(csv)
    if not visual then
        spintent_set_macro("geo_luaset_error_str",       "true")
        spintent_set_macro("geo_luaset_intent_str",      "")
        spintent_set_macro("geo_luaset_print_tl",        "")
        spintent_set_macro("geo_luaset_angulo_case_str", "")
        spintent_set_macro("geo_luaset_points_clist",    "")
        return
    end

    spintent_set_macro("geo_luaset_error_str", "false")
    spintent_set_macro("geo_luaset_angulo_case_str", caso)
    spintent_set_macro("geo_luaset_intent_str", cuerpo)
    spintent_set_macro("geo_luaset_print_tl", visual)
end, { "string" })

-- Polígono: \spPoly, \spAfig, \spPfig
local spintent_geo_poly_npts = {
    [3] = { cmd = "triángulo",  sym = "triangle" },
    [4] = { cmd = "cuadrado",   sym = "square"   },
    [5] = { cmd = "pentágono",  sym = ""         },
    [6] = { cmd = "hexágono",   sym = ""         },
    [7] = { cmd = "heptágono",  sym = ""         },
    [8] = { cmd = "octágono",   sym = ""         },
}

-- Parsea el argumento de \spPoly: lista de vértices separados por
-- coma, o concatenados sin separador (mínimo 3). Establece:
--   l__spintent_geo_luaset_error_str    -- "true"/"false"
--   l__spintent_geo_luaset_poly_sym_str -- "triangle"/"square"/"" (según cantidad de vértices)
--   l__spintent_geo_luaset_concept_str  -- nombre del polígono ("triángulo", "cuadrado", ...)
--   l__spintent_geo_luaset_print_tl     -- vértices concatenados, visual TeX ("ABC")
--   l__spintent_geo_luaset_points_clist   -- vértices sin combinar, separados por coma ("A,B,C")
register_tex_cmd("luafun_geo_poly_parse_and_set",
    function(csv)
    csv = spintent_trim(csv)
    csv = spintent_geo_normalize_primes(csv)

    local tiene_coma = s_match(csv, ",")
    local puntos
    if tiene_coma then
        puntos = spintent_geo_poly_grammar:match(csv)
    else
        puntos = spintent_geo_puntos_concat:match(csv)
    end

    if not puntos or #puntos < 3 then
        spintent_set_macro("geo_luaset_error_str", "true")
        spintent_set_macro("geo_luaset_print_tl", "")
        spintent_set_macro("geo_luaset_poly_sym_str", "")
        spintent_set_macro("geo_luaset_points_clist","")
        return
    end

    local info     = spintent_geo_poly_npts[#puntos]
    local cmd_base = info and info.cmd or "polígono"
    local sym      = info and info.sym or ""

    spintent_set_macro("geo_luaset_error_str",      "false")
    spintent_set_macro("geo_luaset_poly_sym_str",   sym)
    spintent_set_macro("geo_luaset_concept_str",    cmd_base)
    spintent_set_macro("geo_luaset_print_tl", spintent_geo_build_visual(puntos))
    spintent_geo_set_points_clist(puntos)
end, { "string" })

-- Tabla de letras válidas para el argumento único de \spAfig/\spPfig
-- (p.ej. "F_{1}", "P", "B_{2}"). Cada letra lleva su palabra y el
-- conector gramatical correcto: sustantivos usan "de-la"/"del" según
-- género; adjetivos usan conector vacío (van pegados directamente
-- tras "área"/"perímetro").
local spintent_geo_fig_letras = {
    F = { palabra = "figura",   conector = "de-la"  },
    P = { palabra = "polígono", conector = "del"    },
    B = { palabra = "basal",    conector = ""       },
    L = { palabra = "lateral",  conector = ""       },
    T = { palabra = "total",    conector = ""       },
}

-- Letra de la tabla, con subíndice opcional (dígitos u otra letra).
local spintent_geo_fig_letra_sola = Ct(
    C(S"FPBLT") *
    (
        P"_{" * spintent_geo_cont_sub * P"}" * Cc"sub"
        + Cc"" * Cc""
    )
) * P(-1)

-- Dígito(s) sueltos, o una sola letra suelta (sin prefijo de tabla) —
-- se convierten directamente en el subíndice de \mathcal{A} (o del
-- símbolo, si print-sym!=none).
local spintent_geo_fig_sub_simple = (C(R"09"^1) + C(R"az")) * P(-1)

-- Devuelve: ok, visual, palabra, conector, sub_spoken.
local function spintent_geo_fig_parse_arg(csv)
    local con_letra = spintent_geo_fig_letra_sola:match(csv)
    if con_letra then
        local letra, sub, tipo = con_letra[1], con_letra[2], con_letra[3]
        local info = spintent_geo_fig_letras[letra]
        if tipo == "sub" then
            local visual = letra .. "_{" .. sub .. "}"
            local sub_spoken = spintent_geo_num_a_texto[sub] or sub
            return true, visual, info.palabra, info.conector, sub_spoken
        else
            return true, letra, info.palabra, info.conector, ""
        end
    end

    local solo = spintent_geo_fig_sub_simple:match(csv)
    if solo then
        local sub_spoken = spintent_geo_num_a_texto[solo] or solo
        return true, solo, "", "", sub_spoken
    end

    return false
end

-- Arma y establece las variables de salida para el caso de vértices
-- reales (lista de al menos 3 puntos), sin importar si vinieron
-- separados por comas o concatenados sin separador. Siempre usa el
-- nombre inferido por cardinalidad; expl3 arma el intent completo por
-- su cuenta (via __spintent_mathmlarg_point:nnn, punto por punto).
local function spintent_geo_fig_set_vertices(op, puntos)
    local info    = spintent_geo_poly_npts[#puntos]
    local cmd_fig = info and info.cmd or "polígono"
    local sym     = (info and info.sym) or ""
    local concepto = op .. "-del-" .. cmd_fig

    spintent_set_macro("geo_luaset_error_str",         "false")
    spintent_set_macro("geo_luaset_poly_sym_str",      sym)
    spintent_set_macro("geo_luaset_concept_str",       concepto)
    spintent_set_macro("geo_luaset_print_tl", spintent_geo_build_visual(puntos))
    spintent_set_macro("geo_luaset_letra_word_str",    "")
    spintent_set_macro("geo_luaset_letra_conector_str","")
    spintent_set_macro("geo_luaset_sub_spoken_str",    "")
    spintent_geo_set_points_clist(puntos)
end

-- Reset compartido por los tres casos que no traen vértices reales
-- (argumento vacío, error, y letra sola de la tabla F/P/B/L/T): ningún
-- campo de vértices aplica, solo cambian error/concept/print/letra.
local function spintent_geo_fig_reset(error_val, concept_val, print_val, palabra, conector, sub_spoken)
    spintent_set_macro("geo_luaset_error_str",          error_val)
    spintent_set_macro("geo_luaset_poly_sym_str",       "")
    spintent_set_macro("geo_luaset_concept_str",        concept_val)
    spintent_set_macro("geo_luaset_print_tl",           print_val)
    spintent_set_macro("geo_luaset_letra_word_str",     palabra)
    spintent_set_macro("geo_luaset_letra_conector_str", conector)
    spintent_set_macro("geo_luaset_sub_spoken_str",     sub_spoken)
    spintent_set_macro("geo_luaset_points_clist",       "")
end

-- l__spintent_geo_luaset_concept_str lleva solo el nombre del
-- concepto ("área-del-triángulo", sin vértices) — a diferencia del
-- resto de la familia, aquí solo se conoce tras el parseo (por la
-- cardinalidad), no antes.
--
-- Orden de intentos sin coma: gramática de argumento único (número/
-- letra/tabla) primero; si falla, puntos concatenados como lista de
-- vértices (mínimo 3); si también falla, error.
local function spintent_geo_fig_parse_and_set(op, csv)
    csv = spintent_trim(csv)
    csv = spintent_geo_normalize_primes(csv)

    if csv == "" then
        spintent_geo_fig_reset("false", op, "", "", "", "")
        return
    end

    local tiene_coma = s_match(csv, ",")

    if tiene_coma then
        local puntos = spintent_geo_poly_grammar:match(csv)
        if not puntos or #puntos < 3 then
            spintent_geo_fig_reset("true", "", "", "", "", "")
            return
        end
        spintent_geo_fig_set_vertices(op, puntos)
        return
    end

    local ok, visual, palabra, conector, sub_spoken = spintent_geo_fig_parse_arg(csv)
    if ok then
        spintent_geo_fig_reset("false", op, visual, palabra, conector, sub_spoken)
        return
    end

    local puntos = spintent_geo_puntos_concat:match(csv)
    if puntos and #puntos >= 3 then
        spintent_geo_fig_set_vertices(op, puntos)
        return
    end

    spintent_geo_fig_reset("true", "", "", "", "", "")
end

register_tex_cmd("luafun_geo_afig_parse_and_set",
    function(csv)
    spintent_geo_fig_parse_and_set("área", csv)
end, { "string" })

register_tex_cmd("luafun_geo_pfig_parse_and_set",
    function(csv)
    spintent_geo_fig_parse_and_set("perímetro", csv)
end, { "string" })

-- Círculo y circunferencia: \spcirc
--
-- El radio se clasifica por forma (nunca por llave): número (entero o
-- decimal, con coma o punto), medida (número+unidad, delegada a
-- spnum/spunit desde expl3), letra suelta, o segmento de dos letras
-- (side/mside según radio-sty, decidido en expl3). Lua solo clasifica
-- y extrae; no arma intent de medida (eso es trabajo ya existente de
-- \spnum/\spunit en expl3).
local spintent_geo_single_point = spintent_geo_punto * P(-1)

-- "number": entero o decimal. "2.5 cm" no coincide (tiene unidad) y
-- sigue siendo "measure".
local spintent_geo_radio_number  = C(R"09"^1 * (S".," * R"09"^1)^-1) * P(-1)
local spintent_geo_radio_label   = C(R"az" + R"AZ") * P(-1)
local spintent_geo_radio_segment = Ct( spintent_geo_punto * spintent_geo_punto ) * P(-1)

-- "measure": empieza con dígitos y tiene algo más después (unidad),
-- ya sea con espacio o pegado. No se valida la unidad aquí — eso
-- queda para spunit en expl3.
local spintent_geo_radio_measure = C(R"09"^1) * S" "^0 * (1 - P(-1))^1 * P(-1)

register_tex_cmd("luafun_geo_circ_parse_and_set",
    function(csv)
    csv = spintent_trim(csv)
    csv = spintent_geo_normalize_primes(csv)

    local coma_pos = s_match(csv, "()%,")
    local centro_str = coma_pos and csv:sub(1, coma_pos - 1) or csv
    local radio_str  = coma_pos and spintent_trim(csv:sub(coma_pos + 1)) or ""

    local centro = spintent_geo_single_point:match(spintent_trim(centro_str))
    if not centro then
        spintent_set_macro("geo_luaset_error_str",      "true")
        spintent_set_macro("geo_luaset_print_tl",       "")
        spintent_set_macro("geo_luaset_circ_radio_type_str", "")
        spintent_set_macro("geo_luaset_circ_radio_raw_str",  "")
        spintent_set_macro("geo_luaset_points_clist",   "")
        return
    end

    spintent_set_macro("geo_luaset_error_str", "false")
    spintent_set_macro("geo_luaset_print_tl",
                    spintent_geo_build_visual_nombre(centro))
    spintent_geo_set_points_clist({ centro })

    if radio_str == "" then
        spintent_set_macro("geo_luaset_circ_radio_type_str", "")
        spintent_set_macro("geo_luaset_circ_radio_raw_str",  "")
        return
    end

    local seg_puntos = spintent_geo_radio_segment:match(radio_str)
    if seg_puntos then
        spintent_set_macro("geo_luaset_circ_radio_type_str", "segment")
        spintent_set_macro("geo_luaset_circ_radio_raw_str",
                        spintent_geo_build_visual(seg_puntos))
        return
    end

    local numero = spintent_geo_radio_number:match(radio_str)
    if numero then
        spintent_set_macro("geo_luaset_circ_radio_type_str", "number")
        spintent_set_macro("geo_luaset_circ_radio_raw_str",  numero)
        return
    end

    local etiqueta = spintent_geo_radio_label:match(radio_str)
    if etiqueta then
        spintent_set_macro("geo_luaset_circ_radio_type_str", "label")
        spintent_set_macro("geo_luaset_circ_radio_raw_str",  etiqueta)
        return
    end

    if spintent_geo_radio_measure:match(radio_str) then
        spintent_set_macro("geo_luaset_circ_radio_type_str", "measure")
        spintent_set_macro("geo_luaset_circ_radio_raw_str",  radio_str)
        return
    end

    spintent_set_macro("geo_luaset_error_str",           "true")
    spintent_set_macro("geo_luaset_circ_radio_type_str", "")
    spintent_set_macro("geo_luaset_circ_radio_raw_str",  "")
end, { "string" })

-- Coordenadas

-- \spcoord (modo school): separa "#1,#2" o "#1;#2", clasifica cada
-- mitad (numero/crudo), y distingue frac/dfrac/ninguno para el
-- tamano del parentesis -- \mathstyle se lee directo en expl3,
-- no hace falta reportarlo desde aca.
--
-- Reutiliza spintent_number_pattern (la gramatica LPeg de
-- luafun_clean_split_and_set) solo como clasificador -- sin llamar a
-- esa funcion completa ni disparar sus propios token_set_macro de
-- unidades/millones/exponente, que no aplican aca.

-- Altura "alta" de un valor: busca \dfrac, \frac o \spmQ en CUALQUIER
-- posicion (como \spinterval), pero ignora lo que quede dentro de un
-- subindice o superindice (x_{\frac{1}{2}} no agranda el parentesis).
-- Devuelve "dfrac", "frac" o "none".
local function spintent_spcoord_tall(value)
    local v = value
    v = v:gsub("[_^]%s*%b{}", "")
    v = v:gsub("[_^]%s*\\%a+", "")
    v = v:gsub("[_^]%s*[^%s{\\]", "")
    if s_match(v, "\\dfrac%f[%A]") then return "dfrac" end
    if s_match(v, "\\spmQ%s*%[[^%]]*use%-dfrac%s*=%s*true") then return "dfrac" end
    if s_match(v, "\\frac%f[%A]") or s_match(v, "\\spmQ%f[%A]") then return "frac" end
    return "none"
end

local function spintent_spcoord_classify_base(part)
    local sign, rest = "", part
    local first = s_sub(part, 1, 1)
    if first == "+" or first == "-" then
        sign = first
        rest = spintent_trim(s_sub(part, 2))
    end

    local tall = spintent_spcoord_tall(rest)
    if tall ~= "none" then
        return sign, "raw", rest, tall
    end

    local num_result = spintent_number_pattern:match(rest)
    if num_result
        and (num_result.extra or "") == ""
        and ((num_result.integer or "") ~= "" or (num_result.fraction or "") ~= "") then
        return sign, "number", rest, "none"
    end

    return sign, "raw", rest, "none"
end

-- Un valor "raw" que es un solo nodo con subíndice, potencia o raíz
-- (x_{1}, a^{2}, \sqrt{2}) pierde el arg de \MathMLarg en luamml: se
-- avisa con una quinta salida para que TeX le agregue un segundo hijo.
local function spintent_spcoord_classify(part)
    local sign, type_, value, has_frac = spintent_spcoord_classify_base(part)
    local comp = "false"
    if type_ == "raw"
        and not s_match(value, "^\\d?frac%f[%A]")
        and (s_match(value, "[_^]") or s_match(value, "\\sqrt")) then
        comp = "true"
    end
    return sign, type_, value, has_frac, comp
end

-- profundidad final de llaves y posiciones de ";" y "," a profundidad 0
local function spintent_interval_scan(inner)
    local depth, semis, commas = 0, {}, {}
    local i, n = 1, #inner
    while i <= n do
        local c = s_sub(inner, i, i)
        if c == "\\" then
            i = i + 2
        else
            if c == "{" then
                depth = depth + 1
            elseif c == "}" then
                depth = depth - 1
            elseif depth == 0 then
                if c == ";" then
                    semis[#semis + 1] = i
                elseif c == "," then
                    commas[#commas + 1] = i
                end
            end
            i = i + 1
        end
    end
    return depth, semis, commas
end

local function spintent_spcoord_set_error()
    spintent_set_macro("spcoord_luaset_error_str", "true")
    spintent_set_macro("spcoord_luaset_sep_str",   "")
    spintent_set_macro("spcoord_luaset_x_sign_str",     "")
    spintent_set_macro("spcoord_luaset_x_type_str",     "")
    spintent_set_macro("spcoord_luaset_x_value_str",    "")
    spintent_set_macro("spcoord_luaset_x_has_frac_str", "")
    spintent_set_macro("spcoord_luaset_x_composite_str", "")
    spintent_set_macro("spcoord_luaset_y_sign_str",     "")
    spintent_set_macro("spcoord_luaset_y_type_str",     "")
    spintent_set_macro("spcoord_luaset_y_value_str",    "")
    spintent_set_macro("spcoord_luaset_y_has_frac_str", "")
    spintent_set_macro("spcoord_luaset_y_composite_str", "")
end

register_tex_cmd("luafun_spcoord_parse_and_set", function(raw_content)
    raw_content = spintent_trim(raw_content)

    -- el separador es un ";" o, si no hay, una unica "," a profundidad
    -- de llaves 0 (a_{1,2}, b es valido); con ";" las comas son decimales
    local depth, semis, commas = spintent_interval_scan(raw_content)
    local pos, sep_char
    if depth ~= 0 then
        spintent_spcoord_set_error()
        return
    elseif #semis > 0 then
        if #semis > 1 then
            spintent_spcoord_set_error()
            return
        end
        pos, sep_char = semis[1], ";"
    elseif #commas == 1 then
        pos, sep_char = commas[1], ","
    else
        spintent_spcoord_set_error()
        return
    end

    local x_raw = spintent_trim(s_sub(raw_content, 1, pos - 1))
    local y_raw = spintent_trim(s_sub(raw_content, pos + 1))

    if x_raw == "" or y_raw == "" then
        spintent_spcoord_set_error()
        return
    end

    local x_sign, x_type, x_value, x_has_frac, x_comp = spintent_spcoord_classify(x_raw)
    local y_sign, y_type, y_value, y_has_frac, y_comp = spintent_spcoord_classify(y_raw)

    spintent_set_macro("spcoord_luaset_error_str", "false")
    spintent_set_macro("spcoord_luaset_sep_str",   sep_char)

    spintent_set_macro("spcoord_luaset_x_sign_str",     x_sign)
    spintent_set_macro("spcoord_luaset_x_type_str",     x_type)
    spintent_set_macro("spcoord_luaset_x_value_str",    x_value)
    spintent_set_macro("spcoord_luaset_x_has_frac_str", x_has_frac)
    spintent_set_macro("spcoord_luaset_x_composite_str", x_comp)

    spintent_set_macro("spcoord_luaset_y_sign_str",     y_sign)
    spintent_set_macro("spcoord_luaset_y_type_str",     y_type)
    spintent_set_macro("spcoord_luaset_y_value_str",    y_value)
    spintent_set_macro("spcoord_luaset_y_has_frac_str", y_has_frac)
    spintent_set_macro("spcoord_luaset_y_composite_str", y_comp)
end, { "string" })

-- Distribuciones de probabilidad

-- \spdist: la familia llega por la llave dist, la variable por var y el
-- argumento son los parámetros. La tabla es cerrada: cada familia dice las
-- formas de impresión que acepta, su número de parámetros y las palabras de
-- su lectura. Con df = true los parámetros son grados de libertad y se leen
-- con "grados de libertad", en las dos formas.
local spintent_dist_families = {
    N   = { forms = { paren = true }, n = 2, word = "normal",         head = "con-media" },
    B   = { forms = { paren = true }, n = 2, word = "binomial",       head = "con-parámetros", mid = "y-" },
    Be  = { forms = { paren = true }, n = 1, word = "bernoulli",      head = "con-parámetro" },
    P   = { forms = { paren = true }, n = 1, word = "poisson",        head = "con-parámetro" },
    U   = { forms = { paren = true, brack = true, set = true }, n = 2, word = "uniforme", head = "entre",
            mid = "y-", set = "uniforme-discreta-en-el-conjunto" },
    Exp = { forms = { paren = true }, n = 1, word = "exponencial",    head = "con-parámetro" },
    Ge  = { forms = { paren = true }, n = 1, word = "geométrica",     head = "con-parámetro" },
    H   = { forms = { paren = true }, n = 3, word = "hipergeométrica", head = "con-parámetros", mid = "y-" },
    t   = { forms = { paren = true, sub = true }, n = 1, df = true, word = "t-de-student", head = "con" },
    chi = { forms = { paren = true, sub = true }, n = 1, df = true, word = "chi-cuadrado", head = "con" },
    F   = { forms = { paren = true, sub = true }, n = 2, df = true, word = "f-de-snedecor", head = "con", mid = "y-" },
    Gam = { forms = { paren = true }, n = 2, word = "gamma",          head = "con-parámetros", mid = "y-" },
    Beta = { forms = { paren = true }, n = 2, word = "beta",          head = "con-parámetros", mid = "y-" },
}

-- valor de la llave dist: familia y nombre que se imprime
local spintent_dist_values = {
    N = { "N", "N" }, B = { "B", "B" }, Bi = { "B", "\\mathrm{Bi}" },
    Bin = { "B", "\\mathrm{Bin}" }, Be = { "Be", "\\mathrm{Be}" },
    Ber = { "Be", "\\mathrm{Ber}" }, P = { "P", "P" },
    Po = { "P", "\\mathrm{Po}" }, U = { "U", "U" },
    Exp = { "Exp", "\\mathrm{Exp}" }, Ge = { "Ge", "\\mathrm{Ge}" },
    G = { "Ge", "G" }, Geo = { "Ge", "\\mathrm{Geo}" }, H = { "H", "H" },
    Gamma = { "Gam", "\\Gamma" }, Beta = { "Beta", "\\mathrm{Beta}" },
    t = { "t", "t" }, chi = { "chi", "\\chi^2" }, F = { "F", "F" },
}

local spintent_dist_digits = {
    ["0"] = "cero", ["1"] = "uno", ["2"] = "dos", ["3"] = "tres",
    ["4"] = "cuatro", ["5"] = "cinco", ["6"] = "seis", ["7"] = "siete",
    ["8"] = "ocho", ["9"] = "nueve",
}

local spintent_dist_fields = {
    "kind", "family", "df", "name", "head", "mid", "sep", "std", "nparam",
    "plural", "lhs", "lhs_composite", "lhs_school", "first",
    "first_composite", "first_school", "second", "second_composite",
    "second_school", "third", "third_composite", "third_school",
}

local function spintent_dist_error(code)
    spintent_set_macro("spdist_luaset_error_str", code)
    for _, k in ipairs(spintent_dist_fields) do
        spintent_set_macro("spdist_luaset_" .. k .. "_str", "")
    end
end

local spintent_dist_structured = {
    sqrt = true, frac = true, dfrac = true, tfrac = true, binom = true,
    bar = true, hat = true, tilde = true, vec = true, dot = true,
    ddot = true, overline = true, underline = true, widehat = true,
    widetilde = true,
}

local function spintent_dist_composite(v)
    if s_match(v, "[_^]") then
        return "true"
    end
    for name in s_gmatch(v, "\\(%a+)") do
        if spintent_dist_structured[name] then
            return "true"
        end
    end
    return "false"
end

-- intent literal de una letra con "mayúscula" o con subíndice: devuelve
-- el cuerpo del intent, "X" o "X-sub-uno", o "" si no corresponde
local function spintent_dist_school(piece, mode)
    if mode ~= "school" then
        return ""
    end
    local letter, sub = s_match(piece, "^(%a)_{([^{}]+)}$")
    if not letter then
        letter, sub = s_match(piece, "^(%a)_(%w)$")
    end
    if letter then
        return letter .. "-sub-" .. (spintent_dist_digits[sub] or sub)
    end
    if s_match(piece, "^%u$") then
        return piece
    end
    return ""
end

-- posiciones de ";" y "," a profundidad 0 de llaves, paréntesis,
-- corchetes y \{ \}; devuelve primero si quedó equilibrado, y un cierre
-- de más lo desequilibra de inmediato
local function spintent_dist_scan(s)
    local depth, semis, commas = 0, {}, {}
    local i, n = 1, #s
    while i <= n do
        local c = s_sub(s, i, i)
        if c == "\\" then
            local d = s_sub(s, i + 1, i + 1)
            if d == "{" then
                depth = depth + 1
            elseif d == "}" then
                depth = depth - 1
            end
            i = i + 2
        else
            if c == "{" or c == "(" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == ")" or c == "]" then
                depth = depth - 1
            elseif depth == 0 then
                if c == ";" then
                    semis[#semis + 1] = i
                elseif c == "," then
                    commas[#commas + 1] = i
                end
            end
            i = i + 1
        end
        if depth < 0 then
            return false, semis, commas
        end
    end
    return depth == 0, semis, commas
end

local function spintent_dist_split(s, positions)
    local parts, from = {}, 1
    for _, p in ipairs(positions) do
        parts[#parts + 1] = spintent_trim(s_sub(s, from, p - 1))
        from = p + 1
    end
    parts[#parts + 1] = spintent_trim(s_sub(s, from))
    return parts
end

-- familias discretas: con fun = "f" se lee "función de probabilidad"
local spintent_dist_discrete = { B = true, Be = true, P = true, Ge = true, H = true }

-- \spdist con la llave fun: el argumento es el punto, la familia solo
-- decide entre densidad y probabilidad, y print-sty no se usa
local function spintent_dist_fun(var, dist, print_sty, read_sty, mode, raw, fun)
    local key = ""
    if dist ~= "" then
        local value = spintent_dist_values[dist]
        if not value then
            spintent_dist_error("family")
            return
        end
        key = value[1]
    end
    if print_sty ~= "auto" or not (read_sty == "auto"
        or read_sty == "discrete" or read_sty == "density") then
        spintent_dist_error("fun")
        return
    end
    local lhs_ok, _, lhs_commas = spintent_dist_scan(var)
    local raw_ok, semis, commas = spintent_dist_scan(raw)
    if not lhs_ok or #lhs_commas > 0 or raw == "" or not raw_ok
        or #semis > 0 or #commas > 0 then
        spintent_dist_error("funargs")
        return
    end
    local word = "función-de-distribución"
    if fun == "f" then
        if (spintent_dist_discrete[key] or read_sty == "discrete")
            and read_sty ~= "density" then
            word = "función-de-probabilidad"
        else
            word = "función-de-densidad"
        end
    end
    spintent_dist_error("false")
    spintent_set_macro("spdist_luaset_kind_str", "fun")
    spintent_set_macro("spdist_luaset_family_str", key)
    spintent_set_macro("spdist_luaset_df_str", "false")
    spintent_set_macro("spdist_luaset_name_str", fun)
    spintent_set_macro("spdist_luaset_head_str", word)
    spintent_set_macro("spdist_luaset_sep_str", ",")
    spintent_set_macro("spdist_luaset_std_str", "false")
    spintent_set_macro("spdist_luaset_nparam_str", "1")
    spintent_set_macro("spdist_luaset_plural_str", "false")
    spintent_set_macro("spdist_luaset_lhs_str", var)
    spintent_set_macro("spdist_luaset_lhs_composite_str", spintent_dist_composite(var))
    spintent_set_macro("spdist_luaset_lhs_school_str", spintent_dist_school(var, mode))
    spintent_set_macro("spdist_luaset_first_str", raw)
    spintent_set_macro("spdist_luaset_first_composite_str", spintent_dist_composite(raw))
    spintent_set_macro("spdist_luaset_first_school_str", spintent_dist_school(raw, mode))
end

register_tex_cmd("luafun_spdist_parse_and_set",
    function(var, dist, print_sty, read_sty, mode, fun, raw_params)
    var = spintent_trim(var)
    dist = spintent_trim(dist)
    local raw = spintent_trim(raw_params)

    if fun ~= "" then
        spintent_dist_fun(var, dist, print_sty, read_sty, mode, raw, fun)
        return
    end
    if dist == "" then
        spintent_dist_error("nodist")
        return
    end
    local value = spintent_dist_values[dist]
    if not value then
        spintent_dist_error("family")
        return
    end
    local key, name = value[1], value[2]
    local fam = spintent_dist_families[key]

    local kind = print_sty
    if kind == "auto" then
        kind = fam.df and "sub" or "paren"
    end
    if not fam.forms[kind] then
        spintent_dist_error("form")
        return
    end

    local lhs_ok, _, lhs_commas = spintent_dist_scan(var)
    if not lhs_ok then
        spintent_dist_error("args")
        return
    end

    local raw_ok, semis, commas = spintent_dist_scan(raw)
    if raw == "" or not raw_ok then
        spintent_dist_error("args")
        return
    end

    local params, sep
    if kind == "set" then
        params, sep = { raw }, ","
    elseif fam.n == 1 then
        if #semis > 0 or #commas > 0 then
            spintent_dist_error("args")
            return
        end
        params, sep = { raw }, ","
    elseif #semis > 0 then
        if #semis ~= fam.n - 1 then
            spintent_dist_error("args")
            return
        end
        params, sep = spintent_dist_split(raw, semis), ";"
    else
        if #commas ~= fam.n - 1 then
            spintent_dist_error("args")
            return
        end
        params, sep = spintent_dist_split(raw, commas), ","
    end
    for _, p in ipairs(params) do
        if p == "" then
            spintent_dist_error("args")
            return
        end
    end

    local mid = fam.mid or ""
    local std = "false"
    if key == "N" then
        local second = s_gsub(params[2], "%s+", "")
        if read_sty == "std" then
            mid = "y-desviación-estándar"
        elseif s_match(second, "%^{?2}?$") or read_sty == "variance" then
            mid = "y-varianza"
        else
            mid = "y-desviación-estándar"
        end
        if params[1] == "0" and params[2] == "1" then
            std = "true"
        end
    end

    spintent_set_macro("spdist_luaset_error_str", "false")
    spintent_set_macro("spdist_luaset_kind_str", kind)
    spintent_set_macro("spdist_luaset_family_str", key)
    spintent_set_macro("spdist_luaset_df_str", fam.df and "true" or "false")
    spintent_set_macro("spdist_luaset_name_str", name)
    spintent_set_macro("spdist_luaset_head_str",
        kind == "set" and fam.set or (fam.word .. "-" .. fam.head))
    spintent_set_macro("spdist_luaset_mid_str", mid)
    spintent_set_macro("spdist_luaset_sep_str", sep)
    spintent_set_macro("spdist_luaset_std_str", std)
    spintent_set_macro("spdist_luaset_nparam_str", tostring(#params))
    spintent_set_macro("spdist_luaset_plural_str",
        #lhs_commas > 0 and "true" or "false")
    spintent_set_macro("spdist_luaset_lhs_str", var)
    spintent_set_macro("spdist_luaset_lhs_composite_str", spintent_dist_composite(var))
    spintent_set_macro("spdist_luaset_lhs_school_str", spintent_dist_school(var, mode))
    for i, field in ipairs({ "first", "second", "third" }) do
        local p = params[i] or ""
        spintent_set_macro("spdist_luaset_" .. field .. "_str", p)
        spintent_set_macro("spdist_luaset_" .. field .. "_composite_str",
            p == "" and "" or spintent_dist_composite(p))
        spintent_set_macro("spdist_luaset_" .. field .. "_school_str",
            p == "" and "" or spintent_dist_school(p, mode))
    end
end, { "string", "string", "string", "string", "string", "string", "string" })

-- Intervalos

-- \spinterval: delimitador ( [ ] a la izquierda y ) ] [ a la derecha; el
-- separador es un ";" o, si no hay, una única "," a profundidad de llaves 0.

local spintent_interval_left_open  = { ["("] = true,  ["["] = false, ["]"] = true }
local spintent_interval_right_open = { [")"] = true,  ["]"] = false, ["["] = true }

local spintent_interval_keys_end = { "sign", "type", "value", "inf", "tall", "composite", "integer", "short", "braced" }
local spintent_interval_keys_all = { "left_sym", "right_sym", "type", "sep", "tall" }

local function spintent_interval_set_error(code)
    spintent_set_macro("spinterval_luaset_error_str",      "true")
    spintent_set_macro("spinterval_luaset_error_code_str", code)
    for _, k in ipairs(spintent_interval_keys_all) do
        spintent_set_macro("spinterval_luaset_" .. k .. "_str", "")
    end
    for _, p in ipairs({ "a", "b" }) do
        for _, k in ipairs(spintent_interval_keys_end) do
            spintent_set_macro("spinterval_luaset_" .. p .. "_" .. k .. "_str", "")
        end
    end
end

local function spintent_interval_infinity(part)
    local compact = s_gsub(part, "%s+", "")
    if compact == "\\infty" or compact == "+\\infty" then
        return "pos"
    elseif compact == "-\\infty" then
        return "neg"
    end
    return "none"
end

local function spintent_interval_tall(value)
    if s_match(value, "\\dfrac") then
        return "dfrac"
    elseif s_match(value, "\\frac") then
        return "frac"
    end
    return "none"
end

register_tex_cmd("luafun_spinterval_parse_and_set", function(raw_content)
    raw_content = spintent_trim(raw_content)

    local left  = s_sub(raw_content, 1, 1)
    local right = s_sub(raw_content, -1)
    local left_open, right_open = spintent_interval_left_open[left], spintent_interval_right_open[right]
    if #raw_content < 2 or left_open == nil or right_open == nil then
        spintent_interval_set_error("delim")
        return
    end

    local inner = spintent_trim(s_sub(raw_content, 2, -2))
    if inner == "" then
        spintent_interval_set_error("vacio")
        return
    end

    local depth, semis, commas = spintent_interval_scan(inner)
    if depth ~= 0 then
        spintent_interval_set_error("llaves")
        return
    end

    local pos, sep_char
    if #semis > 0 then
        if #semis > 1 then
            spintent_interval_set_error("ambiguo")
            return
        end
        pos, sep_char = semis[1], ";"
    elseif #commas == 1 then
        pos, sep_char = commas[1], ","
    elseif #commas == 0 then
        spintent_interval_set_error("sep")
        return
    else
        spintent_interval_set_error("ambiguo")
        return
    end

    local a_raw = spintent_trim(s_sub(inner, 1, pos - 1))
    local b_raw = spintent_trim(s_sub(inner, pos + 1))
    if a_raw == "" or b_raw == "" then
        spintent_interval_set_error("vacio")
        return
    end

    local a_inf = spintent_interval_infinity(a_raw)
    local b_inf = spintent_interval_infinity(b_raw)
    if a_inf == "pos" or b_inf == "neg" then
        spintent_interval_set_error("inf-orden")
        return
    end
    if (a_inf == "neg" and not left_open) or (b_inf == "pos" and not right_open) then
        spintent_interval_set_error("inf-cerrado")
        return
    end

    local a_sign, a_type, a_value, _, a_comp = spintent_spcoord_classify(a_raw)
    local b_sign, b_type, b_value, _, b_comp = spintent_spcoord_classify(b_raw)
    if a_inf ~= "none" then a_type = "infinity" end
    if b_inf ~= "none" then b_type = "infinity" end

    -- is_integer: solo dígitos; is_short: además a lo más tres dígitos
    local function is_integer(v) return spintent_bool_str(s_match(v, "^%d+$")) end
    local function is_short(v) return spintent_bool_str(s_match(v, "^%d%d?%d?$")) end

    local a_tall = spintent_interval_tall(a_value)
    local b_tall = spintent_interval_tall(b_value)
    local tall = "none"
    if a_tall == "dfrac" or b_tall == "dfrac" then
        tall = "dfrac"
    elseif a_tall == "frac" or b_tall == "frac" then
        tall = "frac"
    end

    local kind
    if left_open and right_open then
        kind = "open"
    elseif (not left_open) and (not right_open) then
        kind = "closed"
    elseif left_open then
        kind = "open-closed"
    else
        kind = "closed-open"
    end

    spintent_set_macro("spinterval_luaset_error_str",      "false")
    spintent_set_macro("spinterval_luaset_error_code_str", "")
    spintent_set_macro("spinterval_luaset_left_sym_str",   left)
    spintent_set_macro("spinterval_luaset_right_sym_str",  right)
    spintent_set_macro("spinterval_luaset_type_str",       kind)
    spintent_set_macro("spinterval_luaset_sep_str",        sep_char)
    spintent_set_macro("spinterval_luaset_tall_str",       tall)

    spintent_set_macro("spinterval_luaset_a_sign_str",      a_sign)
    spintent_set_macro("spinterval_luaset_a_type_str",      a_type)
    spintent_set_macro("spinterval_luaset_a_value_str",     a_value)
    spintent_set_macro("spinterval_luaset_a_inf_str",       a_inf)
    spintent_set_macro("spinterval_luaset_a_tall_str",      a_tall)
    spintent_set_macro("spinterval_luaset_a_composite_str", a_comp)
    spintent_set_macro("spinterval_luaset_a_integer_str",   is_integer(a_value))
    spintent_set_macro("spinterval_luaset_a_short_str",     is_short(a_value))
    spintent_set_macro("spinterval_luaset_a_braced_str",    (s_gsub(a_value, ",", "{,}")))

    spintent_set_macro("spinterval_luaset_b_sign_str",      b_sign)
    spintent_set_macro("spinterval_luaset_b_type_str",      b_type)
    spintent_set_macro("spinterval_luaset_b_value_str",     b_value)
    spintent_set_macro("spinterval_luaset_b_inf_str",       b_inf)
    spintent_set_macro("spinterval_luaset_b_tall_str",      b_tall)
    spintent_set_macro("spinterval_luaset_b_composite_str", b_comp)
    spintent_set_macro("spinterval_luaset_b_integer_str",   is_integer(b_value))
    spintent_set_macro("spinterval_luaset_b_short_str",     is_short(b_value))
    spintent_set_macro("spinterval_luaset_b_braced_str",    (s_gsub(b_value, ",", "{,}")))
end, { "string" })

-- \spProb: separa  A \cap B,  A \cup B  o  A \mid B  (también A | B).
-- Solo cuenta el nivel superior: lo que está entre llaves, paréntesis
-- o corchetes (también \left...\right) no se examina.
local spintent_prob_words = { cap = "cap", cup = "cup", mid = "mid", vert = "mid" }

local function spintent_prob_set_error()
    spintent_set_macro("spProb_luaset_error_str", "true")
    spintent_set_macro("spProb_luaset_op_str",    "")
    spintent_set_macro("spProb_luaset_a_str",     "")
    spintent_set_macro("spProb_luaset_b_str",     "")
end

register_tex_cmd("luafun_spProb_parse_and_set", function(raw_content)
    raw_content = spintent_trim(raw_content)
    local depth, ops = 0, {}
    local i, n = 1, #raw_content
    while i <= n do
        local c = s_sub(raw_content, i, i)
        if c == "\\" then
            local word = s_match(raw_content, "^\\(%a+)", i)
            if word == "left" or word == "right" then
                local j = i + 1 + #word
                while s_sub(raw_content, j, j) == " " do j = j + 1 end
                local d = s_sub(raw_content, j, j)
                if word == "left" and (d == "(" or d == "[") then
                    depth = depth + 1
                elseif word == "right" and (d == ")" or d == "]") then
                    depth = depth - 1
                end
                i = j + 1
            elseif word and depth == 0 and spintent_prob_words[word] then
                ops[#ops + 1] = { i, 1 + #word, spintent_prob_words[word] }
                i = i + 1 + #word
            elseif word then
                i = i + 1 + #word
            else
                local d = s_sub(raw_content, i + 1, i + 1)
                if d == "{" then
                    depth = depth + 1
                elseif d == "}" then
                    depth = depth - 1
                end
                i = i + 2
            end
        else
            if c == "{" or c == "(" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == ")" or c == "]" then
                depth = depth - 1
            elseif c == "|" and depth == 0 then
                ops[#ops + 1] = { i, 1, "mid" }
            end
            if depth < 0 then
                spintent_prob_set_error()
                return
            end
            i = i + 1
        end
    end
    if depth ~= 0 or raw_content == "" or #ops > 1 then
        spintent_prob_set_error()
        return
    end

    local a_raw, b_raw, op = raw_content, "", "none"
    if #ops == 1 then
        op = ops[1][3]
        a_raw = spintent_trim(s_sub(raw_content, 1, ops[1][1] - 1))
        b_raw = spintent_trim(s_sub(raw_content, ops[1][1] + ops[1][2]))
        if a_raw == "" or b_raw == "" then
            spintent_prob_set_error()
            return
        end
    end

    spintent_set_macro("spProb_luaset_error_str", "false")
    spintent_set_macro("spProb_luaset_op_str",    op)
    spintent_set_macro("spProb_luaset_a_str",     a_raw)
    spintent_set_macro("spProb_luaset_b_str",     b_raw)
end, { "string" })

-- \spAcirc, \spPcirc: una coma en el argumento nunca es válida.
register_tex_cmd("luafun_spcircfig_comma", function(raw)
    spintent_set_bool("spcircfig_luaset_comma_str", string.find(raw, ",", 1, true))
end, { "string" })

-- \spcomp: un evento es compuesto si contiene \cap, \cup, \setminus
-- o \mid (a cualquier profundidad de llaves).
local spintent_compound_ops = { cap = true, cup = true, setminus = true, mid = true }

register_tex_cmd("luafun_spcomp_compound", function(raw)
    local compound, i, n = "false", 1, #raw
    while i <= n do
        if s_sub(raw, i, i) == "\\" then
            local word = s_match(raw, "^%a+", i + 1)
            if word then
                if spintent_compound_ops[word] then compound = "true"; break end
                i = i + 1 + #word
            else
                i = i + 2
            end
        else
            i = i + 1
        end
    end
    spintent_set_macro("spcomp_luaset_compound_str", compound)
end, { "string" })

-- \spabs: decide si se lee el cierre del valor absoluto. Cuenta los
-- tokens del argumento sin espacios y sin un signo - o + inicial
-- (primero -, luego +); una secuencia de control, un grupo entre
-- llaves y cualquier otro carácter son un token cada uno. Hay cierre
-- si hay más de un token.
register_tex_cmd("luafun_spabs_close", function(raw)
    local i, n, count = 1, #raw, 0
    local function skip_spaces()
        while s_sub(raw, i, i) == " " do i = i + 1 end
    end
    skip_spaces()
    for _, sign in ipairs({ "-", "+" }) do
        if s_sub(raw, i, i) == sign then
            i = i + 1
            skip_spaces()
        end
    end
    while i <= n do
        local c = s_sub(raw, i, i)
        if c == " " then
            i = i + 1
        else
            count = count + 1
            if c == "\\" then
                local word = s_match(raw, "^%a+", i + 1)
                i = word and (i + 1 + #word) or (i + 2)
            elseif c == "{" then
                local depth = 0
                repeat
                    local d = s_sub(raw, i, i)
                    if d == "\\" then
                        i = i + 1
                    elseif d == "{" then
                        depth = depth + 1
                    elseif d == "}" then
                        depth = depth - 1
                    end
                    i = i + 1
                until depth == 0 or i > n
            else
                i = i + 1
            end
        end
    end
    spintent_set_bool("spabs_luaset_close_str", count > 1)
end, { "string" })

-- \spcomb: combinatoria. El argumento único es n o n,k. La función
-- luafun_spcomb_split lo parte en la primera coma de nivel superior
-- y luafun_spcomb_prepare valida y deja listos n y k según el modo
-- que decide expl3:
--   pair  n y k (k <= n si ambos son enteros y check_le es "true")
--   list  n y una lista de multiplicidades separadas por comas
--         (permutaciones con repetición); queda como {a}{b}{c}
--   one   solo n
-- Las comas que quedan dentro de llaves, paréntesis o corchetes
-- (también \left...\right) no separan elementos. Si todo es entero,
-- la suma de las multiplicidades no puede pasar de n.
local function spintent_comb_set_error()
    spintent_set_macro("spcomb_luaset_error_str", "true")
    spintent_set_macro("spcomb_luaset_n_str",     "")
    spintent_set_macro("spcomb_luaset_k_str",     "")
    spintent_set_macro("spcomb_luaset_list_tl",   "")
end

local function spintent_comb_split(raw)
    local items, depth, start = {}, 0, 1
    local i, n = 1, #raw
    while i <= n do
        local c = s_sub(raw, i, i)
        if c == "\\" then
            local word = s_match(raw, "^\\(%a+)", i)
            if word == "left" or word == "right" then
                local j = i + 1 + #word
                while s_sub(raw, j, j) == " " do j = j + 1 end
                local d = s_sub(raw, j, j)
                if word == "left" and (d == "(" or d == "[") then
                    depth = depth + 1
                elseif word == "right" and (d == ")" or d == "]") then
                    depth = depth - 1
                end
                i = j + 1
            elseif word then
                i = i + 1 + #word
            else
                local d = s_sub(raw, i + 1, i + 1)
                if d == "{" then
                    depth = depth + 1
                elseif d == "}" then
                    depth = depth - 1
                end
                i = i + 2
            end
        else
            if c == "{" or c == "(" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == ")" or c == "]" then
                depth = depth - 1
            elseif c == "," and depth == 0 then
                items[#items + 1] = s_sub(raw, start, i - 1)
                start = i + 1
            end
            if depth < 0 then return nil end
            i = i + 1
        end
    end
    if depth ~= 0 then return nil end
    items[#items + 1] = s_sub(raw, start)
    return items
end

register_tex_cmd("luafun_spcomb_split", function(raw)
    local items = spintent_comb_split(raw)
    local raw_n, raw_k, single = raw, "", "true"
    if items and #items >= 2 then
        raw_n, raw_k, single = items[1], t_concat(items, ",", 2), "false"
    end
    spintent_set_macro("spcomb_luaset_raw_n_str",  raw_n)
    spintent_set_macro("spcomb_luaset_raw_k_str",  raw_k)
    spintent_set_macro("spcomb_luaset_single_str", single)
end, { "string" })

register_tex_cmd("luafun_spcomb_prepare", function(mode, raw_n, raw_k, check_le)
    local n_s = spintent_trim(raw_n)
    local k_s = spintent_trim(raw_k)
    if n_s == "" then return spintent_comb_set_error() end
    local list = ""
    if mode == "pair" then
        if k_s == "" then return spintent_comb_set_error() end
        if check_le == "true" and s_match(n_s, "^%d+$") and s_match(k_s, "^%d+$")
                and tonumber(k_s) > tonumber(n_s) then
            return spintent_comb_set_error()
        end
    elseif mode == "list" then
        local items = spintent_comb_split(k_s)
        if not items or #items < 2 then return spintent_comb_set_error() end
        local numeric = s_match(n_s, "^%d+$") ~= nil
        local sum, parts = 0, {}
        for _, item in ipairs(items) do
            item = spintent_trim(item)
            if item == "" then return spintent_comb_set_error() end
            if numeric and s_match(item, "^%d+$") then
                sum = sum + tonumber(item)
            else
                numeric = false
            end
            parts[#parts + 1] = "{" .. item .. "}"
        end
        if numeric and sum > tonumber(n_s) then return spintent_comb_set_error() end
        list = t_concat(parts)
    end
    spintent_set_macro("spcomb_luaset_error_str", "false")
    spintent_set_macro("spcomb_luaset_n_str",     n_s)
    spintent_set_macro("spcomb_luaset_k_str",     k_s)
    spintent_set_macro("spcomb_luaset_list_tl",   list)
end, { "string", "string", "string", "string" })
end

-- FUNCIONES: \spfun, \spdom, \sprec, \spcod

do
--
-- \spfun reconoce  nombre(arg, arg, ...)  donde nombre es una letra
-- (mayúscula o minúscula) con subíndice entre llaves (letras o
-- dígitos) o con primas, igual que un punto de la geometría, y con
-- el exponente ^{-1} opcional de la función inversa (que no se
-- combina con primas). Solo la inversa puede ir sin paréntesis. Los
-- argumentos se separan por las comas de nivel superior: las que
-- quedan dentro de llaves, paréntesis o corchetes no cuentan.
-- Deja el nombre en las mismas variables que usa la familia geo
-- (letra/sub/tipo/intent/print) y cada argumento en
-- l__spintent_spfun_luaset_arg_<i>_tl. Un argumento que es a su vez
-- una llamada (f(g(x)), f(g^{-1}(y))) se analiza de forma recursiva y
-- queda marcado "call"; expl3 vuelve a llamar a esta función con él.
--
-- \spdom, \sprec y \spcod reciben solo el nombre (con la misma
-- gramática) y lo dejan en las mismas variables.
local spintent_fun_alnum = R"09" + R"az" + R"AZ"

local spintent_fun_head = Ct(
    C(R"az" + R"AZ") *
    (
        P"_{" * C(spintent_fun_alnum^1) * P"}" * Cc"sub"
        + spintent_geo_primas               * Cc"prima"
        + Cc""                              * Cc""
    )
) * lpeg_base.Cp()

-- Nombre + exponente ^{-1} opcional. Devuelve nombre, inv (booleano) y
-- el resto del texto; nil si no empieza con un nombre válido o si la
-- inversa va junto a primas. Los espacios dentro del exponente y antes
-- de él no cuentan.
local function spintent_fun_parse_name(raw)
    local nombre, pos = spintent_fun_head:match(raw)
    if not nombre then return nil end
    local rest = s_sub(raw, pos)
    local inv = false
    local after = s_match(rest, "^%s*%^%s*%{%s*%-%s*1%s*%}(.*)$")
    if after then
        if nombre[3] == "prima" then return nil end
        inv, rest = true, after
    end
    return nombre, inv, rest
end

-- Separa por las comas de nivel superior. Devuelve nil si los
-- delimitadores no quedan balanceados.
local function spintent_fun_split_args(inner)
    local args, depth, start = {}, 0, 1
    local i, n = 1, #inner
    while i <= n do
        local c = s_sub(inner, i, i)
        if c == "\\" then
            i = i + 2
        else
            if c == "{" or c == "(" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == ")" or c == "]" then
                depth = depth - 1
                if depth < 0 then return nil end
            elseif c == "," and depth == 0 then
                args[#args + 1] = s_sub(inner, start, i - 1)
                start = i + 1
            end
            i = i + 1
        end
    end
    if depth ~= 0 then return nil end
    args[#args + 1] = s_sub(inner, start)
    return args
end

-- Un argumento "simple" es un único nodo (letra, número o comando
-- como \alpha): lleva su arg directo. Cualquier otro (2x, x+1,
-- x_{1}, \frac{1}{2}, \sqrt{2}) necesita el separador interno para
-- que luamml le conserve el arg.
local function spintent_fun_is_simple(arg)
    return s_match(arg, "^%w$") ~= nil
        or s_match(arg, "^%d+$") ~= nil
        or s_match(arg, "^\\%a+$") ~= nil
end

-- ¿El argumento es, entero, una llamada nombre(...) o nombre^{-1}?
-- Se comprueba solo la forma; su validez se analiza aparte.
local function spintent_fun_is_call(arg)
    local nombre, inv, rest = spintent_fun_parse_name(arg)
    if not nombre then return false end
    local inner = s_match(rest, "^%s*%((.*)%)%s*$")
    if inner then
        return spintent_fun_split_args(inner) ~= nil
    end
    return inv and s_match(rest, "^%s*$") ~= nil
end

local spintent_fun_analyze

-- Clasifica una lista de argumentos en crudo: devuelve { texto, tipo }
-- por argumento ("true" un solo nodo, "false" expresión, "call" otra
-- llamada ya validada de forma recursiva) o nil si alguno es inválido.
-- Un decimal con coma entre llaves (1{,}5) se entrega a \spnum.
local function spintent_fun_classify_args(args)
    for i = 1, #args do
        local a = spintent_trim(args[i])
        if a == "" then return nil end
        local kind
        local ent, dec = s_match(a, "^([+-]?%d+){,}(%d+)$")
        if spintent_fun_is_simple(a) then
            kind = "true"
        elseif ent then
            a = "\\spnum{" .. ent .. "," .. dec .. "}"
            kind = "false"
        elseif spintent_fun_is_call(a) then
            if not spintent_fun_analyze(a) then return nil end
            kind = "call"
        else
            kind = "false"
        end
        args[i] = { a, kind }
    end
    return args
end

-- Analiza una llamada completa. Devuelve nombre, inv y la lista de
-- argumentos { texto, tipo }; nil si algo no es válido en cualquier
-- nivel.
spintent_fun_analyze = function(raw)
    local nombre, inv, rest = spintent_fun_parse_name(raw)
    if not nombre then return nil end
    local args
    local inner = s_match(rest, "^%s*%((.*)%)%s*$")
    if inner then
        args = spintent_fun_split_args(inner)
    elseif inv and s_match(rest, "^%s*$") then
        args = {}
    end
    if not args then return nil end
    args = spintent_fun_classify_args(args)
    if not args then return nil end
    return nombre, inv, args
end

local function spintent_fun_set_error()
    spintent_set_macro("spfun_luaset_error_str", "true")
    spintent_set_macro("spfun_luaset_nargs_str", "0")
    spintent_set_macro("spfun_luaset_inv_str",   "false")
    spintent_set_macro("geo_luaset_intent_str",  "")
    spintent_set_macro("geo_luaset_print_tl",    "")
    spintent_set_macro("geo_luaset_letra_str",   "")
    spintent_set_macro("geo_luaset_sub_str",     "")
    spintent_set_macro("geo_luaset_tipo_str",    "")
end

-- Deja el nombre en las variables compartidas. Con la inversa, el
-- intent literal termina en "-inversa" (f-inversa, f-sub-uno-inversa).
local function spintent_fun_set_name(nombre, inv)
    local intent = spintent_geo_build_body_nombre(nombre, spintent_fun_prima_ordinal)
    local visual = spintent_geo_build_visual_nombre(nombre)
    if inv then
        intent = intent .. "-inversa"
        visual = visual .. "^{-1}"
    end
    spintent_set_macro("geo_luaset_intent_str", intent)
    spintent_set_macro("geo_luaset_print_tl",   visual)
    spintent_set_macro("geo_luaset_letra_str",  nombre[1])
    spintent_set_macro("geo_luaset_sub_str",    nombre[2] or "")
    spintent_set_macro("geo_luaset_tipo_str",   nombre[3] or "")
    spintent_set_bool("spfun_luaset_inv_str",  inv)
end

register_tex_cmd("luafun_spfun_parse_and_set", function(raw)
    raw = spintent_trim(raw)
    raw = spintent_geo_normalize_primes(raw)

    local nombre, inv, args = spintent_fun_analyze(raw)
    if not nombre then
        spintent_fun_set_error()
        return
    end

    spintent_set_macro("spfun_luaset_error_str", "false")
    spintent_set_macro("spfun_luaset_nargs_str", tostring(#args))
    for i = 1, #args do
        spintent_set_macro("spfun_luaset_arg_" .. i .. "_tl", args[i][1])
        spintent_set_macro("spfun_luaset_simple_" .. i .. "_str", args[i][2])
    end
    spintent_fun_set_name(nombre, inv)
end, { "string" })

register_tex_cmd("luafun_spdom_parse_and_set", function(raw)
    raw = spintent_trim(raw)
    raw = spintent_geo_normalize_primes(raw)

    local nombre, inv, rest = spintent_fun_parse_name(raw)
    if not nombre or not s_match(rest, "^%s*$") then
        spintent_fun_set_error()
        spintent_set_macro("spdom_luaset_error_str", "true")
        return
    end
    spintent_set_macro("spdom_luaset_error_str", "false")
    spintent_fun_set_name(nombre, inv)
end, { "string" })

-- \spfuncomp: composición lineal f\circ g, (f\circ g)(x)
--
-- Formas: f\circ g\circ ...   |   (f\circ g)   |   (f\circ g)(args)
-- Cada función es un nombre como en \spfun (letra con subíndice,
-- primas o ^{-1}); hay al menos dos. Los argumentos se analizan
-- igual que en \spfun (simple / expresión / llamada).

-- Índice del paréntesis que cierra al de la posición i, o nil.
local function spintent_fun_match_paren(str, i)
    local depth = 0
    local n = #str
    while i <= n do
        local c = s_sub(str, i, i)
        if c == "\\" then
            i = i + 2
        else
            if c == "{" or c == "(" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == ")" or c == "]" then
                depth = depth - 1
                if depth == 0 then return i end
                if depth < 0 then return nil end
            end
            i = i + 1
        end
    end
    return nil
end

-- Parte por los \circ (o ∘) de nivel superior.
local function spintent_fun_split_circ(str)
    local parts, depth, start = {}, 0, 1
    local i, n = 1, #str
    while i <= n do
        local c = s_sub(str, i, i)
        if c == "\\" then
            if depth == 0 and s_sub(str, i, i + 4) == "\\circ"
                and not s_match(s_sub(str, i + 5, i + 5), "%a") then
                parts[#parts + 1] = s_sub(str, start, i - 1)
                i = i + 5
                start = i
            else
                i = i + 2
            end
        elseif depth == 0 and s_sub(str, i, i + 2) == "∘" then
            parts[#parts + 1] = s_sub(str, start, i - 1)
            i = i + 3
            start = i
        else
            if c == "{" or c == "(" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == ")" or c == "]" then
                depth = depth - 1
                if depth < 0 then return nil end
            end
            i = i + 1
        end
    end
    if depth ~= 0 then return nil end
    parts[#parts + 1] = s_sub(str, start)
    return parts
end

-- Lista de funciones { intent, visual } separadas por \circ; al menos
-- dos y cada una un nombre completo. nil si algo no es válido.
local function spintent_fun_comp_funs(str)
    local parts = spintent_fun_split_circ(str)
    if not parts or #parts < 2 then return nil end
    local funs = {}
    for i = 1, #parts do
        local nombre, inv, rest = spintent_fun_parse_name(spintent_trim(parts[i]))
        if not nombre or not s_match(rest, "^%s*$") then return nil end
        local intent = spintent_geo_build_body_nombre(nombre, spintent_fun_prima_ordinal)
        local visual = spintent_geo_build_visual_nombre(nombre)
        if inv then
            intent = intent .. "-inversa"
            visual = visual .. "^{-1}"
        end
        funs[i] = { intent, visual, nombre[1], nombre[2] or "", nombre[3] or "", inv }
    end
    return funs
end

local function spintent_fun_comp_error()
    spintent_set_macro("spfuncomp_luaset_error_str", "true")
end

register_tex_cmd("luafun_spfuncomp_parse_and_set", function(raw)
    raw = spintent_trim(raw)
    raw = spintent_geo_normalize_primes(raw)

    local funs, args, paren
    if s_sub(raw, 1, 1) == "(" then
        local close = spintent_fun_match_paren(raw, 1)
        if not close then spintent_fun_comp_error() return end
        paren = true
        funs = spintent_fun_comp_funs(s_sub(raw, 2, close - 1))
        local rest = spintent_trim(s_sub(raw, close + 1))
        if rest ~= "" then
            if s_sub(rest, 1, 1) ~= "(" then spintent_fun_comp_error() return end
            local c2 = spintent_fun_match_paren(rest, 1)
            if c2 ~= #rest then spintent_fun_comp_error() return end
            args = spintent_fun_split_args(s_sub(rest, 2, c2 - 1))
            if not args then spintent_fun_comp_error() return end
            args = spintent_fun_classify_args(args)
            if not args then spintent_fun_comp_error() return end
        end
    else
        paren = false
        funs = spintent_fun_comp_funs(raw)
    end
    if not funs then spintent_fun_comp_error() return end

    spintent_set_macro("spfuncomp_luaset_error_str", "false")
    spintent_set_macro("spfuncomp_luaset_n_str", tostring(#funs))
    spintent_set_bool("spfuncomp_luaset_paren_str", paren)
    spintent_set_bool("spfuncomp_luaset_apply_str", args)
    for i = 1, #funs do
        spintent_set_macro("spfuncomp_luaset_intent_" .. i .. "_str", funs[i][1])
        spintent_set_macro("spfuncomp_luaset_print_" .. i .. "_tl",  funs[i][2])
        spintent_set_macro("spfuncomp_luaset_letra_" .. i .. "_str", funs[i][3])
        spintent_set_macro("spfuncomp_luaset_sub_" .. i .. "_str",   funs[i][4])
        spintent_set_macro("spfuncomp_luaset_tipo_" .. i .. "_str",  funs[i][5])
        spintent_set_bool("spfuncomp_luaset_inv_" .. i .. "_str",   funs[i][6])
    end
    if args then
        spintent_set_macro("spfun_luaset_nargs_str", tostring(#args))
        for i = 1, #args do
            spintent_set_macro("spfun_luaset_arg_" .. i .. "_tl", args[i][1])
            spintent_set_macro("spfun_luaset_simple_" .. i .. "_str", args[i][2])
        end
    end
end, { "string" })
end
