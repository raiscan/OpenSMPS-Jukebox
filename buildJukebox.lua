#!/usr/bin/env lua
-- SPDX-License-Identifier: MIT

-- Builds the OpenSMPS-Deck jukebox front end (Jukebox/jukebox.bin).
-- The output holds no retail code or data. OpenSMPS-Deck completes the
-- image from a verified retail ROM. See Jukebox/README.md.

local common = require "build_tools.lua.common"

common.build_rom_and_handle_failure("Jukebox/jukebox", "Jukebox/jukebox", "", "-p=FF", false, "https://github.com/raiscan/OpenSMPS-Jukebox")

common.exit()
