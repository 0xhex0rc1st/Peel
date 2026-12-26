# Peel

Peel is a GNOME Shell extension for managing a local Tor SOCKS proxy. From the top bar, you can start or stop Tor, choose a bridge, select an exit country, and request a new Tor route.

**Peel is not a VPN or a kill switch.** Only apps you configure to use the proxy send traffic through it. **Tor: connected** means Peel’s own proxy check succeeded, not that all traffic on your computer is protected.

## Requirements

- Debian or Ubuntu with systemd and NetworkManager, and access to the Tor Project APT repository for your distribution.
- GNOME Shell 45–48 (the versions declared in the extension metadata).
- An account in the `sudo` group for panel actions. The Expert Bundle download used to refresh bridge data targets Linux x86-64.

## Install

open a terminal in the `peel/` directory, and run:

```sh
sudo sh installer.sh
```

Log out and back in. If the panel button does not appear, run this as your desktop user:

```sh
gnome-extensions enable peel@local
```

The installer configures the Tor Project APT repository, installs Tor and Lyrebird, replaces `/etc/tor/torrc`, and installs a sudoers rule for selected panel actions. If a pre-Peel `torrc` exists, the installer saves it as `/etc/tor/torrc.before-peel`. Try a fresh install and an upgrade in a disposable VM before deploying to a machine with an existing Tor setup.

## Use Peel

- **Turn on Tor routing** starts the local Tor service. Configure each app you want to use with Peel to use SOCKS5 at `127.0.0.1:9050`. Where available, enable hostname resolution through the proxy.
- **Bridge** lets you choose a direct connection to the Tor network or an available bridge. **Direct (no bridge)** still uses Tor; it means Tor connects without a bridge.
- **Exit country** defaults to **Auto (global)**. When the live relay list loads, the menu shows relay counts and filters countries by known exit availability. Before it loads, the menu shows all supported countries. A relay count does not guarantee that a particular connection will succeed. If a selected country does not work, switch back to **Auto (global)**.
- **New Tor route** asks Tor to use fresh circuits for new connections. It does not move existing connections or guarantee a different public IP.
- **Turn off Tor routing** stops the local service after confirmation. Apps using the proxy lose their Tor connection. Peel cannot control whether an app falls back to a direct connection.

## Uninstall

From the extracted `peel/` directory, run:

```sh
sudo sh uninstaller.sh
```

If the active `torrc` still matches the shipped copy, the uninstaller restores the saved pre-Peel configuration. If you edited `torrc` or have no backup, first prepare a working non-Peel configuration, then run:

```sh
sudo sh uninstaller.sh --keep-torrc
```

The uninstaller verifies the resulting configuration after moving Peel’s config fragments aside. If verification or restart fails, it restores the files. Tor packages, boot enablement, the APT repository, AppArmor settings, and the pre-Peel backup are kept. Log out and back in to unload the extension.