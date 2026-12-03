<#
.SYNOPSIS
    VSC-Wizard Einreichungshelfer - eigenständiges Begleitwerkzeug für die
    RDP-Sitzung auf einem CA-nahen Server (Plan B, Schritt 5).
.DESCRIPTION
    Nimmt eine per Zwischenablage eingefügte Zertifikatsanforderung (CSR, PEM-Text)
    entgegen, reicht sie bei der Zertifizierungsstelle ein und gibt das ausgestellte
    Zertifikat wieder als kopierbaren PEM-Text zurück - damit für die Übergabe
    zwischen der lokalen Sitzung (Entra-joined/Workgroup-Rechner oder separates
    Zielkonto) und der RDP-Sitzung weder Laufwerksfreigabe noch Dateitransfer nötig
    ist, nur RDP-Zwischenablage (Text).

    Bewusst als EIGENSTAENDIGE Einzeldatei ohne Abhängigkeit zu VscWizard.Core.psm1
    gehalten: laesst sich im Notfall als reiner Text per RDP-Zwischenablage in die
    Zielsitzung kopieren, dort in eine neue .ps1-Datei einfügen und direkt starten -
    ganz ohne den Rest des Projekts mit rüberzukopieren.
.NOTES
    Gegenstueck im Hauptwizard: VscWizard.ps1, Plan B Schritt 3 ("CSR erstellen")
    zeigt den CSR-Inhalt ebenfalls als kopierbaren Text an, Schritt 6
    ("Zertifikat abschließen") akzeptiert das Ergebnis dieses Tools per Text-Einfügen
    als Alternative zur Dateiauswahl.
#>

#Requires -Version 5.1

# Siehe VscWizard.Core.psm1 für den Hintergrund: in einer PowerShell-7-gepraegten
# Umgebung kann Windows PowerShell 5.1 beim Autoloading versehentlich die falsche
# Microsoft.PowerShell.Utility-Modulvariante laden. Für dieses Skript nicht
# zwingend relevant (kein Import-PowerShellDataFile), aber schadet nicht.
$nativeUtilityModule = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1'
if (Test-Path $nativeUtilityModule) {
    Import-Module $nativeUtilityModule -Force -ErrorAction SilentlyContinue
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

$script:WorkDir = Join-Path $env:TEMP "VscWizardSubmit-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $script:WorkDir -Force | Out-Null

function Write-Status {
    param([Parameter(Mandatory)][string]$Message)
    $timestamp = Get-Date -Format 'HH:mm:ss'
    $txtLog.AppendText("[$timestamp] $Message`r`n")
}

function Invoke-Tool {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int]$TimeoutSeconds = 0
    )
    $quotedArgs = ($ArgumentList | ForEach-Object { if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ } }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $quotedArgs
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    Write-Status "$FilePath $quotedArgs"

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()

    if ($TimeoutSeconds -gt 0) {
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill() } catch { }
            Write-Status 'Zeitüberschreitung.'
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'Timeout'; Success = $false }
        }
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
    } else {
        $stdout = $proc.StandardOutput.ReadToEnd()
        $stderr = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
    }

    if ($stdout.Trim()) { Write-Status $stdout.Trim() }
    if ($stderr.Trim()) { Write-Status $stderr.Trim() }

    [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $stdout; StdErr = $stderr; Success = ($proc.ExitCode -eq 0) }
}

