// WhisperTranscriber.exe - tiny launcher. Starts the bundled Python runtime (runtime\pythonw.exe) on
// WhisperTranscriber.pyw so the app needs no Python installation. Built by tools\build_package.ps1
// with the C# compiler that ships with Windows (csc.exe, .NET Framework 4).
//
// Files/folders dropped on the .exe are passed on to the app and added to its list.
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows.Forms;

static class Launcher
{
    [STAThread]
    static int Main(string[] args)
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "WhisperTranscriber.pyw");
        string python = Path.Combine(dir, "runtime", "pythonw.exe");

        if (!File.Exists(script))
        {
            Fail("WhisperTranscriber.pyw was not found next to this program:\n" + dir +
                 "\n\nKeep all files from the zip together in one folder.");
            return 2;
        }
        if (!File.Exists(python))
            python = "pythonw.exe";   // development folder without the bundled runtime: use an installed Python

        StringBuilder cmd = new StringBuilder(Quote(script));
        foreach (string a in args)
            cmd.Append(' ').Append(Quote(a));

        ProcessStartInfo psi = new ProcessStartInfo(python, cmd.ToString());
        psi.WorkingDirectory = dir;
        psi.UseShellExecute = false;
        // keep the bundled runtime isolated from any other Python on this PC
        psi.EnvironmentVariables.Remove("PYTHONHOME");
        psi.EnvironmentVariables.Remove("PYTHONPATH");
        psi.EnvironmentVariables["PYTHONNOUSERSITE"] = "1";

        try
        {
            Process.Start(psi);
            return 0;
        }
        catch (Exception e)
        {
            Fail("Could not start the Python runtime:\n" + python + "\n\n" + e.Message +
                 "\n\nIf the zip was extracted by a tool that blocks or removes files, extract it again with Windows Explorer.");
            return 1;
        }
    }

    static void Fail(string message)
    {
        MessageBox.Show(message, "Whisper Transcriber", MessageBoxButtons.OK, MessageBoxIcon.Error);
    }

    // Standard Windows command-line quoting (backslashes before a quote are doubled).
    static string Quote(string s)
    {
        StringBuilder sb = new StringBuilder("\"");
        int backslashes = 0;
        foreach (char c in s)
        {
            if (c == '\\') { backslashes++; }
            else if (c == '"') { sb.Append('\\', backslashes * 2 + 1); sb.Append('"'); backslashes = 0; }
            else { sb.Append('\\', backslashes); backslashes = 0; sb.Append(c); }
        }
        sb.Append('\\', backslashes * 2);
        sb.Append('"');
        return sb.ToString();
    }
}
