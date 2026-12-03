# Native ARM64-VSC-Erstellung (eigener PIN-Dialog statt tpmvscmgr-Konsole)

Auf Windows-ARM64-Geräten erstellt der Wizard virtuelle Smartcards über einen **nativen
ARM64-Helfer** mit eigenem maskiertem PIN-Dialog. Fehlt der Helfer oder schlägt er fehl,
bleibt `tpmvscmgr.exe` (PIN in der Konsole) der Fallback.

## Technischer Hintergrund: COM-Client auf ARM64

Der COM-Weg (`modules/VscWizard.CreateHelper.cs`) erzeugt die VSC über die COM-API und
zeigt einen **eigenen maskierten PIN-Dialog** – auf x64 kompiliert per in-box `csc`
(.NET **Framework**) zu einem `/target:winexe`, eleviert gestartet.

Auf **ARM64** hat .NET Framework **keine native Laufzeit**: das AnyCPU-FW-Exe läuft
emuliert. Beim `QueryInterface` auf `ITpmVirtualSmartCardManager[2]` scheitert es mit
**`0x800700C1` (BAD_EXE_FORMAT)**.

Technische Eckdaten:
- CoClass **`TpmVirtualSmartCardManager`**, CLSID `16A18E86-7F6E-4C20-AD89-4FFC0DB7A96A`
  – ein **LocalServer** (`TpmVscMgrSvr.exe`, out-of-proc).
- Interfaces: `ITpmVirtualSmartCardManager` (IID `112B1DFF-D9DC-41F7-869F-D67FEE7CB591`),
  `ITpmVirtualSmartCardManager2` (IID `FDF8A2B9-02DE-47F4-BC26-AA85AB5E5267`),
  `…StatusCallback` (IID `1A1BB35F-ABB8-451C-A1AE-33D98F1BEF4A`).
- Methode: `CreateVirtualSmartCardWithPinPolicy` (Opnum 5) bzw. `CreateVirtualSmartCard`.

Da der Server **out-of-proc** ist, wird nicht der Server in den Client-Prozess geladen –
wohl aber der **Proxy/Stub** der Schnittstelle (fürs Marshaling), und der ist native
ARM64. In einen emulierten Prozess lässt er sich nicht laden → `QueryInterface`
scheitert. **Der COM-Client-Prozess muss daher NATIV ARM64 sein.** In einem nativen,
elevierten ARM64-Prozess liefern `CreateInstance` und `QueryInterface` auf beide
Manager-Schnittstellen `S_OK`; ohne Elevation `0x800702E4` (ERROR_ELEVATION_REQUIRED).

## Sicherheits-Randbedingung

Die PIN darf **den elevierten Prozess nie verlassen** – nicht über Kommandozeile, Datei
oder Env-Var. Deshalb läuft der **PIN-Dialog INNERHALB des elevierten, nativen
Prozesses**.

## Umsetzung

- `helper/VscCreateHelper.csproj` kompiliert **dieselbe** Quelldatei
  `modules/VscWizard.CreateHelper.cs` (per `<Compile Include>`, keine Kopie) als
  self-contained Einzeldatei für `win-arm64` (~60 MB; WinForms ist nicht trimmbar).
  Beim Endnutzer ist keine .NET-Laufzeit nötig; das .NET SDK wird nur zur Build-Zeit
  gebraucht.
- `build.ps1` ruft `dotnet publish` auf, falls das .NET SDK vorhanden ist →
  `dist\helper-arm64\VscCreateHelper.exe` (wird mitsigniert). Es wird kein
  Binär-Artefakt committet.
- `New-VirtualSmartCard`: auf ARM64 den nativen Helfer nach `C:\Users\Public`
  kopieren und eleviert starten (gleiche Result-Datei wie beim csc-Weg); fehlt er →
  tpmvscmgr.exe. Suche über `Get-NativeCreateHelperPath` (`<App>\helper-arm64` und
  `<Repo>\dist\helper-arm64`).
- **ARM64-Erkennung** (`Get-NativeOsArchitecture`) liest den systemweiten Wert aus
  `HKLM\...\Session Manager\Environment`: `$env:PROCESSOR_ARCHITECTURE` meldet in
  emulierten Prozessen (z.B. der PS2EXE-Exe) `AMD64` und wird sogar an native
  Kindprozesse vererbt; `RuntimeInformation::OSArchitecture` meldet dort `X64`.
- PIN-Dialog-Abbruch (`Cancelled=True` in der Result-Datei) und UAC-Abbruch
  (Fehler 1223) gelten als Benutzerabbruch → **kein** tpmvscmgr-Fallback.
- Die PIN-Policy (Mindestlänge 6) wird über `ITpmVirtualSmartCardManager2` gesetzt,
  wie auf x64.
