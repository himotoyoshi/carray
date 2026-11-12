# The keywords that say what a masked cell does -- masked_position: on the
# sorts, skip_masked: on all / any -- are taken by every operation they mean
# something for.
#
# - masked_position: puts the masked cells (or the rows whose key is masked)
#   last (the default) or first: CArray#sort_by_key and the sort_addr of the
#   iterators take it, as the core sorts and CAFrame#sort_by_key do.
# - skip_masked: false folds all / any three-valued: a piece is UNDEF when a
#   masked cell could change it. Every iterator takes it, and the frame's
#   all / any, as the core all / any do. Each iterator answers as the core
#   folds each of its pieces.
#
# Each table names every operation that takes the keyword; one that stops
# taking it fails here.

require 'test/unit'
require 'carray'

class TestMaskedKeywordsReachEveryMember < Test::Unit::TestCase

  def numbers
    a = CA_FLOAT64([[3, 1, 2], [5, 4, 6]])
    a[0, 1] = UNDEF
    a[1, 0] = UNDEF
    a
  end

  def truths
    b = CA_BOOLEAN([[true, true, false], [true, true, true]])
    b[0, 1] = UNDEF
    b[1, 0] = UNDEF
    b
  end

  CATS = CA_INT32([[0, 0, 1], [1, 0, 1]])

  ITERATORS = {
    "slab"        => ->(x) { x[:>, nil] },
    "window"      => ->(x) { x.windows(-1..1, 0..0) },
    "key window"  => ->(x) { x.flatten.windows(on: CA_FLOAT64([0, 1, 2, 3, 4, 5]), before: 1.5) },
    "block"       => ->(x) { x.blocks(1, 3) },
    "categorical" => ->(x) { x.group_by_category(CATS.categorize) },
    "group"       => ->(x) { x[nil, CA_INT32([0, 0, 1]).categorize] },
    "segment"     => ->(x) { x.flatten.segments(offsets: CA_INT64([0, 2, 6])) },
  }

  # The iterators whose pieces can be sorted (a window's pieces overlap).
  SORTABLE = %w[slab block categorical group segment]

  def group_axis(name)
    name == "group" ? { axis: :group } : {}
  end

  # ---- masked_position: ----------------------------------------------

  def test_sort_by_key_takes_masked_position
    v = CA_FLOAT64([3, 1, 2, 0])
    k = v.copy
    k[1] = UNDEF
    assert_equal [0.0, 2.0, 3.0, 1.0], v.sort_by_key(k).to_a
    assert_equal [0.0, 2.0, 3.0, 1.0], v.sort_by_key(k, masked_position: :last).to_a
    assert_equal [1.0, 0.0, 2.0, 3.0], v.sort_by_key(k, masked_position: :first).to_a
    assert_equal v[k.sort_addr(masked_position: :first)].to_a,
                 v.sort_by_key(k, masked_position: :first).to_a
    m = CA_FLOAT64([[3, 1], [2, 0]])
    km = m.copy
    km[0, 1] = UNDEF
    assert_equal [[1.0, 3.0], [0.0, 2.0]], m.sort_by_key(km, axis: 1, masked_position: :first).to_a
    assert_raise(ArgumentError) { v.sort_by_key(k, masked_position: :middle) }
  end

  # Without an axis the whole array is ordered and the answer is flat; the
  # cells whose key is masked go to its end or its front.
  def test_sort_by_key_over_the_whole_array_takes_masked_position
    m = CA_FLOAT64([[3, 1], [2, 4]])
    km = m.copy
    km[0, 1] = UNDEF
    assert_equal [2.0, 3.0, 4.0, 1.0], m.sort_by_key(km).to_a
    assert_equal [1.0, 2.0, 3.0, 4.0], m.sort_by_key(km, masked_position: :first).to_a
  end

  EXPECTED_SORT_ADDR = {
    "slab"        => { last: [[0, 4, 2], [3, 1, 5]], first: [[3, 1, 2], [0, 4, 5]] },
    "block"       => { last: [[2, 0, 1], [4, 5, 3]], first: [[1, 2, 0], [3, 4, 5]] },
    "categorical" => { last: [0, 4, 1, 2, 5, 3],     first: [1, 0, 4, 3, 2, 5] },
    "segment"     => { last: [0, 1, 2, 4, 5, 3],     first: [1, 0, 3, 2, 4, 5] },
  }

  def test_every_sortable_iterator_takes_masked_position
    SORTABLE.each do |name|
      it = ITERATORS[name].(numbers)
      kw = group_axis(name)
      last  = it.sort_addr(**kw, masked_position: :last)
      first = it.sort_addr(**kw, masked_position: :first)
      assert_equal it.sort_addr(**kw).to_a, last.to_a, name
      refute_equal last.to_a, first.to_a, name
      assert_equal last.to_a.flatten.sort, first.to_a.flatten.sort, name
      if (want = EXPECTED_SORT_ADDR[name])
        assert_equal want[:last], last.to_a, name
        assert_equal want[:first], first.to_a, name
      end
      assert_raise(ArgumentError, name) { it.sort_addr(**kw, masked_position: :middle) }
    end
  end

  # A group's masked cells go first or last within the group.
  def test_group_sort_addr_places_the_masked_cells_of_each_group
    a = CA_FLOAT64([[3, 1, 2], [5, 4, 6]])
    a[0, 1] = UNDEF
    g = a[CA_INT32([0, 0]).categorize, nil]
    assert_equal [0, 3, 4, 1, 2, 5], g.sort_addr(axis: :group).to_a
    assert_equal [0, 3, 1, 4, 2, 5], g.sort_addr(axis: :group, masked_position: :first).to_a
    assert_raise(ArgumentError) { g.sort_addr(axis: :group, unknown: 1) }
  end

  # ---- skip_masked: --------------------------------------------------

  def test_every_iterator_takes_skip_masked
    ITERATORS.each do |name, make|
      it = make.(truths)
      kw = group_axis(name)
      %i[all any].each do |op|
        two   = it.public_send(op, **kw)
        three = it.public_send(op, **kw, skip_masked: false)
        assert_equal two.to_a, it.public_send(op, **kw, skip_masked: true).to_a, "#{name} #{op}"
        want = it.reduce { |piece| piece.public_send(op, skip_masked: false) } unless name == "group"
        assert_equal want.to_a, three.to_a, "#{name} #{op}" if want
        assert_false three.has_mask? && three.count_masked == 0 && two.to_a != three.to_a,
                     "#{name} #{op}"
      end
    end
  end

  # skip_masked: takes true, false or nil, as CArray#all takes it; another
  # value is refused, where an iterator of its own read it as true.
  def test_every_iterator_refuses_a_skip_masked_that_is_neither_true_nor_false
    ITERATORS.each do |name, make|
      it = make.(truths)
      kw = group_axis(name)
      %i[all any].each do |op|
        assert_equal it.public_send(op, **kw, skip_masked: false).to_a,
                     it.public_send(op, **kw, skip_masked: nil).to_a, "#{name} #{op}"
        ["no", 0, :yes].each do |v|
          e = assert_raise(ArgumentError, "#{name} #{op} #{v.inspect}") do
            it.public_send(op, **kw, skip_masked: v)
          end
          assert_equal "#{op}: skip_masked: must be true or false (got #{v.inspect})", e.message
        end
      end
    end
  end

  # The values three-valued folds give, so a fold that stops reading the
  # mask fails here even where the reference above moves with it.
  def test_three_valued_folds_of_the_iterators
    t = truths
    assert_equal [UNDEF, UNDEF, false], ITERATORS["slab"].(t).all(skip_masked: false).to_a
    assert_equal [[false], [UNDEF]], ITERATORS["block"].(t).all(skip_masked: false).to_a
    assert_equal [UNDEF, false], ITERATORS["categorical"].(t).all(skip_masked: false).to_a
    assert_equal [true, true], ITERATORS["categorical"].(t).any(skip_masked: false).to_a
    assert_equal [UNDEF, false], ITERATORS["segment"].(t).all(skip_masked: false).to_a
    assert_equal [true, true], ITERATORS["segment"].(t).any(skip_masked: false).to_a
    assert_equal [[UNDEF, false], [UNDEF, true]],
                 ITERATORS["group"].(t).all(axis: :group, skip_masked: false).to_a
    assert_equal [[true, false], [true, true]],
                 ITERATORS["group"].(t).any(axis: :group, skip_masked: false).to_a
  end

  # A categorical's axis: form builds each group by masking the cells of the
  # other groups, which a three-valued fold would read as missing; it says so.
  def test_categorical_axis_form_refuses_the_three_valued_fold
    c = truths.group_by_category(CATS.categorize)
    assert_raise(NotImplementedError) { c.all(axis: 0, skip_masked: false) }
    assert_raise(NotImplementedError) { c.any(axis: 0, skip_masked: false) }
    assert_equal c.all(axis: 0).to_a, c.all(axis: 0, skip_masked: true).to_a
  end

  def test_the_frame_all_and_any_take_skip_masked
    b = CA_BOOLEAN([true, true, false, true])
    b[1] = UNDEF
    df = CAFrame.new("k" => CA_FLOAT64([0, 0, 1, 1]), "b" => b)
    assert_equal [{ "b" => false }], df.all(skip_masked: false).to_records
    assert_equal [{ "b" => true }], df.any(skip_masked: false).to_records
    gr = df.group_by("k")
    assert_equal [UNDEF, false], gr.all("b", skip_masked: false)["b"].to_a
    assert_equal [true, true], gr.any("b", skip_masked: false)["b"].to_a
    w = df.windows(on: "k", before: 0.5)
    assert_equal w.all("b").to_a, w.all("b", skip_masked: true).to_a
    assert_equal [UNDEF, UNDEF, false, false], w.all("b", skip_masked: false).to_a
    assert_raise(ArgumentError) { gr.first("b", skip_masked: false) }
    assert_raise(ArgumentError) { df.count(skip_masked: false) }
  end
end
