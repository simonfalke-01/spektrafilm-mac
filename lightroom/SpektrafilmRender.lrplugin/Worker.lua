local LrApplication = import "LrApplication"
local LrExportSession = import "LrExportSession"
local LrFileUtils = import "LrFileUtils"
local LrMD5 = import "LrMD5"
local LrPathUtils = import "LrPathUtils"
local LrTasks = import "LrTasks"

local plugin = _PLUGIN
local child = LrPathUtils.child
local root = child(LrPathUtils.getStandardFilePath("home"), "Library/Application Support/Spektrafilm/Lightroom Render")
local catalogPath = child(root, "Spektrafilm Render.lrcat")
local nestedCatalogPath = child(child(root, "Spektrafilm Render"), "Spektrafilm Render.lrcat")
local jobs = child(root, "Jobs")
local profiles = { sRGB = true, AdobeRGB = true, ProPhotoRGB = true }

local function scratchCatalog()
    local catalog = LrApplication.activeCatalog()
    if catalog then
        local path = catalog:getPath()
        if path == catalogPath or path == nestedCatalogPath then return catalog end
    end
end

local function number(value)
    local result = tonumber(value)
    assert(result and result == result and math.abs(result) ~= math.huge, "Invalid numeric Lightroom value")
    return result
end

local function decodeValue(kind, value)
    if kind == "n" then return number(value) end
    if kind == "s" then
        assert(#value % 2 == 0 and not value:find("[^0-9a-f]"), "Invalid Lightroom text encoding")
        return (value:gsub("..", function(pair) return string.char(tonumber(pair, 16)) end))
    end
    if kind == "b" then
        assert(value == "0" or value == "1", "Invalid Lightroom Boolean")
        return value == "1"
    end
    if kind == "a" then
        local list = {}
        if value ~= "" then
            for item in (value .. ","):gmatch("([^,]*),") do
                assert(item:match("^%-?%d+$"), "Invalid integer in Lightroom settings")
                list[#list + 1] = number(item)
            end
        end
        return list
    end
    error("Unknown Lightroom setting type")
end

local function readRequest(path)
    local file = assert(io.open(path, "rb"))
    local data = file:read(65537)
    file:close()
    assert(data and #data <= 65536, "Invalid Lightroom render request size")

    local version, profile, expires, records = (data .. "\n"):match("^([^\n]*)\n([^\n]*)\n([^\n]*)\n(.*)$")
    assert(version == "SPEKTRAFILM-1" and profiles[profile], "Invalid Lightroom render request")
    local now = os.time()
    local deadline = number(expires)
    assert(deadline >= now and deadline <= now + 120, "The Spektrafilm render request expired")

    local settings = {}
    for line in records:gmatch("([^\n]+)\n") do
        local key, kind, value = line:match("^([A-Za-z][A-Za-z0-9_]*)\t([nsab])\t(.*)$")
        assert(key and settings[key] == nil, "Invalid or repeated Lightroom setting")
        settings[key] = decodeValue(kind, value)
    end
    return profile, settings, LrMD5.digest(records)
end

local function presetFor(settings, digest)
    local name = "Spektrafilm Render " .. digest
    for _, preset in ipairs(LrApplication.getDevelopPresetsForPlugin(plugin) or {}) do
        if preset:getName() == name then return preset end
    end
    return assert(LrApplication.addDevelopPresetForPlugin(plugin, name, settings), "Lightroom could not create a Develop preset")
end

local function render(folder, request)
    local profile, settings, digest = readRequest(request)
    local catalog = assert(scratchCatalog(), "Open the dedicated Spektrafilm Render catalog")
    local input = child(folder, "Scan.tif")
    local output = child(folder, "Export")
    assert(LrFileUtils.exists(input) == "file", "Missing Spektrafilm scan")
    LrFileUtils.createDirectory(output)
    assert(LrFileUtils.exists(output) == "directory", "Could not prepare the Lightroom export directory")

    local preset = next(settings) and presetFor(settings, digest)
    local photo
    catalog:withWriteAccessDo("Import Spektrafilm scan", function()
        assert(scratchCatalog(), "The Lightroom catalog changed before import")
        photo = assert(catalog:addPhoto(input), "Lightroom could not import the scan")
    end, { timeout = 5 })
    assert(photo, "Lightroom could not write to the scratch catalog")
    if preset then
        local status = catalog:withWriteAccessDo("Apply Spektrafilm post-scan grade", function()
            assert(scratchCatalog(), "The Lightroom catalog changed before grading")
            photo:applyDevelopPreset(preset, plugin)
        end, { timeout = 5 })
        assert(status == "executed", "Lightroom could not apply the Develop preset")
    end

    local session = LrExportSession {
        photosToExport = { photo },
        exportSettings = {
            LR_exportServiceProvider = "com.adobe.ag.export.file",
            LR_export_destinationType = "specificFolder",
            LR_export_destinationPathPrefix = output,
            LR_export_useSubfolder = false,
            LR_collisionHandling = "skip",
            LR_format = "TIFF",
            LR_export_bitDepth = 16,
            LR_export_colorSpace = profile,
            LRtiff_compressionMethod = "compressionMethod_None",
            LR_size_doConstrain = false,
            LR_outputSharpeningOn = false,
            LR_useWatermark = false,
            LR_reimportExportedPhoto = false,
        },
    }
    session:doExportOnCurrentTask()
    for _, rendition in session:renditions() do
        local ok, path = rendition:waitForRender()
        assert(ok and path, path or "Lightroom failed to render the scan")
        assert(LrPathUtils.parent(path) == output and LrFileUtils.exists(path) == "file", "Unexpected Lightroom export path")
        assert(LrFileUtils.move(path, child(folder, "Result.tif")), "Could not return the Lightroom render")
        return
    end
    error("Lightroom returned no TIFF rendition")
end

local function complete(folder, name, content)
    local temporary = child(folder, name .. ".tmp")
    local file = io.open(temporary, "wb")
    if file then
        file:write(content)
        file:close()
        LrFileUtils.move(temporary, child(folder, name))
    end
end

LrTasks.startAsyncTask(function()
    while plugin.enabled do
        if LrFileUtils.exists(root) == "directory" then
            local ok, catalog = LrTasks.pcall(scratchCatalog)
            local file = io.open(child(root, "worker.status"), "wb")
            if file then
                file:write(ok and catalog and "ready" or "wrong catalog")
                file:close()
            end
        end
        LrTasks.sleep(1)
    end
end)

LrTasks.startAsyncTask(function()
    local jobName = "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"
    while plugin.enabled do
        if scratchCatalog() and LrFileUtils.exists(jobs) == "directory" then
            for folder in LrFileUtils.directoryEntries(jobs) do
                if LrPathUtils.leafName(folder):match(jobName) and LrFileUtils.exists(folder) == "directory" then
                    local request = child(folder, "request")
                    local claimed = child(folder, "in-progress")
                    if LrFileUtils.exists(request) == "file" and not LrFileUtils.exists(claimed)
                        and LrFileUtils.move(request, claimed) then
                        local ok, message = LrTasks.pcall(render, folder, claimed)
                        complete(folder, "reply", ok and "OK" or tostring(message):sub(1, 2000))
                    end
                end
            end
        end
        LrTasks.sleep(0.15)
    end
end)
