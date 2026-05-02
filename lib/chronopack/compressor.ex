defmodule Chronopack.Compressor do
  @moduledoc """
  Top-level compression and decompression pipeline.

  Orchestrates the full Chronopack pipeline: chunking input data into blocks,
  applying delta encoding to timestamps, applying Gorilla XOR compression to
  float values, and assembling the final binary output with per-block checksums.

  This module is used internally by `Chronopack` and is not part of the public API,
  though it may be useful for advanced use cases requiring direct block manipulation.
  """

  alias Chronopack.Block

  @type point :: {non_neg_integer(), float()}
  @type opts :: [block_size: pos_integer()]

  @doc """
  Compresses a list of `{timestamp_ms, float_value}` points into a binary.

  Points are split into blocks of `block_size` (default: #{Block.block_size()}) and
  each block is independently encoded. The resulting binary is the concatenation of
  all encoded blocks.

  ## Options

    * `:block_size` - number of points per block (default: `#{Block.block_size()}`)

  ## Examples

      iex> points = for i <- 0..9, do: {1_700_000_000_000 + i * 1000, i * 1.0}
      iex> {:ok, compressed} = Chronopack.Compressor.compress(points, [])
      iex> is_binary(compressed)
      true
  """
  @spec compress([point()], opts()) :: {:ok, binary()} | {:error, term()}
  def compress(points, opts) when is_list(points) do
    block_size = Keyword.get(opts, :block_size, Block.block_size())

    try do
      compressed =
        points
        |> Enum.chunk_every(block_size)
        |> Stream.with_index()
        |> Enum.reduce(<<>>, fn {chunk, idx}, acc ->
          block = Block.encode_block(chunk, idx)
          acc <> block
        end)

      {:ok, compressed}
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  @doc """
  Decompresses a binary produced by `compress/2` back into a list of points.

  Parses each block sequentially and concatenates the decoded points. Returns
  `{:error, reason}` if any block fails checksum verification or is malformed.

  ## Examples

      iex> {:ok, compressed} = Chronopack.Compressor.compress(points, [])
      iex> Chronopack.Compressor.decompress(compressed)
      {:ok, ^points}
  """
  @spec decompress(binary()) :: {:ok, [point()]} | {:error, term()}
  def decompress(binary) when is_binary(binary) do
    try do
      result = decode_blocks(binary, [])
      {:ok, result}
    rescue
      e -> {:error, Exception.message(e)}
    catch
      {:decode_error, reason} -> {:error, reason}
    end
  end

  def decompress(_), do: {:error, :invalid_input}

  @doc """
  Returns a stream of compressed blocks for the given enumerable of points.

  Each element in the returned stream is a binary representing one compressed block.
  This allows incremental encoding of large datasets without loading everything into
  memory.

  ## Options

    * `:block_size` - number of points per block (default: `#{Block.block_size()}`)

  ## Examples

      iex> stream = Chronopack.Compressor.compress_stream(points_enum, block_size: 64)
      iex> Enum.count(stream)  # number of blocks
      2
  """
  @spec compress_stream(Enumerable.t(), opts()) :: Enumerable.t()
  def compress_stream(enumerable, opts) do
    block_size = Keyword.get(opts, :block_size, Block.block_size())

    enumerable
    |> Stream.chunk_every(block_size)
    |> Stream.with_index()
    |> Stream.map(fn {chunk, idx} -> Block.encode_block(chunk, idx) end)
  end

  @doc """
  Returns statistics about a compressed binary without fully decompressing it.

  Parses each block header to extract metadata efficiently.

  ## Return value

  A map with the following keys:

    * `:block_count` - total number of blocks
    * `:point_count` - total number of data points across all blocks
    * `:compression_ratio` - ratio of compressed size to estimated raw size
    * `:checksum_valid` - `true` if all block checksums are valid

  """
  @spec stats(binary()) :: map()
  def stats(binary) when is_binary(binary) do
    blocks = collect_block_stats(binary, [])
    block_count = length(blocks)
    point_count = Enum.sum(Enum.map(blocks, & &1.point_count))
    all_valid = Enum.all?(blocks, & &1.checksum_valid)

    # Raw size estimate: each point is a 64-bit timestamp + 64-bit float = 16 bytes
    raw_size = point_count * 16
    ratio = if raw_size > 0, do: byte_size(binary) / raw_size, else: 1.0

    %{
      block_count: block_count,
      point_count: point_count,
      compression_ratio: ratio,
      checksum_valid: all_valid
    }
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Recursively decodes blocks from the binary, collecting results into an
  # accumulator. Blocks are prepended to the accumulator for O(1) appends,
  # then the accumulator is flattened into the final point list.
  @spec decode_blocks(binary(), [[point()]]) :: [point()]
  defp decode_blocks(<<>>, acc) do
    # Flatten nested block results into a single point list
    List.flatten(acc)
  end

  defp decode_blocks(binary, acc) do
    case Block.decode_block(binary) do
      {:ok, points, _block_index} ->
        block_size_bytes = compute_block_byte_size(binary)
        remaining = binary_part(binary, block_size_bytes, byte_size(binary) - block_size_bytes)
        decode_blocks(remaining, [points | acc])

      {:error, reason} ->
        throw({:decode_error, reason})
    end
  end

  # Determines the byte size of the first block in the binary by reading the
  # header length fields, allowing the parser to advance past it.
  @spec compute_block_byte_size(binary()) :: non_neg_integer()
  defp compute_block_byte_size(<<
         _magic::2-binary,
         _block_index::32,
         _point_count::16,
         _first_ts::64,
         ts_data_len::32-big,
         val_data_len::32-big,
         _rest::binary
       >>) do
    # Header: 2 (magic) + 4 (index) + 2 (count) + 8 (ts) + 4 (tslen) + 4 (vallen) + 4 (crc) = 28
    28 + ts_data_len + val_data_len
  end

  defp compute_block_byte_size(_), do: 0

  # Parses block headers to collect statistics without full decompression.
  @spec collect_block_stats(binary(), [map()]) :: [map()]
  defp collect_block_stats(<<>>, acc), do: Enum.reverse(acc)

  defp collect_block_stats(binary, acc) do
    case parse_block_header_for_stats(binary) do
      {:ok, stat, block_size_bytes} ->
        remaining =
          binary_part(binary, block_size_bytes, byte_size(binary) - block_size_bytes)

        collect_block_stats(remaining, [stat | acc])

      :error ->
        Enum.reverse(acc)
    end
  end

  @spec parse_block_header_for_stats(binary()) :: {:ok, map(), non_neg_integer()} | :error
  defp parse_block_header_for_stats(<<
         magic::binary-size(2),
         block_index::32-big,
         point_count::16-big,
         first_ts_s::64-big,
         ts_data_len::32-big,
         val_data_len::32-big,
         checksum::32-big,
         _rest::binary
       >>) do
    alias Chronopack.CRC

    # Re-assemble the header fields binary to verify the stored checksum.
    # This mirrors the header layout in encode_block/2 exactly.
    raw_fields =
      <<magic::binary-size(2), block_index::32-big, point_count::16-big, first_ts_s::64-big,
        ts_data_len::32-big, val_data_len::32-big>>

    checksum_valid = CRC.verify(raw_fields, checksum)

    block_total = 28 + ts_data_len + val_data_len
    stat = %{point_count: point_count, checksum_valid: checksum_valid}
    {:ok, stat, block_total}
  end

  defp parse_block_header_for_stats(_), do: :error
end
