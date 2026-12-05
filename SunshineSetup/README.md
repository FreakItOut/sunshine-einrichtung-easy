# Sunshine Setup-Assistent

Ein Doppelklick-Tool für Windows (PowerShell + WinForms), das einen fremden PC
streaming-fertig macht: Sunshine installieren, Audio sauber trennen
(Voicemeeter Banana), Tailscale für den Zugriff von außen einrichten,
Startprogramme eintragen und den Web-Zugang setzen. Die Oberfläche ist
deutsch und englisch umschaltbar.

---

## 1. Was das Tool macht

Der Assistent führt sechs Schritte aus. Jeder Schritt läuft einzeln, prüft
vorher den Zustand des PCs und ist idempotent – mehrfaches Ausführen macht
nichts kaputt.

| Reihenfolge | Schritt | Inhalt |
|---|---|---|
| 1 | **Sunshine installieren** | Lädt den aktuellen Sunshine-Windows-Installer (MSI, AMD64/ARM64) von GitHub und installiert ihn still. Schreibt `virtual_sink` und die Tailscale-IP in `sunshine.conf`, startet den Dienst `SunshineService` neu und legt die Firewall-Regel an. |
| 2 | **Audio trennen (Voicemeeter)** | Installiert Voicemeeter Banana (still, `-i`), lädt das Profil aus `assets\voicemeeter-template.xml` und setzt den A1-Ausgang auf das physische Gerät. Standard ist **MME** – WDM öffnete auf Windows 11 25H2 mit Realtek-Onboard das Gerät, lieferte aber keinen Ton. Ob wirklich Signal ankommt, prüft ein kurzer **Testton (3 s, 440 Hz)** über die Lautsprecher; bleibt der Ausgang stumm, wechselt der Schritt automatisch auf MME, WDM wird nur per Option erzwungen. Danach startet Voicemeeter und Windows-Standardausgabe steht auf `Voicemeeter Input`. Autostart-Eintrag inklusive. |
| 3 | **Tailscale einrichten** | Erkennt eine vorhandene Tailscale-Installation oder installiert sie still. Liest `tailscale ip -4` und übernimmt die Tailnet-IP als `external_ip` in die Sunshine-Konfiguration. Ohne Login wird der Schritt als „Anmeldung erforderlich“ gemeldet. |
| 4 | **Apps hinzufügen** | Trägt ausgewählte Programme in `C:\Program Files\Sunshine\config\apps.json` ein (gleicher Name wird ersetzt), damit sie im Webinterface als Kacheln startbar sind. |
| 5 | **Web-Zugang setzen** | Setzt Benutzername und Passwort für das Sunshine-Webinterface (Port 47990) über `sunshine.exe --creds` und prüft die Anmeldung. |
| 6 | **Abschlussprüfung** | Prüft Dienst, Ports 47989/47990, Voicemeeter-Prozess, Standardgerät, `virtual_sink`, Anzahl der Apps, die Erreichbarkeit der Tailscale-IP sowie den Gamepad-Treiber. |

Zusätzlich: „Prüfen“ zeigt den aktuellen Zustand eines Schritts, „Diesen
Schritt ausführen“ startet nur diesen Schritt, „Rückgängig“ nutzt – wenn
vorhanden – die Undo-Funktion des Schritts.

Die Abschlussprüfung kontrolliert auch den Gamepad-Treiber **ViGEmBus** –
den kostenlosen Standard für virtuelles Gamepad-Streaming; ein
kostenpflichtiger Virtual-HID-Treiber ist nicht erforderlich. Beim Schritt
**Audio trennen** lässt sich bei Bedarf ein physisches Ausgabegerät
auswählen, über das Voicemeeter den Ton ausgibt. Bleibt die Auswahl auf
„Automatisch“, nimmt der Assistent das aktuelle Standardgerät ohne
virtuelle Geräte.

---

## 2. Voraussetzungen

