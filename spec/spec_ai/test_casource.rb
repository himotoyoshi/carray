# CASource — abstract marker class for parentless generate-entities.
#
# Two things are pinned here:
#
#   1. CASource itself: a class under CArray (not under CAView), sealed
#      against instantiation, carrying no behaviour of its own.
#   2. That a source class registered from outside the core works as a
#      CArray.  CASmokeSource (spec_ai/ext_source_smoke/) is an
#      external-bridge source over a buffer owned by a Ruby String:
#      CA_REAL_ARRAY, plain CArray prefix, no parent, complete operation
#      table of its own, cold at rest.
#
# The lifecycle assertions are the interesting half. A source over a
# foreign buffer has to notice when the backend re-shapes that buffer
# underneath it, and the only way that check runs on *every* path is to
# leave `ptr` NULL at rest: while `ptr` is published the core moves bytes
# straight through it and the source's own slots are bypassed. What is
# pinned here is that the guard fires everywhere, that a revoked buffer
# is refused everywhere, and that overlapping attach windows still work
# (which needs the fixture's hold counting, since entities carry no
# attach reference count of their own).
#
# See devel/PROPOSAL_CASOURCE.md §10.1.

require "test/unit"
require "tempfile"
require "carray"

ext_dir = File.expand_path("ext_source_smoke", __dir__)
$LOAD_PATH.unshift(ext_dir)
begin
  require "source_smoke"
rescue LoadError
  warn "Skipping test_casource: source_smoke not built."
  warn "Build it with: (cd #{ext_dir} && ruby extconf.rb && make)"
  return
end

class TestCASourceAbstract < Test::Unit::TestCase

  def test_placement_in_hierarchy
    assert_equal CArray, CASource.superclass
    assert_false CASource.ancestors.include?(CAView)
  end

  def test_not_instantiable
    assert_raise(TypeError) { CASource.new }
  end

  def test_carries_no_own_methods
    # The class is a marker: everything a source does comes from its own
    # obj_type, so CASource must add nothing to CArray but the Marshal
    # hook it shares with a view and a wrap.
    assert_equal [], CASource.instance_methods(false)
    assert_equal [], CASource.singleton_methods(false) - [:_load]
  end

end

