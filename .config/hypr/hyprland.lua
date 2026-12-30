local terminal = "alacritty"
local file_manager = "thunar"
local menu = "quickshell ipc call launcher toggle"
local main_mod = "SUPER"
local window_keyboard_layouts = {}
local keyboard_layout = 0

local function set_keyboard_layout(layout)
    if layout ~= keyboard_layout then
        keyboard_layout = layout
        hl.exec_cmd("hyprctl switchxkblayout all " .. layout)
    end
end

hl.on("window.active", function(window)
    if window then
        set_keyboard_layout(window_keyboard_layouts[window.stable_id] or 0)
    end
end)

hl.on("window.close", function(window)
    window_keyboard_layouts[window.stable_id] = nil
end)

-- Let new outputs initialize before the topology reconciler assigns their roles.
hl.monitor({ output = "", mode = "highres", position = "auto", scale = "auto" })

local topology = { main = nil, secondary = nil }
local workspace_rule_cache = { main = {}, secondary = {} }
local active_workspace_rules = { main = {}, secondary = {} }
local reconcile_timer = nil
local session_started = false
local quickshell_launch_pending = false

local function is_builtin_monitor(monitor)
    local connector = monitor.name:match("^([^-]+)")
    connector = connector and connector:upper() or ""
    return connector == "EDP" or connector == "LVDS" or connector == "DSI"
end

local function monitor_before(a, b)
    local a_area = a.width * a.height
    local b_area = b.width * b.height
    return a_area == b_area and a.name < b.name or a_area > b_area
end

local function discover_monitor_roles()
    local monitors = hl.get_monitors()
    local builtins = {}

    if #monitors == 0 then
        return nil, nil, {}
    end

    for _, monitor in ipairs(monitors) do
        if is_builtin_monitor(monitor) then
            table.insert(builtins, monitor)
        end
    end

    table.sort(monitors, monitor_before)
    table.sort(builtins, monitor_before)

    local main = builtins[1] or monitors[1]
    local remaining = {}
    for _, monitor in ipairs(monitors) do
        if monitor.name ~= main.name then
            table.insert(remaining, monitor)
        end
    end
    table.sort(remaining, monitor_before)

    return main, remaining[1], remaining
end

local function desired_scale(monitor)
    return is_builtin_monitor(monitor) and 1.5 or "auto"
end

local function logical_size(monitor)
    local width = monitor.width
    local height = monitor.height
    if monitor.transform % 2 == 1 then
        width, height = height, width
    end

    local scale = is_builtin_monitor(monitor) and 1.5 or monitor.scale
    scale = scale > 0 and scale or 1
    return math.floor(width / scale + 0.5), math.floor(height / scale + 0.5)
end

local function configure_monitors(main, remaining)
    hl.monitor({
        output = main.name,
        mode = "highres",
        position = "0x0",
        scale = desired_scale(main),
    })

    local main_width, main_height = logical_size(main)
    local secondary = remaining[1]
    if secondary then
        local secondary_width, secondary_height = logical_size(secondary)
        local secondary_y = is_builtin_monitor(main) and -secondary_height or main_height
        hl.monitor({
            output = secondary.name,
            mode = "highres",
            position = tostring(math.floor((main_width - secondary_width) / 2)) .. "x" .. secondary_y,
            scale = desired_scale(secondary),
        })
    end

    local x = main_width
    for i = 2, #remaining do
        local monitor = remaining[i]
        hl.monitor({
            output = monitor.name,
            mode = "highres",
            position = tostring(x) .. "x0",
            scale = desired_scale(monitor),
        })
        x = x + logical_size(monitor)
    end
end

local function activate_workspace_rule(role, workspace, monitor_name, layout)
    local workspace_cache = workspace_rule_cache[role][workspace] or {}
    workspace_rule_cache[role][workspace] = workspace_cache

    local old_rule = active_workspace_rules[role][workspace]
    local rule = workspace_cache[monitor_name]
    if old_rule and old_rule ~= rule and old_rule:is_enabled() then
        old_rule:set_enabled(false)
    end

    if not rule then
        rule = hl.workspace_rule({
            workspace = tostring(workspace),
            monitor = monitor_name,
            layout = layout,
        })
        workspace_cache[monitor_name] = rule
    elseif not rule:is_enabled() then
        rule:set_enabled(true)
    end

    active_workspace_rules[role][workspace] = rule
end

local function disable_secondary_workspace_rules()
    for workspace = 11, 16 do
        local rule = active_workspace_rules.secondary[workspace]
        if rule and rule:is_enabled() then
            rule:set_enabled(false)
        end
        active_workspace_rules.secondary[workspace] = nil
    end