- Windows 10 oder Windows 11 (64 Bit; ARM64 wird erkannt)
- Windows PowerShell 5.1 (ist vorinstalliert)
- Internetzugang während der Einrichtung (GitHub, vb-audio.com, tailscale.com)
- **Administratorrechte** – das Tool fordert sie beim Start per UAC an
- Empfohlen: ein Tailscale-Konto, das auf dem Ziel-PC angemeldet wird
- Für die Audio-Trennung sollte ein physisches Ausgabegerät vorhanden sein
  (Lautsprecher, HDMI, USB-DAC …)

Das Tool liegt vollständig im Ordner `SunshineSetup` und kann kopiert werden.
Es schreibt nur in diesen Ordner (`logs`, `downloads`, `work`) sowie in die
Zielkonfigurationen von Sunshine und Voicemeeter.

---

## 3. Starten

1. Ordner `SunshineSetup` auf den Ziel-PC kopieren (z. B. auf den Desktop).
2. **`Start.bat`** doppelklicken.
3. Die UAC-Abfrage mit „Ja“ bestätigen – der Assistent startet sich selbst
   mit Administratorrechten neu.
4. Im Fenster: Schritte einzeln prüfen/ausführen oder direkt
   **„Alles ausführen“** wählen.

Alternativ in einer PowerShell-Konsole:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\SunshineSetup.ps1
```

Sprache direkt setzen:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\SunshineSetup.ps1 -Language en
```

Die Sprache lässt sich jederzeit unten rechts im Fenster umschalten
(DE/EN). Die Auswahl gilt für die Oberfläche; technische Logzeilen bleiben
englisch.

---

## 4. Die Oberfläche

- **Links:** alle Schritte mit Statuspunkt – grau = offen, gelb = läuft bzw.
  Hinweis, grün = erledigt, rot = Fehler.
- **Rechts:** Titel, Beschreibung und der Bereich des Schritts:
  - *Apps*: Liste der Einträge, „Hinzufügen …“ (Dateiauswahl) und „Entfernen“.
  - *Web-Zugang*: Benutzer, Passwort, „Generieren“ und „Passwort anzeigen“.
  - *Audio*: Auswahl des physischen Ausgabegeräts (oder automatisch).
  - *Alle anderen*: Text, „Prüfen“, „Diesen Schritt ausführen“, „Rückgängig“.
- **Unten:** Fortschrittsbalken, Statuszeile, „Zurück“, „Weiter“,
  „Alles ausführen“, „Stopp“, „Log öffnen“ und der Sprachumschalter.
- Am Ende erscheint eine **Zusammenfassung** der Prüfpunkte.

Die Schritte laufen in einem eigenen Runspace; die Oberfläche friert nie ein.
Meldungen und Fortschritt kommen über eine threadsichere Warteschlange zurück
und werden von einem Timer eingesammelt.

---

## 5. Wo liegt was?

```
SunshineSetup\
  SunshineSetup.ps1        Einstieg (Admin-Check, Elevation, Laden der Module)
  Start.bat                Doppelklick-Starter
  ui\main.ps1              komplette WinForms-Oberfläche
  i18n\de.json             deutsche Texte
  i18n\en.json             englische Texte
  lib\common.ps1           gemeinsame Helfer (vom Backend)
  lib\step-*.ps1           die sechs Schritte (vom Backend)
  assets\voicemeeter-template.xml   Voicemeeter-Profilvorlage
  logs\                    Protokolle je Lauf (setup-JJJJMMTT-HHMMSS.log)
  downloads\               heruntergeladene Installer (werden wiederverwendet)
  work\                    temporäre Entpack-Ordner
```

