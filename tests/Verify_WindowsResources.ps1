param(
    [Parameter(Mandatory = $true)][string]$Executable,
    [Parameter(Mandatory = $true)][ValidateSet('ordinary', 'graphics')][string]$Variant
)

$ErrorActionPreference = 'Stop'
$exePath = (Resolve-Path -LiteralPath $Executable).Path
$expectedFile = if ($Variant -eq 'ordinary') { 'fano.exe' } else { 'fano-gfx.exe' }
if ([IO.Path]::GetFileName($exePath) -ne $expectedFile) { throw "Expected $expectedFile; got $exePath" }
$version = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\VERSION') -Raw).Trim()

$native = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public static class FanoPeResources
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryExW(string file, IntPtr fileHandle, uint flags);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool FreeLibrary(IntPtr module);
    [DllImport("kernel32.dll", EntryPoint = "FindResourceW", SetLastError = true)]
    private static extern IntPtr FindResource(IntPtr module, IntPtr name, IntPtr type);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint SizeofResource(IntPtr module, IntPtr info);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr LoadResource(IntPtr module, IntPtr info);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr LockResource(IntPtr resource);
    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr LoadImageW(IntPtr module, IntPtr name, uint type, int width, int height, uint flags);

    private static byte[] ReadResource(IntPtr module, int id, int type)
    {
        IntPtr info = FindResource(module, new IntPtr(id), new IntPtr(type));
        if (info == IntPtr.Zero) throw new InvalidDataException("Missing PE resource type " + type + " id " + id);
        uint size = SizeofResource(module, info);
        IntPtr loaded = LoadResource(module, info);
        IntPtr data = loaded == IntPtr.Zero ? IntPtr.Zero : LockResource(loaded);
        if (size == 0 || data == IntPtr.Zero) throw new InvalidDataException("Empty PE resource type " + type + " id " + id);
        var bytes = new byte[size];
        Marshal.Copy(data, bytes, 0, bytes.Length);
        return bytes;
    }

    public static string Verify(string path, string version, string expectedFile, bool graphics)
    {
        const uint LOAD_LIBRARY_AS_IMAGE_RESOURCE = 0x00000020;
        IntPtr module = LoadLibraryExW(path, IntPtr.Zero, LOAD_LIBRARY_AS_IMAGE_RESOURCE);
        if (module == IntPtr.Zero) throw new InvalidDataException("Could not read executable resource table; Win32=" + Marshal.GetLastWin32Error());
        try
        {
            byte[] group = ReadResource(module, 101, 14); // RT_GROUP_ICON
            if (group.Length < 6 || BitConverter.ToUInt16(group, 0) != 0 || BitConverter.ToUInt16(group, 2) != 1)
                throw new InvalidDataException("Invalid group-icon header.");
            int count = BitConverter.ToUInt16(group, 4);
            if (count != 7 || group.Length != 6 + count * 14) throw new InvalidDataException("Expected seven complete icon representations.");
            int[] expectedSizes = { 16, 24, 32, 48, 64, 128, 256 };
            for (int i = 0; i < count; i++)
            {
                int entry = 6 + i * 14;
                int width = group[entry] == 0 ? 256 : group[entry];
                int height = group[entry + 1] == 0 ? 256 : group[entry + 1];
                ushort resourceId = BitConverter.ToUInt16(group, entry + 12);
                if (width != expectedSizes[i] || height != expectedSizes[i]) throw new InvalidDataException("Unexpected icon dimensions at entry " + i);
                byte[] image = ReadResource(module, resourceId, 3); // RT_ICON
                if (image.Length < 26 || image[0] != 0x89 || image[1] != 0x50 || image[2] != 0x4e || image[3] != 0x47)
                    throw new InvalidDataException("Icon entry is not a PNG frame: " + width);
                uint pngWidth = ((uint)image[16] << 24) | ((uint)image[17] << 16) | ((uint)image[18] << 8) | image[19];
                uint pngHeight = ((uint)image[20] << 24) | ((uint)image[21] << 16) | ((uint)image[22] << 8) | image[23];
                if (pngWidth != width || pngHeight != height || image[25] != 6)
                    throw new InvalidDataException("Icon frame dimensions or RGBA alpha data do not match the group entry: " + width);
            }
            const uint IMAGE_ICON = 1, LR_SHARED = 0x00008000;
            if (LoadImageW(module, new IntPtr(101), IMAGE_ICON, 32, 32, LR_SHARED) == IntPtr.Zero ||
                LoadImageW(module, new IntPtr(101), IMAGE_ICON, 16, 16, LR_SHARED) == IntPtr.Zero)
                throw new InvalidDataException("Windows LoadImageW could not load the large and small embedded icons; Win32=" + Marshal.GetLastWin32Error());
            byte[] versionResource = ReadResource(module, 1, 16); // RT_VERSION
            string strings = Encoding.Unicode.GetString(versionResource);
            string description = graphics ? "Fano experimental graphics" : "Fano";
            if (!strings.Contains("Fano") || !strings.Contains(version) || !strings.Contains(expectedFile) || !strings.Contains(description) || !strings.Contains("Fabian Figueroa"))
                throw new InvalidDataException("Version resource is missing the expected product, file, variant, version, or copyright text.");
            return "PASS: RT_GROUP_ICON 7 sizes, seven PNG RT_ICON payloads, and " + description + " version metadata.";
        }
        finally { FreeLibrary(module); }
    }
}
'@

$refs = @([AppDomain]::CurrentDomain.GetAssemblies() |
    Where-Object { $_.FullName -match '^System\.Runtime\.InteropServices,' } |
    ForEach-Object Location)
Add-Type -TypeDefinition $native -ReferencedAssemblies $refs
$description = [FanoPeResources]::Verify($exePath, $version, $expectedFile, $Variant -eq 'graphics')
$metadata = [Diagnostics.FileVersionInfo]::GetVersionInfo($exePath)
$expectedDescription = if ($Variant -eq 'graphics') { 'Fano experimental graphics' } else { 'Fano' }
if ($metadata.ProductName -ne 'Fano' -or $metadata.OriginalFilename -ne $expectedFile -or
    $metadata.FileDescription -ne $expectedDescription -or $metadata.FileVersion -ne $metadata.ProductVersion -or
    -not $metadata.ProductVersion.StartsWith("$version+") -or $metadata.ProductVersion.Contains('\0') -or
    -not $metadata.IsPreRelease) { throw 'Windows metadata API disagrees with exact release identity/variant/prerelease state' }
Write-Output "$expectedFile $description"
