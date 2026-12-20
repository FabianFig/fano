param(
    [string]$Source = 'assets/mascot/fano-mascot-original.png',
    [string]$MascotOutput = 'assets/mascot/fano-mascot.png',
    [string]$IconOutput = 'assets/windows/fano.ico'
)

$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
Add-Type -AssemblyName System.Drawing

$sourcePath = (Resolve-Path -LiteralPath $Source).Path
$mascotPath = [IO.Path]::GetFullPath($MascotOutput)
$iconPath = [IO.Path]::GetFullPath($IconOutput)
New-Item -ItemType Directory -Force -Path (Split-Path $mascotPath), (Split-Path $iconPath) | Out-Null

$code = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;

public static class FanoIconPreparation
{
    private static bool IsCanvasWhite(byte[] pixels, int index)
    {
        int offset = index * 4;
        return pixels[offset] >= 246 && pixels[offset + 1] >= 246 && pixels[offset + 2] >= 246;
    }

    private static void AddBackgroundPixel(byte[] pixels, bool[] background, int[] stack, ref int top, int index)
    {
        if (background[index] || !IsCanvasWhite(pixels, index)) return;
        background[index] = true;
        stack[top++] = index;
    }

    public static string Prepare(string sourcePath, string mascotPath, string iconPath)
    {
        int width, height, minX, minY, maxX, maxY;
        byte[] pixels;
        using (var source = new Bitmap(sourcePath))
        using (var normalized = new Bitmap(source.Width, source.Height, PixelFormat.Format32bppArgb))
        {
            width = source.Width;
            height = source.Height;
            using (var g = Graphics.FromImage(normalized)) g.DrawImage(source, 0, 0, width, height);
            var rect = new Rectangle(0, 0, width, height);
            var data = normalized.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                pixels = new byte[width * height * 4];
                for (int y = 0; y < height; y++)
                    Marshal.Copy(data.Scan0 + y * data.Stride, pixels, y * width * 4, width * 4);
            }
            finally { normalized.UnlockBits(data); }
        }

        int count = width * height;
        var background = new bool[count];
        var stack = new int[count];
        int top = 0;
        for (int x = 0; x < width; x++)
        {
            AddBackgroundPixel(pixels, background, stack, ref top, x);
            AddBackgroundPixel(pixels, background, stack, ref top, (height - 1) * width + x);
        }
        for (int y = 1; y < height - 1; y++)
        {
            AddBackgroundPixel(pixels, background, stack, ref top, y * width);
            AddBackgroundPixel(pixels, background, stack, ref top, y * width + width - 1);
        }
        while (top > 0)
        {
            int index = stack[--top], x = index % width, y = index / width;
            if (x > 0) AddBackgroundPixel(pixels, background, stack, ref top, index - 1);
            if (x + 1 < width) AddBackgroundPixel(pixels, background, stack, ref top, index + 1);
            if (y > 0) AddBackgroundPixel(pixels, background, stack, ref top, index - width);
            if (y + 1 < height) AddBackgroundPixel(pixels, background, stack, ref top, index + width);
        }

        minX = width; minY = height; maxX = -1; maxY = -1;
        for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++)
        {
            if (background[y * width + x]) continue;
            minX = Math.Min(minX, x); minY = Math.Min(minY, y);
            maxX = Math.Max(maxX, x); maxY = Math.Max(maxY, y);
        }
        if (maxX < minX || maxY < minY) throw new InvalidDataException("No mascot artwork was found.");

        const int pad = 12;
        int left = Math.Max(0, minX - pad), topCrop = Math.Max(0, minY - pad);
        int right = Math.Min(width - 1, maxX + pad), bottom = Math.Min(height - 1, maxY + pad);
        int cropWidth = right - left + 1, cropHeight = bottom - topCrop + 1;
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(mascotPath)));
        using (var cropped = new Bitmap(cropWidth, cropHeight, PixelFormat.Format32bppArgb))
        {
            var rect = new Rectangle(0, 0, cropWidth, cropHeight);
            var data = cropped.LockBits(rect, ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
            try
            {
                var row = new byte[cropWidth * 4];
                for (int y = 0; y < cropHeight; y++)
                {
                    int sourceY = topCrop + y;
                    Array.Copy(pixels, sourceY * width * 4 + left * 4, row, 0, row.Length);
                    for (int x = 0; x < cropWidth; x++)
                        if (background[sourceY * width + left + x]) row[x * 4 + 3] = 0;
                    Marshal.Copy(row, 0, data.Scan0 + y * data.Stride, row.Length);
                }
            }
            finally { cropped.UnlockBits(data); }
            cropped.Save(mascotPath, ImageFormat.Png);
        }

        var sizes = new[] { 16, 24, 32, 48, 64, 128, 256 };
        var frames = new byte[sizes.Length][];
        int frameIndex = 0;
        using (var prepared = new Bitmap(mascotPath))
        foreach (int size in sizes)
        using (var frame = new Bitmap(size, size, PixelFormat.Format32bppArgb))
        {
            using (var g = Graphics.FromImage(frame))
            {
                g.Clear(Color.Transparent);
                g.CompositingMode = CompositingMode.SourceOver;
                g.CompositingQuality = CompositingQuality.HighQuality;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                double scale = Math.Min(size * 0.94 / prepared.Width, size * 0.94 / prepared.Height);
                int drawWidth = (int)Math.Round(prepared.Width * scale);
                int drawHeight = (int)Math.Round(prepared.Height * scale);
                g.DrawImage(prepared, (size - drawWidth) / 2, (size - drawHeight) / 2, drawWidth, drawHeight);
            }
            using (var stream = new MemoryStream())
            {
                frame.Save(stream, ImageFormat.Png);
                frames[frameIndex++] = stream.ToArray();
            }
        }

        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(iconPath)));
        using (var stream = new FileStream(iconPath, FileMode.Create, FileAccess.Write, FileShare.None))
        using (var writer = new BinaryWriter(stream))
        {
            writer.Write((ushort)0); writer.Write((ushort)1); writer.Write((ushort)sizes.Length);
            int offset = 6 + 16 * sizes.Length;
            for (int i = 0; i < sizes.Length; i++)
            {
                byte dim = sizes[i] == 256 ? (byte)0 : (byte)sizes[i];
                writer.Write(dim); writer.Write(dim); writer.Write((byte)0); writer.Write((byte)0);
                writer.Write((ushort)1); writer.Write((ushort)32); writer.Write((uint)frames[i].Length); writer.Write((uint)offset);
                offset += frames[i].Length;
            }
            foreach (var frame in frames) writer.Write(frame);
        }
        return String.Format("Source {0}x{1}; art bounds {2},{3}–{4},{5}; prepared PNG {6}x{7}; ICO frames {8}.",
            width, height, minX, minY, maxX, maxY, cropWidth, cropHeight, sizes.Length);
    }
}
'@

$drawingReferences = @([AppDomain]::CurrentDomain.GetAssemblies() |
    Where-Object { $_.FullName -match '^System\.(Drawing\.|Private\.Windows\.)' } |
    ForEach-Object Location)
Add-Type -TypeDefinition $code -ReferencedAssemblies $drawingReferences
Write-Output ([FanoIconPreparation]::Prepare($sourcePath, $mascotPath, $iconPath))