class TestCASourceSubclass < Test::Unit::TestCase

  def setup
    @str = ("\0" * 12).dup
    @src = CASmokeSource.new(@str, [3, 4])
    @src.seq!(1)
  end

  # A source borrows its memory, as a wrap does: Marshal writes its values
  # and loads them as a plain array.
  def test_marshal_loads_a_plain_array
    back = Marshal.load(Marshal.dump(@src))
    assert_equal CArray, back.class
    assert_equal @src.to_a, back.to_a
  end

  # ----- identity -----------------------------------------------------

  def test_is_a_source_and_a_carray
    assert_kind_of CASource, @src
    assert_kind_of CArray, @src
    assert_false @src.is_a?(CAView)
  end

  def test_declares_itself_an_entity
    assert_true @src.entity?
  end

  def test_shape_and_data_type
    assert_equal [3, 4], @src.shape
    assert_equal CA_UINT8, @src.data_type
  end

  # ----- the foreign buffer is the storage ----------------------------

  def test_reads_the_owner_bytes
    assert_equal (1..12).to_a, @src.to_a.flatten
  end

  def test_writes_through_to_the_owner
    @src[1, 2] = 99
    assert_equal 99, @str.bytes[6]
  end

  def test_block_write_reaches_the_owner
    @src[1..2, 1..2] = 0
    assert_equal [1, 2, 3, 4, 5, 0, 0, 8, 9, 0, 0, 12], @str.bytes
  end

  def test_owner_write_is_seen_by_the_source
    @str.setbyte(0, 200)
    assert_equal 200, @src[0, 0]
  end

  # ----- the ordinary CArray surface ----------------------------------

  def test_reduction
    assert_equal 78, @src.sum
    assert_equal 12, @src.max
  end

  def test_per_axis_reduction
    assert_equal [15, 18, 21, 24], @src.sum(axis: 0).to_a
  end

  def test_binop_with_an_entity
    other = CArray.uint8(3, 4) { |i| 1 }
    assert_equal (2..13).to_a, (@src + other).to_a.flatten
  end

  def test_sort_and_order
    assert_equal (1..12).to_a, @src.sort.to_a
    assert_equal 11, @src.max_index
  end

  def test_views_over_a_source
    v = @src[1..2, 1..3]
    assert_kind_of CABlock, v
    assert_equal [[6, 7, 8], [10, 11, 12]], v.to_a
    v[] = 0
    assert_equal [1, 2, 3, 4, 5, 0, 0, 0, 9, 0, 0, 0], @str.bytes
  end

  def test_reshape_is_a_view_of_the_owner
    r = @src.reshape(2, 6)
    r[0, 0] = 77
    assert_equal 77, @str.bytes[0]
  end

  def test_mask
    m = @src.mask_eq(5)
    assert_equal 1, m.count_masked
    assert_equal 73, m.sum
  end

  def test_copy_is_independent
    c = @src.copy
    assert_kind_of CArray, c
    c[0, 0] = 42
    assert_equal 1, @str.bytes[0]
  end

  def test_to_ca_hands_back_self
    assert_same @src, @src.to_ca
  end

  def test_dup_shares_the_owner
    d = @src.dup
    assert_kind_of CASmokeSource, d
    d[0, 0] = 42
    assert_equal 42, @str.bytes[0]
  end

  # ----- lifecycle ----------------------------------------------------

  # Every way of touching the data, so the two sweeps below cannot go
  # stale by omission.
  PATHS = {
    "whole-view reduce"  => ->(s) { s.sum },
    "to_a"               => ->(s) { s.to_a },
    "sort"               => ->(s) { s.sort },
    "per-axis reduce"    => ->(s) { s.sum(axis: 0) },
    "binop"              => ->(s) { s + CArray.uint8(3, 4) { 1 } },
    "element read"       => ->(s) { s[1, 2] },
    "element write"      => ->(s) { s[1, 2] = 5 },
    "region read"        => ->(s) { s[1..2, 1..2].to_a },
    "region write"       => ->(s) { s[0..1, 0..1] = 6 },
    "fill"               => ->(s) { s[] = 1 },
    "copy"               => ->(s) { s.copy },
    "lazy chain"         => ->(s) { (s.lazy * 2).to_ca },
    "mask_eq"            => ->(s) { s.mask_eq(1) },
  }

  # The Ruby attach surface exists only in development builds; the rest of the
  # table runs either way.
  PATHS["attach!"] = ->(s) { s.attach! { } } if CArray.method_defined?(:attach!)

  def test_the_array_is_cold_at_rest
    assert_false @src.attached?
    assert_equal 0, @src.hold_count
  end

  def test_every_path_re_resolves_the_foreign_buffer
    PATHS.each do |name, op|
      @src.reset_counters
      op.call(@src)
      assert_operator @src.resolve_count, :>=, 1,
                      "#{name} did not reach the source's own slots"
    end
  end

  def test_every_path_returns_the_array_to_cold
    PATHS.each do |name, op|
      op.call(@src)
      assert_equal 0, @src.hold_count, "#{name} leaked a hold"
      assert_false @src.attached?, "#{name} left ptr published"
    end
  end

  def test_a_revoked_buffer_is_refused_everywhere
    PATHS.each do |name, op|
      str = ("\0" * 12).dup
      src = CASmokeSource.new(str, [3, 4])
      src.seq!(1)
      src.revoke!   # the backend re-shaped the buffer underneath
      assert_raise(RuntimeError, "#{name} accepted a revoked buffer") do
        op.call(src)
      end
    end
  end

  def test_a_view_held_across_a_revocation_is_refused_too
    v = @src[1..2, 1..2]
    @src.revoke!
    assert_raise(RuntimeError) { v.to_a }
  end

  def test_a_copy_taken_before_a_revocation_stays_valid
    c = @src.copy
    @src.revoke!
    assert_equal (1..12).to_a, c.to_a.flatten
  end

  # Entities carry no attach reference count, so without the fixture's
  # hold counting an inner attach/detach pair would clear ptr under an
  # outer holder and its sync would fail.
  def test_overlapping_attach_windows
    omit "requires CARRAY_DEV_BUILD (Ruby attach surface)" unless CArray.method_defined?(:attach!)
    assert_equal 78, @src.attach! { @src.attach! { }; @src.sum }
    v = @src[1..2, nil]
    assert_equal [[5, 6, 7, 8], [9, 10, 11, 12]],
                 v.attach! { @src.sum; v.to_a }
    assert_equal 0, @src.hold_count
  end

  # Which consumers route through attach at all. Element access never
  # does — it reaches xfer_index directly — which is exactly why the
  # re-resolution check cannot live in attach alone.
  #
  # Nor does a partial fill any more: it arrives as a region and goes down
  # through fill_stride, so a source is no longer gathered and written back
  # whole to set a few of its cells.  A source that wants the region in one
  # piece rather than a cell at a time fills in the slot; either way it is
  # never asked for the cells the caller did not name.
  def test_observed_attach_routing
    omit "requires CARRAY_DEV_BUILD (Ruby attach surface)" unless CArray.method_defined?(:attach!)
    omit "counts the attaches of the iterator's route" if CArray.__iter_by_transfer_only__
    counters = lambda do |&op|
      @src.reset_counters
      op.call
      [@src.attach_count, @src.sync_count, @src.detach_count]
    end
    assert_equal [1, 0, 1], counters.call { @src.sum }
    assert_equal [1, 0, 1], counters.call { @src[1..2, 1..2].to_a }
    assert_equal [0, 0, 0], counters.call { @src[1..2, 1..2] = 3 }
    assert_equal [1, 1, 1], counters.call { @src.attach! { } }
    assert_equal [0, 0, 0], counters.call { @src[1, 2] }
    assert_equal [0, 0, 0], counters.call { @src[1, 2] = 5 }
  end

  # And the values still land where they were asked to.
  def test_partial_fill_writes_only_its_region
    @src[1..2, 1..2] = 3
    assert_equal [[3, 3], [3, 3]], @src[1..2, 1..2].to_a
    assert_equal 1, @src[0, 0]
    assert_equal 12, @src[2, 3]
  end

  # ----- MemoryView ---------------------------------------------------

  def test_memory_view_is_declined_consistently
    # An obj_type installed from outside the core has no export strategy,
    # so availability and export must agree on "no".
    assert_false CArray.memory_view_available?(@src)
    assert_raise(ArgumentError) { CArray.from_memory_view(@src) }
  end

  # ----- ca_is_entity across the build boundary -----------------------

  # ca_is_entity indexes ca_func[], so expanding it inline fixes the array
  # stride at sizeof(ca_operation_function_t).  Sources built with carray get
  # the macro; this fixture is built separately and gets the function, which
  # is what keeps a later slot addition from re-indexing the table under an
  # extension that was not rebuilt.  Both forms must answer alike.
  def test_entity_predicate_agrees_across_the_build_boundary
    a = CArray.int32(4, 4) { |i| i }
    [ a,                       # entity
      a[1..2, nil],            # CABlock
      a.reshape(16),           # CARefer
      a.transpose,             # CATranspose
      a.fake(:uint8),          # CAFake  -- transform view
      a[a.gt(5)],              # CASelect
      a.to_type(:float64),     # entity again, different data_type
      @src,                    # the fixture's own installed obj_type
    ].each do |ca|
      assert_equal ca.entity?, CASmokeSource.entity_p(ca),
                   "disagreement for #{ca.class}"
    end
  end

  # --- xfer_stride region contract -----------------------------------
  #
  # starts / counts / strides all describe the region in the view's own
  # address space, and `data` holds the selected cells packed row-major --
  # it is not laid out with strides[].  A source that reads strides[] as the
  # destination layout is right only for the whole-view request, where the two
  # readings coincide.  These pin the requests where they do not.

  def region_source
    CASmokeSource.new(("\0" * 12).dup, [3, 4]).tap { |s| s.seq!(1) }
  end

  def test_a_sub_box_read_selects_the_named_cells
    assert_equal [[1, 2, 3], [5, 6, 7]], region_source[0..1, 0..2].copy.to_a
  end

  def test_a_sub_sampled_read_steps_by_the_request
    assert_equal [[1, 3], [5, 7], [9, 11]], region_source[nil, (0..2) % 2].copy.to_a
  end

  def test_a_transposed_read_returns_the_transpose
    assert_equal [[1, 5, 9], [2, 6, 10], [3, 7, 11], [4, 8, 12]],
                 region_source.transpose.copy.to_a
  end

  def test_a_sub_box_write_lands_in_the_named_cells
    src = region_source
    src[0..1, 0..2] = CA_UINT8([[90, 91, 92], [93, 94, 95]])
    assert_equal [[90, 91, 92, 4], [93, 94, 95, 8], [9, 10, 11, 12]], src.to_a
  end

  def test_a_sub_sampled_write_lands_on_the_stepped_cells
    src = region_source
    src[nil, (0..2) % 2] = CA_UINT8([[70, 71], [72, 73], [74, 75]])
    assert_equal [[70, 2, 71, 4], [72, 6, 73, 8], [74, 10, 75, 12]], src.to_a
  end

