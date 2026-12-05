# Sunshine Einrichtung Easy

**Deutsch** | [English](README.en.md)

Ein Klick-Assistent, der einen Windows-PC streaming-fertig macht: **Sunshine**
installieren, **Spiel- und Sprachchat-Audio trennen** (Voicemeeter), **Tailscale**
einrichten, Programme als Moonlight-Kacheln eintragen und den Web-Zugang setzen.

Deutsch und Englisch, jeder Schritt einzeln ausführbar, idempotent — und mit
echtem Rückbau.

![Screenshot](docs/screenshot.png)

## Die sechs Schritte

| # | Schritt | Inhalt |
|---|---|---|
| 1 | **Sunshine installieren** | Lädt die aktuelle Version von GitHub, installiert sie still, richtet Dienst und Firewall ein, schreibt die Konfiguration |
| 2 | **Audio trennen** | Voicemeeter Banana, Ausgabegerät über MME, echter Ton-Test mit Pegelmessung, automatischer Fallback |
| 3 | **Tailscale einrichten** | Erkennt oder installiert Tailscale, übernimmt die Tailnet-IP, setzt `packetsize` passend zur MTU |
| 4 | **Apps hinzufügen** | Trägt Programme als Moonlight-Kacheln ein (mit Vorlagen für Desktop, Steam, Explorer) |
| 5 | **Web-Zugang setzen** | Benutzername und Passwort für die Sunshine-Oberfläche, inklusive Login-Test |
| 6 | **Abschlussprüfung** | Acht Punkte: Dienst, Ports, Voicemeeter, Standardgerät, Audio-Senke, Apps, Gamepad, Tailscale |

## Was das Tool besonders macht

- **Audio, das wirklich funktioniert.** Der Assistent prüft mit einem echten
  3-Sekunden-Ton und einer Pegelmessung, ob am Ausgang Signal ankommt. Bleibt
  ein Treiber stumm (WDM/KS sind das auf manchen PCs), wird automatisch auf MME
  gewechselt.
- **Wächter statt Einmal-Einstellung.** Eine unsichtbare Aufgabe prüft alle
  5 Minuten Ausgabegerät und Standard-Rollen. Änderungen, die du im
  Voicemeeter-Fenster machst, werden **übernommen**, nicht zurückgesetzt.
- **Kein Virtuelles-Kabel-Rätselraten.** Zieht jemand das Headset ab, weicht der
  Assistent auf das physische Standardgerät aus statt stumm zu bleiben.
- **Gamepad, das nicht überrascht.** Setzt auf ViGEmBus, nicht auf den
  kostenpflichtigen Virtual-HID-Treiber, der ohne Lizenz keinen Controller erzeugt.

## Voraussetzungen

- Windows 10 oder 11, 64 Bit (ARM64 wird erkannt)
- Windows PowerShell 5.1 (vorinstalliert)
- Internetzugang während der Einrichtung (GitHub, vb-audio.com, tailscale.com)
- Administratorrechte — die EXE fordert sie beim Start per UAC an

## Loslegen

1. Neueste `SunshineSetup-x.y.z.zip` aus den [Releases](https://github.com/FreakItOut/sunshine-einrichtung-easy/releases) laden
2. In einen **beschreibbaren Ordner** entpacken (Desktop, Dokumente, Downloads)
3. `SunshineSetup.exe` starten und UAC bestätigen
4. Schritte einzeln prüfen oder **„Alles ausführen"** wählen

Die EXE entpackt ihre Dateien beim Start neben sich selbst — deshalb nicht nach
`C:\Program Files` legen.

## Was auf dem PC verändert wird

Transparenz ist hier wichtig, weil das Tool Administratorrechte braucht:

- **Installiert**: Sunshine (Dienst `SunshineService`), Voicemeeter Banana und — falls nötig — Tailscale
- **Ändert**: `C:\Program Files\Sunshine\config\sunshine.conf` und `apps.json`
  (Sicherung beim ersten Lauf), Windows-Standardausgabe, Voicemeeter-Profil
- **Legt an**: geplante Aufgabe `Voicemeeter Layout Watch` (alle 5 Minuten, unsichtbar),
  Firewall-Regeln für Sunshine
- **Sendet nichts**: keine Telemetrie, keine Konten, keine Cloud. Alle Downloads
  kommen von den offiziellen Herstellerseiten.

Der Schritt „Rückgängig" stellt Konfiguration und Profil aus den Sicherungen
wieder her und entfernt die angelegten Aufgaben und Dateien. Installierte
Programme werden dabei nicht deinstalliert.

## Grenzen

- **Tailscale-Anmeldung** muss der Nutzer selbst machen (`tailscale up`).
- **In-Game-Sprachchat** gehört zum Spielprozess und landet immer im Stream.
  Getrennt werden können nur separate Apps wie Discord oder TeamSpeak.
- **SmartScreen** warnt beim ersten Start, weil die EXE nicht signiert ist.
  Details siehe [RELEASE.md](RELEASE.md).

## Selbst bauen

```powershell
# Icon erzeugen (einmalig)
powershell -ExecutionPolicy Bypass -File .\make-icon.ps1

# EXE bauen (benötigt das PowerShell-Modul ps2exe)
powershell -ExecutionPolicy Bypass -File .\build-exe.ps1 -Version 1.3.4.0
```

Alternativ ohne EXE: `SunshineSetup\Start.bat` doppelklicken — startet den
Assistenten direkt aus den Skripten.

## Aufbau

```
SunshineSetup\
  SunshineSetup.ps1      Einstiegspunkt (Admin-Check, Laden der Module)
  lib\                   Logik: Download, Installation, Audio, Tailscale, Apps, Prüfung
  ui\main.ps1            WinForms-Oberfläche
  i18n\de.json / en.json Texte
  assets\                Voicemeeter-Profil, Icon
  CONTRACT.md            Schnittstellen-Vertrag der Module
```

## Lizenz

[MIT](LICENSE) — Nutzung, Änderung und Weitergabe erlaubt, ohne Gewähr.

Das Tool **bündelt keine Fremdsoftware**. Es lädt Sunshine (GPL-3.0),
Voicemeeter (Donationware) und Tailscale (BSD) von den offiziellen Quellen.
