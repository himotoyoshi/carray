# frozen_string_literal: true
#
# A Face written in Ruby (a CAObject with face: true) whose surface data type
# is its storage's -- a numeric: true Face, or one over object cells -- is
# written as a whole by the operations that fill every cell: a store of an
# array of another data type, seq!.  Those writes reach the storage, as a
# write of a part does.

require "test/unit"
require_relative "../../lib/carray"

class TestCAObjectFaceWholeWrite < Test::Unit::TestCase

  class Degrees < CAObject
    def initialize(parent)
      super(parent.data_type, parent.shape, parent: parent, face: true, numeric: true)
    end
  end

  class Tags < CAObject
    def initialize(parent)
      super(CA_OBJECT, parent.shape, parent: parent, face: true)
    end
  end

  SOURCES = {
    int64:   -> { CA_INT64([5, 6, 7, 8]) },
    int32:   -> { CA_INT32([5, 6, 7, 8]) },
    uint8:   -> { CA_UINT8([5, 6, 7, 8]) },
    float32: -> { CA_FLOAT32([5, 6, 7, 8]) },
    float64: -> { CA_FLOAT64([5, 6, 7, 8]) },
  }

  def degrees
    storage = CA_FLOAT64([3, 1, 3, 2])
    [Degrees.new(storage), storage]
  end

  def test_whole_store_of_another_numeric_type
    SOURCES.each do |name, make|
      face, storage = degrees
      face[] = make.call
      assert_equal [5.0, 6.0, 7.0, 8.0], storage.to_a, name.to_s
      assert_equal [5.0, 6.0, 7.0, 8.0], face.to_a,    name.to_s
    end
  end

  def test_whole_store_is_the_store_of_every_cell
    SOURCES.each do |name, make|
      whole, s1 = degrees
      part,  s2 = degrees
      whole[]     = make.call
      part[0..3]  = make.call
      assert_equal s2.to_a, s1.to_a, name.to_s
    end
  end

  def test_whole_store_of_a_masked_source
    face, storage = degrees
    src = CA_INT64([5, 6, 7, 8])
    src[1] = UNDEF
    face[] = src
    assert_equal [5.0, UNDEF, 7.0, 8.0], storage.to_a
    assert_equal [5.0, UNDEF, 7.0, 8.0], face.to_a
  end

  def test_whole_store_of_a_view
    face, storage = degrees
    face[] = CA_INT32([5, 6, 7, 8]).flip
    assert_equal [8.0, 7.0, 6.0, 5.0], storage.to_a
  end

  def test_whole_store_into_a_face_over_a_view
    root = CA_FLOAT64([0, 3, 1, 3, 2, 0])
    face = Degrees.new(root[1..4])
    face[] = CA_INT64([5, 6, 7, 8])
    assert_equal [0.0, 5.0, 6.0, 7.0, 8.0, 0.0], root.to_a
    face[] = CA_INT64([1, 2, 3, 4])
    assert_equal [0.0, 1.0, 2.0, 3.0, 4.0, 0.0], root.to_a
  end

  def test_whole_store_into_a_slice_of_the_face
    face, storage = degrees
    face[1..2][] = CA_INT64([8, 9])
    assert_equal [3.0, 8.0, 9.0, 2.0], storage.to_a
  end

  def test_seq_bang
    face, storage = degrees
    face.seq!
    assert_equal [0.0, 1.0, 2.0, 3.0], storage.to_a
    face.seq!(10, 2)
    assert_equal [10.0, 12.0, 14.0, 16.0], storage.to_a
  end

  def test_object_storage
    storage = CA_OBJECT(%w[a b c d])
    face    = Tags.new(storage)
    face[] = CA_INT64([5, 6, 7, 8])
    assert_equal [5, 6, 7, 8], storage.to_a
  end

  def test_repeated_whole_writes
    face, storage = degrees
    20.times do |i|
      face[] = CA_INT64([i, i, i, i])
      assert_equal [i.to_f] * 4, storage.to_a
    end
  end

end
