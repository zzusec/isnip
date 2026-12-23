using System.Collections.Concurrent;
using System.Security.Cryptography;

namespace iSnip.Core.Imaging;

public sealed record SavedFileFingerprint(
    long ByteLength,
    long CreationTimeUtcTicks,
    long LastWriteTimeUtcTicks,
    byte[] Sha256Hash);

/// <summary>
/// Tracks per-path save task generations and exact content/metadata fingerprints so background
/// PNG optimization never overwrites files edited, replaced, deleted, or recreated by the user,
/// and concurrent saves to the same destination never clobber each other's staging files.
/// </summary>
public sealed class OutputFileOwnershipTracker
{
    private static readonly StringComparer PathComparer = OperatingSystem.IsWindows()
        ? StringComparer.OrdinalIgnoreCase
        : StringComparer.Ordinal;

    private readonly ConcurrentDictionary<string, object> _pathLocks = new(PathComparer);
    private readonly Dictionary<string, long> _generations = new(PathComparer);

    public static OutputFileOwnershipTracker Shared { get; } = new();

    private static string NormalizeKey(string path) => Path.GetFullPath(path);

    private object GetPathLock(string normalizedPath) => _pathLocks.GetOrAdd(normalizedPath, _ => new object());

    /// <summary>
    /// Writes initial image bytes to a private same-directory staging file and atomically commits to <paramref name="targetPath"/>,
    /// preserving any pre-existing file if disk write fails, and returns the ownership token + fingerprint.
    /// </summary>
    public (long Generation, SavedFileFingerprint Fingerprint) WriteInitialBytesAtomically(string targetPath, byte[] bytes)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(targetPath);
        ArgumentNullException.ThrowIfNull(bytes);
        if (bytes.Length == 0)
            throw new InvalidOperationException("Refusing to write empty image payload.");

        var fullPath = NormalizeKey(targetPath);
        var dir = Path.GetDirectoryName(fullPath);
        if (!string.IsNullOrEmpty(dir))
            Directory.CreateDirectory(dir);

        var gate = GetPathLock(fullPath);
        lock (gate)
        {
            var stagePath = Path.Combine(
                dir ?? ".",
                $".{Path.GetFileName(fullPath)}.{Guid.NewGuid():N}.isnip-save.tmp");

            try
            {
                using (var fs = new FileStream(stagePath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, FileOptions.WriteThrough))
                {
                    fs.Write(bytes, 0, bytes.Length);
                    fs.Flush(flushToDisk: true);
                }

                CommitStagingFileToTarget(stagePath, fullPath, requireExistingTarget: false);

                var nextGen = _generations.TryGetValue(fullPath, out var cur) ? cur + 1 : 1;
                _generations[fullPath] = nextGen;

                var info = new FileInfo(fullPath);
                var sha = SHA256.HashData(bytes);
                var fp = new SavedFileFingerprint(
                    info.Length,
                    info.CreationTimeUtc.Ticks,
                    info.LastWriteTimeUtc.Ticks,
                    sha);
                return (nextGen, fp);
            }
            finally
            {
                TryDeleteQuietly(stagePath);
            }
        }
    }

    /// <summary>
    /// Atomically replaces <paramref name="targetPath"/> with <paramref name="compressedBytes"/> ONLY if:
    /// 1) No newer save task has targeted <paramref name="targetPath"/> (<paramref name="expectedGeneration"/> still current),
    /// 2) <paramref name="targetPath"/> still exists (never resurrects deleted files), and
    /// 3) Its size, creation timestamp, write timestamp, and SHA-256 content digest still match <paramref name="expectedFingerprint"/>.
    /// </summary>
    public bool TryCommitCompressedIfOwned(
        string targetPath,
        long expectedGeneration,
        SavedFileFingerprint expectedFingerprint,
        byte[] compressedBytes,
        Func<byte[], bool>? validator = null)
    {
        if (string.IsNullOrWhiteSpace(targetPath) || compressedBytes is not { Length: > 0 })
            return false;
        if (validator != null && !validator(compressedBytes))
            return false;

        var fullPath = NormalizeKey(targetPath);
        var dir = Path.GetDirectoryName(fullPath);
        if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir))
            return false;

        // Fast pre-check before touching disk if superseded or deleted
        var gate = GetPathLock(fullPath);
        lock (gate)
        {
            if (!_generations.TryGetValue(fullPath, out var curGen) || curGen != expectedGeneration)
                return false;
            if (!File.Exists(fullPath))
                return false;
        }

        // Write compressed staging file outside the lock so concurrent reads aren't delayed,
        // using a GUID-unique hidden filename so concurrent tasks never collide.
        var stagePath = Path.Combine(
            dir,
            $".{Path.GetFileName(fullPath)}.{Guid.NewGuid():N}.isnip-opt.tmp");

        try
        {
            using (var fs = new FileStream(stagePath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, FileOptions.WriteThrough))
            {
                fs.Write(compressedBytes, 0, compressedBytes.Length);
                fs.Flush(flushToDisk: true);
            }

            lock (gate)
            {
                if (!_generations.TryGetValue(fullPath, out var curGen) || curGen != expectedGeneration)
                    return false;

                if (!MatchesExistingUnmodifiedTarget(fullPath, expectedFingerprint))
                    return false;

                CommitStagingFileToTarget(stagePath, fullPath, requireExistingTarget: true);
                return true;
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            TryDeleteQuietly(stagePath);
        }
    }

    private static bool MatchesExistingUnmodifiedTarget(string fullPath, SavedFileFingerprint expected)
    {
        try
        {
            var info = new FileInfo(fullPath);
            if (!info.Exists || info.Attributes.HasFlag(FileAttributes.ReparsePoint))
                return false;
            if (info.Length != expected.ByteLength)
                return false;
            if (info.CreationTimeUtc.Ticks != expected.CreationTimeUtcTicks)
                return false;
            if (info.LastWriteTimeUtc.Ticks != expected.LastWriteTimeUtcTicks)
                return false;

            using var stream = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (stream.Length != expected.ByteLength)
                return false;
            var currentHash = SHA256.HashData(stream);
            return CryptographicOperations.FixedTimeEquals(currentHash, expected.Sha256Hash);
        }
        catch
        {
            return false;
        }
    }

    private static void CommitStagingFileToTarget(string stagePath, string fullPath, bool requireExistingTarget)
    {
        if (File.Exists(fullPath))
        {
            try
            {
                // File.Replace fails if destination was deleted and atomically swaps without leaving gaps
                File.Replace(stagePath, fullPath, destinationBackupFileName: null, ignoreMetadataErrors: true);
                return;
            }
            catch (PlatformNotSupportedException)
            {
                if (requireExistingTarget && !File.Exists(fullPath))
                    throw new FileNotFoundException("Target file was removed before commit.", fullPath);
                File.Move(stagePath, fullPath, overwrite: true);
                return;
            }
        }

        if (requireExistingTarget)
            throw new FileNotFoundException("Target file was removed before commit.", fullPath);

        File.Move(stagePath, fullPath, overwrite: false);
    }

    private static void TryDeleteQuietly(string path)
    {
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch { }
    }
}

