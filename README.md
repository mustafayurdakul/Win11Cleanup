# Win11Cleanup

Windows 11 cleanup tool with an interactive menu. Run it in PowerShell (as Administrator for most steps):

```powershell
irm https://mustafayurdakul.github.io/Win11Cleanup | iex
```

Run steps without the menu:

```powershell
& ([scriptblock]::Create((irm https://mustafayurdakul.github.io/Win11Cleanup))) -Steps UserTemp,DiskCleanup
```

All steps and parameters are described at the top of `Invoke-Win11Cleanup.ps1`.
