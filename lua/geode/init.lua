-- Geode GQL Plugin for Neovim
-- Provides LSP, syntax highlighting, snippets, and query execution

local M = {}

-- Configuration bounds (for validation)
M.TIMEOUT_MIN = 1000      -- 1 second minimum
M.TIMEOUT_MAX = 600000    -- 10 minutes maximum
M.TIMEOUT_DEFAULT = 30000 -- 30 seconds default
M.MAX_RESULTS_MIN = 1
M.MAX_RESULTS_MAX = 100000
M.MAX_RESULTS_DEFAULT = 1000
M.PORT_MIN = 1
M.PORT_MAX = 65535

-- Allowed LSP commands (for security validation)
M.ALLOWED_LSP_COMMANDS = { "geode", "geode-lsp" }

-- Valid output formats
M.VALID_OUTPUT_FORMATS = { "json", "table" }

-- Valid Neovim border styles
M.VALID_FLOAT_BORDERS = { "none", "single", "double", "rounded", "solid", "shadow" }

-- Default configuration
M.config = {
    -- LSP settings
    lsp = {
        enabled = true,
        cmd = { "geode", "lsp" },
        filetypes = { "gql", "cypher", "gcypher", "pgql", "graphql" },
        root_dir = nil, -- Will use current directory
    },
    -- Server connection settings
    server = {
        host = "localhost",
        port = 3141,
        auto_connect = false,
        -- TLS settings for secure connections
        tls = false,             -- Enable TLS encryption
        tls_skip_verify = false, -- Skip TLS certificate verification (insecure)
        tls_cert = nil,          -- Path to client certificate (optional)
        tls_key = nil,           -- Path to client key (optional)
        tls_ca = nil,            -- Path to CA certificate (optional)
    },
    -- Query execution settings
    query = {
        timeout = 30000,
        max_results = 1000,
        output_format = "json",
    },
    -- Formatting settings
    format = {
        indent_size = 4,
        fold_property_maps = true,  -- Fold property maps onto multiple lines
        max_line_length = 80,       -- Max line length before folding
        min_properties_to_fold = 2, -- Min properties to trigger folding
        format_on_save = true,      -- Auto-format GQL files on save
    },
    -- UI settings
    ui = {
        show_diagnostics = true,
        virtual_text = true,
        signs = true,
        float_border = "rounded",
    },
    -- Keymaps (set to false to disable)
    keymaps = {
        run_query = "<F5>",
        run_selection = "<leader>gr",
        explain_query = "<leader>ge",
        format_buffer = "<leader>gf",
        show_docs = "K",
    },
}

-- Track connection state
M.connected = false
M.output_buf = nil
M.output_win = nil

