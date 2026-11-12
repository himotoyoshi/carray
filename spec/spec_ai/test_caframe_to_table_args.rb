# to_table takes precision: and rows: as an Integer, 0 or more, or nil.
require "test/unit"
require "carray"

class TestCAFrameToTableArgs < Test::Unit::TestCase
  def setup
    @df = CAFrame.new("x" => CA_FLOAT64([1.23456, 2.5, 3, 4, 5]))
  end

  def test_precision_is_a_number_of_places
    [1.5, -1, "2"].each do |v|
      assert_raise_message("to_table: precision: is a number of decimal places, 0 or more (got #{v.inspect})") do
        @df.to_table(precision: v)
      end
    end
    assert_match(/1\.23\n/, @df.to_table(precision: 2))
    assert_match(/1\.23456/, @df.to_table(precision: nil))
  end

  def test_rows_is_a_number_of_rows
    [1.5, -1].each do |v|
      assert_raise_message("to_table: rows: is a number of rows, 0 or more (got #{v.inspect})") do
        @df.to_table(rows: v)
      end
    end
    assert_match(/5\.0/, @df.to_table(rows: nil))
    assert_nothing_raised { @df.to_table(rows: 0) }
  end
end
