<#
  boot-usb-from-windows.ps1

  Makes a UEFI PC boot ONCE from the xray-gateway installer USB stick,
  starting from Windows. Use it when you cannot reach the firmware setup
  (no monitor, wrong video port, using a screen reader).

  WARNING: the installer then ERASES the internal disk, including Windows.

  The build copies this file and boot-usb-from-windows.cmd onto the stick's
  XGWLOGS drive.

  How to run:
    1. Plug the flashed USB stick into the mini PC.
    2. Open the drive called XGWLOGS in File Explorer and press Enter on
       boot-usb-from-windows.cmd. If asked by User Account Control, choose Yes.
    Or press Windows+R and run (replace E: with the XGWLOGS drive letter):
         powershell -NoProfile -ExecutionPolicy Bypass -NoExit -File E:\boot-usb-from-windows.ps1

  The script only prints plain text and asks simple questions, so it reads
  well with a screen reader. It changes nothing until you confirm.
  Undo before restarting:  bcdedit /deletevalue {fwbootmgr} bootsequence
#>

$ErrorActionPreference = 'Stop'

function Say([string]$Text = '') { Write-Host $Text }

function Stop-WithMessage([string]$Text) {
    Say ''
    Say $Text
    Say ''
    Read-Host 'Press Enter to close' | Out-Null
    exit 1
}

# --- Administrator rights ---------------------------------------------------
$me = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if (-not $PSCommandPath) {
        Say 'Please save this script as a .ps1 file and run it from the file.'
        exit 1
    }
    Say 'This needs administrator rights. A User Account Control prompt opens now. Choose Yes.'
    Start-Process powershell.exe -Verb RunAs -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit',
        '-File', "`"$PSCommandPath`"")
    exit 0
}

Say 'xray-gateway: boot the installer USB stick once.'
Say ''

# --- UEFI or legacy BIOS? ---------------------------------------------------
$current = (& bcdedit /enum '{current}') -join "`n"
if ($LASTEXITCODE -ne 0) {
    Stop-WithMessage "bcdedit failed. Output: $current"
}
if ($current -notmatch 'winload\.efi') {
    Stop-WithMessage ('This PC boots Windows in legacy BIOS mode, not UEFI. ' +
        'Windows cannot choose the next boot device in that mode. ' +
        'You need a screen on the PC (for example a VGA to HDMI converter) ' +
        'or the boot menu key at power on.')
}
Say 'Good: this PC boots in UEFI mode.'

try {
    if (Confirm-SecureBootUEFI) {
        Say 'Secure Boot is on. Debian supports it, so this is normally fine.'
    } else {
        Say 'Secure Boot is off.'
    }
} catch {
    Say 'Could not read the Secure Boot state. Continuing.'
}
Say ''

# --- USB disks Windows can see ----------------------------------------------
$usbNames = @()
try {
    $usbDisks = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' })
} catch {
    $usbDisks = @()
}
if ($usbDisks.Count -eq 0) {
    Say 'Windows sees no USB disk. Is the stick plugged in? Continuing anyway.'
} else {
    foreach ($d in $usbDisks) {
        $gb = [math]::Round($d.Size / 1GB, 1)
        Say "Windows sees USB disk: $($d.FriendlyName), $gb gigabytes."
        $first = ($d.FriendlyName -split '\s+')[0]
        if ($first.Length -ge 3) { $usbNames += $first }
    }
}
Say ''

# --- Firmware boot entries --------------------------------------------------
# bcdedit labels are translated on non-English Windows, so the identifier is
# taken by position (first line after the dashes) and the description by a
# list of known labels, with a fallback that shows the whole entry.
$descLabels = @(
    'description', 'Beschreibung', 'descripcion', 'descrizione',
    'descricao', 'beschrijving', 'opis', 'popis',
    (-join [char[]](0x43E, 0x43F, 0x438, 0x441, 0x430, 0x43D, 0x438, 0x435)),  # Russian
    (-join [char[]](0x43E, 0x43F, 0x438, 0x441))                               # Ukrainian
)

$raw = & bcdedit /enum firmware
if ($LASTEXITCODE -ne 0) {
    Stop-WithMessage ("bcdedit /enum firmware failed. Output: " + ($raw -join ' '))
}

