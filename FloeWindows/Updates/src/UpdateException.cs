namespace Floe.Windows.Updates;

/// <summary>Base exception for every update-system failure.</summary>
public class UpdateException : Exception
{
    public UpdateException(string message) : base(message)
    {
    }

    public UpdateException(string message, Exception inner) : base(message, inner)
    {
    }
}

/// <summary>The signed feed envelope failed verification or schema checks.</summary>
public sealed class FeedVerificationException : UpdateException
{
    public FeedVerificationException(string message) : base(message)
    {
    }

    public FeedVerificationException(string message, Exception inner) : base(message, inner)
    {
    }
}

/// <summary>A downloaded artifact did not match the signed size or SHA-256.</summary>
public sealed class PayloadIntegrityException : UpdateException
{
    public PayloadIntegrityException(string message) : base(message)
    {
    }

    public PayloadIntegrityException(string message, Exception inner) : base(message, inner)
    {
    }
}

/// <summary>The local installation layout is missing or inconsistent.</summary>
public sealed class InstallLayoutException : UpdateException
{
    public InstallLayoutException(string message) : base(message)
    {
    }

    public InstallLayoutException(string message, Exception inner) : base(message, inner)
    {
    }
}
