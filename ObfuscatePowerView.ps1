#requires -Version 5.1
<#
.SYNOPSIS
    Ofuscador en capas para PowerView.ps1 (u otra libreria PowerShell).
.DESCRIPTION
    Capas:
      1) elimina [OutputType()] y [SuppressMessageAttribute()]
      2) elimina comentarios (tokenizador oficial, con fallback regex)
      3) colapsa lineas vacias y espacios finales
      4) renombra todas las funciones definidas -> nombres aleatorios
         (actualiza llamadas y Set-Alias)
      5) codifica en Base64 los literales 'PowerView.*'
      6) opcional: empaqueta en GZip+Base64 con loader minimo
      7) valida la sintaxis resultante con el parser de PowerShell
.PARAMETER Path
    Ruta del PowerView.ps1 original.
.PARAMETER OutFile
    Salida ofuscada. Por defecto <nombre>_obf.ps1.
.PARAMETER LoaderFile
    Salida del loader. Por defecto <nombre>_loader.ps1.
.PARAMETER Seed
    Semilla: mismos nombres generados en cada ejecucion.
.EXAMPLE
    .\Invoke-ObfuscatePowerView.ps1 -Path .\PowerView.ps1
.EXAMPLE
    .\Invoke-ObfuscatePowerView.ps1 -Path .\PowerView.ps1 -DropAliases -Seed 7
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$Path,

    [string]$OutFile,
    [string]$LoaderFile,

    [switch]$NoRenameFunctions,
    [switch]$NoEncodeStrings,
    [switch]$DropAliases,
    [switch]$NoLoader,

    [int]$Seed = 20261201
)

$ErrorActionPreference = 'Stop'
$script:Rand = [System.Random]::new($Seed)

# ------------------------------------------------------------------ helpers
function New-RandomName {
    param([int]$Length = 7)
    $alpha = 'abcdefghijklmnopqrstuvwxyz'
    $sb = [System.Text.StringBuilder]::new('_')
    for ($i = 0; $i -lt $Length; $i++) {
        [void]$sb.Append($alpha[$script:Rand.Next(0, $alpha.Length)])
    }
    $sb.ToString()
}

function Get-DefinedFunctionNames {
    param([string]$InputText)
    $rx = [regex]'(?im)^[ \t]*function[ \t]+([^\s\(\{\$]+)'
    $rx.Matches($InputText) |
        ForEach-Object { $_.Groups[1].Value } |
        Sort-Object -Unique
}

function Remove-SignatureAttributes {
    param([string]$InputText)
    $lines = $InputText -split "\r?\n"
    $keep = $lines | Where-Object {
        ($_ -notmatch '^\s*\[OutputType\(') -and
        ($_ -notmatch '^\s*\[Diagnostics\.CodeAnalysis\.SuppressMessageAttribute')
    }
    $keep -join "`n"
}

function Remove-Comments {
    param([string]$InputText)

    $tokens = $null
    $errors = $null
    $null = [System.Management.Automation.PSParser]::Tokenize($InputText, [ref]$errors)

    if (($null -eq $tokens) -or ($null -eq $errors) -or ($errors.Count -gt 0)) {
        Write-Warning "Tokenizador con $($errors.Count) error(es); fallback a regex."
        $InputText = [regex]::Replace($InputText, '(?s)<#.*?#>', '')
        $InputText = [regex]::Replace($InputText, '(?m)^[ \t]*#.*$', '')
        return $InputText
    }

    $sb = [System.Text.StringBuilder]::new($InputText)
    $comments = $tokens |
        Where-Object { $_.Type -eq 'Comment' } |
        Sort-Object -Property Start -Descending

    foreach ($c in $comments) {
        [void]$sb.Remove($c.Start, $c.Length)
    }
    $sb.ToString()
}

function Compress-BlankLines {
    param([string]$InputText)
    $lines = $InputText -split "\r?\n"
    $out = New-Object System.Collections.Generic.List[string]
    $prevBlank = $false
    foreach ($line in $lines) {
        $t = $line.TrimEnd()
        if ($t -eq '') {
            if (-not $prevBlank) { $out.Add('') }
            $prevBlank = $true
        }
        else {
            $out.Add($t)
            $prevBlank = $false
        }
    }
    $out -join "`n"
}

function Rename-Functions {
    param([string]$InputText)

    $names = @(Get-DefinedFunctionNames -InputText $InputText)
    Write-Verbose "Funciones definidas: $($names.Count)"

    $map = [ordered]@{}
    foreach ($n in $names) {
        $new = New-RandomName
        while ($InputText -match [regex]::Escape($new)) { $new = New-RandomName }
        $map[$n] = $new
    }

    foreach ($old in @($map.Keys)) {
        $new = $map[$old]
        if ($old -match '^[A-Za-z0-9_\-]+$') {
            # case-sensitive a proposito: PowerView usa un casing consistente
            $InputText = [regex]::Replace($InputText, "\b$([regex]::Escape($old))\b", $new)
        }
        else {
            # nombres con caracteres no-ASCII (p.ej. el token entre corchetes)
            $InputText = $InputText.Replace($old, $new)
        }
    }
    $InputText
}

