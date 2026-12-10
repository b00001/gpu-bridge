# Runs on the friend's machine: OWLv2 candidates (set_cands.py) for prompts\NAME\prompts.txt on each picture set,
# float32 and/or float16, into out\NAME\<set>[_16].json for bridge.py to copy back.
param([Parameter(Mandatory = $true)][string]$Name, [string]$Sets = 'train,rot,var', [string]$Modes = 'fp32,fp16')
$ErrorActionPreference = 'Stop'
$Root = Join-Path $HOME 'siitec'
$Py = Join-Path $Root 'python\python.exe'
$env:SIITEC_ORG = Join-Path $Root 'org'
$env:PYTHONIOENCODING = 'utf-8'
$out = Join-Path $Root "out\$Name"
New-Item -ItemType Directory -Force $out | Out-Null
foreach ($s in $Sets.Split(',')) {
    foreach ($m in $Modes.Split(',')) {
        $suf = if ($m -eq 'fp16') { '_16' } else { '' }
        $a = @((Join-Path $Root 'tools\set_cands.py'), (Join-Path $Root "sets\siitec_round1_$s"), (Join-Path $Root "prompts\$Name"), (Join-Path $out "$s$suf.json"))
        if ($m -eq 'fp16') { $a += '--fp16' }
        $t = Get-Date
        & $Py @a
        if ($LASTEXITCODE -ne 0) { throw "set_cands failed on $s $m" }
        '{0} {1}: {2:n0} s' -f $s, $m, ((Get-Date) - $t).TotalSeconds
    }
}
