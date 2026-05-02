defmodule Chronopack.CRC do
  @moduledoc """
  CRC-32 checksum computation for block integrity verification.

  Implements the standard CRC-32 algorithm using the reflected (LSB-first)
  polynomial 0xEDB88320, which is the bit-reversed form of the standard
  IEEE 802.3 polynomial 0x04C11DB7.

  This implementation is used internally by `Chronopack.Block` to compute
  and verify per-block checksums, ensuring data integrity during storage
  and transmission.
  """

  use Bitwise

  @type checksum :: non_neg_integer()

  # Reflected CRC-32 polynomial (bit-reversed 0x04C11DB7)
  @polynomial 0xEDB88320

  @doc """
  Computes the CRC-32 checksum of a binary.

  Uses the standard reflected CRC-32 polynomial with LSB-first bit processing.
  Returns a 32-bit unsigned integer.

  ## Examples

      iex> Chronopack.CRC.compute(<<1, 2, 3, 4>>)
      1828330534

      iex> Chronopack.CRC.compute(<<>>)
      0
  """
  @spec compute(binary()) :: checksum()
  def compute(data) when is_binary(data) do
    # Standard CRC-32 with reflected polynomial; processes each byte LSB-first
    crc = do_compute(data, 0x00000000)
    band(crc, 0xFFFFFFFF)
  end

  @doc """
  Verifies that a binary matches an expected CRC-32 checksum.

  Returns `true` if the computed checksum matches `expected`, `false` otherwise.

  ## Examples

      iex> checksum = Chronopack.CRC.compute(<<1, 2, 3>>)
      iex> Chronopack.CRC.verify(<<1, 2, 3>>, checksum)
      true

      iex> Chronopack.CRC.verify(<<1, 2, 3>>, 0xDEADBEEF)
      false
  """
  @spec verify(binary(), checksum()) :: boolean()
  def verify(data, expected) when is_binary(data) and is_integer(expected) do
    compute(data) == band(expected, 0xFFFFFFFF)
  end

  # Recursively processes each byte of the input binary through the CRC register.
  # The reflected algorithm processes bits LSB-first by XOR-ing each byte into
  # the low 8 bits of the register, then shifting right 8 times.
  @spec do_compute(binary(), non_neg_integer()) :: non_neg_integer()
  defp do_compute(<<>>, crc), do: crc

  defp do_compute(<<byte, rest::binary>>, crc) do
    crc = bxor(crc, byte)
    crc = process_bits(crc, 8)
    do_compute(rest, crc)
  end

  # Processes a single byte through 8 rounds of the CRC shift register.
  # If the LSB is 1, XOR with the reflected polynomial; otherwise just shift right.
  @spec process_bits(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp process_bits(crc, 0), do: crc

  defp process_bits(crc, n) do
    if band(crc, 1) == 1 do
      crc = bxor(bsr(crc, 1), @polynomial)
      process_bits(crc, n - 1)
    else
      process_bits(bsr(crc, 1), n - 1)
    end
  end
end
