using System.IO;
using System.Text.RegularExpressions;
using Xunit;

namespace MergePool.Packaging.Tests;

/// <summary>
/// Guards the ordering rule that Inno Setup enforces at run time and nothing enforces at compile
/// time: a constant Setup has not decided on yet cannot be expanded.
/// </summary>
/// <remarks>
/// <para><c>{app}</c> is initialized once Setup has settled on an install directory, which is after
/// <c>InitializeWizard</c> has run. Expanding it before then is not a warning — it is
/// <c>Internal error: An attempt was made to expand the "app" constant before it was
/// initialized</c>, raised out of <c>InitializeWizard</c>, which Setup treats as fatal and reports
/// before it draws its first page. It cannot be worked around from the command line: <c>/DIR=</c>
/// sets the directory Setup will offer, not the constant, and <c>InitializeWizard</c> still runs
/// first — so every install, silent or interactive, dies the same way.</para>
/// <para>MergePool shipped that for several versions: <c>InitializeWizard</c> asked which version
/// was already installed, the registry answer was missing on a machine with no uninstall entry, and
/// the filesystem fallback expanded <c>{app}</c>. Inno Setup compiles that script happily, so CI was
/// green all the way to the release.</para>
/// </remarks>
public sealed class InstallerScriptTests
{
    /// <summary>Constants Setup decides on during the wizard, so they do not exist before it.</summary>
    private static readonly string[] NotYetInitialized = ["{app}", "{group}"];

    /// <summary>Event functions Inno Setup calls before the directory page has been through.</summary>
    private static readonly string[] BeforeTheWizardRuns = ["InitializeSetup", "InitializeWizard"];

    [Fact]
    public void NothingReachableFromStartupExpandsAConstantSetupHasNotDecidedYet()
    {
        var routines = Routines();
        var offences = new List<string>();

        foreach (var entryPoint in BeforeTheWizardRuns.Where(routines.ContainsKey))
        {
            foreach (var reachable in Reachable(entryPoint, routines))
            {
                foreach (var constant in NotYetInitialized.Where(constant =>
                             routines[reachable].Contains(constant, StringComparison.Ordinal)))
                {
                    offences.Add(
                        $"{constant} is expanded in {reachable}, which {entryPoint} reaches. "
                        + $"Setup has not initialized {constant} that early, so this is a fatal "
                        + "error on every install.");
                }
            }
        }

        Assert.True(offences.Count == 0, string.Join(Environment.NewLine, offences.Distinct()));
    }

    /// <summary>
    /// The fix only holds while the early path has another way to find an install. If this stops
    /// being read, the version check is back to guessing — or back to <c>{app}</c>.
    /// </summary>
    [Fact]
    public void TheEarlyPathFindsAnExistingInstallThroughTheRegistry()
    {
        var routines = Routines();
        var reachable = Reachable("InitializeWizard", routines);

        Assert.Contains(
            "InstallLocation",
            string.Concat(reachable.Select(routine => routines[routine])));
    }

    [Fact]
    public void PascalCodeUsesLineCommentsOnly()
    {
        // A { } comment ends at the first }, which in this script is nearly always inside a {app}
        // or {#AppVersion} — so the comment swallows live code. Line comments cannot do that.
        var braced = Regex.Matches(CodeSection(), @"^\s*\{[^#$}]", RegexOptions.Multiline);

        Assert.True(
            braced.Count == 0,
            "A Pascal { } comment in [Code] ends at the first } — which here is part of a constant — "
            + "and silently comments out the code after it. Use // instead.");
    }

    /// <summary>The [Code] section with its line comments removed, so prose is not mistaken for code.</summary>
    private static string CodeSection()
    {
        var script = File.ReadAllText(RepositoryRoot.File("installer", "MergePool.iss"));
        var code = script.IndexOf("[Code]", StringComparison.Ordinal);

        Assert.True(code >= 0, "MergePool.iss has no [Code] section.");

        return script[(code + "[Code]".Length)..];
    }

    private static string WithoutComments(string pascal) =>
        string.Join(
            '\n',
            pascal.Split('\n').Select(line =>
            {
                var comment = line.IndexOf("//", StringComparison.Ordinal);
                return comment < 0 ? line : line[..comment];
            }));

    /// <summary>Every routine in [Code], by name, with its body.</summary>
    private static Dictionary<string, string> Routines()
    {
        var code = WithoutComments(CodeSection());

        var starts = Regex.Matches(
            code,
            @"^\s*(?:function|procedure)\s+(?<name>[A-Za-z_][A-Za-z0-9_]*)",
            RegexOptions.Multiline);

        var routines = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        for (var index = 0; index < starts.Count; index++)
        {
            var start = starts[index].Index;
            var end = index + 1 < starts.Count ? starts[index + 1].Index : code.Length;

            routines[starts[index].Groups["name"].Value] = code[start..end];
        }

        Assert.True(routines.Count > 0, "No functions or procedures found in [Code].");

        return routines;
    }

    /// <summary>
    /// <paramref name="entryPoint"/> and everything it can call, directly or not. Any identifier in
    /// a body that names a routine counts as a call, which over-reports rather than under-reports —
    /// the right way round for a guard.
    /// </summary>
    private static HashSet<string> Reachable(string entryPoint, Dictionary<string, string> routines)
    {
        var reached = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var pending = new Queue<string>([entryPoint]);

        while (pending.Count > 0)
        {
            var routine = pending.Dequeue();

            if (!routines.ContainsKey(routine) || !reached.Add(routine))
            {
                continue;
            }

            foreach (var identifier in Regex.Matches(routines[routine], @"[A-Za-z_][A-Za-z0-9_]*")
                         .Select(match => match.Value)
                         .Where(routines.ContainsKey))
            {
                pending.Enqueue(identifier);
            }
        }

        return reached;
    }
}
