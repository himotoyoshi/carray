# frozen_string_literal: true
#
# Face x operation-family coverage matrix (docs/topics/CAFace.md §6.3).
#
# Every Face meets the same families, and the ways a family can be wrong about a
# Face are few and repeating:
#
#   P1  a value output is not lifted back  -> raw storage leaks out
#   P2  an operand is not reconciled       -> a wrong answer that looks right
#   P3  the write direction disagrees      -> a bare value truncates into storage
#
# P1 and P3 are visible once you look; P2 is not, because same-space input keeps
# working.  So the matrix asserts, for every Face in tree:
#
#   1. every value-returning member gives back the class AND the space (unit /
#      labels / encoding) -- and the decoded values, which catches a leak even
#      when the class happens to be right.  This includes the reductions, which
#      answer on the array's own grid, so a mean is an Element in the same space
#   2. every two-array member reconciles an operand from a DIFFERENT space
#   3. a surface value round-trips through a store, and a bare non-storage array
#      is refused
#   4. members deliberately left plain are still plain
#
# Adding a Face means adding one row to FACES.  A member a Face does not support
# is declared in `raises:` and asserted to raise -- a skip is an assertion here,
# so fixing one of them fails this file and asks for the table to be updated.

require "test/unit"
require "carray"
require "carray/categorical"

