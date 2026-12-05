# Sunshine Einrichtung Easy

[Deutsch](README.md) | **English**

A one-click assistant that gets a Windows PC streaming-ready: installs
**Sunshine**, **separates game audio from voice chat** (Voicemeeter), sets up
**Tailscale**, adds programs as Moonlight tiles and configures the web login.

German and English, every step can run on its own, idempotent — and with a real
rollback.

![Screenshot](docs/screenshot.png)

## The six steps

| # | Step | What it does |
|---|---|---|
| 1 | **Install Sunshine** | Downloads the latest release from GitHub, installs it silently, sets up the service and firewall, writes the configuration |
| 2 | **Separate audio** | Voicemeeter Banana, output device via MME, real tone test with peak measurement, automatic fallback |
| 3 | **Set up Tailscale** | Detects or installs Tailscale, adopts the tailnet IP, sets `packetsize` to match the MTU |
| 4 | **Add apps** | Adds programs as Moonlight tiles (templates for Desktop, Steam, Explorer) |
| 5 | **Set web login** | Username and password for the Sunshine web UI, including a login test |
| 6 | **Final check** | Eight checks: service, ports, Voicemeeter, default device, audio sink, apps, gamepad, Tailscale |

## What makes it different

- **Audio that actually works.** The assistant plays a real three-second tone and
  measures the peak level to confirm audio reaches the output. If a driver stays
  silent (WDM/KS do on some PCs), it switches to MME automatically.
- **A watchdog instead of a one-time setting.** An invisible scheduled task checks
  the output device and the default roles every five minutes. Changes you make in
  the Voicemeeter window are **adopted**, not reverted.
- **No virtual-cable guesswork.** If someone unplugs their headset, the assistant
  falls back to the physical default device instead of going silent.
- **A gamepad that doesn't surprise you.** It uses ViGEmBus, not the paid
  Virtual HID driver that produces no controller at all without a licence.

## Requirements

- Windows 10 or 11, 64-bit (ARM64 is detected)
- Windows PowerShell 5.1 (preinstalled)
- Internet access during setup (GitHub, vb-audio.com, tailscale.com)
- Administrator rights — the EXE requests them via UAC on start

## Getting started

1. Download the latest `SunshineSetup-x.y.z.zip` from the
   [releases](https://github.com/FreakItOut/sunshine-einrichtung-easy/releases)
2. Extract it into a **writable folder** (Desktop, Documents, Downloads)
3. Run `SunshineSetup.exe` and confirm the UAC prompt
4. Run steps individually or pick **"Run all"**

The EXE unpacks its files next to itself on start — so do not place it in
`C:\Program Files`.

## What it changes on your PC

Transparency matters here, because the tool needs administrator rights:

- **Installs**: Sunshine (service `SunshineService`), Voicemeeter Banana and — if
  missing — Tailscale
- **Modifies**: `C:\Program Files\Sunshine\config\sunshine.conf` and `apps.json`
  (backed up on first run), the Windows default output device, the Voicemeeter profile
- **Creates**: scheduled task `Voicemeeter Layout Watch` (every five minutes,
  invisible), firewall rules for Sunshine
- **Sends nothing**: no telemetry, no accounts, no cloud. All downloads come from
  the official vendor sites.

The "Undo" action restores configuration and profile from the backups and removes
the created tasks and files. Installed programs are not uninstalled.

## Limitations

- **Tailscale login** has to be done by the user (`tailscale up`).
- **In-game voice chat** is part of the game process and always ends up in the
  stream. Only separate apps such as Discord or TeamSpeak can be separated.
- **SmartScreen** warns on first start because the EXE is not signed. See
  [RELEASE.md](RELEASE.md) for details.

## Building from source

```powershell
# Generate the icon (once)
powershell -ExecutionPolicy Bypass -File .\make-icon.ps1

# Build the EXE (requires the PowerShell module ps2exe)
powershell -ExecutionPolicy Bypass -File .\build-exe.ps1 -Version 1.3.4.0
```

Without an EXE you can also just run `SunshineSetup\Start.bat` — it starts the
assistant straight from the scripts.

## Layout

```
SunshineSetup\
  SunshineSetup.ps1      entry point (admin check, module loading)
  lib\                   logic: download, install, audio, Tailscale, apps, verify
  ui\main.ps1            WinForms interface
  i18n\de.json / en.json strings
  assets\                Voicemeeter profile, icon
  CONTRACT.md            interface contract between the modules
```

## Licence

[MIT](LICENSE) — use, modify and redistribute freely, without warranty.

The tool **bundles no third-party software**. It downloads Sunshine (GPL-3.0),
Voicemeeter (donationware) and Tailscale (BSD) from their official sources.
