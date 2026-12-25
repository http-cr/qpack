require "./spec_helper"

# Compiles and runs every example of the README and of the API documentation,
# and compares each `expression # => value` with what the expression returns.
module DocumentationExamples
  ROOT = Path[__DIR__].parent

  record Example, location : String, code : Array(String)

  def self.all : Array(Example)
    examples = read(ROOT / "README.md", "```crystal", /^/)
    Dir.glob(ROOT / "src/**/*.cr").sort!.each do |path|
      examples.concat(read(Path[path], "```", /^\s*# ?/))
    end
    examples
  end

  private def self.read(path : Path, opening : String, margin : Regex) : Array(Example)
    examples = [] of Example
    current = nil
    File.read_lines(path).each_with_index(1) do |line, number|
      next unless line.matches?(margin)
      line = line.sub(margin, "")
      if current && line == "```"
        examples << current
        current = nil
      elsif current
        current.code << line
      elsif line == opening
        current = Example.new("#{path.relative_to(ROOT)}:#{number}", [] of String)
      end
    end
    examples
  end

  def self.program(examples : Array(Example)) : String
    String.build do |io|
      io << <<-CRYSTAL
        require "./src/qpack"

        def check(location, actual, expected)
          return if actual == expected
          STDERR.puts "\#{location}: got \#{actual.inspect} instead of \#{expected.inspect}"
          exit 1
        end

        CRYSTAL
      examples.each_with_index do |example, index|
        io << "def example_" << index << '\n'
        example.code.each do |line|
          next if line.starts_with?("require ")
          if match = line.match(/^(\s*)([^#].*?)\s+# => (.+)$/)
            io << match[1] << "check(" << example.location.inspect << ", (" << match[2] << "), (" << match[3] << "))\n"
          else
            io << line << '\n'
          end
        end
        io << "end\nexample_" << index << "\nputs " << example.location.inspect << '\n'
      end
    end
  end
end

describe "documentation" do
  it "has only examples that work" do
    examples = DocumentationExamples.all
    examples.count(&.location.starts_with?("README.md")).should be >= 2
    examples.count(&.location.starts_with?("src")).should be >= 10

    program = IO::Memory.new(DocumentationExamples.program(examples))
    output = IO::Memory.new
    status = Process.run(ENV.fetch("CRYSTAL", "crystal"),
      {"run", "--no-color", "--stdin-filename", (DocumentationExamples::ROOT / "examples.cr").to_s},
      chdir: DocumentationExamples::ROOT.to_s, input: program, output: output, error: output)
    fail(output.to_s) unless status.success?
    output.to_s.lines.should eq examples.map(&.location)
  end
end
