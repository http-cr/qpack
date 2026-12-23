require "../spec_helper"

# Official IETF QPACK Offline Interop Suite (qpackers/qifs)
# Set QIFS_DIR=/path/to/qifs (defaults to /tmp/external_suites/qifs)
private def parse_qif_file(path : String) : Array(Array(Tuple(String, String)))
  blocks = Array(Array(Tuple(String, String))).new
  current = Array(Tuple(String, String)).new

  File.each_line(path) do |line|
    next if line.starts_with?('#')
    if line.empty?
      unless current.empty?
        blocks << current
        current = Array(Tuple(String, String)).new
      end
    else
      if tab = line.index('\t')
        current << {line[0, tab], line[tab + 1..]}
      end
    end
  end
  blocks << current unless current.empty?
  blocks
end

describe "External Validation: qpackers/qifs (QPACK Offline Interop)" do
  qifs_dir = ENV["QIFS_DIR"]? || "/tmp/external_suites/qifs"

  if Dir.exists?(qifs_dir)
    %w[nghttp3 ls-qpack proxygen quinn f5].each do |impl|
      impl_dir = File.join(qifs_dir, "encoded", "qpack-05", impl)
      next unless Dir.exists?(impl_dir)

      it "decodes official qpack-05 interop files from #{impl}" do
        files = Dir.glob(File.join(impl_dir, "*.out.*")).sort
        files.should_not be_empty

        decoded_files = 0
        files.each do |enc_path|
          base = File.basename(enc_path)
          # Format: <qif_name>.out.<max_table_capacity>.<max_blocked_streams>.<ack_mode>
          match = base.match(/^(.+)\.out\.(\d+)\.(\d+)\.(\d+)$/)
          next unless match

          qif_name = match[1]
          max_table_cap = match[2].to_i32
          max_blocked = match[3].to_i32
          qif_path = File.join(qifs_dir, "qifs", "#{qif_name}.qif")
          next unless File.exists?(qif_path)

          expected_blocks = parse_qif_file(qif_path)
          decoder = QPACK::Decoder.new(max_table_size: max_table_cap, max_blocked_streams: Math.max(max_blocked, 100))
          decoded_by_stream = Hash(UInt64, Array(Tuple(String, String))).new

          File.open(enc_path, "rb") do |io|
            loop do
              header = uninitialized StaticArray(UInt8, 12)
              n = io.read_fully?(header.to_slice)
              break if n.nil?

              hdr_io = IO::Memory.new(header.to_slice, writable: false)
              stream_id = hdr_io.read_bytes(UInt64, IO::ByteFormat::BigEndian)
              length = hdr_io.read_bytes(UInt32, IO::ByteFormat::BigEndian)
              payload = Bytes.new(length.to_i32)
              io.read_fully(payload) if length > 0

              if stream_id == 0_u64
                unblocked = decoder.process_encoder_instructions(payload)
                unblocked.each do |sid, hdrs|
                  decoded_by_stream[sid] = hdrs.to_a
                end
              else
                res = decoder.decode(payload, stream_id: stream_id)
                if res.success? && (hdrs = res.headers)
                  decoded_by_stream[stream_id] = hdrs.to_a
                elsif !res.blocked?
                  fail "QPACK decode error in #{impl}/#{base} stream=#{stream_id}: #{res.error}"
                end
              end
            end
          end

          decoded_by_stream.size.should eq(expected_blocks.size), "Stream count mismatch in #{impl}/#{base}"
          expected_blocks.each_with_index do |exp, idx|
            sid = (idx + 1).to_u64
            decoded_by_stream[sid].should eq(exp), "Header mismatch in #{impl}/#{base} stream=#{sid}"
          end
          decoded_files += 1
        end

        decoded_files.should be > 0
      end
    end

    it "round-trips all official QIF corpora through QPACK::Encoder and QPACK::Decoder" do
      qif_files = Dir.glob(File.join(qifs_dir, "qifs", "*.qif")).sort
      qif_files.should_not be_empty

      qif_files.each do |qif_path|
        blocks = parse_qif_file(qif_path)
        encoder = QPACK::Encoder.new(max_table_size: 4096, max_blocked_streams: 100)
        decoder = QPACK::Decoder.new(max_table_size: 4096, max_blocked_streams: 100)

        blocks.each_with_index do |block, idx|
          stream_id = (idx + 1).to_u64
          fs, enc_instr, ric, _blocks = encoder.encode(block, stream_id: stream_id)
          decoder.process_encoder_instructions(enc_instr) unless enc_instr.empty?
          res = decoder.decode(fs, stream_id: stream_id)
          res.success?.should be_true, "Failed decoding #{File.basename(qif_path)} block #{idx}: #{res.error}"
          res.headers.not_nil!.to_a.should eq(block)
          if ric > 0
            ack = decoder.section_acknowledgment(stream_id)
            encoder.process_decoder_instructions(ack)
          end
        end
      end
    end
  end
end