end

# The elem_* fast paths read an entity's ptr directly.  A source is an
# entity that leaves ptr NULL at rest, so they must fall back to the
# dispatched path rather than read through NULL.
class TestCASourceElemAccess < Test::Unit::TestCase

  def source
    CASmokeSource.new(("\0" * 12).dup, [3, 4]).tap { |s| s.seq!(1) }
  end

  def assert_still_cold (src)
    assert_false src.attached?
    assert_equal 0, src.hold_count
  end

  def test_elem_fetch
    src = source
    assert_equal 1, src.elem_fetch(0)
    assert_equal 7, src.elem_fetch([1, 2])
    assert_still_cold src
  end

  def test_elem_store
    src = source
    src.elem_store(0, 90)
    src.elem_store([2, 3], 91)
    assert_equal [90, 91], [src[0, 0], src[2, 3]]
    assert_still_cold src
  end

  def test_elem_incr_and_decr
    src = source
    assert_equal 2, src.elem_incr(0)
    assert_equal 5, src.elem_decr([1, 1])
    assert_equal [2, 5], [src[0, 0], src[1, 1]]
    assert_still_cold src
  end

  def test_elem_min_and_max
    src = source
    src.elem_min(0, 0)
    src.elem_max([2, 3], 99)
    assert_equal [0, 99], [src[0, 0], src[2, 3]]
    assert_still_cold src
  end

  def test_elem_min_with_a_mask
    src = source
    src.elem_mask(1)
    src.elem_min(0, 0)
    src.elem_min(1, 0)
    assert_equal 0, src[0, 0]
    assert_true src.elem_masked?(1)
    assert_still_cold src
  end

