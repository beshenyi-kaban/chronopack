defmodule ChronopackTest do
  use ExUnit.Case, async: true
  doctest Chronopack

  alias Chronopack.Delta
  alias Chronopack.CRC

  # ---------------------------------------------------------------------------
  # Zigzag encoding / decoding
  # ---------------------------------------------------------------------------

  describe "Delta.zigzag_encode/1 and zigzag_decode/1" do
    test "encodes zero to zero" do
      assert Delta.zigzag_encode(0) == 0
      assert Delta.zigzag_decode(0) == 0
    end

    test "encodes positive integers" do
      assert Delta.zigzag_encode(1) == 2
      assert Delta.zigzag_encode(2) == 4
      assert Delta.zigzag_encode(100) == 200
      assert Delta.zigzag_encode(1000) == 2000
    end

    test "encodes negative integers" do
      assert Delta.zigzag_encode(-1) == 1
      assert Delta.zigzag_encode(-2) == 3
      assert Delta.zigzag_encode(-100) == 199
    end

    test "round-trips positive integers" do
      for n <- [0, 1, 5, 42, 999, 1_000_000] do
        assert Delta.zigzag_decode(Delta.zigzag_encode(n)) == n
      end
    end

    test "round-trips negative integers" do
      for n <- [-1, -5, -42, -999] do
        assert Delta.zigzag_decode(Delta.zigzag_encode(n)) == n
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Delta encode / decode — single-block scenarios (constant delta)
  # ---------------------------------------------------------------------------

  describe "Delta.encode/1 and decode/2" do
    test "encodes and decodes a single timestamp" do
      assert {42, []} = Delta.encode([42])
      assert [42] = Delta.decode(42, [])
    end

    test "encodes and decodes a regular 1-second sequence" do
      # All deltas are 1000 ms — constant delta sequence
      timestamps = Enum.map(0..9, fn i -> 1_700_000_000_000 + i * 1000 end)
      {first, deltas} = Delta.encode(timestamps)
      assert first == 1_700_000_000_000
      # All zigzag-encoded deltas should be the same value (zigzag(1000) = 2000)
      assert Enum.all?(deltas, fn d -> d == Delta.zigzag_encode(1000) end)
      assert Delta.decode(first, deltas) == timestamps
    end

    test "encodes empty list" do
      assert {0, []} = Delta.encode([])
    end
  end

  # ---------------------------------------------------------------------------
  # CRC-32
  # ---------------------------------------------------------------------------

  describe "CRC.compute/1 and verify/2" do
    test "compute returns a non-negative integer for any binary" do
      result = CRC.compute(<<1, 2, 3, 4, 5>>)
      assert is_integer(result)
      assert result >= 0
      assert result <= 0xFFFFFFFF
    end

    test "compute returns 0 for empty binary" do
      assert CRC.compute(<<>>) == 0
    end

    test "verify returns true for matching checksum" do
      data = <<10, 20, 30, 40>>
      checksum = CRC.compute(data)
      assert CRC.verify(data, checksum) == true
    end

    test "verify returns false for mismatched checksum" do
      data = <<10, 20, 30, 40>>
      assert CRC.verify(data, 0xDEADBEEF) == false
    end

    test "different binaries produce different checksums" do
      a = CRC.compute(<<1, 2, 3>>)
      b = CRC.compute(<<1, 2, 4>>)
      assert a != b
    end
  end

  # ---------------------------------------------------------------------------
  # Full compress / decompress round-trip (single block — ≤ 128 points)
  # ---------------------------------------------------------------------------

  describe "Chronopack.compress/2 and decompress/1" do
    test "round-trips empty data" do
      assert {:ok, <<>>} = Chronopack.compress([])
      assert {:ok, []} = Chronopack.decompress(<<>>)
    end

    test "round-trips a single point" do
      data = [{1_700_000_000_000, 42.0}]
      assert {:ok, compressed} = Chronopack.compress(data)
      assert {:ok, result} = Chronopack.decompress(compressed)
      # Timestamps on second boundaries survive the ms→s→ms round-trip
      assert length(result) == 1
      [{ts, val}] = result
      assert_in_delta val, 42.0, 0.001
      # Timestamp should be within 1 second (ms→s precision loss in header)
      assert abs(ts - 1_700_000_000_000) < 1000
    end

    test "round-trips a small regular dataset" do
      data = for i <- 0..9, do: {1_700_000_000_000 + i * 1000, 23.0 + i * 0.1}
      assert {:ok, compressed} = Chronopack.compress(data)
      assert {:ok, result} = Chronopack.decompress(compressed)
      assert length(result) == length(data)

      Enum.zip(data, result) |> Enum.each(fn {{_ts, expected_v}, {_ts2, actual_v}} ->
        assert_in_delta actual_v, expected_v, 0.01
      end)
    end

    test "round-trips constant-value data" do
      data = for i <- 0..19, do: {1_700_000_000_000 + i * 1000, 100.0}
      assert {:ok, compressed} = Chronopack.compress(data)
      assert {:ok, result} = Chronopack.decompress(compressed)
      assert length(result) == 20
      Enum.each(result, fn {_ts, v} -> assert_in_delta v, 100.0, 0.001 end)
    end

    test "compressed binary is smaller than raw for repetitive data" do
      # Constant value — should compress very well
      data = for i <- 0..99, do: {1_700_000_000_000 + i * 1000, 55.5}
      {:ok, compressed} = Chronopack.compress(data)
      raw_size = length(data) * 16
      assert byte_size(compressed) < raw_size
    end

    test "returns error for invalid input" do
      assert {:error, _} = Chronopack.compress("not a list")
      assert {:error, _} = Chronopack.compress([{"bad", 1.0}])
    end

    test "returns error for malformed binary" do
      assert {:error, _} = Chronopack.decompress(<<0, 1, 2, 3>>)
    end
  end

  # ---------------------------------------------------------------------------
  # Stats
  # ---------------------------------------------------------------------------

  describe "Chronopack.stats/1" do
    test "returns zeroed stats for empty binary" do
      stats = Chronopack.stats(<<>>)
      assert stats.block_count == 0
      assert stats.point_count == 0
      assert stats.checksum_valid == true
    end

    test "returns correct block and point counts for single-block data" do
      data = for i <- 0..9, do: {1_700_000_000_000 + i * 1000, i * 1.0}
      {:ok, compressed} = Chronopack.compress(data)
      stats = Chronopack.stats(compressed)
      assert stats.block_count == 1
      assert stats.point_count == 10
      assert stats.compression_ratio > 0.0
      assert stats.compression_ratio < 1.5
    end

    test "compression_ratio is a float" do
      data = for i <- 0..4, do: {1_700_000_000_000 + i * 1000, i * 2.0}
      {:ok, compressed} = Chronopack.compress(data)
      stats = Chronopack.stats(compressed)
      assert is_float(stats.compression_ratio)
    end
  end

  # ---------------------------------------------------------------------------
  # compress_stream/2
  # ---------------------------------------------------------------------------

  describe "Chronopack.compress_stream/2" do
    test "produces one block for small dataset" do
      data = for i <- 0..9, do: {1_700_000_000_000 + i * 1000, i * 1.0}
      blocks = Chronopack.compress_stream(data) |> Enum.to_list()
      assert length(blocks) == 1
      assert Enum.all?(blocks, &is_binary/1)
    end

    test "produces multiple blocks when block_size is small" do
      data = for i <- 0..9, do: {1_700_000_000_000 + i * 1000, i * 1.0}
      blocks = Chronopack.compress_stream(data, block_size: 3) |> Enum.to_list()
      # 10 points / 3 per block = 4 blocks
      assert length(blocks) == 4
    end

    test "each block is a valid decompressible binary" do
      data = for i <- 0..19, do: {1_700_000_000_000 + i * 1000, i * 1.0}
      blocks = Chronopack.compress_stream(data, block_size: 10) |> Enum.to_list()
      assert length(blocks) == 2

      Enum.each(blocks, fn block ->
        assert {:ok, points, _idx} = Chronopack.Block.decode_block(block)
        assert length(points) == 10
      end)
    end
  end
end
