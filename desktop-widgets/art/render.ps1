# Renders rack.html with Edge at double size and cuts it into the Rack widget's pictures.
#   pwsh .\desktop-widgets\art\render.ps1
$ErrorActionPreference = 'Stop'
$edge = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
$out  = Join-Path $PSScriptRoot '..\Homelab\@Resources\Rack'
$work = Join-Path ([IO.Path]::GetTempPath()) "rack-$PID"
New-Item -ItemType Directory -Force $out, $work | Out-Null
try {
    $page = ([uri](Join-Path $PSScriptRoot 'rack.html')).AbsoluteUri
    $edgeArgs = '--headless', '--disable-gpu', '--no-first-run', "--user-data-dir=$work\profile", '--hide-scrollbars',
        '--force-device-scale-factor=2', '--default-background-color=00000000', '--window-size=920,400', "--screenshot=$work\all.png", $page
    Start-Process $edge -ArgumentList ($edgeArgs | ForEach-Object { "`"$_`"" }) -Wait
    Add-Type -AssemblyName System.Drawing
    $all = [Drawing.Bitmap]::new("$work\all.png")
    $cut = { param($name, $x, $y, $w, $h)
        $part = $all.Clone([Drawing.Rectangle]::new($x * 2, $y * 2, $w * 2, $h * 2), $all.PixelFormat)
        $part.Save((Join-Path $out "$name.png"), [Drawing.Imaging.ImageFormat]::Png); $part.Dispose() }
    & $cut chassis 0 0 920 208
    0..11 | ForEach-Object { & $cut "ring$_" ($_ * 72) 216 72 72 }
    & $cut disk-green 0 288 72 72
    & $cut disk-amber 72 288 72 72
    $all.Dispose()
    Get-ChildItem $out | Measure-Object Length -Sum | ForEach-Object { '{0} pictures, {1:N0} KB' -f $_.Count, ($_.Sum / 1KB) }
}
finally { Remove-Item $work -Recurse -Force -Confirm:$false -ErrorAction Ignore }