function Find-ReachableCA {
    # Vereinfachte, eigenständige Variante der Discovery aus VscWizard.Core.psm1
    # (LDAP-Discovery der Enterprise-CAs + RPC-Erreichbarkeitstest). Auf einem
    # CA-nahen, domänen-gebundenen Server (der Zweck dieses Tools) funktioniert
    # serverloses LDAP-Binding von selbst - der -Server-Parameter bleibt nur für
    # Sonderfaelle erhalten, die GUI bietet ihn nicht an (schlägt die
    # Erkennung fehl, wird der CA-Konfigurationsstring manuell eingetragen).
    param([string]$Server, [int]$TimeoutSeconds = 8)

    try {
        $rootPath = if ($Server) { "LDAP://$Server/RootDSE" } else { 'LDAP://RootDSE' }
        $rootDse = New-Object System.DirectoryServices.DirectoryEntry($rootPath)
        $configNC = $rootDse.Properties['configurationNamingContext'].Value
        if (-not $configNC) { return , @() }

        $casDn = "CN=Enrollment Services,CN=Public Key Services,CN=Services,$configNC"
        $casPath = if ($Server) { "LDAP://$Server/$casDn" } else { "LDAP://$casDn" }
        $searcher = New-Object System.DirectoryServices.DirectorySearcher((New-Object System.DirectoryServices.DirectoryEntry($casPath)))
        $searcher.Filter = '(objectClass=pKIEnrollmentService)'
        $searcher.ClientTimeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
        [void]$searcher.PropertiesToLoad.AddRange(@('cn', 'dNSHostName', 'certificateTemplates'))

        # Attribute defensiv lesen: je nach Bind-Ziel können Ergebnisse ohne die
        # erwarteten Attribute auftauchen (z.B. bei versehentlichem Bind gegen eine
        # fremde/öffentliche Domäne) - ungeschuetztes ['cn'][0] wirft dann
        # "Cannot index into a null array".
        $cas = foreach ($r in $searcher.FindAll()) {
            if (-not $r.Properties['cn'] -or $r.Properties['cn'].Count -eq 0) { continue }
            if (-not $r.Properties['dNSHostName'] -or $r.Properties['dNSHostName'].Count -eq 0) { continue }
            $name = $r.Properties['cn'][0]
            $srv = $r.Properties['dNSHostName'][0]
            [pscustomobject]@{ Name = $name; ConfigString = "$srv\$name"; Templates = @($r.Properties['certificateTemplates']) }
        }

        $reachable = foreach ($ca in $cas) {
            $ping = Invoke-Tool -FilePath 'certutil.exe' -ArgumentList @('-ping', '-config', $ca.ConfigString) -TimeoutSeconds $TimeoutSeconds
            if ($ping.Success) { $ca }
        }
        # Als Array-Objekt (Komma-Operator) zurückgeben: PowerShell packt ein
        # einelementiges @(...) beim Funktionsreturn wieder aus, und ein einzelnes
        # PSCustomObject hat in Windows PowerShell 5.1 KEINE synthetische
        # .Count-Eigenschaft (erst ab PowerShell 6.1) - der Aufrufer saehe dann
        # trotz erfolgreichem Fund "Count = null" und würfe das Ergebnis weg.
        return , @($reachable)
    } catch {
        Write-Status "LDAP-Erkennung fehlgeschlagen: $($_.Exception.Message)"
        return , @()
    }
}

#region MAIN FORM

$form = New-Object System.Windows.Forms.Form
# Programm-Icon aus der eigenen EXE (build.ps1 bettet assets\VscWizard.ico ein).
try { $selfExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName; if ($selfExe -notmatch '\\(powershell|pwsh)\.exe$') { $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($selfExe) } } catch { }
$form.Text = 'VSC-Wizard Einreichungshelfer (RDP-Sitzung)'
$form.Size = New-Object System.Drawing.Size(760, 760)
$form.MinimumSize = New-Object System.Drawing.Size(680, 640)
$form.StartPosition = 'CenterScreen'

$layout = New-Object System.Windows.Forms.TableLayoutPanel
$layout.Dock = 'Fill'
$layout.ColumnCount = 1
$layout.RowCount = 10
$layout.Padding = New-Object System.Windows.Forms.Padding(14)
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))    # 0: CSR-Label
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 32))) # 1: CSR-Box
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))    # 2: CA-Panel
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))    # 3: Discover-Button
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))    # 4: Submit-Button
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))    # 5: Retrieve-Button
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))    # 6: Ergebnis-Label
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 28))) # 7: Ergebnis-Box
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))    # 8: Log-Label
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 25))) # 9: Log-Box
$form.Controls.Add($layout)

