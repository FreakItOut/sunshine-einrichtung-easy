# CONTRACT â€” Sunshine Setup-Assistent

Ziel: Ein Doppelklick-Tool (PowerShell + WinForms), das auf einem fremden Windows-PC
Sunshine installiert und konfiguriert â€“ inklusive Audio-Trennung, Tailscale und App-EintrÃ¤gen.
Deutsch + Englisch umschaltbar. LÃ¤uft als Admin (UAC).

Alle Pfade relativ zu `SunshineSetup\`.

---

## 1. Datei-Besitz (strikt einhalten!)

**Backend** schreibt ausschlieÃŸlich:
```
lib\common.ps1
lib\step-sunshine.ps1
lib\step-audio.ps1
lib\step-tailscale.ps1
lib\step-apps.ps1
lib\step-password.ps1
lib\step-verify.ps1
assets\voicemeeter-template.xml     (liegt bereits dort, nur lesen!)
```

**Frontend** schreibt ausschlieÃŸlich:
```
SunshineSetup.ps1        (Einstiegspunkt)
Start.bat                (Elevation + Start)
ui\main.ps1              (WinForms-OberflÃ¤che)
i18n\de.json
i18n\en.json
README.md
```

Niemals Dateien der anderen Seite anfassen. Keine neuen Dateien auÃŸerhalb der Liste.

---

## 2. Gemeinsamer Kontext

`$Ctx` ist eine Hashtable, die vom Frontend erzeugt und an alle Steps Ã¼bergeben wird:

```powershell
$Ctx = @{
    Root        = 'C:\...\SunshineSetup'          # Ordner des Tools
    Language    = 'de'                             # 'de' | 'en'
    LogFile     = 'C:\...\logs\setup-20261201-120000.log'
    DownloadDir = 'C:\...\downloads'
    WorkDir     = 'C:\...\work'
    Options     = @{}                              # freie Schritt-Optionen
    Steps       = @{}                              # Id -> letztes Ergebnis
    Log         = { param($level,$text) }          # ScriptBlock, vom UI gesetzt
    Progress    = { param($percent,$text) }        # ScriptBlock, vom UI gesetzt
}
```

Backend darf `$Ctx.Log` / `$Ctx.Progress` aufrufen, aber **niemals** eigene Fenster Ã¶ffnen.
Backend schreibt **keine** benutzersichtbaren deutschen/englischen SÃ¤tze â€“ siehe Â§4.

---

## 3. Step-Vertrag

Jede Datei `lib\step-*.ps1` definiert beim Dot-Sourcing:

```powershell
$script:StepMeta = @{
    Id       = 'sunshine'            # eindeutig, klein, ohne Leerzeichen
    Order    = 10                    # 10,20,30,40,50,90
    TitleKey = 'step.sunshine.title' # i18n-Key
    DescKey  = 'step.sunshine.desc'
    Optional = $false
    Admin    = $true
}

function Test-StepState {
    param($Ctx)
    # -> [pscustomobject]@{ Status='ok'|'partial'|'missing'; Detail='technischer Text (englisch)' }
}

function Invoke-Step {
    param($Ctx)
    # -> [pscustomobject]@{
    #      Ok     = [bool]
    #      Code   = 'installed'|'already'|'skipped'|'failed'   # UI mappt auf i18n
    #      Detail = 'technischer Text fÃ¼rs Log (englisch)'
    #      Items  = @('...')                                    # optionale Zusatzzeilen
    #   }
}

function Undo-Step {
    param($Ctx)
    # optional; -> @{ Ok=[bool]; Detail='...' }
}
```

`Invoke-Step` wirft keine Exceptions nach auÃŸen â€“ alles in try/catch, Fehler als
`Ok=$false; Code='failed'; Detail=<Fehlermeldung>`.

Reihenfolge (Order): sunshine=10, audio=20, tailscale=30, apps=40, password=50, verify=90.

---

## 4. Codes statt Texte (fÃ¼r DE/EN)

Das Backend liefert **Codes**, das Frontend Ã¼bersetzt Ã¼ber i18n-Keys:

| Ort | Key-Schema |
|---|---|
| Schritt-Titel | `step.<id>.title` |
| Schritt-Beschreibung | `step.<id>.desc` |
| Ergebnis | `step.<id>.result.<code>` (z. B. `step.sunshine.result.installed`) |
| Abschluss-Zusammenfassung | `verify.summary.ok` / `verify.summary.warn` / `verify.summary.fail` |

Frontend muss fÃ¼r **jeden** verwendeten Key einen Eintrag in `de.json` **und** `en.json` haben.

---

## 5. Downloads (Backend)

Alle Downloads nach `$Ctx.DownloadDir`, mit Fortschritt Ã¼ber `$Ctx.Progress`.
Immer `-UseBasicParsing`, TLS1.2 erzwingen, User-Agent setzen, Timeout 30 s.
Wenn Datei schon vorhanden und > 0 Bytes: wiederverwenden.

### Sunshine
1. `https://api.github.com/repos/LizardByte/Sunshine/releases/latest` (curl.exe `-sL -H "User-Agent: ..."`,
   weil PS 5.1 bei Redirects scheitert).
