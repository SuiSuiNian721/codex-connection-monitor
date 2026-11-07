using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows.Forms;

namespace CodexMonitorGui
{
    public static class Bootstrap
    {
        [STAThread]
        public static int Main()
        {
            try
            {
                string root = Path.GetFullPath(AppDomain.CurrentDomain.BaseDirectory);
                string script = Path.Combine(root, "Start-CodexLauncherGui.ps1");
                if (!File.Exists(script)) throw new FileNotFoundException("缺少图形界面文件，请把启动器完整解压后再打开。", script);
                string powershell = FindPowerShell();
                if (powershell == null) throw new FileNotFoundException("未找到 PowerShell 7。请先安装 PowerShell 7，再打开启动器。");
                string diagnostic;
                int result = RunHost(CreateStartInfo(root, powershell), out diagnostic);
                if (result != 0)
                {
                    string message = "图形启动器未能正常运行，退出码：" + result + "。\n请核对 PowerShell 的错误信息、文件来源及脚本签名。\n";
                    if (!String.IsNullOrWhiteSpace(diagnostic)) message += "\n" + diagnostic;
                    throw new InvalidOperationException(message);
                }
                return 0;
            }
            catch (Exception error)
            {
                MessageBox.Show(error.Message, "Codex 启动与检测", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return 1;
            }
        }

        public static string FindPowerShell()
        {
            foreach (string entry in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
            {
                string directory = entry.Trim().Trim('"');
                try
                {
                    if (!Path.IsPathRooted(directory)) continue;
                    string candidate = Path.Combine(directory, "pwsh.exe");
                    if (File.Exists(candidate)) return Path.GetFullPath(candidate);
                }
                catch (ArgumentException) { }
                catch (NotSupportedException) { }
            }
            foreach (string directory in new string[] { Environment.GetEnvironmentVariable("ProgramW6432"), Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles) })
            {
                if (String.IsNullOrEmpty(directory)) continue;
                string candidate = Path.Combine(directory, "PowerShell", "7", "pwsh.exe");
                if (File.Exists(candidate)) return candidate;
            }
            // Codex 本机运行时已提供的 PowerShell，不依赖工具临时注入的 PATH。
            string bundled = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".cache", "codex-runtimes", "codex-primary-runtime", "dependencies", "native", "powershell", "pwsh.exe");
            if (File.Exists(bundled)) return bundled;
            return null;
        }

        public static ProcessStartInfo CreateStartInfo(string root, string powershell)
        {
            string[] arguments = new string[] { "-NoLogo", "-NoProfile", "-STA", "-File", Path.Combine(root, "Start-CodexLauncherGui.ps1") };
            var quoted = new List<string>();
            foreach (string argument in arguments) quoted.Add(QuoteArgument(argument));
            var info = new ProcessStartInfo(powershell);
            info.Arguments = String.Join(" ", quoted.ToArray());
            info.WorkingDirectory = root;
            info.UseShellExecute = false;
            info.CreateNoWindow = true;
            info.WindowStyle = ProcessWindowStyle.Hidden;
            return info;
        }

        public static int RunHost(ProcessStartInfo info, out string diagnostic)
        {
            info.RedirectStandardOutput = true;
            info.RedirectStandardError = true;
            info.StandardOutputEncoding = new UTF8Encoding(false);
            info.StandardErrorEncoding = new UTF8Encoding(false);
            var messages = new StringBuilder();
            var gate = new object();
            DataReceivedEventHandler receive = delegate(object sender, DataReceivedEventArgs args)
            {
                if (String.IsNullOrEmpty(args.Data)) return;
                lock (gate)
                {
                    messages.AppendLine(args.Data);
                    if (messages.Length > 8192) messages.Remove(0, messages.Length - 8192);
                }
            };
            using (var process = new Process())
            {
                process.StartInfo = info;
                process.OutputDataReceived += receive;
                process.ErrorDataReceived += receive;
                if (!process.Start()) throw new InvalidOperationException("图形启动器没有启动，请稍后重试。");
                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                // 保留宿主的输出接收至自然退出，策略阻止脚本时也能显示具体原因。
                process.WaitForExit();
                lock (gate) { diagnostic = messages.ToString().Trim(); }
                return process.ExitCode;
            }
        }

        public static string QuoteArgument(string value)
        {
            var result = new StringBuilder("\"");
            int slashes = 0;
            foreach (char character in value)
            {
                if (character == '\\') { slashes++; continue; }
                if (character == '"') result.Append('\\', slashes * 2 + 1).Append('"');
                else result.Append('\\', slashes).Append(character);
                slashes = 0;
            }
            return result.Append('\\', slashes * 2).Append('"').ToString();
        }
    }
}