end

local function move_existing_workspace(workspace_id, monitor_name)
    local workspace = hl.get_workspace(tostring(workspace_id))
    if workspace and workspace.monitor and workspace.monitor.name ~= monitor_name then
        hl.dispatch(hl.dsp.workspace.move({ workspace = workspace, monitor = monitor_name }))
    end
end

local function configure_workspaces(main_name, secondary_name)
    for workspace = 1, 6 do
        activate_workspace_rule("main", workspace, main_name, workspace == 2 and "master" or nil)
        move_existing_workspace(workspace, main_name)
    end

    if not secondary_name then
        disable_secondary_workspace_rules()
        return
    end

    for workspace = 11, 16 do
        activate_workspace_rule("secondary", workspace, secondary_name)
        move_existing_workspace(workspace, secondary_name)
    end
end

local function reconcile_topology()
    reconcile_timer = nil

    local main, secondary, remaining = discover_monitor_roles()
    if not main then
        topology.main = nil
        topology.secondary = nil
        disable_secondary_workspace_rules()
        return
    end

    topology.main = main.name
    topology.secondary = secondary and secondary.name or nil
    configure_monitors(main, remaining)
    configure_workspaces(topology.main, topology.secondary)

    if quickshell_launch_pending then
        quickshell_launch_pending = false
        hl.exec_cmd([[zsh -fc '
            set -a
            if [ -f "$HOME/.extra-env" ]; then
                source "$HOME/.extra-env" || exit
            fi
            exec quickshell -n -d
        ']])
    end
end

local function schedule_topology_reconcile()
    if reconcile_timer and reconcile_timer:is_enabled() then
        reconcile_timer:set_timeout(100)
        return
    end

    reconcile_timer = hl.timer(reconcile_topology, { timeout = 100, type = "oneshot" })
end

hl.on("monitor.added", function()
    schedule_topology_reconcile()
    if session_started then
        hl.exec_cmd("sleep 1 && ~/.config/hypr/scripts/wallpaper-selector.sh --restore")
    end
end)
hl.on("monitor.removed", schedule_topology_reconcile)
hl.on("hyprland.start", function()
    session_started = true
    quickshell_launch_pending = true
    schedule_topology_reconcile()
end)
hl.on("config.reloaded", function()
    -- The headless config verifier also emits this event, but has no monitors.
    if #hl.get_monitors() > 0 then
        session_started = true
        schedule_topology_reconcile()
    end
end)

hl.on("hyprland.start", function()
    hl.exec_cmd("hypridle")
    hl.exec_cmd("blueman-applet")
    hl.exec_cmd("awww-daemon")
    hl.exec_cmd("sleep 1 && ~/.config/hypr/scripts/wallpaper-selector.sh --restore")
    hl.exec_cmd("go run -C ~/repos/github/deej ~/repos/github/deej/pkg/deej/cmd/main.go")
    hl.exec_cmd("systemctl --user start hyprpolkitagent")
end)

hl.env("XCURSOR_SIZE", "24")
hl.env("HYPRCURSOR_SIZE", "24")

hl.config({
    general = {
        gaps_in = 5,
        gaps_out = 20,
        border_size = 2,
        col = {
            active_border = {
                colors = { "rgba(33ccffee)", "rgba(00ff99ee)" },
                angle = 45,
            },
            inactive_border = "rgba(595959aa)",
        },
        resize_on_border = false,
        allow_tearing = false,
        layout = "dwindle",
    },
    cursor = {
        no_warps = true,
    },
    render = {
        -- Avoid fullscreen HDR mode switches on the 8-bit desktop output.
        cm_auto_hdr = 0,
    },
    decoration = {
        rounding = 10,
        rounding_power = 2,
        active_opacity = 1.0,
        inactive_opacity = 1.0,
        shadow = {
            enabled = false,
            range = 4,
            render_power = 3,
            color = "rgba(1a1a1aee)",
        },
        blur = {
            enabled = true,
        },
    },
    animations = {
        enabled = true,
    },
    dwindle = {
        preserve_split = true,
    },
    master = {
        new_status = "master",
    },
    misc = {
        force_default_wallpaper = -1,
        disable_hyprland_logo = false,
    },
    debug = {
        vfr = true,
    },
    input = {
        kb_layout = "us,bg",
        kb_variant = ",phonetic",
        kb_model = "",
        kb_options = "caps:escape",
        kb_rules = "",
        repeat_rate = 35,
        repeat_delay = 200,
        follow_mouse = 1,
        sensitivity = 0,
        touchpad = {
            natural_scroll = false,
            scroll_factor = 0.7,
        },
    },
})

hl.curve("easeOutQuint", { type = "bezier", points = { { 0.23, 1 }, { 0.32, 1 } } })
hl.curve("easeInOutCubic", { type = "bezier", points = { { 0.65, 0.05 }, { 0.36, 1 } } })
hl.curve("linear", { type = "bezier", points = { { 0, 0 }, { 1, 1 } } })
hl.curve("almostLinear", { type = "bezier", points = { { 0.5, 0.5 }, { 0.75, 1 } } })
hl.curve("quick", { type = "bezier", points = { { 0.15, 0 }, { 0.1, 1 } } })

hl.animation({ leaf = "global", enabled = true, speed = 1, bezier = "default" })
hl.animation({ leaf = "border", enabled = true, speed = 5.39, bezier = "easeOutQuint" })
hl.animation({ leaf = "windows", enabled = true, speed = 4.79, bezier = "easeOutQuint" })
hl.animation({ leaf = "windowsIn", enabled = true, speed = 4.1, bezier = "easeOutQuint", style = "popin 87%" })
hl.animation({ leaf = "windowsOut", enabled = true, speed = 1.49, bezier = "linear", style = "popin 87%" })
hl.animation({ leaf = "fadeIn", enabled = true, speed = 1.73, bezier = "almostLinear" })
hl.animation({ leaf = "fadeOut", enabled = true, speed = 1.46, bezier = "almostLinear" })
hl.animation({ leaf = "fade", enabled = true, speed = 3.03, bezier = "quick" })
hl.animation({ leaf = "layers", enabled = true, speed = 3.81, bezier = "easeOutQuint" })
hl.animation({ leaf = "layersIn", enabled = true, speed = 4, bezier = "easeOutQuint", style = "fade" })
hl.animation({ leaf = "layersOut", enabled = true, speed = 1.5, bezier = "linear", style = "fade" })
hl.animation({ leaf = "fadeLayersIn", enabled = true, speed = 1.79, bezier = "almostLinear" })
hl.animation({ leaf = "fadeLayersOut", enabled = true, speed = 1.39, bezier = "almostLinear" })
hl.animation({ leaf = "workspaces", enabled = false, speed = 1.94, bezier = "almostLinear", style = "fade" })
hl.animation({ leaf = "workspacesIn", enabled = false, speed = 1.21, bezier = "almostLinear", style = "fade" })
hl.animation({ leaf = "workspacesOut", enabled = false, speed = 1.94, bezier = "almostLinear", style = "fade" })
hl.animation({ leaf = "zoomFactor", enabled = true, speed = 7, bezier = "quick" })
hl.animation({ leaf = "specialWorkspaceIn", enabled = true, speed = 1, bezier = "almostLinear", style = "slide top" })
hl.animation({ leaf = "specialWorkspaceOut", enabled = true, speed = 1, bezier = "almostLinear", style = "slide bottom" })

hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })
hl.device({ name = "epic-mouse-v1", sensitivity = -0.5 })

hl.bind(main_mod .. " + Return", hl.dsp.exec_cmd(terminal))
hl.bind("ALT + Q", hl.dsp.window.close())
hl.bind(main_mod .. " + M", hl.dsp.exit())
hl.bind(main_mod .. " + E", hl.dsp.exec_cmd(file_manager))
hl.bind("CTRL + Space", hl.dsp.exec_cmd(menu))
hl.bind("ALT + Space", function()
    local window = hl.get_active_window()
    if window then
        local layout = 1 - keyboard_layout
        window_keyboard_layouts[window.stable_id] = layout
        set_keyboard_layout(layout)
    end
end, { locked = true, non_consuming = true })
hl.bind(main_mod .. " + ALT + P", hl.dsp.window.pseudo())
hl.bind(main_mod .. " + I", hl.dsp.layout("togglesplit"))
hl.bind(main_mod .. " + O", function()
    local window = hl.get_active_window()
    if not window then
        return
    end

    local tags = {}
    for _, tag in ipairs(window.tags) do
        tags[tag:gsub("%*$", "")] = true
    end

    if tags.opaque then
        hl.dispatch(hl.dsp.window.tag({ tag = "-opaque", window = window }))
        hl.dispatch(hl.dsp.window.tag({ tag = "+transparent", window = window }))
    elseif tags.transparent then
        hl.dispatch(hl.dsp.window.tag({ tag = "-transparent", window = window }))
        hl.dispatch(hl.dsp.window.tag({ tag = "+opaque", window = window }))
    else
        hl.dispatch(hl.dsp.window.tag({ tag = "+transparent", window = window }))
    end
end)
hl.bind("CTRL + ALT + L", hl.dsp.exec_cmd("hyprlock"))

hl.bind(main_mod .. " + ALT + H", hl.dsp.focus({ direction = "left" }))
hl.bind(main_mod .. " + ALT + L", hl.dsp.focus({ direction = "right" }))
hl.bind(main_mod .. " + ALT + K", hl.dsp.focus({ direction = "up" }))
hl.bind(main_mod .. " + ALT + J", hl.dsp.focus({ direction = "down" }))

-- Activate paired workspaces when a secondary monitor exists, then retain focus.
local function switch_workspace_pair(main_workspace)
    return function()
        local main, secondary = discover_monitor_roles()
        if not main then
            return
        end

        local focused_monitor = hl.get_active_monitor()
        local focused_name = focused_monitor and focused_monitor.name or nil

        if secondary then
            hl.dispatch(hl.dsp.focus({ workspace = tostring(10 + main_workspace) }))
        end
        hl.dispatch(hl.dsp.focus({ workspace = tostring(main_workspace) }))

        if focused_name and hl.get_monitor(focused_name) then
            hl.dispatch(hl.dsp.focus({ monitor = focused_name }))
        end
    end
end

for i = 1, 6 do
    hl.bind("ALT + " .. i, switch_workspace_pair(i))
end

hl.bind(main_mod .. " + SHIFT + H", hl.dsp.focus({ workspace = "e-1" }))
hl.bind(main_mod .. " + SHIFT + L", hl.dsp.focus({ workspace = "e+1" }))

for i = 1, 9 do
    hl.bind(main_mod .. " + SHIFT + " .. i, hl.dsp.window.move({ workspace = i, follow = false }))
end
hl.bind(main_mod .. " + SHIFT + 0", hl.dsp.window.move({ workspace = 10, follow = false }))

local function move_window_vertically(direction)
    return function()
        local main, secondary = discover_monitor_roles()
        local secondary_is_above = main and is_builtin_monitor(main)
        local target

        if direction == "up" then
            target = secondary_is_above and secondary or main
        else
            target = secondary_is_above and main or secondary
        end

        target = target or main
        if target then
            hl.dispatch(hl.dsp.window.move({ monitor = target.name }))
        end
    end
end

hl.bind(main_mod .. " + K", move_window_vertically("up"))
hl.bind(main_mod .. " + J", move_window_vertically("down"))
hl.bind(main_mod .. " + H", hl.dsp.window.move({ direction = "left" }))
hl.bind(main_mod .. " + L", hl.dsp.window.move({ direction = "right" }))

hl.bind(main_mod .. " + T", hl.dsp.workspace.toggle_special("telegram"))
hl.bind(main_mod .. " + P", hl.dsp.workspace.toggle_special("players"))
hl.bind(main_mod .. " + W", hl.dsp.workspace.toggle_special("whatsapp"))
hl.bind(main_mod .. " + SHIFT + W", hl.dsp.exec_cmd("~/.config/hypr/scripts/wallpaper-selector.sh"))
hl.bind(main_mod .. " + A", hl.dsp.workspace.toggle_special("ai"))
hl.bind("ALT + D", hl.dsp.workspace.toggle_special("devtools"))
hl.bind("ALT + A", hl.dsp.exec_cmd("gtk-launch chrome-cadlkienfkclaiaibeoongdcgmdikeeg-Default"))
hl.bind("PRINT", hl.dsp.exec_cmd([[grim -g "$(slurp)" - | magick - -shave 1x1 PNG:- | swappy -f -]]))
hl.bind("ALT + C", hl.dsp.exec_cmd("/opt/google/chrome/chrome chrome://new-tab"))

hl.bind(main_mod .. " + mouse:272", hl.dsp.window.drag(), { mouse = true })
hl.bind(main_mod .. " + mouse:273", hl.dsp.window.resize(), { mouse = true })
hl.bind(main_mod .. " + F", hl.dsp.window.float({ action = "toggle" }))
hl.bind("ALT + " .. main_mod .. " + F", hl.dsp.window.fullscreen({ mode = "maximized", action = "toggle" }))

local repeat_locked = { repeating = true, locked = true }
hl.bind("XF86AudioRaiseVolume", hl.dsp.exec_cmd("wpctl set-volume -l 1 @DEFAULT_AUDIO_SINK@ 5%+"), repeat_locked)
hl.bind("XF86AudioLowerVolume", hl.dsp.exec_cmd("wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"), repeat_locked)
hl.bind("XF86AudioMute", hl.dsp.exec_cmd("wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"), repeat_locked)
hl.bind("XF86AudioMicMute", hl.dsp.exec_cmd("wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle"), repeat_locked)
hl.bind("XF86MonBrightnessUp", hl.dsp.exec_cmd("brightnessctl -e4 -n2 set 5%+"), repeat_locked)
hl.bind("XF86MonBrightnessDown", hl.dsp.exec_cmd("brightnessctl -e4 -n2 set 5%-"), repeat_locked)

local locked = { locked = true }
hl.bind("XF86AudioNext", hl.dsp.exec_cmd("playerctl next"), locked)
hl.bind("XF86AudioPause", hl.dsp.exec_cmd("playerctl play-pause"), locked)
hl.bind("XF86AudioPlay", hl.dsp.exec_cmd("playerctl play-pause"), locked)
hl.bind("XF86AudioPrev", hl.dsp.exec_cmd("playerctl previous"), locked)

local workspace_apps = {
    ["special:players"] = "/usr/bin/spotify",
    ["special:ai"] = "gtk-launch chrome-cadlkienfkclaiaibeoongdcgmdikeeg-Default",
    ["special:whatsapp"] = "gtk-launch chrome-hnpfjngllnobngcgfapefoaidbinmjnm-Default",
    ["special:telegram"] = "Telegram",
}

hl.on("workspace.created", function(workspace)
    local command = workspace_apps[workspace.addressable_name]
    if workspace.is_empty and command then
        hl.exec_cmd(command, { workspace = workspace.addressable_name })
    end
end)

hl.window_rule({
    match = { class = "^(google-chrome|chromium|Chromium)$", initial_title = "^DevTools" },
    workspace = "special:devtools",
    tag = "+transparent",
    tile = true,
    maximize = true,
})

hl.window_rule({
    match = { class = "org.telegram.desktop" },
    workspace = "special:telegram",
    pseudo = true,
    move = "0% 0%",
    size = "40% 100%",
})

for _, class in ipairs({ "[Ss]potify", "com.github.th_ch.youtube_music" }) do
    hl.window_rule({ match = { class = class }, workspace = "special:players", tile = true })
end

hl.window_rule({ match = { class = "[Ss]potify" }, scroll_touchpad = 0.1 })

hl.window_rule({
    match = { class = "^chrome-.*", initial_title = "WhatsApp Web" },
    workspace = "special:whatsapp",
    pseudo = true,
})

hl.window_rule({
    match = { class = "^chrome-cadlkienfkclaiaibeoongdcgmdikeeg-Default$" },
    workspace = "special:ai",
    tile = true,
})

hl.window_rule({ match = { class = "Slack" }, workspace = "4" })
hl.window_rule({ match = { class = "Slack", title = "- (Slack|Huddle)" }, float = true, size = "60% 60%" })
hl.window_rule({ match = { title = "^Slack$" }, float = true, move = "0 100%-h-0" })

hl.window_rule({
    match = { class = "^(google-chrome|chromium)$", initial_title = "^(Meet - ).*" },
    border_size = 0,
    no_max_size = true,
    float = true,
    size = "35% 40%",
    move = "100%-w-20 20",
    pin = true,
})

hl.window_rule({ match = { class = "^Alacritty" }, opacity = "0.90 override 0.80 override" })
hl.window_rule({ match = { tag = "transparent" }, opacity = "0.9 override 0.9 override 0.9 override" })
hl.window_rule({
    match = { class = "^(google-chrome|chromium|Chromium)$", initial_title = "^DevTools" },
    opacity = "0.7 override 0.7 override 0.7 override",
})
hl.window_rule({ match = { tag = "opaque" }, opacity = "1.0 override 1.0 override 1.0 override" })

hl.window_rule({
    match = {
        title = "^(Open File|Open|Save|Save As|Export|Import|Choose File|Rename)",
        class = "^(.*)$",
    },
    float = true,
    center = true,
})

for _, class in ipairs({
    "^(xdg-desktop-portal-gtk)$",
    "^(Xdg-desktop-portal-gtk)$",
    "^(xdg-desktop-portal-hyprland)$",
    "^(Xdg-desktop-portal-hyprland)$",
}) do
    hl.window_rule({ match = { class = class }, float = true, center = true })
end
hl.window_rule({ match = { class = "^(Xdg-desktop-portal-gtk)$" }, border_size = 0 })

hl.window_rule({ match = { class = ".*" }, suppress_event = "maximize" })
hl.window_rule({
    match = {
        class = "^$",
        title = "^$",
        xwayland = true,
        float = true,
        fullscreen = false,
        pin = false,
    },
    no_focus = true,
})
