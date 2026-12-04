# What an array answers after a raise between attach and detach.
#
# A write that raises part way still pushes back the cells already
# written: an entity has no separate buffer, so those cells are simply
# there, and a view of it answers the same.
#
# Assertions that go through assert_broken pin behaviour that is still
# wrong, and name the correct outcome.  When a fix makes one fail, rewrite
# that test to assert the outcome it names rather than deleting it.

require "test/unit"
require "carray"

class TestAttachWindowRaiseValues < Test::Unit::TestCase

  def assert_broken (actual, broken, fixed)
    assert_equal broken, actual,
                 "no longer broken -- rewrite this test to assert #{fixed}"
  end

  # map! raises part way through a selection.  The selection lets go of
  # the buffer it materialised, so every read afterwards goes to the parent.
  def test_selection_reads_the_parent_after_map_bang_raises
    b = CArray.int32(3, 4).seq
    v = b[b > 3]
    assert_raise(RuntimeError) { v.map! { |x| x == 10 ? raise("block") : x * 100 } }
    b[1, 0] = -7
    assert_equal(-7, v[0])
    assert_equal [[-7, 500, 600], 1093.0], [v.to_a[0, 3], v[0..2].sum]
  end

  # The same raising operation on an entity and on a view of an identical
  # entity leaves the same cells written.
  {
    "map_bang"     => [RuntimeError,  ->(x) { x.map! { |e| e == 5 ? raise("block") : e * 10 } }],
    "store_array"  => [RangeError, ->(x) { x[] = [10, 11, 12, 2**40, 14, 15, 16, 17] }],
    "scatter_add"  => [IndexError,    ->(x) { x.scatter_add!([0, 1, 99], 5) }],
    "map_with_addr" => [RuntimeError, ->(x) { x.map_with_addr! { |e, i| i == 3 ? raise("block") : -e } }],
  }.each do |name, (error, op)|
    define_method("test_#{name}_writes_the_same_cells_through_a_view") do
      entity = CArray.int32(8).seq
      assert_raise(error) { op.(entity) }
      parent = CArray.int32(8).seq
      view   = parent[parent >= 0]
      assert_raise(error) { op.(view) }
      assert_not_equal CArray.int32(8).seq.to_a, entity.to_a, "nothing was written"
      assert_equal entity.to_a, parent.to_a
    end
  end

  def test_object_seq_bang_writes_the_same_cells_through_a_view
    entity = CArray.object(4) { 0 }
    assert_raise(TypeError) { entity.seq!(1, "x") }
    parent = CArray.object(4) { 0 }
    view   = parent[parent.convert(CA_BOOLEAN) { true }]
    assert_raise(TypeError) { view.seq!(1, "x") }
    assert_equal [1, 0, 0, 0], entity.to_a
    assert_equal entity.to_a, parent.to_a
  end

  # A store that fails converting the value clears the cycle check it set,
  # so later accesses are not reported as cyclic references.
  def test_failed_object_store_clears_the_cycle_check
    f = CArray.int32(3).fake(CA_OBJECT)
    assert_raise(ArgumentError) { f[0] = "zz" }
    assert_equal 0, f[1]
    f[2] = 9
    assert_equal [0, 0, 9], f.parent.to_a
  end

  # --- a mask built from operands whose masks cannot be read ------------

  # A CAObject whose mask reads fail until told otherwise.
  class FlakyMask < CAObject
    attr_accessor :fail_mask
    def initialize (bits)
      @src  = CArray.int32(bits.size).seq
      @bits = CA_BOOLEAN(bits)
      super(CA_INT32, [bits.size])
      self.mask = 0
    end
    def create_mask ; end
    def copy_data (d)  ; d[] = @src ; end
    def fetch_addr (a) ; @src[a] ; end
    def mask_copy_data (d)
      raise "mask copy failed" if @fail_mask
      d[] = @bits
    end
  end

  # A lazy node reads its operands' masks each time its mask is read.  When
  # reading one of those raises, nothing is kept: the next read reads them
  # again, rather than finding a half-made answer.
  {
    "binop"  => [->(x, y) { x.lazy + y.lazy },              [true, false, true, true]],
    "bincmp" => [->(x, y) { x.lazy < y.lazy },              [true, false, true, true]],
    "triop"  => [->(x, y) { x.lazy.fma(y.lazy, x.lazy) },   [true, false, true, true]],
    "moncmp" => [->(x, y) { x.lazy.is_nan },                [true, false, false, true]],
  }.each do |name, (build, mask)|
    define_method("test_#{name}_mask_is_built_again_after_a_failed_read") do
      x = FlakyMask.new([1, 0, 0, 1])
      y = FlakyMask.new([0, 0, 1, 0])
      node = build.(x, y)
      x.fail_mask = true
      assert_raise_message("mask copy failed") { node.mask.to_a }
      x.fail_mask = false
      assert_equal mask, node.mask.to_a
    end
  end

  # --- a composite whose parents take the write-back one by one ---------

  # A CAObject whose write-back can be made to fail, as a lazily backed
  # array's does when its I/O fails.
  class FailingSync < CAObject
    attr_accessor :fail_sync
    attr_reader :src
    def initialize (*dim)
      @src = CArray.int32(*dim).seq
      super(CA_INT32, dim)
    end
    def copy_data (d)     ; d[] = @src ; end
    def sync_data (d)
      raise "sync failed" if @fail_sync
      @src[] = d
    end
    def fetch_addr (a)    ; @src[a] ; end
    def store_addr (a, v)
      raise "store failed" if @fail_sync
      @src[a] = v
    end
  end

  # Detaching a stack or a meld writes back to every parent;
  # one parent that refuses keeps no other from receiving its cells.
  {
    "stack" => ->(a, b) { CArray.stack([a, b]) },
    "meld"  => ->(a, b) { CArray.meld(a, b) },
  }.each do |name, build|
    define_method("test_#{name}_writes_back_to_every_parent_when_one_refuses") do
      a = FailingSync.new(3)
      b = FailingSync.new(3)
      view = build.(a, b)
      a.fail_sync = true
      assert_raise_message("sync failed") { view.map! { |v| v + 10 } }
      assert_equal [10, 11, 12], b.src.to_a
      assert_equal [false, false, false], [a, b, view].map(&:attached?)
    end
  end

  # AddressBasis writes each region back when the block ends; a region
  # whose write-back raises keeps no other region from being written, and
  # an exception the block raised is the one that propagates.  Only cells
  # the block changed are written back, so the block changes one in each.
  def test_address_basis_writes_back_every_region_when_one_refuses
    require "fiddle"
    a = FailingSync.new(6)
    b = FailingSync.new(6)
    written = []
    b.define_singleton_method(:sync_data) { |d| written << d.to_a ; super(d) }
    b.define_singleton_method(:store_addr) { |i, v| written << [i, v] ; super(i, v) }
    arrays = [b[1..3], a[1..3]]              # closed last to first: a first
    poke = ->(bases) {
      bases.each { |basis| Fiddle::Pointer.new(basis[:pointer], 4)[0, 4] = [99].pack("l") }
    }
    assert_raise_message("store failed") do
      CArray::AddressBasis.open(arrays, [true, true]) { |bases| poke.(bases) ; a.fail_sync = true }
    end
    a.fail_sync = false
    assert_not_empty written
    assert_equal 99, b.src[1]
    assert_raise_message("block") do
      CArray::AddressBasis.open(arrays, [true, true]) { |bases| poke.(bases) ; a.fail_sync = true ; raise "block" }
    end
    a.fail_sync = false
  end

  # --- a mask made while attached from a parent that cannot answer -------

  # A CAObject that has no mask until one is made, and whose mask reads
  # fail until told otherwise.
  class LateMask < CAObject
    attr_accessor :fail_mask
    def initialize (n)
      @src  = CArray.int32(n).seq
      @bits = CArray.boolean(n) { 0 }
      super(CA_INT32, [n])
    end
    def create_mask ; end
    def copy_data (d)     ; d[] = @src ; end
    def sync_data (d)     ; @src[] = d ; end
    def fetch_addr (a)    ; @src[a] ; end
    def store_addr (a, v) ; @src[a] = v ; end
    def mask_copy_data (d)
      raise "mask copy failed" if @fail_mask
      d[] = @bits
    end
    def mask_sync_data (d) ; @bits[] = d ; end
  end

  # The mask a store makes while the array is attached is taken off again
  # when its read fails, so the array is detached with that error, whether
  # the parent recovers or keeps failing.
  [true, false].each do |keeps_failing|
    define_method("test_failed_mask_inside_a_window_closes_it_#{keeps_failing ? "while_failing" : "after_one_failure"}") do
      src  = LateMask.new(8)
      view = src[1..4]
      assert_raise_message("mask copy failed") do
        view.map! do |x|
          src.fail_mask = true
          view[0] = UNDEF
          x
        end
      end
      src.fail_mask = false unless keeps_failing
      assert_false view.attached?
      src.fail_mask = false
      view.map! { |x| x * 10 }
      assert_equal [0, 10, 20, 30, 40, 5, 6, 7], src.to_a
    end
  end
end