# Template-Auswahl wie im Hauptwizard - 1:1-Kopie aus VscWizard.Core.psm1 (dieses Tool bleibt
# eigenständig). tests\Test-Config.ps1 prüft, dass beide Fassungen identisch sind.
function Get-CertificateTemplateDetails {
    # Eigenschaften der Zertifikatvorlagen aus dem AD (Configuration-NC) für die
    # Template-Auswahl der PKI-Erkennung: EKUs, Subject-Herkunft, nötige Agent-
    # Signaturen, vorgegebene Provider und ob normale Benutzer registrieren dürfen.
    # Absichtlich ohne Write-WizardLog (läuft im Start-Job der Erkennung).
    param([string]$Server, [int]$TimeoutSeconds = 8)
    $rootPath = if ($Server) { "LDAP://$Server/RootDSE" } else { 'LDAP://RootDSE' }
    $configNC = (New-Object System.DirectoryServices.DirectoryEntry($rootPath)).Properties['configurationNamingContext'].Value
    $tplDn = "CN=Certificate Templates,CN=Public Key Services,CN=Services,$configNC"
    $tplPath = if ($Server) { "LDAP://$Server/$tplDn" } else { "LDAP://$tplDn" }
    $searcher = New-Object System.DirectoryServices.DirectorySearcher((New-Object System.DirectoryServices.DirectoryEntry($tplPath)))
    $searcher.Filter = '(objectClass=pKICertificateTemplate)'
    $searcher.ClientTimeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $searcher.ServerTimeLimit = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $searcher.SecurityMasks = [System.DirectoryServices.SecurityMasks]::Dacl
    [void]$searcher.PropertiesToLoad.AddRange(@('cn', 'displayName', 'msPKI-Certificate-Name-Flag', 'pKIExtendedKeyUsage', 'msPKI-RA-Signature', 'pKIDefaultCSPs', 'nTSecurityDescriptor'))
    $enrollRights = @('0e10c968-78fb-11d2-90d4-00c04f79dc55', 'a05b8cc2-17bc-4802-a710-e7c15ab866a2')   # Enroll, AutoEnroll
    foreach ($r in $searcher.FindAll()) {
        if (-not $r.Properties['cn'] -or $r.Properties['cn'].Count -eq 0) { continue }
        $p = $r.Properties
        # Wer registrieren darf (SIDs mit Enroll/AutoEnroll bzw. Vollzugriff, getrennt nach
        # Zulassen/Verweigern) - für die EA-Template-Wahl (Rechte des angemeldeten Benutzers).
        # "Alle Benutzer": Authentifizierte Benutzer, Jeder oder Domänen-Benutzer (RID 513).
        $usersEnroll = $false
        $enrollSids = @(); $denySids = @()
        try {
            if ($p['ntsecuritydescriptor'].Count -gt 0) {
                $sd = New-Object System.DirectoryServices.ActiveDirectorySecurity
                $sd.SetSecurityDescriptorBinaryForm([byte[]]$p['ntsecuritydescriptor'][0])
                foreach ($ace in $sd.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
                    $rights = "$($ace.ActiveDirectoryRights)"
                    if (-not ($rights -match 'GenericAll' -or ($rights -match 'ExtendedRight' -and ($ace.ObjectType -eq [guid]::Empty -or $enrollRights -contains "$($ace.ObjectType)")))) { continue }
                    $sid = $ace.IdentityReference.Value
                    if ($ace.AccessControlType -ne 'Allow') { $denySids += $sid; continue }
                    $enrollSids += $sid
                    if ($sid -in 'S-1-5-11', 'S-1-1-0' -or $sid -match '-513$') { $usersEnroll = $true }
                }
            }
        } catch { }
        [pscustomobject]@{
            Name            = [string]$p['cn'][0]
            DisplayName     = if ($p['displayname'].Count -gt 0) { [string]$p['displayname'][0] } else { $null }
            NameFlag        = if ($p['mspki-certificate-name-flag'].Count -gt 0) { [int64]$p['mspki-certificate-name-flag'][0] } else { 0 }
            Eku             = @($p['pkiextendedkeyusage'] | ForEach-Object { [string]$_ })
            RaSignatures    = if ($p['mspki-ra-signature'].Count -gt 0) { [int]$p['mspki-ra-signature'][0] } else { 0 }
            Csps            = @($p['pkidefaultcsps'] | ForEach-Object { [string]$_ })
            UsersCanEnroll  = $usersEnroll
            EnrollSids      = @($enrollSids | Select-Object -Unique)
            DenyEnrollSids  = @($denySids | Select-Object -Unique)
        }
    }
}

