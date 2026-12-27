-- OBS Tools > Scripts. This does not use or change the active recording profile.
local obs = obslua
local output, encoder, folder, preset, bitrate, gpu
local request = 0

function script_description()
    return "AnyGPU Solo AV2 — video-only .obu. Select a folder, then use Start and Stop here. Raw playback defaults to 60 fps."
end

function script_defaults(settings)
    obs.obs_data_set_default_int(settings, "bitrate", 8000)
    obs.obs_data_set_default_string(settings, "preset", "quality")
end

function script_update(settings)
    folder = obs.obs_data_get_string(settings, "folder")
    preset = obs.obs_data_get_string(settings, "preset")
    bitrate = obs.obs_data_get_int(settings, "bitrate")
    gpu = obs.obs_data_get_int(settings, "gpu")
end

local function stop()
    if output then
        if obs.obs_output_active(output) then obs.obs_output_stop(output) end
        obs.obs_output_release(output)
        output = nil
    end
    if encoder then obs.obs_encoder_release(encoder) end
    encoder = nil
    return false
end

local function start()
    if output and obs.obs_output_active(output) then return false end
    stop()
    if not folder or folder == "" then
        obs.script_log(obs.LOG_ERROR, "Choose a destination folder first.")
        return false
    end
    local path = folder .. os.date("/Solo-AV2-%Y%m%d-%H%M%S.obu")
    local settings = obs.obs_data_create()
    obs.obs_data_set_string(settings, "path", path)
    obs.obs_data_set_string(settings, "preset", preset)
    obs.obs_data_set_int(settings, "bitrate", bitrate)
    obs.obs_data_set_int(settings, "gpu", gpu)
    encoder = obs.obs_video_encoder_create("anygpuav2_solo", "Solo AV2", settings, nil)
    output = obs.obs_output_create("anygpuav2_file_output", "Solo AV2 file", settings, nil)
    obs.obs_data_release(settings)
    if not encoder or not output then
        obs.script_log(obs.LOG_ERROR, "Load the AnyGPU AV2 plugin and restart OBS.")
        return stop()
    end
    obs.obs_encoder_set_video(encoder, obs.obs_get_video())
    obs.obs_output_set_video_encoder(output, encoder)
    if not obs.obs_output_start(output) then
        obs.script_log(obs.LOG_ERROR, "Could not start AV2 output: " .. path)
        return stop()
    end
    obs.script_log(obs.LOG_INFO, "Recording " .. path)
    return false
end

local function update()
    if encoder then
        request = request + 1
        local settings = obs.obs_encoder_get_settings(encoder)
        obs.obs_data_set_int(settings, "bitrate", bitrate)
        obs.obs_data_set_int(settings, "keyframe_request", request)
        obs.obs_encoder_update(encoder, settings)
        obs.obs_data_release(settings)
    end
    return false
end

function script_properties()
    local p = obs.obs_properties_create()
    obs.obs_properties_add_path(p, "folder", "Output folder", obs.OBS_PATH_DIRECTORY, "", nil)
    obs.obs_properties_add_int(p, "gpu", "Vulkan GPU index", 0, 64, 1)
    obs.obs_properties_add_int(p, "bitrate", "Bitrate (kbps)", 500, 100000, 250)
    local list = obs.obs_properties_add_list(p, "preset", "Preset", obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_STRING)
    for _, name in ipairs({"quality", "balanced", "fast"}) do
        obs.obs_property_list_add_string(list, name, name)
    end
    obs.obs_properties_add_button(p, "start_av2", "Start AV2", start)
    obs.obs_properties_add_button(p, "update_av2", "Apply bitrate + force keyframe", update)
    obs.obs_properties_add_button(p, "stop_av2", "Stop AV2", stop)
    return p
end

function script_unload() stop() end
