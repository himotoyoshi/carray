require "test/unit"
require "carray"

# Arrays joined into one (concatenate, stack, meld, CAFrame.concatenate) keep
# their values.  A pair whose common type cannot hold every value of both --
# signed with unsigned integers, or an integer of 32 bits or more with float32
# -- is refused, and the caller names the type to join them in.
class TestPromoteListMixedSign < Test::Unit::TestCase

  def test_mixed_sign_is_refused
    e = assert_raise(CArray::DataTypeError) {
      CArray.concatenate([CA_UINT8([255]), CA_INT8([-1])])
    }
    assert_match(/\Aconcatenate: uint8 and int8 meet in uint8/, e.message)
    assert_match(/int16 holds both/, e.message)
    assert_raise(CArray::DataTypeError) { CArray.stack([CA_UINT8([255]), CA_INT8([-1])]) }
    assert_raise(CArray::DataTypeError) { CArray.meld([CA_UINT8([255]), CA_INT8([-1])]) }
    assert_raise(CArray::DataTypeError) { CArray.promote_list([CA_INT8([1]), CA_UINT8([1])]) }
  end

  def test_named_type_joins_them
    a = CArray.concatenate([CA_UINT8([255]), CA_INT8([-1])], data_type: :int16)
    assert_equal :int16, a.data_type
    assert_equal [255, -1], a.to_a
    assert_equal [[255], [-1]],
                 CArray.stack([CA_UINT8([255]), CA_INT8([-1])], data_type: :int16).to_a
  end

  def test_64_bit_pair_names_object
    e = assert_raise(CArray::DataTypeError) {
      CArray.concatenate([CA_UINT64([2**64 - 1]), CA_INT64([-1])])
    }
    assert_match(/object holds both/, e.message)
    a = CArray.concatenate([CA_UINT64([2**64 - 1]), CA_INT64([-1])], data_type: :object)
    assert_equal [2**64 - 1, -1], a.to_a
  end

  def test_same_signedness_is_unchanged
    assert_equal :uint16, CArray.concatenate([CA_UINT8([1]), CA_UINT16([2])]).data_type
    assert_equal :int16,  CArray.concatenate([CA_INT8([1]), CA_INT16([2])]).data_type
    assert_equal :int16,  CArray.concatenate([CA_UINT8([1]), CA_INT16([2])]).data_type
    assert_equal :float32,
                 CArray.concatenate([CA_INT16([1]), CA_UINT8([2]), CA_FLOAT32([1])]).data_type
  end

  def test_frame_concatenate_refuses_mixed_key_columns
    f = ->(k) { CAFrame.new("k" => k, "v" => CA_INT32([1])) }
    e = assert_raise(CArray::DataTypeError) {
      CAFrame.concatenate(f.(CA_UINT8([255])), f.(CA_INT8([-1])))
    }
    assert_match(/\Aconcatenate: column "k": uint8 and int8/, e.message)
    c = CAFrame.concatenate(f.(CA_UINT8([255]).to_type(:int16)), f.(CA_INT8([-1])))
    assert_equal [255, -1], c["k"].to_a
    assert_equal 2, c.group_by("k").sum.nrow
  end

  def test_frame_promote_names_the_type
    df = CAFrame.new("a" => CA_UINT8([1]), "b" => CA_INT8([-1]))
    e = assert_raise(ArgumentError) { df.promote }
    assert_match(/\Apromote: uint8 and int8/, e.message)
    assert_equal [:int16, :int16], df.promote(:int16).columns.map(&:data_type)
  end

  # An integer of 32 bits or more beside a float32 is matched in float64:
  # float32 holds integers exactly only up to 2**24.  Joined, the pair is
  # refused.
  def test_wide_integers_beside_float32
    assert_equal [false], CA_INT64([16_777_217]).is_in(CA_FLOAT32([16_777_216.0])).to_a
    assert_equal [false], CA_INT32([16_777_217]).is_in(CA_FLOAT32([16_777_216.0])).to_a
    assert_equal [true],  CA_INT32([16_777_216]).is_in(CA_FLOAT32([16_777_216.0])).to_a
    e = assert_raise(CArray::DataTypeError) {
      CArray.concatenate([CA_INT32([16_777_217]), CA_FLOAT32([1.5])])
    }
    assert_match(/float64 holds both/, e.message)
    c = CArray.concatenate([CA_INT32([16_777_217]), CA_FLOAT32([1.5])], data_type: :float64)
    assert_equal [16_777_217.0, 1.5], c.to_a
    assert_equal :float32, CArray.concatenate([CA_INT16([1]), CA_FLOAT32([1.5])]).data_type
  end

  # float64 holds integers exactly only up to 2**53.  A 64-bit integer array
  # joined with float64 (or cmplx128) is refused when it holds a value past
  # that; smaller values join in float64 as before.
  def test_64_bit_integers_beside_float64
    big = CA_INT64([2**53 + 1, 2])
    %w[concatenate meld stack].each do |verb|
      e = assert_raise(CArray::DataTypeError, verb) {
        CArray.send(verb, [big, CA_FLOAT64([1.5, 2.5])])
      }
      assert_match(/\A#{verb}: int64 and float64 meet in float64, which does not hold 9007199254740993/, e.message)
      assert_match(/object holds both/, e.message)
    end
    assert_raise(CArray::DataTypeError) { big.concatenate(CA_FLOAT64([1.5])) }
    assert_raise(CArray::DataTypeError) {
      CArray.concatenate([CA_UINT64([2**63]), CA_CMPLX128([1])])
    }
    assert_equal [9007199254740992.0, -9007199254740992.0, 1.5],
                 CArray.concatenate([CA_INT64([2**53, -2**53]), CA_FLOAT64([1.5])]).to_a
    assert_equal [2**53 + 1, 2, 1.5],
                 CArray.concatenate([big, CA_FLOAT64([1.5])], data_type: :object).to_a
    assert_equal :float64,
                 CArray.concatenate([big, CA_FLOAT64([1.5])], data_type: :float64).data_type
    masked = CA_INT64([2**62, 3])
    masked[0] = UNDEF
    assert_equal [nil, 3.0, 1.5],
                 CArray.concatenate([masked, CA_FLOAT64([1.5])]).to_a.map { |v| v == UNDEF ? nil : v }
  end
end
