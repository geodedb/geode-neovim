-- =============================================================================
-- DEPRECATION NOTICE
-- =============================================================================
-- This file is a LEGACY EXAMPLE and is NOT part of the main Geode plugin.
--
-- For the recommended, security-hardened configuration, use the main plugin:
--
--   require("geode").setup({
--       lsp = { enabled = true },
--       server = { host = "localhost", port = 3141, tls = true },
--   })
--
-- The main plugin provides:
--   - Input validation for all configuration options
--   - TLS support for secure server connections
--   - LSP command validation with security warnings
--   - Proper error handling with pcall
--
-- This example file is retained for reference only.
-- =============================================================================

-- Geode GQL Language Server configuration for Neovim
-- Add this to your Neovim configuration (init.lua or separate file)

-- Method 1: Using nvim-lspconfig (recommended)
-- Add to your lspconfig setup after installing nvim-lspconfig

-- Security: Use pcall to handle missing dependencies gracefully
local lspconfig_ok, lspconfig = pcall(require, 'lspconfig')
if not lspconfig_ok then
  vim.notify(
    "Geode example: nvim-lspconfig not found. Please use require('geode').setup() instead.",
    vim.log.levels.WARN
  )
  return
end

local configs_ok, configs = pcall(require, 'lspconfig.configs')
if not configs_ok then
  vim.notify(
    "Geode example: lspconfig.configs not found. Please use require('geode').setup() instead.",
    vim.log.levels.WARN
  )
  return
end

-- Register geode-gql as a new LSP server
if not configs.geode_gql then
  configs.geode_gql = {
    default_config = {
      cmd = { 'geode', 'lsp' },
      filetypes = { 'gql', 'cypher', 'gcypher', 'pgql' },
      root_dir = function(fname)
        return lspconfig.util.find_git_ancestor(fname)
          or lspconfig.util.root_pattern('*.gql', '.git')(fname)
          or vim.fn.getcwd()
      end,
      single_file_support = true,
      settings = {},
    },
    docs = {
      description = [[
Geode GQL Language Server (LEGACY EXAMPLE)

NOTE: This is a legacy example configuration. For the recommended setup,
use require("geode").setup() which provides security hardening and TLS support.

A language server for GQL (Graph Query Language) and Cypher queries,
providing diagnostics, hover documentation, and code completion.

Installation:
  Build geode from source or install via package manager.
  Ensure 'geode' is in your PATH.

Usage:
  The server is started automatically for .gql, .cypher, .gcypher, and .pgql files.
]],
    },
  }
end

-- Security: Use pcall to handle missing cmp_nvim_lsp gracefully
local capabilities = vim.lsp.protocol.make_client_capabilities()
local cmp_ok, cmp_lsp = pcall(require, 'cmp_nvim_lsp')
if cmp_ok then
  capabilities = cmp_lsp.default_capabilities(capabilities)
end

-- Setup the server
lspconfig.geode_gql.setup({
  on_attach = function(client, bufnr)
    -- Enable completion triggered by <c-x><c-o>
    vim.api.nvim_buf_set_option(bufnr, 'omnifunc', 'v:lua.vim.lsp.omnifunc')

    -- Buffer local mappings
    local opts = { buffer = bufnr, noremap = true, silent = true }
    vim.keymap.set('n', 'gD', vim.lsp.buf.declaration, opts)
    vim.keymap.set('n', 'gd', vim.lsp.buf.definition, opts)
    vim.keymap.set('n', 'K', vim.lsp.buf.hover, opts)
    vim.keymap.set('n', 'gi', vim.lsp.buf.implementation, opts)
    vim.keymap.set('n', '<C-k>', vim.lsp.buf.signature_help, opts)
    vim.keymap.set('n', '<leader>rn', vim.lsp.buf.rename, opts)
    vim.keymap.set('n', '<leader>ca', vim.lsp.buf.code_action, opts)
    vim.keymap.set('n', 'gr', vim.lsp.buf.references, opts)
    vim.keymap.set('n', '<leader>f', function()
      vim.lsp.buf.format({ async = true })
    end, opts)

    vim.notify('Geode GQL LSP attached (legacy example config)', vim.log.levels.INFO)
  end,
  capabilities = capabilities,
})