function Select-SmartCardTemplates {
    # Aus den auf der CA veröffentlichten Templates die für die Smartcard-Anmeldung
    # GEEIGNETEN, bestes zuerst. Geeignet: EKU Smartcard-Anmeldung, Subject aus dem AD
    # (nicht "im Antrag angeben" - das ist das Offline-Template), keine Agent-Signatur
    # nötig (sonst nur per EOBO), UPN des Benutzers im SAN (schließt Computer-/DC-Templates
    # wie "Domain Controller Authentication" aus), kein KDC-Template. Rangfolge: normale
    # Benutzer dürfen registrieren > Smartcard-Provider vorgegeben > es ist der eingestellte
    # Provider (-PreferredProvider) > Name nennt "Smartcard".
    # Reine Funktion (ohne AD) - getestet in tests\Test-Flows.ps1.
    param([string[]]$Published, $Details, [string]$PreferredProvider)
    $byName = @{}; foreach ($d in @($Details)) { if ($d) { $byName[$d.Name] = $d } }
    $list = foreach ($name in @($Published | Where-Object { $_ } | Select-Object -Unique)) {
        $d = $byName[$name]
        if (-not $d) { continue }
        $eku = @($d.Eku)
        if ($eku -notcontains '1.3.6.1.4.1.311.20.2.2') { continue }      # Smartcard-Anmeldung
        if ($eku -contains '1.3.6.1.5.2.3.5') { continue }                 # KDC-Authentifizierung (DC)
        if ($d.NameFlag -band 1) { continue }                              # Subject im Antrag (Offline-Template)
        if ($d.RaSignatures -gt 0) { continue }                            # nur mit Enrollment Agent
        if (-not ($d.NameFlag -band 0x02000000)) { continue }              # UPN im SAN (Benutzer-Template)
        # pKIDefaultCSPs: "1,Microsoft Smart Card Key Storage Provider" (Priorität,Name)
        $cspNames = @(@($d.Csps) | ForEach-Object { ($_ -split ',', 2)[-1].Trim() })
        $scCsp = @($cspNames | Where-Object { $_ -match 'Smart Card' }) | Select-Object -First 1
        $preferred = [bool]($PreferredProvider -and $cspNames -contains $PreferredProvider)
        $score = 8 * [int][bool]$d.UsersCanEnroll + 4 * [int][bool]$scCsp + 2 * [int]$preferred + [int]($name -match 'smart\s*card' -or "$($d.DisplayName)" -match 'smart\s*card')
        [pscustomobject]@{ Name = $name; DisplayName = $d.DisplayName; UsersCanEnroll = [bool]$d.UsersCanEnroll; SmartCardProvider = $scCsp; Score = $score }
    }
    return @($list | Sort-Object @{ Expression = 'Score'; Descending = $true }, Name)
}

function New-FormLabel {
    param([string]$Text, [System.Drawing.FontStyle]$Style = [System.Drawing.FontStyle]::Regular)
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $Text
    $lbl.AutoSize = $true
    $lbl.Font = New-Object System.Drawing.Font('Segoe UI', 9, $Style)
    $lbl.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 2)
    return $lbl
}

$csrHeader = New-Object System.Windows.Forms.FlowLayoutPanel
$csrHeader.AutoSize = $true
$csrHeader.FlowDirection = 'LeftToRight'
$csrHeader.WrapContents = $false
$csrHeader.Controls.Add((New-FormLabel -Text 'CSR aus der lokalen Sitzung einfügen (PEM-Text, aus VscWizard Plan B Schritt 3) - oder Datei laden:' -Style Bold))
$btnLoadCsr = New-Object System.Windows.Forms.Button
$btnLoadCsr.Text = 'CSR laden...'
$btnLoadCsr.Size = New-Object System.Drawing.Size(110, 26)
$btnLoadCsr.Margin = New-Object System.Windows.Forms.Padding(12, 4, 0, 0)
$csrHeader.Controls.Add($btnLoadCsr)
$layout.Controls.Add($csrHeader, 0, 0)

$txtCsr = New-Object System.Windows.Forms.TextBox
$txtCsr.Multiline = $true
$txtCsr.ScrollBars = 'Vertical'
$txtCsr.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtCsr.Dock = 'Fill'
$layout.Controls.Add($txtCsr, 0, 1)

$caPanel = New-Object System.Windows.Forms.TableLayoutPanel
$caPanel.AutoSize = $true
# Links+Rechts verankern, damit das Panel die volle Zellenbreite einnimmt - ein
# reines AutoSize-Panel schrumpft sonst auf die Mindestbreite der Textboxen
# (~100px) und schneidet lange CA-/Template-Namen ab.
$caPanel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$caPanel.ColumnCount = 2
[void]$caPanel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 200)))
[void]$caPanel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$layout.Controls.Add($caPanel, 0, 2)

function Add-CaRow {
    param([string]$LabelText, [System.Windows.Forms.Control]$Control)
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $LabelText
    $lbl.AutoSize = $true
    $lbl.Margin = New-Object System.Windows.Forms.Padding(0, 6, 6, 0)
    $Control.Dock = 'Fill'
    $Control.Margin = New-Object System.Windows.Forms.Padding(0, 3, 0, 3)
    $rowIndex = $caPanel.RowCount
    $caPanel.RowCount = $rowIndex + 1
    [void]$caPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $caPanel.Controls.Add($lbl, 0, $rowIndex)
    $caPanel.Controls.Add($Control, 1, $rowIndex)
}

