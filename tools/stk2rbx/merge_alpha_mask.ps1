# SPDX-License-Identifier: GPL-3.0-or-later
# Merge an STK colour map and its separate alpha-mask image into one PNG with a real alpha channel.
param(
    [Parameter(Mandatory = $true)][string]$Color,
    [Parameter(Mandatory = $true)][string]$Mask,
    [Parameter(Mandatory = $true)][string]$Out
)
Add-Type -AssemblyName System.Drawing
$c = [System.Drawing.Bitmap]::FromFile($Color)
$m = [System.Drawing.Bitmap]::FromFile($Mask)
$w = $c.Width
$h = $c.Height
$result = New-Object System.Drawing.Bitmap $w, $h, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
for ($y = 0; $y -lt $h; $y++) {
    for ($x = 0; $x -lt $w; $x++) {
        $px = $c.GetPixel($x, $y)
        $mx = [Math]::Min($m.Width - 1, [int]($x * $m.Width / $w))
        $my = [Math]::Min($m.Height - 1, [int]($y * $m.Height / $h))
        $a = $m.GetPixel($mx, $my).R
        $result.SetPixel($x, $y, [System.Drawing.Color]::FromArgb($a, $px.R, $px.G, $px.B))
    }
}
$result.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$c.Dispose(); $m.Dispose(); $result.Dispose()
