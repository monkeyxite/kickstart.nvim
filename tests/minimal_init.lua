-- Minimal init for running tests
local plenary_path = vim.fn.expand('~/.local/Cellar/neovim/0.12.2/share/nvim/kickstart/lazy/plenary.nvim')
local kickstart_path = vim.fn.expand('~/.config/nvim/kickstart')

vim.opt.rtp:prepend(plenary_path)
vim.opt.rtp:prepend(kickstart_path)

-- Add lua/ to package path
package.path = kickstart_path .. '/lua/?.lua;'
  .. kickstart_path .. '/lua/?/init.lua;'
  .. package.path
