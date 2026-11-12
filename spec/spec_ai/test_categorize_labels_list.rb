# categorize's labels: is a list of labels; one value that is no list (a
# String among them) is refused rather than taken as a single label.
require "test/unit"
require "carray"

class TestCategorizeLabelsList < Test::Unit::TestCase
  def test_a_value_that_is_no_list_is_refused
    a = CA_OBJECT(["a", "b", "a"])
    ["ab", :a, 1].each do |v|
      assert_raise_message("categorize: labels: is a list of labels (an Array, a CArray or a Range), not a #{v.class}") do
        a.categorize(labels: v)
      end
    end
    assert_raise(TypeError) { a.categorize.categorize(labels: "ab") }
  end

  def test_lists_are_taken
    assert_equal ["a", "b"], CA_OBJECT(["a", "b", "a"]).categorize(labels: ["a", "b"]).labels.to_a
    n = CA_INT32([1, 2, 3])
    assert_equal [1, 2, 3], n.categorize(labels: 1..3).labels.to_a
    assert_equal [1, 3], n.categorize(labels: (1..3).step(2)).labels.to_a
    assert_equal [1, 2, 3], n.categorize(labels: CA_INT32([1, 2, 3])).labels.to_a
  end
end
