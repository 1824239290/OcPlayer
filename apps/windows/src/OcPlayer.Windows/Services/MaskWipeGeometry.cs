using System.Numerics;

namespace OcPlayer.Windows.Services;

/// <summary>
/// Four-edge wipe sweep direction (matches macOS <c>MaskWipeDirection</c>).
/// </summary>
internal enum MaskWipeDirection
{
    RightToLeft,
    LeftToRight,
    BottomToTop,
    TopToBottom
}

/// <summary>
/// Layer semantic role during a complementary mask wipe.
/// </summary>
internal enum MaskWipePhaseRole
{
    /// <summary>Outgoing page: progress = 0 fully visible -> progress = 1 fully erased.</summary>
    Outgoing,
    /// <summary>Incoming page: progress = 0 fully hidden -> progress = 1 fully revealed.</summary>
    Incoming
}

/// <summary>
/// Linear mask gradient stop along the normalized wipe axis [0, 1].
/// </summary>
internal readonly record struct MaskWipeStop(double Opacity, double Location);

/// <summary>
/// Absolute DIP endpoints for a <see cref="Microsoft.UI.Composition.CompositionLinearGradientBrush"/>
/// whose ramp spans the soft feather band from solid to transparent.
/// </summary>
internal readonly record struct MaskWipeBand(Vector2 StartPoint, Vector2 EndPoint);

/// <summary>
/// Pure complementary soft-feathered mask wipe geometry shared with tests.
/// Matches macOS <c>MaskWipeGeometry</c>: zero translation, zero scale, and
/// <c>alpha_outgoing(u) + alpha_incoming(u) == 1</c> at every point.
/// </summary>
internal static class MaskWipeGeometry
{
    public const double DefaultFeatherWidth = 44;

    public static readonly MaskWipeDirection[] AllDirections =
    [
        MaskWipeDirection.RightToLeft,
        MaskWipeDirection.LeftToRight,
        MaskWipeDirection.BottomToTop,
        MaskWipeDirection.TopToBottom
    ];

    public static double Span(MaskWipeDirection direction, double width, double height) => direction switch
    {
        MaskWipeDirection.RightToLeft or MaskWipeDirection.LeftToRight => width,
        _ => height
    };

    public static MaskWipeDirection RandomExcluding(MaskWipeDirection? previous, Random? random = null)
    {
        Span<MaskWipeDirection> candidates = stackalloc MaskWipeDirection[4];
        var count = 0;
        foreach (var direction in AllDirections)
        {
            if (direction != previous) candidates[count++] = direction;
        }
        if (count == 0) return MaskWipeDirection.RightToLeft;
        var rng = random ?? Random.Shared;
        return candidates[rng.Next(count)];
    }

    public static MaskWipeStop[] Stops(double progress, MaskWipePhaseRole role, double span, double featherWidth)
    {
        var p = Math.Clamp(progress, 0, 1);
        var s = Math.Max(span, 1);
        var f = Math.Clamp(featherWidth, 0, s * 0.25);

        // Soft feather band [bandStart, bandEnd] (width f) sweeps from start edge to end edge:
        // - p = 0: [-f, 0] (incoming all 0, outgoing all 1)
        // - p = 1: [s, s + f] (incoming all 1, outgoing all 0)
        var bandStart = -f + p * (s + f);
        var bandEnd = bandStart + f;

        MaskWipeStop[] incomingStops;
        if (f <= 0.0001)
        {
            var split = Math.Clamp(bandStart / s, 0, 1);
            if (split <= 0)
            {
                incomingStops = [new(0, 0), new(0, 1)];
            }
            else if (split >= 1)
            {
                incomingStops = [new(1, 0), new(1, 1)];
            }
            else
            {
                incomingStops = [new(1, 0), new(1, split), new(0, split), new(0, 1)];
            }
        }
        else
        {
            var alpha0 = Math.Clamp(bandEnd / f, 0, 1);
            var alpha1 = Math.Clamp((bandEnd - s) / f, 0, 1);
            var built = new List<MaskWipeStop>(4) { new(alpha0, 0) };
            if (bandStart > 0 && bandStart < s) built.Add(new(1, bandStart / s));
            if (bandEnd > 0 && bandEnd < s) built.Add(new(0, bandEnd / s));
            built.Add(new(alpha1, 1));
            incomingStops = built.ToArray();
        }

        if (role == MaskWipePhaseRole.Incoming) return incomingStops;
        var outgoingStops = new MaskWipeStop[incomingStops.Length];
        for (var i = 0; i < incomingStops.Length; i++)
            outgoingStops[i] = new(1 - incomingStops[i].Opacity, incomingStops[i].Location);
        return outgoingStops;
    }

    public static MaskWipeBand BandEndpoints(
        MaskWipeDirection direction,
        double width,
        double height,
        double featherWidth,
        double progress)
    {
        var w = Math.Max(width, 1);
        var h = Math.Max(height, 1);
        var s = Math.Max(Span(direction, w, h), 1);
        var f = Math.Clamp(featherWidth, 0, s * 0.25);
        var effectiveFeather = Math.Max(f, 0.001);
        var p = Math.Clamp(progress, 0, 1);
        var bandStart = -effectiveFeather + p * (s + effectiveFeather);
        var bandEnd = bandStart + effectiveFeather;

        return direction switch
        {
            MaskWipeDirection.RightToLeft => new(new((float)(w - bandStart), 0), new((float)(w - bandEnd), 0)),
            MaskWipeDirection.LeftToRight => new(new((float)bandStart, 0), new((float)bandEnd, 0)),
            MaskWipeDirection.BottomToTop => new(new(0, (float)(h - bandStart)), new(0, (float)(h - bandEnd))),
            _ => new(new(0, (float)bandStart), new(0, (float)bandEnd))
        };
    }

    public static double EvaluateBandAlpha(MaskWipeBand band, Vector2 point, MaskWipePhaseRole role)
    {
        var delta = band.EndPoint - band.StartPoint;
        var lengthSquared = Vector2.Dot(delta, delta);
        if (lengthSquared <= 1e-9f) return role == MaskWipePhaseRole.Incoming ? 1 : 0;
        var t = Math.Clamp(Vector2.Dot(point - band.StartPoint, delta) / lengthSquared, 0, 1);
        return role == MaskWipePhaseRole.Incoming ? 1 - t : t;
    }
}

/// <summary>
/// Shared random direction picker avoiding two consecutive transitions from the same edge.
/// </summary>
internal sealed class MaskWipeDirectionPicker(Random? random = null)
{
    public MaskWipeDirection? LastDirection { get; private set; }

    public MaskWipeDirection Next()
    {
        var picked = MaskWipeGeometry.RandomExcluding(LastDirection, random);
        LastDirection = picked;
        return picked;
    }
}
