require "../spec_helper"

describe QPACK::Headers do
  it "preserves order and duplicates" do
    list = headers({":status", "200"}, {"set-cookie", "a=1"}, {"via", "x"}, {"set-cookie", "b=2"})
    list.to_a.should eq [{":status", "200"}, {"set-cookie", "a=1"}, {"via", "x"}, {"set-cookie", "b=2"}]
    list.size.should eq 4
    list["set-cookie"].should eq "a=1"
    list.get_all("set-cookie").should eq ["a=1", "b=2"]
    list.get_all("server").should be_empty
    list.has_key?("via").should be_true
    list.has_key?("server").should be_false
    list["server"]?.should be_nil
    expect_raises(KeyError, %("server")) { list["server"] }
  end

  it "does not share the array it was created from" do
    pairs = [{"a", "1"}]
    list = QPACK::Headers.new(pairs)
    pairs << {"b", "2"}
    list.size.should eq 1
  end

  it "copies another list with its never-indexed flags" do
    original = QPACK::Headers.new.add("a", "1", never_index: true)
    copy = QPACK::Headers.new(original)
    copy.should eq original
    copy.add("b", "2")
    original.size.should eq 1
  end

  it "compares fields, including the never-indexed flag" do
    headers({"a", "1"}).should eq headers({"a", "1"})
    headers({"a", "1"}).hash.should eq headers({"a", "1"}).hash
    headers({"a", "1"}).should_not eq headers({"a", "2"})
    headers({"a", "1"}).should_not eq QPACK::Headers.new.add("a", "1", never_index: true)
  end

  it "computes the size defined by RFC 9114" do
    QPACK::Headers.new.empty?.should be_true
    QPACK::Headers.new.field_section_size.should eq 0
    headers({"ab", "c"}, {"d", ""}).field_section_size.should eq 35 + 33
  end

  it "converts from and to HTTP::Headers" do
    http = HTTP::Headers{"Accept" => ["a", "b"], "Host" => "x"}
    QPACK::Headers.new(http).to_a.should eq [{"Accept", "a"}, {"Accept", "b"}, {"Host", "x"}]

    headers({":status", "200"}, {"via", "a"}, {"via", "b"}).to_http_headers.should eq HTTP::Headers{"via" => ["a", "b"]}
  end

  it "does not reveal never-indexed values when inspected" do
    list = headers({"a", "1"}).add("authorization", "secret", never_index: true)
    list.inspect.should eq %(QPACK::Headers{"a": "1", "authorization": [never indexed]})
    list.to_s.should eq list.inspect
  end
end