# Bewusst KEIN Domänen-Feld: dieses Tool läuft auf einem domänen-gebundenen,
# CA-nahen Server, wo serverloses LDAP-Binding von selbst funktioniert. Eine
# Vorbefüllung aus dem UPN wäre zudem irreführend, da der UPN-Suffix (z.B. der
# Entra-Mandant) nichts mit dem AD-DNS-Namen zu tun haben muss.
$txtCA = New-Object System.Windows.Forms.TextBox
Add-CaRow -LabelText 'CA-Konfigurationsstring:' -Control $txtCA

$cboTemplate = New-Object System.Windows.Forms.ComboBox
$cboTemplate.DropDownStyle = 'DropDown'
Add-CaRow -LabelText 'Zertifikatstemplate:' -Control $cboTemplate

$btnDiscover = New-Object System.Windows.Forms.Button
$btnDiscover.Text = 'CA automatisch erkennen'
$btnDiscover.Size = New-Object System.Drawing.Size(220, 30)
$btnDiscover.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 8)
$layout.Controls.Add($btnDiscover, 0, 3)

$btnSubmit = New-Object System.Windows.Forms.Button
$btnSubmit.Text = 'Antrag einreichen'
$btnSubmit.Size = New-Object System.Drawing.Size(220, 34)
$btnSubmit.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 8)
$layout.Controls.Add($btnSubmit, 0, 4)

$btnRetrieve = New-Object System.Windows.Forms.Button
$btnRetrieve.Text = 'Zertifikat abrufen (bei Genehmigung)'
$btnRetrieve.Size = New-Object System.Drawing.Size(260, 30)
$btnRetrieve.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
$btnRetrieve.Visible = $false
$layout.Controls.Add($btnRetrieve, 0, 5)

$resultHeader = New-Object System.Windows.Forms.FlowLayoutPanel
$resultHeader.AutoSize = $true
$resultHeader.FlowDirection = 'LeftToRight'
$resultHeader.WrapContents = $false
$resultHeader.Controls.Add((New-FormLabel -Text 'Ergebnis (PEM-Text) - zurück in die lokale Sitzung:' -Style Bold))
$btnCopyCer = New-Object System.Windows.Forms.Button
$btnCopyCer.Text = 'Kopieren'
$btnCopyCer.Size = New-Object System.Drawing.Size(100, 26)
$btnCopyCer.Margin = New-Object System.Windows.Forms.Padding(12, 4, 0, 0)
$btnCopyCer.Enabled = $false
$resultHeader.Controls.Add($btnCopyCer)
$btnSaveCer = New-Object System.Windows.Forms.Button
$btnSaveCer.Text = 'Speichern unter...'
$btnSaveCer.Size = New-Object System.Drawing.Size(130, 26)
$btnSaveCer.Margin = New-Object System.Windows.Forms.Padding(6, 4, 0, 0)
$btnSaveCer.Enabled = $false
$resultHeader.Controls.Add($btnSaveCer)
$layout.Controls.Add($resultHeader, 0, 6)

$txtResult = New-Object System.Windows.Forms.TextBox
$txtResult.Multiline = $true
$txtResult.ReadOnly = $true
$txtResult.ScrollBars = 'Vertical'
$txtResult.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtResult.Dock = 'Fill'
$layout.Controls.Add($txtResult, 0, 7)

$layout.Controls.Add((New-FormLabel -Text 'Log:'), 0, 8)
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 8)
$txtLog.Dock = 'Fill'
$layout.Controls.Add($txtLog, 0, 9)

# CSR aus Datei laden (Alternative zum Einfügen).
$btnLoadCsr.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = 'CSR/PEM (*.csr;*.req;*.pem;*.txt)|*.csr;*.req;*.pem;*.txt|Alle Dateien (*.*)|*.*'
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $txtCsr.Text = Get-Content -Path $ofd.FileName -Raw -ErrorAction Stop
            Write-Status "CSR aus Datei geladen: $($ofd.FileName)"
        } catch {
            Write-Status "CSR-Datei konnte nicht gelesen werden: $($_.Exception.Message)"
        }
    }
})

# Kopieren/Speichern-Buttons nur bei vorhandenem Ergebnis aktiv.
$txtResult.Add_TextChanged({
    $has = -not [string]::IsNullOrWhiteSpace($txtResult.Text)
    $btnCopyCer.Enabled = $has
    $btnSaveCer.Enabled = $has
})

$btnCopyCer.Add_Click({
    if ($txtResult.Text) {
        Set-Clipboard -Value $txtResult.Text
        Write-Status 'Zertifikat in die Zwischenablage kopiert.'
    }
})

