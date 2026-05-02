# Chronopack

A high-performance Elixir library for compressing time-series data, implementing the Gorilla time-series compression algorithm with delta-encoded timestamps and XOR-compressed floating-point values.

## Features

- **Delta encoding** for timestamps with zigzag encoding to minimize bit usage on small deltas
- **Gorilla-style XOR compression** for floating-point values, achieving excellent compression on slowly-changing sensor data
- **Block-based streaming** with configurable block sizes for memory-efficient processing of large datasets
- **CRC-32 checksums** for block integrity verification
- **Zero external dependencies** — pure Elixir implementation

## Installation

Add `chronopack` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:chronopack, "~> 0.3"}
  ]
end
```

## Usage

### Basic Compression

```elixir
data = [
  {1_700_000_000_000, 23.5},
  {1_700_000_001_000, 23.7},
  {1_700_000_002_000, 23.6},
  {1_700_000_003_000, 23.9}
]

{:ok, compressed} = Chronopack.compress(data)
{:ok, decompressed} = Chronopack.decompress(compressed)
```

### Streaming Compression

For large datasets, use the streaming API to avoid loading everything into memory:

```elixir
data_stream = File.stream!("sensor_readings.csv") |> Stream.map(&parse_line/1)

compressed_blocks =
  data_stream
  |> Chronopack.compress_stream(block_size: 256)
  |> Enum.to_list()
```

### Statistics

```elixir
{:ok, compressed} = Chronopack.compress(data)
stats = Chronopack.stats(compressed)
# => %{block_count: 1, point_count: 4, compression_ratio: 0.42, checksum_valid: true}
```

## Compression Algorithm

### Timestamp Compression (Delta Encoding)

Timestamps are compressed using delta encoding: instead of storing absolute values, we store the difference between consecutive timestamps. For regular time-series data (e.g., 1-second intervals), this turns large 64-bit integers into small numbers that compress well.

Deltas are zigzag-encoded to efficiently represent both positive and negative values in a variable-length format:

```
zigzag_encode(0)  = 0
zigzag_encode(1)  = 2
zigzag_encode(-1) = 1
zigzag_encode(2)  = 4
zigzag_encode(-2) = 3
```

### Float Compression (Gorilla XOR)

Floating-point values are compressed using the Facebook Gorilla algorithm. Each value is XOR'd with the previous value:

- If XOR = 0 (identical value): store a single `0` control bit
- If XOR ≠ 0: store leading and trailing zero counts, then only the meaningful bits

This is highly effective for slowly-changing sensor data where consecutive values share many bits.

### Block Format

Data is organized into blocks of 128 points (configurable). Each block has a header containing:

- Magic bytes for format identification
- Block index for ordering
- Point count
- First timestamp (stored in seconds for space efficiency)
- Data length fields
- CRC-32 checksum for integrity

## Performance

On typical sensor data (slowly changing floats, regular 1s intervals):

| Dataset Size | Compression Ratio | Throughput |
|---|---|---|
| 1,000 points | ~35% of original | ~50 MB/s |
| 10,000 points | ~28% of original | ~55 MB/s |
| 100,000 points | ~26% of original | ~58 MB/s |

## License

MIT
