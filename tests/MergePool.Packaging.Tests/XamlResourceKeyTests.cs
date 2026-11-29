using System.IO;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;
using Xunit;

namespace MergePool.Packaging.Tests;

/// <summary>
/// A resource dictionary cannot hold the same key twice. WPF does not report that at build time —
/// the dictionary is BAML, and the duplicate is only rejected when it is loaded, which is while
/// <c>App.InitializeComponent</c> is running, before any of MergePool's own code. The result is
/// <c>XamlParseException: Set property 'ResourceDictionary.DeferrableContent' threw an exception</c>
/// wrapping <c>ArgumentException: Item has already been added</c>, and a window that never appears.
/// </summary>
/// <remarks>
/// MergePool shipped exactly that: two implicit <c>ToolTip</c> styles in <c>Themes/Theme.xaml</c>,
/// which took the window down on every launch. The build was green and the installer was green, so
/// this test exists to make that class of mistake fail in CI on every platform instead.
/// </remarks>
public sealed class XamlResourceKeyTests
{
    private static readonly XNamespace Xaml = "http://schemas.microsoft.com/winfx/2006/xaml";

    [Fact]
    public void NoResourceDictionaryDeclaresTheSameKeyTwice()
    {
        var offences = new List<string>();

        foreach (var file in XamlFiles())
        {
            var document = XDocument.Load(file, LoadOptions.SetLineInfo);

            foreach (var scope in document.Descendants().Where(IsResourceScope))
            {
                var seen = new Dictionary<string, XElement>(StringComparer.Ordinal);

                foreach (var resource in scope.Elements().Where(IsResource))
                {
                    if (KeyOf(resource) is not { } key)
                    {
                        continue;
                    }

                    if (seen.TryGetValue(key, out var first))
                    {
                        offences.Add(
                            $"{Relative(file)}: <{scope.Name.LocalName}> declares {key} twice — "
                            + $"line {Line(first)} and line {Line(resource)}.");
                        continue;
                    }

                    seen.Add(key, resource);
                }
            }
        }

        Assert.True(
            offences.Count == 0,
            "A resource dictionary declares the same key twice, which throws while the dictionary is "
            + "loaded and takes the window down before it opens:" + Environment.NewLine
            + string.Join(Environment.NewLine, offences));
    }

    /// <summary>
    /// A merged dictionary that is not there fails the same way and at the same moment, so the
    /// sources are checked while we are in here.
    /// </summary>
    [Fact]
    public void EveryMergedDictionarySourceExists()
    {
        var missing = new List<string>();

        foreach (var file in XamlFiles())
        {
            var folder = Path.GetDirectoryName(file)!;

            foreach (var source in XDocument.Load(file).Descendants()
                         .Where(element => element.Name.LocalName == "ResourceDictionary")
                         .Select(element => (string?)element.Attribute("Source"))
                         .Where(source => !string.IsNullOrWhiteSpace(source)))
            {
                // Project-relative in this repository; pack:// URIs would need resolving differently.
                var resolved = Path.Combine(folder, source!.Replace('/', Path.DirectorySeparatorChar));

                if (!File.Exists(resolved) && !File.Exists(Path.Combine(UiProject, source!.Replace('/', Path.DirectorySeparatorChar))))
                {
                    missing.Add($"{Relative(file)} merges {source}, which is not in the project.");
                }
            }
        }

        Assert.True(missing.Count == 0, string.Join(Environment.NewLine, missing));
    }

    /// <summary>
    /// A <c>pack://application:,,,/</c> URI with no assembly in it resolves against whichever
    /// assembly happens to be the entry point. That is MergePool.exe when the window runs for real,
    /// so it works — and anything else when the same XAML is loaded from somewhere that is not
    /// MergePool.exe, such as a test host, where it throws "Cannot locate resource" while the
    /// window is being built. Naming the assembly costs nothing and resolves the same either way.
    /// </summary>
    [Fact]
    public void EveryPackUriNamesItsAssembly()
    {
        var unqualified = new List<string>();

        foreach (var file in XamlFiles())
        {
            var lines = File.ReadAllLines(file);

            for (var line = 0; line < lines.Length; line++)
            {
                foreach (var match in PackUri.Matches(lines[line]).Where(match =>
                             !match.Groups["path"].Value.Contains(";component/", StringComparison.OrdinalIgnoreCase)))
                {
                    unqualified.Add(
                        $"{Relative(file)}:{line + 1} — {match.Value} does not name the assembly "
                        + "it comes from; use pack://application:,,,/MergePool;component/… instead.");
                }
            }
        }

        Assert.True(unqualified.Count == 0, string.Join(Environment.NewLine, unqualified));
    }

    private static readonly Regex PackUri = new(
        @"pack://application:,,,/(?<path>[^""'>\s]*)",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static string UiProject => RepositoryRoot.File("src", "MergePool.Ui");

    private static IEnumerable<string> XamlFiles() =>
        Directory.EnumerateFiles(RepositoryRoot.File("src"), "*.xaml", SearchOption.AllDirectories)
            .OrderBy(path => path, StringComparer.Ordinal);

    /// <summary>A dictionary: either the element itself or a <c>Something.Resources</c> property.</summary>
    private static bool IsResourceScope(XElement element) =>
        element.Name.LocalName == "ResourceDictionary"
        || element.Name.LocalName.EndsWith(".Resources", StringComparison.Ordinal);

    /// <summary>
    /// Property elements of the dictionary itself hold no resources — the merged list is the one
    /// that matters here, and keys repeated *across* merged dictionaries are legal: the last one
    /// wins. Only a single dictionary holding a key twice is the error.
    /// </summary>
    private static bool IsResource(XElement element) =>
        !element.Name.LocalName.StartsWith("ResourceDictionary.", StringComparison.Ordinal);

    /// <summary>
    /// What the dictionary will key this resource under: its <c>x:Key</c>, or, for a style or
    /// template without one, the type it applies to. <c>TargetType="ToolTip"</c> and
    /// <c>TargetType="{x:Type ToolTip}"</c> are the same key.
    /// </summary>
    private static string? KeyOf(XElement resource)
    {
        if ((string?)resource.Attribute(Xaml + "Key") is { Length: > 0 } key)
        {
            return $"key '{key}'";
        }

        if ((string?)resource.Attribute("TargetType") is not { Length: > 0 } targetType)
        {
            return null;
        }

        targetType = targetType.Trim();

        if (targetType.StartsWith('{'))
        {
            // {x:Type ToolTip} — the type name is the last word inside the braces.
            targetType = targetType.Trim('{', '}').Split(' ', StringSplitOptions.RemoveEmptyEntries)[^1];
        }

        // Strip an xmlns prefix: the key is the type, however it was spelled.
        var colon = targetType.LastIndexOf(':');
        var type = colon >= 0 ? targetType[(colon + 1)..] : targetType;

        return $"an implicit {resource.Name.LocalName} for {type}";
    }

    private static int Line(XElement element) => ((IXmlLineInfo)element).LineNumber;

    private static string Relative(string file) =>
        Path.GetRelativePath(RepositoryRoot.Path, file).Replace('\\', '/');
}
