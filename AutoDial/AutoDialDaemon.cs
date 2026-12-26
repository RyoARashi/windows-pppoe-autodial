using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

namespace AutoDialDaemon
{
    [DataContract]
    internal sealed class FileSettings
    {
        [DataMember(Name = "schemaVersion")]
        public int? SchemaVersion { get; set; }

        [DataMember(Name = "connectionName")]
        public string ConnectionName { get; set; }

        [DataMember(Name = "username")]
        public string UserName { get; set; }

        [DataMember(Name = "passwordFile")]
        public string PasswordFile { get; set; }

        [DataMember(Name = "startupDelaySeconds")]
        public int? StartupDelaySeconds { get; set; }

        [DataMember(Name = "checkIntervalSeconds")]
        public int? CheckIntervalSeconds { get; set; }

        [DataMember(Name = "maxCheckIntervalSeconds")]
        public int? MaxCheckIntervalSeconds { get; set; }

        [DataMember(Name = "dialTimeoutSeconds")]
        public int? DialTimeoutSeconds { get; set; }

        [DataMember(Name = "retryDelaySeconds")]
        public int? RetryDelaySeconds { get; set; }

        [DataMember(Name = "maxRetryDelaySeconds")]
        public int? MaxRetryDelaySeconds { get; set; }

        [DataMember(Name = "logFile")]
        public string LogFile { get; set; }

        [DataMember(Name = "logMaxBytes")]
        public int? LogMaxBytes { get; set; }
    }

    internal sealed class Config
    {
        public string ConfigPath { get; private set; }
        public string ConnectionName { get; private set; }
        public string UserName { get; private set; }
        public string PasswordPath { get; private set; }
        public string LogPath { get; private set; }
        public int StartupDelaySeconds { get; private set; }
        public int CheckIntervalSeconds { get; private set; }
        public int MaxCheckIntervalSeconds { get; private set; }
        public int DialTimeoutSeconds { get; private set; }
        public int RetryDelaySeconds { get; private set; }
        public int MaxRetryDelaySeconds { get; private set; }
        public int LogMaxBytes { get; private set; }

        public static Config Load(string path)
        {
            string fullPath = Path.GetFullPath(path);
            if (!File.Exists(fullPath))
            {
                throw new FileNotFoundException("找不到配置文件。", fullPath);
            }

            FileSettings file;
            DataContractJsonSerializer serializer = new DataContractJsonSerializer(typeof(FileSettings));
            using (FileStream stream = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                file = serializer.ReadObject(stream) as FileSettings;
            }

            if (file == null)
            {
                throw new InvalidDataException("配置文件为空或格式不正确。");
            }

            string directory = Path.GetDirectoryName(fullPath);
            Config config = new Config();
            config.ConfigPath = fullPath;
            config.ConnectionName = RequireText(file.ConnectionName, "connectionName", 256);
            config.UserName = RequireText(file.UserName, "username", 256);
            config.PasswordPath = ResolvePath(directory, RequireText(file.PasswordFile, "passwordFile", 1024));
            config.LogPath = ResolvePath(directory, RequireText(file.LogFile, "logFile", 1024));
            config.StartupDelaySeconds = ReadInteger(file.StartupDelaySeconds, 2, "startupDelaySeconds", 0, 600);
            config.CheckIntervalSeconds = ReadInteger(file.CheckIntervalSeconds, 3, "checkIntervalSeconds", 1, 3600);
            config.MaxCheckIntervalSeconds = ReadInteger(file.MaxCheckIntervalSeconds, 30, "maxCheckIntervalSeconds", 1, 3600);
            config.DialTimeoutSeconds = ReadInteger(file.DialTimeoutSeconds, 45, "dialTimeoutSeconds", 5, 600);
            config.RetryDelaySeconds = ReadInteger(file.RetryDelaySeconds, 5, "retryDelaySeconds", 1, 3600);
            config.MaxRetryDelaySeconds = ReadInteger(file.MaxRetryDelaySeconds, 300, "maxRetryDelaySeconds", 1, 86400);
            config.LogMaxBytes = ReadInteger(file.LogMaxBytes, 1048576, "logMaxBytes", 65536, 104857600);

            if (config.MaxCheckIntervalSeconds < config.CheckIntervalSeconds)
            {
                throw new InvalidDataException("maxCheckIntervalSeconds 不能小于 checkIntervalSeconds。");
            }
            if (config.MaxRetryDelaySeconds < config.RetryDelaySeconds)
            {
                throw new InvalidDataException("maxRetryDelaySeconds 不能小于 retryDelaySeconds。");
            }

            return config;
        }

