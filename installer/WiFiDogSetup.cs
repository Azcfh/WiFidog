using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: AssemblyTitle("WiFi Dog Setup")]
[assembly: AssemblyProduct("WiFi Dog")]
[assembly: AssemblyDescription("WiFi Dog installer / updater")]
[assembly: AssemblyVersion("1.0.1.0")]
[assembly: AssemblyFileVersion("1.0.1.0")]

namespace WiFiDogSetup
{
    internal static class Program
    {
        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [STAThread]
        private static void Main(string[] args)
        {
            try { SetProcessDPIAware(); } catch { }

            string dir = null;
            string zip = null;
            bool silent = false;

            for (int i = 0; i < args.Length; i++)
            {
                if (args[i] == "--silent") silent = true;
                else if (args[i] == "--dir" && i + 1 < args.Length) dir = args[++i];
                else if (args[i] == "--zip" && i + 1 < args.Length) zip = args[++i];
            }

            if (silent)
            {
                try { Console.OutputEncoding = System.Text.Encoding.UTF8; } catch { }
                try
                {
                    Installer.Install(dir ?? Installer.DefaultInstallDir, zip, null);
                    Environment.Exit(0);
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine(ex.ToString());
                    Environment.Exit(1);
                }
                return;
            }

            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new SetupForm());
        }
    }

    internal static class Installer
    {
        private const string MainZip = "https://github.com/Azcfh/WiFidog/archive/refs/heads/main.zip";
        private const string MasterZip = "https://github.com/Azcfh/WiFidog/archive/refs/heads/master.zip";

        private static readonly string[] KeepFiles =
        {
            "wifi-auto.config.json",
            "wifi-auto.log",
            "wifi-auto.log.old"
        };

        public static string DefaultInstallDir
        {
            get
            {
                return Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "WiFiDog");
            }
        }

        public static void Install(string targetDir, string localZip, Action<string> progress)
        {
            if (string.IsNullOrEmpty(targetDir)) throw new ArgumentException("安装路径不能为空。");
            targetDir = Path.GetFullPath(targetDir);
            Directory.CreateDirectory(targetDir);

            string tempRoot = Path.Combine(Path.GetTempPath(), "WiFiDogSetup_" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(tempRoot);
            string zipPath = localZip;

            try
            {
                if (string.IsNullOrEmpty(zipPath))
                {
                    zipPath = Path.Combine(tempRoot, "repo.zip");
                    Report(progress, "正在从 GitHub 下载最新代码...");
                    DownloadWithFallback(zipPath);
                }

                Report(progress, "正在解压...");
                string extractDir = Path.Combine(tempRoot, "extract");
                Directory.CreateDirectory(extractDir);
                ZipFile.ExtractToDirectory(zipPath, extractDir);

                string sourceDir = FindSourceDir(extractDir);
                if (sourceDir == null)
                    throw new InvalidOperationException("压缩包里找不到 WiFi-Auto.bat，可能下载的不是项目源码。");

                Report(progress, "正在安装到 " + targetDir + " ...");
                CopyProject(sourceDir, targetDir);

                Report(progress, "安装完成。");
            }
            finally
            {
                TryDelete(tempRoot);
            }
        }

        private static void DownloadWithFallback(string dest)
        {
            try { ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12; } catch { }

            string[] urls =
            {
                Environment.GetEnvironmentVariable("WIFIDOG_ZIP_URL"),
                MainZip,
                MasterZip
            };

            Exception last = null;
            foreach (string url in urls)
            {
                if (string.IsNullOrEmpty(url)) continue;
                try
                {
                    HttpWebRequest request = (HttpWebRequest)WebRequest.Create(url);
                    request.UserAgent = "WiFiDogSetup/1.0";
                    request.Timeout = 60000;
                    request.ReadWriteTimeout = 60000;
                    request.AllowAutoRedirect = true;

                    using (WebResponse response = request.GetResponse())
                    using (Stream input = response.GetResponseStream())
                    using (FileStream output = File.Create(dest))
                    {
                        byte[] buffer = new byte[81920];
                        int read;
                        while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
                        {
                            output.Write(buffer, 0, read);
                        }
                    }
                    if (new FileInfo(dest).Length > 0)
                    {
                        if (!IsZipFile(dest))
                        {
                            TryDelete(dest);
                            throw new InvalidOperationException("下载到的不是 ZIP 文件，仓库可能还是空的，或分支不存在。");
                        }
                        return;
                    }
                }
                catch (Exception ex)
                {
                    last = ex;
                    TryDelete(dest);
                }
            }

            string detail = last != null ? "\n" + last.Message : "";
            throw new InvalidOperationException(
                "下载失败。请确认仓库里已经有代码，并且网络可以访问 GitHub。" + detail);
        }

        private static bool IsZipFile(string path)
        {
            using (FileStream stream = File.OpenRead(path))
            {
                int first = stream.ReadByte();
                int second = stream.ReadByte();
                return first == 0x50 && second == 0x4B;
            }
        }

        private static string FindSourceDir(string root)
        {
            string[] dirs = Directory.GetDirectories(root);
            if (dirs.Length == 1) return dirs[0];
            if (File.Exists(Path.Combine(root, "WiFi-Auto.bat"))) return root;

            foreach (string d in dirs)
            {
                if (File.Exists(Path.Combine(d, "WiFi-Auto.bat"))) return d;
            }
            return null;
        }

        private static void CopyProject(string sourceDir, string targetDir)
        {
            HashSet<string> keep = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string name in KeepFiles) keep.Add(name);

            foreach (string file in Directory.GetFiles(sourceDir, "*", SearchOption.AllDirectories))
            {
                string rel = file.Substring(sourceDir.Length).TrimStart(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                string relDir = Path.GetDirectoryName(rel);
                if (!string.IsNullOrEmpty(relDir))
                {
                    Directory.CreateDirectory(Path.Combine(targetDir, relDir));
                }

                // 更新时保留用户自己的配置和日志
                if (keep.Contains(Path.GetFileName(rel))) continue;

                File.Copy(file, Path.Combine(targetDir, rel), true);
            }
        }

        public static void CreateShortcut(string targetDir)
        {
            string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            string lnk = Path.Combine(desktop, "WiFi Dog.lnk");
            string bat = Path.Combine(targetDir, "WiFi-Auto.bat");

            object shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
            object shortcut = shell.GetType().InvokeMember(
                "CreateShortcut",
                BindingFlags.InvokeMethod,
                null,
                shell,
                new object[] { lnk });

            Type type = shortcut.GetType();
            type.InvokeMember("TargetPath", BindingFlags.SetProperty, null, shortcut, new object[] { bat });
            type.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, shortcut, new object[] { targetDir });
            type.InvokeMember("IconLocation", BindingFlags.SetProperty, null, shortcut, new object[] { bat + ",0" });
            type.InvokeMember("Description", BindingFlags.SetProperty, null, shortcut, new object[] { "Wi-Fi 自动切换" });
            type.InvokeMember("Save", BindingFlags.InvokeMethod, null, shortcut, null);
        }

        public static void Launch(string targetDir)
        {
            string bat = Path.Combine(targetDir, "WiFi-Auto.bat");
            if (!File.Exists(bat)) throw new FileNotFoundException("找不到 WiFi-Auto.bat。", bat);

            Process.Start(new ProcessStartInfo
            {
                FileName = bat,
                WorkingDirectory = targetDir,
                UseShellExecute = true
            });
        }

        private static void Report(Action<string> progress, string message)
        {
            if (progress != null) progress(message);
        }

        private static void TryDelete(string dir)
        {
            try { if (Directory.Exists(dir)) Directory.Delete(dir, true); } catch { }
        }
    }

    internal sealed class SetupForm : Form
    {
        private readonly TextBox txtPath;
        private readonly Button btnBrowse;
        private readonly Button btnInstall;
        private readonly CheckBox chkShortcut;
        private readonly CheckBox chkLaunch;
        private readonly Label lblStatus;
        private readonly ProgressBar bar;

        public SetupForm()
        {
            Text = "WiFi Dog 安装器";
            ClientSize = new Size(500, 245);
            StartPosition = FormStartPosition.CenterScreen;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            Font = new Font("Microsoft YaHei UI", 9F);

            Label lblPath = new Label();
            lblPath.Text = "安装位置：";
            lblPath.AutoSize = true;
            lblPath.Location = new Point(16, 24);
            Controls.Add(lblPath);

            txtPath = new TextBox();
            txtPath.Location = new Point(100, 21);
            txtPath.Size = new Size(290, 24);
            txtPath.Text = Installer.DefaultInstallDir;
            txtPath.SelectionStart = 0;
            txtPath.SelectionLength = 0;
            Controls.Add(txtPath);

            btnBrowse = new Button();
            btnBrowse.Text = "浏览...";
            btnBrowse.Location = new Point(398, 19);
            btnBrowse.Size = new Size(86, 28);
            btnBrowse.Click += delegate
            {
                using (FolderBrowserDialog dialog = new FolderBrowserDialog())
                {
                    dialog.Description = "选择 WiFi Dog 安装目录";
                    if (Directory.Exists(txtPath.Text)) dialog.SelectedPath = txtPath.Text;
                    if (dialog.ShowDialog(this) == DialogResult.OK) txtPath.Text = dialog.SelectedPath;
                }
            };
            Controls.Add(btnBrowse);

            chkShortcut = new CheckBox();
            chkShortcut.Text = "创建桌面快捷方式";
            chkShortcut.AutoSize = true;
            chkShortcut.Checked = true;
            chkShortcut.Location = new Point(16, 58);
            Controls.Add(chkShortcut);

            chkLaunch = new CheckBox();
            chkLaunch.Text = "安装后启动";
            chkLaunch.AutoSize = true;
            chkLaunch.Checked = true;
            chkLaunch.Location = new Point(210, 58);
            Controls.Add(chkLaunch);

            Label lblHint = new Label();
            lblHint.Text = "从 GitHub 下载源码；更新时保留配置和日志。";
            lblHint.AutoSize = false;
            lblHint.Location = new Point(16, 88);
            lblHint.Size = new Size(468, 20);
            lblHint.ForeColor = Color.Gray;
            Controls.Add(lblHint);

            btnInstall = new Button();
            btnInstall.Text = "安装 / 更新";
            btnInstall.Location = new Point(16, 114);
            btnInstall.Size = new Size(120, 32);
            btnInstall.Click += new EventHandler(btnInstall_Click);
            Controls.Add(btnInstall);

            lblStatus = new Label();
            lblStatus.Text = "准备就绪。";
            lblStatus.AutoSize = false;
            lblStatus.Location = new Point(16, 158);
            lblStatus.Size = new Size(468, 22);
            Controls.Add(lblStatus);

            bar = new ProgressBar();
            bar.Location = new Point(16, 184);
            bar.Size = new Size(468, 18);
            bar.Style = ProgressBarStyle.Blocks;
            Controls.Add(bar);

            AcceptButton = btnInstall;
        }

        private async void btnInstall_Click(object sender, EventArgs e)
        {
            string targetDir = txtPath.Text.Trim();
            if (targetDir.Length == 0)
            {
                MessageBox.Show(this, "请填写安装路径。", "WiFi Dog", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            btnInstall.Enabled = false;
            btnBrowse.Enabled = false;
            txtPath.Enabled = false;
            chkShortcut.Enabled = false;
            chkLaunch.Enabled = false;
            bar.Style = ProgressBarStyle.Marquee;
            bar.MarqueeAnimationSpeed = 30;

            try
            {
                Action<string> progress = delegate(string message)
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        try { BeginInvoke(new Action(delegate { lblStatus.Text = message; })); }
                        catch { }
                    }
                };

                await Task.Run(delegate { Installer.Install(targetDir, null, progress); });

                if (chkShortcut.Checked)
                {
                    try { Installer.CreateShortcut(targetDir); }
                    catch (Exception ex) { progress("快捷方式创建失败：" + ex.Message); }
                }

                lblStatus.Text = "安装完成：" + targetDir;
                bar.Style = ProgressBarStyle.Blocks;
                bar.Value = bar.Maximum;

                if (chkLaunch.Checked)
                {
                    try { Installer.Launch(targetDir); }
                    catch (Exception ex) { MessageBox.Show(this, "启动失败：" + ex.Message, "WiFi Dog", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
                }

                MessageBox.Show(this, "安装完成。\n\n" + targetDir, "WiFi Dog", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
            catch (Exception ex)
            {
                lblStatus.Text = "安装失败。";
                bar.Style = ProgressBarStyle.Blocks;
                bar.Value = 0;
                MessageBox.Show(this, "安装失败：\n\n" + ex.Message, "WiFi Dog", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            finally
            {
                btnInstall.Enabled = true;
                btnBrowse.Enabled = true;
                txtPath.Enabled = true;
                chkShortcut.Enabled = true;
                chkLaunch.Enabled = true;
                if (bar.Style == ProgressBarStyle.Marquee)
                {
                    bar.Style = ProgressBarStyle.Blocks;
                    bar.Value = 0;
                }
            }
        }
    }
}
