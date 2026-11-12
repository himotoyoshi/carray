# The `sort:` of unique and the set operations is true or false (nil reads as
# false).  Anything else is refused: a Symbol such as value_counts's :count
# used to be taken as true and give the values sorted by value.

require 'test/unit'
require 'carray'

class TestUniqueSortFlag < Test::Unit::TestCase

  def receivers
    [CA_INT32([3, 1, 3, 2]),
     CA_OBJECT(%w[b a b]).categorize,
     CArray.const_string(%w[b a b])]
  end

  def test_true_false_and_nil
    a = CA_INT32([3, 1, 3, 2])
    assert_equal [1, 2, 3], a.unique(sort: true).to_a
    assert_equal [3, 1, 2], a.unique(sort: false).to_a
    assert_equal [3, 1, 2], a.unique(sort: nil).to_a
    assert_equal [0, 1, 2, 3], a.union([0], sort: true).to_a
  end

  def test_other_values_are_refused
    receivers.each do |r|
      other = r.unique
      [:count, :value, 1, "yes"].each do |bad|
        assert_raise(ArgumentError, "#{r.class} unique #{bad.inspect}") { r.unique(sort: bad) }
        %i[intersection difference union].each do |op|
          assert_raise(ArgumentError, "#{r.class} #{op} #{bad.inspect}") { r.public_send(op, other, sort: bad) }
        end
      end
    end
  end

end
