using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;

namespace Gua.App;

public partial class App : Application
{
    private MainWindow? _window;

    public App()
    {
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
            WriteCrashLog("AppDomain.UnhandledException", e.ExceptionObject as Exception ?? new Exception(e.ExceptionObject?.ToString()));
        TaskScheduler.UnobservedTaskException += (_, e) =>
            WriteCrashLog("TaskScheduler.UnobservedTaskException", e.Exception);

        InitializeComponent();

        UnhandledException += (_, e) =>
        {
            WriteCrashLog("Application.UnhandledException", e.Exception);
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            _window = new MainWindow();
            _window.Activate();
        }
        catch (Exception ex)
        {
            WriteCrashLog("OnLaunched", ex);
            ShowFatalStartupDialog();
            Exit();
        }
    }

    private static void WriteCrashLog(string source, Exception? ex)
    {
        try
        {
            var dir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Gua");
            Directory.CreateDirectory(dir);
            var logPath = Path.Combine(dir, "crash.log");
            var entry = $"[{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss zzz}] {source}{Environment.NewLine}{ex}{Environment.NewLine}{Environment.NewLine}";
            File.AppendAllText(logPath, entry);
        }
        catch
        {
            // Ignore secondary logging errors during crash handling
        }
    }

    private static void ShowFatalStartupDialog()
    {
        try
        {
            _ = MessageBoxW(
                nint.Zero,
                "应用启动失败，请尝试重新安装最新版本。",
                "Gua",
                0x00000010u); // MB_ICONERROR
        }
        catch
        {
            // Ignore dialog errors
        }
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBoxW(nint hWnd, string text, string caption, uint type);
}
