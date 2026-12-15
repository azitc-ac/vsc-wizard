# Autostart-Pruefung der Anmelde-Aufgabe (-AutoStart): der Assistent darf sich nur oeffnen,
# wenn WIRKLICH etwas zu tun ist. Beim Anmelden ist die Karte oft noch nicht sichtbar
# (Smartcard-Dienst/Zertifikatsspeicher/Anbieter-Abfrage noch nicht bereit) - eine einzelne,
# zu fruehe Suche darf deshalb nicht reichen. Keine GUI, keine Karte, keine Registry-
# Aenderung: Zertifikatssuche, Kerberos-Test und Zurueckstellung werden ersetzt.
#
# Aufruf:  powershell.exe -File .\tests\Test-AutoStart.ps1 [-Repo <Ordner mit modules\>]
param([string]$Repo)
if (-not $Repo) { $Repo = Split-Path -Parent $PSScriptRoot }
Import-Module (Join-Path $Repo 'modules\VscWizard.Core.psm1') -Force -DisableNameChecking
$errors = New-Object System.Collections.Generic.List[string]
function Check($name, $cond) { if (-not $cond) { $errors.Add("[AutoStart] $name") } }

# Zurueckstellung des echten Benutzers ausblenden (Test darf nicht davon abhaengen).
$mod = Get-Module VscWizard.Core
& $mod { function Get-VscSnoozeUntil { return $null } }

$cfg = [pscustomobject]@{ CAConfig = 'ca\test'; Template = 'T' }
$hit = [pscustomobject]@{ Upn = 'me@contoso.com'; Subject = 'CN=me'; NotAfter = (Get-Date).AddDays(200) }
$noTicket = { $false }; $ticket = { $true }

# 1) Konfiguration unvollstaendig -> nichts zu tun, ohne zu suchen.
$global:Calls = 0
$r = Test-VscAutoStartNeeded -Config ([pscustomobject]@{ CAConfig = ''; Template = '' }) -FindCard { $global:Calls++; $null } -TicketTest $ticket -MaxWaitSeconds 0
Check 'unvollstaendige Konfiguration -> Needed=false' (-not $r.Needed)
Check 'unvollstaendige Konfiguration -> keine Suche' ($global:Calls -eq 0)

# 2) Karte sofort da -> nichts zu tun, genau ein Versuch.
$global:Calls = 0
$r = Test-VscAutoStartNeeded -Config $cfg -FindCard { $global:Calls++; $hit } -TicketTest $ticket -MaxWaitSeconds 5 -IntervalSeconds 1
Check 'Karte sofort da -> Needed=false' (-not $r.Needed)
Check 'Karte sofort da -> 1 Versuch' ($r.Attempts -eq 1 -and $global:Calls -eq 1)

# 3) Karte erscheint erst beim 3. Versuch (Anmelde-Verzoegerung) -> KEIN Assistent.
$global:Calls = 0
$r = Test-VscAutoStartNeeded -Config $cfg -FindCard { $global:Calls++; if ($global:Calls -ge 3) { $hit } else { $null } } -TicketTest $ticket -MaxWaitSeconds 6 -IntervalSeconds 1
Check 'Karte erst spaeter sichtbar -> Needed=false' (-not $r.Needed)
Check 'Karte erst spaeter sichtbar -> 3 Versuche' ($r.Attempts -eq 3)

# 4) Karte nie da, Kerberos-Ticket vorhanden -> Assistent noetig, nach Wiederholungen.
$global:Calls = 0
$r = Test-VscAutoStartNeeded -Config $cfg -FindCard { $global:Calls++; $null } -TicketTest $ticket -MaxWaitSeconds 2 -IntervalSeconds 1
Check 'Karte nie da -> Needed=true' ($r.Needed)
Check 'Karte nie da -> mehrfach gesucht' ($r.Attempts -ge 2)
Check 'Karte nie da -> Begruendung nennt Versuche' ("$($r.Reason)" -match 'Versuche')

# 5) Karte nie da, KEIN Ticket -> nichts zu tun (Gelegenheitsnutzer ohne AD-Zugang).
$r = Test-VscAutoStartNeeded -Config $cfg -FindCard { $null } -TicketTest $noTicket -MaxWaitSeconds 0
Check 'kein Ticket -> Needed=false' (-not $r.Needed)

# 6) Wartezeit 0 -> genau ein Versuch (kein Schlafen).
$global:Calls = 0
$r = Test-VscAutoStartNeeded -Config $cfg -FindCard { $global:Calls++; $null } -TicketTest $ticket -MaxWaitSeconds 0
Check 'Wartezeit 0 -> 1 Versuch' ($global:Calls -eq 1 -and $r.Needed)

# 7) GUI-Absicherung (statisch): im Autostart bleibt das Fenster unsichtbar und schliesst
#    sich still, wenn die Startseite 'Own' feststellt.
$gui = Get-Content -Raw -Path (Join-Path $Repo 'VscWizard.ps1')
Check 'GUI: Fenster im Autostart unsichtbar' ($gui -match 'AutoStartMode\)\s*\{\s*\$form\.Opacity\s*=\s*0')
Check 'GUI: stilles Schliessen bei eingerichteter Karte' ($gui -match "State -eq 'Own'[\s\S]{0,400}Close-WizardWindow")
Check 'GUI: Fenster wird sonst wieder sichtbar' ($gui -match '\$form\.Opacity\s*=\s*1')

Remove-Module VscWizard.Core -ErrorAction SilentlyContinue
if ($errors.Count) { $errors | ForEach-Object { Write-Host $_ -ForegroundColor Red }; exit 1 }
Write-Host 'Autostart-Pruefung: Wiederholung, Schweigen bei vorhandener Karte - OK' -ForegroundColor Green
exit 0
