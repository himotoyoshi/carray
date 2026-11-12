# frozen_string_literal: true
#
# The parent of a Face is handed out as a read-only view of its storage,
# whether the Face is written in C (a subclass of CAFace) or in Ruby (a
# CAObject with face: true): a Face is a Face by its flag, not by its class.
# A write through the parent would change the Face's values without the
# Face's conversion.  Inside the Face's class the storage is face_storage,
# and a Face that lets its storage be written names a method for it.

require "test/unit"
require_relative "../../lib/carray"

class TestFaceParentReadOnly < Test::Unit::TestCase

  class Price < CAObject
    def initialize(amounts)
      super(CA_INT64, amounts.shape, parent: amounts, face: true)
    end
    def amounts = face_storage
  end

  class Degrees < CAObject
    def initialize(parent)
      super(CA_FLOAT64, parent.shape, parent: parent, face: true, numeric: true)
    end
  end

  class Plain < CAObject
    def initialize(data)
      @data = data
      super(CA_INT64, data.shape)
    end
    def fetch_index(idx) = @data[*idx]
    def store_index(idx, v) = (@data[*idx] = v)
  end

  RUBY_FACES = {
    "Price"   => -> { Price.new(CA_INT64([3, 1, 2])) },
    "Degrees" => -> { Degrees.new(CA_FLOAT64([3, 1, 2])) },
  }

  def test_the_parent_of_a_ruby_face_is_read_only
    RUBY_FACES.each do |name, make|
      f = make.call
      assert_true f.parent.read_only?, name
      assert_raise(RuntimeError, name) { f.parent[0] = 9 }
      assert_raise(RuntimeError, name) { f.parent.fill(9) }
      assert_raise(RuntimeError, name) { f[1..2].parent[0] = 9 }
      assert_equal [3, 1, 2], f.to_a.map(&:to_i), name
    end
  end

  def test_the_parent_reads_the_storage
    RUBY_FACES.each do |name, make|
      f = make.call
      assert_equal f.send(:face_storage).to_a, f.parent.to_a, name
      assert_equal f.send(:face_storage).data_type, f.parent.data_type, name
      assert_false f.parent.face?, name
      assert_equal (f.parent + 1).to_a, (f.send(:face_storage) + 1).to_a, name
    end
  end

  def test_the_storage_is_written_through_face_storage
    amounts = CA_INT64([3, 1, 2])
    pr = Price.new(amounts)
    pr.amounts[0] = 9
    assert_equal [9, 1, 2], pr.to_a
    assert_equal [9, 1, 2], amounts.to_a
  end

  def test_the_face_itself_is_still_written
    RUBY_FACES.each do |name, make|
      f = make.call
      f[0] = 7
      assert_equal 7, f[0].to_i, name
    end
  end

  def test_a_c_face_is_unchanged
    t = CA_INT64([1, 2]).time(unit: :D)
    assert_true t.parent.read_only?
    assert_raise(RuntimeError) { t.parent[0] = 0 }
  end

  def test_an_array_that_is_not_a_face_keeps_its_parent
    a = CA_INT64([1, 2, 3])
    v = a[0..1]
    assert_true v.parent.equal?(a)
    v.parent[0] = 9
    assert_equal 9, a[0]

    data = CA_INT64([1, 2])
    o = Plain.new(data)
    assert_false o.face?
    assert_nil o.parent
    assert_nil a.parent
  end
end
