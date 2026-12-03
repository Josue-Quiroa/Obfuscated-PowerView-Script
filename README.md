# Obfuscated-PowerView-V2-Script
Script para ofuscacion de PowerView diseñada para evadir soluciones AV/EDR durante auditorías de seguridad y ejercicios de Red Team en entornos Active Directory.

## Cómo ofuscarlo

```
ofuscación completa (renombrado + literales + loader)
.\Invoke-ObfuscatePowerView.ps1 -Path .\PowerView.ps1

 versión "solo renombrado", sin tocar strings ni empaquetar
.\Invoke-ObfuscatePowerView.ps1 -Path .\PowerView.ps1 -NoEncodeStrings -NoLoader

máxima reducción de firma (rompe compatibilidad con Get-NetUser, Invoke-UserHunter, etc.)
.\Invoke-ObfuscatePowerView.ps1 -Path .\PowerView.ps1 -DropAliases
```

## Como cargarlo 

```
. .\PowerView_obf.ps1         
. .\PowerView_loader.ps1
```

## Solo fue probado con Defender y AMSI 
<img width="556" height="283" alt="image" src="https://github.com/user-attachments/assets/ed0b4f2f-f25d-4bb1-8509-8aee4a3e4348" />


