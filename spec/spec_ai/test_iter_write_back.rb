# Does a byte a kernel writes reach the user's array?
#
# Every kernel inside carray writes into an array it just allocated, so the
# iterator's WRITE half has only ever been exercised with a fresh entity as
# the destination.  A C extension using the author macros can hand it any
# view.  spec_ai/ext_iter_write/ is that caller, and this file walks the
# matrix it opens up.
#
# A test named `test_F<n>_` pins behaviour that is WRONG, so that the fix
# lands visibly: it is expected to flip, and whoever flips it rewrites it to
# assert the correct behaviour rather than deleting it.  Every other test
# pins behaviour that is correct -- `test_sound_` for the invariant the
# working half rests on, and plain names for what has since been fixed.
#
# The invariant that makes the sound cells sound: in a whole-array walk the
# gather extent and the scatter extent are the same, so what was collected
# is what gets pushed back.  Every broken cell below is a CA_SLAB_AXES path
# that broke that equality -- it gathers slab-sized or fiber-sized and then
# scatters whole-view, or does not scatter at all.
#
# See devel/PROPOSAL_ITER_WRITE_BACK.md.

require "test/unit"
require "carray"

ext_dir = File.expand_path("ext_iter_write", __dir__)
$LOAD_PATH.unshift(ext_dir)
begin
  require "iter_write"
rescue LoadError
  warn "Skipping test_iter_write_back: iter_write not built."
  warn "Build it with: (cd #{ext_dir} && ruby extconf.rb && make)"
  return
end

