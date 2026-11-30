using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace PcCleaner5
{
    public enum CopyVerifyState { Identical, Missing, Changed, Extra, Unverified }

    public sealed class CopyVerifyRow
    {
        public string State { get; internal set; }
        public string RelativePath { get; internal set; }
        public string SourcePath { get; internal set; }
        public string DestinationPath { get; internal set; }
        public long SourceBytes { get; internal set; }
        public long DestinationBytes { get; internal set; }
        public string Problem { get; internal set; }
    }

    public sealed class CopyVerifyPage
    {
        public CopyVerifyRow[] Rows { get; internal set; }
        public long Page { get; internal set; }
        public long TotalPages { get; internal set; }
        public long TotalRows { get; internal set; }
        public string State { get; internal set; }
    }

    public sealed class CopyVerifyProgress
    {
        public string Phase { get; internal set; }
        public string CurrentPath { get; internal set; }
        public long Checked { get; internal set; }
        public long FilesRead { get; internal set; }
        public long BytesRead { get; internal set; }
        public IDictionary<string, long> Counts { get; internal set; }
    }

    public sealed class CopyVerifyReport
    {
        internal struct Record
        {
            public string Relative, DifferentDestination, Problem;
            public long SourceBytes, DestinationBytes;
            public bool HasSource, HasDestination;
        }

        static readonly string[] StateNames = Enum.GetNames(typeof(CopyVerifyState));
        readonly List<Record>[] rows = new List<Record>[StateNames.Length];
        // Show actionable discrepancies first when the user selects all rows.
        static readonly int[] DisplayOrder = { 1, 2, 4, 3, 0 };

        internal CopyVerifyReport(string source, string destination)
        {
            SourcePath = source;
            DestinationPath = destination;
            for (int i = 0; i < rows.Length; i++) rows[i] = new List<Record>();
        }

        public string SourcePath { get; private set; }
        public string DestinationPath { get; private set; }
        public bool Cancelled { get; internal set; }
        public bool IsPartial { get { return Cancelled || rows[(int)CopyVerifyState.Unverified].Count != 0; } }
        public long Checked { get; internal set; }
        public long FilesRead { get; internal set; }
        public long BytesRead { get; internal set; }
        public IDictionary<string, long> Counts
        {
            get
            {
                var counts = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
                for (int i = 0; i < rows.Length; i++) counts.Add(StateNames[i], rows[i].Count);
                return counts;
            }
        }

        internal void Add(CopyVerifyState state, string source, string destination, long sourceBytes,
            long destinationBytes, string problem)
        {
            rows[(int)state].Add(new Record {
                Relative = source ?? destination ?? "",
                DifferentDestination = source != null && !String.Equals(source, destination, StringComparison.Ordinal) ? destination : null,
                HasSource = source != null, HasDestination = destination != null,
                SourceBytes = sourceBytes, DestinationBytes = destinationBytes, Problem = problem
            });
        }

        public CopyVerifyPage ReadPage(string filter, long page, int pageSize)
        {
            if (pageSize < 1 || pageSize > 5000) throw new ArgumentOutOfRangeException("pageSize");
            int[] groups = DisplayOrder;
            if (!String.IsNullOrEmpty(filter) && !String.Equals(filter, "All", StringComparison.OrdinalIgnoreCase))
            {
                int idx = Array.FindIndex(StateNames, s => String.Equals(s, filter, StringComparison.OrdinalIgnoreCase));
                if (idx < 0) throw new ArgumentException("Неизвестный фильтр проверки.");
                groups = new[] { idx };
            }
            long total = 0;
            foreach (int index in groups) total += rows[index].Count;
            long pages = Math.Max(1, (total + pageSize - 1) / pageSize);
            if (page < 1 || page > pages) throw new ArgumentOutOfRangeException("page");
            long skip = (page - 1) * pageSize;
            var view = new List<CopyVerifyRow>(pageSize);
            foreach (int index in groups)
            {
                List<Record> group = rows[index];
                if (skip >= group.Count) { skip -= group.Count; continue; }
                for (int i = (int)skip; i < group.Count && view.Count < pageSize; i++)
                {
                    Record record = group[i];
                    view.Add(new CopyVerifyRow {
                        RelativePath = record.Relative.Length == 0 ? "(корень выбранной папки)" : record.Relative,
                        SourcePath = record.HasSource ? CopyVerifyNative.Join(SourcePath, record.Relative) : "",
                        DestinationPath = record.HasDestination ?
                            CopyVerifyNative.Join(DestinationPath, record.DifferentDestination ?? record.Relative) : "",
                        SourceBytes = record.SourceBytes, DestinationBytes = record.DestinationBytes,
                        State = StateNames[index], Problem = record.Problem ?? ""
                    });
                }
                if (view.Count >= pageSize) break;
                skip = 0;
            }
            return new CopyVerifyPage { Rows = view.ToArray(), Page = page, TotalPages = pages, TotalRows = total,
                State = groups.Length == 1 ? StateNames[groups[0]] : "All" };
        }
    }

    public static class CopyVerifyNative
    {
        const uint Directory = 0x10;
        const uint Unsupported = 0x441400; // ReparsePoint, Offline, RecallOnOpen, RecallOnDataAccess
        const int ErrorFileNotFound = 2, ErrorPathNotFound = 3, ErrorNoMoreFiles = 18;

        [StructLayout(LayoutKind.Sequential)]
        struct EntryTime
        {
            public uint Low, High;
            public bool Equals(EntryTime other) { return Low == other.Low && High == other.High; }
        }

        [StructLayout(LayoutKind.Sequential)]
        struct FileInfoByHandle
        {
            public uint Attributes;
            public EntryTime Creation, Access, Written;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
            public long Length { get { return ((long)SizeHigh << 32) | SizeLow; } }
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct FindData
        {
            public uint Attributes;
            public EntryTime Creation, Access, Written;
            public uint SizeHigh, SizeLow, Reserved0, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
            public bool IsDirectory { get { return (Attributes & Directory) != 0; } }
            public bool IsSpecial { get { return (Attributes & Unsupported) != 0; } }
            public long Length { get { return IsDirectory ? -1 : ((long)SizeHigh << 32) | SizeLow; } }
        }

        sealed class FindHandle : SafeHandleMinusOneIsInvalid
        {
            public FindHandle() : base(true) { }
            protected override bool ReleaseHandle() { return FindClose(handle); }
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security,
            uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInfoByHandle info);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        static extern uint GetFileAttributesW(string path);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder path, uint count, uint flags);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        static extern FindHandle FindFirstFileW(string path, out FindData data);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        static extern bool FindNextFileW(FindHandle handle, out FindData data);

        [DllImport("kernel32.dll", ExactSpelling = true)]
        static extern bool FindClose(IntPtr handle);

        internal static string Join(string folder, string relative)
        {
            if (folder.Length == 0) return relative;
            return relative.Length == 0 ? folder : (folder.EndsWith("\\", StringComparison.Ordinal) ? folder : folder + "\\") + relative;
        }

        static string Extended(string path) { return @"\\?\" + path; }

        static string NormalizeRoot(string path)
        {
            if (String.IsNullOrEmpty(path)) throw new ArgumentException("Укажи обе папки или оба диска.");
            string value = path.Trim().Replace('/', '\\');
            if (value.Length == 2 && value[1] == ':') value += "\\";
            if (value.Length >= 1 && value[0] >= 'a' && value[0] <= 'z')
                value = Char.ToUpperInvariant(value[0]) + value.Substring(1);
            return Native.LocalPath(value);
        }

        static FileInfoByHandle ReadInfo(SafeFileHandle handle)
        {
            FileInfoByHandle data;
            if (!GetFileInformationByHandle(handle, out data)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return data;
        }

        static string FinalPath(SafeFileHandle handle)
        {
            var path = new StringBuilder(512);
            uint length = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, 0);
            if (length == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (length >= path.Capacity)
            {
                path = new StringBuilder(checked((int)length + 1));
                length = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, 0);
                if (length == 0 || length >= path.Capacity) throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return path.ToString();
        }

        static SafeFileHandle Open(string path, bool directory, bool exact, out FileInfoByHandle info)
        {
            const uint backupSemantics = 0x02000000, noFollow = 0x00200000, noRecall = 0x00100000, sequentialScan = 0x08000000;
            const uint readAttributes = 0x80, readFile = 0x80000000, shareRead = 1, shareWrite = 2;
            // File data is opened read-only. Denying concurrent writes and deletes keeps each pair stable while hashing.
            SafeFileHandle handle = CreateFileW(Extended(path), directory ? readAttributes : readFile | readAttributes,
                directory ? shareRead | shareWrite : shareRead, IntPtr.Zero, 3,
                backupSemantics | noFollow | noRecall | (directory ? 0 : sequentialScan), IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error);
            }
            try
            {
                info = ReadInfo(handle);
                if ((info.Attributes & Unsupported) != 0 || ((info.Attributes & Directory) != 0) != directory)
                    throw new IOException("Объект заменён, перенаправлен или находится вне сети.");
                var comparison = exact ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase;
                if (!String.Equals(FinalPath(handle).TrimEnd('\\'), Extended(path).TrimEnd('\\'), comparison))
                    throw new IOException("Открытый путь отличается от выбранного.");
                return handle;
            }
            catch { handle.Dispose(); throw; }
        }

        sealed class HeldFolder : IDisposable
        {
            readonly List<SafeFileHandle> handles = new List<SafeFileHandle>();
            public string Path { get; private set; }
            public SafeFileHandle Handle { get { return handles[handles.Count - 1]; } }
            public uint Volume { get; private set; }

            public HeldFolder(string path)
            {
                try
                {
                    string root = path.Substring(0, 3);
                    FileInfoByHandle info;
                    string part = root;
                    handles.Add(Open(part, true, false, out info));
                    Volume = info.Volume;
                    foreach (string name in path.Substring(root.Length).Split(new[] { '\\' }, StringSplitOptions.RemoveEmptyEntries))
                    {
                        part = Join(part, name);
                        handles.Add(Open(part, true, false, out info));
                        if (Volume != info.Volume) throw new IOException("Путь перешёл на другой диск.");
                    }
                    string actual = FinalPath(Handle);
                    Path = actual.Substring(4);
                    if (Path.Length == 2) Path += "\\";
                }
                catch { Dispose(); throw; }
            }

            public void Dispose()
            {
                for (int i = handles.Count - 1; i >= 0; --i) handles[i].Dispose();
                handles.Clear();
            }
        }

        sealed class NameSlot
        {
            public FindData Entry;
            public List<FindData> Additional;
            public void Add(FindData entry)
            {
                if (Additional == null) Additional = new List<FindData>();
                Additional.Add(entry);
            }
            public IEnumerable<FindData> Entries()
            {
                yield return Entry;
                if (Additional != null) foreach (FindData entry in Additional) yield return entry;
            }
        }

        sealed class Branch
        {
            public string Source, Destination;
            public Branch(string source, string destination) { Source = source; Destination = destination; }
        }

        static uint ReadCurrentAttributes(string path)
        {
            uint attributes = GetFileAttributesW(Extended(path));
            if (attributes == UInt32.MaxValue)
            {
                int error = Marshal.GetLastWin32Error();
                if (error != ErrorFileNotFound && error != ErrorPathNotFound) throw new Win32Exception(error);
            }
            return attributes;
        }

        sealed class Verification
        {
            readonly CopyVerifyReport result;
            readonly CancellationToken cancel;
            readonly Action<CopyVerifyProgress> onProgress;
            readonly Stopwatch clock = Stopwatch.StartNew();
            readonly byte[] buffer = new byte[1024 * 1024];

            internal Verification(CopyVerifyReport report, CancellationToken cancellation, Action<CopyVerifyProgress> progress)
            { result = report; cancel = cancellation; onProgress = progress; }

            internal void Publish(string phase, string path, bool force = false)
            {
                if (onProgress == null || (!force && clock.ElapsedMilliseconds < 250)) return;
                onProgress(new CopyVerifyProgress { Phase = phase, CurrentPath = path, Checked = result.Checked,
                    FilesRead = result.FilesRead, BytesRead = result.BytesRead, Counts = result.Counts });
                clock.Restart();
            }

            Dictionary<string, NameSlot> ReadFolder(HeldFolder folder)
            {
                if (folder == null) return null;
                var entries = new Dictionary<string, NameSlot>(StringComparer.OrdinalIgnoreCase);
                FileInfoByHandle before = ReadInfo(folder.Handle);
                FindData item;
                using (FindHandle handle = FindFirstFileW(Extended(Join(folder.Path, "*")), out item))
                {
                    if (handle.IsInvalid)
                    {
                        int error = Marshal.GetLastWin32Error();
                        if (error != ErrorFileNotFound && error != ErrorNoMoreFiles) throw new Win32Exception(error);
                    }
                    else
                    {
                        do
                        {
                            cancel.ThrowIfCancellationRequested();
                            if (item.Name == "." || item.Name == "..") continue;
                            NameSlot prior;
                            if (entries.TryGetValue(item.Name, out prior)) prior.Add(item);
                            else entries.Add(item.Name, new NameSlot { Entry = item });
                            result.Checked++;
                            Publish("Scan", folder.Path);
                        } while (FindNextFileW(handle, out item));
                        int error = Marshal.GetLastWin32Error();
                        if (error != ErrorNoMoreFiles) throw new Win32Exception(error);
                    }
                }
                if (!before.Written.Equals(ReadInfo(folder.Handle).Written))
                    throw new IOException("Содержимое папки изменилось во время обхода.");
                return entries;
            }

            static bool SameStamp(FileInfoByHandle left, FileInfoByHandle right)
            {
                return left.Length == right.Length && left.Volume == right.Volume &&
                    left.IndexHigh == right.IndexHigh && left.IndexLow == right.IndexLow &&
                    left.Creation.Equals(right.Creation) && left.Written.Equals(right.Written) &&
                    (left.Attributes & Unsupported) == (right.Attributes & Unsupported);
            }

            void CheckEntry(FindData entry, FileInfoByHandle handle, uint volume)
            {
                if (volume != handle.Volume || entry.Length != handle.Length ||
                    !entry.Creation.Equals(handle.Creation) || !entry.Written.Equals(handle.Written))
                    throw new IOException("Данные файла изменились после обхода папки.");
            }

            byte[] Hash(SafeFileHandle handle, string path)
            {
                using (var stream = new FileStream(handle, FileAccess.Read, 65536, false))
                using (SHA256 sha = SHA256.Create())
                {
                    int read;
                    while (true)
                    {
                        cancel.ThrowIfCancellationRequested();
                        read = stream.Read(buffer, 0, buffer.Length);
                        if (read == 0) break;
                        sha.TransformBlock(buffer, 0, read, buffer, 0);
                        result.BytesRead += read;
                        Publish("Compare", path);
                    }
                    sha.TransformFinalBlock(buffer, 0, 0);
                    cancel.ThrowIfCancellationRequested();
                    result.FilesRead++;
                    return sha.Hash;
                }
            }

            CopyVerifyState Compare(string source, string destination, FindData left, FindData right,
                HeldFolder sourceFolder, HeldFolder destinationFolder)
            {
                string sourcePath = Join(result.SourcePath, source);
                string destinationPath = Join(result.DestinationPath, destination);
                FileInfoByHandle sourceBefore, destinationBefore;
                using (SafeFileHandle sourceHandle = Open(sourcePath, false, true, out sourceBefore))
                using (SafeFileHandle destinationHandle = Open(destinationPath, false, true, out destinationBefore))
                {
                    CheckEntry(left, sourceBefore, sourceFolder.Volume);
                    CheckEntry(right, destinationBefore, destinationFolder.Volume);
                    if (sourceBefore.Length != destinationBefore.Length) return CopyVerifyState.Changed;
                    // Non-owning wrappers allow FileStream to close without releasing the original handles.
                    byte[] sourceHash, destinationHash;
                    using (var sourceHashHandle = new SafeFileHandle(sourceHandle.DangerousGetHandle(), false))
                        sourceHash = Hash(sourceHashHandle, sourcePath);
                    using (var destinationHashHandle = new SafeFileHandle(destinationHandle.DangerousGetHandle(), false))
                        destinationHash = Hash(destinationHashHandle, destinationPath);
                    if (!SameStamp(sourceBefore, ReadInfo(sourceHandle)) || !SameStamp(destinationBefore, ReadInfo(destinationHandle)))
                        throw new IOException("Данные файла изменились во время чтения.");
                    for (int i = 0; i < sourceHash.Length; i++)
                        if (sourceHash[i] != destinationHash[i]) return CopyVerifyState.Changed;
                    return CopyVerifyState.Identical;
                }
            }

            void CompareEntry(Branch branch, NameSlot source, NameSlot destination, Stack<Branch> pending,
                HeldFolder left, HeldFolder right)
            {
                cancel.ThrowIfCancellationRequested();
                if ((source != null && source.Additional != null) || (destination != null && destination.Additional != null))
                {
                    const string problem = "Имена отличаются только регистром. Однозначной пары нет.";
                    if (source != null) foreach (FindData entry in source.Entries())
                        result.Add(CopyVerifyState.Unverified, Join(branch.Source, entry.Name), null, entry.Length, -1, problem);
                    if (destination != null) foreach (FindData entry in destination.Entries())
                        result.Add(CopyVerifyState.Unverified, null, Join(branch.Destination, entry.Name), -1, entry.Length, problem);
                    return;
                }

                FindData l = source == null ? new FindData() : source.Entry;
                FindData r = destination == null ? new FindData() : destination.Entry;
                string s = source == null ? null : Join(branch.Source, l.Name);
                string d = destination == null ? null : Join(branch.Destination, r.Name);
                long lb = source == null ? -1 : l.Length;
                long rb = destination == null ? -1 : r.Length;
                Publish("Compare", s != null ? Join(result.SourcePath, s) : Join(result.DestinationPath, d));
                if (l.IsSpecial || r.IsSpecial)
                {
                    result.Add(CopyVerifyState.Unverified, s, d, lb, rb,
                        "Ссылка, точка подключения или облачный объект пропущен.");
                    return;
                }
                if (l.IsDirectory || r.IsDirectory)
                {
                    if (s != null && d != null && l.IsDirectory != r.IsDirectory)
                        result.Add(CopyVerifyState.Changed, s, d, lb, rb, "Один путь ведёт к файлу, другой — к папке.");
                    pending.Push(new Branch(l.IsDirectory ? s : null, r.IsDirectory ? d : null));
                    return;
                }
                if (s == null || d == null)
                {
                    try
                    {
                        HeldFolder observed = s == null ? right : left;
                        HeldFolder other = s == null ? left : right;
                        string name = s == null ? r.Name : l.Name;
                        uint attributes = ReadCurrentAttributes(Join(observed.Path, name));
                        if (attributes == UInt32.MaxValue || (attributes & (Directory | Unsupported)) != 0 ||
                            (other != null && ReadCurrentAttributes(Join(other.Path, name)) != UInt32.MaxValue))
                            throw new IOException("Наличие файла изменилось после обхода папки.");
                        result.Add(s == null ? CopyVerifyState.Extra : CopyVerifyState.Missing, s, d, lb, rb, null);
                    }
                    catch (Exception error)
                    {
                        if (!IsReadError(error)) throw;
                        result.Add(CopyVerifyState.Unverified, s, d, lb, rb, error.Message);
                    }
                    return;
                }
                try
                {
                    CopyVerifyState state = Compare(s, d, l, r, left, right);
                    result.Add(state, s, d, lb, rb, state == CopyVerifyState.Changed ?
                        (lb != rb ? "Размер файла отличается." : "Содержимое файла отличается по SHA-256.") : null);
                }
                catch (Exception error)
                {
                    if (!IsReadError(error)) throw;
                    result.Add(CopyVerifyState.Unverified, s, d, lb, rb, error.Message);
                }
            }

            internal void Run(string sourceVolume, string targetVolume)
            {
                var pending = new Stack<Branch>();
                pending.Push(new Branch("", ""));
                try
                {
                    Publish("Scan", result.SourcePath, true);
                    while (pending.Count > 0)
                    {
                        cancel.ThrowIfCancellationRequested();
                        Branch item = pending.Pop();
                        string sourcePath = item.Source == null ? null : Join(result.SourcePath, item.Source);
                        string targetPath = item.Destination == null ? null : Join(result.DestinationPath, item.Destination);
                        CheckVolumes(sourceVolume, targetVolume);
                        try
                        {
                            using (HeldFolder left = sourcePath == null ? null : new HeldFolder(sourcePath))
                            using (HeldFolder right = targetPath == null ? null : new HeldFolder(targetPath))
                            {
                                // Enumerate both sides successfully first. A partial directory cannot prove absence.
                                Dictionary<string, NameSlot> source = ReadFolder(left);
                                Dictionary<string, NameSlot> destination = ReadFolder(right);
                                if (source != null)
                                {
                                    foreach (var entry in source)
                                    {
                                        NameSlot matching = null;
                                        if (destination != null && destination.TryGetValue(entry.Key, out matching)) destination.Remove(entry.Key);
                                        CompareEntry(item, entry.Value, matching, pending, left, right);
                                    }
                                }
                                if (destination != null)
                                    foreach (NameSlot entry in destination.Values) CompareEntry(item, null, entry, pending, left, right);
                            }
                        }
                        catch (Exception error)
                        {
                            if (!IsReadError(error)) throw;
                            result.Add(CopyVerifyState.Unverified, item.Source, item.Destination, -1, -1, error.Message);
                        }
                    }
                    CheckVolumes(sourceVolume, targetVolume);
                }
                catch (OperationCanceledException) { result.Cancelled = true; }
                catch (IOException error) { result.Add(CopyVerifyState.Unverified, "", "", -1, -1, error.Message); }
                Publish(result.Cancelled ? "Cancelled" : "Done", "", true);
            }

            void CheckVolumes(string sourceVolume, string targetVolume)
            {
                if (!String.Equals(PcCleaner6Volumes.VolumeApi.GetVolumeId(result.SourcePath.Substring(0, 3)),
                        sourceVolume, StringComparison.OrdinalIgnoreCase) ||
                    !String.Equals(PcCleaner6Volumes.VolumeApi.GetVolumeId(result.DestinationPath.Substring(0, 3)),
                        targetVolume, StringComparison.OrdinalIgnoreCase))
                    throw new IOException("Во время сравнения один из дисков был отключён или заменён.");
            }
        }

        static bool Contains(string outer, string inner)
        {
            return outer.Equals(inner, StringComparison.OrdinalIgnoreCase) ||
                (outer.Length == 0 || inner.StartsWith(outer + "\\", StringComparison.OrdinalIgnoreCase));
        }

        static bool IsReadError(Exception error)
        {
            return error is IOException || error is Win32Exception || error is UnauthorizedAccessException;
        }

        static HeldFolder OpenRoot(string path, string label, out string volumeId)
        {
            string normalized;
            try { normalized = NormalizeRoot(path); }
            catch (Exception error)
            {
                if (!IsReadError(error) && !(error is ArgumentException) && !(error is NotSupportedException)) throw;
                throw new IOException(label + ". Укажи полный путь к папке или букву диска.");
            }
            volumeId = PcCleaner6Volumes.VolumeApi.GetVolumeId(normalized.Substring(0, 3));
            if (volumeId == null) throw new IOException(label + ". Выбери доступный локальный или съёмный диск с буквой.");
            try { return new HeldFolder(normalized); }
            catch (Exception error)
            {
                if (!IsReadError(error)) throw;
                throw new IOException(label + ". Открой обычную доступную папку. Проверь путь: " + normalized);
            }
        }

        public static CopyVerifyReport Run(string sourcePath, string destinationPath, CancellationToken token,
            Action<CopyVerifyProgress> onProgress)
        {
            string sourceVolume, targetVolume;
            // Pin every ancestor of each chosen root for the lifetime of the verification.
            using (var source = OpenRoot(sourcePath, "Ошибка исходного пути", out sourceVolume))
            using (var destination = OpenRoot(destinationPath, "Ошибка нового пути", out targetVolume))
            {
                if (sourceVolume.Equals(targetVolume, StringComparison.OrdinalIgnoreCase) &&
                    (Contains(source.Path.Substring(3), destination.Path.Substring(3)) ||
                     Contains(destination.Path.Substring(3), source.Path.Substring(3))))
                    throw new IOException("Выбери разные папки. Одна папка не должна находиться внутри другой.");
                var report = new CopyVerifyReport(source.Path, destination.Path);
                new Verification(report, token, onProgress).Run(sourceVolume, targetVolume);
                return report;
            }
        }
    }
}
