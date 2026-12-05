# Veröffentlichen

Checkliste für eine neue Version. Die eigentliche Arbeit macht
`.github/workflows/release.yml`: Bei einem Tag `v*` wird die EXE gebaut, das ZIP
gepackt, die Prüfsumme erzeugt und ein GitHub-Release angelegt.

## Ablauf

```powershell
# 1. Version in build-exe.ps1 und CHANGELOG.md eintragen
# 2. Committen
git add -A
git commit -m "Release 1.3.5"

# 3. Tag setzen und pushen – das startet den Workflow
git tag v1.3.5
git push origin main --tags
```

Nach zwei bis drei Minuten steht das Release mit `SunshineSetup-1.3.5.zip` und
`SHA256SUMS.txt` bereit.

## Vor jedem Release prüfen

- [ ] `CHANGELOG.md` ergänzt
- [ ] Version in `build-exe.ps1` (Standardwert) angepasst
- [ ] Parser läuft ohne Fehler: `Get-ChildItem SunshineSetup -Recurse -Filter *.ps1 | ForEach-Object { $e=$null; [void][System.Management.Automation.PSParser]::Tokenize((Get-Content $_.FullName -Raw),[ref]$e); "$($_.Name): $($e.Count)" }`
- [ ] `de.json` und `en.json` haben dieselbe Anzahl Keys
- [ ] EXE einmal aus einem **leeren Ordner** starten (entpackt sich selbst)
- [ ] Auf einem bereits eingerichteten PC: alles wird als „bereits vorhanden" erkannt

## SmartScreen und Antivirus

Die EXE ist nicht signiert. Windows zeigt beim ersten Start „Unbekannter
Herausgeber", und einige Virenscanner melden per PowerShell gepackte
EXE-Dateien fälschlich als Trojaner. Optionen, in dieser Reihenfolge:

1. **Code-Signing-Zertifikat** (OV oder besser EV). Beseitigt SmartScreen und
   reduziert Fehlmeldungen deutlich. Kostet jährlich Geld.
2. **Fehlmeldung einreichen** bei Microsoft
   (<https://www.microsoft.com/en-us/wdsi/filesubmission>) und beim jeweiligen
   Hersteller. Muss nach grösseren Änderungen wiederholt werden.
3. **Ohne EXE ausliefern**: `SunshineSetup\Start.bat` funktioniert genauso,
   löst deutlich weniger Fehlmeldungen aus, ist aber weniger bequem.

Der Quellcode ist öffentlich — das hilft bei Rückfragen und beim Nachvollziehen,
was das Tool tut.

## Was nicht ins Repository gehört

- Persönliche Konfigurationen, Sicherungen (`backup/`), Protokolle (`*.log`)
- Build-Artefakte (`dist/`, `*.zip`) — die entstehen im Release
- Fremdsoftware: Das Tool lädt Sunshine, Voicemeeter und Tailscale von den
  offiziellen Quellen. Nichts davon bündeln (Lizenzgründe, siehe README).

## Nach dem Release

- Release-Notes prüfen: Der Workflow erzeugt sie aus den Commits. Bei Bedarf
  den Text im GitHub-Release durch die Passagen aus `CHANGELOG.md` ersetzen.
- Download einmal selbst testen und die Prüfsumme vergleichen:

```powershell
Get-FileHash .\SunshineSetup-1.3.5.zip -Algorithm SHA256
Get-Content .\SHA256SUMS.txt
```