$btnSaveCer.Add_Click({
    if (-not $txtResult.Text) { return }
    $sfd = New-Object System.Windows.Forms.SaveFileDialog
    $sfd.Filter = 'Zertifikat (*.cer;*.pem)|*.cer;*.pem|Alle Dateien (*.*)|*.*'
    $sfd.FileName = 'issued.cer'
    if ($sfd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            Set-Content -Path $sfd.FileName -Value $txtResult.Text -Encoding Ascii -ErrorAction Stop
            Write-Status "Zertifikat gespeichert: $($sfd.FileName)"
        } catch {
            Write-Status "Speichern fehlgeschlagen: $($_.Exception.Message)"
        }
    }
})

#endregion

$script:PendingRequestId = $null

$btnDiscover.Add_Click({
    $btnDiscover.Enabled = $false
    Write-Status 'Suche erreichbare CA...'
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $form.Refresh()

    # @() am Aufrufer als zweite Absicherung gegen das Array-Unwrapping (s. Kommentar
    # in Find-ReachableCA).
    $cas = @(Find-ReachableCA)
    if ($cas.Count -gt 0) {
        $txtCA.Text = $cas[0].ConfigString
        $allTemplates = @($cas | ForEach-Object { $_.Templates } | Where-Object { $_ } | Select-Object -Unique)
        $tplNote = ''
        if ($allTemplates.Count -gt 0) {
            # Nur für die Smartcard-Anmeldung geeignete Templates, das beste vorgewählt
            # (Antrag kommt aus dem VSC-Wizard, dort standardmäßig mit dem Smartcard-KSP).
            $details = $null
            try { $details = @(Get-CertificateTemplateDetails) } catch { }
            $best = if ($details) { @(Select-SmartCardTemplates -Published $allTemplates -Details $details -PreferredProvider 'Microsoft Smart Card Key Storage Provider') } else { @() }
            $cboTemplate.Items.Clear()
            if ($best.Count -gt 0) {
                [void]$cboTemplate.Items.AddRange([object[]]@($best | ForEach-Object { $_.Name }))
                $cboTemplate.Text = $best[0].Name
                $tplNote = " Template '$($best[0].Name)' automatisch gewählt (Smartcard-Anmeldung)."
                if ($best.Count -gt 1) { $tplNote += " Weitere geeignete im Dropdown: $(($best | Select-Object -Skip 1 | ForEach-Object { $_.Name }) -join ', ')." }
                if ($allTemplates.Count -gt $best.Count) { $tplNote += " $($allTemplates.Count - $best.Count) nicht geeignete ausgeblendet." }
            } else {
                [void]$cboTemplate.Items.AddRange([object[]]$allTemplates)
                $cboTemplate.Text = ''
                $tplNote = if ($details) { ' Kein für die Smartcard-Anmeldung geeignetes Template gefunden - bitte im Dropdown wählen.' } else { ' Template-Eigenschaften nicht lesbar - bitte das Smartcard-Template im Dropdown wählen.' }
            }
        }
        Write-Status "$($cas.Count) erreichbare CA(s) gefunden, erste übernommen.$tplNote"
    } else {
        Write-Status 'Keine erreichbare CA gefunden - bitte CA-Konfigurationsstring manuell eintragen.'
    }
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
    $btnDiscover.Enabled = $true
})

function ConvertTo-CleanPemCertificate {
    # Erzeugt aus einer Zertifikatsdatei GARANTIERT ein sauberes, EINFACH umschlossenes
    # PEM (-----BEGIN CERTIFICATE----- ... -----END CERTIFICATE-----).
    #
    # WICHTIG: 'certreq -submit' schreibt certnew.cer bereits als PEM.
    # Ein nachgelagertes 'certutil -encode' base64-kodiert diese bereits-PEM-Datei ALS
    # GANZES und legt ein ZWEITES BEGIN/END drumherum - beim Decoden kommt innen nochmal
    # ein BEGIN/END heraus, und Windows lehnt das CER ab. Deshalb KEIN -encode,
    # sondern das Zertifikat laden und den DER-Inhalt selbst sauber umschliessen.
    param([Parameter(Mandatory)][string]$CerPath)
    try {
        # X509Certificate2 laedt sowohl DER als auch (einfaches) base64-PEM automatisch.
        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $CerPath
        $b64  = [Convert]::ToBase64String($cert.RawData)
        $sb   = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('-----BEGIN CERTIFICATE-----')
        for ($i = 0; $i -lt $b64.Length; $i += 64) {
            $len = [Math]::Min(64, $b64.Length - $i)
            [void]$sb.AppendLine($b64.Substring($i, $len))
        }
        [void]$sb.AppendLine('-----END CERTIFICATE-----')
        return $sb.ToString().TrimEnd() + "`r`n"
    } catch {
        return $null
    }
}

