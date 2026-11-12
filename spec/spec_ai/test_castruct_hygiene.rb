require "test/unit"
require "carray"

# Coverage for the Step 1 hygiene fixes landed in lib/carray/struct.rb
# 2026-05-21.  Each case documents the previously-buggy or surprising
# behaviour and asserts the corrected one.

class TestCAStructHygiene < Test::Unit::TestCase

  # (a) Builder must reject duplicate member names instead of silently
  # overwriting the earlier MEMBER_TABLE entry and producing a MEMBERS
  # list with a repeated name.
  def test_builder_rejects_duplicate_member_names
    assert_raise(CAStruct::DefinitionError) do
      CArray.struct { int8 :x; int8 :x }
    end
  end

  def test_builder_rejects_duplicate_across_methods
    assert_raise(CAStruct::DefinitionError) do
      CArray.struct { int8 :x; float32 :x }
    end
  end

  # (b) decode(CArray) used to alias the input CArray.  After 3.0 it
  # copies the bytes; subsequent mutation of the source must not
  # propagate into the struct.
  def test_decode_with_carray_does_not_alias
    klass  = CArray.struct(:pack => 1) { int32 :a }
    source = klass.new(42).encode      # 4-byte binary
    ca     = CArray.uint8(source.bytesize)
    ca.load_binary(source)
    s = klass.new
    s.decode(ca)
    assert_equal(42, s.a)
    # mutate the source CArray — pre-3.0 aliasing would have changed
    # s.a; post-3.0 the decode copies and s.a stays 42.
    ca[0] = 0
    assert_equal(42, s.a)
  end

  # (c) `to_s` is no longer aliased to encode (which returned raw
  # bytes).  Calling to_s must not return arbitrary binary.
  def test_to_s_is_not_binary_dump
    klass = CArray.struct(:pack => 1) { int32 :a }
    s     = klass.new(42)
    out   = s.to_s
    # to_s should be a human-readable identifier, not the raw 4-byte
    # int32 representation.  The encoded form is still available via
    # #encode, so we just check the two forms differ.
    refute_equal(s.encode, out)
  end

  # (d) `==` is unchanged but must remain selective.
  def test_equality_with_other_class
    klass = CArray.struct(:pack => 1) { int32 :a }
    refute_equal(klass.new(42), {a: 42})
    refute_equal(klass.new(42), [42])
  end

  # (e) Hash-form initializer must reject unknown keys with a clear
  # error listing them.  Pre-3.0 behaviour was NoMethodError via
  # accidental dispatch.
  def test_hash_init_rejects_unknown_keys
    klass = CArray.struct(:pack => 1) { int32 :a; int32 :b }
    err = assert_raise(ArgumentError) { klass.new(a: 1, bogus: 2) }
    assert_match(/bogus/, err.message)
  end

  # (f) CAStruct.[] must reject too many positional arguments instead
  # of silently dropping the tail (the parallel #new already rejected
  # them).
  def test_class_index_constructor_rejects_extra_args
    klass = CArray.struct(:pack => 1) { int32 :a; int32 :b }
    assert_raise(ArgumentError) { klass[1, 2, 3] }
  end

  def test_class_index_constructor_accepts_partial_args
    klass = CArray.struct(:pack => 1) { int32 :a; int32 :b }
    s = klass[1]   # explicit "only :a was provided"
    assert_equal(1, s.a)
  end

  # (h) eql? and hash work, allowing struct instances as Hash keys
  # and Set members.
  def test_eql_and_hash_as_hash_key
    klass = CArray.struct(:pack => 1) { int32 :a; int32 :b }
    a     = klass.new(1, 2)
    b     = klass.new(1, 2)
    c     = klass.new(1, 3)
    assert(a.eql?(b))
    refute(a.eql?(c))
    assert_equal(a.hash, b.hash)
    h = { a => "first" }
    assert_equal("first", h[b])  # b retrieves via eql?/hash
    refute(h.key?(c))
  end

  # (k) typed methods must raise on no-args call (catches typos /
  # forgotten member names).
  def test_typed_method_requires_at_least_one_arg
    assert_raise(CAStruct::DefinitionError) do
      CArray.struct { int32 }
    end
  end

  # (g) typo fix: error message now says "unknown" not "unkown".
  def test_decode_with_invalid_input_uses_typed_error
    klass = CArray.struct(:pack => 1) { int32 :a }
    err = assert_raise(CAStruct::DecodeError) do
      klass.new.decode(123)
    end
    assert_match(/unknown/, err.message)
    refute_match(/unkown/, err.message)
  end

  # Error class hierarchy: a single rescue CAStruct::Error catches
  # both DefinitionError and DecodeError.
  def test_error_hierarchy
    assert(CAStruct::DefinitionError < CAStruct::Error)
    assert(CAStruct::DecodeError     < CAStruct::Error)
    caught = nil
    begin
      CArray.struct { int8 :x; int8 :x }
    rescue CAStruct::Error => e
      caught = e
    end
    assert_kind_of(CAStruct::DefinitionError, caught)
  end

  # An element owns its bytes: a copy does not write into the original.
  def test_dup_and_clone_copy_the_bytes
    st = CArray.struct { int32 :x; float64 :y }
    a = st.new(1, 2.0)
    [a.dup, a.clone].each do |b|
      b["x"] = 99
      assert_equal 1, a["x"]
      assert_equal 99, b["x"]
    end
  end

  # swap_bytes swaps each member, as a record array's swap_bytes does,
  # rather than reversing the whole record.
  def test_swap_bytes_swaps_each_member
    st = CArray.struct { int32 :x; cmplx64 :z }
    s = st.new(1, Complex(1.0, 0.0))
    t = s.swap_bytes
    assert_equal 16777216, t["x"]
    assert_equal s, t.swap_bytes
    r = CARecord.new(st, 1); r[0] = s
    assert_equal r.swap_bytes[0], t
    s.swap_bytes!
    assert_equal t, s
  end

  # A frozen element refuses every write.
  def test_frozen_element_refuses_writes
    st = CArray.struct { int32 :x; float64 :y; fixlen :s, bytes: 4 }
    f = st.new(1, 2.0, "abcd").freeze
    assert_raise(FrozenError) { f["x"] = 5 }
    assert_raise(FrozenError) { f["y"] = 5.0 }
    assert_raise(FrozenError) { f["s"] = "wxyz" }
    assert_raise(FrozenError) { f.decode(st.new(7).encode) }
    assert_raise(FrozenError) { f.swap_bytes! }
    assert_equal [1, 2.0, "abcd"], f.values
    assert_equal 1, f.dup["x"]
    g = f.dup
    g["x"] = 3
    assert_equal 3, g["x"]
  end

  # == compares the record's bytes, as eql? and a record array's eq do.
  def test_equality_is_by_bytes
    st = CArray.struct { float64 :v }
    nan = st.new(Float::NAN)
    assert_equal true, nan == st.decode(nan.encode)
    assert_equal false, st.new(0.0) == st.new(-0.0)
    padded = CArray.struct { int8 :a; int32 :b }
    p1 = padded.new(1, 2)
    bytes = p1.encode.dup
    bytes.setbyte(1, 0xff)
    p2 = padded.decode(bytes)
    assert_equal p1.values, p2.values
    assert_equal false, p1 == p2
    assert_equal p1.eql?(p2), p1 == p2
  end

  def test_each_each_pair_and_to_h
    st = CArray.struct { int32 :x; float64 :y }
    s = st.new(1, 2.0)
    assert_equal [1, 2.0], s.each.to_a
    assert_equal [[:x, 1], [:y, 2.0]], s.each_pair.to_a
    assert_same s, s.each { }
    assert_same s, s.each_pair { }
    assert_equal({ x: 1, y: 2.0 }, s.to_h)
    assert_equal 2, s.each.size
    refute_respond_to s, :to_ptr
  end

  # An element has no mask: UNDEF is refused for every kind of member.
  def test_undef_is_refused_for_every_member
    inner = CArray.struct { int16 :p }
    st = CArray.struct {
      int32 :k; fixlen :s, bytes: 2
      array :v, type: CArray.int32(2); struct :in, type: inner
    }
    s = st.new(1, "ab")
    %i[k s v in].each do |m|
      assert_raise(TypeError, m.to_s) { s[m] = UNDEF }
    end
    assert_equal "ab", s["s"]
    assert_equal s, st.decode(s.encode)
  end

  # A nested member reads as an element over the parent's bytes: writing to
  # it writes to the parent, as writing to an array member does.
  def test_nested_member_is_a_view_on_the_parent
    inner = CArray.struct { int32 :a; int32 :b }
    outer = CArray.struct { int32 :k; struct :in, type: inner; array :v, type: CArray.int32(2) }
    s = outer.new(1, inner.new(2, 3))
    s["in"]["a"] = 5
    assert_equal [5, 3], s["in"].values
    x = s["in"]
    x["b"] = 7
    assert_equal [5, 7], s["in"].values
    s["v"][1] = 9
    assert_equal [0, 9], s["v"].to_a
    deep = CArray.struct { struct :o, type: outer }.new
    deep["o"]["in"]["b"] = 42
    assert_equal 42, deep["o"]["in"]["b"]
    c = s["in"].dup                  # a copy owns its bytes
    c["a"] = 0
    assert_equal 5, s["in"]["a"]
    s.freeze
    assert_raise(FrozenError) { s["in"]["a"] = 1 }
  end

  # A member named like a method of the element gets no accessor, so the
  # element keeps its method; the member is read as s["name"].
  def test_member_named_like_a_method_keeps_the_method
    st = CArray.struct { int32 :hash; int32 :size; int32 :class; int32 :lat }
    s = st.new(1, 2, 3, 4)
    assert_equal st, s.class
    assert_equal 4, s.size                      # the member count
    assert_equal 1, s["hash"]
    assert_equal 3, s["class"]
    assert_equal 4, s.lat
    assert_equal :hit, { s => :hit }[st.new(1, 2, 3, 4)]
    assert_equal s, st.new(1, 2, 3, 4)
    s["hash"] = 9
    assert_equal 9, s["hash"]
    init = CArray.struct { int32 :initialize; int32 :b }
    assert_equal 7, init.new(7, 8)["initialize"]
  end

  # pack: 1 packs the members; a packing bound other than 1 is refused,
  # not read as 1.
  def test_pack_accepts_nil_or_one
    assert_equal 8, CArray.struct(pack: nil) { int8 :a; int32 :b }::DATA_SIZE
    assert_equal 5, CArray.struct(pack: 1) { int8 :a; int32 :b }::DATA_SIZE
    [2, 4, 0, 1.0, true].each do |n|
      assert_raise(CAStruct::DefinitionError) { CArray.struct(pack: n) { int8 :a } }
    end
  end

end