function Remove-AliasBlock {
    param([string]$InputText)
    $lines = $InputText -split "\r?\n"
    $keep = $lines | Where-Object { $_ -notmatch '^\s*Set-Alias\s' }
    $keep -join "`n"
}

function Protect-Literals {
    param([string]$InputText, [string]$DecoderName)

    $rx = [regex]"'(PowerView\.[A-Za-z0-9_\.]+)'"
    $hits = $rx.Matches($InputText)
    if ($hits.Count -eq 0) { return $InputText }

    $sb = [System.Text.StringBuilder]::new($InputText)
    $cache = @{}

    for ($i = $hits.Count - 1; $i -ge 0; $i--) {
        $m = $hits[$i]
        $lit = $m.Groups[1].Value
        if (-not $cache.ContainsKey($lit)) {
            $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($lit))
            $cache[$lit] = "($DecoderName '$b64')"
        }
        [void]$sb.Remove($m.Index, $m.Length)
        [void]$sb.Insert($m.Index, $cache[$lit])
    }
    $sb.ToString()
}

# --------------------------------------------------------------------- main
$SourcePath = (Resolve-Path -LiteralPath $Path).Path
$BaseName   = [System.IO.Path]::GetFileNameWithoutExtension($SourcePath)
$BaseDir    = [System.IO.Path]::GetDirectoryName($SourcePath)

if (-not $OutFile)    { $OutFile    = Join-Path $BaseDir ($BaseName + '_obf.ps1') }
if (-not $LoaderFile) { $LoaderFile = Join-Path $BaseDir ($BaseName + '_loader.ps1') }

$Original = Get-Content -LiteralPath $SourcePath -Raw -Encoding UTF8
$Text     = $Original
$renamed  = 0

$Text = [regex]::Replace($Text, '(?m)^[ \t]*#requires[^\r\n]*\r?\n', '')
$Text = Remove-SignatureAttributes -InputText $Text
$Text = Remove-Comments -InputText $Text
$Text = Compress-BlankLines -InputText $Text

if (-not $NoRenameFunctions) {
    $renamed = @(Get-DefinedFunctionNames -InputText $Text).Count
    $Text = Rename-Functions -InputText $Text
}

if ($DropAliases) { $Text = Remove-AliasBlock -InputText $Text }

$DecoderName = New-RandomName
$Header = '#requires -version 2'
if (-not $NoEncodeStrings) {
    $Text = Protect-Literals -InputText $Text -DecoderName $DecoderName
    $Header += "`nfunction $DecoderName { param([string]`$s) " +
               "[System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(`$s)) }"
}
$Text = $Header + "`n" + $Text

# ------------------------------------------------------------- verificacion
$tokens = $null
$errs   = $null
$null = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errs)

if ($errs -and $errs.Count -gt 0) {
    $errs | Select-Object -First 10 | ForEach-Object {
        Write-Warning ("Parse error linea {0}: {1}" -f $_.Extent.StartLineNumber, $_.Message)
    }
    Write-Warning "Revisa la salida antes de usarla en produccion."
}
else {
    Write-Host "[+] Sintaxis OK: $($tokens.Count) tokens." -ForegroundColor Green
}

[System.IO.File]::WriteAllText($OutFile, $Text, [System.Text.UTF8Encoding]::new($false))

# ------------------------------------------------------------------- loader
if (-not $NoLoader) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $ms = New-Object System.IO.MemoryStream
    $gz = New-Object System.IO.Compression.GZipStream(
        $ms, [System.IO.Compression.CompressionMode]::Compress)
    $gz.Write($bytes, 0, $bytes.Length)
    $gz.Dispose()
    $b64 = [Convert]::ToBase64String($ms.ToArray())
    $ms.Dispose()

    $loader = @"
#requires -version 2
`$p = '$b64'
`$b = [Convert]::FromBase64String(`$p)
`$m = New-Object System.IO.MemoryStream(,`$b)
`$g = New-Object System.IO.Compression.GZipStream(`$m, [System.IO.Compression.CompressionMode]::Decompress)
`$r = New-Object System.IO.StreamReader(`$g, [System.Text.Encoding]::UTF8)
`$t = `$r.ReadToEnd(); `$r.Dispose(); `$g.Dispose(); `$m.Dispose()
. ([ScriptBlock]::Create(`$t))
"@
    [System.IO.File]::WriteAllText($LoaderFile, $loader, [System.Text.UTF8Encoding]::new($false))
}

$inKb  = [math]::Round($Original.Length / 1KB, 1)
$outKb = [math]::Round($Text.Length / 1KB, 1)
Write-Host ("[+] Funciones renombradas : {0}" -f $renamed)
Write-Host ("[+] Tamano original        : {0} KB" -f $inKb)
Write-Host ("[+] Tamano ofuscado        : {0} KB" -f $outKb)
Write-Host ("[+] Archivo                : {0}" -f $OutFile)
if (-not $NoLoader) { Write-Host ("[+] Loader GZip+Base64     : {0}" -f $LoaderFile) }
