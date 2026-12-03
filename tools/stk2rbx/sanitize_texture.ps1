# SPDX-License-Identifier: GPL-3.0-or-later
# Paint over an offending region (off-site handle, e-mail address) of an upstream texture and save a PNG.
# Roblox ToS gate (AGENTS.md): the raw upstream file is never uploaded; the sanitized copy gets a new name.
param(
    [Parameter(Mandatory = $true)][string]$Src,
    [Parameter(Mandatory = $true)][string]$Out,
    [Parameter(Mandatory = $true)][int]$X,
    [Parameter(Mandatory = $true)][int]$Y,
    [Parameter(Mandatory = $true)][int]$W,
    [Parameter(Mandatory = $true)][int]$H,
    # "fill:R,G,B" paints an opaque colour; "clear" makes the region fully transparent.
    [Parameter(Mandatory = $true)][string]$Mode
)
Add-Type -AssemblyName System.Drawing
$img = [System.Drawing.Bitmap]::FromFile($Src)
$bmp = New-Object System.Drawing.Bitmap $img.Width, $img.Height, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
$g.DrawImage($img, 0, 0, $img.Width, $img.Height)
$rect = New-Object System.Drawing.Rectangle $X, $Y, $W, $H
if ($Mode -eq "clear") {
    $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(0, 0, 0, 0))
} else {
    $c = $Mode.Substring(5).Split(",")
    $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, [int]$c[0], [int]$c[1], [int]$c[2]))
}
$g.FillRectangle($brush, $rect)
$g.Dispose()
$img.Dispose()
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
