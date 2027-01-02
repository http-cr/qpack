# QPACK

Field compression for HTTP/3 ([RFC 9204](https://www.rfc-editor.org/rfc/rfc9204.html)) in Crystal.

- Complete encoder and decoder: static and dynamic table, Huffman coding, blocked streams,
  acknowledgments, never-indexed fields.
- Safe by default: bounded dynamic table and decompressed section size (with callers limiting
  compressed HEADERS frames and not reading ahead on a blocked stream), and literals for
  credentials.
- Compresses about as well as [ls-qpack](https://github.com/litespeedtech/ls-qpack), against which
  it is tested in both directions.
- May be used from many fibers and threads at once.

It has no I/O of its own: an HTTP/3 implementation moves the bytes.

## Installation

Add this to your `shard.yml` and run `shards install`:

```yaml
dependencies:
  qpack:
    github: http-cr/qpack
    version: ~> 1.0
```

Crystal 1.22.1 or later is required.

## Usage

Each endpoint of a connection has an encoder for what it sends and a decoder for what it receives.
Both also produce *instructions* for the peer, to be sent on two dedicated unidirectional streams.

```crystal
require "qpack"

# From the SETTINGS frame of the peer, unmodified. `capacity` is how much
# memory we spend on the table, even if the peer would allow more.
encoder = QPACK::Encoder.new(max_table_capacity: 65_536, max_blocked_streams: 100, capacity: 4096)

# What the peer announced in that frame.
decoder = QPACK::Decoder.new(max_table_capacity: 65_536, max_blocked_streams: 100, max_field_section_size: 16_384)

headers = QPACK::Headers.new
headers.add(":method", "GET").add(":path", "/").add("x-custom", "value")
headers.add("x-api-key", "secret", never_index: true)

# Sender: instructions go on the QPACK encoder stream, the section is the
# payload of a HEADERS frame on stream 0.
section = encoder.encode(0, headers)
encoder_stream = IO::Memory.new
encoder.write_instructions(encoder_stream)

# Receiver.
decoder.process_encoder_instructions(encoder_stream.to_slice)
decoder.decode(0, section) # => headers

# Receiver: acknowledgments go on the QPACK decoder stream.
decoder_stream = IO::Memory.new
decoder.write_instructions(decoder_stream)

# Sender.
encoder.process_decoder_instructions(decoder_stream.to_slice)
encoder.outstanding_section_count # => 0
```

Clients can send requests before they know the settings of the server. Create the encoder without
any, and call `Encoder#apply_settings` later. Until then only the static table is used.

### Blocked sections

QUIC may deliver a field section before the instructions it depends on. `Decoder#decode` then
returns a `QPACK::BlockedSection`. Wait for it in the fiber that handles the stream, while another
fiber reads the encoder stream:

```crystal
encoder = QPACK::Encoder.new(max_table_capacity: 4096, max_blocked_streams: 100)
decoder = QPACK::Decoder.new(max_table_capacity: 4096, max_blocked_streams: 100)
section = encoder.encode(0, QPACK::Headers.new([{"x-custom", "value"}]))

# The fiber that reads the encoder stream. The bytes may be split anywhere.
spawn do
  encoder.take_instructions.each do |byte|
    decoder.process_encoder_instructions(Bytes[byte])
  end
end

headers =
  case result = decoder.decode(0, section)
  in QPACK::Headers        then result
  in QPACK::BlockedSection then result.wait(timeout: 10.seconds)
  end
headers["x-custom"] # => "value"
```

Without a fiber per stream, use the return value of `process_encoder_instructions`, which lists the
sections that have just become ready.

### Rules

| When | Do |
|---|---|
| after `Encoder#encode` | `Encoder#write_instructions`, then send the section |
| after `Decoder#decode`, `BlockedSection#wait`, `Decoder#process_encoder_instructions` or `Decoder#cancel_stream` | `Decoder#write_instructions` |
| the peer resets a stream, or we stop reading it, before all of its sections were decoded | `Decoder#cancel_stream` |
| we reset a stream on which a section was encoded | `Encoder#cancel_stream(id, sent: ...)` |
| the connection ends, and all instructions that arrived were processed | `Decoder#close`, which wakes up waiting fibers |

Instructions have to be sent in the order in which they were generated. `write_instructions` takes
care of that even if several fibers call it. If you use `take_instructions` instead, let one fiber
do so. There is no required order *between* the instructions and the field sections, but the field
sections of one stream have to stay in order.

RFC 9204 Section 2.1.3 describes how flow control can lead to deadlocks. Give the encoder and
decoder streams their own flow-control credit, and always keep reading them.

### Errors

| Exception | Meaning |
|---|---|
| `QPACK::ConnectionError` | Close the connection with its `code`. One of `DecompressionError` (0x0200), `EncoderStreamError` (0x0201), `DecoderStreamError` (0x0202). |
| `QPACK::FieldSectionTooLargeError` | The headers exceed `max_field_section_size`. Only this message is affected. |
| `QPACK::StreamCancelledError` | A blocked section was given up with `cancel_stream` or `close`. |
| `ArgumentError` | A capacity given to a constructor is above 1 GiB. |

All but the last inherit from `QPACK::Error`.

### Sensitive fields

Compression reveals whether a guessed value is in the table. The encoder never puts these there, and
marks them so that intermediaries do not either:

- fields added with `never_index: true`; the decoder sets this flag too, and re-encoding keeps it
- `authorization` and `proxy-authorization`, or the names passed as `never_index:` to `Encoder.new`
- `cookie` and `set-cookie` with a value shorter than 20 bytes

Longer cookies are indexed, as in browsers.

### Limitations

- The table capacity is fixed once the settings are known; the encoder does not shrink it.
- At most 4096 field sections per connection can be unacknowledged. Further ones do not use the
  dynamic table until some are acknowledged.
- A blocked section is held in memory in compressed form. Limit the size of the HEADERS frames you
  accept, and do not read on in a blocked stream.
- Values are arbitrary bytes. Validating them is up to the HTTP/3 layer.

## Compression

Size in bytes of the [qifs](https://github.com/qpackers/qifs) corpora including instructions.
Acknowledgments arrive three requests late, up to 100 streams may block:

| Corpus | Uncompressed | Capacity | ls-qpack 1.2.1 (Python) | this shard |
|---|---|---|---|---|
| fb-req-hq | 225,875 | 4096 | 52,435 | 51,350 |
| fb-resp-hq | 340,737 | 4096 | 58,878 | 59,346 |
| fb-req-hq | 225,875 | 16,384 | 52,435 | 47,689 |
| fb-resp-hq | 340,737 | 16,384 | 58,937 | 43,091 |

`tools/lsqpack_diff.py` prints more combinations.

## Development

```sh
crystal spec                 # includes all examples in this file and the API documentation
crystal tool format --check src spec tools
ameba

mkdir -p bin
crystal build --release tools/simulate.cr -o bin/simulate
bin/simulate 20000           # randomized delays, splits, reordering and cancellations

crystal build --release tools/fuzz.cr -o bin/fuzz
bin/fuzz 200000

git clone https://github.com/qpackers/qifs
crystal build --release tools/qifs_interop.cr -o bin/qifs_interop
bin/qifs_interop qifs        # sections encoded by six other implementations

pip install -r tools/requirements.txt
crystal build --release tools/lsqpack_driver.cr -o bin/lsqpack_driver
python tools/lsqpack_diff.py bin/lsqpack_driver 800 qifs

crystal build --release tools/benchmark.cr -o bin/benchmark
bin/benchmark
```

## Contributing

1. Fork it (<https://github.com/http-cr/qpack/fork>)
2. Create a branch, add a spec that fails without your change, and make it pass
3. Run the commands above
4. Open a pull request

## Contributors

- [Stephen Belanger](https://github.com/qard) - creator and maintainer

## License

[MIT](LICENSE)
