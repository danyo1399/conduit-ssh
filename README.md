# OpenSSH (macOS app)

A native macOS SSH client written in SwiftUI. It is not related to the OpenSSH project (openssh.com); the name is this repository's. It combines a terminal, port forwarding and an SFTP file browser, with secrets kept in the Keychain.

## Features

- **Saved connections**: host, port, user, group folders, notes. Search and group them in the sidebar.
- **Keychain storage**: passwords, private keys and key passphrases are stored in your login Keychain. They are never written to the app's JSON files. If no password is saved, the app asks for it at connect time and can save it for you.
- **SSH keys**: import existing keys (paste or pick the file) or generate a new Ed25519 key, then copy the public key for `authorized_keys`.
- **Terminal**: full xterm-256color terminal ([SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)) with several tabs per connection, all sharing one SSH connection. It handles window resizing and OSC 52 clipboard copy, and lets you set the font and theme.
- **Port forwarding**: local (`-L`), remote (`-R`) and dynamic SOCKS5 (`-D`) forwards. Forwards are saved per connection, can start automatically on connect, and show their status and open-connection count.
- **File browser (SFTP)**, similar to Cyberduck:
  - browse with back, forward, up, breadcrumbs and a typed path; filter; show hidden files
  - upload by drag-and-drop from Finder or with the Upload button (files and whole folders)
  - download files and folders to any folder (Downloads by default)
  - new folder or file, rename, delete (recursive), chmod editor, copy path
  - transfer queue with progress, speed and cancel. Transfers keep 16 SFTP requests in flight, so they are much faster than one request at a time.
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
open OpenSSH.xcodeproj
```

Then build and run the **OpenSSH** scheme (⌘R). Xcode fetches the Swift packages on first open. The project signs with "Sign to Run Locally" (`-`). To distribute the app, set your team in the target's Signing settings.

CI builds the app on every push (`.github/workflows/build.yml`).

## Project layout

```
project.yml                 XcodeGen spec: targets, packages, entitlements
OpenSSH/
  App/OpenSSHApp.swift      App entry, menu commands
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
    TransferManager.swift   Pipelined uploads and downloads
    PrivateKeyParser.swift  Key parsing, fingerprints, Ed25519 generation
    HostKeyVerifier.swift   Trust on first use
  Views/                    SwiftUI views
```

SSH is implemented in pure Swift on [Citadel](https://github.com/orlandos-nl/Citadel), which is built on SwiftNIO SSH. The app does not use the system `ssh` binary.

## Where data lives

The app is sandboxed, so its data lives in its container:

- `~/Library/Containers/com.example.openssh/Data/Library/Application Support/OpenSSH/`: `connections.json`, `keys.json` (metadata and public keys only) and `known_hosts.json`
- Keychain: items with service `com.example.openssh`

Because of the sandbox, the app cannot read `~/.ssh/config`, `~/.ssh/known_hosts` or your keys on its own. Import keys through the Import dialog (press ⇧⌘. in the file dialog to show `~/.ssh`).

## Known limitations

These come from the SSH library and are worth knowing before you rely on the app:

- **RSA keys use SHA-1 signatures (`ssh-rsa`).** OpenSSH servers from 8.8 on reject these by default, so RSA keys fail on most modern servers. Use Ed25519 keys; Settings → Keys can generate one.
- **Key formats**: Ed25519 and RSA keys in OpenSSH format (encrypted or not), and ECDSA keys in unencrypted PEM format. ECDSA keys in OpenSSH format and encrypted PEM keys are not supported. Convert them with `ssh-keygen -p -m PEM -f key` (ECDSA) or `ssh-keygen -p -f key` (to OpenSSH format).
- **No keyboard-interactive auth.** Servers that only offer keyboard-interactive or 2FA prompts will not accept a password login.
- No ssh-agent, `~/.ssh/config` import, ProxyJump/bastion support or X11 forwarding yet.
- Remote forwards need an explicit port (not 0), and the server must allow them (`AllowTcpForwarding`, and `GatewayPorts` for non-loopback binds).
- Files cannot be dragged out of the browser into Finder; use Download.

## Ideas for next steps

- ProxyJump (Citadel has `SSHClient.jump(to:)`)
- `rsa-sha2-256/512` signing for RSA keys
- Import hosts from `~/.ssh/config`
- Remote file editing (download, open in an editor, re-upload on save)
- Drag files out to Finder with file promises
- Snippets and broadcast input to several terminals
