using System.Diagnostics;
using System.IO;
using MergePool.Ipc.Client;
using MergePool.Ipc.Protocol;

namespace MergePool.Ui.Services;

/// <summary>
/// The UI's link to the service. It reconnects on its own, because the service is restarted by
/// every upgrade and the UI must simply carry on afterwards.
/// </summary>
public sealed class ServiceConnection : IAsyncDisposable
{
    /// <summary>
    /// How long a service that is not answering is treated as one that is still coming up.
    /// </summary>
    /// <remarks>
    /// The window and the service start together — at sign-in, and at the end of an install — and
    /// the service has a configuration to read and pools to mount before it listens. For that
    /// first moment "not running, start it yourself from an Administrator PowerShell" is both
    /// alarming and wrong, so it is held back until it is actually true.
    /// </remarks>
    private static readonly TimeSpan ComingUp = TimeSpan.FromSeconds(12);

    /// <summary>
    /// Short on purpose: the window retries on its own every two seconds, so a connect that waits
    /// longer than that only delays the retry and leaves the window with nothing to show. A pipe
    /// on this machine answers in milliseconds when anything is listening.
    /// </summary>
    private static readonly TimeSpan ConnectWithin = TimeSpan.FromSeconds(2);

    private readonly SemaphoreSlim _mutex = new(1, 1);
    private readonly string _pipeName;
    private readonly Stopwatch _failingFor = new();

    private IpcClient? _client;

    public ServiceConnection(string pipeName = "MergePool.Engine") => _pipeName = pipeName;

    /// <summary>
    /// Whether this window has ever reached the service. The difference matters in what the user
    /// is told: a connection that was there and went is an upgrade restarting the service, while
    /// one that was never there is a service that is not running.
    /// </summary>
    public bool EverConnected { get; private set; }

    public HelloResult? Handshake { get; private set; }

    public bool IsConnected => _client?.IsConnected == true;

    /// <summary>Last connection problem, for the UI to show instead of failing silently.</summary>
    public string? LastError { get; private set; }

    public bool Supports(string capability) => _client?.Supports(capability) == true;

    public async Task<bool> EnsureConnectedAsync(CancellationToken cancellationToken)
    {
        if (IsConnected)
        {
            return true;
        }

        await _mutex.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (IsConnected)
            {
                return true;
            }

            if (_client is not null)
            {
                await _client.DisposeAsync().ConfigureAwait(false);
            }

            _client = new IpcClient(new IpcClientOptions
            {
                PipeName = _pipeName,
                ClientName = "MergePool.Ui",
                ConnectTimeout = ConnectWithin,
            });

            Handshake = await _client.ConnectAsync(cancellationToken).ConfigureAwait(false);
            LastError = null;
            EverConnected = true;
            _failingFor.Reset();
            return true;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // The window is closing, or handing over to a newer version of itself. That is not a
            // connection problem and must not be reported as one — it used to leave "the service is
            // not running" on screen on the way out.
            throw;
        }
        catch (Exception exception) when (exception is IOException or TimeoutException or OperationCanceledException or UnauthorizedAccessException)
        {
            LastError = WhyNotConnected();
            Handshake = null;
            return false;
        }
        finally
        {
            _mutex.Release();
        }
    }

    /// <summary>
    /// What to tell the user about a service that is not answering, which depends entirely on how
    /// long it has not been answering for. Only once it is past being slow to start does this
    /// become the instruction to go and start it.
    /// </summary>
    private string WhyNotConnected()
    {
        if (!_failingFor.IsRunning)
        {
            _failingFor.Restart();
        }

        if (_failingFor.Elapsed < ComingUp)
        {
            return EverConnected
                ? "Reconnecting to the MergePool service — it is restarting, which is what an "
                  + "update does. Your pools come back with it."
                : "Connecting to the MergePool service…";
        }

        // Past the grace period this is a service that genuinely is not there, and starting a
        // stopped service needs an elevated shell, so say exactly how.
        return EverConnected
            ? "Lost the connection to the MergePool service and it has not come back. Check it "
              + "with: Get-Service MergePool — and start it from an Administrator PowerShell "
              + "with: Start-Service MergePool"
            : "The MergePool service is not running or cannot be reached. "
              + "Start it from an Administrator PowerShell with: Start-Service MergePool";
    }

    /// <summary>
    /// Calls the service, reconnecting once if the connection died. Returns <c>null</c> when the
    /// service is unreachable, so callers show stale data rather than crashing.
    /// </summary>
    public async Task<TResult?> TryInvokeAsync<TResult>(
        string method,
        object? payload = null,
        CancellationToken cancellationToken = default)
        where TResult : class, new()
    {
        for (var attempt = 0; attempt < 2; attempt++)
        {
            if (!await EnsureConnectedAsync(cancellationToken).ConfigureAwait(false))
            {
                return null;
            }

            try
            {
                return await _client!.InvokeAsync<TResult>(method, payload, cancellationToken).ConfigureAwait(false);
            }
            catch (IpcException exception)
            {
                LastError = string.IsNullOrWhiteSpace(exception.Error.Detail)
                    ? exception.Message
                    : $"{exception.Message} ({exception.Error.Detail})";
                return null;
            }
            catch (Exception exception) when (exception is IOException or InvalidDataException or ObjectDisposedException)
            {
                // The service went away, most likely an upgrade. Drop the client and try once more.
                LastError = "Lost the connection to the MergePool service; reconnecting.";
                await ResetAsync().ConfigureAwait(false);
            }
        }

        return null;
    }

    /// <summary>Like <see cref="TryInvokeAsync{T}"/> but surfaces the service's error to the caller.</summary>
    public async Task<TResult> InvokeAsync<TResult>(
        string method,
        object? payload = null,
        CancellationToken cancellationToken = default)
        where TResult : class, new()
    {
        if (!await EnsureConnectedAsync(cancellationToken).ConfigureAwait(false))
        {
            throw new IOException(LastError ?? "The MergePool service is not reachable.");
        }

        return await _client!.InvokeAsync<TResult>(method, payload, cancellationToken).ConfigureAwait(false);
    }

    private async Task ResetAsync()
    {
        if (_client is not null)
        {
            await _client.DisposeAsync().ConfigureAwait(false);
            _client = null;
        }

        Handshake = null;
    }

    public async ValueTask DisposeAsync()
    {
        await ResetAsync().ConfigureAwait(false);
        _mutex.Dispose();
    }
}
