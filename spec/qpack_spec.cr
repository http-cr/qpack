require "./spec_helper"

describe QPACK do
  it "has a version" do
    QPACK::VERSION.should_not be_nil
  end
end
