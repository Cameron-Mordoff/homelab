// AfterburnerBridge - lets Rainmeter show MSI Afterburner's sensors.
// Once a second it copies a few values from Afterburner's shared memory to
// HKCU\Software\HomelabWidgets (a volatile key: kept in memory, gone after sign-out).
// -1 means "no reading". It exits by itself when Rainmeter is closed.
//
// Build: %WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe /target:winexe /optimize /out:AfterburnerBridge.exe AfterburnerBridge.cs
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO.MemoryMappedFiles;
using System.Text;
using System.Threading;
using Microsoft.Win32;

static class AfterburnerBridge
{
    // Afterburner's name -> registry value
    static readonly string[,] Wanted = {
        { "CPU temperature", "CpuTemp" }, { "CPU power", "CpuPower" },
        { "GPU temperature", "GpuTemp" }, { "Power", "GpuPower" },
        { "GPU usage", "GpuUsage" }, { "Memory usage", "VramMB" }
    };

    static Dictionary<string, float> Read()
    {
        var found = new Dictionary<string, float>();
        try
        {
            using (var map = MemoryMappedFile.OpenExisting("MAHMSharedMemory", MemoryMappedFileRights.Read))
            using (var view = map.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read))
            {
                if (view.ReadUInt32(0) != 0x4D41484D) return found;      // "MAHM"; anything else = shutting down
                uint header = view.ReadUInt32(8), count = view.ReadUInt32(12), size = view.ReadUInt32(16);
                var name = new byte[260];
                for (uint i = 0; i < count; i++)
                {
                    long at = header + (long)i * size;
                    view.ReadArray(at, name, 0, name.Length);
                    string text = Encoding.ASCII.GetString(name);
                    int end = text.IndexOf('\0');
                    float value = view.ReadSingle(at + 1300);
                    if (end > 0 && value < 1e6f) found[text.Substring(0, end)] = value;   // FLT_MAX = no reading
                }
            }
        }
        catch (Exception) { }                                            // Afterburner isn't running
        return found;
    }

    static void Main()
    {
        bool first;
        using (new Mutex(true, "HomelabWidgets.AfterburnerBridge", out first))
        {
            if (!first) return;
            Process[] hosts = Process.GetProcessesByName("Rainmeter");
            if (hosts.Length == 0) return;
            using (var key = Registry.CurrentUser.CreateSubKey(@"Software\HomelabWidgets", RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryOptions.Volatile))
            {
                int tick = 0;
                do
                {
                    var now = Read();
                    for (int i = 0; i < Wanted.GetLength(0); i++)
                    {
                        float v;
                        if (!now.TryGetValue(Wanted[i, 0], out v)) v = -1;
                        key.SetValue(Wanted[i, 1], ((int)Math.Round(v)).ToString());
                    }
                    key.SetValue("Tick", (++tick).ToString());                 // proof that the values are fresh
                } while (!hosts[0].WaitForExit(1000));
            }
        }
    }
}
