-- An example for lazy.nvim, with all keys
return {
  "lee-jun-seng/sftp-sync.nvim",
  event = "VeryLazy",
  cmd = "SftpSync",
  opts = {
    keys = {
      push = "<leader>zuP", -- this file, local -> remote
      pull = "<leader>zup", -- this file, remote -> local
      diff = "<leader>zud", -- then type a file or folder
      -- toggle = "<leader>zut",
    },
  },
}
