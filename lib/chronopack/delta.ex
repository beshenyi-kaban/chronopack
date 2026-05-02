defmodule Chronopack.Delta do
  @moduledoc """
  Delta encoding for monotonically increasing integer sequences.

  Compresses sequences of timestamps (or other increasing integers) by storing
  the first value followed by zigzag-encoded differences between consecutive
  values. This is particularly effective for regular time-series data where
  inter-sample intervals are small and consistent.

  ## Zigzag Encoding

  Zigzag encoding maps signed integers to unsigned integers so that small
  absolute values (both positive and negative) produce small encoded values:

      0  → 0
      1  → 2
     -1  → 1
      2  → 4
     -2  → 3
      n  → 2n       (for n >= 0)
      n  → -2n - 1  (for n < 0)

  This allows variable-length encoding schemes to represent small deltas
  efficiently without a separate sign bit.
  """

  use Bitwise

  @type timestamp :: non_neg_integer()
  @type zigzag :: non_neg_integer()

  @doc """
  Encodes a list of monotonically increasing integers as a first value plus
  a list of zigzag-encoded deltas.

  Returns `{first_value, [zigzag_delta]}` where each delta is the zigzag-encoded
  difference between consecutive values.

  ## Examples

      iex> Chronopack.Delta.encode([100, 200, 300, 400])
      {100, [zigzag(100), zigzag(100), zigzag(100)]}

      iex> Chronopack.Delta.encode([1000])
      {1000, []}
  """
  @spec encode([timestamp()]) :: {timestamp(), [zigzag()]}
  def encode([]), do: {0, []}
  def encode([first]), do: {first, []}

  def encode([first | rest]) do
    # Compute zigzag-encoded deltas between consecutive timestamps.
    # The accumulator tracks the previous value so we can compute each delta.
    {deltas, _} =
      Enum.map_reduce(rest, first, fn x, prev ->
        {zigzag_encode(x - prev), prev}
      end)

    {first, deltas}
  end

  @doc """
  Reconstructs the original integer sequence from a first value and a list of
  zigzag-encoded deltas.

  This is the inverse of `encode/1`.

  ## Examples

      iex> Chronopack.Delta.decode(100, [zigzag(100), zigzag(100)])
      [100, 200, 300]

      iex> Chronopack.Delta.decode(42, [])
      [42]
  """
  @spec decode(timestamp(), [zigzag()]) :: [timestamp()]
  def decode(first, []), do: [first]

  def decode(first, deltas) do
    # Reconstruct the sequence by accumulating decoded deltas onto a running sum.
    # Each zigzag-decoded delta is added to the previous reconstructed value.
    {values, _} =
      Enum.map_reduce(deltas, first, fn zz, prev ->
        current = prev + zigzag_decode(zz)
        {current, current}
      end)

    [first | values]
  end

  @doc """
  Zigzag-encodes a signed integer to an unsigned integer.

  Maps negative numbers and positive numbers into non-negative integers
  in a way that preserves small absolute values as small encoded values.

  ## Examples

      iex> Chronopack.Delta.zigzag_encode(0)
      0
      iex> Chronopack.Delta.zigzag_encode(1)
      2
      iex> Chronopack.Delta.zigzag_encode(-1)
      1
      iex> Chronopack.Delta.zigzag_encode(2147483647)
      4294967294
  """
  @spec zigzag_encode(integer()) :: zigzag()
  def zigzag_encode(n) when is_integer(n) do
    bxor(n * 2, asr(n, 63))
  end

  @doc """
  Zigzag-decodes an unsigned integer back to a signed integer.

  This is the inverse of `zigzag_encode/1`.

  ## Examples

      iex> Chronopack.Delta.zigzag_decode(0)
      0
      iex> Chronopack.Delta.zigzag_decode(2)
      1
      iex> Chronopack.Delta.zigzag_decode(1)
      -1
      iex> Chronopack.Delta.zigzag_decode(4294967294)
      2147483647
  """
  @spec zigzag_decode(zigzag()) :: integer()
  def zigzag_decode(n) when is_integer(n) and n >= 0 do
    bxor(bsr(n, 1), -(band(n, 1)))
  end

  # Arithmetic shift right — preserves the sign bit, unlike `bsr` which is logical.
  # Used in zigzag encoding to produce the sign mask from the MSB.
  # For n >= 0 this returns 0; for n < 0 this returns -1 (all bits set).
  @spec asr(integer(), non_neg_integer()) :: integer()
  defp asr(n, bits) when n >= 0, do: bsr(n, bits)
  defp asr(n, bits), do: bnot(bsr(bnot(n), bits))
end
