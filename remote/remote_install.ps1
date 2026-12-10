# Runs on the friend's machine as the 'siitec' user (no admin): a private Python with the same package versions as
# the team's GPU venv, the OWLv2 weights, and the picture sets that bridge.py uploaded as sets.zip.
param([string]$TorchIndex = 'https://download.pytorch.org/whl/cu126')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Root = Join-Path $HOME 'siitec'
$PyDir = Join-Path $Root 'python'
$Py = Join-Path $PyDir 'python.exe'

if (-not (Test-Path $Py)) {
    Write-Host 'downloading Python 3.13.7 (nuget package, no installer needed)'
    $zip = Join-Path $Root 'python.zip'
    Invoke-WebRequest 'https://www.nuget.org/api/v2/package/python/3.13.7' -OutFile $zip -UseBasicParsing
    $tmp = Join-Path $Root 'python_pkg'
    Expand-Archive $zip -DestinationPath $tmp -Force
    Move-Item (Join-Path $tmp 'tools') $PyDir
    Remove-Item $zip, $tmp -Recurse -Force
    & $Py -m ensurepip --upgrade
    if ($LASTEXITCODE -ne 0) { throw 'ensurepip failed' }
}

& $Py -m pip install --disable-pip-version-check -q torch==2.14.1 torchvision==0.29.1 --index-url $TorchIndex
if ($LASTEXITCODE -ne 0) { throw 'torch install failed' }
& $Py -m pip install --disable-pip-version-check -q transformers==5.24.1 tokenizers==0.23.3 safetensors==0.8.0 `
    huggingface_hub==2.5.0 numpy==2.5.4 opencv-python-headless==5.1.0.95 pillow==13.0.0 ipywidgets ipython
if ($LASTEXITCODE -ne 0) { throw 'package install failed' }

$sets = Join-Path $Root 'sets.zip'
if (Test-Path $sets) {
    Expand-Archive $sets -DestinationPath (Join-Path $Root 'sets') -Force
    Remove-Item $sets -Force
}

& $Py -c "from transformers import Owlv2ForObjectDetection, Owlv2Processor as P; m = 'google/owlv2-base-patch16-ensemble'; P.from_pretrained(m); Owlv2ForObjectDetection.from_pretrained(m); print('OWLv2 weights ready')"
& $Py -c "import torch; ok = torch.cuda.is_available(); print('torch', torch.__version__, 'cuda', ok, torch.cuda.get_device_name(0) if ok else '')"
Get-ChildItem (Join-Path $Root 'sets') -Directory | ForEach-Object { '{0}: {1} pictures' -f $_.Name, (Get-ChildItem (Join-Path $_.FullName 'images')).Count }
