-- LutaML LML language server setup for Neovim.
-- Copy this file into your Neovim configuration (for example,
-- `lua/plugins/lutaml_lml.lua` with lazy.nvim's `config` function) and
-- make sure the `lutaml` gem is installed so `lutaml-lml-lsp` is on PATH.

vim.filetype.add({
  extension = { lml = "lml", lutaml = "lutaml" },
})

local ok, lspconfig = pcall(require, "lspconfig")
if ok then
  local configs = require("lspconfig.configs")
  if not configs.lutaml_lml then
    configs.lutaml_lml = {
      default_config = {
        cmd = { "lutaml-lml-lsp" },
        filetypes = { "lml", "lutaml" },
        root_dir = function(fname)
          local marker = vim.fs.find(
            { "lml-package.json", "lml-registry.json", ".git" },
            { upward = true, path = fname }
          )[1]
          return marker and vim.fs.dirname(marker) or vim.fn.getcwd()
        end,
        single_file_support = true,
      },
    }
  end
  lspconfig.lutaml_lml.setup({})
else
  vim.lsp.start({
    name = "lutaml-lml",
    cmd = { "lutaml-lml-lsp" },
    root_dir = vim.fn.getcwd(),
  })
end

-- Format on save through textDocument/formatting (canonical LML form).
vim.api.nvim_create_autocmd("BufWritePre", {
  pattern = { "*.lml", "*.lutaml" },
  callback = function(args)
    if #vim.lsp.buf_get_clients(args.buf) > 0 then
      vim.lsp.buf.format({ bufnr = args.buf })
    end
  end,
})
