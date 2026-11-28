# Conduit SSH

A native macOS SSH client written in SwiftUI. It combines a terminal, port forwarding and an SFTP file browser, with secrets kept in the Keychain.

## Features

- **Saved connections**: host, port, user, group folders, notes. Search and group them in the sidebar.
- **Keychain storage**: passwords, private keys and key passphrases are stored in your login Keychain. They are never written to the app's JSON files. If no password is saved, the app asks for it at connect time and can save it for you.
- **SSH keys**: import existing keys (paste or pick the file) or generate a new Ed25519 key, then copy the public key for `authorized_keys`.
- **Terminal**: full xterm-256color terminal ([SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)) with several tabs per connection, all sharing one SSH connection. It handles window resizing and OSC 52 clipboard copy, and lets you set the font and theme.
- **ProxyJump / bastion hosts**: route a connection through another saved connection, like `ssh -J`. Jump hosts can be chained (up to 8 hops), and each hop uses its own saved password or key and its own host key check. Host names are resolved by the jump host, so internal names and private IPs work. The terminal, file browser and port forwards all run through the jump.
- **Port forwarding**: local (`-L`), remote (`-R`) and dynamic SOCKS5 (`-D`) forwards. Forwards are saved per connection, can start automatically on connect, and show their status and open-connection count.
- **File browser (SFTP)**, similar to Cyberduck:
  - browse with back, forward, up, breadcrumbs and a typed path; filter; show hidden files
  - upload by drag-and-drop from Finder or with the Upload button (files and whole folders)
  - download files and folders to any folder (Downloads by default)
  - **drag to download**: drag one or more files and folders from the browser onto a folder in Finder (or the Desktop, or a Finder sidebar item) and they are added to the transfer queue, downloading into that folder. In the sandbox, the drop grants access to that folder; if it ever doesn't, Conduit SSH asks you to confirm the folder in an open panel. Dragging into an app that wants the file right away (Mail, Messages) also works: the app gets the file when its download finishes
  - drop files from Finder onto a folder row to upload into that folder
  - new folder or file, rename, delete (recursive), chmod editor, copy path
  - double-click a folder to open it, or a file to download it
  - **edit remote files**: right-click a file and choose Edit. It downloads into a text editor window (monospaced, undo, find and replace, line wrap, no smart quotes). Save (⌘S) uploads it back in place, keeping the file's owner and permissions. If the file changed on the server since you opened it, you are asked whether to overwrite it or reload. Closing a window or quitting with unsaved changes asks first. Text files up to 10 MB in UTF-8 or Latin-1; binary files are refused
- **Transfer queue**, like Cyberduck's:
  - one queue for every connection, in a Transfers window (⌥⌘T) and in a panel under each connection's file browser
  - runs up to N transfers at a time (1–10, default 3); the rest wait as *Queued* and can be dragged to reorder or moved to the top
  - clear status per transfer: queued, preparing, running (progress, speed, time left, file count), completed, *completed with errors*, cancelled, failed
  - **Retry** on any failed or cancelled transfer, plus **Retry Failed** for all of them. Retrying resumes: complete files are skipped and partial ones continue
  - a folder transfer keeps going when one file fails and ends as *Completed with N errors*, listing the failed files with reasons. Retry redoes only those
  - **pause and resume**: Pause any queued or running transfer (or Pause All / Resume All). Resume continues from where it stopped, also after the app restarts; paused transfers stay paused until you resume them
  - **safe resume** for interrupted downloads and uploads. Downloads are written strictly in order to `<name>.download`, so the partial file is always a clean prefix. Uploads go to a hidden `.<name>.conduit-ssh-part` on the server and are renamed into place only when complete, so a half-uploaded file never appears under its real name. Resuming an upload rewrites the last 512 KB, the most that can be unconfirmed while chunks are in flight
  - a "file already exists" dialog offering Overwrite, Resume, Rename (keep both) or Skip, with an option to apply the same answer to the rest of that transfer. A default for uploads and downloads can be set in Settings → Transfers
  - transfers queued while a connection is down start when it reconnects. If a connection drops, its running transfers fail and can be retried after reconnecting
  - the queue is saved to disk on every change and when the app quits, so it survives a quit or a crash. On the next launch, transfers that were running or queued come back as *Interrupted* and resume automatically once you connect to their server. Finished ones stay in the list as history until cleared. Files you picked are reopened through security-scoped bookmarks
  - the Dock icon and the toolbar show how many transfers are active, and the toolbar turns red when some failed
- **Host key verification**: trust on first use, with a fingerprint prompt and a loud warning if a key changes. Manage trusted hosts in Settings → Known Hosts.

## Building

Requirements: macOS 15 (Sequoia) or later, Xcode 16 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The Xcode project is generated from `project.yml`, so it is not committed.

```bash
brew install xcodegen
```

```bash
xcodegen generate
```

```bash
open ConduitSSH.xcodeproj
```

Then build and run the **ConduitSSH** scheme (⌘R). Xcode fetches the Swift packages on first open. The project signs with "Sign to Run Locally" (`-`). To distribute the app, set your team in the target's Signing settings.

CI builds the app on every push (`.github/workflows/build.yml`).

## Releasing

Pushing a version tag on `main` publishes a GitHub release (`.github/workflows/release.yml`):

```bash
git tag v1.2.0 origin/main
```

```bash
git push origin v1.2.0
```

