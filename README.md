# sftp-sync.nvim

Push, pull and compare files with an SFTP server from Neovim.

It reads the same `.vscode/sftp.json` as the VS Code SFTP extension, so there is nothing new to configure in a project.

> **A push overwrites the remote file without a check.** If somebody else changed that file on the server, their version is
> gone, and the plugin keeps no copy. Compare first when you share a server.

## What it does

- **Push on write:** every write of a buffer (`:w`, `:wa`, `:wq`) uploads the file in the background. `:wq` waits for it.
- **Push or pull** the current file.
- **Compare** a file or a folder with the remote, check the files you want, then push or pull them.
- It never deletes a file, on either side.

## Requirements

- Neovim 0.11 or newer, built with LuaJIT (the normal builds are)
- `sftp` (OpenSSH)
- A login with an SSH key. If the key has a passphrase, add it to `ssh-agent` first. Passwords are not supported.
- macOS or Linux

Connect to the server once in a terminal before the first push, so that SSH knows its identity.

## Installation

With [lazy.nvim](https://lazy.folke.io/):

```lua
{
  "lee-jun-seng/sftp-sync.nvim",
  event = "VeryLazy",
  opts = {
    keys = {
      push = "<leader>zuP", -- this file, local -> remote
      pull = "<leader>zup", -- this file, remote -> local
      diff = "<leader>zud", -- then type a file or folder
    },
  },
}
```

Without lazy.nvim, call `require("sftp-sync").setup({})`. Nothing happens before that.

## Options

These are the defaults:

```lua
opts = {
  config_file = ".vscode/sftp.json", -- from Neovim's current directory, for example ".sftp.json"
  upload_on_save = true, -- in approved projects that have "uploadOnSave": true in sftp.json
  notify_success = true, -- a short line below after each push
  keys = {}, -- push, pull, diff, toggle; no keys by default
  ssh_options = {}, -- extra options for ssh, such as "ProxyJump=gateway.example"
  connect_timeout = 10, -- seconds
  timeout = 120, -- seconds, for one group of files
}
```

## The project folder

**The project is always Neovim's current directory** (`:pwd`). The plugin looks for the config file there, and nowhere else:
not in parent folders, and not next to the file you edit.

- **The plugin is on** when the config file is there. Only then does it add its keys and its write hook.
- **The plugin is off** when it is not there: no keys, no write hook, and most of its code is never loaded.
- It checks once at startup, and again when the directory changes (`:cd`, `:tcd`, `:lcd`).
- When you create or remove the config file while Neovim is open, run `:SftpSync reload`.
- Files outside the current directory are never pushed or pulled.

So start Neovim in the folder that holds `.vscode`.

## The config file, `.vscode/sftp.json`

```json
{
  "host": "dev.example.com",
  "port": 22,
  "username": "me",
  "privateKeyPath": "~/.ssh/id_ed25519",
  "remotePath": "/srv/www/app",
  "uploadOnSave": true,
  "ignore": [".vscode", ".git", ".env", "*.log"]
}
```

- Push on write needs `"uploadOnSave": true`. Without it, push and pull by hand still work.
- `ignore` uses the rules of `.gitignore`. **The plugin does not read `.gitignore` itself**, so list private files such as
  `.env` here.
- `context`, and `profiles` with a `defaultProfile`, also work. Other settings of the VS Code extension are not used.
- To use another file, set `config_file`. Only that file is then read, in every project.
- Keep this file out of version control. It says where your server is.

The first push, pull or compare in each project asks for your approval, because this file decides where your files go.
The question comes back when the file changes.

## Commands

| Command | What it does |
|---|---|
| `:SftpSync push` | Push this file, local -> remote |
| `:SftpSync pull` | Pull this file, remote -> local. Asks when they differ |
| `:SftpSync diff <path>` | Compare a file or folder |
| `:SftpSync toggle` | Turn push on write on or off |
| `:SftpSync log` | Show what was pushed and pulled |
| `:SftpSync forget_approval` | Ask for approval again in this project |
| `:SftpSync reload` | Look for the config file again. The only one that works while the plugin is off |

The path of `diff` starts from the project folder, and `<Tab>` completes local paths. `%` is the current file, and `.` the
whole project. You can also type a path that exists only on the remote.

Reading a file again (`:e`, or "Load File" after another program changed it) does not push it. Use `:w` or
`:SftpSync push` after that.

## The compare buffer

```
 x check | X check all | p pull (remote -> local) | P push (local -> remote) | Enter view diff | r refresh | q close
---------------------------------------------------------------------------------------------------------------------
 src/shop
 2 changed, 1 only local, 1 only remote, 2 checked

 [x] changed      cart.php
 [ ] changed      parts/menu.php
 [x] only local   new.php
 [ ] only remote  old.php
```

| Key | What it does |
|---|---|
| `x` | Check or uncheck this file, and move down |
| `X` | Check all files, or uncheck all |
| `p` | Pull the checked files |
| `P` | Push the checked files |
| `<CR>` | Show both copies side by side, remote on the left. Both are read-only; `q` returns |
| `r` | Compare again. This clears the checks |
| `q` | Close |

- Nothing is checked at the start, and only checked files are pushed or pulled.
- Each push and pull asks once, and says how many files it replaces.
- A pull skips files that are only local. A push skips files that are only remote.
- Finished files leave the list. A failed file stays, with the error.
- The list is a snapshot. A pull writes the copy that was downloaded for the list, which is also the one that `<CR>` shows.
- Files must be downloaded to compare them, so choose a small folder. Above 200 files it asks first.

## Use it from a file explorer

Three functions take a full path, so any plugin that knows the path under the cursor can use them:

```lua
local sftp = require("sftp-sync")
sftp.push(path) -- one file, local -> remote
sftp.pull(path) -- one file, remote -> local. Asks when they differ
sftp.diff(path) -- compare a file or folder
```

- They follow the same rules as the commands: the approval, the ignore list, and only inside the current directory.
- `push` and `pull` refuse a folder. Use `diff` for that, and check the files you want.
- Without a path, `push` and `pull` use the current file.
- They return at once and work in the background. While the plugin is off, they only show a message.

[nvim-tree](https://github.com/nvim-tree/nvim-tree.lua):

```lua
require("nvim-tree").setup({
  on_attach = function(buf)
    local api = require("nvim-tree.api")
    api.config.mappings.default_on_attach(buf) -- keep the normal keys
    local function map(lhs, name)
      vim.keymap.set("n", lhs, function()
        local node = api.tree.get_node_under_cursor()
        if node and node.absolute_path then require("sftp-sync")[name](node.absolute_path) end
      end, { buffer = buf, desc = "SFTP " .. name })
    end
    map("<leader>zuP", "push")
    map("<leader>zup", "pull")
    map("<leader>zud", "diff")
  end,
})
```

[oil.nvim](https://github.com/stevearc/oil.nvim):

```lua
local function sftp(name)
  return {
    desc = "SFTP " .. name,
    callback = function()
      local oil = require("oil")
      local dir, entry = oil.get_current_dir(), oil.get_cursor_entry()
      if dir and entry then require("sftp-sync")[name](dir .. entry.name) end
    end,
  }
end

require("oil").setup({
  keymaps = {
    ["<leader>zuP"] = sftp("push"),
    ["<leader>zup"] = sftp("pull"),
    ["<leader>zud"] = sftp("diff"),
  },
})
```

Save your changes in oil first: a new name exists only after that.

## What is never synced

- anything on the `ignore` list
- the config file itself
- `.git`, `.vscode`, `.claude` and `.DS_Store`
- local links, and files reached through a link that leaves the project

## The log

Each pushed or pulled file adds one line to `stdpath("state")/sftp-sync/sftp-sync.log`, readable only by you:

```
2027-01-02 14:03:11  PUSH  ok      write    ~/projects/shop/src/cart.php
2027-01-02 14:03:40  PUSH  failed  write    ~/projects/shop/src/menu.php  Connection timed out
2027-01-02 14:05:02  PULL  ok      compare  ~/projects/shop/src/new.php
```

It does not hold file contents, the server's name, your user name there, or the path of your key. At 1 MB it keeps the
newest 100 lines.

## Limits

- Deleted and renamed files leave their old copy on the remote.
- Undo after a pull works while the file stays open, for files up to 10,000 lines (see `:help 'undoreload'`).
- File permissions are not synced. A new remote file gets the permissions of your local copy.
- Empty folders are not created.

## Tests

```sh
tests/run.sh           # all tests
tests/run.sh "pull"    # only tests with this in their name
```

The script starts a temporary SFTP server that only your own computer can reach, and removes it at the end. It never
connects to a real server. It needs `sshd` and `ssh-keygen`, which come with macOS and with the OpenSSH server package on
Linux.

## License

[MIT](LICENSE)