$entries = @()
$block = @()
foreach ($line in @($raw) + '') {
    if ($line.Trim() -ne '') { $block += $line; continue }
    if ($block.Count -ge 3 -and $block[1] -match '^-+$') {
        $id = ($block[2] -split '\s{2,}', 2)[-1].Trim()
        $name = $null
        $other = @()
        $rest = @()
        if ($block.Count -gt 3) { $rest = $block[3..($block.Count - 1)] }
        foreach ($l in $rest) {
            $parts = $l -split '\s{2,}', 2
            if ($parts.Count -lt 2) { continue }
            $key = $parts[0].Trim().Normalize([Text.NormalizationForm]::FormD) -replace '\p{Mn}', ''
            if ($descLabels -contains $key) { $name = $parts[1].Trim() }
            else { $other += $parts[1].Trim() }
        }
        if (-not $name -and $other.Count -gt 0) { $name = '(' + ($other -join '; ') + ')' }
        if (-not $name) { $name = "(no name, identifier $id)" }
        if ($id -ne '{fwbootmgr}') {
            $entries += [pscustomobject]@{ Id = $id; Name = $name; Likely = $false }
        }
    }
    $block = @()
}

if ($entries.Count -eq 0) {
    Stop-WithMessage ('No firmware boot entries were found. ' +
        'Please send the output of: bcdedit /enum firmware')
}

$pattern = '(?i)\bUSB\b|removable|flash|SanDisk|Kingston|Transcend|Verbatim|Lexar|PNY'
foreach ($name in $usbNames) { $pattern += '|' + [regex]::Escape($name) }
foreach ($e in $entries) {
    if ($e.Id -ne '{bootmgr}' -and $e.Name -match $pattern) { $e.Likely = $true }
}

Say "The firmware has $($entries.Count) boot entries:"
for ($i = 0; $i -lt $entries.Count; $i++) {
    $e = $entries[$i]
    $note = ''
    if ($e.Id -eq '{bootmgr}') { $note = ' (this is Windows)' }
    elseif ($e.Likely) { $note = ' (looks like a USB stick)' }
    Say "  $($i + 1): $($e.Name)$note"
}
Say ''

$likely = @($entries | Where-Object { $_.Likely })
$default = 0
if ($likely.Count -eq 1) {
    $default = [array]::IndexOf($entries, $likely[0]) + 1
    Say "Entry $default looks like your USB stick."
} else {
    Say 'I cannot tell for sure which entry is the USB stick.'
    Say 'If none of them looks right, restart Windows once with the stick'
    Say 'plugged in and run this script again.'
}
Say ''

# --- Choose ----------------------------------------------------------------
$choice = $null
while ($null -eq $choice) {
    if ($default -gt 0) {
        $answer = Read-Host "Type the entry number and press Enter. Just Enter picks $default. Type Q to quit"
        if ($answer.Trim() -eq '') { $answer = "$default" }
    } else {
        $answer = Read-Host 'Type the entry number and press Enter. Type Q to quit'
    }
    if ($answer.Trim() -match '^[qQ]$') { Say 'Nothing changed.'; exit 0 }
    $n = 0
    if ([int]::TryParse($answer.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $entries.Count) {
        $choice = $entries[$n - 1]
    } else {
        Say "Please type a number from 1 to $($entries.Count)."
    }
}

if ($choice.Id -eq '{bootmgr}') {
    Stop-WithMessage 'That entry is Windows itself. Nothing changed.'
}

Say ''
Say "You chose: $($choice.Name)."
Say 'After the restart the installer ERASES the internal disk, including Windows and all files on it.'
$confirm = Read-Host 'Type yes and press Enter to continue, anything else to quit'
if ($confirm.Trim() -ne 'yes') { Say 'Nothing changed.'; exit 0 }

# --- Set the one-time boot --------------------------------------------------
$out = & bcdedit /set '{fwbootmgr}' bootsequence $choice.Id
if ($LASTEXITCODE -ne 0) {
    Stop-WithMessage ("Setting the next boot failed. Output: " + ($out -join ' '))
}
Say ''
Say 'Done. The next restart boots the USB stick, one time only.'
Say 'You should hear a beep when the installer starts. The install takes a while,'
Say 'then the PC powers itself off. Remove the stick before turning it back on.'
Say 'To undo instead, run: bcdedit /deletevalue {fwbootmgr} bootsequence'
Say ''

$restart = Read-Host 'Type R and press Enter to restart now, or just Enter to restart later yourself'
if ($restart.Trim() -match '^[rR]$') {
    Say 'Restarting now.'
    Restart-Computer -Force
} else {
    Say 'Not restarting. Restart Windows when you are ready.'
}