-- Validation helper: check if IPv4 address has valid octets (0-255)
function M.validate_ipv4(ip)
    local octets = { ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") }
    if #octets ~= 4 then
        return false
    end
    for _, octet in ipairs(octets) do
        local num = tonumber(octet)
        if not num or num < 0 or num > 255 then
            return false
        end
    end
    return true
end

-- Validation helper: check if IPv6 address in brackets is valid format
-- Accepts: [::1], [::], [fe80::1], [2001:db8::1], etc.
function M.validate_ipv6_bracketed(host)
    -- Must start with [ and end with ]
    if not host:match("^%[.+%]$") then
        return false
    end
    -- Extract the IPv6 address inside brackets
    local ipv6 = host:sub(2, -2)
    -- Check for empty address
    if ipv6 == "" then
        return false
    end
    -- IPv6 must only contain hex digits, colons, and optionally a dot for IPv4-mapped
    if not ipv6:match("^[%x:%.]+$") then
        return false
    end
    -- Cannot have triple colons (:::) or more
    if ipv6:match(":::") then
        return false
    end
    -- Cannot have more than one :: (double colon compression)
    local _, double_colon_count = ipv6:gsub("::", "")
    if double_colon_count > 1 then
        return false
    end
    -- Cannot start or end with single colon (except for ::)
    if ipv6:match("^:[^:]") or ipv6:match("[^:]:$") then
        return false
    end
    -- Count segments (groups between colons)
    local segments = {}
    for segment in ipv6:gmatch("[^:]+") do
        table.insert(segments, segment)
    end
    -- With ::, can have fewer than 8 segments; without, must have exactly 8
    if double_colon_count == 0 and #segments ~= 8 then
        return false
    end
    if #segments > 8 then
        return false
    end
    -- Validate each segment is valid hex (1-4 chars) or IPv4 (for last segment only)
    for i, segment in ipairs(segments) do
        if segment:match("%.") then
            -- IPv4-mapped address (e.g., ::ffff:192.168.1.1) - only valid as last segment
            if i ~= #segments then
                return false
            end
            if not M.validate_ipv4(segment) then
                return false
            end
        elseif #segment > 4 or not segment:match("^%x+$") then
            return false
        end
    end
    return true
end

-- Validation helper: check if host is valid format
-- Accepts: hostname (alphanumeric, dots, hyphens), IPv4, IPv6 in brackets
function M.validate_host(host)
    if type(host) ~= "string" or host == "" then
        return false, "Host must be a non-empty string"
    end
    -- Allow localhost
    if host == "localhost" then
        return true
    end
    -- Allow IPv4 addresses (with octet validation)
    if host:match("^%d+%.%d+%.%d+%.%d+$") then
        if M.validate_ipv4(host) then
            return true
        end
        return false, "Invalid IPv4 address: octets must be 0-255"
    end
    -- Allow IPv6 in brackets (with format validation)
    if host:match("^%[.+%]$") then
        if M.validate_ipv6_bracketed(host) then
            return true
        end
        return false, "Invalid IPv6 address format"
    end
    -- Allow hostnames: alphanumeric, dots, hyphens (no leading/trailing hyphens)
    if host:match("^[%w][%w%.%-]*[%w]$") or host:match("^[%w]$") then
        return true
    end
    return false, "Invalid host format. Expected hostname, IPv4, or [IPv6]"
end

-- Validation helper: check if port is in valid range
function M.validate_port(port)
    if type(port) ~= "number" then
        return false, "Port must be a number"
    end
    if port < M.PORT_MIN or port > M.PORT_MAX then
        return false, string.format("Port must be between %d and %d", M.PORT_MIN, M.PORT_MAX)
    end
    return true
end

-- Validation helper: check timeout bounds
function M.validate_timeout(timeout)
    if type(timeout) ~= "number" then
        return false, "Timeout must be a number"
    end
    if timeout < M.TIMEOUT_MIN or timeout > M.TIMEOUT_MAX then
        return false, string.format("Timeout must be between %d and %d ms", M.TIMEOUT_MIN, M.TIMEOUT_MAX)
    end
    return true
end

-- Validation helper: check max_results bounds
function M.validate_max_results(max_results)
    if type(max_results) ~= "number" then
        return false, "max_results must be a number"
    end
    if max_results < M.MAX_RESULTS_MIN or max_results > M.MAX_RESULTS_MAX then
        return false, string.format("max_results must be between %d and %d", M.MAX_RESULTS_MIN, M.MAX_RESULTS_MAX)
    end
    return true
end

-- Validation helper: check output_format is valid
function M.validate_output_format(format)
    if type(format) ~= "string" then
        return false, "output_format must be a string"
    end
    for _, valid in ipairs(M.VALID_OUTPUT_FORMATS) do
        if format == valid then
            return true
        end
    end
    return false, string.format(
        "Invalid output_format '%s'. Must be one of: %s",
        format,
        table.concat(M.VALID_OUTPUT_FORMATS, ", ")
    )
end

-- Validation helper: check float_border is valid Neovim border style
function M.validate_float_border(border)
    if type(border) ~= "string" then
        return false, "float_border must be a string"
    end
    for _, valid in ipairs(M.VALID_FLOAT_BORDERS) do
        if border == valid then
            return true
        end
    end
    return false, string.format(
        "Invalid float_border '%s'. Must be one of: %s",
        border,
        table.concat(M.VALID_FLOAT_BORDERS, ", ")
    )
end

-- Validation helper: check LSP command for security
function M.validate_lsp_cmd(cmd)
    if type(cmd) ~= "table" or #cmd == 0 then
        return false, "LSP cmd must be a non-empty table"
    end
    local executable = cmd[1]
    if type(executable) ~= "string" then
        return false, "LSP cmd[1] must be a string"
    end
    -- Check against allowed commands
    for _, allowed in ipairs(M.ALLOWED_LSP_COMMANDS) do
        if executable == allowed then
            return true
        end
    end
    -- Not in allowed list - return warning (not error)
    return true, string.format(
        "LSP command '%s' is not in the default allowed list (%s). " ..
        "Ensure this is intentional and the command is trusted.",
        executable,
        table.concat(M.ALLOWED_LSP_COMMANDS, ", ")
    )
end

-- Validation helper: check file path for security (TLS certificates, etc.)
-- Returns: ok (boolean), error_message (string or nil)
function M.validate_file_path(path, purpose)
    -- nil is valid (means not configured)
    if path == nil then
        return true
    end
    -- Must be a non-empty string if provided
    if type(path) ~= "string" then
        return false, purpose .. " path must be a string"
    end
    if path == "" then
        return false, purpose .. " path cannot be empty"
    end
    -- Security: Check for path traversal attempts
    if path:match("%.%.") then
        return false, purpose .. " path cannot contain '..' (path traversal)"
    end
    -- Security: Path must be absolute to prevent ambiguity
    if not path:match("^/") and not path:match("^%a:") then
        return false, purpose .. " path must be absolute (start with / or drive letter)"
    end
    -- Check file exists using vim.loop (libuv)
    local stat = vim.loop.fs_stat(path)
    if not stat then
        return false, purpose .. " file does not exist: " .. path
    end
    if stat.type ~= "file" then
        return false, purpose .. " path is not a regular file: " .. path
    end
    return true
end

-- Validate all configuration options
function M.validate_config()
    local warnings = {}

    -- Validate server host
    local host_ok, host_err = M.validate_host(M.config.server.host)
    if not host_ok then
        vim.notify("Geode: Invalid server.host - " .. host_err .. ". Using default.", vim.log.levels.WARN)
        M.config.server.host = "localhost"
    end

    -- Validate server port
    local port_ok, port_err = M.validate_port(M.config.server.port)
    if not port_ok then
        vim.notify("Geode: Invalid server.port - " .. port_err .. ". Using default.", vim.log.levels.WARN)
        M.config.server.port = 3141
    end

    -- Validate query timeout
    local timeout_ok, timeout_err = M.validate_timeout(M.config.query.timeout)
    if not timeout_ok then
        vim.notify("Geode: Invalid query.timeout - " .. timeout_err .. ". Using default.", vim.log.levels.WARN)
        M.config.query.timeout = M.TIMEOUT_DEFAULT
    end

    -- Validate max_results
    local max_ok, max_err = M.validate_max_results(M.config.query.max_results)
    if not max_ok then
        vim.notify("Geode: Invalid query.max_results - " .. max_err .. ". Using default.", vim.log.levels.WARN)
        M.config.query.max_results = M.MAX_RESULTS_DEFAULT
    end

    -- Validate output_format
    local format_ok, format_err = M.validate_output_format(M.config.query.output_format)
    if not format_ok then
        vim.notify("Geode: Invalid query.output_format - " .. format_err .. ". Using 'json'.", vim.log.levels.WARN)
        M.config.query.output_format = "json"
    end

    -- Validate float_border
    local border_ok, border_err = M.validate_float_border(M.config.ui.float_border)
    if not border_ok then
        vim.notify("Geode: Invalid ui.float_border - " .. border_err .. ". Using 'rounded'.", vim.log.levels.WARN)
        M.config.ui.float_border = "rounded"
    end

    -- Validate LSP command (warn but don't reset - user may have custom LSP)
    local lsp_ok, lsp_msg = M.validate_lsp_cmd(M.config.lsp.cmd)
    if not lsp_ok then
        vim.notify("Geode: Invalid lsp.cmd - " .. lsp_msg .. ". LSP may not work.", vim.log.levels.ERROR)
    elseif lsp_msg then
        -- Warning about non-standard command
        vim.notify("Geode: " .. lsp_msg, vim.log.levels.WARN)
    end

    -- TLS security warning
    if M.config.server.tls and M.config.server.tls_skip_verify then
        vim.notify(
            "Geode: TLS certificate verification is disabled (tls_skip_verify=true). " ..
            "This is insecure and should only be used for testing.",
            vim.log.levels.WARN
        )
    end

    -- Validate TLS certificate file paths (only if TLS is enabled and paths are configured)
    if M.config.server.tls then
        local cert_ok, cert_err = M.validate_file_path(M.config.server.tls_cert, "TLS certificate")
        if not cert_ok then
            vim.notify("Geode: " .. cert_err .. ". Disabling tls_cert.", vim.log.levels.WARN)
            M.config.server.tls_cert = nil
        end

        local key_ok, key_err = M.validate_file_path(M.config.server.tls_key, "TLS key")
        if not key_ok then
            vim.notify("Geode: " .. key_err .. ". Disabling tls_key.", vim.log.levels.WARN)
            M.config.server.tls_key = nil
        end

        local ca_ok, ca_err = M.validate_file_path(M.config.server.tls_ca, "TLS CA")
        if not ca_ok then
            vim.notify("Geode: " .. ca_err .. ". Disabling tls_ca.", vim.log.levels.WARN)
            M.config.server.tls_ca = nil
        end
    end

    -- Warn if connecting to non-localhost without TLS
    if M.config.server.host ~= "localhost"
        and M.config.server.host ~= "127.0.0.1"
        and not M.config.server.tls then
        vim.notify(
            "Geode: Connecting to remote server without TLS. " ..
            "Consider enabling server.tls for encrypted connections.",
            vim.log.levels.WARN
        )
    end
end

-- Setup function
function M.setup(opts)
    M.config = vim.tbl_deep_extend("force", M.config, opts or {})

    -- Validate configuration
    M.validate_config()

    -- Setup filetype detection
    M.setup_filetype()

    -- Setup LSP if enabled
    if M.config.lsp.enabled then
        M.setup_lsp()
    end

    -- Setup commands
    M.setup_commands()

    -- Setup keymaps
    M.setup_keymaps()

    -- Setup diagnostics UI
    if M.config.ui.show_diagnostics then
        M.setup_diagnostics()
    end
end

-- Filetype detection
function M.setup_filetype()
    vim.filetype.add({
        extension = {
            gql = "gql",
            gcypher = "gql",
            cypher = "gql",
            pgql = "gql",
        },
    })
end

-- LSP setup
function M.setup_lsp()
    local lspconfig_ok, lspconfig = pcall(require, "lspconfig")
    local configs_ok, configs = pcall(require, "lspconfig.configs")

    if not lspconfig_ok or not configs_ok then
        vim.notify("nvim-lspconfig not found. LSP features disabled.", vim.log.levels.WARN)
        return
    end

    -- Register geode LSP if not already registered
    if not configs.geode_lsp then
        configs.geode_lsp = {
            default_config = {
                cmd = M.config.lsp.cmd,
                filetypes = M.config.lsp.filetypes,
                root_dir = function(fname)
                    return M.config.lsp.root_dir or vim.fn.getcwd()
                end,
                settings = {},
                init_options = {},
            },
            docs = {
                description = [[
Geode GQL Language Server

Provides diagnostics, hover, completion, and formatting for GQL/Cypher queries.

Install geode and ensure it's in your PATH:
  https://github.com/geode-db/geode
]],
            },
        }
    end

    -- Setup the LSP
    lspconfig.geode_lsp.setup({
        on_attach = function(client, bufnr)
            M.on_lsp_attach(client, bufnr)
        end,
        capabilities = M.get_capabilities(),
    })
end

-- Get LSP capabilities (with nvim-cmp support if available)
function M.get_capabilities()
    local capabilities = vim.lsp.protocol.make_client_capabilities()

    -- Add nvim-cmp capabilities if available
    local cmp_ok, cmp_lsp = pcall(require, "cmp_nvim_lsp")
    if cmp_ok then
        capabilities = cmp_lsp.default_capabilities(capabilities)
    end

    return capabilities
end

-- LSP attach callback
function M.on_lsp_attach(client, bufnr)
    local opts = { buffer = bufnr, silent = true }

    -- Hover
    if M.config.keymaps.show_docs then
        vim.keymap.set("n", M.config.keymaps.show_docs, vim.lsp.buf.hover, opts)
    end

    -- Go to definition
    vim.keymap.set("n", "gd", vim.lsp.buf.definition, opts)

    -- Format keymap
    if M.config.keymaps.format_buffer then
        vim.keymap.set("n", M.config.keymaps.format_buffer, function()
            vim.lsp.buf.format({ async = true })
        end, opts)
    end

    -- Set Geode LSP as the default formatter for this buffer
    if client.server_capabilities.documentFormattingProvider then
        vim.bo[bufnr].formatexpr = "v:lua.vim.lsp.formatexpr()"

        -- Format on save if enabled
        if M.config.format.format_on_save then
            vim.api.nvim_create_autocmd("BufWritePre", {
                buffer = bufnr,
                callback = function()
                    vim.lsp.buf.format({
                        async = false,
                        bufnr = bufnr,
                        filter = function(c)
                            return c.name == "geode_lsp"
                        end,
                    })
                end,
                desc = "Format GQL file on save using Geode LSP",
            })
        end
    end

    vim.notify("Geode LSP attached", vim.log.levels.INFO)
end

-- Setup diagnostics display
function M.setup_diagnostics()
    vim.diagnostic.config({
        virtual_text = M.config.ui.virtual_text,
        signs = M.config.ui.signs,
        underline = true,
        update_in_insert = false,
        severity_sort = true,
        float = {
            border = M.config.ui.float_border,
            source = "always",
        },
    })

    -- Define diagnostic signs
    local signs = {
        Error = " ",
        Warn = " ",
        Hint = " ",
        Info = " ",
    }
    for type, icon in pairs(signs) do
        local hl = "DiagnosticSign" .. type
        vim.fn.sign_define(hl, { text = icon, texthl = hl, numhl = "" })
    end
end

-- Setup commands
function M.setup_commands()
    vim.api.nvim_create_user_command("GeodeRunQuery", function()
        M.run_query()
    end, { desc = "Run the current buffer as a GQL query" })

    vim.api.nvim_create_user_command("GeodeRunSelection", function()
        M.run_selection()
    end, { range = true, desc = "Run selected text as a GQL query" })

    vim.api.nvim_create_user_command("GeodeExplain", function()
        M.explain_query()
    end, { desc = "Explain the query execution plan" })

    vim.api.nvim_create_user_command("GeodeConnect", function(opts)
        M.connect_server(opts.args)
    end, { nargs = "?", desc = "Connect to Geode server [host:port]" })

    vim.api.nvim_create_user_command("GeodeDisconnect", function()
        M.disconnect_server()
    end, { desc = "Disconnect from Geode server" })

    vim.api.nvim_create_user_command("GeodeStatus", function()
        M.show_status()
    end, { desc = "Show Geode connection status" })

    vim.api.nvim_create_user_command("GeodeRestartLsp", function()
        vim.cmd("LspRestart geode_lsp")
        vim.notify("Geode LSP restarted", vim.log.levels.INFO)
    end, { desc = "Restart Geode LSP" })
end

-- Setup keymaps
function M.setup_keymaps()
    -- Only set keymaps for GQL filetypes (including graphql for vim-graphql compat)
    vim.api.nvim_create_autocmd("FileType", {
        pattern = { "gql", "cypher", "gcypher", "pgql", "graphql" },
        callback = function(ev)
            local opts = { buffer = ev.buf, silent = true }

            if M.config.keymaps.run_query then
                vim.keymap.set("n", M.config.keymaps.run_query, M.run_query, opts)
            end

            if M.config.keymaps.run_selection then
                vim.keymap.set("v", M.config.keymaps.run_selection, M.run_selection, opts)
            end

            if M.config.keymaps.explain_query then
                vim.keymap.set("n", M.config.keymaps.explain_query, M.explain_query, opts)
            end
        end,
    })
end

-- Run query from current buffer
function M.run_query()
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    local query = table.concat(lines, "\n")
    M.execute_query(query)
end

-- Run selected text as query
function M.run_selection()
    local start_pos = vim.fn.getpos("'<")
    local end_pos = vim.fn.getpos("'>")
    local lines = vim.api.nvim_buf_get_lines(0, start_pos[2] - 1, end_pos[2], false)

    if #lines == 0 then
        vim.notify("No selection", vim.log.levels.WARN)
        return
    end

    -- Trim selection on first and last lines
    if #lines == 1 then
        lines[1] = string.sub(lines[1], start_pos[3], end_pos[3])
    else
        lines[1] = string.sub(lines[1], start_pos[3])
        lines[#lines] = string.sub(lines[#lines], 1, end_pos[3])
    end

    local query = table.concat(lines, "\n")
    M.execute_query(query)
end

-- Explain query plan
function M.explain_query()
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    local query = "EXPLAIN " .. table.concat(lines, "\n")
    M.execute_query(query)
end

-- Build command with TLS options if enabled
-- Returns: args table, or nil and error message if validation fails
function M.build_server_args()
    local args = {
        "--server", string.format("%s:%d", M.config.server.host, M.config.server.port),
    }

    -- Add TLS options if enabled
    if M.config.server.tls then
        table.insert(args, "--tls")
        if M.config.server.tls_skip_verify then
            table.insert(args, "--tls-skip-verify")
        end
        -- Validate and add TLS cert path (defense-in-depth: re-validate at runtime)
        if M.config.server.tls_cert then
            local ok, err = M.validate_file_path(M.config.server.tls_cert, "TLS certificate")
            if not ok then
                vim.notify("Geode: " .. err, vim.log.levels.ERROR)
                return nil, err
            end
            table.insert(args, "--tls-cert")
            table.insert(args, M.config.server.tls_cert)
        end
        -- Validate and add TLS key path
        if M.config.server.tls_key then
            local ok, err = M.validate_file_path(M.config.server.tls_key, "TLS key")
            if not ok then
                vim.notify("Geode: " .. err, vim.log.levels.ERROR)
                return nil, err
            end
            table.insert(args, "--tls-key")
            table.insert(args, M.config.server.tls_key)
        end
        -- Validate and add TLS CA path
        if M.config.server.tls_ca then
            local ok, err = M.validate_file_path(M.config.server.tls_ca, "TLS CA")
            if not ok then
                vim.notify("Geode: " .. err, vim.log.levels.ERROR)
                return nil, err
            end
            table.insert(args, "--tls-ca")
            table.insert(args, M.config.server.tls_ca)
        end
    end

    return args
end

-- Execute query via geode CLI
function M.execute_query(query)
    local cmd = { "geode", "query" }

    -- Add server connection args (with TLS if configured)
    local server_args, err = M.build_server_args()
    if not server_args then
        vim.notify("Geode: Cannot execute query - " .. (err or "invalid configuration"), vim.log.levels.ERROR)
        return
    end
    for _, arg in ipairs(server_args) do
        table.insert(cmd, arg)
    end

    -- Add format
    table.insert(cmd, "--format")
    table.insert(cmd, M.config.query.output_format)

    -- Add timeout if configured (pass as milliseconds)
    if M.config.query.timeout then
        table.insert(cmd, "--timeout")
        table.insert(cmd, tostring(M.config.query.timeout))
    end

    -- Add max_results limit if configured
    if M.config.query.max_results then
        table.insert(cmd, "--limit")
        table.insert(cmd, tostring(M.config.query.max_results))
    end

    -- Add the query itself
    table.insert(cmd, query)

    vim.notify("Executing query...", vim.log.levels.INFO)

    vim.fn.jobstart(cmd, {
        stdout_buffered = true,
        stderr_buffered = true,
        on_stdout = function(_, data)
            if data and #data > 0 then
                M.show_output(data, "Query Results")
            end
        end,
        on_stderr = function(_, data)
            if data and #data > 0 and data[1] ~= "" then
                M.show_output(data, "Query Error")
            end
        end,
        on_exit = function(_, code)
            if code ~= 0 then
                vim.notify("Query failed with exit code: " .. code, vim.log.levels.ERROR)
            end
        end,
    })
end

-- Show output in a floating window
function M.show_output(lines, title)
    -- Filter empty lines
    local filtered = {}
    for _, line in ipairs(lines) do
        if line ~= "" then
            table.insert(filtered, line)
        end
    end

    if #filtered == 0 then
        return
    end

    -- Create buffer
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, filtered)
    vim.api.nvim_buf_set_option(buf, "buftype", "nofile")
    vim.api.nvim_buf_set_option(buf, "bufhidden", "wipe")
    vim.api.nvim_buf_set_option(buf, "filetype", "json")

    -- Calculate window size
    local width = math.min(100, vim.o.columns - 10)
    local height = math.min(#filtered + 2, vim.o.lines - 10)

    -- Create floating window
    local win = vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = height,
        row = math.floor((vim.o.lines - height) / 2),
        col = math.floor((vim.o.columns - width) / 2),
        style = "minimal",
        border = M.config.ui.float_border,
        title = " " .. title .. " ",
        title_pos = "center",
    })

    -- Close on q or <Esc>
    vim.keymap.set("n", "q", function()
        vim.api.nvim_win_close(win, true)
    end, { buffer = buf })
    vim.keymap.set("n", "<Esc>", function()
        vim.api.nvim_win_close(win, true)
    end, { buffer = buf })

    M.output_buf = buf
    M.output_win = win
end

-- Connect to server
function M.connect_server(addr)
    if addr and addr ~= "" then
        local host, port = addr:match("([^:]+):?(%d*)")

        -- Validate host if provided
        if host then
            local host_ok, host_err = M.validate_host(host)
            if not host_ok then
                vim.notify("Geode: Invalid host - " .. host_err, vim.log.levels.ERROR)
                return
            end
            M.config.server.host = host
        end

        -- Validate port if provided
        if port and port ~= "" then
            local port_num = tonumber(port)
            local port_ok, port_err = M.validate_port(port_num)
            if not port_ok then
                vim.notify("Geode: Invalid port - " .. port_err, vim.log.levels.ERROR)
                return
            end
            M.config.server.port = port_num
        end
    end

    local host = M.config.server.host
    local port = M.config.server.port

    -- Security warning for non-localhost without TLS
    if host ~= "localhost" and host ~= "127.0.0.1" and not M.config.server.tls then
        vim.notify(
            "Geode: Connecting to remote server without TLS. Connection is not encrypted.",
            vim.log.levels.WARN
        )
    end

    local tls_status = M.config.server.tls and " (TLS)" or ""
    vim.notify(string.format("Connecting to %s:%d%s...", host, port, tls_status), vim.log.levels.INFO)

    -- Test connection with a simple query
    local cmd = { "geode", "query" }

    -- Add server connection args (with TLS if configured)
    local server_args, err = M.build_server_args()
    if not server_args then
        vim.notify("Geode: Cannot connect - " .. (err or "invalid configuration"), vim.log.levels.ERROR)
        return
    end
    for _, arg in ipairs(server_args) do
        table.insert(cmd, arg)
    end

    table.insert(cmd, "RETURN 1")

    vim.fn.jobstart(cmd, {
        on_exit = function(_, code)
            if code == 0 then
                M.connected = true
                vim.notify(string.format("Connected to Geode at %s:%d%s", host, port, tls_status), vim.log.levels.INFO)
            else
                M.connected = false
                vim.notify("Failed to connect to Geode server", vim.log.levels.ERROR)
            end
        end,
    })
end

-- Disconnect from server
function M.disconnect_server()
    M.connected = false
    vim.notify("Disconnected from Geode server", vim.log.levels.INFO)
end

-- Show status
function M.show_status()
    local tls_status = M.config.server.tls and "Yes" or "No"
    local status = {
        "Geode Status:",
        "-------------",
        string.format("Connected: %s", M.connected and "Yes" or "No"),
        string.format("Server: %s:%d", M.config.server.host, M.config.server.port),
        string.format("TLS Enabled: %s", tls_status),
        string.format("LSP Enabled: %s", M.config.lsp.enabled and "Yes" or "No"),
    }

    -- Check LSP status
    local clients = vim.lsp.get_active_clients({ name = "geode_lsp" })
    if #clients > 0 then
        table.insert(status, "LSP Status: Active")
    else
        table.insert(status, "LSP Status: Not attached")
    end

    vim.notify(table.concat(status, "\n"), vim.log.levels.INFO)
end

-- Statusline component
function M.statusline()
    local clients = vim.lsp.get_active_clients({ name = "geode_lsp" })
    if #clients > 0 then
        if M.connected then
            return " Geode"
        else
            return " Geode LSP"
        end
    end
    return ""
end

return M
