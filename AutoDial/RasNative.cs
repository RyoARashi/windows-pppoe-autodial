using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace AutoDial.Native
{
    /// <summary>
    /// Minimal, read-only wrappers around the Windows Remote Access Service API.
    /// Dialing itself is performed by rasdial.exe so that timeouts and the
    /// operating system's localized diagnostics remain available.
    /// </summary>
    public static class Ras
    {
        private const int ErrorBufferTooSmall = 603;
        private const int ErrorInvalidSize = 632;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 4)]
        private struct RASCONN
        {
            public uint dwSize;
            public IntPtr hrasconn;

            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 257)]
            public string szEntryName;

            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 17)]
            public string szDeviceType;

            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 129)]
            public string szDeviceName;

            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szPhonebook;

            public uint dwSubEntry;
            public Guid guidEntry;
            public uint dwFlags;
            public long luid;
            public Guid guidCorrelationId;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct RASENTRYNAME
        {
            public uint dwSize;

            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 257)]
            public string szEntryName;
        }

        [DllImport("rasapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "RasEnumConnectionsW")]
        private static extern int RasEnumConnections(
            [In, Out] RASCONN[] connections,
            ref int bytes,
            ref int count);

        [DllImport("rasapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "RasEnumEntriesW")]
        private static extern int RasEnumEntries(
            string reserved,
            string phonebook,
            [In, Out] RASENTRYNAME[] entries,
            ref int bytes,
            ref int count);

        public static string[] GetActiveConnections()
        {
            int bytes = 0;
            int count = 0;
            int result = RasEnumConnections(null, ref bytes, ref count);

            if (count == 0 && result == 0)
            {
                return new string[0];
            }

            if (count <= 0 || (result != ErrorBufferTooSmall && result != ErrorInvalidSize))
            {
                throw new Win32Exception(result);
            }

            RASCONN[] connections = new RASCONN[count];
            int structSize = Marshal.SizeOf(typeof(RASCONN));
            for (int i = 0; i < connections.Length; i++)
            {
                connections[i].dwSize = (uint)structSize;
            }

            result = RasEnumConnections(connections, ref bytes, ref count);
            if (result != 0)
            {
                throw new Win32Exception(result);
            }

            List<string> names = new List<string>(count);
            for (int i = 0; i < count; i++)
            {
                if (!string.IsNullOrEmpty(connections[i].szEntryName))
                {
                    names.Add(connections[i].szEntryName);
                }
            }

            return names.ToArray();
        }

        public static bool IsConnected(string connectionName)
        {
            foreach (string name in GetActiveConnections())
            {
                if (string.Equals(name, connectionName, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }

            return false;
        }

        public static string[] GetPhonebookEntries()
        {
            int bytes = 0;
            int count = 0;
            int result = RasEnumEntries(null, null, null, ref bytes, ref count);

            if (count == 0 && result == 0)
            {
                return new string[0];
            }

            if (count <= 0 || result != ErrorBufferTooSmall)
            {
                throw new Win32Exception(result);
            }

            RASENTRYNAME[] entries = new RASENTRYNAME[count];
            int structSize = Marshal.SizeOf(typeof(RASENTRYNAME));
            for (int i = 0; i < entries.Length; i++)
            {
                entries[i].dwSize = (uint)structSize;
            }

            result = RasEnumEntries(null, null, entries, ref bytes, ref count);
            if (result != 0)
            {
                throw new Win32Exception(result);
            }

            List<string> names = new List<string>(count);
            for (int i = 0; i < count; i++)
            {
                if (!string.IsNullOrEmpty(entries[i].szEntryName))
                {
                    names.Add(entries[i].szEntryName);
                }
            }

            return names.ToArray();
        }
    }
}