/// <summary>
/// Generation + OS clipboard sequence number tracker preventing delayed background PNG compression
/// from overwriting newer clipboard content (text, files, or subsequent screenshots).
/// </summary>
public sealed class ClipboardOwnershipTracker
{
    public const string GenerationDataFormat = "iSnip.ClipboardGeneration";

    private readonly object _lock = new();
    private readonly Func<uint> _getSequenceNumber;
    private long _latestGeneration;
    private long _ownedGeneration;
    private uint _ownedSequenceNumber;
    private bool _hasOwnership;

    public ClipboardOwnershipTracker(Func<uint> getSequenceNumber)
    {
        _getSequenceNumber = getSequenceNumber ?? throw new ArgumentNullException(nameof(getSequenceNumber));
    }

    public long BeginCopySession()
    {
        lock (_lock)
        {
            _latestGeneration++;
            _hasOwnership = false;
            return _latestGeneration;
        }
    }

    public void ConfirmInitialClipboardWrite(long generation)
    {
        lock (_lock)
        {
            if (generation != _latestGeneration) return;
            _ownedGeneration = generation;
            _ownedSequenceNumber = _getSequenceNumber();
            _hasOwnership = true;
        }
    }

    public void ClearOwnership()
    {
        lock (_lock)
        {
            _latestGeneration++;
            _ownedGeneration = 0;
            _ownedSequenceNumber = 0;
            _hasOwnership = false;
        }
    }

    public bool CanUpgrade(long taskGeneration, long? currentMarkerGeneration = null)
    {
        lock (_lock)
        {
            if (!_hasOwnership || taskGeneration != _latestGeneration || taskGeneration != _ownedGeneration)
                return false;
            if (_getSequenceNumber() != _ownedSequenceNumber)
            {
                _hasOwnership = false;
                return false;
            }
            if (currentMarkerGeneration.HasValue && currentMarkerGeneration.Value != taskGeneration)
            {
                _hasOwnership = false;
                return false;
            }
            return true;
        }
    }

    public bool TryUpgradeIfOwned(
        long taskGeneration,
        Func<long?>? readMarkerGeneration,
        Action<long> applyCompressedClipboard)
    {
        lock (_lock)
        {
            var marker = readMarkerGeneration?.Invoke();
            if (!CanUpgrade(taskGeneration, marker))
                return false;

            applyCompressedClipboard(taskGeneration);
            _ownedSequenceNumber = _getSequenceNumber();
            return true;
        }
    }
}