2. Asset wÃ¤hlen: `Sunshine-Windows-AMD64-installer.msi` (bzw. `ARM64` wenn
   `$env:PROCESSOR_ARCHITECTURE -eq 'ARM64'`).
3. Installation: `msiexec.exe /i "<msi>" /qn /norestart` und auf Exitcode 0/3010 warten.

### Voicemeeter Banana
1. Seite `https://vb-audio.com/Voicemeeter/banana.htm` laden, per Regex
   `https://download\.vb-audio\.com/Download_CABLE/VoicemeeterSetup_v\d+\.zip` finden.
2. ZIP herunterladen, nach `$Ctx.WorkDir` entpacken (`Expand-Archive`), darin `voicemeeterprosetup.exe`.
3. Silent-Install: `<setup>.exe -i` (verifiziert: funktioniert, kein Reboot nÃ¶tig).
4. Warten bis Render-GerÃ¤t `Voicemeeter Input` existiert (max. 90 s, per MMDevices-Registry
   oder `C:\Program Files\Sunshine\tools\audio-info.exe`).

### Tailscale
- Erkennen Ã¼ber `C:\Program Files\Tailscale\tailscale.exe` oder `Get-Command tailscale`.
- Fehlt es: `https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe` laden und
  `Start-Process -Wait` mit `/quiet` starten (best effort, Fehler nur als Hinweis).

---

## 6. Fachliche Details (verifiziert auf dem Referenz-PC)

### Sunshine
- Programm: `C:\Program Files\Sunshine\sunshine.exe`, Dienst `SunshineService`.
- Config: `C:\Program Files\Sunshine\config\sunshine.conf` (key = value, alphabetisch).
- Zu setzen: `virtual_sink = Voicemeeter Input (VB-Audio Voicemeeter VAIO)`,
  `external_ip = <Tailscale-IPv4>`, `origin_web_ui_allowed = wan`.
  **Bestehende Keys erhalten**, nur diese drei Ã¼berschreiben/ergÃ¤nzen.
- Nach Ã„nderung: `Restart-Service SunshineService` und 25 s warten (Encoder-Init).
- Dienst fehlt? `C:\Program Files\Sunshine\scripts\install-service.bat` ausfÃ¼hren.
- Firewall: `C:\Program Files\Sunshine\scripts\add-firewall-rule.bat` (falls vorhanden),
  sonst `New-NetFirewallRule` fÃ¼r `sunshine.exe` (TCP+UDP, inbound, alle Profile).

### Voicemeeter (Kern der Audio-Trennung)
- Programm: `C:\Program Files (x86)\VB\Voicemeeter\voicemeeterpro_x64.exe`.
- Konfiguration **Ã¼ber die Remote-API** (P/Invoke auf `VoicemeeterRemote64.dll`,
  `CallingConvention.StdCall`), Ablauf:
  1. `VBVMR_Login()` (RÃ¼ckgabe 0 = ok).
  2. `VBVMR_SetParameterStringA('Command.Load', '<pfad>\profil.xml')` â€“ lÃ¤dt Profil.
  3. `VBVMR_SetParameterStringA('Command.Save', '<pfad>\profil.xml')` â€“ schreibt zurÃ¼ck.
- Profil: `assets\voicemeeter-template.xml` nehmen und **nur** die Zeile
  `<OutputDev index='1' ... />` ersetzen durch:
  `<OutputDev index='1' type='3' name="<FriendlyName des physischen AusgabegerÃ¤ts>" />`
  `type='3'` = WDM (verifiziert).
- Physisches AusgabegerÃ¤t ermitteln: aktuelles Standard-WiedergabegerÃ¤t, aber
  GerÃ¤te mit `VB-Audio|Voicemeeter|Steam Streaming|CABLE` ausschlieÃŸen.
- Profil zusÃ¤tzlich nach `%APPDATA%\VoiceMeeterBananaDefault.xml` schreiben
  (dort liest Voicemeeter beim Start; verifiziert).
- Voicemeeter starten (falls nicht aktiv) und 8 s warten.
- Windows-Standardausgabe auf `Voicemeeter Input (VB-Audio Voicemeeter VAIO)` setzen
  fÃ¼r alle drei Rollen (Console/Multimedia/Communications).
  Umsetzung: COM-Interface `IPolicyConfig` (`SetDefaultEndpoint`) per `Add-Type`;
  alternativ Powershell-Implementierung von `IMMDeviceEnumerator` + PolicyConfig.
  **Nicht** SoundVolumeView mitliefern (Lizenz).