class TestFaceFamilyMatrix < Test::Unit::TestCase

  # A Face whose storage has no numeric lane at all: every reduction refuses in
  # the kernel.
  NO_REDUCTIONS = %w[mean median percentile stddev stddevp variance].map { |m|
    [m, CArray::DataTypeError]
  }.to_h

  # A record of one two-byte string member, ordered by it.
  MatrixRecord = CArray.struct(order_by: [:s]) { fixlen :s, bytes: 2 }

  # Every Face is built over the same logical values: ab, cd, ab (or their time
  # equivalent), so one set of expectations covers the whole matrix.
  FACES = [
    { name:         "CATime",
      build:        -> { CArray.time(%w[2024-01-01 2024-01-02 2024-01-01], unit: :D) },
      value_class:  CATime,
      element:      CATime::Element,
      space:        ->(a) { a.unit },
      unique:       -> { CArray.time(%w[2024-01-01 2024-01-02], unit: :D).to_a },
      # the same instants on a finer grid: a P2 gap answers "nothing in common"
      cross:        -> { CArray.time(%w[2024-01-02], unit: :h) },
      integer_storage: true,
      # a spread of instants is a duration, not an instant
      spread:       CATimedelta::Element,
      # squared time has no type at all
      raises:       { "variance" => CArray::DataTypeError } },

    { name:         "CATimedelta",
      build:        -> { CArray.int64(3) { |i| [1, 2, 1][i] }.timedelta(unit: :D) },
      value_class:  CATimedelta,
      element:      CATimedelta::Element,
      space:        ->(a) { a.unit },
      unique:       -> { CArray.int64(2) { |i| i + 1 }.timedelta(unit: :D).to_a },
      cross:        -> { CArray.int64(1) { |_| 48 }.timedelta(unit: :h) },   # 2 D
      integer_storage: true,
      spread:       CATimedelta::Element,
      # squared time has no type, so this refuses exactly as CATime does
      raises:       { "variance" => CArray::DataTypeError } },

    { name:         "CAString",
      build:        -> { CArray.const_string(%w[ab cd ab]).to_string },
      value_class:  CAString,
      element:      String,
      space:        nil,                 # one space: no unit to reconcile
      unique:       -> { %w[ab cd] },
      cross:        nil,
      integer_storage: false,
      # object storage has no numeric lane for these two
      # the object lane reduces with Ruby operators: an order statistic picks
      # an actual element and works, an average would need String#/ and does not
      raises:       { "count"        => ArgumentError,
                      "linear_fetch" => RuntimeError,
                      "mean"         => TypeError,
                      "stddev"       => TypeError,
                      "stddevp"      => TypeError,
                      "variance"     => TypeError } },

    { name:         "CAConstString",
      build:        -> { CArray.const_string(%w[ab cd ab]) },
      value_class:  CAConstString,
      element:      String,
      space:        ->(a) { a.encoding },
      unique:       -> { %w[ab cd] },
      cross:        nil,
      integer_storage: false,
      # not ORDERABLE (a cell is a byte range): it answers for itself instead,
      # and interpolating a string is not defined at all
      raises:       { "linear_fetch" => ArgumentError }.merge(
                      TestFaceFamilyMatrix::NO_REDUCTIONS) },

    { name:         "CAFixlenString",
      build:        -> { CArray.const_string(%w[ab cd ab]).to_fixlen_string },
      value_class:  CAFixlenString,
      element:      String,
      space:        nil,
      unique:       -> { %w[ab cd] },
      cross:        nil,
      integer_storage: false,
      # surface IS storage here, so it declares both flags and rides the gate
      # (see ext/ca_obj_fixlen_string.c).  These two refuse in the kernel, not
      # at the gate: neither count_equal nor the interpolation kernels have a
      # fixlen lane.
      raises:       { "count"        => CArray::DataTypeError,
                      "linear_fetch" => CArray::DataTypeError }.merge(
                      TestFaceFamilyMatrix::NO_REDUCTIONS) },

    { name:         "CACategorical",
      build:        -> { CA_OBJECT(%w[ab cd ab]).categorize },
      # a categorical answers in LABELS, so its value outputs are a plain object
      # CArray on purpose -- the assertion that bites is `unique:` below
      value_class:  nil,
      element:      String,
      space:        nil,
      unique:       -> { %w[ab cd] },
      cross:        nil,
      integer_storage: false,
      # code order is the vocabulary's, not the labels', so it is not ORDERABLE
      raises:       { "sort"            => ArgumentError,
                      "min"             => ArgumentError,
                      "clip"            => ArgumentError,
                      "linear_fetch"    => ArgumentError }.merge(
                      TestFaceFamilyMatrix::NO_REDUCTIONS) },

    { name:         "CARecord",
      build:        -> {
        r = CARecord.new(TestFaceFamilyMatrix::MatrixRecord, 3)
        r["s"][] = %w[ab cd ab]
        r
      },
      value_class:  CARecord,
      element:      TestFaceFamilyMatrix::MatrixRecord,
      space:        ->(a) { a.data_class },
      unique:       -> { %w[ab cd].map { |x| TestFaceFamilyMatrix::MatrixRecord.new(x) } },
      cross:        nil,
      integer_storage: false,
      # a record has no numeric lane; its members do (r["s"])
      raises:       TestFaceFamilyMatrix::NO_REDUCTIONS },
  ]

  # Members whose result carries VALUES: the class, the space and the decoded
  # values all have to survive.
  VALUE_MEMBERS = {
    "unique"          => ->(a) { a.unique },
    "value_counts"    => ->(a) { a.value_counts[0] },
    "mode"            => ->(a) { a.mode },
    "intersection"    => ->(a) { a.intersection(a[0..0]) },
    "difference"      => ->(a) { a.difference(a[1..1]) },
    "union"           => ->(a) { a.union(a[0..0]) },
    "sort"            => ->(a) { a.sort },
    "clip"            => ->(a) { a.clip(a.min, a.max) },
    "mask_duplicates" => ->(a) { a.mask_duplicates },
    "strip_mask"      => ->(a) { a.strip_mask(method: :forward) },
  }

  # Reductions that answer with a VALUE.  They report on the array's own grid
  # (devel/PROPOSAL_TIME_REDUCTION_GRID_POLICY.md), so the answer is an Element
  # of the Face in the Face's own space -- except a spread, which is a distance
  # and answers in the Face's difference type.
  REDUCTION_MEMBERS = {
    "mean"       => ->(a) { a.mean },
    "median"     => ->(a) { a.median },
    "percentile" => ->(a) { a.percentile(50) },
  }

  SPREAD_MEMBERS = {
    "stddev"  => ->(a) { a.stddev },
    "stddevp" => ->(a) { a.stddevp },
  }

  # Members that must NOT come back as the Face: counts, booleans, addresses.
  PLAIN_MEMBERS = {
    "nunique"      => ->(a) { a.nunique },
    "counts"       => ->(a) { a.value_counts[1] },
    "is_mode"      => ->(a) { a.is_mode },
    "is_in"        => ->(a) { a.is_in(a[0..0]) },
    "locate_addr"  => ->(a) { a.locate_addr(a[0..1]) },
  }

  # Two-array members, run twice: once with a same-space operand, once with an
  # operand from another space.  Both must give the same answer.
  CROSS_MEMBERS = {
    "is_in"        => ->(a, o) { a.is_in(o).to_a },
    "intersection" => ->(a, o) { a.intersection(o).to_a },
    "union"        => ->(a, o) { a.union(o).to_a },
    "difference"   => ->(a, o) { a.difference(o).to_a },
    "count"        => ->(a, o) { a.count(o).to_a },
    "locate_addr"  => ->(a, o) { a.locate_addr(o).to_a },
  }

  def each_face
    FACES.each { |f| yield f, f[:build].call }
  end

  def raises_for (face, member)
    face[:raises][member]
  end

  # ---- 1. value outputs keep the class, the space and the values ---------

  def test_value_members_keep_the_face
    each_face do |face, a|
      VALUE_MEMBERS.each do |mname, m|
        if (err = raises_for(face, mname))
          assert_raise(err, "#{face[:name]}##{mname} is declared to raise") do
            m.call(a)
          end
          next
        end
        r = m.call(a)
        assert_kind_of CArray, r, "#{face[:name]}##{mname}"
        if face[:value_class]
          assert_kind_of face[:value_class], r,
                         "#{face[:name]}##{mname} lost the Face (P1)"
        end
        if face[:space]
          assert_equal face[:space].call(a), face[:space].call(r),
                       "#{face[:name]}##{mname} changed the space"
        end
      end
    end
  end

  def test_unique_decodes_to_the_surface_values
    # The assertion that catches a leak even when the class is right: raw storage
    # shows up here as byte strings or bare ticks.
    each_face do |face, a|
      next if raises_for(face, "unique")
      assert_equal face[:unique].call, a.unique.to_a, "#{face[:name]}#unique"
    end
  end

  # ---- 1c. equality compares values, and only within the Face's class ------

  def test_equality_is_by_value_within_the_class
    each_face do |face, a|
      assert a == a.copy, "#{face[:name]}: == its own copy"
      assert a.eql?(a.copy), "#{face[:name]}: eql? its own copy"
      storage = a.__send__(:face_storage)
      assert !(a == storage), "#{face[:name]}: == its storage"
      assert !(a == a.to_type(:object)), "#{face[:name]}: == its values as objects"
    end
  end

  def test_scalar_read_decodes_to_an_element
    each_face do |face, a|
      assert_kind_of face[:element], a[0], "#{face[:name]}[0]"
      next if raises_for(face, "min")
      assert_kind_of face[:element], a.min, "#{face[:name]}#min"
    end
  end

  # ---- 1b. a reduction answers in the Face's own space -------------------

  def test_reductions_answer_as_an_element_in_the_faces_space
    each_face do |face, a|
      REDUCTION_MEMBERS.each do |mname, m|
        if (err = raises_for(face, mname))
          assert_raise(err, "#{face[:name]}##{mname} is declared to raise") do
            m.call(a)
          end
          next
        end
        r = m.call(a)
        assert_kind_of face[:element], r,
                       "#{face[:name]}##{mname} lost the Face (P1)"
        if face[:space]
          assert_equal face[:space].call(a), face[:space].call(r),
                       "#{face[:name]}##{mname} changed the space"
        end
      end
    end
  end

  # ---- the iterator family -------------------------------------------------
  #
  # A per-category reduction is the core reduction lifted to the group, so it is
  # this file's own question one layer out. There was no column for it, which is
  # how CATime#min through group_by_category came to answer with an internal
  # message about a zero width while the core answered the same values fine.
  #
  # The expectation is not tabulated: it is taken from the core for the same
  # cells, refusals included. So a Face that starts or stops supporting a member
  # needs no edit here, and a member answering differently through the iterator
  # than off the array is the failure this is for.

  ITERATOR_MEMBERS = {
    "min"        => ->(x) { x.min },
    "max"        => ->(x) { x.max },
    "median"     => ->(x) { x.median },
    "percentile" => ->(x) { x.percentile(50) },
    "mean"       => ->(x) { x.mean },
    "sum"        => ->(x) { x.sum },
  }.freeze

  # what the core does with these cells, or what it raises trying
  def answer_or_error
    [yield, nil]
  rescue StandardError => e
    [nil, e.class]
  end

  def each_face_group
    each_face do |face, a|
      cat = CA_INT32([0, 0, 1]).categorize        # groups {0, 1} and {2}
      yield face, a, a.group_by_category(cat)
    end
  end

  def test_a_per_category_reduction_answers_as_the_core_does
    each_face_group do |face, a, grp|
      ITERATOR_MEMBERS.each do |mname, m|
        want, want_err = answer_or_error { m.call(a[0..1]) }
        got,  got_err  = answer_or_error { m.call(grp)[0] }

        if want_err
          assert_equal want_err, got_err,
                       "#{face[:name]}##{mname}: the core refuses with " \
                       "#{want_err}, the group with #{got_err.inspect}"
          next
        end
        assert_nil got_err,
                   "#{face[:name]}##{mname} raised #{got_err} where the core answered"
        assert_equal want, got, "#{face[:name]}##{mname} differs from the core"
        assert_kind_of want.class, got, "#{face[:name]}##{mname} lost the Face (P1)"
      end
    end
  end

  # A Face is filled by writing surface values into storage, so an output can
  # be lifted back only for a Face that can be written into. A read-only one --
  # a const string's records index a shared pool -- has no blank form to fill,
  # and its answers come back as the surface objects they already are. Either
  # way the values are the core's; this pins which of the two you get.
  def test_a_per_category_result_carries_the_faces_space_when_it_can
    each_face_group do |face, a, grp|
      %w[min max].each do |mname|
        next if answer_or_error { ITERATOR_MEMBERS[mname].call(a[0..1]) }[1]
        r = grp.public_send(mname)
        if a.read_only?
          assert_equal CA_OBJECT, r.data_type,
                       "#{face[:name]}##{mname}: a read-only Face gives surface objects"
          next
        end
        assert_kind_of face[:value_class], r, "#{face[:name]}##{mname} is not the Face"
        next unless face[:space]
        assert_equal face[:space].call(a), face[:space].call(r),
                     "#{face[:name]}##{mname} changed the space"
      end
    end
  end

  def test_a_per_category_count_stays_plain
    each_face_group do |face, _a, grp|
      # counting cells does not look at what is in them
      assert_equal [2, 1], grp.count.to_a, "#{face[:name]}#count"
      assert_equal CA_INT64, grp.count.data_type, "#{face[:name]}#count data type"
    end
  end

  def test_a_spread_answers_in_the_faces_difference_type
    each_face do |face, a|
      SPREAD_MEMBERS.each do |mname, m|
        if (err = raises_for(face, mname))
          assert_raise(err, "#{face[:name]}##{mname} is declared to raise") do
            m.call(a)
          end
          next
        end
        r = m.call(a)
        assert_kind_of face[:spread], r,
                       "#{face[:name]}##{mname} lost the Face (P1)"
        assert_equal face[:space].call(a), face[:space].call(r),
                     "#{face[:name]}##{mname} changed the space"
      end
    end
  end

  def test_variance_either_refuses_or_falls_out_of_the_face
    # The one reduction no Face can wear: its value is squared, and no Face
    # represents a squared space.  A Face either refuses it (declared in
    # `raises:`) or lets it fall out to a plain Float -- never a wrong-looking
    # Element.
    each_face do |face, a|
      if (err = raises_for(face, "variance"))
        assert_raise(err, "#{face[:name]}#variance is declared to raise") do
          a.variance
        end
      else
        assert_instance_of Float, a.variance, "#{face[:name]}#variance"
      end
    end
  end

  # ---- 2. an operand from another space is reconciled (the P2 gap) -------

  def test_cross_space_operands_are_reconciled
    tested = 0
    each_face do |face, a|
      next unless face[:cross]
      other = face[:cross].call
      same  = a.class == CATime ? CArray.time(%w[2024-01-02], unit: :D) :
                                  CArray.int64(1) { |_| 2 }.timedelta(unit: :D)
      CROSS_MEMBERS.each do |mname, m|
        next if raises_for(face, mname)
        expected = m.call(a, same)
        got      = m.call(a, other)
        assert_equal expected, got,
                     "#{face[:name]}##{mname} did not reconcile the operand (P2)"
        tested += 1
      end
    end
    assert_operator tested, :>, 0, "no Face declared a second space"
  end

  # ---- 3. the write direction ------------------------------------------

  def test_a_surface_value_round_trips_through_a_store
    each_face do |face, a|
      next if a.read_only?
      b = a.copy
      b[0] = a[1]
      assert_equal a[1], b[0], "#{face[:name]} store did not round-trip"
    end
  end

  def test_a_bare_non_storage_array_is_refused
    tested = 0
    each_face do |face, a|
      next unless face[:integer_storage]
      b = a.copy
      assert_raise(TypeError, "#{face[:name]} took a bare float array (P3)") do
        b[0..1] = CA_FLOAT64([0.5, 1.9])
      end
      assert_raise(TypeError, "#{face[:name]} took a bare integer array") do
        b[0..1] = CA_INT64([1, 2])        # a bare array is values, not storage
      end
      b.ticks[0..1] = CA_INT64([1, 2])    # the storage is written through #ticks
      assert_equal [1, 2], b.parent[0..1].to_a
      tested += 1
    end
    assert_operator tested, :>, 0
  end

  # ---- 4. plain members stay plain -------------------------------------

  def test_plain_members_stay_plain
    each_face do |face, a|
      PLAIN_MEMBERS.each do |mname, m|
        next if raises_for(face, mname)
        r = m.call(a)
        next unless face[:value_class]
        refute_kind_of face[:value_class], r,
                       "#{face[:name]}##{mname} should not carry the Face"
      end
    end
  end

  def test_counts_and_cardinality_are_right_everywhere
    each_face do |face, a|
      assert_equal 2, a.nunique, "#{face[:name]}#nunique"
      assert_equal [2, 1], a.value_counts[1].to_a, "#{face[:name]} counts"
      assert_equal [true, false, true], a.is_mode.to_a, "#{face[:name]}#is_mode"
      assert_equal [true, false, true], a.is_in(a[0..0]).to_a, "#{face[:name]}#is_in"
    end
  end

  # ---- 5. the matrix covers every Face in tree --------------------------

  # A Face left out of FACES is a hole the rest of this file cannot see, so the
  # roster is read back out of the tree rather than kept by hand.  There are two
  # ways to be a Face and only the first is visible from the class tree:
  #
  #   - inheriting CAFace                       -- structural, enumerable
  #   - a CAObject subclass that opts in        -- CA_FLAG_IS_FACE is set per
  #     instance at initialize time, so the class alone does not say
  #
  # So CAFace descendants are enumerated directly, and CAObject subclasses are
  # enumerated as candidates that must each be either covered or declared not a
  # Face.  Either way, adding a Face to the tree fails here until FACES grows.

  # Faces in tree that the matrix does not exercise, with the reason.  Naming
  # one here is a claim that has to be paid off, not a way to stay quiet.
  DOCUMENTED_OMISSIONS = {}

  # CAObject subclasses that are not Faces (they never opt in).
  NON_FACE_CAOBJECT_SUBCLASSES = [].freeze

  # The whole of spec_ai is required into one process, and several files define
  # CAObject subclasses as fixtures.  Those are not part of the tree, so a
  # candidate is kept only when the constant was first defined under lib/ or in
  # the extension itself -- which is exactly what "in tree" means here.
  IN_TREE_ROOTS = %w[lib ext].map { |d| File.expand_path("../../#{d}", __dir__) }

  def in_tree_subclasses_of (klass)
    ObjectSpace.each_object(Class).select { |k|
      next false unless k.name && k != klass && k < klass
      loc = Object.const_source_location(k.name)
      path = loc && loc[0]
      path && IN_TREE_ROOTS.any? { |root| path.start_with?(root + File::SEPARATOR) }
    }.map(&:name).sort
  end

  def test_every_caface_descendant_is_in_the_matrix
    covered = FACES.map { |f| f[:name] }
    accounted = covered + DOCUMENTED_OMISSIONS.keys
    unaccounted = in_tree_subclasses_of(CAFace) - accounted
    assert_equal [], unaccounted,
                 "a CAFace descendant is neither in FACES nor a documented omission"
  end

  def test_every_caobject_subclass_is_accounted_for
    covered = FACES.map { |f| f[:name] }
    accounted = covered + DOCUMENTED_OMISSIONS.keys +
                NON_FACE_CAOBJECT_SUBCLASSES
    unaccounted = in_tree_subclasses_of(CAObject) - accounted
    assert_equal [], unaccounted,
                 "a CAObject subclass may opt in to being a Face: cover it in " \
                 "FACES or declare it in NON_FACE_CAOBJECT_SUBCLASSES"
  end

  # The roster above is read from the class tree, which cannot tell an opted-in
  # CAObject Face from a plain one.  What the flag actually says is checked on
  # the instances the matrix builds.
  def test_every_row_builds_something_that_is_a_face
    each_face do |face, a|
      assert_equal true, a.face?, "#{face[:name]} is in FACES but is not a Face"
    end
  end

  def test_documented_omissions_are_still_in_tree
    DOCUMENTED_OMISSIONS.each_key do |name|
      assert_equal true, Object.const_defined?(name),
                   "#{name} is named as a documented omission but is gone"
    end
  end
end
