defmodule Chronopack do
  @moduledoc """
  High-performance time-series data compression using delta encoding and
  Gorilla XOR float compression.

  Chronopack compresses lists of `{timestamp_ms, float_value}` pairs into a
  compact binary format. It is designed for sensor data, metrics, and other
  time-series workloads where:

  - Timestamps increase monotonically (usually at regular intervals)
  - Float values change slowly between consecutive samples

  Under these conditions, Chronopack typically achieves 65–80% size reduction
  compared to storing raw 16-byte `{int64, float64}` pairs.

  ## Quick Start

      data = [
        {1_700_000_000_000, 23.5},
        {1_700_000_001_000, 23.7},
        {1_700_000_002_000, 23.6},
        {1_700_000_003_000, 23.9}
      ]

      {:ok, compressed} = Chronopack.compress(data)
      {:ok, decompressed} = Chronopack.decompress(compressed)
      # decompressed == data

  ## Streaming

  For large datasets, use `compress_stream/2` to avoid loading everything into
  memory at once:

      sensor_stream
      |> Chronopack.compress_stream(block_size: 256)
      |> Stream.each(&write_to_disk/1)
      |> Stream.run()

  ## Block Format

  Data is organized into blocks of 128 points (configurable via `:block_size`).
  Each block is independently decompressible and includes a CRC-32 checksum.
  See `Chronopack.Block` for the detailed binary format specification.
  """

  alias Chronopack.Compressor

  @type point :: {non_neg_integer(), float()}
  @type compressed :: binary()
  @type reason :: atom() | String.t()

  @doc """
  Compresses a list of `{timestamp_ms, float_value}` tuples into a binary.

  Returns `{:ok, compressed_binary}` on success. The binary is self-contained
  and can be stored or transmitted independently.

  Returns `{:error, reason}` if the input is invalid or an encoding error occurs.

  ## Options

    * `:block_size` - number of points per block (default: `128`).
      Larger blocks compress better; smaller blocks allow finer-grained
      random access.

  ## Examples

      iex> Chronopack.compress([{1_000_000, 1.5}, {1_001_000, 1.6}])
      {:ok, <<...>>}

      iex> Chronopack.compress([])
      {:ok, <<>>}

      iex> Chronopack.compress("not a list")
      {:error, :invalid_input}
  """
  @spec compress([point()], keyword()) :: {:ok, compressed()} | {:error, reason()}
  def compress(data, opts \\ [])

  def compress([], _opts), do: {:ok, <<>>}

  def compress(data, opts) when is_list(data) do
    with :ok <- validate_points(data) do
      Compressor.compress(data, opts)
    end
  end

  def compress(_, _), do: {:error, :invalid_input}

  @doc """
  Decompresses a binary produced by `compress/2` back into a list of points.

  Returns `{:ok, [{timestamp_ms, float_value}]}` on success.
  Returns `{:error, reason}` if the binary is malformed, truncated, or
  fails checksum verification.

  ## Examples

      iex> {:ok, compressed} = Chronopack.compress(data)
      iex> Chronopack.decompress(compressed)
      {:ok, data}

      iex> Chronopack.decompress(<<0, 0, 0>>)
      {:error, :truncated_header}
  """
  @spec decompress(compressed()) :: {:ok, [point()]} | {:error, reason()}
  def decompress(<<>>), do: {:ok, []}

  def decompress(binary) when is_binary(binary) do
    Compressor.decompress(binary)
  end

  def decompress(_), do: {:error, :invalid_input}

  @doc """
  Returns a `Stream` of compressed blocks for an enumerable of `{ts, value}` tuples.

  Each stream element is a `binary()` representing one independently decompressible
  block. This is the recommended API for compressing large datasets — it processes
  input lazily without accumulating the full output in memory.

  ## Options

    * `:block_size` - points per block (default: `128`)

  ## Examples

      iex> data_stream = Stream.map(1..1000, fn i -> {i * 1000, :math.sin(i / 10.0)} end)
      iex> blocks = Chronopack.compress_stream(data_stream) |> Enum.to_list()
      iex> length(blocks)
      8
  """
  @spec compress_stream(Enumerable.t(), keyword()) :: Enumerable.t()
  def compress_stream(enumerable, opts \\ []) do
    Compressor.compress_stream(enumerable, opts)
  end

  @doc """
  Returns statistics about a compressed binary without fully decompressing it.

  Parses only the block headers, making this significantly faster than
  decompressing the entire dataset.

  ## Return value

  A map with the following keys:

    * `:block_count` — number of blocks in the binary
    * `:point_count` — total number of data points
    * `:compression_ratio` — ratio of compressed size to raw size (lower is better)
    * `:checksum_valid` — `true` if all block CRC-32 checksums are valid

  ## Examples

      iex> {:ok, compressed} = Chronopack.compress(data)
      iex> Chronopack.stats(compressed)
      %{block_count: 1, point_count: 4, compression_ratio: 0.41, checksum_valid: true}

      iex> Chronopack.stats(<<>>)
      %{block_count: 0, point_count: 0, compression_ratio: 1.0, checksum_valid: true}
  """
  @spec stats(compressed()) :: %{
          block_count: non_neg_integer(),
          point_count: non_neg_integer(),
          compression_ratio: float(),
          checksum_valid: boolean()
        }
  def stats(<<>>) do
    %{block_count: 0, point_count: 0, compression_ratio: 1.0, checksum_valid: true}
  end

  def stats(binary) when is_binary(binary) do
    Compressor.stats(binary)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec validate_points([point()]) :: :ok | {:error, reason()}
  defp validate_points(data) do
    valid =
      Enum.all?(data, fn
        {ts, v} when is_integer(ts) and ts >= 0 and is_float(v) -> true
        {ts, v} when is_integer(ts) and ts >= 0 and is_integer(v) -> true
        _ -> false
      end)

    if valid, do: :ok, else: {:error, :invalid_point_format}
  end
end