class TestIterWriteBack < Test::Unit::TestCase

  WRITE        = 0x1
  FIBER_FLAGS  = 0x1 | 0x2 | 0x8   # WRITE | NO_MASK | FIBER_CONTIG

  def base
    CArray.float64(3, 4).seq!(1)
  end

  # Number of cells of the base entity that the fill actually reached.
  def cells_reached (view_of, entry, axis)
    b = base
    v = view_of.call(b)
    before = b.to_a.flatten
    CArray.send(entry, v, axis, -1.0)
    before.zip(b.to_a.flatten).count { |x, y| x != y }
  end

  # Run one case in a child process, because it takes the process down.
  # Returns the child's exit status.
  def status_of (script)
    inc = $LOAD_PATH.map { |d| ["-I", d] }.flatten
    system(RbConfig.ruby, *inc, "-e", script,
           out: File::NULL, err: File::NULL)
    $?
  end

  def child (build_view, entry, axis)
    <<~RUBY
      require "carray"
      require "iter_write"
      b = CArray.float64(3, 4).seq!(1)
      CArray.#{entry}(#{build_view}, #{axis}, -1.0)
    RUBY
  end

  # --- the matrix ------------------------------------------------------

  VIEWS = {
    "entity"    => ->(b) { b },
    "refer"     => ->(b) { b.refer(:float64, [3, 4]) },
    "block"     => ->(b) { b[nil, 1..3] },
    "transpose" => ->(b) { b.transpose },
    "grid"      => ->(b) { b[CA_INT64([0, 2]), CA_INT64([1, 3])] },
    "window"    => ->(b) { b.window(0..1, 0..1) },
    "fake"      => ->(b) { b.fake(:float64) },
    "swap"      => ->(b) { b.swap_bytes },
    "roll"      => ->(b) { b.roll(1, 0) },
    "tile"      => ->(b) { b.tile(1, 1) },
  }

  def test_sound_every_destination_receives_every_write
    VIEWS.each do |name, mk|
      n = mk.call(base).elements
      [0, 1].each do |axis|
        %i[iw_fiber_fill iw_slab_fill].each do |entry|
          b = base
          v = mk.call(b)
          before = b.to_a.flatten
          CArray.send(entry, v, axis, -1.0)
          where = "#{name} #{entry} axis #{axis}"
          assert_equal n, before.zip(b.to_a.flatten).count { |x, y| x != y }, where
          assert_equal [-1.0], v.to_a.flatten.uniq, where
        end
      end
    end
  end

  # A view whose cells are picked per axis (CAGrid, CASelectAxis, CAWindow)
  # over a parent that is itself a view: the walk writes into the parent's
  # attach buffer, which is the parent only for an entity, so the walk
  # syncs it before letting go.  Only the axes along which these views
  # take a write are walked (an index axis in the slab is refused).
  DESCRIPTOR_OVER_VIEW = {
    "grid of transpose"        => [->(b) { b.transpose[CA_SIZE([0, 2, 3]), nil] }, [1]],
    "select_axis of transpose" => [->(b) { b.transpose[CA_BOOLEAN([1, 0, 1, 1]), nil] }, [1]],
    "window of block"          => [->(b) { b[nil, 1..3].window(0..1, 0..1) }, [0, 1]],
    "grid of fake"             => [->(b) { b.fake(:float64)[CA_SIZE([0, 2]), nil] }, [0, 1]],
  }

  def test_a_view_picking_cells_of_a_view_receives_the_write
    DESCRIPTOR_OVER_VIEW.each do |name, (mk, axes)|
      n = mk.call(base).elements
      axes.each do |axis|
        %i[iw_fiber_fill iw_slab_fill].each do |entry|
          assert_equal n, cells_reached(mk, entry, axis), "#{name} #{entry} axis #{axis}"
        end
      end
    end
  end

  # A slab along a shifted or index-selected axis: the per-slab gather of
  # such an axis reads only, so the write takes the transfer walk.  It was
  # refused with rc=3.
  def test_a_view_receives_the_write_along_its_shifted_or_selected_axis
    {
      "shift" => ->(b) { b.shift(1, 0) },
      "grid"  => ->(b) { b[CA_INT64([2, 0]), nil] },
    }.each do |name, mk|
      %i[iw_fiber_fill iw_slab_fill].each do |entry|
        b = base
        CArray.send(entry, mk.call(b), 0, -1.0)
        want = base
        mk.call(want)[] = -1.0
        assert_equal want.to_a, b.to_a, "#{name} #{entry}"
      end
    end
  end

  # A whole-array walk (init_l1) is routed as the per-axis walk is: a
  # selection of a converting view goes by transfer, which writes masked
  # cells as well.  The L1 walk attached the converting view instead, whose
  # write-back skipped the masked cells.
  def test_a_whole_write_through_a_selection_of_a_converting_view_reaches_masked_cells
    b = CArray.int32(3, 4).seq!
    b[1, 1] = UNDEF
    b[2, 3] = UNDEF
    CArray.iw_write_cells(b.fake(:float64)[CA_BOOLEAN([1, 1, 1]), nil], 0, 0)
    assert_equal (1000..1011).to_a, b.value.to_a.flatten
    assert_equal [[false] * 4, [false, true, false, false], [false, false, false, true]],
                 b.mask.to_a
  end

  # A shifted view walked with its shift axis outside the slab: the walk
  # gathers the whole view, and has to scatter all of it back.
  def test_a_shifted_view_receives_the_write_along_its_other_axis
    {
      "shift"     => [->(b) { b.shift(1, 0) }, 1],
      "window"    => [->(b) { b.window(0..2, -1..2) }, 0],
      "shift of transpose" => [->(b) { b.transpose.shift(1, 0) }, 1],
    }.each do |name, (mk, axis)|
      %i[iw_fiber_fill iw_slab_fill].each do |entry|
        b = base
        CArray.send(entry, mk.call(b), axis, -1.0)
        want = base
        mk.call(want)[] = -1.0
        assert_equal want.to_a, b.to_a, "#{name} #{entry} axis #{axis}"
      end
    end
  end

  # The mask cursor of a READ walk is the walk's own copy: writing to it
  # reaches nothing.  A CAStack walked along a parent's own axis used to
  # hand out its parents' live masks.
  def test_a_read_walks_mask_cursor_is_its_own
    {
      "entity" => ->(a, b) { a },
      "stack"  => ->(a, b) { CArray.stack([a, b]) },
    }.each do |name, mk|
      a = base
      a[2, 3] = UNDEF
      b = base
      b[2, 3] = UNDEF
      src = mk.call(a, b)
      (0...src.ndim).each do |axis|
        assert_equal true, CArray.iw_read_poke_mask(src, axis), "#{name} axis #{axis}"
        assert_equal [1, 1], [a.count_masked, b.count_masked], "#{name} axis #{axis}"
      end
    end
  end

  # An L2 walk hands out the mask on every source; on an entity and a
  # CAStride the strided walk used to give none.
  def test_a_strided_walk_hands_out_the_mask
    {
      "entity"    => ->(b) { b },
      "block"     => ->(b) { b[0..1, nil] },
      "transpose" => ->(b) { b.transpose },
      "select"    => ->(b) { b[CA_SIZE([0, 2]), nil] },
    }.each do |name, mk|
      b = base
      b[0, 1] = UNDEF
      v = mk.call(b)
      want = v.is_masked.to_a.flatten.map { |x| x ? 1 : 0 }
      assert_equal want, CArray.iw_strided_mask(v), name
    end
  end

  # The INOUT forms refuse a pair of different shapes before walking.
  def test_inout_refuses_a_shape_mismatch
    a = CArray.float64(2, 3, 4).seq!
    [CArray.float64(2, 4, 3), CArray.float64(2, 3, 5), CArray.float64(24)].each do |out|
      before = out.to_a
      assert_raise(ArgumentError) { CArray.iw_inout_copy(a, out, 0) }
      assert_equal before, out.to_a
    end
    out = CArray.float64(2, 3, 4)
    CArray.iw_inout_copy(a, out, 1)
    assert_equal a.to_a, out.to_a
  end

  # The slab form too, also when the output is a view that would let the
  # walk reach past it into its root.
  def test_slab_inout_refuses_a_shape_mismatch
    a = CArray.float64(5, 4).seq!(100)
    root = CArray.float64(5, 4)
    assert_raise(ArgumentError) { CArray.iw_slab_inout_copy(a, root[0..2, nil], 0) }
    assert_equal [0.0] * 20, root.to_a.flatten
    [CArray.float64(4, 5), CArray.float64(20)].each do |out|
      assert_raise(ArgumentError) { CArray.iw_slab_inout_copy(a, out, 0) }
    end
    out = CArray.float64(5, 4)
    CArray.iw_slab_inout_copy(a, out, 0)
    assert_equal a.to_a, out.to_a
  end

  # The fiber a body leaves with `break` is written back, whether the
  # walk hands out the destination's own memory or a gathered copy.
  def test_the_fiber_left_with_break_is_written_back
    [[->(b) { b }, 1], [->(b) { b }, 0], [->(b) { b.transpose }, 1],
     [->(b) { b.fake(:float64) }, 0]].each do |mk, axis|
      b = base
      CArray.iw_fiber_fill_break(mk.call(b), axis, -1.0)
      assert_equal mk.call(base).shape[axis],
                   b.to_a.flatten.count(-1.0), "axis #{axis}"
    end
  end

  # A view that holds a root cell more than once (a tile, an array stacked
  # or melded with itself) is written as `[]=` writes it: the cells the
  # kernel left alone are not sent back over the copy it did write.
  def test_partial_write_through_a_view_that_repeats_cells
    views = {
      "tile"            => ->(b) { b.tile(2, 1) },
      "tile of tr"      => ->(b) { b.transpose.tile(1, 2) },
      "stack self"      => ->(b) { CArray.stack([b, b]) },
      "stack self view" => ->(b) { CArray.stack([b, b.transpose.transpose]) },
      "meld self"       => ->(b) { CArray.meld(b, b) },
      "slice of tile"   => ->(b) { b.tile(2, 1)[1..4, nil] },
    }
    views.each do |label, mk|
      mk.call(base).ndim.times do |axis|
        b = base
        CArray.iw_fiber_fill_break(mk.call(b), axis, -1.0)
        r = base
        v = mk.call(r)
        n = v.shape[axis]
        idx = Array.new(v.ndim, 0); idx[axis] = nil
        v[*idx] = -1.0
        assert_equal r.to_a, b.to_a, "#{label} axis #{axis}"
      end
    end
  end

  def test_sound_readonly_destination_is_refused
    assert_equal 4, CArray.iw_init_rc(base.lazy + 1, 0, WRITE)
  end

  # --- what the matrix above used to look like --------------------------
  # sync_slab consulted src_kind before alias_mode, so the SRC_ATTACH
  # branch at ca_kernel_iterator.c:2773 ran first and returned.  Two ways
  # that went wrong, both on the fiber form:

  def test_a_fused_fiber_write_reaches_the_array
    # PER_FIBER_FUSED owns no whole-view buffer, so the SRC_ATTACH branch
    # pushed back a NULL one and took the process down.
    st = status_of(child('b.fake(:float64)', "iw_fiber_fill", 1))
    assert_predicate st, :success?
    assert_equal 12, cells_reached(->(b) { b.fake(:float64) }, :iw_fiber_fill, 1)
  end

  def test_a_gathered_fiber_is_scattered_before_the_view_is_pushed_back
    # A non-contiguous fiber is gathered into fiber_data_scratch, and the
    # whole-view push-back used to run without it, so the author's writes
    # stayed in a buffer nobody read.  Outer axis on each of these views
    # is a non-contiguous fiber.
    %w[fake swap roll tile].each do |name|
      assert_equal 12, cells_reached(VIEWS[name], :iw_fiber_fill, 0), name
    end
  end

  # --- F-3: the block macros discard init's return code -----------------
  # ca_kernel_iterator.h:761 and the FIBER family: the rc is dropped and
  # the loop walks a state struct init_l2 returned without writing to.
  # EXPECTED TO FLIP: both children should fail with a Ruby exception
  # (loud refusal), not a signal.

  def test_F3_init_rejects_are_reported_by_init_itself
    assert_equal 2, CArray.iw_init_rc(base, 9, WRITE), "axis out of range"
    assert_equal 2, CArray.iw_init_rc(base, -1, WRITE), "negative axis"
    assert_equal 2, CArray.iw_init_rc(base[base.gt(0)], 1, WRITE), "1-D view, axis 1"
    assert_equal 0, CArray.iw_init_rc(base.shift(1, 0), 0, WRITE), "shift + WRITE"
    assert_equal 0, CArray.iw_init_rc(base.shift(1, 0), 0, 0), "shift READ is fine"
  end

  # A write sends back only the cells the kernel changed.  Two views where
  # sending the whole slab back is wrong: a grid that shows a root row
  # twice (the copy the kernel did not write would overwrite the one it
  # did) and a conversion that does not bring every value back (an int64
  # above 2**53 seen as float64).
  def test_a_whole_write_over_a_repeated_row_keeps_the_written_copy
    r = CArray.float64(3, 4).seq!
    CArray.iw_whole_fill_prefix(r[CA_INT64([0, 0, 2]), nil], 4, -1.0)
    assert_equal [[-1.0] * 4, [4.0, 5.0, 6.0, 7.0], [8.0, 9.0, 10.0, 11.0]], r.to_a
    r = CArray.float64(3, 4).seq!
    CArray.iw_whole_fill_prefix(r[CA_INT64([0, 0]), CA_INT64([2, 2])], 1, -1.0)
    assert_equal [[0.0, 1.0, -1.0, 3.0], [4.0, 5.0, 6.0, 7.0], [8.0, 9.0, 10.0, 11.0]], r.to_a
  end

  def test_a_fiber_write_over_a_lossy_conversion_keeps_the_unwritten_cells
    big = 2**53 + 1
    r = CArray.int64(3, 4) { big }
    CArray.iw_fiber_fill_first(r.fake(:float64), 1, -1.0)
    assert_equal [[-1, big, big, big]] * 3, r.to_a
  end

  # init_l2 walks named axes only.  The whole array is init_l1's walk, and
  # one strided run per innermost row is CA_SLAB_AXES with the last axis.
  def test_init_l2_refuses_the_whole_array_policy
    [base, base.transpose, base[CA_INT64([0, 2]), nil], base.fake(:int32)].each do |v|
      assert_equal 2, CArray.iw_l2_whole_rc(v), v.class.name
    end
  end

  # The header promises CA_ITER_ERR_FLAGS for a NULL source.
  def test_null_source_is_refused
    [[1, 0], [1, WRITE], [2, 0], [2, WRITE]].each do |level, flags|
      assert_equal 3, CArray.iw_null_src_rc(level, flags), "L#{level} flags #{flags}"
    end
  end

  def test_a_rejected_init_says_so
    b = CArray.float64(3, 4).seq!(1)
    {
      "axis past the end" => [b, 9],
      "negative axis"     => [b, -1],
      "axis 1 of a 1-D view" => [b[b.gt(0)], 1],
      "read-only destination" => [b.lazy + 1, 0],
    }.each do |what, (view, axis)|
      e = assert_raise(RuntimeError, what) do
        CArray.iw_slab_fill(view, axis, -1.0)
      end
      assert_match(/kernel iterator: .+ \(rc=\d+\)/, e.message, what)
    end
  end

  def test_a_rejected_init_leaves_the_destination_alone
    a = CArray.float64(3, 4).seq!(1)
    before = a.to_a.flatten
    assert_raise(RuntimeError) { CArray.iw_slab_fill(a, 9, -1.0) }
    assert_equal before, a.to_a.flatten
  end

  def test_a_rejected_init_does_not_depend_on_the_callers_frame
    # init writes the state before it can return, so a caller whose frame
    # is already dirty gets the same refusal as one sitting on clean stack
    # -- it used to get a dead process.
    st = status_of(<<~RUBY)
      require "carray"
      require "iter_write"
      b = CArray.float64(3, 4).seq!(1)
      begin
        CArray.iw_slab_fill_poisoned(b, 9, -1.0)
      rescue RuntimeError
        exit 0
      end
      exit 1
    RUBY
    assert_nil st.termsig, "no signal"
    assert_predicate st, :success?, "refused, not crashed"
  end

  # --- F-4 was: CAStack skipped sync unconditionally --------------------
  # ca_kernel_iterator.c:2795 skips sync for ALIAS_STACK / STACK_OUTER_K,
  # and init_l2 used to pick those modes without looking at CA_KERNEL_WRITE.
  # Declining them for WRITE routes a write destination through the generic
  # SRC_ATTACH path, which gathers and scatters the whole view -- so what is
  # left is F-2, which stack now shares with the rest of that family.

  def test_stack_receives_the_slab_write_on_every_axis
    mk = ->(b) { CArray.stack([b, b.copy], axis: 0) }
    [0, 1, 2].each do |axis|
      assert_equal 12, cells_reached(mk, :iw_slab_fill, axis), "axis #{axis}"
    end
  end

  def test_stack_receives_the_fiber_write_on_every_axis
    mk = ->(b) { CArray.stack([b, b.copy], axis: 0) }
    [0, 1, 2].each do |axis|
      assert_equal 12, cells_reached(mk, :iw_fiber_fill, axis), "axis #{axis}"
    end
  end

  def test_stack_over_view_parents_receives_the_write
    # The case that used to lose the write silently: STACK_OUTER_K aliased
    # parents[k]->ptr, which for a view parent is the attach buffer, and
    # finish detached it without syncing.
    r1 = CArray.float64(3, 8).seq!(1)
    r2 = CArray.float64(3, 8).seq!(100)
    s = CArray.stack([r1[nil, 0...4], r2[nil, 0...4]], axis: 0)
    before = r1.to_a.flatten + r2.to_a.flatten
    CArray.iw_slab_fill(s, 1, -1.0)
    after = r1.to_a.flatten + r2.to_a.flatten
    assert_equal 24, before.zip(after).count { |x, y| x != y }
  end

  def test_masked_stack_receives_the_write_and_keeps_its_mask
    a = CArray.float64(3, 4).seq!(1)
    a[0, 0] = UNDEF
    CArray.iw_slab_fill(CArray.stack([a, CArray.float64(3, 4).seq!(50)], axis: 0),
                        1, -1.0)
    assert_equal 1, a.count_masked
    assert_equal(-1.0, a.value[1, 1])
  end

  # --- the yielded mask is an input ------------------------------------
  # alias_mask is scratch_mask (a ca_copy_data snapshot) at every site that
  # assigns it, and no branch of sync_slab scatters it.  That is the
  # contract, not a defect: a kernel authors its output mask on its own
  # output array with ca_create_mask.  These two pin the halves of the
  # reason it is not worth making writable -- see ca_kernel_iterator.h at
  # ca_iter_state_next_slab.

  def test_a_mask_written_through_the_yield_does_not_reach_the_array
    a = CArray.float64(3, 4).seq!(1)
    a[0, 0] = UNDEF
    yielded = CArray.iw_slab_fill_mask(a, 0, -1.0)
    assert_equal true, yielded, "a mask pointer is handed to the kernel"
    assert_equal 1, a.count_masked, "but writing through it changes nothing"
    assert_equal(-1.0, a.value[1, 1], "while the data half of the same yield lands")
  end

  def test_an_unmasked_destination_yields_no_mask_to_write
    # Why making the yielded mask writable would only be half a feature:
    # there is nothing to write into when the destination has no mask.
    a = CArray.float64(3, 4).seq!(1)
    assert_equal false, CArray.iw_slab_fill_mask(a, 0, -1.0)
    assert_equal 0, a.count_masked
  end

  # A CAObject whose mask lives in a backend: its mask is an entity that
  # hands out a copy when attached and keeps a write only through its sync
  # slot.
  class BackedMask < CAObject
    def initialize (back)
      @back = back
      super(back.data_type, back.shape)
    end
    def create_mask; end
    private
    def fetch_addr (a);         @back.value[a]; end
    def store_addr (a, v);      @back.value[a] = v; end
    def copy_data (d);          d[] = @back.value; end
    def sync_data (d);          @back.value[] = d.value; end
    def mask_fetch_addr (a);    @back.mask[a] ? 1 : 0; end
    def mask_store_addr (a, v); @back.mask[a] = v; end
    def mask_copy_data (d);     d[] = @back.mask; end
    def mask_sync_data (d);     @back.mask[] = d; end
    def mask_fill_data (v);     @back.mask[] = v; end
    def mask_copy_addrs (a, d); d[] = @back.mask[a]; end
    def mask_sync_addrs (a, d); @back.mask[a] = d; end
  end

  def test_a_write_reaches_an_entity_that_attaches_a_copy
    { "mask"            => ->(o) { o.mask },
      "reshaped mask"   => ->(o) { o.reshape(6).mask },
      "transposed mask" => ->(o) { o.mask.transpose } }.each do |name, view|
      back = CArray.int16(2, 3).seq!
      back[0, 1] = UNDEF
      o = BackedMask.new(back)
      o[0, 1] = UNDEF
      CArray.iw_write_byte(view.(o), 0, 0, 1)
      assert_equal [true] * 6, back.mask.to_a.flatten, name
    end
  end

end
