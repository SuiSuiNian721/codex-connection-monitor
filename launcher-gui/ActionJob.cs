using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace CodexMonitorGui
{
    public sealed class OutputLine
    {
        public string Text { get; set; }
        public bool IsError { get; set; }
    }

    // 后台线程只接收字符串；所有 WPF 控件由界面线程更新。
    public sealed class ActionJob : IDisposable
    {
        private readonly Process process;
        private readonly ConcurrentQueue<OutputLine> output = new ConcurrentQueue<OutputLine>();
        private readonly TaskCompletionSource<bool> outputClosed = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly TaskCompletionSource<bool> errorClosed = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly object outputGate = new object();
        private bool acceptingOutput = true;
        private int completed;
        private int exitCode;
        public bool IsCompleted { get { return Volatile.Read(ref completed) == 1; } }
        public int ExitCode { get { return exitCode; } }
        public int ProcessId { get { return process.Id; } }

        private ActionJob(Process child) { process = child; }

        public static ActionJob Start(string executable, string[] arguments, string workingDirectory)
        {
            var info = new ProcessStartInfo(executable);
            info.WorkingDirectory = workingDirectory;
            info.UseShellExecute = false;
            info.CreateNoWindow = true;
            info.WindowStyle = ProcessWindowStyle.Hidden;
            info.RedirectStandardOutput = true;
            info.RedirectStandardError = true;
            info.StandardOutputEncoding = new UTF8Encoding(false);
            info.StandardErrorEncoding = new UTF8Encoding(false);
            // 仅补齐本次后台操作的路径，使原脚本创建的监视器也能找到同一 PowerShell。
            info.EnvironmentVariables["PATH"] = System.IO.Path.GetDirectoryName(executable) + System.IO.Path.PathSeparator + (info.EnvironmentVariables["PATH"] ?? "");
            foreach (string argument in arguments) info.ArgumentList.Add(argument);
            var process = new Process();
            process.StartInfo = info;
            var job = new ActionJob(process);
            process.OutputDataReceived += delegate(object sender, DataReceivedEventArgs e) { job.Receive(e.Data, false); };
            process.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e) { job.Receive(e.Data, true); };
            try
            {
                if (!process.Start()) throw new InvalidOperationException("后台进程没有启动。");
                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                ThreadPool.QueueUserWorkItem(delegate(object state)
                {
                    try
                    {
                        // 有参重载只等待操作进程；无参重载还会等继承管道的后台应用退出。
                        while (!process.WaitForExit(Int32.MaxValue)) { }
                        job.exitCode = process.ExitCode;
                        // 正常输出等到 EOF；后台进程持有句柄时，只给末尾日志有限的收尾时间。
                        if (!Task.WhenAll(job.outputClosed.Task, job.errorClosed.Task).Wait(1500))
                        {
                            process.CancelOutputRead();
                            process.CancelErrorRead();
                        }
                    }
                    catch (Exception error)
                    {
                        job.Receive("无法读取操作结果：" + error.Message, true);
                        job.exitCode = 1;
                    }
                    finally
                    {
                        lock (job.outputGate) { job.acceptingOutput = false; }
                        Volatile.Write(ref job.completed, 1);
                    }
                });
                return job;
            }
            catch { process.Dispose(); throw; }
        }

        private void Receive(string text, bool error)
        {
            if (text == null)
            {
                (error ? errorClosed : outputClosed).TrySetResult(true);
                return;
            }
            if (text.Length == 0) return;
            if (text.Length > 4096) text = text.Substring(0, 4096) + "…";
            lock (outputGate)
            {
                if (!acceptingOutput) return;
                output.Enqueue(new OutputLine { Text = text, IsError = error });
                OutputLine ignored;
                while (output.Count > 160) output.TryDequeue(out ignored);
            }
        }

        public OutputLine[] DrainOutput()
        {
            var lines = new List<OutputLine>();
            OutputLine line;
            while (output.TryDequeue(out line)) lines.Add(line);
            return lines.ToArray();
        }

        public void Dispose()
        {
            // 观察者不结束应用或后台工作；运行中的输出接收由 GUI 保留至自然退出。
            if (IsCompleted) process.Dispose();
        }
    }
}
