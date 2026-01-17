# QPACK

QPACK: Field Compression for HTTP/3 (RFC 9204) implementation in Crystal.

## Overview

QPACK is a header compression format designed for HTTP/3. Unlike HPACK (used in HTTP/2), QPACK is specifically designed to work with the out-of-order delivery characteristics of QUIC streams.

This implementation is **100% compliant** with [RFC 9204](https://www.rfc-editor.org/rfc/rfc9204.html).

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     qpack:
       github: Sequins-dev/qpack
   ```

2. Run `shards install`

## Usage

### Basic Encoding/Decoding

```crystal
require "qpack"

# Create encoder and decoder
encoder = QPACK::Encoder.new
decoder = QPACK::Decoder.new

# Encode headers
headers = HTTP::Headers.new
headers[":method"] = "GET"
headers[":scheme"] = "https"
headers[":authority"] = "www.example.com"
headers[":path"] = "/"

field_section, encoder_instructions, ric, blocks = encoder.encode(headers)

# Process encoder instructions
decoder.process_encoder_instructions(encoder_instructions)

# Decode headers
result = decoder.decode(field_section)

if result.success?
  decoded_headers = result.headers.not_nil!
  puts decoded_headers[":method"] # => "GET"
end
```

### With Stream Blocking

```crystal
encoder = QPACK::Encoder.new(max_blocked_streams: 16)
decoder = QPACK::Decoder.new

# Encode with stream ID
stream_id = 1_u64
field, instr, ric, blocks = encoder.encode(headers, stream_id)

# Decode may block if dynamic table entries aren't available yet
result = decoder.decode(field, stream_id)

if result.blocked
  # Stream is blocked waiting for dynamic table updates
  puts "Stream #{stream_id} blocked, waiting for RIC #{result.required_insert_count}"

  # Later, when encoder instructions arrive...
  unblocked = decoder.process_encoder_instructions(instr)

  unblocked.each do |sid, headers|
    puts "Stream #{sid} unblocked with headers: #{headers}"
  end
end
```

### Dynamic Table Management

```crystal
# Configure dynamic table size
encoder = QPACK::Encoder.new(max_table_size: 8192)
decoder = QPACK::Decoder.new(max_table_size: 8192)

# Update table capacity
instruction = encoder.update_dynamic_table_size(4096)
decoder.process_encoder_instructions(instruction)

# Insert entries manually
instruction = encoder.insert_with_literal_name("x-custom", "value")
decoder.process_encoder_instructions(instruction)

# Duplicate an entry
encoder.dynamic_table.insert("repeated-header", "value")
index = encoder.dynamic_table.base_index
instruction = encoder.duplicate(index)
decoder.process_encoder_instructions(instruction)
```

### Decoder Instructions

```crystal
# Generate decoder feedback
ack = decoder.section_acknowledgment(stream_id)
cancel = decoder.stream_cancellation(stream_id)
increment = decoder.insert_count_increment(10_u64)

# Send these on the decoder stream to the encoder
decoder_stream.write(ack)
```

### Configuration

```crystal
encoder = QPACK::Encoder.new(
  max_table_size: 4096,        # Maximum dynamic table size in bytes
  max_blocked_streams: 100,    # Maximum number of blocked streams
  use_huffman: true,           # Enable Huffman encoding
  use_dynamic_table: true      # Enable dynamic table usage
)

decoder = QPACK::Decoder.new(
  max_table_size: 4096         # Maximum dynamic table size in bytes
)
```

### Never-Indexed Headers

The following headers are automatically treated as never-indexed:
- `authorization`
- `cookie`
- `set-cookie`

These headers will have the N bit set and will never be added to the dynamic table.

## API Documentation

### Encoder

#### `#encode(headers : HTTP::Headers, stream_id : UInt64? = nil) : {Bytes, Bytes, UInt64, Bool}`

Encodes HTTP headers into a field section.

**Returns:**
- `field_section : Bytes` - Encoded field section for the HEADERS frame
- `encoder_instructions : Bytes` - Instructions for the encoder stream
- `required_insert_count : UInt64` - Required Insert Count for this field section
- `blocks : Bool` - Whether this encoding will block the stream

**Example:**
```crystal
field, instr, ric, blocks = encoder.encode(headers, stream_id: 1_u64)
```

#### `#update_dynamic_table_size(new_size : Int32) : Bytes`

Generates a Set Dynamic Table Capacity instruction.

#### `#insert_with_name_reference(name_index, value, static : Bool) : Bytes`

Generates an Insert with Name Reference instruction.

#### `#insert_with_literal_name(name, value) : Bytes`

Generates an Insert with Literal Name instruction.

#### `#duplicate(index : UInt64) : Bytes`

Generates a Duplicate instruction.

#### `#acknowledge_stream(stream_id : UInt64)`

Acknowledges a stream (removes from blocked set).

#### `#cancel_stream(stream_id : UInt64)`

Cancels a stream (removes from blocked set).

#### `#update_known_received_count(count : UInt64)`

Updates the Known Received Count (from decoder feedback).

### Decoder

#### `#decode(field_section : Bytes, stream_id : UInt64? = nil) : DecodeResult`

Decodes a field section into HTTP headers.

**Returns:** `DecodeResult` with:
- `headers : HTTP::Headers?` - Decoded headers (nil if blocked or error)
- `blocked : Bool` - Whether decoding is blocked
- `required_insert_count : UInt64` - Required Insert Count
- `error : String?` - Error message if decoding failed

**Example:**
```crystal
result = decoder.decode(field_section, stream_id: 1_u64)

if result.success?
  headers = result.headers.not_nil!
elsif result.blocked
  # Handle blocking
elsif result.error
  puts "Error: #{result.error}"
end
```

#### `#process_encoder_instructions(instructions : Bytes) : Array({UInt64, HTTP::Headers})`

Processes encoder instructions and returns newly unblocked streams.

**Returns:** Array of `{stream_id, headers}` tuples for streams that were unblocked.

#### `#section_acknowledgment(stream_id : UInt64) : Bytes`

Generates a Section Acknowledgment instruction.

#### `#stream_cancellation(stream_id : UInt64) : Bytes`

Generates a Stream Cancellation instruction.

#### `#insert_count_increment(increment : UInt64) : Bytes`

Generates an Insert Count Increment instruction.

#### `#stream_blocked?(stream_id : UInt64) : Bool`

Checks if a stream is currently blocked.

#### `#cancel_stream(stream_id : UInt64)`

Cancels a stream and cleans up its state.

## Testing

```bash
crystal spec
```

All 132 tests should pass with 0 failures.

## Development

### Code Formatting

```bash
crystal tool format
```

## Contributing

1. Fork it (https://github.com/Sequins-dev/qpack/fork)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Run tests (`crystal spec`)
4. Format code (`crystal tool format`)
5. Commit your changes (`git commit -am 'Add some feature'`)
6. Push to the branch (`git push origin my-new-feature`)
7. Create a new Pull Request

## Contributors

- [Stephen Belanger](https://github.com/qard) - creator and maintainer

## License

MIT License - see LICENSE file for details
