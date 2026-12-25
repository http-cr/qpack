# Reader for the QIF format of https://github.com/qpackers/qifs: one field per
# line, name and value separated by a tab, sections separated by empty lines.
module QIF
  def self.read(path : String) : Array(Array({String, String}))
    sections = [] of Array({String, String})
    section = [] of {String, String}
    File.each_line(path) do |line|
      if line.empty?
        sections << section unless section.empty?
        section = [] of {String, String}
      elsif !line.starts_with?('#')
        name, value = line.split('\t', 2)
        section << {name, value}
      end
    end
    sections << section unless section.empty?
    sections
  end
end
