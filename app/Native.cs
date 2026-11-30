using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace PcCleaner5
{
    public static class Native
    {
        [ThreadStatic]
        private static byte[] duplicateReadBuffer;
        const uint ReadAttributes = 0x80, Delete = 0x10000;
        const uint ShareRead = 1, ShareWrite = 2, ShareDelete = 4;
        const uint OpenExisting = 3, BackupSemantics = 0x02000000, OpenReparse = 0x00200000;
        const uint Directory = 0x10, Reparse = 0x400;
        const uint BlockedDirectory = Reparse | 0x1000 | 0x40000 | 0x400000;
        // Read-only, system, temporary, offline, encrypted, and recall-on-access files.
        const uint BlockedFile = 0x0001 | 0x0004 | 0x0100 | Reparse | 0x1000 | 0x4000 | 0x40000 | 0x400000;

        [StructLayout(LayoutKind.Sequential)]
        struct Info
        {
            public uint Attributes, CreatedLow, CreatedHigh, AccessLow, AccessHigh, WriteLow, WriteHigh;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security,
            uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder path, uint count, uint flags);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, IntPtr data, uint bytes);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern uint GetDriveTypeW(string path);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumeInformationW(string root, IntPtr volumeName, uint volumeNameSize,
            out uint serial, out uint maxComponent, out uint flags, StringBuilder systemName, uint systemNameSize);

        [StructLayout(LayoutKind.Sequential)]
        struct SecurityAttributes
        {
            public int Length;
            public IntPtr Descriptor;
            public int Inherit;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool CreateDirectoryW(string path, ref SecurityAttributes security);

        static Win32Exception LastError() { return new Win32Exception(Marshal.GetLastWin32Error()); }
        static long Join(uint high, uint low) { return unchecked((long)(((ulong)high << 32) | low)); }

        public static string LocalPath(string path)
        {
            if (String.IsNullOrWhiteSpace(path) || path.Length < 3 || !Char.IsLetter(path[0]) ||
                path[1] != ':' || path[2] != '\\' || path.IndexOf(':', 2) >= 0 ||
                path.IndexOfAny(new[] { '/', '*', '?', '"' }) >= 0)
                throw new IOException("Expected an absolute local Windows path.");
            string result = Path.GetFullPath(path);
            if (result.Length > 3) result = result.TrimEnd('\\');
            if (!String.Equals(path.TrimEnd('\\'), result.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase))
                throw new IOException("Non-canonical path.");
            return result;
        }

        public static bool FixedNtfs(string path)
        {
            string root = Path.GetPathRoot(LocalPath(path));
            if (GetDriveTypeW(root) != 3) return false;
            uint serial, component, flags;
            var format = new StringBuilder(32);
            if (!GetVolumeInformationW(root, IntPtr.Zero, 0, out serial, out component, out flags, format, (uint)format.Capacity))
                return false;
            return String.Equals(format.ToString(), "NTFS", StringComparison.OrdinalIgnoreCase);
        }

        static Info ReadInfo(SafeFileHandle handle)
        {
            Info info;
            if (!GetFileInformationByHandle(handle, out info)) throw LastError();
            return info;
        }

        static string FinalPath(SafeFileHandle handle)
        {
            var buffer = new StringBuilder(512);
            uint length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
            if (length == 0) throw LastError();
            if (length >= (uint)buffer.Capacity)
            {
                buffer = new StringBuilder(checked((int)length + 1));
                length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
                if (length == 0 || length >= (uint)buffer.Capacity) throw LastError();
            }
            string path = buffer.ToString();
            return path.StartsWith(@"\\?\", StringComparison.Ordinal) ? path.Substring(4) : path;
        }

        static SafeFileHandle Open(string path, bool isDirectory, bool mutate, bool pin, bool read = false)
        {
            uint share = mutate ? 0 : (read ? ShareRead : ShareRead | ShareWrite | (pin ? 0 : ShareDelete));
            uint access = ReadAttributes | (mutate ? Delete : 0) | (read ? 0x80000000u : 0);
            var handle = CreateFileW(@"\\?\" + path, access, share, IntPtr.Zero, OpenExisting,
                BackupSemantics | OpenReparse | 0x00100000, IntPtr.Zero);
            if (handle.IsInvalid) { var error = LastError(); handle.Dispose(); throw error; }
            try
            {
                var info = ReadInfo(handle);
                if (((info.Attributes & Directory) != 0) != isDirectory ||
                    (info.Attributes & (isDirectory ? BlockedDirectory : BlockedFile)) != 0)
                    throw new IOException("Special, protected, or redirected object.");
                if (!String.Equals(path, FinalPath(handle), StringComparison.Ordinal))
                    throw new IOException("The opened path differs from the requested path.");
                return handle;
            }
            catch { handle.Dispose(); throw; }
        }

        public sealed class DirectoryChain : IDisposable
        {
            readonly List<SafeFileHandle> held = new List<SafeFileHandle>();
            public string Folder { get; private set; }
            internal SafeFileHandle Handle { get { return held[held.Count - 1]; } }
            public string Identity { get { return ObjectIdentity(ReadInfo(Handle)); } }

            internal DirectoryChain(string folder, bool pin)
            {
                Folder = LocalPath(folder);
                string part = Path.GetPathRoot(Folder);
                if (GetDriveTypeW(part) != 3) throw new IOException("Expected a local fixed drive.");
                try
                {
                    held.Add(Open(part, true, false, pin));
                    foreach (string name in Folder.Substring(part.Length).Split(new[] { '\\' }, StringSplitOptions.RemoveEmptyEntries))
                    {
                        part = Path.Combine(part, name);
                        held.Add(Open(part, true, false, pin));
                    }
                }
                catch { Dispose(); throw; }
            }

            public void Dispose()
            {
                for (int i = held.Count - 1; i >= 0; --i) held[i].Dispose();
                held.Clear();
            }
        }

        public static DirectoryChain HoldDirectory(string path) { return new DirectoryChain(path, true); }

        public static string CreatePrivateDirectory(string parentPath, string name)
        {
            if (String.IsNullOrWhiteSpace(name) || name == "." || name == ".." ||
                name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0)
                throw new IOException("Unexpected directory name.");
            using (var parent = HoldDirectory(parentPath))
            using (var identity = WindowsIdentity.GetCurrent())
            {
                string sid = identity.User.Value;
                var descriptor = new RawSecurityDescriptor("O:" + sid + "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;" + sid + ")");
                byte[] bytes = new byte[descriptor.BinaryLength];
                descriptor.GetBinaryForm(bytes, 0);
                GCHandle pinned = GCHandle.Alloc(bytes, GCHandleType.Pinned);
                try
                {
                    string path = Path.Combine(parent.Folder, name);
                    var options = new SecurityAttributes { Length = Marshal.SizeOf(typeof(SecurityAttributes)),
                        Descriptor = pinned.AddrOfPinnedObject(), Inherit = 0 };
                    if (!CreateDirectoryW(@"\\?\" + path, ref options)) throw LastError();
                    using (var result = HoldDirectory(path)) return result.Folder;
                }
                finally { pinned.Free(); }
            }
        }

        public static bool SafeDirectory(string path)
        {
            try { using (new DirectoryChain(path, false)) return true; }
            catch (IOException) { return false; }
            catch (Win32Exception) { return false; }
            catch (ArgumentException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        static string ObjectIdentity(Info info)
        {
            return String.Format("{0:x8}{1:x8}{2:x8}{3:x8}{4:x8}",
                info.Volume, info.IndexHigh, info.IndexLow, info.CreatedHigh, info.CreatedLow);
        }

        static string Signature(Info info)
        {
            return ObjectIdentity(info) + String.Format("{0:x8}{1:x8}{2:x8}{3:x8}{4:x8}",
                info.WriteHigh, info.WriteLow, info.SizeHigh, info.SizeLow, info.Attributes & ~0x20u);
        }

        public sealed class FileStamp
        {
            public string Token { get; private set; }
            public string Parent { get; private set; }
            public long Bytes { get; private set; }
            public DateTime WrittenUtc { get; private set; }
            public DateTime CreatedUtc { get; private set; }

            internal FileStamp(string token, string parent, long bytes, long written, long created)
            {
                Token = token;
                Parent = parent;
                Bytes = bytes;
                WrittenUtc = DateTime.FromFileTimeUtc(written);
                CreatedUtc = DateTime.FromFileTimeUtc(created);
            }
        }

        static Info ReadSingleLink(SafeFileHandle handle)
        {
            var info = ReadInfo(handle);
            if (info.Links != 1 || (info.IndexHigh == 0 && info.IndexLow == 0))
                throw new IOException("Multiple links or file identity unavailable.");
            return info;
        }

        public static FileStamp Inspect(string path, DirectoryChain parent)
        {
            if (!String.Equals(Path.GetDirectoryName(path), parent.Folder, StringComparison.Ordinal))
                throw new IOException("Unexpected parent directory.");
            using (var file = Open(path, false, false, false))
            {
                var i = ReadSingleLink(file);
                return new FileStamp(Signature(i), parent.Identity, Join(i.SizeHigh, i.SizeLow),
                    Join(i.WriteHigh, i.WriteLow), Join(i.CreatedHigh, i.CreatedLow));
            }
        }

        public static string HashForDuplicate(string path, DirectoryChain parent, string expectedToken, string expectedParent,
            int timeoutMilliseconds)
        {
            return HashForDuplicate(path, parent, expectedToken, expectedParent, timeoutMilliseconds, CancellationToken.None);
        }

        public static string HashForDuplicate(string path, DirectoryChain parent, string expectedToken, string expectedParent,
            int timeoutMilliseconds, CancellationToken cancellation)
        {
            return HashForDuplicate(path, parent, expectedToken, expectedParent, timeoutMilliseconds, cancellation, null);
        }

        // A zero timeout is used by the full scan. Cancellation still applies before each read.
        public static string HashForDuplicate(string path, DirectoryChain parent, string expectedToken, string expectedParent,
            int timeoutMilliseconds, CancellationToken cancellation, Action<long> progress)
        {
            if (timeoutMilliseconds < 0) throw new ArgumentOutOfRangeException("timeoutMilliseconds");
            cancellation.ThrowIfCancellationRequested();
            path = LocalPath(path);
            if (!String.Equals(Path.GetDirectoryName(path), parent.Folder, StringComparison.Ordinal) ||
                expectedParent != parent.Identity)
                throw new IOException("The directory differs from the scan.");
            using (var handle = Open(path, false, false, true, true))
            {
                if (Signature(ReadSingleLink(handle)) != expectedToken)
                    throw new IOException("The file differs from the scan.");
                using (var stream = new FileStream(handle, FileAccess.Read, 65536, false))
                using (var sha = SHA256.Create())
                {
                    var clock = Stopwatch.StartNew();
                    byte[] chunk = duplicateReadBuffer ?? new byte[1024 * 1024];
                    duplicateReadBuffer = null;
                    try
                    {
                        long bytesRead = 0;
                        long nextProgress = 250;
                        while (true)
                        {
                            cancellation.ThrowIfCancellationRequested();
                            if (timeoutMilliseconds > 0 && clock.ElapsedMilliseconds >= timeoutMilliseconds)
                                throw new TimeoutException("Duplicate search time limit reached.");
                            int count = stream.Read(chunk, 0, chunk.Length);
                            if (count == 0) break;
                            sha.TransformBlock(chunk, 0, count, chunk, 0);
                            bytesRead += count;
                            if (progress != null && clock.ElapsedMilliseconds >= nextProgress)
                            {
                                progress(bytesRead);
                                nextProgress = clock.ElapsedMilliseconds + 250;
                            }
                        }
                        sha.TransformFinalBlock(chunk, 0, 0);
                        cancellation.ThrowIfCancellationRequested();
                        if (Signature(ReadSingleLink(handle)) != expectedToken)
                            throw new IOException("The file changed during hashing.");
                        if (progress != null) progress(bytesRead);
                        return Convert.ToBase64String(sha.Hash);
                    }
                    finally { duplicateReadBuffer = chunk; }
                }
            }
        }

        public sealed class Mutation : IDisposable
        {
            readonly DirectoryChain parent;
            readonly SafeFileHandle file;
            readonly Info info;

            internal Mutation(string path, string token, string parentIdentity)
            {
                path = LocalPath(path);
                parent = HoldDirectory(Path.GetDirectoryName(path));
                try
                {
                    if (!String.IsNullOrEmpty(parentIdentity) && parent.Identity != parentIdentity)
                        throw new IOException("The original directory has changed.");
                    file = Open(path, false, true, true);
                    info = ReadSingleLink(file);
                    if (Signature(info) != token)
                        throw new IOException("The file differs from the preview.");
                }
                catch { Dispose(); throw; }
            }

            public void Move(string destinationDirectory, string name, string destinationParent)
            {
                if (String.IsNullOrWhiteSpace(name) || name == "." || name == ".." ||
                    name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0)
                    throw new IOException("Unexpected destination filename.");
                using (var target = HoldDirectory(destinationDirectory))
                {
                    if (!String.IsNullOrEmpty(destinationParent) && target.Identity != destinationParent)
                        throw new IOException("The destination directory has changed.");
                    if (ReadInfo(target.Handle).Volume != info.Volume)
                        throw new IOException("The destination is on a different volume.");
                    // FILE_RENAME_INFO expects a full DOS path when RootDirectory is NULL.
                    // The destination chain remains held for the entire operation.
                    int rootOffset = IntPtr.Size == 8 ? 8 : 4;
                    int nameOffset = rootOffset + IntPtr.Size + 4;
                    byte[] bytes = Encoding.Unicode.GetBytes(@"\\?\" + Path.Combine(target.Folder, name) + "\0");
                    byte[] layout = new byte[Math.Max(nameOffset + bytes.Length, IntPtr.Size == 8 ? 24 : 16)];
                    Buffer.BlockCopy(bytes, 0, layout, nameOffset, bytes.Length);
                    GCHandle pinned = GCHandle.Alloc(layout, GCHandleType.Pinned);
                    try
                    {
                        IntPtr ptr = pinned.AddrOfPinnedObject();
                        Marshal.WriteInt32(ptr, nameOffset - 4, bytes.Length - 2);
                        if (!SetFileInformationByHandle(file, 3, ptr, (uint)layout.Length)) throw LastError();
                    }
                    finally { pinned.Free(); }
                }
            }

            public void Erase()
            {
                GCHandle pinned = GCHandle.Alloc(new byte[] { 1 }, GCHandleType.Pinned);
                try
                {
                    if (!SetFileInformationByHandle(file, 4, pinned.AddrOfPinnedObject(), 1)) throw LastError();
                }
                finally { pinned.Free(); }
            }

            public void Dispose()
            {
                if (file != null) file.Dispose();
                parent.Dispose();
            }
        }

        public static Mutation LockFile(string path, string token, string parent)
        {
            return new Mutation(path, token, parent);
        }
    }
}
