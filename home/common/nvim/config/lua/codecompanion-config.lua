local is_work = require('utils').is_cloudtop()
local adapter_name = is_work and "jetski" or "antigravity"

require("codecompanion").setup({
    interactions = {
        chat = {
            adapter = adapter_name,
            tools = {opts = {approval_mode = "yolo"}}
        },
        shared = {
            editor_context = {["buffer"] = {opts = {default_params = "all"}}}
        }
    },
    display = {chat = {window = {position = 'right'}}},
    adapters = {
        acp = {
            [adapter_name] = function()
                local helpers = require("codecompanion.adapters.acp.helpers")
                return {
                    name = adapter_name,
                    formatted_name = is_work and "Jetski" or "Antigravity",
                    type = "acp",
                    roles = {llm = "assistant", user = "user"},
                    opts = {vision = true},
                    commands = {
                        default = {is_work and "jetski" or "agy", "acp"}
                    },
                    defaults = {mcpServers = {}, timeout = 120000},
                    parameters = {
                        protocolVersion = 1,
                        clientCapabilities = {
                            fs = {readTextFile = true, writeTextFile = true}
                        },
                        clientInfo = {
                            name = "CodeCompanion.nvim",
                            version = "1.0.0"
                        }
                    },
                    handlers = {
                        lifecycle = {setup = function()
                            return true
                        end},
                        request = {build_messages = helpers.build_messages}
                    }
                }
            end
        }
    },
    opts = {
        log_level = "ERROR" -- TRACE|DEBUG|ERROR|INFO
    }
})
