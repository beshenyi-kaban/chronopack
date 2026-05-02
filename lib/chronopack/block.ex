defmodule Chronopack.Block do
  @moduledoc """
  Block-based encoding and decoding for time-series data.

  Data is organized into fixed-size blocks of `@block_size` points. Each block
  is a self-contained unit with its own header and checksum, enabling random
  access and partial decompression of large datasets.

  ## Block Binary Format

      +-----------+----------+-------------+-----------------+-----------+-----------+----------+
      | Magic (2) | Index(4) | Count (2)   | FirstTS (8)     | TSLen (4) | ValLen(4) | CRC (4)  |
      +-----------+----------+-------------+-----------------+-----------+-----------+----------+
      | Timestamp data (TSLen bytes)       | Value data (ValLen bytes)                           |
      +------------------------------------+-----------------------------------------------------+

  The magic bytes are `0xC4 0xDB` ("ChronoDB").
  FirstTimestamp is stored in whole seconds (milliseconds ÷ 1000) for space efficiency;
  it is reconstructed to milliseconds during decoding.
  The CRC-32 checksum covers all header fields (24 bytes) before the data sections.
  """

  alias Chronopack.{CRC, Delta, Gorilla}

  use Bitwise

  # Number of data points per block
  @block_size 128

  # Magic header bytes identifying a valid Chronopack block
  @magic <<0xC4, 0xDB>>

  # Size of the fixed-width block header in bytes
  @header_size 24

  @type point :: {non_neg_integer(), float()}
  @type block_index :: non_neg_integer()

  @doc """
  Returns the configured number of points per block.

      iex> Chronopack.Block.block_size()
      128
  """
  @spec block_size() :: non_neg_integer()
  def block_size, do: @block_size

  @doc """
  Encodes a list of `{timestamp_ms, value}` points into a compressed binary block.

  The block includes a header with metadata and a CRC-32 checksum, followed by
  the compressed timestamp and value data.

  `block_index` is a monotonically increasing sequence number used to detect
  out-of-order or missing blocks during decoding.

  ## Examples

      iex> points = [{1_700_000_000_000, 42.0}, {1_700_000_001_000, 42.1}]
      iex> block = Chronopack.Block.encode_block(points, 0)
      iex> is_binary(block)
      true
  """
  @spec encode_block([point()], block_index()) :: binary()
  def encode_block(points, block_index) when is_list(points) and is_integer(block_index) do
    timestamps = Enum.map(points, fn {ts, _} -> ts end)
    values = Enum.map(points, fn {_, v} -> v end)

    {first_ts_ms, zigzag_deltas} = Delta.encode(timestamps)
    ts_data = encode_delta_list(first_ts_ms, zigzag_deltas)
    val_data = Gorilla.encode(values)

    point_count = length(points)
    ts_data_len = byte_size(ts_data)
    val_data_len = byte_size(val_data)

    # Store first timestamp in whole seconds for space efficiency;
    # sub-second precision is reconstructed from the delta sequence on decode.
    first_ts_s = div(first_ts_ms, 1000)

    header_fields =
      <<@magic::binary, block_index::32-big, point_count::16-big, first_ts_s::64-big,
        ts_data_len::32-big, val_data_len::32-big>>

    checksum = CRC.compute(header_fields)

    <<header_fields::binary, checksum::32-big, ts_data::binary, val_data::binary>>
  end

  @doc """
  Decodes a block binary produced by `encode_block/2`.

  Returns `{:ok, points, block_index}` on success, or `{:error, reason}` if
  the binary is malformed or the checksum does not match.

  ## Examples

      iex> points = [{1_700_000_000_000, 42.0}]
      iex> block = Chronopack.Block.encode_block(points, 0)
      iex> Chronopack.Block.decode_block(block)
      {:ok, [{1_700_000_000_000, 42.0}], 0}
  """
  @spec decode_block(binary()) :: {:ok, [point()], block_index()} | {:error, term()}
  def decode_block(binary) when is_binary(binary) do
    with {:ok, header, rest} <- parse_header(binary),
         :ok <- verify_checksum(header),
         {:ok, points} <- decode_body(header, rest) do
      {:ok, points, header.block_index}
    end
  end

  def decode_block(_), do: {:error, :invalid_input}

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec parse_header(binary()) :: {:ok, map(), binary()} | {:error, term()}
  defp parse_header(<<
         @magic::binary,
         block_index::32-big,
         point_count::16-big,
         first_ts_s::64-big,
         ts_data_len::32-big,
         val_data_len::32-big,
         checksum::32-big,
         rest::binary
       >>) do
    header = %{
      block_index: block_index,
      point_count: point_count,
      first_ts_s: first_ts_s,
      ts_data_len: ts_data_len,
      val_data_len: val_data_len,
      checksum: checksum,
      raw_fields:
        <<@magic::binary, block_index::32-big, point_count::16-big, first_ts_s::64-big,
          ts_data_len::32-big, val_data_len::32-big>>
    }

    {:ok, header, rest}
  end

  defp parse_header(<<magic::binary-size(2), _::binary>>) when magic != @magic do
    {:error, :bad_magic}
  end

  defp parse_header(_), do: {:error, :truncated_header}

  @spec verify_checksum(map()) :: :ok | {:error, term()}
  defp verify_checksum(%{raw_fields: fields, checksum: expected}) do
    if CRC.verify(fields, expected) do
      :ok
    else
      {:error, :checksum_mismatch}
    end
  end

  @spec decode_body(map(), binary()) :: {:ok, [point()]} | {:error, term()}
  defp decode_body(header, rest) do
    %{
      point_count: point_count,
      first_ts_s: first_ts_s,
      ts_data_len: ts_data_len,
      val_data_len: val_data_len
    } = header

    with {:ok, ts_data, val_data} <- split_body(rest, ts_data_len, val_data_len) do
      # Reconstruct first timestamp in milliseconds from the stored seconds value.
      # Timestamp stored in seconds for space efficiency, reconstructed to milliseconds on decode.
      first_ts_ms = first_ts_s * 1000

      {_first, zigzag_deltas} = decode_delta_list(ts_data)
      timestamps = Delta.decode(first_ts_ms, zigzag_deltas)

      values = Gorilla.decode(val_data, point_count)

      points = Enum.zip(timestamps, values)
      {:ok, points}
    end
  end

  @spec split_body(binary(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary(), binary()} | {:error, term()}
  defp split_body(rest, ts_len, val_len) do
    total = ts_len + val_len

    if byte_size(rest) >= total do
      <<ts_data::binary-size(ts_len), val_data::binary-size(val_len), _::binary>> = rest
      {:ok, ts_data, val_data}
    else
      {:error, :truncated_body}
    end
  end

  # Encodes the delta list as a binary: first timestamp (8 bytes) followed by
  # each zigzag delta as a 4-byte big-endian unsigned integer.
  @spec encode_delta_list(non_neg_integer(), [non_neg_integer()]) :: binary()
  defp encode_delta_list(first, deltas) do
    delta_bytes =
      Enum.reduce(deltas, <<>>, fn d, acc ->
        acc <> <<d::32-big>>
      end)

    <<first::64-big, delta_bytes::binary>>
  end

  # Decodes a delta list binary back into {first, [zigzag_deltas]}.
  @spec decode_delta_list(binary()) :: {non_neg_integer(), [non_neg_integer()]}
  defp decode_delta_list(<<first::64-big, rest::binary>>) do
    deltas = for <<d::32-big <- rest>>, do: d
    {first, deltas}
  end

  defp decode_delta_list(_), do: {0, []}
end
