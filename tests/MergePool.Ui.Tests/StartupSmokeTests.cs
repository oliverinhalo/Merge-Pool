using System.Collections;
using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Threading;
using MergePool.Ui.ViewModels;
using MergePool.Ui.Views;
using Xunit;

namespace MergePool.Ui.Tests;

/// <summary>
/// Starts the window the way MergePool.exe does and checks that it comes up.
/// </summary>
/// <remarks>
/// <para>MergePool 0.12.0 and 0.13.0 both shipped a window that crashed on every launch, on a
/// duplicate implicit <c>ToolTip</c> style in <c>Themes/Theme.xaml</c>. Nothing caught it: the
/// resource dictionaries are BAML, so the compiler is happy, and CI built the UI project but never
/// loaded a single dictionary out of it. This does, and it fails in CI if that ever happens
/// again.</para>
/// <para>WPF allows one <see cref="Application"/> per process, so everything a single application
/// instance can prove is proven here, in order: App.xaml parses, every merged dictionary loads,
/// every resource in them can be realised, MainWindow.xaml parses against those resources, and the
/// window actually appears. All of it on one STA thread with a dispatcher, which is what
/// <c>Main</c> gives the real application.</para>
/// </remarks>
[SupportedOSPlatform("windows")]
public sealed class StartupSmokeTests
{
    [Fact]
    public void TheWindowStarts()
    {
        var failure = OnStaThread(() =>
        {
            var app = new App();

            // This is the call that threw for two releases: it parses App.xaml and, with it, every
            // dictionary App.xaml merges.
            app.InitializeComponent();

            // A dictionary's contents are deferred, so loading one is not the same as being able to
            // use it. Touching every value realises each resource and resolves its StaticResource
            // references — the other way a dictionary can be broken while the build is green.
            foreach (var dictionary in Dictionaries(app.Resources))
            {
                foreach (DictionaryEntry entry in dictionary)
                {
                    Assert.NotNull(entry.Value);
                }
            }

            // No service is running under the test, which is the point: the window has to come up
            // regardless and say so, not wait for a pipe that will never answer.
            var window = new MainWindow { DataContext = new MainViewModel() };
            window.Show();

            // Let WPF lay the window out and render it, as it would with a message loop running.
            Pump(app.Dispatcher);

            Assert.True(window.IsLoaded, "The window was built but never loaded.");
            Assert.True(window.IsVisible, "The window loaded but is not on screen.");

            window.Close();
            Pump(app.Dispatcher);
        });

        Assert.True(
            failure is null,
            "The window did not start — this is what a user sees as \"MergePool does not open\":"
            + Environment.NewLine + failure);
    }

    private static IEnumerable<ResourceDictionary> Dictionaries(ResourceDictionary dictionary)
    {
        yield return dictionary;

        foreach (var merged in dictionary.MergedDictionaries)
        {
            foreach (var nested in Dictionaries(merged))
            {
                yield return nested;
            }
        }
    }

    /// <summary>Runs the dispatcher until it has nothing left to do, the way a message loop would.</summary>
    private static void Pump(Dispatcher dispatcher)
    {
        var frame = new DispatcherFrame();

        dispatcher.BeginInvoke(DispatcherPriority.ContextIdle, () => frame.Continue = false);
        Dispatcher.PushFrame(frame);
    }

    /// <summary>
    /// WPF needs an STA thread with a dispatcher. Returns whatever went wrong, so the failure is
    /// reported by the test rather than lost on a thread nobody is watching.
    /// </summary>
    private static Exception? OnStaThread(Action action)
    {
        Exception? failure = null;

        var thread = new Thread(() =>
        {
            try
            {
                action();
            }
            catch (Exception exception)
            {
                failure = exception;
            }
        });

        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();

        Assert.True(thread.Join(TimeSpan.FromMinutes(2)), "The window did not finish starting.");

        return failure;
    }
}
