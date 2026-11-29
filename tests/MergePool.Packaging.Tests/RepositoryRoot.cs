using System.IO;

namespace MergePool.Packaging.Tests;

/// <summary>
/// Finds the repository in the tree above the test binary. These tests read the shipped sources
/// rather than compiled output, because what breaks is text parsed at runtime.
/// </summary>
internal static class RepositoryRoot
{
    public static string Path { get; } = Find();

    public static string File(params string[] parts) =>
        System.IO.Path.Combine([Path, .. parts]);

    private static string Find()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);

        while (directory is not null)
        {
            if (System.IO.File.Exists(System.IO.Path.Combine(directory.FullName, "MergePool.sln")))
            {
                return directory.FullName;
            }

            directory = directory.Parent;
        }

        throw new DirectoryNotFoundException(
            $"No MergePool.sln above {AppContext.BaseDirectory}; the tests cannot find the repository.");
    }
}