The workflow checks that the tag's commit is on `main`, then builds a universal (Apple Silicon and Intel) Release build with version `1.2.0` and the commit count as the build number, and attaches `ConduitSSH-1.2.0.dmg`, `ConduitSSH-1.2.0.zip` and `SHA256SUMS.txt` to a release with generated notes. A tag with a suffix, such as `v1.2.0-beta.1`, becomes a pre-release. The `MARKETING_VERSION` in `project.yml` is only used for local builds.

Without signing secrets the app is ad-hoc signed and not notarized, so macOS blocks it on first launch: open it once, then allow it in System Settings → Privacy & Security. To sign with a Developer ID certificate and notarize, add these repository secrets:

| Secret | Value |
| --- | --- |
| `MACOS_CERTIFICATE` | base64 of the "Developer ID Application" certificate exported as `.p12` (`base64 -i cert.p12 \| pbcopy`) |
| `MACOS_CERTIFICATE_PASSWORD` | the `.p12` password |
| `APPLE_ID` | the Apple ID used to notarize |
| `APPLE_TEAM_ID` | your 10-character team ID |
| `APPLE_APP_PASSWORD` | an app-specific password for that Apple ID |

With only the certificate secrets set, the app is signed but not notarized.

## Project layout

```
project.yml                 XcodeGen spec: targets, packages, entitlements
ConduitSSH/
  App/ConduitSSHApp.swift      App entry, menu commands
  Models/                   SSHConnection, PortForward, SSHKeyItem, RemoteFile
  Storage/
    KeychainService.swift   Generic-password Keychain wrapper
    ConnectionStore.swift   Saved connections and keys (JSON metadata + Keychain secrets)
    KnownHostsStore.swift   Trusted host keys
    TerminalPreferences.swift
  SSH/
    SSHSession.swift        One live connection: connect, auth, host key prompt, owns everything below
    TerminalSession.swift   PTY shell channel <-> SwiftTerm view
    PortForwardManager.swift  -L / -R / -D forwards
    GlueHandler.swift       Joins a local socket to an SSH channel (SwiftNIO)
    SOCKS5Handler.swift     Minimal SOCKS5 server for dynamic forwards
    FileBrowserModel.swift  SFTP browsing and file operations
    PrivateKeyParser.swift  Key parsing, fingerprints, Ed25519 generation
    HostKeyVerifier.swift   Trust on first use
  Transfers/
    Transfer.swift          One queued upload/download and its state
    TransferQueue.swift     App-wide queue: concurrency limit, retry, reorder, conflict questions
    TransferEngine.swift    Plans and runs a transfer: per-file errors, resume, pipelined SFTP I/O
    DragOutDownloads.swift  Rows dragged to Finder: file promises -> queued downloads into the drop folder
  Editor/
    RemoteEditorModel.swift  Downloads a file for editing and uploads it on save, with change detection
    RemoteEditorWindow.swift Editor windows: one per file, unsaved-changes prompts on close and quit
    RemoteEditorView.swift   The editor UI and its plain-text NSTextView
  Views/                    SwiftUI views (the file list is an NSTableView: RemoteFileTable.swift)
```

SSH is implemented in pure Swift on [Citadel](https://github.com/orlandos-nl/Citadel), which is built on SwiftNIO SSH. The app does not use the system `ssh` binary.

## Where data lives

The app is sandboxed, so its data lives in its container:

- `~/Library/Containers/com.example.conduit-ssh/Data/Library/Application Support/ConduitSSH/`: `connections.json`, `keys.json` (metadata and public keys only), `known_hosts.json` and `transfers.json` (the transfer queue)
- Keychain: items with service `com.example.conduit-ssh`

Because of the sandbox, the app cannot read `~/.ssh/config`, `~/.ssh/known_hosts` or your keys on its own. Import keys through the Import dialog (press ⇧⌘. in the file dialog to show `~/.ssh`).

## Known limitations

These come from the SSH library and are worth knowing before you rely on the app:

- **RSA keys use SHA-1 signatures (`ssh-rsa`).** OpenSSH 8.8 and later reject these by default, so RSA keys fail on most modern servers. Use Ed25519 keys; Settings → Keys can generate one.
- **Key formats**: Ed25519 and RSA keys in OpenSSH format (encrypted or not), and ECDSA keys in unencrypted PEM format. ECDSA keys in OpenSSH format and encrypted PEM keys are not supported. Convert them with `ssh-keygen -p -m PEM -f key` (ECDSA) or `ssh-keygen -p -f key` (to OpenSSH format).
- **No keyboard-interactive auth.** Servers that only offer keyboard-interactive or 2FA prompts will not accept a password login.
- No ssh-agent, `~/.ssh/config` import or X11 forwarding yet. Jump hosts must be saved connections; one-off `user@host` jump specs aren't supported.
- Remote forwards need an explicit port (not 0), and the server must allow them (`AllowTcpForwarding`, and `GatewayPorts` for non-loopback binds).
- Files cannot be dragged out of the browser into Finder; use Download.
- An interrupted download leaves a `<name>.download` file next to its destination, and an interrupted upload leaves a hidden `.<name>.conduit-ssh-part` file on the server. Resume, Retry or a restored queue continues from them; if you never resume, delete them by hand.
- Replacing an existing file on upload deletes the old file just before the new one is renamed into place (SFTP v3 rename cannot overwrite), so there is a brief moment where neither exists.
- Resume trusts that the existing file is an earlier copy of the same file; it does not compare contents.

## Ideas for next steps

- `rsa-sha2-256/512` signing for RSA keys
- Import hosts from `~/.ssh/config`
- Remote file editing (download, open in an editor, re-upload on save)
- Drag files out to Finder with file promises
- Snippets and broadcast input to several terminals