        private static string RequireText(string value, string name, int maximumLength)
        {
            if (string.IsNullOrWhiteSpace(value))
            {
                throw new InvalidDataException("配置项 " + name + " 不能为空。");
            }
            if (value.Length > maximumLength)
            {
                throw new InvalidDataException("配置项 " + name + " 太长。");
            }
            return value;
        }

        private static int ReadInteger(int? value, int defaultValue, string name, int minimum, int maximum)
        {
            int result = value.HasValue ? value.Value : defaultValue;
            if (result < minimum || result > maximum)
            {
                throw new InvalidDataException("配置项 " + name + " 必须在 " + minimum + " 到 " + maximum + " 之间。");
            }
            return result;
        }

        private static string ResolvePath(string baseDirectory, string path)
        {
            return Path.GetFullPath(Path.IsPathRooted(path) ? path : Path.Combine(baseDirectory, path));
        }
    }

    internal sealed class Logger
    {
        private readonly object sync = new object();
        private readonly UTF8Encoding utf8 = new UTF8Encoding(false);
        private string path;
        private int maximumBytes;

        public Logger(string path, int maximumBytes)
        {
            Configure(path, maximumBytes);
        }

        public void Configure(string newPath, int newMaximumBytes)
        {
            lock (sync)
            {
                path = newPath;
                maximumBytes = newMaximumBytes;
            }
        }

