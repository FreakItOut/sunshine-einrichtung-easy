# Changelog

Alle nennenswerten Änderungen an diesem Projekt.
Format nach [Keep a Changelog](https://keepachangelog.com/de/1.1.0/),
Versionierung nach [Semantic Versioning](https://semver.org/lang/de/).

## [1.3.4] – 2026-12-05

### Hinzugefügt
- Audio-Schritt weist darauf hin, dass das Ausgabegerät jederzeit im
  Voicemeeter-Fenster geändert werden kann.

### Geändert
- **Wächter übernimmt Nutzeränderungen**: Wird A1 im Voicemeeter-Fenster auf ein
  vorhandenes MME-Gerät gestellt, wird das ins Profil geschrieben statt nach
  fünf Minuten zurückgesetzt.
- MME-Gerätenamen werden auf 31 Zeichen normalisiert (längere Namen werden von
  Voicemeeter zwar gespeichert, aber nicht gebunden — Ergebnis wäre Stille).

## [1.3.3] – 2026-12-04

### Hinzugefügt
- **Echter Rückbau (Undo)**: Sicherung von `sunshine.conf`, `apps.json` und des
  Voicemeeter-Profils beim ersten Lauf; Wiederherstellung auf Knopfdruck.
- **App-Vorlagen** im Assistenten: Desktop, Steam (nur wenn installiert), Explorer.

### Geändert
- App-Liste, Geräteauswahl, Prüf-Liste und Detailbereich nutzen eigene,
  themenkonforme Listen statt systemgezeichneter Steuerelemente.

## [1.3.2] – 2026-12-04

### Behoben
- Fehlt das eingestellte Ausgabegerät (z. B. Headset abgezogen), weicht der
  Assistent auf das physische Standardgerät aus, statt stumm zu bleiben. Die
  Wunschkonfiguration bleibt dabei erhalten.

## [1.3.1] – 2026-12-04

### Behoben
- Geräteliste zeigte nur den Endpunktnamen ohne Adapter. Dadurch wurden Geräte
  wie „Lautsprecher (MCHOSE V9 PRO)" und „Lautsprecher (Realtek)" zu einem
  Eintrag zusammengefasst und waren nicht auswählbar.
- Aufklapp-Symbol der Geräteauswahl war system-hell und überdeckte den Text.

## [1.3.0] – 2026-12-04

### Geändert
- Vollständiges Oberflächen-Redesign: dunkles Layout, Schrittkarten mit
  Nummern und Statuspunkten, goldene Akzentfarbe, DE/EN-Segment-Schalter,
  eigener Fortschrittsbalken.

### Hinzugefügt
- Erste EXE-Ausgabe (`SunshineSetup.exe`) mit Icon, Versionsinformationen und
  Administrator-Manifest.

## [1.2.0] – 2026-12-03

### Hinzugefügt
- Prüfpunkt für den Gamepad-Treiber (ViGEmBus statt kostenpflichtigem Virtual HID).
- Auswahl des Audio-Ausgabegeräts im Assistenten.
- Automatische Korrektur von `gamepad_driver`, wenn ein unbrauchbarer Treiber
  konfiguriert war.

## [1.1.0] – 2026-12-03

### Behoben
- Voicemeeter-Installer meldet Exitcode 1 trotz erfolgreicher Installation;
  die Bewertung erfolgt jetzt über den installierten Zustand.
- Standard-Rollen wurden dadurch nicht gesetzt — jetzt auch bei Teilinstallation.
- Portprüfung lief zu früh nach dem Dienststart.

## [1.0.0] – 2026-12-01

### Hinzugefügt
- Erste Fassung: Sunshine installieren, Audio trennen (Voicemeeter, MME),
  Tailscale, Apps, Web-Zugang, Abschlussprüfung.
- Unbeaufsichtigte Beta-Variante mit deutschem und englischem Interface.
