const std = @import("std");

pub const main = @import("weft").plugin.Plugin(@import("Plugin.zig")).main;
