--[[--
KoSummy — a biblioteca pessoal do Gus dentro do KOReader.

Capas, biblioteca em grade, resenhas, constelação de emoções,
check-ins guiados, estatísticas, registro automático ao ler, sincronização bidirecional com o
Constela (GitHub, mescla sem um apagar o outro, capas incluídas) e
auto-atualização pelo GitHub (com Wi-Fi, ao abrir) ou via
Kodrop (main.lua + _meta.lua novos depositados em documents/
são detectados ao abrir)
(abriu um livro novo, ele entra como "lendo"; o progresso é anotado
sem interromper a leitura), com importação de biblioteca.json
e exportação das alterações (exportacao.json).

Os dados locais ficam FORA do código (kosummy-dados.json na pasta de
configurações do KOReader; o nome antigo espaco-leituras-dados.json
continua sendo lido), então atualizar o plugin não apaga nada.

@module koplugin.KoSummy
--]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InputContainer = require("ui/widget/container/inputcontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local TopContainer = require("ui/widget/container/topcontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local ImageWidget = require("ui/widget/imagewidget")
local LineWidget = require("ui/widget/linewidget")
local UIManager = require("ui/uimanager")
local TextViewer = require("ui/widget/textviewer")
local InputDialog = require("ui/widget/inputdialog")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local ButtonDialog = require("ui/widget/buttondialog")
local Menu = require("ui/widget/menu")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Screen = Device.screen

local PLUGIN_VERSION = "2.6.1"
local SCHEMA_VERSION = 1

---------------------------------------------------------------------------
-- Blindagem anti-crash: erro em tela/ação vira mensagem amigável,
-- nunca derruba o KOReader.
---------------------------------------------------------------------------

local function show_error(err)
    local msg = tostring(err or "erro desconhecido")
    if #msg > 280 then msg = msg:sub(1, 280) .. "…" end
    local ok = pcall(function()
        UIManager:show(InfoMessage:new{
            text = "Algo quebrou aqui, bb — volta e tenta de novo.\n\n"
                .. "(" .. msg .. ")",
            timeout = 8,
        })
    end)
    if not ok then print("KoSummy erro: " .. msg) end
end

local function guarded(fn)
    return function(...)
        local results = { pcall(fn, ...) }
        if not results[1] then
            show_error(results[2])
            return nil
        end
        return results[2], results[3], results[4]
    end
end

-- Diálogos: envolve todos os callbacks (botões, ok/cancel) em pcall.
local function wrap_dialog_callbacks(opts)
    if type(opts) ~= "table" then return opts end
    if type(opts.buttons) == "table" then
        for _, row in ipairs(opts.buttons) do
            if type(row) == "table" then
                for _, button in ipairs(row) do
                    if type(button) == "table"
                       and type(button.callback) == "function" then
                        button.callback = guarded(button.callback)
                    end
                end
            end
        end
    end
    if type(opts.ok_callback) == "function" then
        opts.ok_callback = guarded(opts.ok_callback)
    end
    if type(opts.cancel_callback) == "function" then
        opts.cancel_callback = guarded(opts.cancel_callback)
    end
    return opts
end

local function dialog_class(cls)
    return { new = function(_, opts)
        return cls:new(wrap_dialog_callbacks(opts))
    end }
end

InputDialog = dialog_class(InputDialog)
MultiInputDialog = dialog_class(MultiInputDialog)
ButtonDialog = dialog_class(ButtonDialog)
ConfirmBox = dialog_class(ConfirmBox)

local KoSummy = WidgetContainer:extend{
    name = "kosummy",
    is_doc_only = false, -- gerenciador de arquivos e leitor
}
-- Nome interno antigo mantido para reaproveitar a camada de dados da v1.
local EspacoLeituras = KoSummy

-- KoSummy no TOPO da aba Ferramentas (gerenciador e leitor):
-- sorting_hint sozinho só escolhe a aba; é preciso entrar na lista
-- de ordem. Feito cedo e de forma idempotente.
for _, mod in ipairs{ "ui/elements/filemanager_menu_order",
                       "ui/elements/reader_menu_order" } do
    local ok, order = pcall(require, mod)
    if ok and type(order) == "table" and type(order.tools) == "table" then
        for i = #order.tools, 1, -1 do
            if order.tools[i] == "kosummy" then
                table.remove(order.tools, i)
            end
        end
        table.insert(order.tools, 1, "kosummy")
    end
end

---------------------------------------------------------------------------
-- JSON: rapidjson (embutido no KOReader) com fallback em Lua puro
---------------------------------------------------------------------------

local json = nil
do
    local ok, rapidjson = pcall(require, "rapidjson")
    if ok and rapidjson and rapidjson.encode and rapidjson.decode then
        -- ATENCAO (causa dos crashes da v2.2.1): o rapidjson do KOReader
        -- decodifica JSON null como rapidjson.null (lightuserdata
        -- VERDADEIRO), nao como nil. Ano/selo/data null viravam um valor
        -- fantasma: filtros e estatisticas ordenavam anos incluindo
        -- esse fantasma e table.sort comparava userdata com numero ->
        -- erro nao tratado -> KOReader fechava. Limpa recursivamente
        -- na decodificacao: null vira ausencia de verdade.
        local JSON_NULL = rapidjson.null
        local function scrub_nulls(value, seen)
            if value == JSON_NULL then return nil end
            if type(value) ~= "table" then return value end
            seen = seen or {}
            if seen[value] then return value end
            seen[value] = true
            local is_array = #value > 0
            local keys = {}
            for k in pairs(value) do keys[#keys + 1] = k end
            for _, k in ipairs(keys) do
                local v = value[k]
                if v == JSON_NULL then
                    value[k] = nil
                elseif type(v) == "table" then
                    scrub_nulls(v, seen)
                end
            end
            if is_array then
                -- null dentro de array vira buraco; compacta
                local compact, n = {}, 0
                for i = 1, #value do
                    if value[i] ~= nil then
                        n = n + 1
                        compact[n] = value[i]
                    end
                end
                for i = 1, #value do value[i] = compact[i] end
            end
            return value
        end
        json = {
            encode = function(value)
                local ok2, out = pcall(rapidjson.encode, value, { pretty = true })
                if ok2 and out then return out end
                local ok3, out3 = pcall(rapidjson.encode, value)
                if ok3 then return out3 end
                return nil
            end,
            decode = function(str)
                local ok2, out = pcall(rapidjson.decode, str)
                if ok2 then return scrub_nulls(out) end
                return nil
            end,
            _scrub_nulls = scrub_nulls,
        }
    end
end

if not json then
    -- Fallback mínimo em Lua puro (suficiente para os nossos arquivos).
    local pure = {}

    local function escape_str(s)
        return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
            if c == '"' then return '\\"' end
            if c == '\\' then return '\\\\' end
            if c == '\n' then return '\\n' end
            if c == '\r' then return '\\r' end
            if c == '\t' then return '\\t' end
            return string.format('\\u%04x', c:byte())
        end) .. '"'
    end

    local function is_array(t)
        local n = #t
        if n == 0 then return false end
        for k in pairs(t) do
            if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then
                return false
            end
        end
        return true
    end

    local encode_value
    encode_value = function(v)
        local tv = type(v)
        if tv == "nil" then return "null" end
        if tv == "boolean" then return tostring(v) end
        if tv == "number" then return tostring(v) end
        if tv == "string" then return escape_str(v) end
        if tv == "table" then
            if is_array(v) then
                local parts = {}
                for i = 1, #v do parts[i] = encode_value(v[i]) end
                return "[" .. table.concat(parts, ",") .. "]"
            end
            local parts = {}
            for k, val in pairs(v) do
                parts[#parts + 1] = escape_str(tostring(k)) .. ":" .. encode_value(val)
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
        return "null"
    end
    pure.encode = encode_value

    local function utf8_encode(cp)
        if cp < 0x80 then return string.char(cp) end
        if cp < 0x800 then
            return string.char(0xC0 + math.floor(cp / 0x40),
                               0x80 + (cp % 0x40))
        end
        if cp < 0x10000 then
            return string.char(0xE0 + math.floor(cp / 0x1000),
                               0x80 + (math.floor(cp / 0x40) % 0x40),
                               0x80 + (cp % 0x40))
        end
        return string.char(0xF0 + math.floor(cp / 0x40000),
                           0x80 + (math.floor(cp / 0x1000) % 0x40),
                           0x80 + (math.floor(cp / 0x40) % 0x40),
                           0x80 + (cp % 0x40))
    end

    pure.decode = function(str)
        local pos = 1
        local len = #str
        local parse_value
        local function skip_ws()
            while pos <= len do
                local c = str:sub(pos, pos)
                if c == " " or c == "\t" or c == "\n" or c == "\r" then
                    pos = pos + 1
                else break end
            end
        end
        local function parse_string()
            pos = pos + 1 -- aspas iniciais
            local parts = {}
            while pos <= len do
                local c = str:sub(pos, pos)
                if c == '"' then
                    pos = pos + 1
                    return table.concat(parts)
                elseif c == "\\" then
                    local e = str:sub(pos + 1, pos + 1)
                    if e == "n" then parts[#parts + 1] = "\n"; pos = pos + 2
                    elseif e == "t" then parts[#parts + 1] = "\t"; pos = pos + 2
                    elseif e == "r" then parts[#parts + 1] = "\r"; pos = pos + 2
                    elseif e == "b" then parts[#parts + 1] = "\b"; pos = pos + 2
                    elseif e == "f" then parts[#parts + 1] = "\f"; pos = pos + 2
                    elseif e == "/" then parts[#parts + 1] = "/"; pos = pos + 2
                    elseif e == "\\" then parts[#parts + 1] = "\\"; pos = pos + 2
                    elseif e == '"' then parts[#parts + 1] = '"'; pos = pos + 2
                    elseif e == "u" then
                        local hex = str:sub(pos + 2, pos + 5)
                        local cp = tonumber(hex, 16) or 0
                        pos = pos + 6
                        if cp >= 0xD800 and cp <= 0xDBFF
                           and str:sub(pos, pos + 1) == "\\u" then
                            local lo = tonumber(str:sub(pos + 2, pos + 5), 16) or 0
                            if lo >= 0xDC00 and lo <= 0xDFFF then
                                cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                                pos = pos + 6
                            end
                        end
                        parts[#parts + 1] = utf8_encode(cp)
                    else
                        return nil
                    end
                else
                    parts[#parts + 1] = c
                    pos = pos + 1
                end
            end
            return nil
        end
        parse_value = function()
            skip_ws()
            local c = str:sub(pos, pos)
            if c == "{" then
                pos = pos + 1
                local obj = {}
                skip_ws()
                if str:sub(pos, pos) == "}" then pos = pos + 1; return obj end
                while true do
                    skip_ws()
                    local key = parse_string()
                    if key == nil then return nil end
                    skip_ws()
                    if str:sub(pos, pos) ~= ":" then return nil end
                    pos = pos + 1
                    local val = parse_value()
                    obj[key] = val
                    skip_ws()
                    local sep = str:sub(pos, pos)
                    if sep == "}" then pos = pos + 1; return obj end
                    if sep ~= "," then return nil end
                    pos = pos + 1
                end
            elseif c == "[" then
                pos = pos + 1
                local arr = {}
                skip_ws()
                if str:sub(pos, pos) == "]" then pos = pos + 1; return arr end
                while true do
                    arr[#arr + 1] = parse_value()
                    skip_ws()
                    local sep = str:sub(pos, pos)
                    if sep == "]" then pos = pos + 1; return arr end
                    if sep ~= "," then return nil end
                    pos = pos + 1
                end
            elseif c == '"' then
                return parse_string()
            elseif str:sub(pos, pos + 3) == "true" then
                pos = pos + 4; return true
            elseif str:sub(pos, pos + 4) == "false" then
                pos = pos + 5; return false
            elseif str:sub(pos, pos + 3) == "null" then
                pos = pos + 4; return nil
            else
                local num = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
                if not num or num == "" or num == "-" then return nil end
                pos = pos + #num
                return tonumber(num)
            end
        end
        local ok, result = pcall(parse_value)
        if ok then return result end
        return nil
    end

    json = pure
end

---------------------------------------------------------------------------
-- Utilidades
---------------------------------------------------------------------------

local ACCENTS = {
    ["á"]="a",["à"]="a",["â"]="a",["ã"]="a",["ä"]="a",
    ["é"]="e",["è"]="e",["ê"]="e",["ë"]="e",
    ["í"]="i",["ì"]="i",["î"]="i",["ï"]="i",
    ["ó"]="o",["ò"]="o",["ô"]="o",["õ"]="o",["ö"]="o",
    ["ú"]="u",["ù"]="u",["û"]="u",["ü"]="u",
    ["ç"]="c",["ñ"]="n",
    ["Á"]="a",["À"]="a",["Â"]="a",["Ã"]="a",["Ä"]="a",
    ["É"]="e",["È"]="e",["Ê"]="e",["Ë"]="e",
    ["Í"]="i",["Ì"]="i",["Î"]="i",["Ï"]="i",
    ["Ó"]="o",["Ò"]="o",["Ô"]="o",["Õ"]="o",["Ö"]="o",
    ["Ú"]="u",["Ù"]="u",["Û"]="u",["Ü"]="u",
    ["Ç"]="c",["Ñ"]="n",
}

local function normalize(s)
    if type(s) ~= "string" and type(s) ~= "number" then return "" end
    s = tostring(s)
    for acc, plain in pairs(ACCENTS) do
        s = s:gsub(acc, plain)
    end
    return s:lower()
end

local function trim(s)
    if type(s) ~= "string" and type(s) ~= "number" then return "" end
    return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Texto seguro pra campo de dialogo/widget (nunca userdata/tabela).
local function as_text(value)
    if type(value) == "string" then return value end
    if type(value) == "number" then return tostring(value) end
    return ""
end

local function as_number(value)
    if type(value) == "number" then return value end
    return nil
end

local function today()
    return os.date("%Y-%m-%d")
end

-- Carimbos em UTC com Z: é o formato que o Constela usa, e a
-- mescla da sincronização compara updatedAt como string. Hora
-- local do Kindle (UTC-3) faria edição do Constela parecer
-- sempre 3h mais nova que a do Kindle.
local function now_iso()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

-- Quem edita carimba updatedAt=agora no item editado (spec sync).
local function stamp(item)
    if type(item) == "table" then item.updatedAt = now_iso() end
    return item
end

local function file_exists(path)
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    return content
end

local function write_file(path, content)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(content)
    f:close()
    return true
end

local function plugin_dir()
    local source = debug.getinfo(1, "S").source or ""
    local path = source:gsub("^@", "")
    local dir = path:match("^(.*)/[^/]+$")
    return dir or "."
end

local function settings_dir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage and DataStorage.getSettingsDir then
        local ok2, dir = pcall(function() return DataStorage:getSettingsDir() end)
        if ok2 and dir then return dir end
    end
    return nil
end

local function data_dir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage and DataStorage.getDataDir then
        local ok2, dir = pcall(function() return DataStorage:getDataDir() end)
        if ok2 and dir then return dir end
    end
    return nil
end


---------------------------------------------------------------------------
-- Capas de livros novos: placeholder, download por link e arquivo solto
---------------------------------------------------------------------------

local function ensure_dir(dir)
    local ok, lfs = pcall(require, "lfs")
    if ok and lfs and lfs.mkdir then
        -- cria um nível por vez, ignorando "já existe"
        local partial = ""
        for part in tostring(dir):gmatch("[^/]+") do
            partial = partial .. "/" .. part
            pcall(lfs.mkdir, partial)
        end
    else
        os.execute('mkdir -p "' .. tostring(dir):gsub('"', '') .. '" 2>/dev/null')
    end
end

-- Pastas onde uma capa pode morar, em ordem de preferência pra GRAVAR.
-- A pasta do plugin costuma ser gravável no Kindle; se não for, cai
-- pra pasta de dados/configurações do KOReader (fora do código, então
-- sobrevive à atualização do plugin).
local function cover_write_dirs()
    -- Nos testes fora do Kindle, KoSummy._cover_write_dirs aponta
    -- pra uma pasta temporária (nunca gravar na pasta do plugin).
    if type(KoSummy._cover_write_dirs) == "table" then
        return KoSummy._cover_write_dirs
    end
    local dirs = { plugin_dir() .. "/capas" }
    local dd = data_dir()
    if dd then dirs[#dirs + 1] = dd .. "/kosummy-capas" end
    local sd = settings_dir()
    if sd then dirs[#dirs + 1] = sd .. "/kosummy-capas" end
    dirs[#dirs + 1] = "/mnt/us/koreader/kosummy-capas"
    return dirs
end

-- Lugares onde PROCURAR a capa de um livro: pastas de gravação +
-- onde um arquivo solto mandado pelo Kodrop pode cair (documents/).
local function cover_search_paths(book)
    local paths = {}
    local id = tostring(book.id)
    if type(book.cover) == "string" and book.cover ~= "" then
        if book.cover:sub(1, 1) == "/" then
            paths[#paths + 1] = book.cover
        else
            paths[#paths + 1] = plugin_dir() .. "/" .. book.cover
            local dd = data_dir()
            if dd then paths[#paths + 1] = dd .. "/" .. book.cover end
            local sd = settings_dir()
            if sd then paths[#paths + 1] = sd .. "/" .. book.cover end
        end
    end
    for _, dir in ipairs(cover_write_dirs()) do
        paths[#paths + 1] = dir .. "/" .. id .. ".jpg"
        paths[#paths + 1] = dir .. "/" .. id .. ".png"
    end
    -- arquivo solto via Kodrop/USB
    paths[#paths + 1] = "/mnt/us/documents/capas/" .. id .. ".jpg"
    paths[#paths + 1] = "/mnt/us/documents/capas/" .. id .. ".png"
    paths[#paths + 1] = "/mnt/us/documents/kodrop/capas/" .. id .. ".jpg"
    paths[#paths + 1] = "/mnt/us/documents/kodrop/capas/" .. id .. ".png"
    paths[#paths + 1] = "/mnt/us/documents/" .. id .. ".jpg"
    paths[#paths + 1] = "/mnt/us/documents/" .. id .. ".png"
    return paths
end

local function find_cover_file(book)
    for _, path in ipairs(cover_search_paths(book)) do
        if file_exists(path) then return path end
    end
    return nil
end

-- Valida imagem de verdade: tamanho mínimo + assinatura JPEG/PNG.
-- Devolve a extensão ("jpg"/"png") ou nil + motivo.
local function validate_cover_image(content)
    if not content or #content < 1024 then
        return nil, "a imagem veio vazia ou pequena demais"
    end
    if #content > 8 * 1024 * 1024 then
        return nil, "a imagem é grande demais pro Kindle (mais de 8 MB)"
    end
    local b1, b2, b3, b4 = content:byte(1, 4)
    if b1 == 0xFF and b2 == 0xD8 and b3 == 0xFF then
        return "jpg"
    end
    if b1 == 0x89 and b2 == 0x50 and b3 == 0x4E and b4 == 0x47 then
        return "png"
    end
    return nil, "o link não devolveu uma imagem JPEG/PNG "
        .. "(pode ser uma página, não a imagem direta)"
end

---------------------------------------------------------------------------
-- Capas sincronizadas (v2.6.0): cada capa JPEG viaja como arquivo
-- separado capas/<id>.jpg no repo privado constela-dados (Contents
-- API, mesmo token do sync) e o biblioteca-sync.json guarda só
-- book.coverSync = { hash, updatedAt }. Hash = FNV-1a 32 bits dos
-- bytes do JPEG, hex de 8 chars minúsculo (contrato com o Constela).
---------------------------------------------------------------------------

local COVER_SYNC_LIMIT = 5 -- uploads/downloads por sync MANUAL
local COVER_HASH_BUDGET = 30 -- capas novas hasheadas por sync manual
local COVER_UPLOAD_MAX_BYTES = 2 * 1024 * 1024

-- FNV-1a 32 bits em Lua 5.1 puro (sem bitwise): o xor é só no byte
-- baixo e a multiplicação pelo primo é decomposta pra nunca passar
-- de 2^53 (precisão exata do double): hash = lo24 + hi8*2^24, e
-- hi8*primo*2^24 mod 2^32 = (hi8*primo mod 256)*2^24.
-- Vetor: fnv1a_hex("hello") == "4f9f2cab".
local function fnv1a_hex(data)
    local hash = 2166136261 -- offset basis
    for i = 1, #data do
        local low = hash % 256
        local byte = data:byte(i)
        local xored, bit, a, b = 0, 1, low, byte
        for _ = 1, 8 do
            local abit, bbit = a % 2, b % 2
            if abit ~= bbit then xored = xored + bit end
            a = (a - abit) / 2
            b = (b - bbit) / 2
            bit = bit * 2
        end
        hash = hash - low + xored
        local lo24 = hash % 16777216
        local hi8 = math.floor(hash / 16777216)
        hash = (lo24 * 16777619
            + (hi8 * 16777619 % 256) * 16777216) % 4294967296
    end
    local digits = "0123456789abcdef"
    local out = {}
    for i = 8, 1, -1 do
        local d = hash % 16
        out[i] = digits:sub(d + 1, d + 1)
        hash = (hash - d) / 16
    end
    return table.concat(out)
end

local function url_encode_component(value)
    return (tostring(value):gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function cover_sync_url(book_id)
    return "https://api.github.com/repos/megusand/"
        .. "constela-dados/contents/capas/"
        .. url_encode_component(book_id) .. ".jpg"
end

-- coverSync válido ou nil (cópia normalizada: hash minúsculo).
local function valid_cover_sync(value)
    if type(value) ~= "table" then return nil end
    if type(value.hash) ~= "string" then return nil end
    local hash = value.hash:lower()
    if not hash:match("^[0-9a-f]+$") then return nil end
    return {
        hash = hash,
        updatedAt = type(value.updatedAt) == "string"
            and value.updatedAt or "",
    }
end

-- Mescla do coverSync: NÃO segue o vencedor do livro; vence o
-- updatedAt maior (empate: hash maior). Ausência nunca apaga.
local function pick_cover_sync(local_cs, remote_cs)
    local a = valid_cover_sync(local_cs)
    local b = valid_cover_sync(remote_cs)
    if not a then return b end
    if not b then return a end
    if a.updatedAt ~= b.updatedAt then
        return a.updatedAt > b.updatedAt and a or b
    end
    return a.hash >= b.hash and a or b
end

local function valid_cover_hash(value)
    if type(value) ~= "string" then return nil end
    local hash = value:lower()
    if hash:match("^[0-9a-f]+$") then return hash end
    return nil
end

-- Baixa uma URL seguindo redirecionamentos. Devolve conteúdo ou nil+erro.
-- Separado pra poder ser simulado nos testes (KoSummy._http_get).
local function http_get(url, timeout)
    local current = url
    for _ = 1, 6 do
        local is_https = current:sub(1, 8) == "https://"
        local ok, http = pcall(require, is_https and "ssl.https" or "socket.http")
        if not ok or not http then
            return nil, is_https
                and "este KOReader não conseguiu abrir conexão segura (https)"
                or "este KOReader não conseguiu abrir conexão (http)"
        end
        local ok_ltn, ltn12 = pcall(require, "ltn12")
        if not ok_ltn or not ltn12 then
            return nil, "biblioteca de rede indisponível neste KOReader"
        end
        http.TIMEOUT = timeout or 20
        local chunks = {}
        local ok_req, result, code, headers = pcall(http.request, {
            url = current,
            method = "GET",
            headers = {
                ["User-Agent"] = "Mozilla/5.0 (Kindle; KOReader) KoSummy",
                ["Accept"] = "*/*",
            },
            sink = ltn12.sink.table(chunks),
            redirect = false,
        })
        if not ok_req then
            return nil, "falha de rede: " .. tostring(result)
        end
        code = tonumber(code) or 0
        if code >= 300 and code < 400 and headers and headers.location then
            local loc = headers.location
            if loc:sub(1, 4) ~= "http" then
                local base = current:match("^(https?://[^/]+)")
                if loc:sub(1, 1) == "/" and base then
                    loc = base .. loc
                else
                    return nil, "o site redirecionou pra um endereço estranho"
                end
            end
            current = loc
        elseif code == 200 then
            return table.concat(chunks)
        elseif code == 403 or code == 401 then
            return nil, "o site bloqueou o download (código " .. code .. ")"
        elseif code == 404 then
            return nil, "não achei esse endereço (404)"
        elseif code == 0 then
            return nil, "sem resposta da rede — o Wi-Fi tá ligado?"
        else
            return nil, "o site respondeu com código " .. code
        end
    end
    return nil, "redirecionamentos demais nesse link"
end

local INTENSITY_LABELS = { "leve", "presente", "me atravessou" }

local function intensity_label(value)
    if type(value) == "number" then
        return INTENSITY_LABELS[value] or tostring(value)
    end
    if type(value) ~= "string" then return "" end
    return value
end

local STATUS_LABELS = {
    lendo = "lendo", lido = "lido", abandonado = "abandonado",
}

local DEFAULT_EMOTIONS = {
    { group = "Coração aquecido", names = { "euforia", "encanto", "conforto",
        "aconchego", "borboletas", "esperança", "alívio", "fofura", "gargalhada" } },
    { group = "Coração apertado", names = { "melancolia", "choro", "luto",
        "raiva", "indignação", "medo", "tensão", "solidão", "vergonha alheia" } },
    { group = "Vínculo com personagens", names = { "saudade de personagem",
        "vontade de abraçar", "vontade de proteger", "crush literário",
        "ódio de personagem", "sou eu", "nostalgia" } },
    { group = "Ritmo da leitura", names = { "devorei", "não consegui largar",
        "curiosidade", "confusão boa", "confusão ruim", "tédio", "arrastado",
        "precisei pausar pra respirar", "cabeça explodiu" } },
    { group = "O que fica depois", names = { "ressaca literária", "vazio",
        "ficou ecoando", "quero morar nesse mundo", "vontade de reler já",
        "indiferença" } },
}

---------------------------------------------------------------------------
-- Dados locais
---------------------------------------------------------------------------

local function empty_data()
    return {
        schemaVersion = SCHEMA_VERSION,
        books = {},
        emotions = {},
        comments = {},
        manualDays = {},
        changes = { checkins = {}, readingUpdates = {}, newBooks = {},
                    bookUpdates = {}, bookDeletions = {}, progress = {} },
        fileMap = {},
        tombstones = {},
        conflicts = {},
        localSeq = 0,
        settings = { autoRegister = true },
        autoState = { notified = {}, finishPrompted = {} },
    }
end

function EspacoLeituras:data_candidates()
    -- Nome novo primeiro; o arquivo da época "espaco-leituras" continua
    -- sendo aceito (e, se for o que existir, é nele que salva — nada se
    -- perde na troca de nome pra KoSummy).
    local paths = {}
    local sd = settings_dir()
    if sd then paths[#paths + 1] = sd .. "/kosummy-dados.json" end
    local dd = data_dir()
    if dd then paths[#paths + 1] = dd .. "/kosummy-dados.json" end
    if sd then paths[#paths + 1] = sd .. "/espaco-leituras-dados.json" end
    if dd then paths[#paths + 1] = dd .. "/espaco-leituras-dados.json" end
    paths[#paths + 1] = plugin_dir() .. "/dados.json"
    paths[#paths + 1] = "/mnt/us/koreader/kosummy-dados.json"
    paths[#paths + 1] = "/mnt/us/koreader/espaco-leituras-dados.json"
    return paths
end

function EspacoLeituras:import_candidates()
    local paths = {
        plugin_dir() .. "/biblioteca.json",
        "/mnt/us/documents/biblioteca.json",
        "/mnt/us/documents/kodrop/biblioteca.json",
        "/mnt/us/kodrop/biblioteca.json",
        "/mnt/us/koreader/biblioteca.json",
        "/mnt/us/biblioteca.json",
    }
    local dd = data_dir()
    if dd then paths[#paths + 1] = dd .. "/biblioteca.json" end
    local sd = settings_dir()
    if sd then paths[#paths + 1] = sd .. "/biblioteca.json" end
    return paths
end

-- Estrutura minima garantida mesmo se o JSON vier torto.
local function sanitize_data(data)
    if type(data) ~= "table" then return empty_data() end
    local function only_tables(list)
        local out = {}
        if type(list) == "table" then
            for _, item in ipairs(list) do
                if type(item) == "table" then out[#out + 1] = item end
            end
        end
        return out
    end
    data.books = only_tables(data.books)
    for _, book in ipairs(data.books) do
        book.readings = only_tables(book.readings)
        book.checkins = only_tables(book.checkins)
        for _, reading in ipairs(book.readings) do
            if type(reading.emotions) ~= "table" then
                reading.emotions = {}
            end
        end
    end
    data.emotions = only_tables(data.emotions)
    data.comments = only_tables(data.comments)
    data.tombstones = only_tables(data.tombstones)
    data.conflicts = only_tables(data.conflicts)
    if type(data.syncToken) ~= "string" or data.syncToken == "" then
        data.syncToken = nil
    end
    if type(data.lastSyncAt) ~= "string" then data.lastSyncAt = nil end
    for _, book in ipairs(data.books) do
        -- Capa base64 nunca mora nos dados locais do Kindle.
        book.coverData = nil
        if type(book.cover) == "string"
           and book.cover:sub(1, 5) == "data:" then
            book.cover = nil
            book.needsCover = true
        end
        -- Campos da capa sincronizada: coverSync viaja no sync;
        -- coverBaseHash/coverLocalHash/coverLocalUpdatedAt são
        -- locais (base da última capa em comum, cache do hash do
        -- arquivo local e quando a capa local foi obtida).
        book.coverSync = valid_cover_sync(book.coverSync)
        book.coverBaseHash = valid_cover_hash(book.coverBaseHash)
        book.coverLocalHash = valid_cover_hash(book.coverLocalHash)
        if type(book.coverLocalUpdatedAt) ~= "string" then
            book.coverLocalUpdatedAt = nil
        end
    end
    if type(data.manualDays) ~= "table" then data.manualDays = {} end
    if type(data.fileMap) ~= "table" then data.fileMap = {} end
    if type(data.settings) ~= "table" then data.settings = {} end
    if data.settings.autoRegister == nil then
        data.settings.autoRegister = true
    end
    if type(data.autoState) ~= "table" then data.autoState = {} end
    if type(data.autoState.notified) ~= "table" then
        data.autoState.notified = {}
    end
    if type(data.autoState.finishPrompted) ~= "table" then
        data.autoState.finishPrompted = {}
    end
    if type(data.changes) ~= "table" then data.changes = {} end
    for _, key in ipairs({ "checkins", "readingUpdates", "newBooks",
                           "bookUpdates", "bookDeletions", "progress" }) do
        if type(data.changes[key]) ~= "table" then
            data.changes[key] = {}
        end
    end
    return data
end

function EspacoLeituras:load_data()
    if self.data then return self.data end
    for _, path in ipairs(self:data_candidates()) do
        if allow_hash == false then
        state.deferred = true -- hash fica pra próxima sincronização
        return state
    end
    local content = read_file(path)
        if content then
            local decoded = json.decode(content)
            if decoded and type(decoded.books) == "table" then
                decoded = sanitize_data(decoded)
                decoded.changes = decoded.changes
                    or { checkins = {}, readingUpdates = {}, newBooks = {} }
                decoded.changes.checkins = decoded.changes.checkins or {}
                decoded.changes.readingUpdates = decoded.changes.readingUpdates or {}
                decoded.changes.newBooks = decoded.changes.newBooks or {}
                decoded.changes.bookUpdates = decoded.changes.bookUpdates or {}
                decoded.changes.bookDeletions = decoded.changes.bookDeletions or {}
                decoded.changes.progress = decoded.changes.progress or {}
                decoded.fileMap = decoded.fileMap or {}
                decoded.localSeq = decoded.localSeq or 0
                decoded.emotions = decoded.emotions or {}
                decoded.comments = decoded.comments or {}
                decoded.manualDays = decoded.manualDays or {}
                self.data = decoded
                self.data_path = path
                return self.data
            end
        end
    end
    self.data = empty_data()
    -- Primeira vez: se já houver um biblioteca.json por perto, importa sozinho.
    local found = self:find_import_file()
    if found then
        local imported = self:read_library_file(found)
        if imported then
            self:apply_library(imported)
            self:save_data()
        end
    end
    return self.data
end

function EspacoLeituras:save_data()
    local content = json.encode(self.data)
    if not content then return false end
    local candidates = {}
    if self.data_path then candidates[#candidates + 1] = self.data_path end
    for _, path in ipairs(self:data_candidates()) do
        candidates[#candidates + 1] = path
    end
    for _, path in ipairs(candidates) do
        if write_file(path, content) then
            self.data_path = path
            return true
        end
    end
    return false
end

function EspacoLeituras:find_import_file()
    for _, path in ipairs(self:import_candidates()) do
        if file_exists(path) then return path end
    end
    return nil
end

function EspacoLeituras:read_library_file(path)
    local content = read_file(path)
    if not content then return nil, "não consegui ler " .. path end
    local decoded = json.decode(content)
    if not decoded or type(decoded.books) ~= "table" then
        return nil, "o arquivo não parece um biblioteca.json válido: " .. path
    end
    return decoded
end

-- Substitui a base local pela biblioteca importada, preservando as
-- alterações ainda não exportadas (elas continuam em changes).
function EspacoLeituras:apply_library(library)
    local had_tombstones = type(library.tombstones) == "table"
        and #library.tombstones > 0
    local had_conflicts = type(library.conflicts) == "table"
        and #library.conflicts > 0
    library = sanitize_data(library)
    -- Livros criados no Kindle (automáticos ou manuais) ainda não
    -- exportados NÃO somem na importação: voltam pra estante local.
    local imported_ids = {}
    for _, book in ipairs(library.books or {}) do
        imported_ids[tostring(book.id)] = true
    end
    local preserved = {}
    local pending_new = {}
    for _, change in ipairs(self.data.changes.newBooks or {}) do
        pending_new[tostring(change.localId)] = true
    end
    for _, book in ipairs(self.data.books or {}) do
        if pending_new[tostring(book.id)]
           and not imported_ids[tostring(book.id)] then
            preserved[#preserved + 1] = book
        end
    end
    self.data.books = library.books or {}
    for _, book in ipairs(preserved) do
        self.data.books[#self.data.books + 1] = book
    end
    self.data.emotions = library.emotions or {}
    self.data.comments = library.comments or {}
    self.data.manualDays = library.manualDays or {}
    -- Token, lastSyncAt e (se o arquivo importado não trouxer)
    -- tombstones/conflicts locais sobrevivem à importação.
    if had_tombstones then self.data.tombstones = library.tombstones end
    if had_conflicts then self.data.conflicts = library.conflicts end
    self.data.importedAt = library.exportedAt or now_iso()
    self.data.schemaVersion = library.schemaVersion or SCHEMA_VERSION
end

function EspacoLeituras:next_local_id()
    self.data.localSeq = (self.data.localSeq or 0) + 1
    return -self.data.localSeq
end

-- IDs novos sincronizáveis (spec): "k" + os.time() em base36 +
-- sequência local em base36 + aleatório. Nunca colide com os ids
-- numéricos antigos nem com os "c..." do Constela. O next_local_id
-- numérico continua só pros registros internos de exportação.
pcall(function()
    math.randomseed(os.time() + math.floor(os.clock() * 1000))
end)

local function base36(n)
    local digits = "0123456789abcdefghijklmnopqrstuvwxyz"
    n = math.floor(math.abs(tonumber(n) or 0))
    if n == 0 then return "0" end
    local out = ""
    while n > 0 do
        local d = n % 36
        out = digits:sub(d + 1, d + 1) .. out
        n = math.floor(n / 36)
    end
    return out
end

function EspacoLeituras:new_sync_id()
    self.data.localSeq = (self.data.localSeq or 0) + 1
    local rand = ""
    local chars = "0123456789abcdefghijklmnopqrstuvwxyz"
    for _ = 1, 4 do
        local i = math.random(1, #chars)
        rand = rand .. chars:sub(i, i)
    end
    return "k" .. base36(os.time()) .. base36(self.data.localSeq)
        .. rand
end

-- Exclusão gera tombstone pra propagar na sincronização (spec).
function EspacoLeituras:add_tombstone(kind, id, book_id)
    if type(self.data.tombstones) ~= "table" then
        self.data.tombstones = {}
    end
    local deleted_at = now_iso()
    for _, tomb in ipairs(self.data.tombstones) do
        if tomb.kind == kind and tostring(tomb.id) == tostring(id) then
            tomb.deletedAt = deleted_at
            if book_id ~= nil then tomb.bookId = book_id end
            return tomb
        end
    end
    local tomb = { kind = kind, id = id, deletedAt = deleted_at }
    if book_id ~= nil then tomb.bookId = book_id end
    self.data.tombstones[#self.data.tombstones + 1] = tomb
    return tomb
end

function EspacoLeituras:pending_changes_count()
    local c = self.data.changes
    return #(c.checkins or {}) + #(c.readingUpdates or {}) + #(c.newBooks or {})
        + #(c.bookUpdates or {}) + #(c.bookDeletions or {})
        + #(c.progress or {})
end

---------------------------------------------------------------------------
-- Consultas sobre a biblioteca
---------------------------------------------------------------------------

local function latest_reading(book)
    if not book.readings or #book.readings == 0 then return nil end
    return book.readings[#book.readings]
end

local function book_seal(book)
    local reading = latest_reading(book)
    return reading and reading.seal or nil
end

function EspacoLeituras:stats()
    local lidos, paginas, hits, chorumes = 0, 0, 0, 0
    local current = nil
    for _, book in ipairs(self.data.books) do
        for _, reading in ipairs(book.readings or {}) do
            if reading.status == "lido" then
                lidos = lidos + 1
                paginas = paginas + (tonumber(book.pages) or 0)
            elseif reading.status == "lendo" then
                current = { book = book, reading = reading }
            end
            if reading.seal == "hit" then hits = hits + 1 end
            if reading.seal == "chorume" then chorumes = chorumes + 1 end
        end
    end
    return {
        livros = #self.data.books, lidos = lidos, paginas = paginas,
        hits = hits, chorumes = chorumes, current = current,
    }
end

function EspacoLeituras:emotion_groups()
    local groups, order = {}, {}
    if self.data.emotions and #self.data.emotions > 0 then
        for _, emotion in ipairs(self.data.emotions) do
            local group = emotion.group or emotion.groupName or "Emoções"
            if not groups[group] then
                groups[group] = {}
                order[#order + 1] = group
            end
            groups[group][#groups[group] + 1] = emotion
        end
        local result = {}
        for _, group in ipairs(order) do
            result[#result + 1] = { group = group, emotions = groups[group] }
        end
        return result
    end
    local result, id = {}, 0
    for _, entry in ipairs(DEFAULT_EMOTIONS) do
        local emotions = {}
        for _, name in ipairs(entry.names) do
            id = id + 1
            emotions[#emotions + 1] = { id = id, name = name, group = entry.group }
        end
        result[#result + 1] = { group = entry.group, emotions = emotions }
    end
    return result
end

local function format_date(value)
    if type(value) ~= "string" or value == "" then return nil end
    local y, m, d = tostring(value):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if y then return d .. "/" .. m .. "/" .. y end
    local y2, m2 = tostring(value):match("^(%d%d%d%d)%-(%d%d)$")
    if y2 then return m2 .. "/" .. y2 end
    return tostring(value)
end

local function emotions_text(emotions)
    if not emotions or #emotions == 0 then return nil end
    local lines = {}
    for _, emotion in ipairs(emotions) do
        local name = as_text(emotion.name)
        if name == "" then
            name = "emoção " .. tostring(emotion.emotionId or "?")
        end
        local label = intensity_label(emotion.intensity)
        if label ~= "" then
            lines[#lines + 1] = "✦ " .. name .. " (" .. label .. ")"
        else
            lines[#lines + 1] = "✦ " .. name
        end
    end
    return table.concat(lines, "\n")
end

---------------------------------------------------------------------------
-- Widgets auxiliares
---------------------------------------------------------------------------

local function show_info(text, timeout)
    local ok, err = pcall(function()
        UIManager:show(InfoMessage:new{
            text = as_text(text), timeout = timeout or 4 })
    end)
    if not ok then show_error(err) end
end

local function show_text(title, text)
    local ok, err = pcall(function()
        UIManager:show(TextViewer:new{
            title = as_text(title),
            text = as_text(text),
            width = math.floor(Screen:getWidth() * 0.94),
            height = math.floor(Screen:getHeight() * 0.94),
        })
    end)
    if not ok then show_error(err) end
end


---------------------------------------------------------------------------
-- Auto-atualização via Kodrop
--
-- O Kindle aparece no Windows como dispositivo MTP sem letra e o
-- Explorador não é controlável, então ninguém substitui arquivo no
-- Kindle pelo Gus. Saída: ele manda main.lua + _meta.lua novos pelo
-- Kodrop (caem em documents/) e, ao abrir o KoSummy (ou iniciar o
-- KOReader), o plugin detecta, pergunta e instala sozinho, com
-- backup. O código depositado NUNCA é executado para checar: a
-- versão é lida por parse de texto.
---------------------------------------------------------------------------

local update_prompted_version = nil

local function effective_plugin_dir()
    if KoSummy._plugin_dir_override then
        return KoSummy._plugin_dir_override
    end
    return plugin_dir()
end

-- Locais onde um depósito do Kodrop pode cair, em ordem.
local function update_search_dirs()
    if type(KoSummy._update_search_dirs) == "table" then
        return KoSummy._update_search_dirs
    end
    return {
        "/mnt/us/documents/kosummy-update",
        "/mnt/us/documents/kodrop/kosummy-update",
        "/mnt/us/kodrop/kosummy-update",
        "/mnt/us/kosummy-update",
        "/mnt/us/documents",
        "/mnt/us/documents/kodrop",
        "/mnt/us/kodrop",
        "/mnt/us",
    }
end

local function parse_version_parts(text)
    if type(text) ~= "string" then return nil end
    local a, b, c = text:match("^(%d+)%.(%d+)%.(%d+)$")
    if not a then
        a, b = text:match("^(%d+)%.(%d+)$")
        c = "0"
    end
    if not a then return nil end
    return { tonumber(a), tonumber(b), tonumber(c) }
end

-- -1, 0 ou 1; nil se alguma versão for ilegível.
local function compare_versions(v1, v2)
    local p1, p2 = parse_version_parts(v1), parse_version_parts(v2)
    if not p1 or not p2 then return nil end
    for i = 1, 3 do
        if p1[i] ~= p2[i] then return p1[i] < p2[i] and -1 or 1 end
    end
    return 0
end

-- Versão declarada num arquivo depositado, por parse de texto.
-- main.lua: PLUGIN_VERSION = "x.y.z"; _meta.lua: version = "x.y.z".
local function deposited_version(content, kind)
    if type(content) ~= "string" then return nil end
    if kind == "main" then
        return content:match('PLUGIN_VERSION%s*=%s*"([%d%.]+)"')
    end
    return content:match('version%s*=%s*"([%d%.]+)"')
end

-- Procura um par main.lua + _meta.lua depositado com versão MAIOR
-- que a atual. Devolve { version, main_path, meta_path } ou nil.
-- Par incompleto, versão igual/menor ou main/meta divergentes
-- (depósito pela metade) são ignorados em silêncio.
local function find_kodrop_update()
    local best = nil
    local seen = {}
    for _, dir in ipairs(update_search_dirs()) do
        local main_path = dir .. "/main.lua"
        local meta_path = dir .. "/_meta.lua"
        if not seen[main_path] then
            seen[main_path] = true
            -- Nunca tratar o próprio plugin como atualização.
            if dir ~= effective_plugin_dir()
               and file_exists(main_path) and file_exists(meta_path) then
                local main_content = read_file(main_path)
                local meta_content = read_file(meta_path)
                if main_content and meta_content
                   and #main_content > 10000 and #meta_content > 50
                   and main_content:find("KoSummy", 1, true) then
                    local meta_version = deposited_version(meta_content, "meta")
                    local main_version = deposited_version(main_content, "main")
                    if meta_version and main_version
                       and compare_versions(meta_version, main_version) == 0
                       and compare_versions(meta_version, PLUGIN_VERSION) == 1 then
                        if not best
                           or compare_versions(meta_version, best.version) == 1 then
                            best = { version = meta_version,
                                     main_path = main_path,
                                     meta_path = meta_path }
                        end
                    end
                end
            end
        end
    end
    return best
end

-- Instala conteúdos novos: backup, substituição conferida.
-- Qualquer falha no meio restaura o backup.
-- Devolve true ou nil + motivo.
local function apply_update_contents(new_main, new_meta)
    local dir = effective_plugin_dir()
    local main_target = dir .. "/main.lua"
    local meta_target = dir .. "/_meta.lua"
    local old_main = read_file(main_target)
    local old_meta = read_file(meta_target)
    if not old_main or not old_meta then
        return nil, "não consegui ler os arquivos atuais do plugin"
    end
    -- Backup antes de mexer em qualquer coisa.
    if not write_file(main_target .. ".bak", old_main)
       or not write_file(meta_target .. ".bak", old_meta) then
        return nil, "não consegui fazer o backup dos arquivos atuais"
    end
    local function restore()
        write_file(main_target, old_main)
        write_file(meta_target, old_meta)
    end
    if not write_file(main_target, new_main) then
        restore()
        return nil, "não consegui gravar o main.lua novo"
    end
    if not write_file(meta_target, new_meta) then
        restore()
        return nil, "não consegui gravar o _meta.lua novo"
    end
    -- Confere o que ficou gravado antes de comemorar.
    if read_file(main_target) ~= new_main
       or read_file(meta_target) ~= new_meta then
        restore()
        return nil, "a gravação não conferiu e restaurei o backup"
    end
    return true
end

-- Instala a atualização do Kodrop e limpa o depósito.
local function apply_kodrop_update(update)
    local new_main = read_file(update.main_path)
    local new_meta = read_file(update.meta_path)
    if not new_main or not new_meta then
        return nil, "não consegui ler os arquivos depositados"
    end
    local applied, reason = apply_update_contents(new_main, new_meta)
    if not applied then return nil, reason end
    -- Limpa o depósito pra não reaplicar na próxima abertura.
    for _, path in ipairs{ update.main_path, update.meta_path } do
        if not os.remove(path) then
            os.rename(path, path .. ".instalado")
        end
    end
    return true
end

-- Pergunta antes de instalar (Kodrop e GitHub usam o mesmo diálogo).
-- install_fn() devolve true ou nil + motivo.
local function prompt_update(version, notes, install_fn)
    local text = "Atualização do KoSummy encontrada: v" .. PLUGIN_VERSION
        .. " → v" .. version .. ".\n\n"
        .. "Instalar agora? Faço backup da versão atual antes, "
        .. "e seus dados não são tocados. Depois é só reiniciar "
        .. "o KOReader pra valer."
    if type(notes) == "string" and notes ~= "" then
        text = text .. "\n\nNovidade: " .. notes
    end
    local dialog
    dialog = ConfirmBox:new{
        text = text,
        ok_text = "Instalar",
        cancel_text = "Depois",
        ok_callback = function()
            UIManager:close(dialog)
            local applied, reason = install_fn()
            if applied then
                show_info("KoSummy v" .. version
                    .. " instalado, divo ✦\n\nReinicia o KOReader "
                    .. "pra atualização valer. Se algo der ruim, o "
                    .. "backup tá na pasta do plugin "
                    .. "(main.lua.bak e _meta.lua.bak).", 10)
            else
                show_info("Não consegui instalar a atualização: "
                    .. tostring(reason) .. ".\n\nA versão atual "
                    .. "continua intacta, nada quebrou.", 10)
            end
        end,
        cancel_callback = function() UIManager:close(dialog) end,
    }
    UIManager:show(dialog)
end

-- Checa e, se houver versão maior, pergunta antes de instalar.
-- Nunca aplica sem confirmação; erro aqui nunca impede abrir o
-- KoSummy nem a leitura.
function KoSummy:check_kodrop_update()
    local ok, update = pcall(find_kodrop_update)
    if not ok or not update then return false end
    if update_prompted_version == update.version then return false end
    update_prompted_version = update.version
    prompt_update(update.version, nil, function()
        return apply_kodrop_update(update)
    end)
    return true
end

---------------------------------------------------------------------------
-- Auto-atualização pelo GitHub
--
-- Ao abrir o KoSummy (com Wi-Fi já ligado) ou pelo botão no Sobre,
-- baixa o versao.json do repositório público do Constela. Se houver
-- versão maior, pergunta; baixando main.lua + _meta.lua dos URLs
-- raw, valida tamanho, assinatura "KoSummy" e versões concordando
-- (parse de texto, nunca executa o código baixado pra checar),
-- faz backup .bak, substitui conferindo a gravação e pede pra
-- reiniciar o KOReader. Falha restaura o backup. Sem Wi-Fi ou com
-- erro: silêncio na abertura, mensagem amigável no botão manual.
-- O caminho do Kodrop continua funcionando igual.
---------------------------------------------------------------------------

local GITHUB_UPDATE_URL =
    "https://raw.githubusercontent.com/megusand/constela/main/kosummy/versao.json"

local function github_update_url()
    return KoSummy._github_update_url or GITHUB_UPDATE_URL
end

-- true/false se der pra saber; nil se o KOReader não disser.
local function wifi_connected()
    if KoSummy._wifi_connected ~= nil then
        return KoSummy._wifi_connected
    end
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr and NetworkMgr.isConnected then
        local ok2, connected = pcall(function()
            return NetworkMgr:isConnected()
        end)
        if ok2 then return connected and true or false end
    end
    return nil
end

-- Busca e valida o versao.json. Devolve a atualização
-- { version, main_url, meta_url, notes } ou nil + motivo + tipo
-- ("atualizado" quando já estamos na versão mais nova).
local function fetch_github_update()
    local getter = KoSummy._http_get or http_get
    local body, err = getter(github_update_url(), 8)
    if not body then
        return nil, err or "sem resposta da rede", "erro"
    end
    local info = json and json.decode(body) or nil
    if type(info) ~= "table" or type(info.version) ~= "string"
       or not parse_version_parts(info.version) then
        return nil, "o arquivo de versão veio ilegível", "erro"
    end
    if compare_versions(info.version, PLUGIN_VERSION) ~= 1 then
        return nil, nil, "atualizado"
    end
    if type(info.mainUrl) ~= "string"
       or info.mainUrl:sub(1, 8) ~= "https://"
       or type(info.metaUrl) ~= "string"
       or info.metaUrl:sub(1, 8) ~= "https://" then
        return nil, "o arquivo de versão veio sem os endereços "
            .. "dos arquivos", "erro"
    end
    return {
        version = info.version,
        main_url = info.mainUrl,
        meta_url = info.metaUrl,
        notes = type(info.notes) == "string" and info.notes or nil,
    }
end

-- Valida o par baixado sem executar nada: tamanho mínimo,
-- assinatura "KoSummy" e versões (main, meta e anunciada)
-- concordando e maiores que a atual.
local function validate_downloaded_update(new_main, new_meta, version)
    if type(new_main) ~= "string" or #new_main <= 10000
       or type(new_meta) ~= "string" or #new_meta <= 50 then
        return nil, "os arquivos baixados vieram incompletos"
    end
    if not new_main:find("KoSummy", 1, true)
       or not new_meta:find("KoSummy", 1, true) then
        return nil, "os arquivos baixados não parecem ser do KoSummy"
    end
    local main_version = deposited_version(new_main, "main")
    local meta_version = deposited_version(new_meta, "meta")
    if not main_version or not meta_version
       or compare_versions(main_version, meta_version) ~= 0
       or compare_versions(main_version, version) ~= 0
       or compare_versions(main_version, PLUGIN_VERSION) ~= 1 then
        return nil, "as versões dos arquivos baixados não conferem"
    end
    return true
end

-- Baixa, valida e instala a atualização do GitHub.
local function install_github_update(update)
    local getter = KoSummy._http_get or http_get
    local new_main, err_main = getter(update.main_url)
    if not new_main then
        return nil, "não consegui baixar o main.lua novo ("
            .. tostring(err_main) .. ")"
    end
    local new_meta, err_meta = getter(update.meta_url)
    if not new_meta then
        return nil, "não consegui baixar o _meta.lua novo ("
            .. tostring(err_meta) .. ")"
    end
    local valid, reason = validate_downloaded_update(
        new_main, new_meta, update.version)
    if not valid then return nil, reason end
    return apply_update_contents(new_main, new_meta)
end

-- manual=true: botão "Verificar atualização" no Sobre (pode ligar
-- o Wi-Fi e sempre responde alguma coisa). manual=false: abertura
-- do KoSummy (só com Wi-Fi já ligado, silêncio se der erro).
function KoSummy:check_github_update(manual)
    local function attempt()
        local ok, update, reason, kind = pcall(fetch_github_update)
        if not ok then
            update, reason, kind = nil, tostring(update), "erro"
        end
        if not update then
            if manual then
                if kind == "atualizado" then
                    show_info("Você já tá na versão mais nova do "
                        .. "KoSummy, divo ✦ (v" .. PLUGIN_VERSION .. ")")
                else
                    show_info("Não consegui verificar a atualização "
                        .. "agora: " .. tostring(reason)
                        .. ".\n\nConfere o Wi-Fi e tenta de novo "
                        .. "daqui a pouco.")
                end
            end
            return false
        end
        if not manual
           and update_prompted_version == update.version then
            return false
        end
        update_prompted_version = update.version
        prompt_update(update.version, update.notes, function()
            local ok2, applied, why = pcall(
                install_github_update, update)
            if not ok2 then return nil, tostring(applied) end
            return applied, why
        end)
        return true
    end
    if wifi_connected() then return attempt() end
    if not manual then return false end
    -- Manual sem Wi-Fi: tenta ligar do jeito do KOReader.
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and NetworkMgr.turnOnWifiAndWaitForConnection
       and KoSummy._wifi_connected == nil then
        show_info("Ligando o Wi-Fi pra verificar a atualização…")
        local ok_call = pcall(function()
            NetworkMgr:turnOnWifiAndWaitForConnection(function()
                attempt()
            end)
        end)
        if ok_call then return true end
    end
    show_info("Sem Wi-Fi não consigo verificar a atualização, "
        .. "divo.\n\nLiga o Wi-Fi do Kindle e tenta de novo.")
    return false
end

-- Abertura: Kodrop primeiro (depósito local), GitHub depois.
function KoSummy:check_updates()
    if self:check_kodrop_update() then return true end
    return self:check_github_update(false)
end

---------------------------------------------------------------------------
-- Sincronização bidirecional Constela ⇄ KoSummy (v2.6.0)
--
-- Repo privado megusand/constela-dados, arquivo biblioteca-sync.json,
-- GitHub Contents API (ver SYNC-SPEC.md no projeto do Constela).
-- Mescla por união de ids com updatedAt maior vencendo, tombstones,
-- resenha divergente preservada em reviewAlt + conflicts. Desde a
-- v2.6.0 as capas também sincronizam: arquivo separado
-- capas/<id>.jpg no mesmo repo + book.coverSync {hash, updatedAt}
-- no JSON (ver sync_covers). A capa local nunca é apagada pela
-- mescla; cover/coverData e os campos locais de capa nunca entram
-- no payload (só coverUrl e coverSync viajam).
-- Token: arquivo kosummy-sync-token.txt depositado via Kodrop é
-- consumido pra dentro dos dados locais (fora da exportação e do
-- sync) e o depósito é apagado. Token nunca é mostrado nem logado.
---------------------------------------------------------------------------

local SYNC_URL = "https://api.github.com/repos/megusand/"
    .. "constela-dados/contents/biblioteca-sync.json"

local function deep_copy(value, seen)
    if type(value) ~= "table" then return value end
    seen = seen or {}
    if seen[value] then return seen[value] end
    local out = {}
    seen[value] = out
    for k, v in pairs(value) do
        out[deep_copy(k, seen)] = deep_copy(v, seen)
    end
    return out
end

-- JSON canônico (chaves ordenadas, compacto): serve pra comparar
-- estados (idempotência / pular PUT sem mudança), desempate
-- determinístico da mescla e montar o corpo do PUT sem depender
-- de como o rapidjson ordena chaves ou codifica tabela vazia.
-- Tabela vazia vira [] (no formato sync, vazios são listas:
-- readings/checkins/emotions/tombstones/conflicts).
local function canonical_encode(value)
    local parts = {}
    local function enc(v)
        local tv = type(v)
        if tv == "nil" then
            parts[#parts + 1] = "null"
        elseif tv == "boolean" then
            parts[#parts + 1] = tostring(v)
        elseif tv == "number" then
            if v ~= v or v == math.huge or v == -math.huge then
                parts[#parts + 1] = "null"
            elseif v == math.floor(v) and math.abs(v) < 1e15 then
                parts[#parts + 1] = string.format("%d", v)
            else
                parts[#parts + 1] = string.format("%.14g", v)
            end
        elseif tv == "string" then
            parts[#parts + 1] = '"' .. v:gsub('[%z\1-\31\\"]',
                function(c)
                    if c == '"' then return '\\"' end
                    if c == '\\' then return '\\\\' end
                    if c == '\n' then return '\\n' end
                    if c == '\r' then return '\\r' end
                    if c == '\t' then return '\\t' end
                    return string.format('\\u%04x', c:byte())
                end) .. '"'
        elseif tv == "table" then
            local n = #v
            local count, is_array = 0, true
            for k in pairs(v) do
                count = count + 1
                if type(k) ~= "number" or k < 1 or k > n
                   or k ~= math.floor(k) then
                    is_array = false
                end
            end
            if is_array and count == n then
                parts[#parts + 1] = "["
                for i = 1, n do
                    if i > 1 then parts[#parts + 1] = "," end
                    enc(v[i])
                end
                parts[#parts + 1] = "]"
            else
                local keys = {}
                for k in pairs(v) do keys[#keys + 1] = k end
                table.sort(keys, function(a, b)
                    return tostring(a) < tostring(b)
                end)
                parts[#parts + 1] = "{"
                for i, k in ipairs(keys) do
                    if i > 1 then parts[#parts + 1] = "," end
                    enc(tostring(k))
                    parts[#parts + 1] = ":"
                    enc(v[k])
                end
                parts[#parts + 1] = "}"
            end
        else
            parts[#parts + 1] = "null"
        end
    end
    enc(value)
    return table.concat(parts)
end

---------------------------------------------------------------------------
-- Base64: mime.b64/unb64 do LuaSocket quando existir (o KOReader
-- traz LuaSocket), com fallback em Lua puro testado.
---------------------------------------------------------------------------

local B64_ALPHABET =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_VALUES = {}
for i = 1, #B64_ALPHABET do
    B64_VALUES[B64_ALPHABET:sub(i, i)] = i - 1
end

local function b64_encode_pure(data)
    local parts = {}
    local n = #data
    local i = 1
    while i + 2 <= n do
        local a, b, c = data:byte(i, i + 2)
        local triple = a * 65536 + b * 256 + c
        local d1 = math.floor(triple / 262144)
        local d2 = math.floor(triple / 4096) % 64
        local d3 = math.floor(triple / 64) % 64
        local d4 = triple % 64
        parts[#parts + 1] = B64_ALPHABET:sub(d1 + 1, d1 + 1)
            .. B64_ALPHABET:sub(d2 + 1, d2 + 1)
            .. B64_ALPHABET:sub(d3 + 1, d3 + 1)
            .. B64_ALPHABET:sub(d4 + 1, d4 + 1)
        i = i + 3
    end
    local remaining = n - i + 1
    if remaining == 1 then
        local a = data:byte(i)
        local d1 = math.floor(a / 4)
        local d2 = (a % 4) * 16
        parts[#parts + 1] = B64_ALPHABET:sub(d1 + 1, d1 + 1)
            .. B64_ALPHABET:sub(d2 + 1, d2 + 1) .. "=="
    elseif remaining == 2 then
        local a, b = data:byte(i, i + 1)
        local triple = a * 65536 + b * 256
        local d1 = math.floor(triple / 262144)
        local d2 = math.floor(triple / 4096) % 64
        local d3 = math.floor(triple / 64) % 64
        parts[#parts + 1] = B64_ALPHABET:sub(d1 + 1, d1 + 1)
            .. B64_ALPHABET:sub(d2 + 1, d2 + 1)
            .. B64_ALPHABET:sub(d3 + 1, d3 + 1) .. "="
    end
    return table.concat(parts)
end

local function b64_decode_pure(text)
    local clean = tostring(text or ""):gsub("%s+", "")
    local parts = {}
    local buffer, bits = 0, 0
    for i = 1, #clean do
        local ch = clean:sub(i, i)
        if ch == "=" then break end
        local value = B64_VALUES[ch]
        if value == nil then return nil end
        buffer = buffer * 64 + value
        bits = bits + 6
        if bits >= 8 then
            bits = bits - 8
            local byte = math.floor(buffer / (2 ^ bits)) % 256
            parts[#parts + 1] = string.char(byte)
            buffer = buffer % (2 ^ bits)
        end
    end
    return table.concat(parts)
end

local function b64_encode(data)
    if not KoSummy._force_pure_b64 then
        local ok, mime = pcall(require, "mime")
        if ok and mime and mime.b64 then
            local ok2, out = pcall(mime.b64, data)
            if ok2 and type(out) == "string" and out ~= "" then
                return (out:gsub("%s+", ""))
            end
        end
    end
    return b64_encode_pure(data)
end

local function b64_decode(text)
    local clean = tostring(text or ""):gsub("%s+", "")
    if not KoSummy._force_pure_b64 then
        local ok, mime = pcall(require, "mime")
        if ok and mime and mime.unb64 then
            local ok2, out = pcall(mime.unb64, clean)
            if ok2 and type(out) == "string" then return out end
        end
    end
    return b64_decode_pure(clean)
end

---------------------------------------------------------------------------
-- Mescla (função pura, mesma lógica do Constela — ver SYNC-SPEC.md)
---------------------------------------------------------------------------

-- Carimbo comparável do item; ausente = "1970" (spec).
local function item_stamp(item)
    if type(item) == "table" then
        if type(item.updatedAt) == "string" and item.updatedAt ~= "" then
            return item.updatedAt
        end
        if type(item.createdAt) == "string" and item.createdAt ~= "" then
            return item.createdAt
        end
    end
    return "1970"
end

local function is_empty_value(v)
    return v == nil or v == ""
        or (type(v) == "table" and next(v) == nil)
end

-- Vencedor/perdedor entre dois itens de mesmo id (cópias).
-- updatedAt maior vence; empate: quem já guarda a resenha do outro
-- em reviewAlt é a mescla já resolvida e vence (convergência);
-- senão desempate determinístico pelo JSON canônico (os dois
-- aparelhos chegam no mesmo vencedor sem depender do lado).
local function pick_winner(local_item, remote_item)
    local ls, rs = item_stamp(local_item), item_stamp(remote_item)
    if ls ~= rs then
        if ls > rs then return local_item, remote_item end
        return remote_item, local_item
    end
    if type(local_item.review) == "string"
       and type(remote_item.review) == "string"
       and local_item.review ~= remote_item.review then
        if local_item.reviewAlt == remote_item.review then
            return local_item, remote_item
        end
        if remote_item.reviewAlt == local_item.review then
            return remote_item, local_item
        end
    end
    if canonical_encode(local_item) >= canonical_encode(remote_item) then
        return local_item, remote_item
    end
    return remote_item, local_item
end

-- Preenche campo vazio do vencedor com o do perdedor (coverUrl e
-- campos que um lado não edita: resenha/emoções no Kindle).
local function fill_empty(winner, loser, field)
    if is_empty_value(winner[field])
       and not is_empty_value(loser[field]) then
        winner[field] = deep_copy(loser[field])
    end
end


-- Campos conhecidos de cada item; o resto é campo desconhecido
-- (veio de uma versão mais nova do outro lado) e é preservado
-- mesmo quando o vencedor é o outro item (spec).
local KNOWN_FIELDS = {
    book = { id=true, title=true, author=true, publisher=true,
        year=true, pages=true, genre=true, language=true,
        format=true, kind=true, series=true, seriesOrder=true,
        shelf=true, notes=true, coverUrl=true, updatedAt=true,
        createdAt=true, readings=true, checkins=true,
        autoRegistered=true, pagesSource=true, cover=true,
        coverData=true, coverSource=true, needsCover=true,
        coverSync=true, coverBaseHash=true, coverLocalHash=true,
        coverLocalUpdatedAt=true },
    reading = { id=true, bookId=true, status=true, isReread=true,
        start=true, ["end"]=true, startYear=true, startMonth=true,
        startDay=true, endYear=true, endMonth=true, endDay=true,
        seal=true, review=true, reviewAlt=true, emotions=true,
        progressPage=true, progressPercent=true,
        progressTotalPages=true, progressUpdatedAt=true,
        updatedAt=true, createdAt=true },
    checkin = { id=true, bookId=true, readingId=true, date=true,
        page=true, percent=true, comment=true, note=true,
        emotions=true, createdAt=true, updatedAt=true },
    emotion = { id=true, name=true, group=true, groupName=true,
        isCustom=true, updatedAt=true, createdAt=true },
}

local function fill_unknown_fields(winner, loser, kind)
    local known = KNOWN_FIELDS[kind] or {}
    for k, v in pairs(loser) do
        if not known[k] and winner[k] == nil then
            winner[k] = deep_copy(v)
        end
    end
end

local function merge_reading(local_r, remote_r, book, ctx)
    local winner, loser = pick_winner(local_r, remote_r)
    local result = winner
    result.id = local_r.id -- representação local do id (fileMap etc.)
    fill_unknown_fields(result, loser, "reading")
    fill_empty(result, loser, "bookId")
    -- Resenha: o Kindle não tem editor de resenha, então resenha
    -- vazia nunca é exclusão intencional — preenche com a do outro
    -- lado em vez de apagar (é o "um não apaga o outro" do Gus).
    fill_empty(result, loser, "review")
    fill_empty(result, loser, "emotions")
    fill_empty(result, loser, "start")
    fill_empty(result, loser, "end")
    -- Progresso: lendo nos dois lados, vale o maior (spec).
    if local_r.status == "lendo" and remote_r.status == "lendo" then
        local lp = as_number(local_r.progressPage)
        local rp = as_number(remote_r.progressPage)
        if lp and rp and lp ~= rp then
            local further = lp > rp and local_r or remote_r
            result.progressPage = math.max(lp, rp)
            if as_number(further.progressTotalPages) then
                result.progressTotalPages = further.progressTotalPages
            end
        elseif lp or rp then
            result.progressPage = lp or rp
        end
        local lpc = as_number(local_r.progressPercent)
        local rpc = as_number(remote_r.progressPercent)
        if lpc and rpc then
            result.progressPercent = math.max(lpc, rpc)
        elseif lpc or rpc then
            result.progressPercent = lpc or rpc
        end
    end
    -- Resenha divergente dos dois lados desde o último sync:
    -- vence a mais recente, a outra fica em reviewAlt + conflicts.
    local lr = type(local_r.review) == "string" and local_r.review or ""
    local rr = type(remote_r.review) == "string" and remote_r.review or ""
    if lr ~= "" and rr ~= "" and lr ~= rr
       and item_stamp(local_r) > ctx.last_sync_at
       and item_stamp(remote_r) > ctx.last_sync_at
       and result.reviewAlt ~= loser.review then
        result.reviewAlt = loser.review
        local conflict = {
            kind = "reading",
            id = result.id,
            bookId = book and book.id or result.bookId,
            title = book and book.title or "",
            keptAt = item_stamp(winner),
            otherReview = loser.review,
            at = ctx.now,
        }
        local duplicate = false
        for _, existing in ipairs(ctx.conflicts) do
            if existing.kind == "reading"
               and tostring(existing.id) == tostring(conflict.id)
               and existing.otherReview == conflict.otherReview
               and existing.keptAt == conflict.keptAt then
                duplicate = true
                break
            end
        end
        if not duplicate then
            ctx.conflicts[#ctx.conflicts + 1] = conflict
            ctx.new_conflicts[#ctx.new_conflicts + 1] = conflict
        end
    end
    -- reviewAlt antigo do perdedor não se perde; reviewAlt igual à
    -- resenha atual é resíduo e sai.
    if is_empty_value(result.reviewAlt)
       and not is_empty_value(loser.reviewAlt)
       and loser.reviewAlt ~= result.review then
        result.reviewAlt = loser.reviewAlt
    end
    if result.reviewAlt ~= nil and result.reviewAlt == result.review then
        result.reviewAlt = nil
    end
    return result
end

local function merge_checkin(local_c, remote_c)
    local winner, loser = pick_winner(local_c, remote_c)
    local result = winner
    result.id = local_c.id
    fill_unknown_fields(result, loser, "checkin")
    fill_empty(result, loser, "bookId")
    fill_empty(result, loser, "readingId")
    -- comment (KoSummy) e note (spec) são o mesmo campo: normaliza
    -- pra exibição sem apagar o campo que veio do outro lado.
    if is_empty_value(result.comment) then
        if not is_empty_value(result.note) then
            result.comment = result.note
        elseif not is_empty_value(loser.comment) then
            result.comment = loser.comment
        elseif not is_empty_value(loser.note) then
            result.comment = loser.note
        end
    end
    fill_empty(result, loser, "emotions")
    return result
end

-- União por id (string) preservando a ordem local e acrescentando
-- os só-remotos no fim. merge_fn(local, remote) ou nil p/ vencedor
-- simples. Itens já vêm como cópias.
local function merge_by_id(local_list, remote_list, merge_fn)
    local result = {}
    local remote_by_id = {}
    for _, item in ipairs(remote_list or {}) do
        if type(item) == "table" and item.id ~= nil then
            remote_by_id[tostring(item.id)] = item
        end
    end
    local seen = {}
    for _, item in ipairs(local_list or {}) do
        if type(item) == "table" and item.id ~= nil then
            local key = tostring(item.id)
            seen[key] = true
            local remote_item = remote_by_id[key]
            if remote_item then
                if merge_fn then
                    result[#result + 1] = merge_fn(item, remote_item)
                else
                    local winner = pick_winner(item, remote_item)
                    winner.id = item.id
                    result[#result + 1] = winner
                end
            else
                result[#result + 1] = item
            end
        elseif type(item) == "table" then
            result[#result + 1] = item
        end
    end
    for _, item in ipairs(remote_list or {}) do
        if type(item) == "table" and item.id ~= nil
           and not seen[tostring(item.id)] then
            result[#result + 1] = item
        elseif type(item) == "table" and item.id == nil then
            result[#result + 1] = item
        end
    end
    return result
end

-- Fora do payload do sync: capa local e campos locais de capa.
-- coverSync FICA (é o registro da capa no repo), normalizado.
local function strip_local_cover_fields(book)
    book.cover = nil
    book.coverData = nil
    book.coverSource = nil
    book.needsCover = nil
    book.coverBaseHash = nil
    book.coverLocalHash = nil
    book.coverLocalUpdatedAt = nil
    book.coverSync = valid_cover_sync(book.coverSync)
    return book
end

local function merge_book(local_b, remote_b, ctx)
    local local_readings = local_b.readings or {}
    local remote_readings = remote_b.readings or {}
    local local_checkins = local_b.checkins or {}
    local remote_checkins = remote_b.checkins or {}
    local_b.readings, local_b.checkins = nil, nil
    remote_b.readings, remote_b.checkins = nil, nil
    strip_local_cover_fields(local_b)
    strip_local_cover_fields(remote_b)
    -- coverSync tem mescla própria (updatedAt maior, empate hash
    -- maior, ausência nunca apaga) e não influencia quem vence o
    -- livro: sai antes do pick_winner e volta no resultado.
    local merged_cover_sync = pick_cover_sync(local_b.coverSync,
                                              remote_b.coverSync)
    local_b.coverSync, remote_b.coverSync = nil, nil
    local winner, loser = pick_winner(local_b, remote_b)
    local result = winner
    result.id = local_b.id
    result.coverSync = merged_cover_sync
    fill_unknown_fields(result, loser, "book")
    fill_empty(result, loser, "coverUrl")
    result.readings = merge_by_id(local_readings, remote_readings,
        function(l, r) return merge_reading(l, r, result, ctx) end)
    result.checkins = merge_by_id(local_checkins, remote_checkins,
        merge_checkin)
    -- Check-in só de um lado também normaliza note -> comment.
    for _, checkin in ipairs(result.checkins) do
        if is_empty_value(checkin.comment)
           and not is_empty_value(checkin.note) then
            checkin.comment = checkin.note
        end
    end
    return result
end

local function merge_tombstones(local_list, remote_list)
    local result, by_key = {}, {}
    local function add(tomb)
        if type(tomb) ~= "table" or tomb.kind == nil
           or tomb.id == nil then
            return
        end
        local key = tostring(tomb.kind) .. "|" .. tostring(tomb.id)
        local existing = by_key[key]
        if not existing then
            by_key[key] = tomb
            result[#result + 1] = tomb
        elseif tostring(tomb.deletedAt or "")
               > tostring(existing.deletedAt or "") then
            for i, item in ipairs(result) do
                if item == existing then result[i] = tomb break end
            end
            by_key[key] = tomb
        end
    end
    for _, tomb in ipairs(local_list or {}) do add(tomb) end
    for _, tomb in ipairs(remote_list or {}) do add(tomb) end
    return result
end

local function merge_conflicts(local_list, remote_list)
    local result, seen = {}, {}
    local function add(conflict)
        if type(conflict) ~= "table" then return end
        local key = canonical_encode(conflict)
        if not seen[key] then
            seen[key] = true
            result[#result + 1] = conflict
        end
    end
    for _, conflict in ipairs(local_list or {}) do add(conflict) end
    for _, conflict in ipairs(remote_list or {}) do add(conflict) end
    return result
end

local function manual_day_key(day)
    if type(day) == "table" then
        local value = day.date or day.day or day.value
        if value ~= nil then return "d|" .. tostring(value) end
        return "j|" .. canonical_encode(day)
    end
    return "d|" .. tostring(day)
end

local function merge_manual_days(local_list, remote_list)
    local result, by_key = {}, {}
    local function add(day)
        local key = manual_day_key(day)
        local existing = by_key[key]
        if not existing then
            by_key[key] = day
            result[#result + 1] = day
        elseif type(day) == "table" and type(existing) == "table"
               and item_stamp(day) > item_stamp(existing) then
            for i, item in ipairs(result) do
                if item == existing then result[i] = day break end
            end
            by_key[key] = day
        end
    end
    for _, day in ipairs(local_list or {}) do add(day) end
    for _, day in ipairs(remote_list or {}) do add(day) end
    return result
end

-- Aplica tombstones ao estado mesclado. Item com updatedAt maior
-- que o deletedAt volta (spec). Livro/leitura com filho editado
-- DEPOIS da exclusão também volta, com updatedAt promovido ao do
-- filho — assim o outro lado, mesmo aplicando a regra literal,
-- enxerga item mais novo que o tombstone e converge em vez de
-- ficar apagando e ressuscitando a cada sync.
local function apply_tombstones(state)
    local book_tombs, reading_tombs, checkin_tombs = {}, {}, {}
    for _, tomb in ipairs(state.tombstones or {}) do
        local deleted = tostring(tomb.deletedAt or "")
        local map = tomb.kind == "book" and book_tombs
            or tomb.kind == "reading" and reading_tombs
            or tomb.kind == "checkin" and checkin_tombs or nil
        if map then
            local key = tostring(tomb.id)
            if not map[key] or deleted > map[key] then
                map[key] = deleted
            end
        end
    end
    local books = {}
    for _, book in ipairs(state.books or {}) do
        local deleted = book_tombs[tostring(book.id)]
        local keep = true
        if deleted and deleted >= item_stamp(book) then
            local child_newest = nil
            for _, reading in ipairs(book.readings or {}) do
                local s = item_stamp(reading)
                if s > deleted and (not child_newest or s > child_newest) then
                    child_newest = s
                end
            end
            for _, checkin in ipairs(book.checkins or {}) do
                local s = item_stamp(checkin)
                if s > deleted and (not child_newest or s > child_newest) then
                    child_newest = s
                end
            end
            if child_newest then
                book.updatedAt = child_newest
            else
                keep = false
            end
        end
        if keep then
            local checkins = {}
            for _, checkin in ipairs(book.checkins or {}) do
                local cdel = checkin_tombs[tostring(checkin.id)]
                if not (cdel and cdel >= item_stamp(checkin)) then
                    checkins[#checkins + 1] = checkin
                end
            end
            book.checkins = checkins
            local readings = {}
            for _, reading in ipairs(book.readings or {}) do
                local rdel = reading_tombs[tostring(reading.id)]
                local keep_reading = true
                if rdel and rdel >= item_stamp(reading) then
                    local child_newest = nil
                    for _, checkin in ipairs(checkins) do
                        if tostring(checkin.readingId)
                           == tostring(reading.id) then
                            local s = item_stamp(checkin)
                            if s > rdel and (not child_newest
                                             or s > child_newest) then
                                child_newest = s
                            end
                        end
                    end
                    if child_newest then
                        reading.updatedAt = child_newest
                    else
                        keep_reading = false
                    end
                end
                if keep_reading then
                    readings[#readings + 1] = reading
                end
            end
            book.readings = readings
            books[#books + 1] = book
        end
    end
    state.books = books
    return state
end

-- Mescla pura: não muta as entradas. opts: lastSyncAt, now.
-- Devolve estado mesclado + relatório { new_conflicts }.
local function merge_sync(local_state, remote_state, opts)
    opts = opts or {}
    local local_copy = deep_copy(local_state or {})
    local remote_copy = deep_copy(remote_state or {})
    local ctx = {
        last_sync_at = type(opts.lastSyncAt) == "string"
            and opts.lastSyncAt or "1970",
        now = opts.now or now_iso(),
        conflicts = merge_conflicts(local_copy.conflicts,
                                    remote_copy.conflicts),
        new_conflicts = {},
    }
    -- Livros só-remotos também perdem capa local/base64 se o outro
    -- lado mandar por engano; coverUrl fica.
    for _, book in ipairs(local_copy.books or {}) do
        if type(book) == "table" then strip_local_cover_fields(book) end
    end
    for _, book in ipairs(remote_copy.books or {}) do
        if type(book) == "table" then strip_local_cover_fields(book) end
    end
    local merged = {
        books = merge_by_id(local_copy.books, remote_copy.books,
            function(l, r) return merge_book(l, r, ctx) end),
        emotions = merge_by_id(local_copy.emotions,
            remote_copy.emotions, function(l, r)
                local winner, loser = pick_winner(l, r)
                winner.id = l.id
                fill_unknown_fields(winner, loser, "emotion")
                fill_empty(winner, loser, "group")
                fill_empty(winner, loser, "name")
                return winner
            end),
        manualDays = merge_manual_days(local_copy.manualDays,
                                       remote_copy.manualDays),
        tombstones = merge_tombstones(local_copy.tombstones,
                                      remote_copy.tombstones),
        conflicts = ctx.conflicts,
    }
    apply_tombstones(merged)
    return merged, { new_conflicts = ctx.new_conflicts }
end

-- Estado local no formato sync (sem capa local, sem token, sem
-- comentários/changes/fileMap — isso é só do Kindle).
local function build_sync_state(data)
    local books = deep_copy(data.books or {})
    for _, book in ipairs(books) do
        if type(book) == "table" then strip_local_cover_fields(book) end
    end
    return {
        books = books,
        emotions = deep_copy(data.emotions or {}),
        manualDays = deep_copy(data.manualDays or {}),
        tombstones = deep_copy(data.tombstones or {}),
        conflicts = deep_copy(data.conflicts or {}),
    }
end

-- Aplica o estado mesclado aos dados locais preservando o que é
-- só do Kindle: capas locais (capas/<id>.jpg continuam), token,
-- comentários, changes, fileMap, settings. Livro novo vindo do
-- sync sem capa local fica com placeholder + needsCover, e o
-- coverUrl dele fica guardado.
-- cover_updates (opcional): campos locais de capa decididos pela
-- fase de capas do sync (base/cache atualizados, capa baixada);
-- valor false limpa o campo. Vencem a preservação do estado antigo.
function EspacoLeituras:apply_merged_state(merged, cover_updates)
    local local_cover = {}
    for _, book in ipairs(self.data.books or {}) do
        local_cover[tostring(book.id)] = {
            cover = book.cover,
            coverSource = book.coverSource,
            needsCover = book.needsCover,
            coverBaseHash = book.coverBaseHash,
            coverLocalHash = book.coverLocalHash,
            coverLocalUpdatedAt = book.coverLocalUpdatedAt,
        }
    end
    for _, book in ipairs(merged.books or {}) do
        local info = local_cover[tostring(book.id)]
        if info and info.cover and not info.needsCover then
            book.cover = info.cover
            book.coverSource = info.coverSource
            book.needsCover = nil
        else
            if info and info.cover then
                book.cover = info.cover
                book.coverSource = info.coverSource
            end
            local path = find_cover_file(book)
            if path then
                local ext = path:match("%.(%w+)$") or "jpg"
                book.cover = "capas/" .. tostring(book.id) .. "." .. ext
                book.needsCover = nil
            else
                book.needsCover = true
            end
        end
        -- Campos locais de capa sobrevivem à mescla como a capa.
        if info then
            book.coverBaseHash = info.coverBaseHash
            book.coverLocalHash = info.coverLocalHash
            book.coverLocalUpdatedAt = info.coverLocalUpdatedAt
        end
        local update = cover_updates
            and cover_updates[tostring(book.id)]
        if update then
            for field, value in pairs(update) do
                if value == false then
                    book[field] = nil
                else
                    book[field] = value
                end
            end
        end
        if type(book.readings) ~= "table" then book.readings = {} end
        if type(book.checkins) ~= "table" then book.checkins = {} end
    end
    self.data.books = merged.books or {}
    self.data.emotions = merged.emotions or {}
    self.data.manualDays = merged.manualDays or {}
    self.data.tombstones = merged.tombstones or {}
    self.data.conflicts = merged.conflicts or {}
end

---------------------------------------------------------------------------
-- Token depositado via Kodrop
---------------------------------------------------------------------------

local function token_search_dirs()
    if type(KoSummy._token_search_dirs) == "table" then
        return KoSummy._token_search_dirs
    end
    local dirs, seen = {}, {}
    local function add(dir)
        if dir and not seen[dir] then
            seen[dir] = true
            dirs[#dirs + 1] = dir
        end
    end
    add("/mnt/us/documents")
    add("/mnt/us/documents/kodrop")
    add("/mnt/us/kodrop")
    add("/mnt/us")
    add(effective_plugin_dir())
    for _, dir in ipairs(update_search_dirs()) do add(dir) end
    return dirs
end

-- Procura kosummy-sync-token.txt depositado; achando, guarda nos
-- dados locais (fora da exportação/sync) e apaga o depósito.
-- Devolve true se consumiu um token novo.
function EspacoLeituras:consume_token_deposit()
    self:load_data()
    for _, dir in ipairs(token_search_dirs()) do
        local path = dir .. "/kosummy-sync-token.txt"
        local content = read_file(path)
        if content then
            local token = content:match("(%S+)")
            if token and #token >= 10 then
                self.data.syncToken = token
                if self:save_data() then
                    if not os.remove(path) then
                        os.rename(path, path .. ".guardado")
                    end
                    return true
                end
                -- Não salvou: mantém o depósito pra tentar de novo.
                self.data.syncToken = nil
                return false
            end
            -- Arquivo vazio/ilegível: não apaga, não guarda nada,
            -- mas continua procurando nos outros lugares.
        end
    end
    return false
end

---------------------------------------------------------------------------
-- Rede + fluxo de sincronização
---------------------------------------------------------------------------

-- Requisição HTTPS genérica. Devolve código, corpo ou nil + erro.
-- Mockável nos testes via KoSummy._sync_http(method,url,headers,body).
local function sync_http_request(method, url, headers, body, timeout)
    if KoSummy._sync_http then
        return KoSummy._sync_http(method, url, headers, body, timeout)
    end
    local ok, https = pcall(require, "ssl.https")
    if not ok or not https then
        return nil, "este KOReader não conseguiu abrir conexão segura (https)"
    end
    local ok_ltn, ltn12 = pcall(require, "ltn12")
    if not ok_ltn or not ltn12 then
        return nil, "biblioteca de rede indisponível neste KOReader"
    end
    https.TIMEOUT = timeout or 20
    local chunks = {}
    local ok_req, result, code = pcall(https.request, {
        url = url,
        method = method,
        headers = headers,
        source = body and ltn12.source.string(body) or nil,
        sink = ltn12.sink.table(chunks),
        redirect = false,
    })
    if not ok_req then
        return nil, "falha de rede: " .. tostring(result)
    end
    if result == nil then
        return nil, "sem resposta da rede — o Wi-Fi tá ligado? ("
            .. tostring(code) .. ")"
    end
    return tonumber(code) or 0, table.concat(chunks)
end

local function sync_headers(token, body)
    local headers = {
        ["Authorization"] = "Bearer " .. token,
        ["Accept"] = "application/vnd.github+json",
        ["User-Agent"] = "KoSummy (Kindle; KOReader)",
        ["X-GitHub-Api-Version"] = "2022-11-28",
    }
    if body then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body)
    end
    return headers
end

local function github_error_message(code, body)
    local detail = nil
    if type(body) == "string" and body ~= "" then
        local decoded = json and json.decode(body) or nil
        if type(decoded) == "table"
           and type(decoded.message) == "string" then
            detail = decoded.message
        end
    end
    if code == 401 or code == 403 then
        return "o GitHub recusou o token (código " .. code .. "). "
            .. "Ele pode ter vencido ou estar sem permissão de "
            .. "leitura/escrita no repositório de dados. Deposita "
            .. "um token novo pelo Kodrop que eu troco o guardado."
    end
    if code == 404 then
        return "o GitHub não achou o repositório de dados (404). "
            .. "Confere se o token é só pro repositório "
            .. "constela-dados, com Contents: leitura e escrita."
    end
    local msg = "o GitHub respondeu com código " .. tostring(code)
    if detail then msg = msg .. " (" .. detail .. ")" end
    return msg .. ". Tenta de novo daqui a pouco."
end

---------------------------------------------------------------------------
-- Fase de capas do sync (v2.6.0), depois da mescla e antes do PUT
-- final do biblioteca-sync.json (coverSync novo viaja no mesmo PUT).
--
-- Por livro: localHash = FNV-1a dos bytes da capa local JPEG
-- (coverLocalHash é cache: com cache presente e arquivo .jpg, não
-- relê os 287 arquivos a cada sync; capa trocada na mão via Kodrop
-- por cima de uma já cacheada só é percebida se baixar por link,
-- extrair de novo ou apagar o cache — limitação conhecida).
-- base = coverBaseHash (última capa em comum com o repo),
-- remote = book.coverSync já mesclado.
--   localHash == remote.hash        -> em dia, base = localHash
--   upload   se localHash e (!remote ou localHash ~= remote.hash)
--            e (localHash ~= base ou !remote)
--            e o remoto não venceu o conflito
--   download se remote e remote.hash ~= base
--            e remote.hash ~= localHash
--            e (sem capa local ou o remoto venceu o conflito)
--   remoto vence o conflito se remote.hash ~= base e
--            remote.updatedAt > (coverLocalUpdatedAt ou
--            book.updatedAt ou "")
-- Só sobe JPEG válido de até 2 MB (PNG/inválida/grande demais é
-- ignorada e contada; sem conversão nem redimensionamento — a capa
-- existente já é ~240x360/360x540). Até 5 uploads + 5 downloads
-- por sincronização manual, lendo primeiro (última reading), depois
-- book.updatedAt mais recente; o resto fica pra próxima. Falha de
-- rede numa capa pula e conta, sem quebrar o sync de dados e sem
-- marcar coverSync/base daquela capa. Download nunca apaga a capa
-- local se falhar ou o arquivo não existir (404 pula).
-- Devolve relatório + updates de campos locais por id (pra
-- apply_merged_state; false limpa o campo).
---------------------------------------------------------------------------

local function cover_file_size(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    return size
end

-- Estado da capa local de um livro mesclado, usando o info local
-- (cover/campos locais de antes da mescla).
local function local_cover_state(book, info, allow_hash)
    local probe = { id = book.id, cover = info and info.cover or nil }
    local path = find_cover_file(probe)
    if not path then return { has_cover = false } end
    local state = { has_cover = true, path = path }
    local size = cover_file_size(path)
    if size and size > COVER_UPLOAD_MAX_BYTES then
        state.unusable = true -- grande demais pra subir
        return state
    end
    local cache = info and valid_cover_hash(info.coverLocalHash)
    if cache and path:lower():sub(-4) == ".jpg" then
        state.hash = cache -- bytes lidos só se for subir mesmo
        return state
    end
    local content = read_file(path)
    if not content then
        state.unusable = true
        return state
    end
    if #content > COVER_UPLOAD_MAX_BYTES
       or validate_cover_image(content) ~= "jpg" then
        -- PNG local não sobe como .jpg (sem conversão simples e
        -- segura no KOReader); inválida/pequena demais idem.
        state.unusable = true
        return state
    end
    state.hash = fnv1a_hex(content)
    state.bytes = content
    state.cache_update = state.hash
    return state
end

local function cover_upload(book, candidate, token, now, updates)
    local bytes = candidate.bytes or read_file(candidate.path)
    if not bytes or #bytes > COVER_UPLOAD_MAX_BYTES
       or validate_cover_image(bytes) ~= "jpg" then
        return false
    end
    -- O cache pode estar velho (arquivo trocado na mão): quem sobe
    -- é o hash dos bytes reais, não o presumido na decisão.
    local hash = fnv1a_hex(bytes)
    local update = updates[tostring(book.id)] or {}
    updates[tostring(book.id)] = update
    update.coverLocalHash = hash
    local remote = valid_cover_sync(book.coverSync)
    if remote and remote.hash == hash then
        update.coverBaseHash = hash -- já estava lá, nada a subir
        return "already"
    end
    local url = cover_sync_url(book.id)
    for attempt = 1, 2 do
        local code, body = sync_http_request(
            "GET", url, sync_headers(token), nil, 15)
        local sha = nil
        if code == 200 then
            local envelope = json and json.decode(body or "") or nil
            if type(envelope) ~= "table"
               or type(envelope.sha) ~= "string" then
                return false
            end
            sha = envelope.sha
        elseif code ~= 404 then
            return false
        end
        local put_body = canonical_encode({
            message = "KoSummy capa " .. tostring(book.id)
                .. " " .. now,
            content = b64_encode(bytes),
            sha = sha,
        })
        local put_code = sync_http_request(
            "PUT", url, sync_headers(token, put_body), put_body, 15)
        if put_code == 200 or put_code == 201 then
            book.coverSync = { hash = hash, updatedAt = now }
            update.coverBaseHash = hash
            return true
        elseif (put_code == 409 or put_code == 422)
               and attempt == 1 then
            -- Alguém subiu a mesma capa no meio: relê o sha e
            -- tenta uma vez mais.
        else
            return false
        end
    end
    return false
end

local function cover_download(book, token, updates)
    local remote = valid_cover_sync(book.coverSync)
    if not remote then return false end
    local code, body = sync_http_request(
        "GET", cover_sync_url(book.id), sync_headers(token), nil, 15)
    if code ~= 200 then return false end -- 404 inclusive: pula
    local envelope = json and json.decode(body or "") or nil
    if type(envelope) ~= "table" then return false end
    local bytes = nil
    if type(envelope.content) == "string"
       and envelope.content ~= "" then
        bytes = b64_decode(envelope.content)
    elseif type(envelope.download_url) == "string" then
        local dl_code, dl_body = sync_http_request(
            "GET", envelope.download_url, sync_headers(token), nil, 15)
        if dl_code == 200 then bytes = dl_body end
    end
    if not bytes or validate_cover_image(bytes) ~= "jpg" then
        return false
    end
    -- Arquivo no repo tem que ser a capa que o coverSync anuncia;
    -- senão não sobrescreve a capa local com outra coisa.
    if fnv1a_hex(bytes) ~= remote.hash then return false end
    local filename = tostring(book.id) .. ".jpg"
    local written = nil
    for _, dir in ipairs(cover_write_dirs()) do
        ensure_dir(dir)
        local path = dir .. "/" .. filename
        if write_file(path, bytes) then
            written = path
            break
        end
    end
    if not written then return false end
    -- Uma capa velha num caminho procurado antes do gravado
    -- esconderia a nova: remove as sombras (a substituição é o
    -- objetivo do download; se não der pra apagar, fica a velha
    -- na tela até a próxima troca manual).
    local probe = { id = book.id, cover = "capas/" .. filename }
    for _, path in ipairs(cover_search_paths(probe)) do
        if path == written then break end
        if file_exists(path) then os.remove(path) end
    end
    local update = updates[tostring(book.id)] or {}
    updates[tostring(book.id)] = update
    update.cover = "capas/" .. filename
    update.coverSource = "sync"
    update.needsCover = false
    update.coverBaseHash = remote.hash
    update.coverLocalHash = remote.hash
    update.coverLocalUpdatedAt = remote.updatedAt
    return true
end

local function sync_covers(merged, local_info, token, now, opts)
    local report = { uploaded = 0, downloaded = 0, remaining = 0,
                     ignored = 0, failed = 0 }
    local updates = {}
    local candidates = {}
    local cover_limit = (opts and opts.cover_limit)
        or COVER_SYNC_LIMIT
    -- Prioridade ANTES de hashear: lendo primeiro, recentes depois.
    -- Assim o orçamento de hash vai pras capas que importam e o
    -- resto nem é lido nesta sincronização (nunca travar a tela).
    local ordered = {}
    for _, book in ipairs(merged.books or {}) do
        ordered[#ordered + 1] = book
    end
    table.sort(ordered, function(a, b)
        local ra, rb = latest_reading(a), latest_reading(b)
        local la = ra ~= nil and ra.status == "lendo"
        local lb = rb ~= nil and rb.status == "lendo"
        if la ~= lb then return la end
        local ua, ub = a.updatedAt or "", b.updatedAt or ""
        if ua ~= ub then return ua > ub end
        return tostring(a.id) < tostring(b.id)
    end)
    local hashed = 0
    for _, book in ipairs(ordered) do
        local info = local_info[tostring(book.id)]
        local local_state = local_cover_state(
            book, info, hashed < COVER_HASH_BUDGET)
        if local_state.cache_update then hashed = hashed + 1 end
        if local_state.deferred then
            report.remaining = report.remaining + 1
        else
        local remote = valid_cover_sync(book.coverSync)
        local base = info and valid_cover_hash(info.coverBaseHash)
        local local_hash = local_state.hash
        local local_stamp = (info and info.coverLocalUpdatedAt)
            or book.updatedAt or ""
        local remote_won = remote ~= nil and remote.hash ~= base
            and remote.updatedAt > local_stamp
        local action = nil
        if local_hash and remote and local_hash == remote.hash then
            if base ~= local_hash then
                local update = updates[tostring(book.id)] or {}
                updates[tostring(book.id)] = update
                update.coverBaseHash = local_hash
            end
        elseif local_hash
               and (not remote or local_hash ~= remote.hash)
               and (local_hash ~= base or not remote)
               and not remote_won then
            action = "upload"
        elseif remote and remote.hash ~= base
               and remote.hash ~= local_hash
               and (not local_state.has_cover or remote_won) then
            action = "download"
        end
        if local_state.cache_update
           and (not info
                or info.coverLocalHash ~= local_state.cache_update)
           and action ~= "download" then
            local update = updates[tostring(book.id)] or {}
            updates[tostring(book.id)] = update
            update.coverLocalHash = local_state.cache_update
        end
        if action then
            local reading = latest_reading(book)
            candidates[#candidates + 1] = {
                book = book, action = action,
                path = local_state.path, bytes = local_state.bytes,
                lendo = reading ~= nil
                    and reading.status == "lendo",
                updated = book.updatedAt or "",
            }
        elseif local_state.unusable and not remote_won then
            report.ignored = report.ignored + 1
        end
        end
    end
    -- Lendo primeiro, depois book.updatedAt mais recente.
    table.sort(candidates, function(a, b)
        if a.lendo ~= b.lendo then return a.lendo end
        if a.updated ~= b.updated then return a.updated > b.updated end
        return tostring(a.book.id) < tostring(b.book.id)
    end)
    local uploads, downloads = 0, 0
    for _, candidate in ipairs(candidates) do
        if candidate.action == "upload" then
            if uploads >= cover_limit then
                report.remaining = report.remaining + 1
            else
                uploads = uploads + 1
                local ok = cover_upload(candidate.book, candidate,
                                        token, now, updates)
                if ok == true then
                    report.uploaded = report.uploaded + 1
                elseif ok ~= "already" then
                    report.failed = report.failed + 1
                end
            end
        else
            if downloads >= cover_limit then
                report.remaining = report.remaining + 1
            else
                downloads = downloads + 1
                if cover_download(candidate.book, token, updates) then
                    report.downloaded = report.downloaded + 1
                else
                    report.failed = report.failed + 1
                end
            end
        end
    end
    return report, updates
end

local function sync_comparable(state)
    return {
        books = state.books or {},
        emotions = state.emotions or {},
        manualDays = state.manualDays or {},
        tombstones = state.tombstones or {},
        conflicts = state.conflicts or {},
    }
end

-- Núcleo bloqueante do sync (GET → mescla → PUT, retry 409/422).
-- Devolve true + relatório ou false + mensagem amigável.
function EspacoLeituras:do_sync(opts)
    local token = self.data.syncToken
    local local_state = build_sync_state(self.data)
    local local_ids = {}
    for _, book in ipairs(local_state.books) do
        local_ids[tostring(book.id)] = true
    end
    -- Info local de capa (antes da mescla tirar os campos locais):
    -- a fase de capas decide com ela e o apply preserva/atualiza.
    local local_cover_info = {}
    for _, book in ipairs(self.data.books or {}) do
        local_cover_info[tostring(book.id)] = {
            cover = book.cover,
            coverBaseHash = book.coverBaseHash,
            coverLocalHash = book.coverLocalHash,
            coverLocalUpdatedAt = book.coverLocalUpdatedAt,
        }
    end
    local last_error = nil
    for _ = 1, 3 do
        local code, body = sync_http_request(
            "GET", SYNC_URL, sync_headers(token), nil)
        if not code then
            return false, tostring(body)
        end
        local remote_state, sha = nil, nil
        if code == 404 then
            remote_state = { books = {}, emotions = {},
                             manualDays = {}, tombstones = {},
                             conflicts = {} }
        elseif code == 200 then
            local envelope = json and json.decode(body or "") or nil
            if type(envelope) ~= "table"
               or type(envelope.content) ~= "string" then
                return false, "a resposta do GitHub veio ilegível. "
                    .. "Nada foi alterado, tenta de novo daqui a pouco."
            end
            sha = envelope.sha
            local raw = nil
            if envelope.content ~= "" then
                raw = b64_decode(envelope.content)
            elseif type(envelope.download_url) == "string" then
                -- Arquivo grande (>1 MB): a Contents API não manda
                -- o conteúdo inline, só o endereço pra baixar.
                local dl_code, dl_body = sync_http_request(
                    "GET", envelope.download_url,
                    sync_headers(token), nil)
                if dl_code == 200 then raw = dl_body end
            end
            local decoded = raw and json and json.decode(raw) or nil
            if type(decoded) ~= "table"
               or type(decoded.books) ~= "table" then
                return false, "o arquivo de sincronização no GitHub "
                    .. "veio ilegível. Nada foi alterado — avisa a "
                    .. "Summy antes de tentar de novo, divo."
            end
            remote_state = sync_comparable(decoded)
        else
            return false, github_error_message(code, body)
        end
        local synced_at = now_iso()
        local merged, report = merge_sync(local_state, remote_state, {
            lastSyncAt = self.data.lastSyncAt,
            now = synced_at,
        })
        -- Capas depois da mescla e antes do PUT final: coverSync
        -- novo viaja no mesmo PUT; falha numa capa não quebra os
        -- dados (só conta no relatório).
        -- Capas SÓ no sync manual: na automática (abertura) elas
        -- bloqueavam a tela por minutos (hash + dezenas de
        -- requisições sequenciais). Dados sempre sincronizam.
        local covers = { uploaded = 0, downloaded = 0,
                         remaining = 0, ignored = 0, failed = 0 }
        local cover_updates = {}
        if opts and opts.covers then
            covers, cover_updates = sync_covers(
                merged, local_cover_info, token, synced_at, opts)
        end
        local unchanged = code == 200
            and canonical_encode(sync_comparable(merged))
                == canonical_encode(remote_state)
        local put_ok = unchanged
        if not unchanged then
            local payload = {
                schemaVersion = 1,
                app = "constela-sync",
                syncedAt = synced_at,
                deviceId = "kosummy",
                owner = "Gus",
                books = merged.books,
                emotions = merged.emotions,
                manualDays = merged.manualDays,
                tombstones = merged.tombstones,
                conflicts = merged.conflicts,
            }
            local put_body = canonical_encode({
                message = "KoSummy sync " .. synced_at,
                content = b64_encode(canonical_encode(payload)),
                sha = sha,
            })
            local put_code, put_resp = sync_http_request(
                "PUT", SYNC_URL, sync_headers(token, put_body), put_body)
            if not put_code then
                return false, tostring(put_resp)
            elseif put_code == 200 or put_code == 201 then
                put_ok = true
            elseif put_code == 409 or put_code == 422 then
                -- Sha velho: alguém sincronizou no meio. Relê,
                -- remescla e tenta de novo (até 3x no total).
                last_error = "o arquivo mudou no meio da "
                    .. "sincronização e não consegui remesclar a tempo"
            else
                return false, github_error_message(put_code, put_resp)
            end
        end
        if put_ok then
            local arrived = 0
            for _, book in ipairs(merged.books) do
                if not local_ids[tostring(book.id)] then
                    arrived = arrived + 1
                end
            end
            self:apply_merged_state(merged, cover_updates)
            self.data.lastSyncAt = synced_at
            -- O que estava pendente de exportar já foi sincronizado.
            self.data.changes = {
                checkins = {}, readingUpdates = {}, newBooks = {},
                bookUpdates = {}, bookDeletions = {}, progress = {},
            }
            if not self:save_data() then
                return false, "sincronizei com o GitHub, mas não "
                    .. "consegui salvar os dados no Kindle. "
                    .. "Sincroniza de novo pra conferir."
            end
            return true, {
                books = #merged.books,
                arrived = arrived,
                created = code == 404,
                unchanged = unchanged,
                new_conflicts = report.new_conflicts,
                covers_uploaded = covers.uploaded,
                covers_downloaded = covers.downloaded,
                covers_remaining = covers.remaining,
                covers_ignored = covers.ignored,
                covers_failed = covers.failed,
            }
        end
    end
    return false, tostring(last_error or "não consegui sincronizar")
        .. ". Tenta de novo daqui a pouco."
end

local function sync_conflict_text(conflicts)
    local titles = {}
    for i, conflict in ipairs(conflicts) do
        if i > 5 then break end
        titles[#titles + 1] = "“" .. as_text(conflict.title) .. "”"
    end
    local text = "Sincronizei, mas " .. #conflicts
        .. " resenha(s) tinha(m) sido editada(s) dos dois lados: "
        .. table.concat(titles, ", ")
        .. ( #conflicts > 5 and " e mais" or "")
        .. ".\n\nFicou a versão mais recente e guardei a outra "
        .. "junto do livro (reviewAlt), sem apagar nada. "
        .. "Confere no Constela quando puder, divo."
    return text
end

-- manual=true: botão Sincronizar (explica token, pode ligar o
-- Wi-Fi, sempre responde). manual=false: abertura do KoSummy
-- (silencioso, só com Wi-Fi já ligado e token presente; só fala
-- se houver conflito de resenha).
function EspacoLeituras:sync_now(manual)
    self:load_data()
    pcall(function() self:consume_token_deposit() end)
    if self._syncing then return false end
    if type(self.data.syncToken) ~= "string"
       or self.data.syncToken == "" then
        if manual then
            show_text("Sincronizar com o Constela",
                "Pra sincronizar, preciso do token do GitHub, divo.\n\n"
                .. "1. Cria um arquivo chamado "
                .. "kosummy-sync-token.txt com o token dentro "
                .. "(só o token, numa linha só).\n"
                .. "2. Manda esse arquivo pelo Kodrop (ele cai em "
                .. "documents/).\n"
                .. "3. Abre o KoSummy ou toca em Sincronizar de novo.\n\n"
                .. "Eu guardo o token aqui no Kindle, apago o "
                .. "arquivo depositado e nunca mostro o token. Ele "
                .. "não entra na exportação nem no backup.\n\n"
                .. "O token é o fine-grained do repositório privado "
                .. "constela-dados, com Contents: leitura e escrita.")
        end
        return false
    end
    local function attempt()
        if self._syncing then return false end
        self._syncing = true
        self._last_sync_attempt = os.time()
        local ok, success, result = pcall(function()
            return self:do_sync({ covers = manual,
                cover_limit = COVER_SYNC_LIMIT })
        end)
        self._syncing = false
        if not ok then
            success, result = false, tostring(success)
        end
        if success then
            if manual and self._home_open then
                pcall(function() self:refresh_home() end)
            end
            local conflicts = result.new_conflicts or {}
            if #conflicts > 0 then
                show_text("Sincronização com conflitos",
                          sync_conflict_text(conflicts))
            elseif manual then
                local text = "Sincronizado, divo ✦\n\n"
                    .. result.books .. " livro(s) na biblioteca"
                if result.arrived and result.arrived > 0 then
                    text = text .. " · " .. result.arrived
                        .. " novo(s) chegou(aram) do Constela"
                end
                if result.created then
                    text = text .. ".\n\nCriei o arquivo de "
                        .. "sincronização no GitHub agora."
                elseif result.unchanged
                       and not (result.covers_downloaded
                                and result.covers_downloaded > 0) then
                    text = text .. ".\n\nJá tava tudo igual dos "
                        .. "dois lados, nada precisou mudar."
                else
                    text = text .. ".\n\nKindle e Constela "
                        .. "conversando sem um apagar o outro."
                end
                local up = result.covers_uploaded or 0
                local down = result.covers_downloaded or 0
                local rest = result.covers_remaining or 0
                local ignored = result.covers_ignored or 0
                local failed = result.covers_failed or 0
                if up + down + rest + ignored + failed > 0 then
                    text = text .. "\n\nCapas: " .. up
                        .. " enviada(s), " .. down .. " baixada(s)"
                    if rest > 0 then
                        text = text .. ", " .. rest
                            .. " restante(s) pra próxima "
                            .. "sincronização"
                    end
                    if ignored > 0 then
                        text = text .. ", " .. ignored
                            .. " ignorada(s) (PNG ou grande demais)"
                    end
                    if failed > 0 then
                        text = text .. ", " .. failed
                            .. " falha(s) (tenta de novo na próxima)"
                    end
                    text = text .. "."
                end
                show_info(text, 6)
            end
            return true
        end
        if manual then
            show_info("Não consegui sincronizar agora: "
                .. tostring(result), 10)
        end
        return false
    end
    local function scheduled_attempt()
        if manual then
            show_info("Sincronizando com o Constela… "
                .. "pode levar alguns segundos, divo.")
        end
        if UIManager.scheduleIn then
            UIManager:scheduleIn(0.3, guarded(attempt))
            return true
        end
        return attempt()
    end
    if wifi_connected() then return scheduled_attempt() end
    if not manual then return false end
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and NetworkMgr.turnOnWifiAndWaitForConnection
       and KoSummy._wifi_connected == nil then
        show_info("Ligando o Wi-Fi pra sincronizar…")
        local ok_call = pcall(function()
            NetworkMgr:turnOnWifiAndWaitForConnection(function()
                scheduled_attempt()
            end)
        end)
        if ok_call then return true end
    end
    show_info("Sem Wi-Fi não consigo sincronizar, divo.\n\n"
        .. "Liga o Wi-Fi do Kindle e toca em Sincronizar de novo.")
    return false
end

-- Tentativa silenciosa ao abrir o KoSummy: token presente, Wi-Fi
-- já ligado, no máximo uma tentativa a cada 15 minutos por sessão
-- (sincronizar bloqueia a tela por alguns segundos no Kindle).
function EspacoLeituras:maybe_auto_sync()
    self:load_data()
    local consumed = false
    pcall(function() consumed = self:consume_token_deposit() end)
    if consumed then
        show_info("Token de sincronização guardado, divo ✦\n"
            .. "Apaguei o arquivo depositado.", 5)
    end
    if type(self.data.syncToken) ~= "string"
       or self.data.syncToken == "" then
        return false
    end
    if not wifi_connected() then return false end
    local now = os.time()
    if self._last_sync_attempt
       and now - self._last_sync_attempt < 900 then
        return false
    end
    return self:sync_now(false)
end


---------------------------------------------------------------------------
-- Check-in
---------------------------------------------------------------------------

function EspacoLeituras:open_book_info()
    if not (self.ui and self.ui.document) then return nil end
    local info = {}
    local props = self.ui.doc_props or {}
    info.title = trim(props.display_title or props.title)
    info.authors = trim(props.authors):gsub("%s*\n%s*", ", ")
    info.language = trim(props.language)
    info.series = trim(props.series)
    info.series_order = as_number(props.series_index)
    if self.ui.document.file then info.file = self.ui.document.file end
    if info.title == "" and info.file then
        -- Metadado ruim/ausente: nome do arquivo sem extensão.
        local base = tostring(info.file):match("([^/]+)$") or ""
        info.title = trim(base:gsub("%.[^%.]+$", "")
            :gsub("[_%-]+", " "))
    end
    if info.title == "" then info.title = nil end
    if info.authors == "" then info.authors = nil end
    if info.language == "" then info.language = nil end
    if info.series == "" then info.series = nil end
    -- Fonte da contagem: a MESMA que o KOReader mostra na tela.
    -- Com paginas estaveis/de referencia ativadas (caracteres por
    -- pagina ou paginas da editora), quem manda e o pagemap
    -- (self.ui.pagemap): getCurrentPageLabel() devolve o rotulo
    -- atual, o indice e a quantidade de paginas do mapa;
    -- getLastPageLabel() e o total exibido. document:getPageCount()
    -- conta TELAS renderizadas, que muda com fonte/margem e nao e
    -- o numero que o Gus ve (v2.3.0 cadastrou paginas erradas).
    local pm = self.ui.pagemap
    if pm and pm.has_pagemap and pm.use_page_labels ~= false
       and pm.getCurrentPageLabel then
        local ok_label, label, index, count = pcall(function()
            return pm:getCurrentPageLabel()
        end)
        if ok_label then
            local total = as_number(count)
            if not total and pm.getLastPageLabel then
                local ok_last, last = pcall(function()
                    return pm:getLastPageLabel()
                end)
                if ok_last then total = tonumber(last) end
            end
            local current = tonumber(label) or as_number(index)
            if current and total and total > 0 then
                info.page = math.max(1, math.min(total,
                    math.floor(current + 0.5)))
                info.total_pages = math.floor(total + 0.5)
                info.pages_source = "koreader"
                info.stable_pages = true
                info.chars_per_page =
                    as_number(pm.chars_per_synthetic_page)
            end
        end
    end
    if not info.total_pages then
        -- Sem paginas estaveis: pagina de tela, como o rodape mostra.
        local ok_page, page = pcall(function()
            if self.ui.getCurrentPage then
                return self.ui:getCurrentPage()
            end
            if self.ui.view and self.ui.view.state then
                return self.ui.view.state.page
            end
            return nil
        end)
        if ok_page and type(page) == "number" then info.page = page end
        local ok_total, total = pcall(function()
            return self.ui.document:getPageCount()
        end)
        if ok_total and type(total) == "number" and total > 0 then
            info.total_pages = total
            info.pages_source = "koreader"
        end
    end
    if info.page and info.total_pages and info.total_pages > 0 then
        -- Percentual da mesma fonte (atual/total), coerente com a tela.
        info.percent = math.max(0, math.min(100,
            math.floor(info.page / info.total_pages * 100 + 0.5)))
    else
        local ok_pct, pct = pcall(function()
            return self.ui.doc_settings:readSetting("percent_finished")
        end)
        if ok_pct and type(pct) == "number" then
            info.percent = math.floor(pct * 100 + 0.5)
        end
    end
    return info
end

function EspacoLeituras:match_open_book(info)
    if not info then return nil end
    if info.file and self.data.fileMap[info.file] then
        for _, book in ipairs(self.data.books) do
            if tostring(book.id) == tostring(self.data.fileMap[info.file]) then return book end
        end
    end
    if not info.title then return nil end
    local needle = normalize(info.title)
    if needle == "" then return nil end
    for _, book in ipairs(self.data.books) do
        local title = normalize(book.title)
        -- tira sufixo de série entre parênteses pra comparar
        local bare = title:gsub("%s*%b()$", "")
        if title == needle or bare == needle
           or title:find(needle, 1, true) or needle:find(bare, 1, true) then
            return book
        end
    end
    return nil
end


---------------------------------------------------------------------------
-- Registro automático ao ler (v2.3.0)
-- Hooks: onReaderReady (abriu), onPageUpdate (virou página),
-- onCloseDocument/onSuspend (fechou/dormiu). Tudo em pcall: erro aqui
-- nunca fecha o KOReader nem interrompe a leitura.
---------------------------------------------------------------------------

function EspacoLeituras:auto_register_enabled()
    self:load_data()
    -- Dados antigos (pré-2.3.0) ganham os campos novos aqui também.
    if type(self.data.settings) ~= "table" then self.data.settings = {} end
    if type(self.data.autoState) ~= "table" then self.data.autoState = {} end
    if type(self.data.autoState.notified) ~= "table" then
        self.data.autoState.notified = {}
    end
    if type(self.data.autoState.finishPrompted) ~= "table" then
        self.data.autoState.finishPrompted = {}
    end
    if type(self.data.fileMap) ~= "table" then self.data.fileMap = {} end
    if type(self.data.changes) ~= "table" then self.data.changes = {} end
    if type(self.data.changes.progress) ~= "table" then
        self.data.changes.progress = {}
    end
    if type(self.data.changes.newBooks) ~= "table" then
        self.data.changes.newBooks = {}
    end
    return self.data.settings.autoRegister ~= false
end

local function notify_auto(text)
    -- Notificação discreta, uma vez por livro novo. Sem popup de erro:
    -- se nem a notificação der, a leitura segue em paz.
    pcall(function()
        UIManager:show(InfoMessage:new{ text = text, timeout = 3 })
    end)
end

-- Casa o livro aberto com a biblioteca: associação por arquivo primeiro,
-- depois título+autor normalizados (exato, sem sufixo de série).
-- Título igual com autor diferente NÃO casa; título repetido sem autor
-- pra desempatar também não (melhor cadastrar do que associar errado).
function EspacoLeituras:match_auto_book(info)
    if not info then return nil end
    if info.file and self.data.fileMap[info.file] then
        for _, book in ipairs(self.data.books) do
            if tostring(book.id) == tostring(self.data.fileMap[info.file]) then return book end
        end
    end
    if not info.title then return nil end
    local needle = normalize(info.title)
    if needle == "" then return nil end
    local author_needle = info.authors and normalize(info.authors) or ""
    local candidates = {}
    for _, book in ipairs(self.data.books) do
        local title = normalize(book.title)
        local bare = title:gsub("%s*%b()$", "")
        if title == needle or bare == needle then
            candidates[#candidates + 1] = book
        end
    end
    if #candidates == 0 then return nil end
    if author_needle ~= "" then
        for _, book in ipairs(candidates) do
            local author = normalize(book.author)
            if author ~= "" and (author == author_needle
               or author:find(author_needle, 1, true)
               or author_needle:find(author, 1, true)) then
                return book
            end
        end
        return nil
    end
    if #candidates == 1 then return candidates[1] end
    return nil
end

-- Capa embutida do próprio arquivo, quando o KOReader oferece
-- (document:getCoverPageImage devolve um blitbuffer). Salva reduzida
-- em capas/<id>.jpg (ou .png, se só houver writePNG). Devolve true
-- se salvou; qualquer falha vira placeholder + needsCover.
function EspacoLeituras:extract_embedded_cover(book)
    if find_cover_file(book) then
        if not book.cover then
            book.cover = "capas/" .. tostring(book.id) .. ".jpg"
        end
        return true
    end
    local doc = self.ui and self.ui.document
    if not (doc and doc.getCoverPageImage) then return false end
    local ok, bb = pcall(function() return doc:getCoverPageImage() end)
    if not ok or not bb then return false end
    local saved = false
    local ok_save = pcall(function()
        local w, h = bb:getWidth(), bb:getHeight()
        if not w or not h or w < 10 or h < 10 then return end
        local scaled = bb
        if (w > 360 or h > 540) and bb.scale then
            local factor = math.min(360 / w, 540 / h)
            scaled = bb:scale(math.max(1, math.floor(w * factor)),
                              math.max(1, math.floor(h * factor)))
        end
        for _, dir in ipairs(cover_write_dirs()) do
            ensure_dir(dir)
            if scaled.writeJPG then
                local path = dir .. "/" .. tostring(book.id) .. ".jpg"
                if pcall(function() scaled:writeJPG(path) end)
                   and file_exists(path) then
                    book.cover = "capas/" .. tostring(book.id) .. ".jpg"
                    -- Capa nova local: carimba pra decisão de
                    -- conflito e cacheia o hash pra subir no sync.
                    book.coverLocalUpdatedAt = now_iso()
                    local content = read_file(path)
                    book.coverLocalHash = content
                        and fnv1a_hex(content) or nil
                    saved = true
                    break
                end
            end
            if scaled.writePNG then
                local path = dir .. "/" .. tostring(book.id) .. ".png"
                if pcall(function() scaled:writePNG(path) end)
                   and file_exists(path) then
                    book.cover = "capas/" .. tostring(book.id) .. ".png"
                    book.coverLocalUpdatedAt = now_iso()
                    book.coverLocalHash = nil -- PNG não sincroniza
                    saved = true
                    break
                end
            end
        end
        if scaled ~= bb and scaled.free then
            pcall(function() scaled:free() end)
        end
    end)
    if bb.free then pcall(function() bb:free() end) end
    return ok_save and saved
end

-- Progresso exportável, coalescido por livro/leitura: a exportação
-- leva o ponto mais recente, não um registro por virada de página.
function EspacoLeituras:record_auto_progress(book, reading, page, percent,
                                              total_pages)
    page = as_number(page)
    percent = as_number(percent)
    if not page and not percent then return false end
    if percent then
        percent = math.max(0, math.min(100, math.floor(percent + 0.5)))
    end
    reading.progressPage = page or reading.progressPage
    reading.progressPercent = percent or reading.progressPercent
    if as_number(total_pages) then
        reading.progressTotalPages = as_number(total_pages)
    end
    reading.progressUpdatedAt = now_iso()
    reading.updatedAt = reading.progressUpdatedAt
    local progress = self.data.changes.progress
    local entry = nil
    for _, item in ipairs(progress) do
        if item.bookId == book.id and item.readingId == reading.id then
            entry = item
            break
        end
    end
    if not entry then
        entry = {
            localId = self:next_local_id(),
            bookId = book.id,
            bookTitle = book.title,
            readingId = reading.id,
        }
        progress[#progress + 1] = entry
    end
    entry.updatedAt = now_iso()
    entry.page = reading.progressPage
    entry.percent = reading.progressPercent
    entry.totalPages = reading.progressTotalPages
    entry.pagesSource = "koreader"
    entry.status = reading.status
    return true
end

-- Livro cadastrado pelo KoSummy (ou ja marcado como contagem do
-- KOReader) acompanha a contagem atual do KOReader: mudou o
-- parametro de caracteres por pagina, o total se atualiza ao
-- reabrir. Livro importado do Espaco (edicao fisica) mantem as
-- paginas registradas; a contagem do KOReader vai so no progresso,
-- sinalizada com pagesSource na exportacao.
function EspacoLeituras:sync_koreader_pages(book, info)
    if not book or not info or not as_number(info.total_pages) then
        return false
    end
    if not (book.autoRegistered or book.pagesSource == "koreader") then
        return false
    end
    if book.pages ~= as_number(info.total_pages)
       or book.pagesSource ~= "koreader" then
        book.pages = as_number(info.total_pages)
        book.pagesSource = "koreader"
        stamp(book)
    end
    for _, entry in ipairs(self.data.changes.newBooks or {}) do
        if tostring(entry.localId) == tostring(book.id) then
            entry.pages = book.pages
            entry.pagesSource = "koreader"
        end
    end
    return true
end

-- Grava progresso respeitando o espaçamento (10 páginas ou 5%),
-- exceto quando force=true (fechar/dormir/trocar de documento).
function EspacoLeituras:auto_progress(page, force, info)
    local current = self._auto_current
    if not current then return false end
    page = as_number(page) or (info and as_number(info.page))
        or current.lastPage
    if not page then return false end
    local book = nil
    for _, candidate in ipairs(self.data.books) do
        if candidate.id == current.bookId then book = candidate break end
    end
    if not book then return false end
    local reading = latest_reading(book)
    if not reading or reading.status ~= "lendo" then return false end
    -- Total sempre o atual do KOReader (o parametro de caracteres
    -- por pagina pode ter mudado): atualiza sem apagar progresso.
    local total = (info and as_number(info.total_pages))
        or as_number(current.totalPages) or as_number(book.pages)
    if info and as_number(info.total_pages) then
        current.totalPages = as_number(info.total_pages)
        self:sync_koreader_pages(book, info)
    end
    local percent = info and as_number(info.percent) or nil
    if not percent and total and total > 0 then
        percent = page / total * 100
    end
    current.lastPage = page
    current.lastPercent = percent
    if not force and current.savedPage then
        local page_diff = math.abs(page - current.savedPage)
        local pct_diff = (percent and current.savedPercent)
            and math.abs(percent - current.savedPercent) or 0
        if page_diff < 10 and pct_diff < 5 then return false end
    end
    if self:record_auto_progress(book, reading, page, percent, total) then
        current.savedPage = page
        current.savedPercent = percent
        self:save_data()
        return true
    end
    return false
end

-- Oferece finalizar quem chegou ao fim, no máximo 1x por dia por
-- livro, sem travar a leitura (só ao fechar ou abrir o KoSummy).
function EspacoLeituras:maybe_offer_finish(book)
    self:auto_register_enabled() -- garante autoState em dados antigos
    local reading = book and latest_reading(book)
    if not reading or reading.status ~= "lendo" then return false end
    local percent = as_number(reading.progressPercent)
    if not percent or percent < 99 then return false end
    local key = tostring(book.id)
    if self.data.autoState.finishPrompted[key] == today() then
        return false
    end
    self.data.autoState.finishPrompted[key] = today()
    self:save_data()
    local dialog
    dialog = ConfirmBox:new{
        text = "Você chegou ao fim de “" .. as_text(book.title)
            .. "”, divo. Quer finalizar agora, com hit/chorume "
            .. "e constelação?",
        ok_text = "Finalizar",
        cancel_text = "Depois",
        ok_callback = function()
            UIManager:close(dialog)
            self:finish_book(book)
        end,
        cancel_callback = function() UIManager:close(dialog) end,
    }
    UIManager:show(dialog)
    return true
end

function EspacoLeituras:check_finish_offers()
    for _, book in ipairs(self.data.books) do
        if self:maybe_offer_finish(book) then return true end
    end
    return false
end

-- Coração do registro automático: chamável ao abrir o documento.
-- Livro novo entra como "lendo" (notificação discreta, 1x); livro
-- existente só associa arquivo e anota progresso; livro já lido
-- reaberto não duplica nem muda de status sozinho.
function EspacoLeituras:auto_register_open_book()
    if not self:auto_register_enabled() then return nil end
    local info = self:open_book_info()
    if not info or not info.title then return nil end
    local book = self:match_auto_book(info)
    local is_new = false
    if not book then
        book = {
            id = self:new_sync_id(),
            updatedAt = now_iso(),
            title = info.title,
            author = info.authors or "",
            pages = info.total_pages,
            pagesSource = info.pages_source or "koreader",
            language = info.language,
            series = info.series,
            seriesOrder = info.series_order,
            shelf = "biblioteca",
            format = "ebook",
            kind = "livro",
            notes = "Registrado automaticamente pelo KoSummy "
                .. "ao abrir no Kindle.",
            autoRegistered = true,
            readings = { {
                id = self:new_sync_id(),
                status = "lendo",
                isReread = false,
                start = today(),
                emotions = {},
                review = "",
                updatedAt = now_iso(),
            } },
            checkins = {},
        }
        book.readings[1].bookId = book.id
        self.data.books[#self.data.books + 1] = book
        is_new = true
        local has_cover = self:extract_embedded_cover(book)
        book.needsCover = not has_cover or nil
        local new_books = self.data.changes.newBooks
        new_books[#new_books + 1] = {
            localId = book.id,
            createdAt = now_iso(),
            title = book.title,
            author = book.author,
            pages = book.pages,
            pagesSource = book.pagesSource or "koreader",
            language = book.language,
            series = book.series,
            seriesOrder = book.seriesOrder,
            status = "lendo",
            start = today(),
            auto = true,
            needsCover = not has_cover,
            coverFile = book.cover
                or ("capas/" .. tostring(book.id) .. ".jpg"),
        }
    end
    if info.file then
        self.data.fileMap[info.file] = book.id
    end
    -- Reabriu com outro parametro de caracteres por pagina: total
    -- acompanha o KOReader (livro automatico; importado nao mexe).
    self:sync_koreader_pages(book, info)
    local reading = latest_reading(book)
    if not reading then
        reading = {
            id = self:new_sync_id(),
            bookId = book.id,
            status = "lendo",
            isReread = false,
            start = today(),
            emotions = {},
            review = "",
            updatedAt = now_iso(),
        }
        book.readings = book.readings or {}
        book.readings[#book.readings + 1] = reading
    end
    self._auto_current = {
        bookId = book.id,
        file = info.file,
        totalPages = info.total_pages or as_number(book.pages),
        lastPage = info.page,
        lastPercent = info.percent,
        savedPage = nil,
        savedPercent = nil,
    }
    if reading.status == "lendo" and info.page then
        self:auto_progress(info.page, true, info)
    else
        self:save_data()
    end
    if is_new then
        local key = tostring(book.id)
        if not self.data.autoState.notified[key] then
            self.data.autoState.notified[key] = today()
            self:save_data()
            notify_auto("KoSummy: livro registrado como lendo ✦\n"
                .. as_text(book.title))
        end
    end
    return book
end

function EspacoLeituras:checkin_book(book, info)
    self:load_data()
    local draft = { emotions = {}, comment = "" }
    self:checkin_page(book, info or {}, draft)
end

function EspacoLeituras:checkin_percent(book, page, info)
    local percent = info and as_number(info.percent) or nil
    page = as_number(page)
    -- Pagina do check-in e a do KOReader (estavel quando ativada),
    -- entao o total e o do KOReader, nao o da edicao registrada.
    local total = (info and as_number(info.total_pages))
        or tonumber(book.pages)
    if page and total and total > 0 then
        percent = math.floor(page / total * 100 + 0.5)
        if percent > 100 then percent = 100 end
        if percent < 0 then percent = 0 end
    end
    return percent
end

-- Etapa 1/4: página (detectada quando vem do livro aberto, editável).
function EspacoLeituras:checkin_page(book, info, draft)
    local dialog
    local suggested = draft.page and tostring(draft.page)
        or (info.page and tostring(info.page) or "")
    dialog = InputDialog:new{
        title = "Check-in (1/4) — página atual"
            .. (info.total_pages and (" (de " .. info.total_pages .. ")") or ""),
        input = suggested,
        input_hint = "página em que você está",
        input_type = "number",
        buttons = { {
            {
                text = "Cancelar",
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = "Continuar",
                is_enter_default = true,
                callback = function()
                    draft.page = tonumber(trim(dialog:getInputText()))
                    UIManager:close(dialog)
                    if draft.return_to_review then
                        draft.return_to_review = nil
                        self:checkin_review(book, info, draft)
                    else
                        self:checkin_emotions(book, info, draft)
                    end
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Etapa 2/4: emoções (pode pular, concluindo sem marcar nenhuma).
function EspacoLeituras:checkin_emotions(book, info, draft)
    self:pick_emotions("Check-in (2/4) — emoções", function(emotions)
        draft.emotions = emotions
        if draft.return_to_review then
            draft.return_to_review = nil
            self:checkin_review(book, info, draft)
        else
            self:checkin_comment(book, info, draft)
        end
    end, {
        initial = draft.emotions,
        done_text = "Continuar",
        back_text = "Voltar pra página",
        on_back = function(emotions)
            draft.emotions = emotions
            self:checkin_page(book, info, draft)
        end,
    })
end

-- Etapa 3/4: comentário opcional (pode deixar vazio e continuar).
function EspacoLeituras:checkin_comment(book, info, draft)
    local dialog
    dialog = InputDialog:new{
        title = "Check-in (3/4) — comentário (opcional)",
        input = draft.comment or "",
        input_hint = "como tá sendo? pode deixar vazio",
        buttons = { {
            {
                text = "Voltar",
                id = "close",
                callback = function()
                    draft.comment = trim(dialog:getInputText())
                    UIManager:close(dialog)
                    self:checkin_emotions(book, info, draft)
                end,
            },
            {
                text = "Revisar",
                is_enter_default = true,
                callback = function()
                    draft.comment = trim(dialog:getInputText())
                    UIManager:close(dialog)
                    draft.return_to_review = nil
                    self:checkin_review(book, info, draft)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Etapa 4/4: revisão. Só aqui o check-in é gravado.
function EspacoLeituras:save_checkin(book, page, info, emotions, comment)
    local reading = latest_reading(book)
    local percent = self:checkin_percent(book, page, info)
    local checkin = {
        id = self:new_sync_id(),
        bookId = book.id,
        readingId = reading and reading.id or nil,
        date = today(),
        page = page,
        percent = percent,
        comment = comment,
        emotions = emotions,
        createdAt = now_iso(),
        updatedAt = now_iso(),
    }
    book.checkins = book.checkins or {}
    book.checkins[#book.checkins + 1] = checkin
    -- Check-in também é progresso: a reading acompanha (e carimba).
    if reading and (as_number(page) or as_number(percent)) then
        if as_number(page) then reading.progressPage = page end
        if as_number(percent) then reading.progressPercent = percent end
        stamp(reading)
    end
    local changes = self.data.changes.checkins
    changes[#changes + 1] = {
        localId = checkin.id,
        createdAt = now_iso(),
        bookId = book.id,
        bookTitle = book.title,
        readingId = checkin.readingId,
        date = checkin.date,
        page = page,
        percent = percent,
        comment = comment,
        emotions = emotions,
    }
    if self:save_data() then
        show_info("Check-in salvo, divo ✦\n"
            .. as_text(book.title)
            .. (as_number(page) and ("\npágina " .. page) or "")
            .. (as_number(percent) and (" · " .. percent .. "%") or ""))
    else
        show_info("Ops: não consegui salvar o check-in no Kindle.")
    end
end
---------------------------------------------------------------------------
-- Status / finalizar / adicionar
---------------------------------------------------------------------------

function EspacoLeituras:ensure_reading(book)
    local reading = latest_reading(book)
    if not reading then
        reading = {
            id = self:new_sync_id(),
            bookId = book.id,
            status = "lendo",
            isReread = false,
            start = today(),
            emotions = {},
            review = "",
            updatedAt = now_iso(),
        }
        book.readings = book.readings or {}
        book.readings[#book.readings + 1] = reading
    end
    return reading
end

function EspacoLeituras:record_reading_update(book, reading)
    stamp(reading)
    local updates = self.data.changes.readingUpdates
    updates[#updates + 1] = {
        localId = self:next_local_id(),
        createdAt = now_iso(),
        bookId = book.id,
        bookTitle = book.title,
        readingId = reading.id,
        status = reading.status,
        seal = reading.seal,
        start = reading.start,
        ["end"] = reading["end"],
        emotions = reading.emotions or {},
        progressPage = reading.progressPage,
        progressPercent = reading.progressPercent,
        updatedAt = reading.updatedAt,
    }
end

function EspacoLeituras:set_status(book, status)
    self:load_data()
    local reading = self:ensure_reading(book)
    reading.status = status
    if status == "lendo" and not reading.start then
        reading.start = today()
    end
    self:record_reading_update(book, reading)
    self:save_data()
    show_info((book.title or "Livro") .. " marcado como "
              .. (STATUS_LABELS[status] or status) .. ".")
end

function EspacoLeituras:finish_book(book)
    self:load_data()
    local dialog
    local function choose(seal)
        return function()
            UIManager:close(dialog)
            self:pick_emotions("Constelação final", function(emotions)
                local reading = self:ensure_reading(book)
                reading.status = "lido"
                reading["end"] = today()
                if not reading.start then reading.start = today() end
                reading.seal = seal
                if #emotions > 0 then reading.emotions = emotions end
                self:record_reading_update(book, reading)
                self:save_data()
                local seal_text = seal == "hit" and " — HIT ✦"
                    or seal == "chorume" and " — chorume"
                    or ""
                show_info("Leitura finalizada, divo!\n"
                          .. (book.title or "") .. seal_text
                          .. "\nResenha você escreve no espaço, com calma.")
            end)
        end
    end
    dialog = ButtonDialog:new{
        title = "Finalizar: " .. (book.title or ""),
        buttons = {
            { { text = "HIT ✦", callback = choose("hit") } },
            { { text = "Chorume", callback = choose("chorume") } },
            { { text = "Sem selo", callback = choose(nil) } },
            { { text = "Cancelar",
                callback = function() UIManager:close(dialog) end } },
        },
    }
    UIManager:show(dialog)
end

function EspacoLeituras:add_book(prefill_title, on_added)
    self:load_data()
    local dialog
    dialog = MultiInputDialog:new{
        title = "Adicionar livro",
        fields = {
            { text = prefill_title or "", hint = "Título" },
            { text = "", hint = "Autor" },
            { text = "", hint = "Páginas", input_type = "number" },
            { text = "", hint = "Link da capa (opcional, jpg/png)" },
        },
        buttons = { {
            {
                text = "Cancelar",
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = "Adicionar",
                is_enter_default = true,
                callback = function()
                    local fields = dialog:getFields()
                    local title = trim(fields[1])
                    UIManager:close(dialog)
                    if title == "" then
                        show_info("Sem título não dá, divo.")
                        return
                    end
                    local cover_url = trim(fields[4] or "")
                    local book = {
                        id = self:new_sync_id(),
                        updatedAt = now_iso(),
                        title = title,
                        author = trim(fields[2]),
                        pages = tonumber(trim(fields[3])),
                        shelf = "biblioteca",
                        format = "ebook",
                        kind = "livro",
                        notes = "Adicionado pelo Kindle.",
                        readings = { {
                            id = self:new_sync_id(),
                            status = "lendo",
                            isReread = false,
                            start = today(),
                            emotions = {},
                            review = "",
                            updatedAt = now_iso(),
                        } },
                        checkins = {},
                    }
                    book.readings[1].bookId = book.id
                    if cover_url ~= "" then book.coverUrl = cover_url end
                    book.needsCover = cover_url == "" or nil
                    self.data.books[#self.data.books + 1] = book
                    local new_books = self.data.changes.newBooks
                    new_books[#new_books + 1] = {
                        localId = book.id,
                        createdAt = now_iso(),
                        title = book.title,
                        author = book.author,
                        pages = book.pages,
                        status = "lendo",
                        start = today(),
                        needsCover = cover_url == "",
                        coverFile = "capas/" .. tostring(book.id) .. ".jpg",
                    }
                    self:save_data()
                    if cover_url ~= "" then
                        self:download_cover(book, cover_url,
                            function(ok, msg)
                                show_info("Livro adicionado: " .. title
                                    .. "\n" .. msg)
                                if on_added then on_added(book) end
                            end)
                    else
                        show_info("Livro adicionado: " .. title
                            .. "\nSem capa por enquanto — o placeholder "
                            .. "segura as pontas. Dá pra adicionar por "
                            .. "link na ficha do livro.")
                        if on_added then on_added(book) end
                    end
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end
---------------------------------------------------------------------------
-- Importar / exportar
---------------------------------------------------------------------------

function EspacoLeituras:import_library()
    self:load_data()
    local path = self:find_import_file()
    if not path then
        show_text("Importar biblioteca",
            "Não achei nenhum biblioteca.json nos lugares de sempre:\n\n"
            .. table.concat(self:import_candidates(), "\n")
            .. "\n\nManda o arquivo pelo Kodrop (ele costuma cair em "
            .. "documents/) ou pelo USB e tenta de novo.")
        return
    end
    local library, err = self:read_library_file(path)
    if not library then
        show_info("Ops: " .. tostring(err))
        return
    end
    local pending = self:pending_changes_count()
    local warning = ""
    if pending > 0 then
        warning = "\n\nVocê tem " .. pending .. " alteração(ões) ainda não "
            .. "exportadas; elas continuam guardadas para exportar depois."
    end
    UIManager:show(ConfirmBox:new{
        text = "Importar " .. #library.books .. " livro(s) de\n" .. path
            .. "?\n\nIsso substitui a biblioteca atual do Kindle."
            .. warning,
        ok_text = "Importar",
        cancel_text = "Cancelar",
        ok_callback = function()
            self:apply_library(library)
            if self:save_data() then
                show_info("Biblioteca importada: " .. #library.books
                          .. " livro(s). Bem-vindo de volta, divo ✦")
            else
                show_info("Importei, mas não consegui salvar os dados "
                          .. "no Kindle. Tenta de novo?")
            end
        end,
    })
end

function EspacoLeituras:export_changes()
    self:load_data()
    local payload = {
        schemaVersion = SCHEMA_VERSION,
        app = "kosummy",
        kind = "exportacao-kindle",
        exportedAt = now_iso(),
        pluginVersion = PLUGIN_VERSION,
        lastSyncAt = self.data.lastSyncAt,
        tombstones = self.data.tombstones or {},
        conflicts = self.data.conflicts or {},
        changes = self.data.changes,
        -- Pra Summy caçar capa no espaço e devolver o arquivo solto
        -- (Kodrop) pra pasta capas/: livros sem capa de verdade.
        booksWithoutCover = self:books_without_cover(),
    }
    local content = json.encode(payload)
    if not content then
        show_info("Ops: não consegui montar o arquivo de exportação.")
        return
    end
    local targets = {
        "/mnt/us/documents/exportacao.json",
        plugin_dir() .. "/exportacao.json",
        "/mnt/us/exportacao.json",
    }
    local saved = {}
    for _, path in ipairs(targets) do
        if write_file(path, content) then
            saved[#saved + 1] = path
        end
    end
    if #saved == 0 then
        show_info("Ops: não consegui gravar o exportacao.json em nenhum lugar.")
        return
    end
    show_text("Exportar alterações",
        self:pending_changes_count()
        .. " alteração(ões) no arquivo:\n\n"
        .. table.concat(saved, "\n")
        .. "\n\nManda esse arquivo pra Summy (Kodrop/USB) que ela importa "
        .. "no espaço. Depois de importado, pode apagar daqui.")
end

---------------------------------------------------------------------------
-- Interface própria (estética Aleph/papel): cards, grade de capas,
-- blocos e tipografia forte. Nada de Menu padrão como tela principal.
---------------------------------------------------------------------------

local function S(n) return Screen:scaleBySize(n) end
local WHITE = Blitbuffer.COLOR_WHITE
local BLACK = Blitbuffer.COLOR_BLACK
-- ATENCAO: Blitbuffer.gray(level) mede ESCURIDAO (0 = branco, 1 = preto),
-- o inverso da intuicao. A v2.2 passava o nivel direto achando que
-- 0.96 era "quase branco": os cards claros viraram quase pretos com texto
-- preto invisivel, e o hero "escuro" (0.16) virou cinza-claro com titulo
-- branco ilegivel. Aqui gray(level) e BRILHO: 1 = branco, 0 = preto.
local function gray(level)
    if Blitbuffer.gray then return Blitbuffer.gray(1 - level) end
    return level > 0.5 and WHITE or BLACK
end
local CARD_BG = gray(0.96)
local SOFT_BG = gray(0.90)
local MID_GRAY = gray(0.38)
local DARK_BG = gray(0.14)

-- ATENCAO: Font:getFace ja aplica Screen:scaleBySize internamente.
-- Passar S(size) aqui escalava a fonte DUAS vezes (~1,8x no KT6) e
-- quebrava todo o layout. Tamanho de fonte e sempre o nominal.
local function face(size, bold)
    return Font:getFace(bold and "tfont" or "cfont", size)
end

-- Altura de linha pessimista (unidades logicas) p/ orcamento de tela.
local function LH(size) return math.ceil(size * 1.35) + 4 end

local function truncate(text, max_chars)
    text = tostring(text or "")
    if #text <= max_chars then return text end
    -- corta sem partir um caractere UTF-8 no meio (aproximação segura)
    local cut = text:sub(1, max_chars)
    while #cut > 0 do
        local byte = cut:byte(#cut)
        if byte < 0x80 or byte >= 0xC0 then break end
        cut = cut:sub(1, #cut - 1)
    end
    return cut .. "…"
end

-- Quebra texto em linhas por largura estimada (sem TextBoxWidget,
-- cujo fundo branco cobria cards escuros e selos no aparelho real).
local function wrap_lines(text, width_px, size, max_lines)
    text = as_text(text):gsub("\n+", " ")
    local scale = Screen:scaleBySize(100) / 100
    local chars = math.max(6, math.floor(width_px / (size * 0.58 * scale)))
    local lines, line = {}, ""
    for word in text:gmatch("%S+") do
        if line == "" then
            line = word
        elseif #line + 1 + #word <= chars then
            line = line .. " " .. word
        else
            lines[#lines + 1] = line
            line = word
            if #lines >= max_lines then break end
        end
    end
    if #lines < max_lines and line ~= "" then
        lines[#lines + 1] = line
    end
    if #lines == max_lines then
        -- sobrou texto? marca reticencias na ultima linha
        local joined = table.concat(lines, " ")
        if #joined < #text - 2 then
            lines[max_lines] = truncate(lines[max_lines], chars - 1)
        end
    end
    if #lines == 0 then lines[1] = "" end
    return lines
end

local function txt(text, size, opts)
    opts = opts or {}
    text = as_text(text)
    if opts.width and opts.lines and opts.lines > 1 then
        local group = VerticalGroup:new{
            align = opts.align == "center" and "center" or "left" }
        for _, line in ipairs(wrap_lines(text, opts.width, size,
                                         opts.lines)) do
            group[#group + 1] = TextWidget:new{
                text = line,
                face = face(size, opts.bold),
                fgcolor = opts.color or BLACK,
                bold = opts.bold or false,
            }
        end
        return group
    end
    if opts.width then
        local scale = Screen:scaleBySize(100) / 100
        local chars = math.max(4,
            math.floor(opts.width / (size * 0.58 * scale)))
        text = truncate(text, chars)
    end
    return TextWidget:new{
        text = text,
        face = face(size, opts.bold),
        fgcolor = opts.color or BLACK,
        bold = opts.bold or false,
    }
end

local function fixed(w, h, child, align)
    local cls = align == "center" and CenterContainer or LeftContainer
    return cls:new{ dimen = Geom:new{ w = w, h = h }, child }
end

local function vspan(h)
    return fixed(1, h, txt("", 10))
end

local function hspan(w)
    return fixed(w, 1, txt("", 10))
end

-- Card arredondado de largura/altura fixas; o conteúdo já vem dimensionado
-- para (w - 2*pad) x (h - 2*pad).
local function card(w, h, content, opts)
    opts = opts or {}
    local pad = opts.pad or S(12)
    return FrameContainer:new{
        radius = S(14),
        bordersize = opts.border == false and 0 or S(1),
        padding = pad,
        margin = 0,
        background = opts.bg or CARD_BG,
        fixed(w - 2 * pad - 2, h - 2 * pad - 2, content, opts.align),
    }
end

local function format_number(n)
    local s = tostring(math.floor(tonumber(n) or 0))
    local out = s:reverse():gsub("(%d%d%d)", "%1."):reverse()
    return (out:gsub("^%.", ""))
end

---------------------------------------------------------------------------
-- Tela cheia com toque por coordenadas e swipe
---------------------------------------------------------------------------

local KoScreen = InputContainer:extend{
    plugin = nil,
    builder = nil,   -- function(scr) -> widget
    on_swipe = nil,  -- function(direction)
    taps = nil,
}

function KoScreen:init()
    self.dimen = Geom:new{ w = Screen:getWidth(), h = Screen:getHeight() }
    self.taps = {}
    local content = self.builder(self)
    -- ATENCAO (bug dos filtros na v2.2.2): LeftContainer centraliza
    -- VERTICALMENTE o conteudo mais curto que a tela. A folha de
    -- filtros e curta, entao renderizava ~180px abaixo das zonas de
    -- toque registradas (que assumem topo): tocar numa linha acertava
    -- a zona de outra ou nenhuma, e o "Limpar" caia fora de todas.
    -- Telas cheias (inicio, biblioteca, estatisticas) quase nao tem
    -- sobra, por isso funcionavam. TopContainer ancora no topo:
    -- renderizado == mapa de toques, linha inteira tocavel.
    self[1] = FrameContainer:new{
        radius = 0, bordersize = 0, padding = 0, margin = 0,
        background = WHITE,
        TopContainer:new{
            dimen = Geom:new{ w = Screen:getWidth(),
                              h = Screen:getHeight() },
            content,
        },
    }
    if Device:isTouchDevice() then
        self:registerTouchZones({
            {
                id = "kosummy_tap",
                ges = "tap",
                screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
                handler = guarded(function(ges)
                    return self:handle_tap(ges)
                end),
            },
            {
                id = "kosummy_swipe",
                ges = "swipe",
                screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
                handler = guarded(function(ges)
                    if self.on_swipe then
                        return self.on_swipe(ges and ges.direction)
                    end
                    return true
                end),
            },
        })
    end
end

function KoScreen:tap(x, y, w, h, callback)
    self.taps[#self.taps + 1] = { x = x, y = y, w = w, h = h, cb = callback }
end

function KoScreen:handle_tap(ges)
    local pos = ges and ges.pos
    if not pos then return true end
    for i = #self.taps, 1, -1 do
        local t = self.taps[i]
        if pos.x >= t.x and pos.x < t.x + t.w
           and pos.y >= t.y and pos.y < t.y + t.h then
            local ok, err = pcall(t.cb)
            if not ok then show_error(err) end
            return true
        end
    end
    return true
end

-- Navegação em pilha
function KoSummy:open_screen(builder, on_swipe)
    self.screens = self.screens or {}
    -- Builder roda dentro do KoScreen:new; se quebrar, mostra erro
    -- amigavel e NAO empilha tela quebrada (nem derruba o KOReader).
    local ok, scr = pcall(function()
        return KoScreen:new{
            plugin = self, builder = builder, on_swipe = on_swipe,
        }
    end)
    if not ok then
        show_error(scr)
        return nil
    end
    self.screens[#self.screens + 1] = scr
    local ok_show, err_show = pcall(function()
        UIManager:show(scr)
        -- Refresh completo: limpa o ghosting da tela anterior.
        UIManager:setDirty(scr, "full")
    end)
    if not ok_show then
        table.remove(self.screens)
        show_error(err_show)
        return nil
    end
    return scr
end

function KoSummy:replace_screen(builder, on_swipe)
    self.screens = self.screens or {}
    local old = table.remove(self.screens)
    if old then pcall(function() UIManager:close(old) end) end
    return self:open_screen(builder, on_swipe)
end

function KoSummy:back()
    self.screens = self.screens or {}
    local top = table.remove(self.screens)
    if top then pcall(function() UIManager:close(top) end) end
    local under = self.screens[#self.screens]
    if under then pcall(function() UIManager:setDirty(under, "full") end) end
end

function KoSummy:close_all()
    self._home_open = false
    self.screens = self.screens or {}
    while #self.screens > 0 do
        local scr = table.remove(self.screens)
        pcall(function() UIManager:close(scr) end)
    end
    pcall(function() UIManager:setDirty(nil, "full") end)
end

---------------------------------------------------------------------------
-- Peças visuais compartilhadas
---------------------------------------------------------------------------

local function layout()
    local W, H = Screen:getWidth(), Screen:getHeight()
    local margin = math.floor(W * 0.045)
    return {
        W = W, H = H, margin = margin, cw = W - 2 * margin,
        gap = math.floor(W * 0.022),
    }
end

-- Botão-card: registra o toque em (x, y) e devolve o widget w x h.
local function button(scr, x, y, w, h, label, callback, opts)
    opts = opts or {}
    scr:tap(x, y, w, h, callback)
    local bg = opts.dark and DARK_BG or (opts.soft and SOFT_BG or CARD_BG)
    local fg = opts.dark and WHITE or BLACK
    local content = VerticalGroup:new{ align = "center" }
    if opts.icon then
        content[#content + 1] = txt(opts.icon, opts.icon_size or 20,
                                    { bold = true, color = fg })
        content[#content + 1] = vspan(S(2))
    end
    content[#content + 1] = txt(label, opts.size or 17, {
        bold = opts.bold, color = fg, width = w - S(12), align = "center",
    })
    if opts.sub then
        content[#content + 1] = txt(opts.sub, 13, {
            color = opts.dark and gray(0.85) or MID_GRAY,
            width = w - S(12), align = "center",
        })
    end
    return card(w, h, fixed(w - S(16), h - S(16), content, "center"),
                { bg = bg, pad = S(8), align = "center" })
end

-- Cabeçalho: voltar (opcional), título grande, ação à direita (opcional).
-- Devolve o widget e a altura ocupada.
local function header(scr, L, title, opts)
    opts = opts or {}
    local h = S(66)
    local top_y = opts.y or S(14)
    local row = HorizontalGroup:new{ align = "center" }
    local x = L.margin
    if opts.back then
        local bw = math.floor(L.W * 0.11)
        row[#row + 1] = button(scr, x, top_y, bw, h - S(8), "‹", opts.back,
                               { size = 24, bold = true, soft = true })
        row[#row + 1] = hspan(L.gap)
        x = x + bw + L.gap
    end
    local title_w = L.cw - (x - L.margin)
    if opts.action_label then
        title_w = title_w - math.floor(L.W * 0.16) - L.gap
    end
    local title_group = VerticalGroup:new{ align = "left" }
    title_group[#title_group + 1] = txt(title, opts.title_size or 23,
                                        { bold = true, width = title_w })
    if opts.subtitle then
        title_group[#title_group + 1] = txt(opts.subtitle, 14,
                                            { color = MID_GRAY, width = title_w })
    end
    row[#row + 1] = fixed(title_w, h - S(8), title_group)
    if opts.action_label then
        local aw = math.floor(L.W * 0.16)
        row[#row + 1] = hspan(L.gap)
        row[#row + 1] = button(scr, L.margin + L.cw - aw, top_y, aw, h - S(8),
                               opts.action_label, opts.action,
                               { size = 16, bold = true, soft = true })
    end
    local group = VerticalGroup:new{ align = "left" }
    group[#group + 1] = fixed(L.cw, h, row)
    return group, h
end

function KoSummy:cover_path(book)
    return find_cover_file(book)
end

function KoSummy:has_cover(book)
    return find_cover_file(book) ~= nil
end

-- Livros sem capa de verdade (placeholder desenhado não conta como
-- arquivo, mas o placeholder gerado em capas/242.jpg conta: é arquivo).
function KoSummy:books_without_cover()
    local out = {}
    for _, book in ipairs(self.data.books or {}) do
        if not find_cover_file(book) then
            out[#out + 1] = {
                bookId = book.id,
                title = book.title,
                author = book.author,
                needsCover = true,
                coverFile = "capas/" .. tostring(book.id) .. ".jpg",
            }
        end
    end
    return out
end

-- Baixa a capa de uma URL e salva. Só grava depois de validar a
-- imagem; se algo falhar, capa/placeholder atual fica intacto.
-- callback(ok, mensagem)
function KoSummy:download_cover(book, url, callback)
    url = trim(url or "")
    local function done(ok, msg)
        if callback then callback(ok, msg) end
    end
    if not (url:sub(1, 7) == "http://" or url:sub(1, 8) == "https://") then
        done(false, "Isso não parece um link de imagem. Cola o endereço "
            .. "completo, começando com http:// ou https://")
        return
    end
    local function attempt()
      local ok_attempt, err_attempt = pcall(function()
        local getter = KoSummy._http_get or http_get
        local content, err = getter(url)
        if not content then
            done(false, "Não consegui baixar a capa: " .. tostring(err)
                .. ".\nConfere se o Wi-Fi tá ligado e se o link é da "
                .. "imagem direta. A capa atual continua como estava.")
            return
        end
        local ext, verr = validate_cover_image(content)
        if not ext then
            done(false, "Não salvei nada: " .. tostring(verr) .. ".")
            return
        end
        local filename = tostring(book.id) .. "." .. ext
        local saved_path = nil
        for _, dir in ipairs(cover_write_dirs()) do
            ensure_dir(dir)
            local path = dir .. "/" .. filename
            if write_file(path, content) then
                saved_path = path
                break
            end
        end
        if not saved_path then
            done(false, "Baixei a imagem, mas não consegui gravar no Kindle.")
            return
        end
        book.cover = "capas/" .. filename
        book.coverSource = "link"
        book.coverUrl = url
        book.needsCover = nil
        book.coverLocalUpdatedAt = now_iso()
        book.coverLocalHash = ext == "jpg"
            and fnv1a_hex(content) or nil
        stamp(book)
        -- registra pra Summy saber na exportação
        local updates = self.data.changes.bookUpdates
        if not updates then
            updates = {}
            self.data.changes.bookUpdates = updates
        end
        updates[#updates + 1] = {
            localId = self:next_local_id(),
            createdAt = now_iso(),
            bookId = book.id,
            bookTitle = book.title,
            cover = book.cover,
            coverSource = "link",
            coverUrl = url,
        }
        -- se era livro novo aguardando capa, não aguarda mais
        for _, entry in ipairs(self.data.changes.newBooks or {}) do
            if tostring(entry.localId) == tostring(book.id) then
                entry.needsCover = false
                entry.cover = book.cover
                entry.coverUrl = url
            end
        end
        self:save_data()
        done(true, "Capa salva, divo ✦\n" .. (book.title or ""))
      end)
      if not ok_attempt then
          done(false, "Algo quebrou baixando a capa, bb: "
              .. tostring(err_attempt))
      end
    end
    -- Tenta ligar o Wi-Fi do jeito do KOReader; se não der, tenta direto.
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and NetworkMgr.turnOnWifiAndWaitForConnection
       and not (NetworkMgr.isConnected and NetworkMgr:isConnected()) then
        show_info("Ligando o Wi-Fi pra baixar a capa…")
        local ok_call = pcall(function()
            NetworkMgr:turnOnWifiAndWaitForConnection(attempt)
        end)
        if not ok_call then attempt() end
    else
        show_info("Baixando a capa…")
        attempt()
    end
end

-- Diálogo "Adicionar capa por link" (ficha do livro).
function KoSummy:add_cover_by_link(book, on_done)
    self:load_data()
    local dialog
    dialog = InputDialog:new{
        title = "Capa por link — " .. (book.title or ""),
        input = as_text(book.coverUrl),
        input_hint = "cola o link direto da imagem (jpg/png)",
        buttons = { {
            {
                text = "Cancelar",
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = "Baixar capa",
                is_enter_default = true,
                callback = function()
                    local url = trim(dialog:getInputText())
                    UIManager:close(dialog)
                    self:download_cover(book, url, function(ok, msg)
                        show_info(msg)
                        if on_done then on_done(ok) end
                    end)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Capa w x h com selo sobreposto; placeholder bonito sem capa.
function KoSummy:cover_widget(book, w, h, opts)
    opts = opts or {}
    local path = self:cover_path(book)
    local inner
    if path then
        inner = ImageWidget:new{
            file = path, width = w - 2, height = h - 2,
            scale_factor = 0, -- best-fit mantendo proporção
        }
        inner = FrameContainer:new{
            radius = S(10), bordersize = S(1), padding = 0, margin = 0,
            background = WHITE,
            fixed(w - 2, h - 2, inner, "center"),
        }
    else
        local group = VerticalGroup:new{ align = "center" }
        group[#group + 1] = txt("✦", 18, { color = MID_GRAY })
        group[#group + 1] = vspan(S(6))
        group[#group + 1] = txt(book.title or "", 15, {
            bold = true, width = w - S(20), align = "center", lines = 2,
        })
        group[#group + 1] = vspan(S(4))
        group[#group + 1] = txt(book.author or "", 13, {
            color = MID_GRAY, width = w - S(20), align = "center",
        })
        if h >= S(150) then
            group[#group + 1] = vspan(S(8))
            group[#group + 1] = txt("sem capa ainda", 12, {
                color = MID_GRAY, width = w - S(24), align = "center",
            })
        end
        inner = card(w, h, fixed(w - S(24), h - S(24), group, "center"),
                     { bg = SOFT_BG, pad = S(12), align = "center" })
    end
    local seal = book_seal(book)
    if opts.badge ~= false and (seal == "hit" or seal == "chorume") then
        local label = seal == "hit" and "HIT" or "chorume"
        local badge_w = S(seal == "hit" and 44 or 68)
        local badge = FrameContainer:new{
            radius = S(6), bordersize = 0, padding = S(3), margin = 0,
            background = seal == "hit" and BLACK or gray(0.35),
            fixed(badge_w, S(20),
                  txt(label, 13, { bold = true, color = WHITE }),
                  "center"),
        }
        return OverlapGroup:new{
            dimen = Geom:new{ w = w, h = h },
            inner,
            badge,
        }
    end
    return inner
end

local function chip(text, dark)
    text = as_text(text)
    local w = S(14) + #text * S(8)
    return FrameContainer:new{
        radius = S(12), bordersize = S(1), padding = S(5), margin = 0,
        background = dark and DARK_BG or WHITE,
        fixed(w, S(22), txt(text, 13, {
            bold = dark, color = dark and WHITE or BLACK,
            width = w, align = "center",
        }), "center"),
    }
end


---------------------------------------------------------------------------
-- Início
---------------------------------------------------------------------------

local WEEKDAYS = { "domingo", "segunda", "terça", "quarta", "quinta",
                   "sexta", "sábado" }
local MONTHS = { "janeiro", "fevereiro", "março", "abril", "maio", "junho",
                 "julho", "agosto", "setembro", "outubro", "novembro",
                 "dezembro" }

local function greeting()
    local hour = tonumber(os.date("%H")) or 12
    if hour < 6 then return "Boa madrugada" end
    if hour < 12 then return "Bom dia" end
    if hour < 18 then return "Boa tarde" end
    return "Boa noite"
end

function KoSummy:hero_book()
    local stats = self:stats()
    if stats.current then return stats.current.book, stats.current.reading, true end
    -- Sem leitura atual: o hit/resenha mais recente vira destaque.
    local best, best_reading = nil, nil
    for _, book in ipairs(self.data.books) do
        local reading = latest_reading(book)
        if reading and (reading.seal == "hit"
                        or trim(reading.review) ~= "") then
            best, best_reading = book, reading
        end
    end
    if best then return best, best_reading, false end
    return self.data.books[1], self.data.books[1]
        and latest_reading(self.data.books[1]) or nil, false
end

function KoSummy:show_home()
    self:load_data()
    -- Depois que a tela inicial abrir, pra o diálogo ficar por cima.
    self._home_open = true
    pcall(function()
        if UIManager.scheduleIn then
            UIManager:scheduleIn(0.5, guarded(function()
                -- Atualização primeiro; sem prompt de atualização,
                -- tenta sincronizar em silêncio (token + Wi-Fi).
                if not self:check_updates() then
                    self:maybe_auto_sync()
                end
            end))
        else
            if not self:check_updates() then
                self:maybe_auto_sync()
            end
        end
    end)
    pcall(function() self:check_finish_offers() end)
    self:open_screen(function(scr)
        local L = layout()
        local stats = self:stats()
        local group = VerticalGroup:new{ align = "left" }
        local y = S(10)
        group[#group + 1] = vspan(y)

        -- Cabeçalho
        local head_h = S(70)
        local head = HorizontalGroup:new{ align = "center" }
        local close_w = math.floor(L.W * 0.11)
        local title_group = VerticalGroup:new{ align = "left" }
        title_group[#title_group + 1] = txt("KoSummy", 27, { bold = true })
        local date_text = string.format("%s, %d de %s",
            WEEKDAYS[tonumber(os.date("%w")) + 1],
            tonumber(os.date("%d")), MONTHS[tonumber(os.date("%m"))])
        title_group[#title_group + 1] = txt(
            greeting() .. ", Gus · " .. date_text, 14,
            { color = MID_GRAY, width = L.cw - close_w - L.gap })
        head[#head + 1] = fixed(L.cw - close_w - L.gap, head_h, title_group)
        head[#head + 1] = hspan(L.gap)
        head[#head + 1] = button(scr, L.margin + L.cw - close_w, y,
                                 close_w, head_h - S(8), "×",
                                 function() self:close_all() end,
                                 { size = 22, bold = true, soft = true })
        group[#group + 1] = fixed(L.cw, head_h, head)
        y = y + head_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Card escuro de destaque
        local hero_h = S(196)
        local book, reading, is_current = self:hero_book()
        if book then
            local pad = S(16)
            local cover_w = math.floor((hero_h - 2 * pad) * 0.68)
            local cover_h = hero_h - 2 * pad
            local text_w = L.cw - 2 * pad - cover_w - L.gap * 2
            local texts = VerticalGroup:new{ align = "left" }
            texts[#texts + 1] = txt(is_current and "Continuar lendo"
                or "Da sua estante", 14, { color = gray(0.8), width = text_w })
            texts[#texts + 1] = vspan(S(5))
            texts[#texts + 1] = txt(book.title or "", 22, {
                bold = true, color = WHITE, width = text_w, lines = 2,
            })
            texts[#texts + 1] = vspan(S(4))
            texts[#texts + 1] = txt(book.author or "", 16,
                                    { color = gray(0.88), width = text_w })
            texts[#texts + 1] = vspan(S(10))
            local detail = ""
            if is_current then
                local last = book.checkins and book.checkins[#book.checkins]
                if reading and as_number(reading.progressPercent) then
                    detail = reading.progressPercent .. "% lido"
                    if as_number(reading.progressPage) then
                        detail = detail .. " · página "
                            .. reading.progressPage
                        if as_number(reading.progressTotalPages) then
                            detail = detail .. " de "
                                .. reading.progressTotalPages
                        end
                    end
                elseif last and as_number(last.percent) then
                    detail = last.percent .. "% lido"
                    if as_number(last.page) then
                        detail = detail .. " · página " .. last.page
                    end
                else
                    detail = "Toque pra abrir e fazer check-in"
                end
            elseif reading and reading.seal == "hit" then
                detail = "HIT ✦"
            elseif reading and trim(reading.review) ~= "" then
                detail = "Com resenha sua"
            end
            texts[#texts + 1] = txt(detail, 15,
                                    { color = WHITE, width = text_w })
            local hero_row = HorizontalGroup:new{ align = "center" }
            hero_row[#hero_row + 1] = self:cover_widget(book, cover_w, cover_h)
            hero_row[#hero_row + 1] = hspan(L.gap * 2)
            hero_row[#hero_row + 1] = fixed(text_w, cover_h, texts)
            scr:tap(L.margin, y, L.cw, hero_h,
                    function() self:show_book(book) end)
            group[#group + 1] = card(L.cw, hero_h, hero_row,
                                     { bg = DARK_BG, pad = pad, border = false })
        else
            group[#group + 1] = card(L.cw, hero_h, fixed(
                L.cw - S(40), hero_h - S(40),
                txt("Nenhum livro ainda, divo. Importe a biblioteca pra começar.",
                    18, { width = L.cw - S(60), align = "center",
                          lines = 3 }), "center"),
                { bg = SOFT_BG, pad = S(16), align = "center" })
        end
        y = y + hero_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Contadores
        local count_h = S(84)
        local count_w = math.floor((L.cw - 2 * L.gap) / 3)
        local counters = {
            { format_number(stats.lidos), "lidos" },
            { format_number(stats.paginas), "páginas" },
            { format_number(stats.hits) .. " hits",
              format_number(stats.chorumes) .. " chorume" },
        }
        local count_row = HorizontalGroup:new{ align = "center" }
        for i, counter in ipairs(counters) do
            if i > 1 then count_row[#count_row + 1] = hspan(L.gap) end
            local inner = VerticalGroup:new{ align = "center" }
            inner[#inner + 1] = txt(counter[1], 23, { bold = true,
                width = count_w - S(16), align = "center" })
            inner[#inner + 1] = txt(counter[2], 14, { color = MID_GRAY,
                width = count_w - S(16), align = "center" })
            count_row[#count_row + 1] = card(count_w, count_h,
                fixed(count_w - S(20), count_h - S(20), inner, "center"),
                { pad = S(10), align = "center" })
        end
        scr:tap(L.margin, y, L.cw, count_h,
                function() self:show_stats() end)
        group[#group + 1] = fixed(L.cw, count_h, count_row)
        y = y + count_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Atalhos
        local short_h = S(72)
        local short_w = math.floor((L.cw - 3 * L.gap) / 4)
        local shortcuts = {
            { "Biblioteca", "▦", function() self:show_library() end },
            { "Buscar", "⌕", function() self:search_books() end },
            { "Adicionar", "+", function()
                self:add_book(nil, function() self:refresh_home() end)
            end },
            { "Estatísticas", "◔", function() self:show_stats() end },
        }
        local short_row = HorizontalGroup:new{ align = "center" }
        for i, shortcut in ipairs(shortcuts) do
            if i > 1 then short_row[#short_row + 1] = hspan(L.gap) end
            local x = L.margin + (i - 1) * (short_w + L.gap)
            short_row[#short_row + 1] = button(
                scr, x, y, short_w, short_h, shortcut[1], shortcut[3],
                { icon = shortcut[2], icon_size = 17, size = 15, bold = true })
        end
        group[#group + 1] = fixed(L.cw, short_h, short_row)
        y = y + short_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Fileira de hits recentes
        local hits = {}
        for i = #self.data.books, 1, -1 do
            local b = self.data.books[i]
            if book_seal(b) == "hit" then
                hits[#hits + 1] = b
                if #hits >= 4 then break end
            end
        end
        if #hits > 0 then
            group[#group + 1] = fixed(L.cw, S(30),
                txt("Hits da sua estante", 18, { bold = true }))
            y = y + S(30) + S(6)
            group[#group + 1] = vspan(S(6))
            local cell_w = math.floor((L.cw - 3 * L.gap) / 4)
            local cover_h = S(132)
            local row = HorizontalGroup:new{ align = "top" }
            for i, b in ipairs(hits) do
                if i > 1 then row[#row + 1] = hspan(L.gap) end
                local x = L.margin + (i - 1) * (cell_w + L.gap)
                scr:tap(x, y, cell_w, cover_h + S(44),
                        function() self:show_book(b) end)
                local cell = VerticalGroup:new{ align = "left" }
                cell[#cell + 1] = self:cover_widget(b, cell_w, cover_h)
                cell[#cell + 1] = vspan(S(4))
                cell[#cell + 1] = fixed(cell_w, S(40),
                    txt(b.title or "", 14,
                        { width = cell_w, lines = 2 }))
                row[#row + 1] = fixed(cell_w, cover_h + S(44), cell)
            end
            group[#group + 1] = fixed(L.cw, cover_h + S(44), row)
            y = y + cover_h + S(44) + L.gap
            group[#group + 1] = vspan(L.gap)
        end

        -- Rodapé
        local foot_h = S(52)
        local foot_w = math.floor((L.cw - 3 * L.gap) / 4)
        local pending = self:pending_changes_count()
        local foot = HorizontalGroup:new{ align = "center" }
        local foot_items = {
            { "Importar", function() self:import_library() end },
            { "Exportar" .. (pending > 0 and (" (" .. pending .. ")") or ""),
              function() self:export_changes() end },
            { "Sincronizar", function() self:sync_now(true) end },
            { "Sobre", function() self:show_about() end },
        }
        for i, item in ipairs(foot_items) do
            if i > 1 then foot[#foot + 1] = hspan(L.gap) end
            local x = L.margin + (i - 1) * (foot_w + L.gap)
            foot[#foot + 1] = button(scr, x, y, foot_w, foot_h, item[1],
                                     item[2], { size = 15, soft = true })
        end
        group[#group + 1] = fixed(L.cw, foot_h, foot)

        local outer = VerticalGroup:new{ align = "left" }
        outer[#outer + 1] = HorizontalGroup:new{
            align = "top", hspan(L.margin), group, hspan(L.margin),
        }
        return outer
    end)
end

function KoSummy:refresh_home()
    self:close_all()
    self:show_home()
end

function KoSummy:show_about()
    self:load_data()
    local enabled = self:auto_register_enabled()
    local dialog
    dialog = ButtonDialog:new{
        title = "KoSummy v" .. PLUGIN_VERSION,
        buttons = {
            { { text = "Registro automático: "
                    .. (enabled and "ligado" or "desligado"),
                callback = function()
                    UIManager:close(dialog)
                    self.data.settings = self.data.settings or {}
                    self.data.settings.autoRegister = not enabled
                    self:save_data()
                    show_info("Registro automático "
                        .. (enabled and "desligado. Só registro "
                            .. "quando você pedir, divo."
                            or "ligado. Abriu um livro novo, ele "
                            .. "entra como lendo sozinho ✦"))
                    self:show_about()
                end } },
            { { text = "Sincronizar com o Constela",
                callback = function()
                    UIManager:close(dialog)
                    self:sync_now(true)
                end } },
            { { text = "Verificar atualização",
                callback = function()
                    UIManager:close(dialog)
                    if not self:check_kodrop_update() then
                        self:check_github_update(true)
                    end
                end } },
            { { text = "Sobre o KoSummy",
                callback = function()
                    UIManager:close(dialog)
                    show_text("KoSummy v" .. PLUGIN_VERSION,
                        "KoSummy: sua biblioteca dentro do Kindle, divo.\n\n"
                        .. "• Biblioteca em grade com capas, busca, filtros "
                        .. "e ordenação.\n"
                        .. "• Registro automático: abriu um livro novo, "
                        .. "ele entra como lendo e o progresso é anotado "
                        .. "sem interromper a leitura (dá pra desligar "
                        .. "aqui no Sobre).\n"
                        .. "• Check-in guiado: página, emoções, comentário "
                        .. "e revisão — só salva quando você confirma.\n"
                        .. "• Importar biblioteca lê o biblioteca.json; "
                        .. "Exportar gera o exportacao.json pra Summy "
                        .. "importar suas alterações no espaço.\n"
                        .. "• Sincronizar conversa com o Constela pelo "
                        .. "GitHub: mescla os dois lados sem um apagar "
                        .. "o outro, capas incluídas (até 20 enviadas "
                        .. "e 20 baixadas por vez, livro lendo "
                        .. "primeiro; capa em PNG ou maior que 2 MB "
                        .. "fica só aqui). Ao abrir com Wi-Fi ele "
                        .. "tenta sozinho; o botão Sincronizar força "
                        .. "na hora. O token vai num arquivo "
                        .. "kosummy-sync-token.txt mandado pelo Kodrop "
                        .. "— eu guardo, apago o arquivo e nunca mostro.\n"
                        .. "• Atualizar o plugin não apaga seus dados: eles "
                        .. "vivem fora do código, em kosummy-dados.json.\n"
                        .. "• Para atualizar: com Wi-Fi, ele verifica "
                        .. "sozinho ao abrir se há versão nova no "
                        .. "GitHub, pergunta e instala com backup "
                        .. "(ou toque em “Verificar atualização” aqui "
                        .. "no Sobre). Enviar main.lua e _meta.lua "
                        .. "novos pelo Kodrop também continua "
                        .. "funcionando.\n"
                        .. "• No Aleph: Configurações → Ações de widget → "
                        .. "toque do widget de imagem → ação “Abrir "
                        .. "KoSummy”.\n\n"
                        .. "Sem estrelas, sem nota: constelação de emoções, "
                        .. "hit e chorume. Do seu jeito.")
                end } },
            { { text = "Fechar",
                callback = function() UIManager:close(dialog) end } },
        },
    }
    UIManager:show(dialog)
end

---------------------------------------------------------------------------
-- Biblioteca em grade de capas
---------------------------------------------------------------------------

function KoSummy:library_books()
    local f = self.filters or {}
    local result = {}
    local needle = f.query and normalize(f.query) or nil
    for _, book in ipairs(self.data.books) do
        if (book.shelf or "biblioteca") == "biblioteca" then
            local reading = latest_reading(book)
            local ok = true
            if needle and needle ~= "" then
                ok = normalize(book.title):find(needle, 1, true)
                    or normalize(book.author):find(needle, 1, true)
                    or normalize(book.series):find(needle, 1, true)
            end
            if ok and f.status then
                ok = reading and reading.status == f.status
            end
            if ok and f.seal then
                ok = book_seal(book) == f.seal
            end
            if ok and f.genre then ok = book.genre == f.genre end
            if ok and f.language then ok = book.language == f.language end
            if ok and f.year then
                local year = reading and (as_number(reading.endYear)
                    or as_number(reading.startYear))
                ok = year == f.year
            end
            if ok then result[#result + 1] = book end
        end
    end
    local sort = f.sort or "recentes"
    if sort == "titulo" then
        table.sort(result, function(a, b)
            return normalize(a.title) < normalize(b.title)
        end)
    elseif sort == "autor" then
        table.sort(result, function(a, b)
            local aa, bb = normalize(a.author), normalize(b.author)
            if aa == bb then
                return normalize(a.title) < normalize(b.title)
            end
            return aa < bb
        end)
    elseif sort == "antigos" then
        table.sort(result, function(a, b)
            local an, bn = as_number(a.id), as_number(b.id)
            if an and bn then return an < bn end
            if an then return true end
            if bn then return false end
            return tostring(a.id) < tostring(b.id)
        end)
    else -- recentes: ids novos (string, com carimbo) primeiro,
        -- depois numéricos do maior pro menor
        table.sort(result, function(a, b)
            local an, bn = as_number(a.id), as_number(b.id)
            if an and bn then return an > bn end
            if an then return false end
            if bn then return true end
            return tostring(a.id) > tostring(b.id)
        end)
    end
    return result
end

function KoSummy:show_library(page)
    self:load_data()
    page = page or 1
    local per_page = 12
    local books = self:library_books()
    local pages = math.max(1, math.ceil(#books / per_page))
    if page > pages then page = pages end
    if page < 1 then page = 1 end

    self:open_screen(function(scr)
        local L = layout()
        local group = VerticalGroup:new{ align = "left" }
        local y = S(14)
        group[#group + 1] = vspan(y)
        local f = self.filters or {}
        local subtitle = #books .. " livro(s)"
        if f.query and f.query ~= "" then
            subtitle = "Busca: " .. f.query .. " · " .. subtitle
        end
        local head, head_h = header(scr, L, "Biblioteca", {
            back = function() self:back() end,
            subtitle = subtitle,
            action_label = "Filtrar",
            action = function() self:show_filters() end,
        })
        group[#group + 1] = head
        y = y + head_h + S(8)
        group[#group + 1] = vspan(S(8))

        if #books == 0 then
            -- Combinacao de filtros/busca sem resultados: mensagem
            -- amigavel + atalho pra limpar, sem grade vazia.
            local msg_h = S(150)
            local msg = VerticalGroup:new{ align = "center" }
            msg[#msg + 1] = txt("Nenhum livro com esses filtros, bb.", 18,
                { bold = true, width = L.cw - S(32), align = "center" })
            msg[#msg + 1] = vspan(S(8))
            msg[#msg + 1] = txt("Afrouxa um filtro ou limpa tudo pra "
                .. "ver a estante inteira de novo.", 15,
                { color = MID_GRAY, width = L.cw - S(32),
                  align = "center", lines = 2 })
            group[#group + 1] = fixed(L.cw, msg_h,
                card(L.cw, msg_h, fixed(L.cw - S(32), msg_h - S(32), msg,
                     "center"), { pad = S(16), align = "center" }))
            y = y + msg_h + L.gap
            group[#group + 1] = vspan(L.gap)
            local clear_h = S(54)
            local clear_w = math.floor(L.cw * 0.6)
            local clear_row = HorizontalGroup:new{ align = "center" }
            clear_row[#clear_row + 1] = hspan(math.floor((L.cw - clear_w) / 2))
            clear_row[#clear_row + 1] = button(scr,
                L.margin + math.floor((L.cw - clear_w) / 2), y,
                clear_w, clear_h, "Limpar filtros",
                function()
                    self.filters = {}
                    self:replace_screen_library(1)
                end, { size = 16, bold = true, dark = true })
            group[#group + 1] = fixed(L.cw, clear_h, clear_row)
            local outer_empty = VerticalGroup:new{ align = "left" }
            outer_empty[#outer_empty + 1] = HorizontalGroup:new{
                align = "top", hspan(L.margin), group, hspan(L.margin),
            }
            return outer_empty
        end

        local cols = 4
        local cell_w = math.floor((L.cw - (cols - 1) * L.gap) / cols)
        local cover_h = S(140)
        local cell_h = cover_h + S(66)
        local first = (page - 1) * per_page + 1
        for row_i = 0, 2 do
            local row = HorizontalGroup:new{ align = "top" }
            for col_i = 0, cols - 1 do
                local book = books[first + row_i * cols + col_i]
                if col_i > 0 then row[#row + 1] = hspan(L.gap) end
                if book then
                    local x = L.margin + col_i * (cell_w + L.gap)
                    scr:tap(x, y, cell_w, cell_h,
                            function() self:show_book(book) end)
                    local cell = VerticalGroup:new{ align = "left" }
                    cell[#cell + 1] = self:cover_widget(book, cell_w, cover_h)
                    cell[#cell + 1] = vspan(S(4))
                    cell[#cell + 1] = fixed(cell_w, S(46),
                        txt(book.title or "", 14,
                            { bold = true, width = cell_w, lines = 2 }))
                    cell[#cell + 1] = fixed(cell_w, S(16),
                        txt(book.author or "", 12,
                            { color = MID_GRAY, width = cell_w }))
                    row[#row + 1] = fixed(cell_w, cell_h, cell)
                else
                    row[#row + 1] = fixed(cell_w, cell_h, txt("", 10))
                end
            end
            group[#group + 1] = fixed(L.cw, cell_h, row)
            y = y + cell_h + L.gap
            group[#group + 1] = vspan(L.gap)
        end

        -- Paginação
        local foot_h = S(52)
        local nav_w = math.floor(L.cw * 0.24)
        local foot = HorizontalGroup:new{ align = "center" }
        foot[#foot + 1] = button(scr, L.margin, y, nav_w, foot_h, "‹ Anterior",
            function()
                if page > 1 then
                    self:replace_screen_library(page - 1)
                end
            end, { size = 15, soft = page <= 1, bold = page > 1 })
        foot[#foot + 1] = hspan(L.gap)
        local mid_w = L.cw - 2 * nav_w - 2 * L.gap
        foot[#foot + 1] = fixed(mid_w, foot_h,
            txt("Página " .. page .. " de " .. pages, 15,
                { width = mid_w, align = "center", color = MID_GRAY }),
            "center")
        foot[#foot + 1] = hspan(L.gap)
        foot[#foot + 1] = button(
            scr, L.margin + L.cw - nav_w, y, nav_w, foot_h, "Próxima ›",
            function()
                if page < pages then
                    self:replace_screen_library(page + 1)
                end
            end, { size = 15, soft = page >= pages, bold = page < pages })
        group[#group + 1] = fixed(L.cw, foot_h, foot)

        local outer = VerticalGroup:new{ align = "left" }
        outer[#outer + 1] = HorizontalGroup:new{
            align = "top", hspan(L.margin), group, hspan(L.margin),
        }
        return outer
    end, function(direction)
        if direction == "west" and page < pages then
            self:replace_screen_library(page + 1)
            return true
        elseif direction == "east" and page > 1 then
            self:replace_screen_library(page - 1)
            return true
        end
        return true
    end)
end

function KoSummy:replace_screen_library(page)
    -- Troca a tela da biblioteca sem empilhar uma por página.
    self.screens = self.screens or {}
    local old = table.remove(self.screens)
    if old then UIManager:close(old) end
    self:show_library(page)
end

function KoSummy:search_books()
    local dialog
    dialog = InputDialog:new{
        title = "Buscar por título, autor ou série",
        input_hint = "ex.: coração, Baldwin, Pretty Little Liars",
        buttons = { {
            {
                text = "Cancelar",
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = "Buscar",
                is_enter_default = true,
                callback = function()
                    local query = trim(dialog:getInputText())
                    UIManager:close(dialog)
                    self.filters = self.filters or {}
                    self.filters.query = query ~= "" and query or nil
                    self:show_library(1)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Folha de filtros/ordenação: toque numa linha abre popup com
-- todas as opções (atual marcada); escolher volta pra folha.
function KoSummy:show_filters()
    self.filters = self.filters or {}
    local function distinct(field)
        local seen, values = {}, {}
        for _, book in ipairs(self.data.books) do
            local value = book[field]
            if type(value) == "string" and value ~= ""
               and not seen[value] then
                seen[value] = true
                values[#values + 1] = value
            end
        end
        table.sort(values)
        return values
    end
    local years_seen, years = {}, {}
    for _, book in ipairs(self.data.books) do
        local reading = latest_reading(book)
        local year = reading and (as_number(reading.endYear)
            or as_number(reading.startYear))
        if year and not years_seen[year] then
            years_seen[year] = true
            years[#years + 1] = year
        end
    end
    table.sort(years, function(a, b) return a > b end)

    -- "todos" e false, NUNCA nil: array com nil no inicio quebra
    -- ipairs/# (a v2.2.1 tinha {nil, ...} e o ciclo travava).
    local rows_def = {
        { key = "status", label = "Status",
          values = { false, "lendo", "lido", "abandonado" },
          labels = { "todos", "lendo", "lido", "abandonado" } },
        { key = "seal", label = "Selo",
          values = { false, "hit", "chorume" },
          labels = { "todos", "HIT", "chorume" } },
        { key = "genre", label = "Gênero",
          values = distinct("genre") },
        { key = "language", label = "Idioma",
          values = distinct("language") },
        { key = "year", label = "Ano de leitura", values = years },
        { key = "sort", label = "Ordenar por",
          values = { "recentes", "antigos", "titulo", "autor" },
          labels = { "mais recentes", "mais antigos", "título", "autor" } },
    }
    for _, def in ipairs(rows_def) do
        if def.key == "genre" or def.key == "language" or def.key == "year" then
            table.insert(def.values, 1, false)
        end
    end

    local function value_label(def)
        local current = self.filters[def.key] or false
        -- Ordenacao padrao e "recentes", nao "todos".
        if def.key == "sort" and current == false then
            current = "recentes"
        end
        for i, value in ipairs(def.values) do
            if value == current then
                if def.labels then return def.labels[i] end
                return value ~= false and tostring(value) or "todos"
            end
        end
        return "todos"
    end

    self:open_screen(function(scr)
        local L = layout()
        local group = VerticalGroup:new{ align = "left" }
        local y = S(14)
        group[#group + 1] = vspan(y)
        local head, head_h = header(scr, L, "Filtrar e ordenar", {
            back = function() self:back() end,
            subtitle = "toque numa linha pra escolher",
        })
        -- Altura forcada: o que renderiza tem EXATAMENTE a altura que
        -- o mapa de toques (y) assume. Sem isso, no aparelho real as
        -- linhas renderizavam mais altas que o orcamento, os botoes
        -- desciam e o toque em "Limpar" caia fora da zona registrada
        -- (v2.2.2: Limpar parecia nao limpar).
        group[#group + 1] = fixed(L.cw, head_h, head)
        y = y + head_h + L.gap
        group[#group + 1] = vspan(L.gap)

        local row_h = S(52)
        for _, def in ipairs(rows_def) do
            local inner = HorizontalGroup:new{ align = "center" }
            inner[#inner + 1] = fixed(math.floor(L.cw * 0.42), row_h - S(16),
                txt(def.label, 16, { bold = true,
                    width = math.floor(L.cw * 0.42) }), "center")
            inner[#inner + 1] = fixed(math.floor(L.cw * 0.48), row_h - S(16),
                txt(value_label(def) .. "  ›", 16,
                    { width = math.floor(L.cw * 0.48), align = "right" }),
                "center")
            scr:tap(L.margin, y, L.cw, row_h, function()
                self:show_filter_choices(def)
            end)
            group[#group + 1] = fixed(L.cw, row_h,
                card(L.cw, row_h, inner, { pad = S(8), align = "center" }))
            y = y + row_h + L.gap
            group[#group + 1] = vspan(L.gap)
        end

        local btn_h = S(54)
        local btn_w = math.floor((L.cw - L.gap) / 2)
        local row = HorizontalGroup:new{ align = "center" }
        row[#row + 1] = button(scr, L.margin, y, btn_w, btn_h, "Limpar",
            function()
                -- Padrao: todos os filtros em "todos", ordenacao
                -- "mais recentes", busca apagada. Redesenha a folha
                -- ja mostrando os valores resetados.
                self.filters = {}
                self:replace_filters()
            end, { size = 16, soft = true })
        row[#row + 1] = hspan(L.gap)
        row[#row + 1] = button(scr, L.margin + btn_w + L.gap, y, btn_w,
            btn_h, "Ver biblioteca",
            function()
                self:back() -- fecha filtros
                self:replace_screen_library(1)
            end, { size = 16, bold = true, dark = true })
        group[#group + 1] = fixed(L.cw, btn_h, row)

        local outer = VerticalGroup:new{ align = "left" }
        outer[#outer + 1] = HorizontalGroup:new{
            align = "top", hspan(L.margin), group, hspan(L.margin),
        }
        return outer
    end)
end

function KoSummy:replace_filters()
    self.screens = self.screens or {}
    local old = table.remove(self.screens)
    if old then UIManager:close(old) end
    self:show_filters()
end

-- Popup de escolha de um filtro: Menu do proprio KOReader (lista
-- paginavel, toque fora fecha), opcao atual marcada. Escolher
-- fecha o popup e redesenha a folha ja com o valor novo.
function KoSummy:show_filter_choices(def)
    self.filters = self.filters or {}
    local current = self.filters[def.key] or false
    if def.key == "sort" and current == false then
        current = "recentes"
    end
    local items = {}
    for i, value in ipairs(def.values) do
        local label
        if def.labels then
            label = def.labels[i]
        elseif value == false then
            label = "todos"
        else
            label = tostring(value)
        end
        local chosen = value
        items[#items + 1] = {
            text = (value == current and "● " or "○ ") .. label,
            mandatory = value == current and "atual" or nil,
            callback = guarded(function()
                if self._filter_menu then
                    UIManager:close(self._filter_menu)
                    self._filter_menu = nil
                end
                self.filters[def.key] = chosen ~= false
                    and chosen or nil
                self:replace_filters()
            end),
        }
    end
    local menu_w = math.floor(Screen:getWidth() * 0.86)
    local menu_h = math.min(math.floor(Screen:getHeight() * 0.8),
                            S(120) + #items * S(56))
    local menu = Menu:new{
        title = def.label,
        subtitle = "toque na opção que você quer",
        item_table = items,
        is_popout = true,
        width = menu_w,
        height = menu_h,
        items_per_page = 12,
        single_line = true,
        close_callback = function() self._filter_menu = nil end,
    }
    self._filter_menu = menu
    local x = math.floor((Screen:getWidth() - menu_w) / 2)
    local y = math.floor((Screen:getHeight() - menu_h) / 2)
    UIManager:show(menu, nil, nil, x, y)
end


---------------------------------------------------------------------------
-- Ficha do livro
---------------------------------------------------------------------------

local function meta_chips(book, reading, max_w)
    local values = {}
    local function add(v)
        if type(v) == "string" and v ~= "" then
            values[#values + 1] = v
        elseif type(v) == "number" then
            values[#values + 1] = tostring(v)
        end
    end
    if reading then add(STATUS_LABELS[reading.status] or reading.status) end
    if reading and reading.isReread then add("releitura") end
    add(book.publisher)
    add(book.year)
    if as_number(book.pages) then add(book.pages .. " páginas") end
    add(book.genre)
    add(book.language)
    add(book.format == "ebook" and "ebook" or "físico")
    if book.kind == "hq" then add("HQ") end
    if type(book.series) == "string" and book.series ~= "" then
        local s = book.series
        if (type(book.seriesOrder) == "string"
            or type(book.seriesOrder) == "number")
           and book.seriesOrder ~= "" then
            s = s .. " #" .. tostring(book.seriesOrder)
        end
        add(s)
    end
    local rows = VerticalGroup:new{ align = "left" }
    local row = HorizontalGroup:new{ align = "center" }
    local used = 0
    local row_h = S(34)
    local nrows = 1
    for _, value in ipairs(values) do
        local w = S(14) + #value * S(8) + S(10)
        if used > 0 and used + w > max_w then
            if nrows >= 2 then break end
            rows[#rows + 1] = fixed(max_w, row_h, row)
            row = HorizontalGroup:new{ align = "center" }
            used = 0
            nrows = nrows + 1
        end
        if used > 0 then
            row[#row + 1] = hspan(S(8))
            used = used + S(8)
        end
        row[#row + 1] = chip(value)
        used = used + w
    end
    if used > 0 then rows[#rows + 1] = fixed(max_w, row_h, row) end
    return rows
end

function KoSummy:show_book(book)
    self:load_data()
    self:open_screen(function(scr)
        local L = layout()
        local reading = latest_reading(book)
        local group = VerticalGroup:new{ align = "left" }
        local y = S(14)
        group[#group + 1] = vspan(y)
        local head, head_h = header(scr, L, book.title or "", {
            back = function() self:back() end,
            subtitle = book.author or "",
            title_size = 21,
        })
        group[#group + 1] = head
        y = y + head_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Capa + metadados
        local top_h = S(232)
        local cover_w = math.floor(top_h * 0.66)
        local meta_w = L.cw - cover_w - L.gap * 2
        local meta = VerticalGroup:new{ align = "left" }
        meta[#meta + 1] = txt(book.title or "", 21,
                              { bold = true, width = meta_w, lines = 2 })
        meta[#meta + 1] = vspan(S(4))
        meta[#meta + 1] = txt("de " .. (book.author or ""), 16,
                              { color = MID_GRAY, width = meta_w })
        meta[#meta + 1] = vspan(S(10))
        meta[#meta + 1] = meta_chips(book, reading, meta_w)
        if reading then
            local dates = {}
            local start = format_date(reading.start)
            local finish = format_date(reading["end"])
            if start then dates[#dates + 1] = "começou " .. start end
            if finish then dates[#dates + 1] = "terminou " .. finish end
            if #dates > 0 then
                meta[#meta + 1] = vspan(S(8))
                meta[#meta + 1] = txt(table.concat(dates, " · "), 15,
                                      { width = meta_w, lines = 2 })
            end
        end
        local top_row = HorizontalGroup:new{ align = "top" }
        top_row[#top_row + 1] = self:cover_widget(book, cover_w, top_h)
        top_row[#top_row + 1] = hspan(L.gap * 2)
        top_row[#top_row + 1] = fixed(meta_w, top_h, meta)
        group[#group + 1] = fixed(L.cw, top_h, top_row)
        y = y + top_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Ações
        local act_h = S(52)
        local act_w = math.floor((L.cw - 3 * L.gap) / 4)
        local actions = {
            { "Check-in", function() self:checkin_book(book) end, true },
            { reading and reading.status == "lido" and "Reler" or "Finalizar",
              function()
                  if reading and reading.status == "lido" then
                      self:start_reread(book)
                  else
                      self:finish_book(book)
                  end
              end, false },
            { "Editar", function() self:edit_book(book) end, false },
            { "Excluir", function() self:delete_book(book) end, false },
        }
        local act_row = HorizontalGroup:new{ align = "center" }
        for i, action in ipairs(actions) do
            if i > 1 then act_row[#act_row + 1] = hspan(L.gap) end
            local x = L.margin + (i - 1) * (act_w + L.gap)
            act_row[#act_row + 1] = button(scr, x, y, act_w, act_h,
                action[1], action[2],
                { size = 15, bold = true, dark = action[3],
                  soft = not action[3] })
        end
        group[#group + 1] = fixed(L.cw, act_h, act_row)
        y = y + act_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Capa por link
        local cover_btn_h = S(46)
        local has_cover = self:has_cover(book)
        group[#group + 1] = button(scr, L.margin, y, L.cw, cover_btn_h,
            has_cover and "Trocar capa por link"
                or "Adicionar capa por link",
            function()
                self:add_cover_by_link(book, function(ok)
                    if ok then
                        self:back()
                        self:show_book(book)
                    end
                end)
            end, { size = 15, soft = true })
        y = y + cover_btn_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Constelação
        local const_h = S(114)
        local const_inner = VerticalGroup:new{ align = "left" }
        const_inner[#const_inner + 1] = txt("Constelação de emoções", 17,
                                            { bold = true })
        const_inner[#const_inner + 1] = vspan(S(6))
        if reading and reading.emotions and #reading.emotions > 0 then
            local stars = {}
            for _, emotion in ipairs(reading.emotions) do
                local level = tonumber(emotion.intensityLevel) or 1
                local mark = level >= 3 and "✦✦✦"
                    or level == 2 and "✦✦" or "✦"
                stars[#stars + 1] = mark .. " " .. (emotion.name or "")
                    .. " (" .. intensity_label(emotion.intensity) .. ")"
            end
            const_inner[#const_inner + 1] = txt(
                table.concat(stars, "   ·   "), 15,
                { width = L.cw - S(32), lines = 2 })
        else
            const_inner[#const_inner + 1] = txt(
                "Ainda sem estrelas — finalize ou faça check-in marcando "
                .. "o que sentiu.", 15,
                { color = MID_GRAY, width = L.cw - S(32), lines = 2 })
        end
        group[#group + 1] = card(L.cw, const_h, const_inner, { pad = S(14) })
        y = y + const_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Resenha (trecho) / check-ins / conversa
        local review = reading and as_text(reading.review) or ""
        local review_h = S(116)
        local review_inner = VerticalGroup:new{ align = "left" }
        review_inner[#review_inner + 1] = txt("Minha resenha", 17,
                                              { bold = true })
        review_inner[#review_inner + 1] = vspan(S(6))
        if trim(review) ~= "" then
            review_inner[#review_inner + 1] = txt(
                review:gsub("\n+", " "), 15,
                { width = L.cw - S(32), lines = 2 })
            scr:tap(L.margin, y, L.cw, review_h, function()
                local full = review
                if reading and type(reading.reviewAlt) == "string"
                   and reading.reviewAlt ~= "" then
                    full = full .. "\n\n— outra versão guardada "
                        .. "na sincronização (editada dos dois lados) "
                        .. "—\n\n" .. reading.reviewAlt
                end
                show_text("Resenha — " .. (book.title or ""), full)
            end)
        else
            review_inner[#review_inner + 1] = txt(
                "Sem resenha ainda. Ela mora no espaço, com calma.",
                15, { color = MID_GRAY, width = L.cw - S(32), lines = 2 })
        end
        group[#group + 1] = card(L.cw, review_h, review_inner, { pad = S(14) })
        y = y + review_h + L.gap
        group[#group + 1] = vspan(L.gap)

        local foot_h = S(52)
        local foot_w = math.floor((L.cw - L.gap) / 2)
        local checkins = book.checkins or {}
        local comments = {}
        for _, comment in ipairs(self.data.comments or {}) do
            if reading and comment.readingId == reading.id then
                comments[#comments + 1] = comment
            end
        end
        local foot = HorizontalGroup:new{ align = "center" }
        foot[#foot + 1] = button(scr, L.margin, y, foot_w, foot_h,
            "Check-ins (" .. #checkins .. ")",
            function() self:show_checkins(book) end,
            { size = 15, soft = true })
        foot[#foot + 1] = hspan(L.gap)
        foot[#foot + 1] = button(scr, L.margin + foot_w + L.gap, y,
            foot_w, foot_h, "Conversa com a Summy (" .. #comments .. ")",
            function() self:show_comments(book, comments) end,
            { size = 15, soft = true })
        group[#group + 1] = fixed(L.cw, foot_h, foot)

        local outer = VerticalGroup:new{ align = "left" }
        outer[#outer + 1] = HorizontalGroup:new{
            align = "top", hspan(L.margin), group, hspan(L.margin),
        }
        return outer
    end)
end

function KoSummy:show_checkins(book)
    local lines = {}
    local checkins = book.checkins or {}
    if #checkins == 0 then
        lines[1] = "Nenhum check-in ainda, divo.\n\n"
            .. "Abre o livro, toca em Check-in e marca página, "
            .. "emoções e comentário."
    end
    for i = #checkins, 1, -1 do
        local checkin = checkins[i]
        local line = format_date(checkin.date) or "sem data"
        if as_number(checkin.page) then
            line = line .. " · página " .. checkin.page
        end
        if as_number(checkin.percent) then
            line = line .. " · " .. checkin.percent .. "%"
        end
        lines[#lines + 1] = line
        if type(checkin.comment) == "string" and checkin.comment ~= "" then
            lines[#lines + 1] = "“" .. checkin.comment .. "”"
        end
        local emo = emotions_text(checkin.emotions)
        if emo then lines[#lines + 1] = emo end
        lines[#lines + 1] = ""
    end
    show_text("Check-ins — " .. (book.title or ""),
              table.concat(lines, "\n"))
end

function KoSummy:show_comments(book, comments)
    if #comments == 0 then
        show_text("Conversa — " .. (book.title or ""),
            "Nenhum comentário ainda.\n\nA conversa com a Summy mora no "
            .. "espaço; o que já foi conversado aparece aqui na próxima "
            .. "importação da biblioteca.")
        return
    end
    local lines = {}
    for _, comment in ipairs(comments) do
        lines[#lines + 1] = (comment.author == "summy" and "Summy" or "Gus")
            .. ":"
        lines[#lines + 1] = as_text(comment.text)
        if lines[#lines] == "" then lines[#lines] = as_text(comment.body) end
        lines[#lines + 1] = ""
    end
    show_text("Conversa — " .. (book.title or ""),
              table.concat(lines, "\n"))
end

function KoSummy:start_reread(book)
    self:load_data()
    local reading = {
        id = self:new_sync_id(),
        bookId = book.id,
        status = "lendo",
        isReread = true,
        start = today(),
        emotions = {},
        review = "",
        updatedAt = now_iso(),
    }
    book.readings = book.readings or {}
    book.readings[#book.readings + 1] = reading
    self:record_reading_update(book, reading)
    self:save_data()
    show_info("Releitura começada, divo ✦\n" .. (book.title or ""))
    self:back()
    self:show_book(book)
end

function KoSummy:edit_book(book)
    self:load_data()
    local dialog
    dialog = MultiInputDialog:new{
        title = "Editar livro",
        fields = {
            { text = as_text(book.title), hint = "Título" },
            { text = as_text(book.author), hint = "Autor" },
            { text = as_number(book.pages) and tostring(book.pages) or "",
              hint = "Páginas", input_type = "number" },
            { text = as_text(book.publisher), hint = "Editora" },
            { text = as_number(book.year) and tostring(book.year) or "",
              hint = "Ano", input_type = "number" },
            { text = as_text(book.genre), hint = "Gênero" },
            { text = as_text(book.language), hint = "Idioma" },
            { text = "", hint = "Link da capa (vazio = manter a atual)" },
        },
        buttons = { {
            {
                text = "Cancelar",
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = "Salvar",
                is_enter_default = true,
                callback = function()
                    local fields = dialog:getFields()
                    UIManager:close(dialog)
                    if trim(fields[1]) == "" then
                        show_info("Sem título não dá, divo.")
                        return
                    end
                    book.title = trim(fields[1])
                    book.author = trim(fields[2])
                    book.pages = tonumber(trim(fields[3]))
                    book.publisher = trim(fields[4])
                    book.year = tonumber(trim(fields[5]))
                    book.genre = trim(fields[6])
                    book.language = trim(fields[7])
                    stamp(book)
                    local updates = self.data.changes.bookUpdates
                    if not updates then
                        updates = {}
                        self.data.changes.bookUpdates = updates
                    end
                    updates[#updates + 1] = {
                        localId = self:next_local_id(),
                        createdAt = now_iso(),
                        bookId = book.id,
                        title = book.title, author = book.author,
                        pages = book.pages, publisher = book.publisher,
                        year = book.year, genre = book.genre,
                        language = book.language,
                    }
                    self:save_data()
                    local cover_url = trim(fields[8] or "")
                    if cover_url ~= "" then
                        self:download_cover(book, cover_url,
                            function(ok, msg)
                                show_info("Livro atualizado.\n" .. msg)
                                self:back()
                                self:show_book(book)
                            end)
                    else
                        show_info("Livro atualizado.")
                        self:back()
                        self:show_book(book)
                    end
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function KoSummy:delete_book(book)
    UIManager:show(ConfirmBox:new{
        text = "Excluir “" .. (book.title or "") .. "” do Kindle?\n\n"
            .. "Isso apaga o livro da biblioteca local e registra a "
            .. "exclusão: na próxima sincronização ele some do "
            .. "Constela também. Se o livro for editado lá depois "
            .. "da exclusão, ele volta em vez de sumir.",
        ok_text = "Excluir",
        cancel_text = "Cancelar",
        ok_callback = function()
            for i, b in ipairs(self.data.books) do
                if tostring(b.id) == tostring(book.id) then
                    table.remove(self.data.books, i)
                    break
                end
            end
            self:add_tombstone("book", book.id)
            for file, mapped in pairs(self.data.fileMap or {}) do
                if tostring(mapped) == tostring(book.id) then
                    self.data.fileMap[file] = nil
                end
            end
            local deletions = self.data.changes.bookDeletions
            if not deletions then
                deletions = {}
                self.data.changes.bookDeletions = deletions
            end
            deletions[#deletions + 1] = {
                localId = self:next_local_id(),
                createdAt = now_iso(),
                bookId = book.id,
                bookTitle = book.title,
            }
            self:save_data()
            show_info("Livro excluído do Kindle.")
            self:back()
        end,
    })
end

---------------------------------------------------------------------------
-- Estatísticas
---------------------------------------------------------------------------

function KoSummy:show_stats()
    self:load_data()
    self:open_screen(function(scr)
        local L = layout()
        local stats = self:stats()
        local group = VerticalGroup:new{ align = "left" }
        local y = S(14)
        group[#group + 1] = vspan(y)
        local head, head_h = header(scr, L, "Estatísticas", {
            back = function() self:back() end,
            subtitle = "sua jornada, sem nota e sem estrela",
        })
        group[#group + 1] = head
        y = y + head_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Totais
        local total_h = S(80)
        local inner = VerticalGroup:new{ align = "center" }
        inner[#inner + 1] = txt(format_number(stats.paginas), 32,
                                { bold = true })
        inner[#inner + 1] = txt("páginas lidas · " .. stats.lidos
            .. " leituras · " .. stats.hits .. " hits · "
            .. stats.chorumes .. " chorume", 15,
            { color = MID_GRAY, width = L.cw - S(40), align = "center" })
        group[#group + 1] = card(L.cw, total_h,
            fixed(L.cw - S(32), total_h - S(32), inner, "center"),
            { pad = S(16), align = "center" })
        y = y + total_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Lidos por ano (barras)
        local by_year = {}
        for _, book in ipairs(self.data.books) do
            for _, reading in ipairs(book.readings or {}) do
                if reading.status == "lido" then
                    local year = as_number(reading.endYear)
                        or as_number(reading.startYear)
                    if year then by_year[year] = (by_year[year] or 0) + 1 end
                end
            end
        end
        local years = {}
        for year in pairs(by_year) do years[#years + 1] = year end
        table.sort(years, function(a, b) return a > b end)
        local max_count = 1
        for _, year in ipairs(years) do
            if by_year[year] > max_count then max_count = by_year[year] end
        end
        local bars_h = S(280)
        local bars = VerticalGroup:new{ align = "left" }
        bars[#bars + 1] = txt("Lidos por ano", 18, { bold = true })
        bars[#bars + 1] = vspan(S(8))
        local shown = 0
        for _, year in ipairs(years) do
            if shown >= 7 then break end
            shown = shown + 1
            local bar_max = math.floor(L.cw * 0.58)
            local bar_w = math.max(S(10),
                math.floor(bar_max * by_year[year] / max_count))
            local row = HorizontalGroup:new{ align = "center" }
            row[#row + 1] = fixed(S(72), S(28),
                txt(tostring(year), 16, { bold = true }))
            row[#row + 1] = FrameContainer:new{
                radius = S(8), bordersize = 0, padding = 0, margin = 0,
                background = BLACK,
                fixed(bar_w, S(18), txt("", 10)),
            }
            row[#row + 1] = hspan(S(12))
            row[#row + 1] = txt(tostring(by_year[year]), 16)
            bars[#bars + 1] = fixed(L.cw - S(32), S(30), row)
        end
        if shown == 0 then
            bars[#bars + 1] = txt("Sem datas ainda pra montar o gráfico.",
                                  15, { color = MID_GRAY })
        end
        group[#group + 1] = card(L.cw, bars_h, bars, { pad = S(14) })
        y = y + bars_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Emoções mais frequentes + calendário do mês
        local half_h = S(232)
        local half_w = math.floor((L.cw - L.gap) / 2)
        local emotion_counts = {}
        local function count_emotions(list)
            for _, emotion in ipairs(list or {}) do
                local name = emotion.name
                if type(name) == "string" and name ~= "" then
                    emotion_counts[name] = (emotion_counts[name] or 0) + 1
                end
            end
        end
        for _, book in ipairs(self.data.books) do
            for _, reading in ipairs(book.readings or {}) do
                count_emotions(reading.emotions)
            end
            for _, checkin in ipairs(book.checkins or {}) do
                count_emotions(checkin.emotions)
            end
        end
        local top = {}
        for name, count in pairs(emotion_counts) do
            top[#top + 1] = { name = name, count = count }
        end
        table.sort(top, function(a, b) return a.count > b.count end)
        local emo_inner = VerticalGroup:new{ align = "left" }
        emo_inner[#emo_inner + 1] = txt("Emoções que mais voltam", 16,
                                        { bold = true,
                                          width = half_w - S(28) })
        emo_inner[#emo_inner + 1] = vspan(S(8))
        if #top == 0 then
            emo_inner[#emo_inner + 1] = txt(
                "Sua constelação ainda vai nascer nos check-ins.", 15,
                { color = MID_GRAY, width = half_w - S(28), lines = 3 })
        else
            for i = 1, math.min(5, #top) do
                emo_inner[#emo_inner + 1] = txt(
                    "✦ " .. top[i].name .. " · " .. top[i].count, 15,
                    { width = half_w - S(28) })
                emo_inner[#emo_inner + 1] = vspan(S(5))
            end
        end

        local read_days = {}
        for _, day in ipairs(self.data.manualDays or {}) do
            local value = type(day) == "table" and (day.date or day.day) or day
            if type(value) == "string" then read_days[value] = true end
        end
        for _, book in ipairs(self.data.books) do
            for _, checkin in ipairs(book.checkins or {}) do
                if type(checkin.date) == "string" then
                    read_days[checkin.date] = true
                end
            end
        end
        local year = tonumber(os.date("%Y")) or 2026
        local month = tonumber(os.date("%m")) or 1
        if month < 1 or month > 12 then month = 1 end
        local first_wday = tonumber(os.date("%w",
            os.time{ year = year, month = month, day = 1 })) or 0
        -- dezembro: mes seguinte e janeiro do ano que vem (nunca mes 13)
        local next_year = month == 12 and year + 1 or year
        local next_month = month == 12 and 1 or month + 1
        local days_in_month = tonumber(os.date("%d",
            os.time{ year = next_year, month = next_month, day = 0 })) or 30
        local cal_inner = VerticalGroup:new{ align = "left" }
        cal_inner[#cal_inner + 1] = txt(
            MONTHS[month] .. " de " .. year, 16, { bold = true,
                width = half_w - S(28) })
        cal_inner[#cal_inner + 1] = vspan(S(8))
        cal_inner[#cal_inner + 1] = txt("D   S   T   Q   Q   S   S", 13,
                                        { color = MID_GRAY })
        cal_inner[#cal_inner + 1] = vspan(S(5))
        local cells = {}
        for _ = 1, first_wday do cells[#cells + 1] = "   " end
        for day = 1, days_in_month do
            local key = string.format("%04d-%02d-%02d", year, month, day)
            if read_days[key] then
                cells[#cells + 1] = string.format("●%d", day)
            else
                cells[#cells + 1] = string.format("%2d", day)
            end
        end
        local lines = {}
        for i = 1, #cells, 7 do
            local row_cells = {}
            for j = i, math.min(i + 6, #cells) do
                row_cells[#row_cells + 1] = cells[j]
            end
            lines[#lines + 1] = table.concat(row_cells, "  ")
        end
        for _, line in ipairs(lines) do
            cal_inner[#cal_inner + 1] = txt(line, 13)
        end

        local half_row = HorizontalGroup:new{ align = "top" }
        half_row[#half_row + 1] = card(half_w, half_h, emo_inner,
                                       { pad = S(14) })
        half_row[#half_row + 1] = hspan(L.gap)
        half_row[#half_row + 1] = card(half_w, half_h, cal_inner,
                                       { pad = S(14) })
        group[#group + 1] = fixed(L.cw, half_h, half_row)
        y = y + half_h + L.gap
        group[#group + 1] = vspan(L.gap)

        -- Ano atual
        local this_year = by_year[year] or 0
        local year_h = S(56)
        local year_inner = HorizontalGroup:new{ align = "center" }
        year_inner[#year_inner + 1] = fixed(math.floor(L.cw * 0.62),
            year_h - S(20),
            txt("Em " .. year .. " você já leu", 16,
                { width = math.floor(L.cw * 0.62) }))
        year_inner[#year_inner + 1] = txt(this_year .. " livro(s)", 20,
                                          { bold = true })
        group[#group + 1] = card(L.cw, year_h, year_inner, { pad = S(10) })

        local outer = VerticalGroup:new{ align = "left" }
        outer[#outer + 1] = HorizontalGroup:new{
            align = "top", hspan(L.margin), group, hspan(L.margin),
        }
        return outer
    end)
end

---------------------------------------------------------------------------
-- Seletor de emoções em grade de chips (toque alterna intensidade)
---------------------------------------------------------------------------

function KoSummy:pick_emotions(title, on_done, opts)
    opts = opts or {}
    local selected = {}
    if opts.initial then
        local by_id, by_name = {}, {}
        for _, group in ipairs(self:emotion_groups()) do
            for _, emotion in ipairs(group.emotions) do
                by_id[emotion.id] = emotion
                by_name[normalize(emotion.name)] = emotion
            end
        end
        for _, entry in ipairs(opts.initial) do
            local emotion = (entry.emotionId and by_id[entry.emotionId])
                or (entry.name and by_name[normalize(entry.name)])
            if emotion then
                local level = tonumber(entry.intensityLevel) or 1
                if level < 1 then level = 1 end
                if level > 3 then level = 3 end
                selected[emotion.id] = { emotion = emotion, level = level }
            end
        end
    end
    local groups = self:emotion_groups()
    local group_index = 1

    local function current_result()
        local result = {}
        for _, entry in pairs(selected) do
            result[#result + 1] = {
                emotionId = entry.emotion.id,
                name = entry.emotion.name,
                group = entry.emotion.group or entry.emotion.groupName,
                intensity = INTENSITY_LABELS[entry.level],
                intensityLevel = entry.level,
            }
        end
        table.sort(result, function(a, b)
            local an, bn = as_number(a.emotionId), as_number(b.emotionId)
            if an and bn then return an < bn end
            return tostring(a.emotionId) < tostring(b.emotionId)
        end)
        return result
    end

    local function show_group()
        local group = groups[group_index]
        self:open_screen(function(scr)
            local L = layout()
            local outer_group = VerticalGroup:new{ align = "left" }
            local y = S(14)
            outer_group[#outer_group + 1] = vspan(y)
            local count = 0
            for _ in pairs(selected) do count = count + 1 end
            local head, head_h = header(scr, L, title, {
                subtitle = group.group .. " · " .. group_index .. "/"
                    .. #groups .. " · " .. count .. " marcada(s)",
                title_size = 20,
            })
            outer_group[#outer_group + 1] = head
            y = y + head_h + S(6)
            outer_group[#outer_group + 1] = vspan(S(6))
            outer_group[#outer_group + 1] = fixed(L.cw, S(26),
                txt("Toque: leve → presente → me atravessou → tira",
                    14, { color = MID_GRAY, width = L.cw }))
            y = y + S(26) + L.gap
            outer_group[#outer_group + 1] = vspan(L.gap)

            local chip_w = math.floor((L.cw - L.gap) / 2)
            local chip_h = S(66)
            local emotions = group.emotions
            for row_i = 0, math.ceil(#emotions / 2) - 1 do
                local row = HorizontalGroup:new{ align = "center" }
                for col_i = 0, 1 do
                    local emotion = emotions[row_i * 2 + col_i + 1]
                    if col_i > 0 then row[#row + 1] = hspan(L.gap) end
                    if emotion then
                        local entry = selected[emotion.id]
                        local x = L.margin + col_i * (chip_w + L.gap)
                        local label = (entry and "✦ " or "")
                            .. as_text(emotion.name)
                        local sub = entry
                            and INTENSITY_LABELS[entry.level] or nil
                        row[#row + 1] = button(scr, x, y, chip_w, chip_h,
                            label, function()
                                local current = selected[emotion.id]
                                if not current then
                                    selected[emotion.id] =
                                        { emotion = emotion, level = 1 }
                                elseif current.level < 3 then
                                    current.level = current.level + 1
                                else
                                    selected[emotion.id] = nil
                                end
                                self:back()
                                show_group()
                            end, {
                                size = 16, bold = entry ~= nil,
                                dark = entry ~= nil, sub = sub,
                            })
                    else
                        row[#row + 1] = fixed(chip_w, chip_h, txt("", 10))
                    end
                end
                outer_group[#outer_group + 1] = fixed(L.cw, chip_h, row)
                y = y + chip_h + L.gap
                outer_group[#outer_group + 1] = vspan(L.gap)
            end

            -- Navegação entre grupos + concluir/voltar
            local nav_h = S(52)
            local nav_w = math.floor((L.cw - 3 * L.gap) / 4)
            local nav = HorizontalGroup:new{ align = "center" }
            local nav_items = {
                { "‹ Grupo", function()
                    if group_index > 1 then
                        group_index = group_index - 1
                        self:back(); show_group()
                    end
                end, group_index <= 1 },
                { "Grupo ›", function()
                    if group_index < #groups then
                        group_index = group_index + 1
                        self:back(); show_group()
                    end
                end, group_index >= #groups },
                { opts.back_text or "Voltar", function()
                    self:back()
                    if opts.on_back then opts.on_back(current_result()) end
                end, false },
                { opts.done_text or "Concluir", function()
                    self:back()
                    on_done(current_result())
                end, false },
            }
            for i, item in ipairs(nav_items) do
                if i > 1 then nav[#nav + 1] = hspan(L.gap) end
                local x = L.margin + (i - 1) * (nav_w + L.gap)
                nav[#nav + 1] = button(scr, x, y, nav_w, nav_h, item[1],
                    item[2], { size = 15, bold = i == 4,
                               dark = i == 4, soft = item[3] })
            end
            outer_group[#outer_group + 1] = fixed(L.cw, nav_h, nav)

            local outer = VerticalGroup:new{ align = "left" }
            outer[#outer + 1] = HorizontalGroup:new{
                align = "top", hspan(L.margin), outer_group, hspan(L.margin),
            }
            return outer
        end, function(direction)
            if direction == "west" and group_index < #groups then
                group_index = group_index + 1
                self:back(); show_group()
            elseif direction == "east" and group_index > 1 then
                group_index = group_index - 1
                self:back(); show_group()
            end
            return true
        end)
    end
    show_group()
end

---------------------------------------------------------------------------
-- Revisão do check-in (visual novo, mesmo fluxo da v1.1)
---------------------------------------------------------------------------

function KoSummy:checkin_review(book, info, draft)
    local percent = self:checkin_percent(book, draft.page, info)
    self:open_screen(function(scr)
        local L = layout()
        local group = VerticalGroup:new{ align = "left" }
        local y = S(14)
        group[#group + 1] = vspan(y)
        local head, head_h = header(scr, L, "Revisão do check-in", {
            subtitle = "só salva quando você mandar, divo",
            title_size = 21,
        })
        group[#group + 1] = head
        y = y + head_h + L.gap
        group[#group + 1] = vspan(L.gap)

        local card_h = S(440)
        local cover_w = math.floor(L.cw * 0.34)
        local cover_h = math.floor(cover_w * 1.42)
        local text_w = L.cw - cover_w - L.gap * 3
        local texts = VerticalGroup:new{ align = "left" }
        texts[#texts + 1] = txt(book.title or "", 21,
                                { bold = true, width = text_w, lines = 3 })
        texts[#texts + 1] = txt(book.author or "", 16,
                                { color = MID_GRAY, width = text_w })
        texts[#texts + 1] = vspan(S(14))
        texts[#texts + 1] = txt(
            draft.page and ("Página " .. draft.page)
                or "Sem página marcada", 26, { bold = true, width = text_w })
        if percent then
            texts[#texts + 1] = txt(percent .. "% do livro", 16,
                                    { color = MID_GRAY, width = text_w })
        end
        texts[#texts + 1] = vspan(S(16))
        local emo = emotions_text(draft.emotions)
        texts[#texts + 1] = txt(emo or "Sem emoções marcadas", 16,
                                { width = text_w, lines = 3 })
        texts[#texts + 1] = vspan(S(12))
        texts[#texts + 1] = txt(
            (draft.comment and draft.comment ~= "")
                and ("“" .. draft.comment .. "”") or "Sem comentário",
            16, { width = text_w, lines = 3 })
        local row = HorizontalGroup:new{ align = "top" }
        row[#row + 1] = self:cover_widget(book, cover_w, cover_h)
        row[#row + 1] = hspan(L.gap * 2)
        row[#row + 1] = fixed(text_w, card_h - S(36), texts)
        group[#group + 1] = card(L.cw, card_h, row, { pad = S(14) })
        y = y + card_h + L.gap
        group[#group + 1] = vspan(L.gap)

        local btn_h = S(56)
        group[#group + 1] = button(scr, L.margin, y, L.cw, btn_h,
            "Salvar check-in", function()
                self:back()
                self:save_checkin(book, draft.page, info,
                                  draft.emotions, draft.comment or "")
            end, { size = 19, bold = true, dark = true })
        y = y + btn_h + L.gap
        group[#group + 1] = vspan(L.gap)
        local half_w = math.floor((L.cw - L.gap) / 2)
        local foot = HorizontalGroup:new{ align = "center" }
        foot[#foot + 1] = button(scr, L.margin, y, half_w, btn_h,
            "Voltar e editar", function()
                self:back()
                self:checkin_edit_menu(book, info, draft)
            end, { size = 16, soft = true })
        foot[#foot + 1] = hspan(L.gap)
        foot[#foot + 1] = button(scr, L.margin + half_w + L.gap, y,
            half_w, btn_h, "Cancelar", function() self:back() end,
            { size = 16, soft = true })
        group[#group + 1] = fixed(L.cw, btn_h, foot)

        local outer = VerticalGroup:new{ align = "left" }
        outer[#outer + 1] = HorizontalGroup:new{
            align = "top", hspan(L.margin), group, hspan(L.margin),
        }
        return outer
    end)
end

function KoSummy:checkin_edit_menu(book, info, draft)
    local dialog
    local function edit(step)
        return function()
            UIManager:close(dialog)
            draft.return_to_review = true
            step()
        end
    end
    dialog = ButtonDialog:new{
        title = "Editar check-in — " .. (book.title or ""),
        buttons = {
            { { text = "Editar página", callback = edit(function()
                self:checkin_page(book, info, draft)
            end) } },
            { { text = "Editar emoções", callback = edit(function()
                self:checkin_emotions(book, info, draft)
            end) } },
            { { text = "Editar comentário", callback = edit(function()
                self:checkin_comment(book, info, draft)
            end) } },
            { { text = "Voltar pra revisão", callback = function()
                UIManager:close(dialog)
                self:checkin_review(book, info, draft)
            end } },
        },
    }
    UIManager:show(dialog)
end

---------------------------------------------------------------------------
-- Entrada: menu Ferramentas (topo) + ações Dispatcher (Aleph/gestos)
---------------------------------------------------------------------------

function KoSummy:onDispatcherRegisterActions()
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not ok or not Dispatcher then return end
    pcall(function() Dispatcher:registerAction("kosummy_open", {
        category = "none",
        event = "KoSummyOpen",
        title = "Abrir KoSummy",
        general = true, -- aparece no gerenciador (Aleph) e no leitor
    }) end)
    pcall(function() Dispatcher:registerAction("kosummy_checkin", {
        category = "none",
        event = "KoSummyCheckin",
        title = "Check-in KoSummy",
        general = true,
    }) end)
end

function KoSummy:onKoSummyOpen()
    local ok, err = pcall(function() self:show_home() end)
    if not ok then show_error(err) end
    return true
end

function KoSummy:onKoSummyCheckin()
    local ok, err = pcall(function()
        self:load_data()
        if self.ui and self.ui.document then
            self:checkin_open_book()
        else
            self:show_home()
        end
    end)
    if not ok then show_error(err) end
    return true
end

-- Hooks de leitura do registro automático. Todos blindados: erro
-- aqui é engolido em silêncio, nunca fecha o KOReader.
function KoSummy:onReaderReady()
    pcall(function() self:auto_register_open_book() end)
    return true
end

function KoSummy:onPageUpdate(pageno)
    pcall(function()
        if not self._auto_current then
            self:auto_register_open_book()
        end
        -- pageno e pagina de TELA; com paginas estaveis quem vale
        -- e a do pagemap, a mesma que o rodape mostra.
        local info = self:open_book_info()
        self:auto_progress(info and info.page or as_number(pageno),
                           false, info)
    end)
    return true
end

function KoSummy:onCloseDocument()
    pcall(function()
        local current = self._auto_current
        if current then
            local info = self:open_book_info()
            self:auto_progress(info and info.page or current.lastPage,
                               true, info)
            local book = nil
            for _, candidate in ipairs(self.data.books) do
                if candidate.id == current.bookId then
                    book = candidate
                    break
                end
            end
            self._auto_current = nil
            if book then
                -- Oferecer finalizar depois que a tela de leitura sai,
                -- sem travar o fechamento do livro.
                if UIManager.scheduleIn then
                    UIManager:scheduleIn(0.5, guarded(function()
                        self:maybe_offer_finish(book)
                    end))
                else
                    self:maybe_offer_finish(book)
                end
            end
        end
    end)
    return true
end

function KoSummy:onSuspend()
    pcall(function()
        if self._auto_current then
            local info = self:open_book_info()
            self:auto_progress(info and info.page
                               or self._auto_current.lastPage, true, info)
        end
    end)
    return true
end

function KoSummy:init()
    pcall(function() self:onDispatcherRegisterActions() end)
    -- Auto-atualização via Kodrop: checa logo após iniciar, sem
    -- travar a abertura. Só pergunta se houver versão maior.
    pcall(function()
        if UIManager.scheduleIn then
            UIManager:scheduleIn(2, guarded(function()
                self:check_updates()
            end))
        end
    end)
    if self.ui and self.ui.menu
       and self.ui.menu.registerToMainMenu then
        pcall(function() self.ui.menu:registerToMainMenu(self) end)
    end
end

function KoSummy:addToMainMenu(menu_items)
    menu_items.kosummy = {
        text = "KoSummy",
        sorting_hint = "tools",
        callback = guarded(function() self:show_home() end),
    }
end

-- Check-in do livro aberto quando ele não é reconhecido na biblioteca.
function KoSummy:checkin_open_book()
    self:load_data()
    local info = self:open_book_info()
    local book = self:match_open_book(info)
    if book then
        self:checkin_book(book, info)
        return
    end
    local dialog
    local buttons = {}
    local stats = self:stats()
    if stats.current then
        local current = stats.current.book
        buttons[#buttons + 1] = { {
            text = "É o que estou lendo: " .. as_text(current.title),
            callback = function()
                UIManager:close(dialog)
                if info and info.file then
                    self.data.fileMap[info.file] = current.id
                end
                self:checkin_book(current, info)
            end,
        } }
    end
    buttons[#buttons + 1] = { {
        text = "Buscar na biblioteca",
        callback = function()
            UIManager:close(dialog)
            self:search_books()
            show_info("Ache o livro, abra a ficha e toque em Check-in.")
        end,
    } }
    buttons[#buttons + 1] = { {
        text = "Adicionar como livro novo",
        callback = function()
            UIManager:close(dialog)
            self:add_book(info and info.title, function(new_book)
                if info and info.file then
                    self.data.fileMap[info.file] = new_book.id
                end
                self:checkin_book(new_book, info)
            end)
        end,
    } }
    buttons[#buttons + 1] = { {
        text = "Cancelar",
        callback = function() UIManager:close(dialog) end,
    } }
    dialog = ButtonDialog:new{
        title = "Não reconheci o livro aberto. Qual é ele?",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- Expõe internos para testes fora do Kindle (inofensivo no aparelho).
KoSummy._internals = {
    json = json,
    normalize = normalize,
    emotions_text = emotions_text,
    format_date = format_date,
    intensity_label = intensity_label,
    empty_data = empty_data,
    version = PLUGIN_VERSION,
    compare_versions = compare_versions,
    find_kodrop_update = find_kodrop_update,
    apply_kodrop_update = apply_kodrop_update,
    fetch_github_update = fetch_github_update,
    validate_downloaded_update = validate_downloaded_update,
    install_github_update = install_github_update,
    apply_update_contents = apply_update_contents,
    github_update_url = github_update_url,
    merge_sync = merge_sync,
    build_sync_state = build_sync_state,
    canonical_encode = canonical_encode,
    deep_copy = deep_copy,
    b64_encode = b64_encode,
    b64_decode = b64_decode,
    b64_encode_pure = b64_encode_pure,
    b64_decode_pure = b64_decode_pure,
    token_search_dirs = token_search_dirs,
    sync_url = SYNC_URL,
    fnv1a_hex = fnv1a_hex,
    cover_sync_url = cover_sync_url,
    valid_cover_sync = valid_cover_sync,
    pick_cover_sync = pick_cover_sync,
    sync_covers = sync_covers,
    cover_sync_limit = COVER_SYNC_LIMIT,
}

return KoSummy