- Autostart: `HKCU:\Software\Microsoft\Windows\CurrentVersion\Run`, Name `Voicemeeter`,
  Wert `"C:\Program Files (x86)\VB\Voicemeeter\voicemeeterpro_x64.exe"`.

### Tailscale
- `tailscale ip -4` liefert die eigene Tailnet-IPv4 (100.x.y.z).
- Diese in `external_ip` schreiben.
- Erreichbarkeitstest: HTTPS GET auf `https://<ip>:47990/` â€“ Zertifikat ignorieren
  (`[Net.ServicePointManager]::ServerCertificateValidationCallback = {$true}` in PS 5.1,
  oder `curl.exe -k -s -o NUL -w "%{http_code}"`). 401/200 = erreichbar.
- Nicht eingeloggt â†’ `Code='needs-login'`, Details mit Hinweis auf `tailscale up`.

### Apps
- `C:\Program Files\Sunshine\config\apps.json`, Struktur:
  `{"apps":[{"name","cmd","working-dir","auto-detach","wait-all","exit-timeout","elevated","exclude-global-prep-cmd","output","image-path"}],"env":{}}`
- Eintrag anlegen/ersetzen (gleicher `name` wird ersetzt), JSON mit `ConvertTo-Json -Depth 6`.
- `$Ctx.Options.Apps` ist eine Liste von `@{ Name; Path; AutoDetach }`.

### Passwort
- `& 'C:\Program Files\Sunshine\sunshine.exe' --creds <user> <pass>`
  (Dienst vorher stoppen, danach starten; 25 s warten).
- PrÃ¼fen: Basic-Auth gegen `https://127.0.0.1:47990/api/apps` â†’ 200.
- `$Ctx.Options.Credentials = @{ Username; Password }`.

### Verify
- Dienst `SunshineService` = Running
- Ports 47989, 47990 lauschen
- Prozess `voicemeeterpro_x64` lÃ¤uft
- StandardgerÃ¤t = Voicemeeter Input
- `C:\Program Files\Sunshine\config\sunshine.conf` enthÃ¤lt `virtual_sink`
- Apps-Anzahl > 0
- Tailscale-IP erreichbar (401/200)
RÃ¼ckgabe: `Items` mit je `@{ Ok=[bool]; Key='verify.port' ; Detail='...' }` â€“ die UI
Ã¼bersetzt `verify.<id>` Keys. Verwende diese Ids: `service`, `ports`, `voicemeeter`,
`defaultDevice`, `virtualSink`, `apps`, `tailscale`.

---

## 7. UI-Anforderungen (Frontend)

- Fenster 960Ã—640, Titel â€žSunshine Setup-Assistent".
- Links: Liste der Schritte mit Statuspunkt (grau=offen, gelb=lÃ¤uft, grÃ¼n=ok, rot=Fehler).
- Rechts: Titel, Beschreibung, dynamischer Bereich je Schritt:
  - `apps`: Liste vorhandener Apps + â€žHinzufÃ¼gen" (OpenFileDialog) + â€žEntfernen".
  - `password`: zwei TextBoxen (Benutzer, Passwort) + â€žGenerieren".
  - `audio`: Auswahl des AusgabegerÃ¤ts (ComboBox, physische GerÃ¤te) â€“ optional, sonst automatisch.
  - alle anderen: nur Text + â€žPrÃ¼fen"/â€žAusfÃ¼hren".
- Unten: Fortschrittsbalken, Statuszeile, Buttons â€žZurÃ¼ck", â€žWeiter", â€žAlles ausfÃ¼hren", Sprachumschalter (DE/EN).
- Steps laufen in einem **Runspace**, damit die UI nicht einfriert; Ergebnisse Ã¼ber
  eine synchronized Queue + WinForms-Timer einsammeln.
- Vor dem Start: Admin-PrÃ¼fung; wenn nicht elevated â†’ per `Start-Process -Verb RunAs` neu starten.
- Am Ende: Zusammenfassung + Button â€žLog Ã¶ffnen".
- Fehler dÃ¼rfen die UI nie abstÃ¼rzen lassen (try/catch um alles, Fehler in Statuszeile + Log).

---

## 8. Start

`Start.bat`:
```bat
@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0SunshineSetup.ps1"
```
`SunshineSetup.ps1` prÃ¼ft Admin, lÃ¤dt `lib\common.ps1`, alle `lib\step-*.ps1`,
dann `ui\main.ps1` und startet `Show-SetupWizard -Ctx $Ctx`.

---

## 9. QualitÃ¤t

- PS 5.1-kompatibel (kein `??`, kein `-SkipCertificateCheck`, kein `Get-CimInstance -Parallel`).
- Jede Datei muss `[System.Management.Automation.PSParser]::Tokenize(...)` fehlerfrei parsen.
- Keine hartkodierten GerÃ¤tenamen auÃŸer den Voicemeeter-GerÃ¤ten.
- Alles idempotent: mehrfaches AusfÃ¼hren darf nichts kaputt machen.
