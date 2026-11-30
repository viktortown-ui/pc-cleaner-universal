using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;

internal static class GuiLauncher
{
    [STAThread]
    private static int Main()
    {
        try
        {
            string directory = AppDomain.CurrentDomain.BaseDirectory;
            string script = Path.Combine(directory, "PcCleaner.Gui.ps1");
            if (!File.Exists(script))
                throw new FileNotFoundException("Рядом с PcCleaner.exe отсутствует PcCleaner.Gui.ps1. Распакуй ZIP целиком и открой PcCleaner.exe из распакованной папки.");

            string powershell = FindWindowsPowerShell();
            var start = new ProcessStartInfo
            {
                FileName = powershell,
                Arguments = "-NoProfile -NoLogo -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + script + "\"",
                WorkingDirectory = directory,
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            using (Process child = Process.Start(start))
            {
                if (child == null) throw new InvalidOperationException("Windows не запустила PowerShell.");
            }
            return 0;
        }
        catch (Exception error)
        {
            MessageBox.Show("Не удалось открыть PC Cleaner.\r\n\r\n" + error.Message,
                "PC Cleaner Universal", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    private static string FindWindowsPowerShell()
    {
        string windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        if (String.IsNullOrEmpty(windows))
            throw new DirectoryNotFoundException("Windows не сообщила путь к системной папке.");
        string system = Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess ? "Sysnative" : "System32";
        string path = Path.Combine(windows, system, @"WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(path))
            throw new FileNotFoundException("Системный Windows PowerShell 5.1 недоступен. Проверь компоненты Windows.");
        return path;
    }
}