end

# Other paths that read an entity's ptr in place: a source has none at
# rest, so they gather or copy instead.
class TestCASourceInPlaceReads < Test::Unit::TestCase

  def source
    CASmokeSource.new(("\0" * 12).dup, [3, 4]).tap { |s| s.seq!(1) }
  end

  def test_dump_binary_to_a_file
    src = source
    Tempfile.create("casource") do |f|
      f.binmode
      src.dump_binary(f)
      f.flush
      assert_equal (1..12).to_a, File.binread(f.path).bytes
    end
    assert_false src.attached?
  end

  # Taking at least the whole axis goes through the stable ordering pass,
  # which reads the fibers of an entity in place.
  def test_nlargest_and_nsmallest_over_the_whole_last_axis
    src = source
    assert_equal [[4, 3, 2, 1], [8, 7, 6, 5], [12, 11, 10, 9]],
                 src.nlargest(4, axis: 1).to_a
    assert_equal [[1, 2, 3, 4], [5, 6, 7, 8], [9, 10, 11, 12]],
                 src.nsmallest(5, axis: 1).to_a
    assert_false src.attached?
  end

end

# A window that yields to a block is closed by an ensure, which Ruby does
# not run for a suspended Fiber that is collected (an Enumerator stopped
# with #next and dropped).  The hold it took has to come back once the
# Fiber is gone, or the source stays published and stops checking its
# backend.
class TestCASourceAbandonedWindows < Test::Unit::TestCase

  def source
    CASmokeSource.new(("\0" * 12).dup, [3, 4]).tap { |s| s.seq!(1) }
  end

  # The abandoning happens in a method of its own, so that nothing on this
  # frame still refers to the Enumerator or the Fiber.
  # Ruby 3.2 keeps the Fiber of the last Enumerator stopped with #next
  # until another is stopped, so one of nothing is stopped after it.
  def abandon_enumerator (src, name, **kw)
    e = src.enum_for(name, **kw)
    e.next
    [0].each.next
    nil
  end

  def abandon_fiber (&block)
    Fiber.new(&block).resume
    nil
  end

  # Finalizers run after the collection that frees the Fiber, so give them
  # a few chances.
  def assert_hold_returns (src)
    10.times do
      break if src.hold_count == 0
      GC.start(full_mark: true, immediate_sweep: true)
      sleep 0.01
    end
    assert_equal 0, src.hold_count
    assert_false src.attached?
  end

  def test_each_slab_enumerator
    src = source
    abandon_enumerator(src, :each_slab, axis: 1)
    assert_hold_returns src
  end

  def test_map_bang_enumerator
    src = source
    abandon_enumerator(src, :map!)
    assert_hold_returns src
  end

  def test_map_slab_and_reduce_slab_in_a_fiber
    src = source
    abandon_fiber { src.map_slab(axis: 1) { |s| Fiber.yield; s } }
    abandon_fiber { src.reduce_slab(axis: 1) { |s| Fiber.yield; s.sum } }
    assert_hold_returns src
  end

  def test_convert_in_a_fiber
    src = source
    abandon_fiber { src.convert(CA_INT32) { |v| Fiber.yield; v } }
    assert_hold_returns src
  end

  def test_windows_that_close_normally_are_unchanged
    src = source
    src.each_slab(axis: 1) { }
    src.each_slab(axis: 1) { break }
    src.map! { |v| v + 1 }
    assert_raise(RuntimeError) { src.map! { raise "stop" } }
    assert_equal 0, src.hold_count
    assert_equal [2, 3, 4, 5], src[0, nil].to_a
  end

end
