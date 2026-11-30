using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace PcCleaner6Volumes
{
    public sealed class Volume
    {
        public string Root { get; set; }
        public string Letter { get; set; }
        public string Label { get; set; }
        public string FileSystem { get; set; }
        public ulong TotalBytes { get; set; }
        public ulong FreeBytes { get; set; }
        public bool CanClean { get; set; }
        public string DriveType { get; set; }
        public string VolumeId { get; set; }
    }

    public static class VolumeApi
    {
        const uint Removable = 2, Fixed = 3;
        const uint SemFailCriticalErrors = 1, FileReadOnlyVolume = 0x00080000;
        const int ErrorInsufficientBuffer = 122;

        [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
        static extern uint GetLogicalDrives();

        [DllImport("kernel32.dll", ExactSpelling = true)]
        static extern uint GetThreadErrorMode();

        [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
        static extern bool SetThreadErrorMode(uint newMode, out uint oldMode);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        static extern uint QueryDosDeviceW(string device, [Out] char[] target, uint length);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        static extern uint GetDriveTypeW(string root);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        static extern bool GetVolumeNameForVolumeMountPointW(string root, StringBuilder name, uint length);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        static extern bool GetVolumeInformationW(string root, StringBuilder label, uint labelLength,
            out uint serial, out uint maxComponent, out uint flags, StringBuilder format, uint formatLength);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        static extern bool GetDiskFreeSpaceExW(string root, out ulong available, out ulong total, out ulong totalFree);

        static string DosTarget(string device)
        {
            for (int length = 1024; length <= 32768; length *= 2)
            {
                char[] buffer = new char[length];
                uint written = QueryDosDeviceW(device, buffer, (uint)buffer.Length);
                if (written != 0)
                {
                    int end = Array.IndexOf(buffer, '\0', 0, checked((int)written));
                    return end > 0 ? new string(buffer, 0, end) : null;
                }
                if (Marshal.GetLastWin32Error() != ErrorInsufficientBuffer) break;
            }
            return null;
        }

        static string VerifyVolumeId(string root, string target)
        {
            var buffer = new StringBuilder(51);
            if (!GetVolumeNameForVolumeMountPointW(root, buffer, (uint)buffer.Capacity)) return null;
            string volumeId = buffer.ToString();
            const string prefix = @"\\?\Volume";
            Guid id;
            if (!volumeId.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) ||
                !volumeId.EndsWith(@"\", StringComparison.Ordinal) ||
                !Guid.TryParseExact(volumeId.Substring(prefix.Length, volumeId.Length - prefix.Length - 1), "B", out id) ||
                id == Guid.Empty)
                return null;
            if (!String.Equals(DosTarget(volumeId.Substring(4, volumeId.Length - 5)), target, StringComparison.OrdinalIgnoreCase))
                return null;
            return prefix + id.ToString("B") + @"\";
        }

        static bool IsDirectTarget(string target)
        {
            // SUBST resolves to \??\X:\..., whereas a mounted local device has a direct NT target.
            return target != null && target.StartsWith(@"\Device\", StringComparison.OrdinalIgnoreCase) &&
                target.IndexOf('\\', @"\Device\".Length) < 0;
        }

        public static string GetVolumeId(string root)
        {
            if (root == null || root.Length != 3 || root[1] != ':' || root[2] != '\\') return null;
            char letter = Char.ToUpperInvariant(root[0]);
            if (letter < 'A' || letter > 'Z') return null;
            string dos = letter + ":";
            string target = DosTarget(dos);
            if (!IsDirectTarget(target)) return null;

            uint previousMode;
            if (!SetThreadErrorMode(GetThreadErrorMode() | SemFailCriticalErrors, out previousMode)) return null;
            try
            {
                uint kind = GetDriveTypeW(root);
                if (kind != Fixed && kind != Removable) return null;
                string id = VerifyVolumeId(root, target);
                return String.Equals(DosTarget(dos), target, StringComparison.OrdinalIgnoreCase) ? id : null;
            }
            finally
            {
                uint ignored;
                SetThreadErrorMode(previousMode, out ignored);
            }
        }

        static Volume Read(string letter)
        {
            string dos = letter + ":";
            string root = dos + @"\";
            string target = DosTarget(dos);
            if (!IsDirectTarget(target)) return null;
            uint driveType = GetDriveTypeW(root);
            if (driveType != Fixed && driveType != Removable) return null;

            string volumeId = VerifyVolumeId(root, target);
            string queryRoot = volumeId ?? root;
            var label = new StringBuilder(261);
            var format = new StringBuilder(261);
            uint serial, maxComponent, flags;
            ulong available, total, totalFree;
            if (!GetVolumeInformationW(queryRoot, label, (uint)label.Capacity,
                    out serial, out maxComponent, out flags, format, (uint)format.Capacity) ||
                format.Length == 0 || !GetDiskFreeSpaceExW(queryRoot, out available, out total, out totalFree) ||
                total == 0 || !String.Equals(DosTarget(dos), target, StringComparison.OrdinalIgnoreCase))
                return null;

            string fileSystem = format.ToString();
            return new Volume {
                Root = root,
                Letter = letter,
                Label = label.ToString(),
                FileSystem = fileSystem,
                TotalBytes = total,
                FreeBytes = available,
                CanClean = driveType == Fixed && volumeId != null && (flags & FileReadOnlyVolume) == 0 &&
                    String.Equals(fileSystem, "NTFS", StringComparison.OrdinalIgnoreCase),
                DriveType = driveType == Fixed ? "Fixed" : "Removable",
                VolumeId = volumeId
            };
        }

        public static Volume[] List()
        {
            uint drives = GetLogicalDrives();
            if (drives == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
            uint previousMode;
            if (!SetThreadErrorMode(GetThreadErrorMode() | SemFailCriticalErrors, out previousMode))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            var result = new List<Volume>();
            try
            {
                for (int i = 0; i < 26; i++)
                {
                    if ((drives & (1u << i)) == 0) continue;
                    Volume volume = Read(((char)('A' + i)).ToString());
                    if (volume != null) result.Add(volume);
                }
                return result.ToArray();
            }
            finally
            {
                uint ignored;
                SetThreadErrorMode(previousMode, out ignored);
            }
        }
    }
}