        public void Write(string level, string message)
        {
            try
            {
                lock (sync)
                {
                    string directory = Path.GetDirectoryName(path);
                    if (!string.IsNullOrEmpty(directory) && !Directory.Exists(directory))
                    {
                        Directory.CreateDirectory(directory);
                    }

                    if (File.Exists(path))
                    {
                        FileInfo file = new FileInfo(path);
                        if (file.Length >= maximumBytes)
                        {
                            File.Copy(path, path + ".old", true);
                            File.WriteAllText(path, string.Empty, utf8);
                        }
                    }

                    string cleanMessage = (message ?? string.Empty).Replace("\r", " ").Replace("\n", " ").Replace("\t", " ").Trim();
                    string line = string.Format(
                        CultureInfo.InvariantCulture,
                        "[{0}] [{1}] {2}{3}",
                        DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture),
                        level,
                        cleanMessage,
                        Environment.NewLine);
                    File.AppendAllText(path, line, utf8);
                }
            }
            catch
            {
                // 日志写入失败不能中断拨号或守护进程。
            }
        }
    }

    internal sealed class DialResult
    {
        public bool Success;
        public bool TimedOut;
        public int? ExitCode;
        public double Seconds;
        public string Output;
    }

    internal static class WindowsRas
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

        [DllImport("rasapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "RasEnumConnectionsW")]
        private static extern int RasEnumConnections(
            [In, Out] RASCONN[] connections,
            ref int bytes,
            ref int count);

        public static bool IsConnected(string connectionName)
        {
            int bytes = 0;
            int count = 0;
            int result = RasEnumConnections(null, ref bytes, ref count);

            if (count == 0 && result == 0)
            {
                return false;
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

            for (int i = 0; i < count; i++)
            {
                if (string.Equals(connections[i].szEntryName, connectionName, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }
    }

    internal static class Dialer
    {
        public static string ReadPassword(Config config)
        {
            if (!File.Exists(config.PasswordPath))
            {
                throw new FileNotFoundException("找不到加密密码文件，请重新安装。", config.PasswordPath);
            }

            byte[] encrypted = File.ReadAllBytes(config.PasswordPath);
            try
            {
                byte[] plain = ProtectedData.Unprotect(encrypted, null, DataProtectionScope.CurrentUser);
                try
                {
                    return Encoding.UTF8.GetString(plain);
                }
                finally
                {
                    Array.Clear(plain, 0, plain.Length);
                }
            }
            finally
            {
                Array.Clear(encrypted, 0, encrypted.Length);
            }
        }

        public static DialResult Dial(Config config)
        {
            string password = ReadPassword(config);
            string rasdialPath = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                @"System32\rasdial.exe");
            if (!File.Exists(rasdialPath))
            {
                throw new FileNotFoundException("找不到系统拨号程序。", rasdialPath);
            }

            ProcessStartInfo startInfo = new ProcessStartInfo();
            startInfo.FileName = rasdialPath;
            startInfo.Arguments = QuoteArgument(config.ConnectionName) + " " +
                                  QuoteArgument(config.UserName) + " " +
                                  QuoteArgument(password);
            startInfo.UseShellExecute = false;
            startInfo.CreateNoWindow = true;
            startInfo.WindowStyle = ProcessWindowStyle.Hidden;
            startInfo.RedirectStandardOutput = true;
            startInfo.RedirectStandardError = true;
            Encoding oemEncoding = Encoding.GetEncoding(CultureInfo.CurrentCulture.TextInfo.OEMCodePage);
            startInfo.StandardOutputEncoding = oemEncoding;
            startInfo.StandardErrorEncoding = oemEncoding;

            DialResult result = new DialResult();
            Stopwatch stopwatch = Stopwatch.StartNew();
            using (Process process = new Process())
            {
                process.StartInfo = startInfo;
                if (!process.Start())
                {
                    throw new InvalidOperationException("无法启动 rasdial.exe。");
                }

                if (!process.WaitForExit(config.DialTimeoutSeconds * 1000))
                {
                    result.TimedOut = true;
                    result.Output = "拨号超过 " + config.DialTimeoutSeconds + " 秒，已终止本次尝试。";
                    try
                    {
                        process.Kill();
                        process.WaitForExit(5000);
                    }
                    catch
                    {
                    }
                }
                else
                {
                    result.ExitCode = process.ExitCode;
                    result.Success = process.ExitCode == 0;
                    result.Output = (process.StandardOutput.ReadToEnd() + " " + process.StandardError.ReadToEnd()).Trim();
                }
            }

            stopwatch.Stop();
            result.Seconds = Math.Round(stopwatch.Elapsed.TotalSeconds, 1);
            password = null;
            return result;
        }

        private static string QuoteArgument(string value)
        {
            if (value == null)
            {
                value = string.Empty;
            }
            if (value.Length > 0 && !System.Text.RegularExpressions.Regex.IsMatch(value, "[\\s\"]"))
            {
                return value;
            }

            string escaped = System.Text.RegularExpressions.Regex.Replace(value, "(\\\\*)\"", "$1$1\\\"");
            escaped = System.Text.RegularExpressions.Regex.Replace(escaped, "(\\\\+)$", "$1$1");
            return "\"" + escaped + "\"";
        }

        public static bool IsAuthenticationOrPermanentFailure(int? exitCode)
        {
            return exitCode.HasValue && (exitCode.Value == 691 || exitCode.Value == 623);
        }
    }

    internal static class Program
    {
        private static int Main(string[] args)
        {
            bool once = false;
            string configPath = null;
            for (int i = 0; i < args.Length; i++)
            {
                if (string.Equals(args[i], "--once", StringComparison.OrdinalIgnoreCase))
                {
                    once = true;
                }
                else if (string.Equals(args[i], "--config", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    configPath = args[++i];
                }
            }

            string baseDirectory = AppDomain.CurrentDomain.BaseDirectory;
            if (string.IsNullOrEmpty(configPath))
            {
                configPath = Path.Combine(baseDirectory, "config.json");
            }

            Logger logger = new Logger(Path.Combine(baseDirectory, "autodial.log"), 1048576);
            try
            {
                Config config = Config.Load(configPath);
                logger.Configure(config.LogPath, config.LogMaxBytes);
                return Run(config, logger, once);
            }
            catch (Exception exception)
            {
                logger.Write("ERROR", "程序遇到无法恢复的错误：" + exception.Message);
                return 1;
            }
        }

        private static int Run(Config config, Logger logger, bool once)
        {
            string mutexSuffix = GetMutexSuffix(config.ConfigPath);
            using (Mutex mutex = new Mutex(false, "Local\\AutoDial-" + mutexSuffix))
            {
                bool hasMutex = false;
                try
                {
                    try
                    {
                        hasMutex = mutex.WaitOne(0);
                    }
                    catch (AbandonedMutexException)
                    {
                        hasMutex = true;
                    }

                    if (!hasMutex)
                    {
                        logger.Write("INFO", "已有一个拨号守护进程在运行，本次启动直接退出。");
                        return 0;
                    }

                    string pidPath = Path.Combine(Path.GetDirectoryName(config.ConfigPath), "autodial.pid");
                    UTF8Encoding utf8 = new UTF8Encoding(false);
                    int pid = Process.GetCurrentProcess().Id;
                    File.WriteAllText(pidPath, pid.ToString(CultureInfo.InvariantCulture), utf8);
                    logger.Write("INFO", "轻量拨号守护进程启动；连接=" + config.ConnectionName + "；PID=" + pid + "。");

                    try
                    {
                        return RunLoop(config, logger, once);
                    }
                    finally
                    {
                        try
                        {
                            if (File.Exists(pidPath) &&
                                string.Equals(File.ReadAllText(pidPath).Trim(), pid.ToString(CultureInfo.InvariantCulture), StringComparison.Ordinal))
                            {
                                File.Delete(pidPath);
                            }
                        }
                        catch
                        {
                        }
                    }
                }
                finally
                {
                    if (hasMutex)
                    {
                        try
                        {
                            mutex.ReleaseMutex();
                        }
                        catch
                        {
                        }
                    }
                }
            }
        }

        private static int RunLoop(Config config, Logger logger, bool once)
        {
            if (!once && config.StartupDelaySeconds > 0)
            {
                Thread.Sleep(config.StartupDelaySeconds * 1000);
            }

            bool wasConnected = false;
            int failures = 0;
            int currentCheckSeconds = config.CheckIntervalSeconds;
            while (true)
            {
                bool connected;
                try
                {
                    connected = WindowsRas.IsConnected(config.ConnectionName);
                }
                catch (Exception exception)
                {
                    logger.Write("ERROR", "读取拨号状态失败：" + exception.Message);
                    if (once)
                    {
                        return 1;
                    }
                    Thread.Sleep(config.MaxCheckIntervalSeconds * 1000);
                    continue;
                }

                if (connected)
                {
                    if (!wasConnected)
                    {
                        logger.Write("INFO", "连接「" + config.ConnectionName + "」当前在线。");
                        wasConnected = true;
                        failures = 0;
                        currentCheckSeconds = config.CheckIntervalSeconds;
                    }

                    if (once)
                    {
                        return 0;
                    }

                    Thread.Sleep(currentCheckSeconds * 1000);
                    long nextCheck = (long)currentCheckSeconds * 2;
                    currentCheckSeconds = (int)Math.Min(config.MaxCheckIntervalSeconds, nextCheck);
                    continue;
                }

                if (wasConnected)
                {
                    logger.Write("WARN", "检测到「" + config.ConnectionName + "」已断开，准备自动重拨。");
                    currentCheckSeconds = config.CheckIntervalSeconds;
                }
                else
                {
                    logger.Write("INFO", "「" + config.ConnectionName + "」未连接，准备拨号。");
                }
                wasConnected = false;

                DialResult result;
                try
                {
                    result = Dialer.Dial(config);
                }
                catch (Exception exception)
                {
                    result = new DialResult();
                    result.Output = exception.Message;
                }

                if (result.Success)
                {
                    logger.Write("INFO", "拨号命令执行成功，用时 " + result.Seconds.ToString("0.0", CultureInfo.InvariantCulture) + " 秒。");
                    failures = 0;
                    if (once)
                    {
                        return 0;
                    }

                    Thread.Sleep(1000);
                    continue;
                }

                failures = Math.Min(failures + 1, 20);
                int delay = CalculateRetryDelay(config, failures, Dialer.IsAuthenticationOrPermanentFailure(result.ExitCode));
                string exitDescription = result.ExitCode.HasValue
                    ? "退出码 " + result.ExitCode.Value
                    : (result.TimedOut ? "拨号超时" : "无退出码");
                string detail = result.Output ?? string.Empty;
                if (detail.Length > 500)
                {
                    detail = detail.Substring(0, 500) + "…";
                }

                logger.Write(
                    "ERROR",
                    "拨号失败（" + exitDescription + "，用时 " +
                    result.Seconds.ToString("0.0", CultureInfo.InvariantCulture) + " 秒）：" +
                    detail.Trim() + "；" + delay + " 秒后重试。");
                if (once)
                {
                    return 1;
                }

                Thread.Sleep(delay * 1000);
            }
        }

        private static int CalculateRetryDelay(Config config, int failures, bool authenticationOrPermanentFailure)
        {
            if (authenticationOrPermanentFailure)
            {
                return config.MaxRetryDelaySeconds;
            }

            long delay = config.RetryDelaySeconds;
            for (int i = 1; i < failures && delay < config.MaxRetryDelaySeconds; i++)
            {
                delay *= 2;
            }
            return (int)Math.Min(config.MaxRetryDelaySeconds, delay);
        }

        private static string GetMutexSuffix(string configPath)
        {
            using (SHA256 sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(Encoding.UTF8.GetBytes(configPath.ToLowerInvariant()));
                return BitConverter.ToString(hash).Replace("-", string.Empty).Substring(0, 16);
            }
        }
    }
}
