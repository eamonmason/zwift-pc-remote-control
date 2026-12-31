# Launch Sauce for Zwift (handles trademark symbol in filename)

$sauceDir = "C:\Users\eamon\AppData\Local\Programs\sauce4zwift\"

if (-not (Test-Path $sauceDir)) {
    Write-Host "ERROR: Sauce directory not found at $sauceDir"
    exit 1
}

$sauceExe = Get-ChildItem $sauceDir |
    Where-Object { $_.Name -like 'Sauce*' -and $_.Name -notlike 'Uninstall*' } |
    Select-Object -First 1

if ($sauceExe) {
    Start-Process $sauceExe.FullName
    Write-Host "Launched: $($sauceExe.Name)"
} else {
    Write-Host "ERROR: Sauce executable not found in $sauceDir"
    exit 1
}