function Complete-Submission {
    param([string]$CerPath)
    try {
        $clean = ConvertTo-CleanPemCertificate -CerPath $CerPath
        if ($clean) {
            $txtResult.Text = $clean
            Write-Status 'Zertifikat aufbereitet (sauberes PEM, einfach umschlossen).'
        } else {
            # Notfall-Fallback: Rohinhalt zeigen. Falls doppelt umschlossen (z.B. eine
            # zusätzlich mit 'certutil -encode' kodierte Datei), den INNEREN BEGIN/END-Block extrahieren.
            $raw = Get-Content -Path $CerPath -Raw
            $certBlocks = [regex]::Matches($raw, '(?s)-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----')
            if ($certBlocks.Count -gt 0) {
                $txtResult.Text = $certBlocks[$certBlocks.Count - 1].Value.Trim() + "`r`n"
                Write-Status 'Zertifikat konnte nicht geladen werden - innerer PEM-Block extrahiert.'
            } else {
                $txtResult.Text = $raw
                Write-Status 'Zertifikat konnte nicht als X.509 geladen werden - Rohinhalt angezeigt. Bitte pruefen.'
            }
        }
        $txtResult.SelectAll()
        $txtResult.Focus()
        Set-Clipboard -Value $txtResult.Text
        Write-Status 'Ergebnis in die Zwischenablage kopiert. Auf der lokalen Sitzung in Plan B Schritt 6 einfügen. (Falls die RDP-Zwischenablage nicht sauber synchronisiert: "Speichern unter..." und die Datei uebertragen.)'
    } catch {
        Write-Status "Fehler beim Aufbereiten des Ergebnisses: $($_.Exception.Message)"
    }
}

function ConvertTo-CleanPemRequest {
    # Saeubert eine eingefuegte CSR zu kanonischem PEM (siehe VscWizard.Core.psm1) -
    # verhindert CRYPT_E_ASN1_BADTAG durch BOM/Whitespace/kaputte Zeilenumbrueche.
    param([Parameter(Mandatory)][string]$Text)
    $t = $Text -replace "$([char]0xFEFF)", ''
    $header = 'NEW CERTIFICATE REQUEST'
    if ($t -match '(?s)-----BEGIN ([A-Z0-9 ]+)-----(.*?)-----END \1-----') {
        $header = $Matches[1].Trim(); $body = $Matches[2]
    } else { $body = $t }
    $b64 = ($body -replace '[^A-Za-z0-9+/=]', '')
    if (-not $b64) { return $null }
    try { [void][Convert]::FromBase64String($b64) } catch { return $null }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("-----BEGIN $header-----`r`n")
    for ($i = 0; $i -lt $b64.Length; $i += 64) {
        $len = [Math]::Min(64, $b64.Length - $i)
        [void]$sb.Append($b64.Substring($i, $len)); [void]$sb.Append("`r`n")
    }
    [void]$sb.Append("-----END $header-----`r`n")
    return $sb.ToString()
}