Fehlt eine Datei aus `lib\`, startet die Oberfläche trotzdem: der betroffene
Schritt wird rot als Fehler angezeigt, alle anderen bleiben nutzbar.

---

## 6. Protokoll und Fehlersuche

Jeder Lauf schreibt eine Logdatei nach `logs\`. Über **„Log öffnen“** landet
sie direkt im Editor. Typische Punkte:

| Meldung / Symptom | Ursache und Lösung |
|---|---|
| UAC-Fenster erscheint nicht | `Start.bat` als Administrator ausführen oder PowerShell direkt elevated starten. |
| Sunshine-Download schlägt fehl | Internet/Firewall prüfen; die MSI wird in `downloads\` zwischengespeichert und beim nächsten Lauf wiederverwendet. |
| „Anmeldung erforderlich“ bei Tailscale | Auf dem PC einmal `tailscale up` ausführen bzw. im Tailscale-Client anmelden, dann Schritt erneut starten. |
| Voicemeeter-Gerät fehlt | Nach der Installation von Voicemeeter den PC einmal neu starten, danach den Schritt wiederholen. |
| Webinterface meldet 401 | Benutzername/Passwort im Schritt „Web-Zugang“ neu setzen (Schritt erneut ausführen). |
| Ports 47989/47990 lauschen nicht | Dienst `SunshineService` neu starten; Firewall-Regel prüfen. |

Die Abschlussprüfung zeigt pro Punkt an, was fehlt; die Zusammenfassung nennt
die Anzahl der fehlgeschlagenen Schritte.

---

## 7. Rückgängig machen / Hinweise

Das Tool ist bewusst vorsichtig, aber es verändert ein System. Rückgängig
geht vieles manuell:

- **Schritte mit Undo:** Für Schritte, die eine `Undo-Step`-Funktion
  mitbringen, gibt es im Detailbereich die Schaltfläche **„Rückgängig“**.
  Fehlt sie, meldet die Statuszeile, dass der Schritt kein Undo anbietet.
- **Sunshine:** Deinstallieren über „Apps & Features“ (`Sunshine`). Die
  Konfiguration liegt unter `C:\Program Files\Sunshine\config\sunshine.conf`;
  vor Änderungen legt der Schritt eine Sicherung an (siehe Log). Die
  Firewall-Regel heißt `Sunshine` und kann in der Windows-Firewall entfernt
  werden.
- **Voicemeeter Banana:** Über „Apps & Features“ deinstallieren. Autostart
  entfernen: `HKCU:\Software\Microsoft\Windows\CurrentVersion\Run`, Wert
  `Voicemeeter` löschen. Die Standardausgabe danach wieder auf die
  gewünschten Lautsprecher stellen (Windows-Einstellungen → System → Sound).
- **Tailscale:** Über „Apps & Features“ deinstallieren; das Gerät im
  Tailscale-Adminbereich entfernen.
- **Web-Zugang:** Benutzername/Passwort erneut setzen oder in
  `sunshine.conf` die Zeilen `username`/`password` entfernen und den Dienst
  neu starten.
- **Apps:** Einträge in `C:\Program Files\Sunshine\config\apps.json`
  entfernen (oder im Webinterface löschen).

Weitere Hinweise:

- Das Tool installiert Software still; währenddessen bitte keine
  Installationsdialoge wegklicken.
- Nach Änderungen an Sunshine wartet das Tool bewusst ~25 s, bis der Encoder
  initialisiert ist – in dieser Zeit nicht abbrechen.
- Für die Audio-Trennung wird das aktuelle Standard-Ausgabegerät verwendet,
  sofern kein Gerät ausgewählt wurde; virtuelle Geräte (VB-Audio,
  Voicemeeter, Steam Streaming, CABLE) werden dabei übersprungen.
- Alle Schritte sind wiederholbar: bereits eingerichtete Dinge werden erkannt
  und als „Bereits eingerichtet“ gemeldet.

---

## 8. Für Entwickler

- Reines PowerShell 5.1, keine externen Module.
- Jede `.ps1`-Datei muss mit `[System.Management.Automation.PSParser]::Tokenize()`
  fehlerfrei parsen.
- Alle sichtbaren Texte stehen in `i18n\de.json` und `i18n\en.json`; beide
  Dateien müssen die gleichen Schlüssel enthalten. Fehlt ein Schlüssel, zeigt
  die Oberfläche den Schlüssel selbst an.
- Der Vertrag zwischen Oberfläche und Schritten steht in `CONTRACT.md`
  (Step-Metadaten, Codes, Kontext). Die Oberfläche übersetzt ausschließlich
  Codes wie `installed`, `already`, `skipped`, `failed`, `needs-login`.
