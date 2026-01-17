require "../spec_helper"

describe QPACK::StaticTable do
  describe ".size" do
    it "has exactly 99 entries" do
      QPACK::StaticTable.size.should eq(99)
    end
  end

  describe ".get" do
    it "retrieves entries by 0-based index (QPACK uses 0-based indexing)" do
      QPACK::StaticTable.get(0).should eq({":authority", ""})
      QPACK::StaticTable.get(1).should eq({":path", "/"})
      QPACK::StaticTable.get(15).should eq({":method", "CONNECT"})
      QPACK::StaticTable.get(17).should eq({":method", "GET"})
      QPACK::StaticTable.get(25).should eq({":status", "200"})
      QPACK::StaticTable.get(98).should eq({"x-frame-options", "sameorigin"})
    end

    it "returns nil for invalid indices" do
      QPACK::StaticTable.get(-1).should be_nil
      QPACK::StaticTable.get(99).should be_nil
      QPACK::StaticTable.get(100).should be_nil
    end
  end

  describe ".[]" do
    it "retrieves entries by 0-based array index" do
      QPACK::StaticTable[0].should eq({":authority", ""})
      QPACK::StaticTable[1].should eq({":path", "/"})
      QPACK::StaticTable[98].should eq({"x-frame-options", "sameorigin"})
    end
  end

  describe ".find" do
    it "finds exact name-value matches" do
      QPACK::StaticTable.find(":method", "GET").should eq(17)
      QPACK::StaticTable.find(":status", "200").should eq(25)
      QPACK::StaticTable.find("content-type", "application/json").should eq(46)
    end

    it "returns nil when no match found" do
      QPACK::StaticTable.find(":method", "INVALID").should be_nil
      QPACK::StaticTable.find("nonexistent", "header").should be_nil
    end

    it "distinguishes between different values for same name" do
      QPACK::StaticTable.find(":method", "GET").should eq(17)
      QPACK::StaticTable.find(":method", "POST").should eq(20)
      QPACK::StaticTable.find(":method", "DELETE").should eq(16)
    end
  end

  describe ".find_name" do
    it "finds entries by name only" do
      QPACK::StaticTable.find_name(":authority").should eq(0)
      QPACK::StaticTable.find_name(":path").should eq(1)
      QPACK::StaticTable.find_name("cookie").should eq(5)
    end

    it "returns first match when multiple entries have same name" do
      # :method has multiple entries (CONNECT, DELETE, GET, HEAD, OPTIONS, POST, PUT)
      QPACK::StaticTable.find_name(":method").should eq(15) # CONNECT is first
    end

    it "returns nil when name not found" do
      QPACK::StaticTable.find_name("nonexistent-header").should be_nil
    end
  end

  describe ".find_all_by_name" do
    it "finds all indices with given name" do
      methods = QPACK::StaticTable.find_all_by_name(":method")
      methods.should eq([15, 16, 17, 18, 19, 20, 21]) # CONNECT, DELETE, GET, HEAD, OPTIONS, POST, PUT

      statuses = QPACK::StaticTable.find_all_by_name(":status")
      statuses.size.should be > 10 # Multiple status codes
      statuses.should contain(25)  # 200
      statuses.should contain(27)  # 404
    end

    it "returns empty array when name not found" do
      QPACK::StaticTable.find_all_by_name("nonexistent").should eq([] of Int32)
    end

    it "returns single entry for unique names" do
      QPACK::StaticTable.find_all_by_name(":authority").should eq([0])
      QPACK::StaticTable.find_all_by_name(":path").should eq([1])
    end
  end

  describe "common entries" do
    it "includes common HTTP/3 pseudo-headers" do
      QPACK::StaticTable.get(0).should eq({":authority", ""})
      QPACK::StaticTable.get(1).should eq({":path", "/"})
      QPACK::StaticTable.find(":scheme", "https").should eq(23)
    end

    it "includes common HTTP methods" do
      QPACK::StaticTable.find(":method", "GET").should eq(17)
      QPACK::StaticTable.find(":method", "POST").should eq(20)
      QPACK::StaticTable.find(":method", "PUT").should eq(21)
      QPACK::StaticTable.find(":method", "DELETE").should eq(16)
      QPACK::StaticTable.find(":method", "HEAD").should eq(18)
      QPACK::StaticTable.find(":method", "OPTIONS").should eq(19)
      QPACK::StaticTable.find(":method", "CONNECT").should eq(15)
    end

    it "includes common status codes" do
      QPACK::StaticTable.find(":status", "200").should eq(25)
      QPACK::StaticTable.find(":status", "404").should eq(27)
      QPACK::StaticTable.find(":status", "500").should eq(71)
      QPACK::StaticTable.find(":status", "304").should eq(26)
    end

    it "includes common content types" do
      QPACK::StaticTable.find("content-type", "application/json").should eq(46)
      QPACK::StaticTable.find("content-type", "text/html; charset=utf-8").should eq(52)
      QPACK::StaticTable.find("content-type", "text/plain").should eq(53)
    end

    it "includes common cache control directives" do
      QPACK::StaticTable.find("cache-control", "max-age=0").should eq(36)
      QPACK::StaticTable.find("cache-control", "no-cache").should eq(39)
      QPACK::StaticTable.find("cache-control", "no-store").should eq(40)
    end
  end
end