$btnSubmit.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtCsr.Text)) {
        [System.Windows.Forms.MessageBox]::Show('Bitte zuerst den CSR-Text einfügen.', 'Hinweis', 'OK', 'Warning') | Out-Null
        return
    }
    if ([string]::IsNullOrWhiteSpace($txtCA.Text) -or [string]::IsNullOrWhiteSpace($cboTemplate.Text)) {
        [System.Windows.Forms.MessageBox]::Show('Bitte CA-Konfigurationsstring und Zertifikatstemplate angeben.', 'Hinweis', 'OK', 'Warning') | Out-Null
        return
    }

    $btnSubmit.Enabled = $false
    $btnRetrieve.Visible = $false
    $txtResult.Text = ''

    $csrClean = ConvertTo-CleanPemRequest -Text $txtCsr.Text
    if (-not $csrClean) {
        [System.Windows.Forms.MessageBox]::Show('Der eingefügte Text ist keine gültige Zertifikatsanforderung (kein gültiges Base64-PEM). Bitte die CSR erneut kopieren/laden.', 'Ungültige CSR', 'OK', 'Warning') | Out-Null
        $btnSubmit.Enabled = $true
        return
    }
    $csrPath = Join-Path $script:WorkDir 'request.req'
    Set-Content -Path $csrPath -Value $csrClean -Encoding ASCII -NoNewline
    $cerPath = Join-Path $script:WorkDir 'certnew.cer'
    # Alte Ausgabedateien entfernen - sonst fragt certreq beim erneuten Einreichen
    # interaktiv "overwrite? certnew.cer/.rsp" (kann den erfassten Prozess blockieren).
    Remove-Item -Path $cerPath, (Join-Path $script:WorkDir 'certnew.rsp') -Force -ErrorAction SilentlyContinue

    $submit = Invoke-Tool -FilePath 'certreq.exe' -ArgumentList @('-submit', '-config', $txtCA.Text, '-attrib', "CertificateTemplate:$($cboTemplate.Text)", $csrPath, $cerPath)

    # Beschriftung ist LOKALISIERT (EN "RequestId: 932", DE "Anforderungs-ID: 932") -
    # gleiche Logik wie Get-CertReqRequestId in Core.psm1 (dieses Skript ist bewusst
    # eigenständig, daher hier dupliziert).
    $requestId = $null
    if ($submit.StdOut -match '(?im)^\s*(?:RequestId|Request ID|Anforderungs-ID)\s*:\s*"?(\d+)') { $requestId = $Matches[1] }
    elseif ($submit.StdOut -match '(?m)^[^:\r\n]{1,40}:\s*"?(\d+)"?\s*$') { $requestId = $Matches[1] }

    if ($submit.StdOut -match 'Taken Under Submission|Certificate Pending|ausstehend') {
        $script:PendingRequestId = $requestId
        Write-Status "Antrag wartet auf Genehmigung (RequestId $requestId). Ein CA-Manager muss ihn genehmigen: in certsrv.msc unter 'Ausstehende Anforderungen' ausstellen oder auf der CA 'certutil -resubmit $requestId'. Danach 'Zertifikat abrufen'."
        $btnRetrieve.Visible = $true
    } elseif ($submit.Success -and (Test-Path $cerPath)) {
        Write-Status 'Zertifikat ausgestellt.'
        Complete-Submission -CerPath $cerPath
    } else {
        Write-Status 'Antrag fehlgeschlagen - Details siehe Log oben.'
        [System.Windows.Forms.MessageBox]::Show('Antrag fehlgeschlagen. Details siehe Log.', 'Fehler', 'OK', 'Error') | Out-Null
    }
    $btnSubmit.Enabled = $true
})

$btnRetrieve.Add_Click({
    if (-not $script:PendingRequestId) {
        [System.Windows.Forms.MessageBox]::Show('Die Request-ID des Antrags ist nicht bekannt - bitte den Antrag erneut einreichen.', 'Hinweis', 'OK', 'Warning') | Out-Null
        return
    }
    $cerPath = Join-Path $script:WorkDir 'certnew.cer'
    Remove-Item -Path $cerPath, (Join-Path $script:WorkDir 'certnew.rsp') -Force -ErrorAction SilentlyContinue
    $retrieve = Invoke-Tool -FilePath 'certreq.exe' -ArgumentList @('-retrieve', '-config', $txtCA.Text, $script:PendingRequestId, $cerPath)
    if ($retrieve.Success -and (Test-Path $cerPath)) {
        Write-Status 'Zertifikat abgerufen.'
        $btnRetrieve.Visible = $false
        Complete-Submission -CerPath $cerPath
    } elseif ("$($retrieve.StdOut) $($retrieve.StdErr)" -match 'Taken Under Submission|Certificate Pending|ausstehend') {
        [System.Windows.Forms.MessageBox]::Show("Antrag $($script:PendingRequestId) ist noch nicht genehmigt. Ein CA-Manager muss ihn in certsrv.msc ausstellen oder auf der CA 'certutil -resubmit $($script:PendingRequestId)' ausführen.", 'Hinweis', 'OK', 'Information') | Out-Null
    } elseif ("$($retrieve.StdOut) $($retrieve.StdErr)" -match 'Denied|abgelehnt|verweigert') {
        [System.Windows.Forms.MessageBox]::Show("Antrag $($script:PendingRequestId) wurde von der CA abgelehnt - bitte neu einreichen.", 'Hinweis', 'OK', 'Warning') | Out-Null
    } else {
        [System.Windows.Forms.MessageBox]::Show("Abruf von Antrag $($script:PendingRequestId) fehlgeschlagen - Details siehe Log.", 'Fehler', 'OK', 'Error') | Out-Null
    }
})

$form.Add_FormClosed({
    Remove-Item -Path $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
})

[void]$form.ShowDialog()
