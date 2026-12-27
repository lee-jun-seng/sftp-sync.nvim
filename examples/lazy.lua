-- An example for lazy.nvim, with a key for each command
return {
  "lee-jun-seng/sftp-sync.nvim",
  event = "VeryLazy",
  cmd = "SftpSync",
  opts = {
    keys = {
      sync = "<leader>uu",
      upload = "<leader>uf",
      download = "<leader>ud",
      download_folder = "<leader>uD",
      toggle = "<leader>ut",
    },
  },
}
