defmodule Chronopack.Gorilla do
  @moduledoc """
  Gorilla XOR compression for IEEE 754 double-precision floating-point values.

  Implements the time-series compression algorithm described in the Facebook
  Gorilla paper (Pelkonen et al., 2015). Consecutive float values are XOR'd
  together; since slowly-changing sensor data tends to share many bits between
  consecutive samples, the XOR result has many leading and trailing zeros,
  allowing only the "meaningful" differing bits to be stored.

  ## Block Format

  The encoded binary uses a simple framing: a 4-byte big-endian value count,
  followed by a 4-byte bit-stream length, followed by the bit-packed data
  padded to a full byte boundary. Within the bit stream:

  - First value: raw 64-bit IEEE 754 double
  - Each subsequent value:
    - Control bit `0`: XOR with previous is zero (identical value)
    - Control bit `1`: XOR is non-zero, followed by:
      - `0`: reuse previous block's leading/trailing zero window
      - `1`: new window — 5 bits for leading zeros, 6 bits for trailing zeros,
             then the meaningful bits

  This format achieves excellent compression on slowly-changing sensor readings
  where consecutive samples differ by only a few bits.
  """

  use Bitwise

  @type encoded :: binary()

  @doc """
  Encodes a list of 64-bit floats using Gorilla XOR compression.

  Returns a self-contained binary. Use `decode/2` with the original count to
  recover the values.

  ## Examples

      iex> Chronopack.Gorilla.encode([1.0, 1.0, 1.0])
      <<...>>

      iex> Chronopack.Gorilla.encode([])
      <<0::32, 0::32>>
  """
  @spec encode([float()]) :: encoded()
  def encode([]) do
    <<0::32, 0::32>>
  end

  def encode([first | rest]) do
    first_bits = float_to_bits(first)

    # Accumulate the bit-stream as a list of {value, width} tuples,
    # then pack them into a binary at the end for efficiency.
    initial = %{
      segments: [{first_bits, 64}],
      bit_count: 64,
      prev_bits: first_bits,
      prev_leading: 65,
      prev_trailing: 0
    }

    state = Enum.reduce(rest, initial, &encode_value/2)

    packed = pack_segments(Enum.reverse(state.segments))
    count = length(rest) + 1
    <<count::32-big, state.bit_count::32-big, packed::binary>>
  end

  @doc """
  Decodes a Gorilla-compressed binary back into a list of floats.

  Requires `count` — the number of values originally encoded — because the
  bit-packed format does not self-delimit the value boundaries.

  ## Examples

      iex> encoded = Chronopack.Gorilla.encode([1.5, 1.6, 1.5])
      iex> Chronopack.Gorilla.decode(encoded, 3)
      [1.5, 1.6, 1.5]
  """
  @spec decode(encoded(), non_neg_integer()) :: [float()]
  def decode(<<0::32, 0::32>>, _count), do: []
  def decode(<<_count::32, _bit_count::32>>, 0), do: []

  def decode(<<_count::32, _bit_count::32, data::binary>>, count) when count > 0 do
    # Unpack the bit-stream into a flat list of bits for indexed access
    bits = binary_to_bits(data)

    <<first_raw::64>> = pack_bits(Enum.take(bits, 64))
    first = bits_to_float(first_raw)

    state = %{
      values: [first],
      prev_bits: first_raw,
      prev_leading: 65,
      prev_trailing: 0,
      pos: 64
    }

    state = decode_values(bits, count - 1, state)
    Enum.reverse(state.values)
  end

  # ---------------------------------------------------------------------------
  # Private: encoding helpers
  # ---------------------------------------------------------------------------

  @spec encode_value(float(), map()) :: map()
  defp encode_value(value, state) do
    curr_bits = float_to_bits(value)
    xor_val = bxor(curr_bits, state.prev_bits)

    if xor_val == 0 do
      %{
        state
        | segments: [{0, 1} | state.segments],
          bit_count: state.bit_count + 1,
          prev_bits: curr_bits
      }
    else
      leading = count_leading_zeros(xor_val)
      trailing = count_trailing_zeros(xor_val)
      meaningful_len = 64 - leading - trailing
      meaningful_bits = bsr(xor_val, trailing)

      can_reuse =
        leading >= state.prev_leading and trailing >= state.prev_trailing and
          state.prev_leading < 65

      if can_reuse do
        prev_meaningful = 64 - state.prev_leading - state.prev_trailing
        # Reuse previous window — control bits `1`, `0`
        new_segs = [{meaningful_bits, prev_meaningful}, {0b10, 2} | state.segments]

        %{
          state
          | segments: new_segs,
            bit_count: state.bit_count + 2 + prev_meaningful,
            prev_bits: curr_bits
        }
      else
        # New window descriptor — control bits `1`, `1`, 5-bit leading, 6-bit trailing,
        # then meaningful bits. Store meaningful bits length to allow block reuse.
        new_segs = [
          {meaningful_bits, meaningful_len},
          {trailing, 6},
          {leading, 5},
          {0b11, 2}
          | state.segments
        ]

        %{
          state
          | segments: new_segs,
            bit_count: state.bit_count + 2 + 5 + 6 + meaningful_len,
            prev_bits: curr_bits,
            prev_leading: leading,
            prev_trailing: trailing
        }
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: decoding helpers
  # ---------------------------------------------------------------------------

  @spec decode_values([0 | 1], non_neg_integer(), map()) :: map()
  defp decode_values(_bits, 0, state), do: state

  defp decode_values(bits, remaining, state) do
    pos = state.pos

    case Enum.at(bits, pos) do
      0 ->
        # Identical to previous
        value = bits_to_float(state.prev_bits)

        decode_values(bits, remaining - 1, %{
          state
          | values: [value | state.values],
            pos: pos + 1
        })

      1 ->
        case Enum.at(bits, pos + 1) do
          0 ->
            # Reuse previous window
            prev_meaningful = 64 - state.prev_leading - state.prev_trailing
            meaningful_bits = read_int(bits, pos + 2, prev_meaningful)
            xor_val = bsl(meaningful_bits, state.prev_trailing)
            curr_bits = bxor(xor_val, state.prev_bits)
            value = bits_to_float(curr_bits)

            decode_values(bits, remaining - 1, %{
              state
              | values: [value | state.values],
                prev_bits: curr_bits,
                pos: pos + 2 + prev_meaningful
            })

          1 ->
            # New window descriptor
            leading = read_int(bits, pos + 2, 5)
            trailing = read_int(bits, pos + 7, 6)
            meaningful_len = 64 - leading - trailing
            meaningful_bits = read_int(bits, pos + 13, meaningful_len)
            xor_val = bsl(meaningful_bits, trailing)
            curr_bits = bxor(xor_val, state.prev_bits)
            value = bits_to_float(curr_bits)

            decode_values(bits, remaining - 1, %{
              state
              | values: [value | state.values],
                prev_bits: curr_bits,
                prev_leading: leading,
                prev_trailing: trailing,
                pos: pos + 13 + meaningful_len
            })

          nil ->
            state
        end

      nil ->
        state
    end
  end

  # ---------------------------------------------------------------------------
  # Private: bit manipulation utilities
  # ---------------------------------------------------------------------------

  # Counts the number of leading zero bits in a 64-bit integer.
  # Returns 64 for input 0, since no set bits exist.
  @spec count_leading_zeros(non_neg_integer()) :: non_neg_integer()
  defp count_leading_zeros(0), do: 64

  defp count_leading_zeros(n) do
    do_clz(n, 63, 0)
  end

  @spec do_clz(non_neg_integer(), integer(), non_neg_integer()) :: non_neg_integer()
  defp do_clz(_n, bit, count) when bit < 0, do: count

  defp do_clz(n, bit, count) do
    if band(bsr(n, bit), 1) == 1 do
      count
    else
      do_clz(n, bit - 1, count + 1)
    end
  end

  # Counts the number of trailing zero bits in a 64-bit integer.
  # Returns 64 for input 0.
  @spec count_trailing_zeros(non_neg_integer()) :: non_neg_integer()
  defp count_trailing_zeros(0), do: 64

  defp count_trailing_zeros(n) do
    do_ctz(n, 0)
  end

  @spec do_ctz(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp do_ctz(_n, 64), do: 64

  defp do_ctz(n, count) do
    if band(n, 1) == 1, do: count, else: do_ctz(bsr(n, 1), count + 1)
  end

  # Reads `count` bits starting at `pos` from a list of bits, returning as integer.
  @spec read_int([0 | 1], non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp read_int(_bits, _pos, 0), do: 0

  defp read_int(bits, pos, count) do
    bits
    |> Enum.slice(pos, count)
    |> Enum.reduce(0, fn b, acc -> bor(bsl(acc, 1), b) end)
  end

  # Converts a binary to a flat list of bits (MSB first per byte).
  @spec binary_to_bits(binary()) :: [0 | 1]
  defp binary_to_bits(binary) do
    byte_list = :binary.bin_to_list(binary)

    Enum.flat_map(byte_list, fn byte ->
      [
        band(bsr(byte, 7), 1),
        band(bsr(byte, 6), 1),
        band(bsr(byte, 5), 1),
        band(bsr(byte, 4), 1),
        band(bsr(byte, 3), 1),
        band(bsr(byte, 2), 1),
        band(bsr(byte, 1), 1),
        band(byte, 1)
      ]
    end)
  end

  # Packs a list of bits (MSB first) into a binary, padding to a full byte.
  @spec pack_bits([0 | 1]) :: binary()
  defp pack_bits(bits) do
    padded = bits ++ List.duplicate(0, rem(8 - rem(length(bits), 8), 8))

    padded
    |> Enum.chunk_every(8)
    |> Enum.map(fn byte_bits ->
      Enum.reduce(byte_bits, 0, fn b, acc -> bor(bsl(acc, 1), b) end)
    end)
    |> :binary.list_to_bin()
  end

  # Packs a list of {value, width} segments (in forward order) into a binary.
  # Each segment contributes `width` bits MSB-first to the output stream.
  @spec pack_segments([{non_neg_integer(), non_neg_integer()}]) :: binary()
  defp pack_segments(segments) do
    bits =
      Enum.flat_map(segments, fn {value, width} ->
        for i <- (width - 1)..0//-1, do: band(bsr(value, i), 1)
      end)

    pack_bits(bits)
  end

  @spec float_to_bits(float()) :: non_neg_integer()
  defp float_to_bits(f) do
    <<bits::unsigned-64>> = <<f::float-64>>
    bits
  end

  @spec bits_to_float(non_neg_integer()) :: float()
  defp bits_to_float(bits) do
    <<f::float-64>> = <<bits::unsigned-64>>
    f
  end
end
