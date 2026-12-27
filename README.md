# sftp-sync.nvim

Sync files with an SFTP server from Neovim, without overwriting other people's changes.

It is made for a development server whose folder is shared by several people. Before it replaces or deletes a file there,
it reads the server's copy. If somebody else changed that copy, it stops and shows both versions side by side.

It reads the same `.vscode/sftp.json` as the VS Code SFTP extension, so there is nothing new to configure in a project.

## What it does

- Uploads a file when you save it, in the background.
- Sends every new, changed and deleted file in one step, after showing you the list. This includes files that another
  program changed, such as an AI coding tool.
- Compares the current file or a whole folder with the server, and takes the server's copy when you say so.
- `:wq` waits for the upload to finish.

## Requirements

- Neovim 0.11 or newer, built with LuaJIT (the normal builds are)
- `sftp` (OpenSSH) and `git`
- A login with an SSH key. If the key has a passphrase, add it to `ssh-agent` first. Passwords are not supported.
- macOS or Linux

Connect to the server once in a terminal before the first upload, so that SSH knows its identity.

## Installation

With [lazy.nvim](https://lazy.folke.io/):

```lua
{
  "lee-jun-seng/sftp-sync.nvim",
  event = "BufWritePre",
  cmd = "SftpSync",
  opts = {},
}
```

If you set `keys` in `opts`, use `event = "VeryLazy"` instead, so that the keys exist from the start.
See [examples/lazy.lua](examples/lazy.lua) for a complete example.

## Options

These are the defaults:

```lua
opts = {
  upload_on_save = true, -- in projects you approved
  notify_success = true, -- a short line below after each upload
  keys = {
    -- none by default; for example:
    -- sync = "<leader>uu",
    -- upload = "<leader>uf",
    -- download = "<leader>ud",
    -- download_folder = "<leader>uD",
    -- toggle = "<leader>ut",
  },
  ssh_options = {}, -- extra options for ssh, such as "ProxyJump=gateway.example"
  connect_timeout = 10, -- seconds
  timeout = 120, -- seconds, for one group of files
}
```

## The project's `.vscode/sftp.json`

```json
{
  "host": "dev.example.com",
  "port": 22,
  "username": "me",
  "privateKeyPath": "~/.ssh/id_ed25519",
  "remotePath": "/srv/www/app",
  "uploadOnSave": true,
  "ignore": [".vscode", ".git", "*.log"]
}
```

- `"uploadOnSave": false` turns off upload on save for this project.
- `context`, and `profiles` with a `defaultProfile`, also work. Other settings of the VS Code extension are not used.
- **Keep this file out of Git.** It says where your server is.

The first upload in each project asks for your approval, because this file decides where your files go. The question comes
back when the file changes.

## Commands

| Command | What it does |
|---|---|
| `:SftpSync` or `:SftpSync sync` | List all changes, ask, then send them |
| `:SftpSync upload` | Upload this file, and decide what to do if somebody changed it |
| `:SftpSync download` | Compare this file with the server's copy |
| `:SftpSync download_folder [folder]` | Compare a folder, and choose which files to take |
| `:SftpSync toggle` | Turn upload on save on or off |
| `:SftpSync forget_approval` | Ask for approval again in this project |

In the list: `y` starts, `x` includes or excludes a file, `<CR>` shows the difference, `q` cancels.

In the left window of a comparison: `a` takes the server's copy, `o` sends yours, `q` closes. Both ask first.
You can also merge by hand: change your file on the right, save it, then press `o` on the left.

## When is it safe to replace the server's copy?

Only when nobody's work can be lost. The server's copy must be one of these:

- the version from your own last sync
- a version that was committed on your current branch
- the first part of your own upload that broke off

Everything else counts as somebody else's work, and you decide.

`:SftpSync` lists these files:

- files with uncommitted changes, also new ones
- files changed by your own commits on this branch, since it left the closest main branch (`origin`'s default branch,
  `main` or `master`). Your commits are the ones with your `user.email`; colleagues' commits are left out
- files you synced before that are different now, for example after you switched branches

A deleted file is only offered for deletion when Git knew it.

## What is never sent

- anything on the `ignore` list
- `.git`, `.vscode`, `.claude` and `.DS_Store`
- on save: files that Git ignores (`:SftpSync upload` can still send one)
- other Git worktrees inside the project folder
- links, and files reached through a link that leaves the project

## Limits

- Two people who upload the same file at the same moment can still overwrite each other. The check and the upload are
  separate steps, a fraction of a second apart.
- File permissions are not synced. A new file gets the permissions of your local copy.
- Empty folders are not created or removed.
- Folder downloads never delete local files.

## Private data

The plugin remembers a checksum for each synced file. It also keeps a copy of every file it replaces after a question.
Both are in `stdpath("state")/sftp-sync`, readable only by you. Delete the `backups` folder there when you no longer need it.

## Tests

```sh
tests/run.sh                 # all tests
tests/run.sh "conflict"      # only tests with this in their name
```

The script starts a temporary SFTP server that only your own computer can reach, and removes it at the end. It never
connects to a real server. It needs `sshd` and `ssh-keygen`, which come with macOS and with the OpenSSH server package on
Linux.
