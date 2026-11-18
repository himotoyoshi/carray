# lib/carray/time.rb
#
# Ruby surface for the CATime / CATimedelta Faces: construction
# entry points, arithmetic / comparison operators, reductions, and the
# pandas-style field accessors.
#
# CATime / CATimedelta construction entry points:
#   - `CATime.new(*shape, unit: :ns)` — new allocate + Face wrap
#   - `CATime.wrap(raw_int64, unit: :ns)` — zero-copy mask over existing entity (C side)
#   - `CArray#time(unit: :ns)` — instance-method Face-conversion sugar (= sugar over `.wrap`)
#   - Same pattern for CATimedelta
#
# Base epoch fixed to 1970-01-01 (Unix epoch).
# Counts from another reference time (a NetCDF CF units attribute) convert in
# core through CATime::Grid; only non-standard calendars are left to external
# gems.

# Internal: unit-conversion algebra shared by CATime / CATimedelta
# (used by to_comparable to align a search query to the reference unit).
#
# The units split into two groups that are NOT inter-convertible by a fixed
# ratio: fixed-length (W/D/h/m/s/ms/.../as, ratios in seconds) and calendar
# (Y/M, ratio in months -- W and below are calendar-dependent in days).
# Within a group any pair is an exact integer ratio (coarse = fine * N), so a
# coarse->fine cast is lossless (multiply), and a fine->coarse cast is lossless
# only when every value is divisible by the divisor.
# Civil-date arithmetic on int64 CArrays: the calendar kernel every time
# grid is built on (Howard Hinnant's days<->civil algorithms, vectorized).
# Internal to the time surface: nothing here is part of the public API.
#
# Loaded with the file, not inside the methods: a require is a lock that
# Ractors running these methods at the same time can deadlock on.
require 'date'
require 'time'

# @api private
module CATime::Civil
  module_function

  # Vectorized Howard Hinnant civil-date algebra (proleptic Gregorian,
  # negative days supported).  days since the Unix epoch -> [year, month,
  # day] int64 CArrays.  The algorithm needs the era to floor toward the
  # past, which CArray `/` does; Hinnant's published form pre-biases the
  # negative operand instead because C truncates.
  def civil_from_days(z)
    z   = z + 719468
    era = z / 146097
    doe = z - era * 146097
    yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    y   = yoe + era * 400
    doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    mp  = (5 * doy + 2) / 153
    d   = doy - (153 * mp + 2) / 5 + 1       # day of month, 1..31
    m   = mp + (3 - 12 * mp.ge(10))          # mp<10 ? +3 : -9
    [y + m.le(2), m, d]
  end

  # [year, month, day] int64 CArrays -> days since the Unix epoch.
  def days_from_civil(y, m, d)
    y   = y - m.le(2)
    era = y / 400
    yoe = y - era * 400
    doy = (153 * (m + (9 - 12 * m.gt(2))) + 2) / 5 + (d - 1)  # m>2 ? -3 : +9
    doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    era * 146097 + doe - 719468
  end

  # Same algebra for one date, on plain Integers.  A literal is parsed one
  # at a time, and routing each one through the vectorized form costs a
  # one-cell CArray and a kernel call per literal -- which is where nearly
  # all the time in a bulk column parse used to go (170k rows: 3.5 s, of
  # which 3.1 s was this).  Ruby's Integer `/` floors, as CArray's does,
  # so the two forms read alike and agree everywhere.
  def days_from_civil_1 (y, m, d)
    y  -= 1 if m <= 2
    era = y / 400
    yoe = y - era * 400
    doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + (d - 1)
    doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    era * 146097 + doe - 719468
  end
end

# Unit algebra for the time surface: how two units relate (same group, which
# is finer, what a difference is measured in) and how a tick count moves
# between them -- by scaling for a duration, on the calendar for an instant.
# Internal to the time surface: nothing here is part of the public API.
# @api private
module CATime::UnitAlgebra
  # seconds per base unit (Rational)
  FIXED = {
    W: 604800r, D: 86400r, h: 3600r, m: 60r, s: 1r,
    ms: Rational(1, 10**3),  us: Rational(1, 10**6),  ns: Rational(1, 10**9),
    ps: Rational(1, 10**12), fs: Rational(1, 10**15), as: Rational(1, 10**18),
  }.freeze
  # months per base unit (Rational)
  CALENDAR = { Y: 12r, M: 1r }.freeze

  # Base units from finest to coarsest granularity.  Every fixed-length unit is
  # finer than every calendar unit (a week < a month), so this is a total
  # order used to pick the base that two operands both convert into exactly.
  GRANULARITY = %i[as fs ps ns us ms s m h D W M Y].freeze

  module_function

  # The method the user called, for a refusal raised from a store hook
  # (element_to_storage).  The hook runs under the store, and a store may run
  # under another CArray method (scatter_replace! stores through []=), so the
  # name is that of the outermost frame in the run of CArray methods above
  # the hook.  The stub that loads an autoloaded method on its first call
  # is in the run but is not a method the user called, so it is passed over.
  #
  # A frame is in the run when its label names a CArray class (Ruby 3.4 and
  # later write labels as "CArray#[]="), when it runs carray's own Ruby code,
  # or when it is a method written in C: before Ruby 3.4 a label has no class
  # name, and a C method's frame has the path and line of its caller.
  def method_called_by_user
    frames = caller_locations(2)
    run = []
    frames.each_with_index do |f, i|
      outer = frames[i + 1]
      ours = f.label.to_s.match?(/\ACA\w*[#.]/) ||
             f.path.to_s.start_with?(CARRAY_LIB_DIR) ||
             (outer && f.path == outer.path && f.lineno == outer.lineno)
      break unless ours
      run << f unless f.path == AUTOLOAD_STUB_PATH
    end
    (run.last || frames.first).base_label
  end

  # The directory that holds carray's Ruby code.
  CARRAY_LIB_DIR = (File.expand_path("..", __dir__) + File::SEPARATOR).freeze

  # The file whose stub loads an autoloaded method on its first call.
  AUTOLOAD_STUB_PATH = File.join(__dir__, "autoload_method_extension.rb").freeze

  # An operand of a time or duration operator, taken through its to_ca when
  # it exports MemoryView and defines one (an Apache Arrow duration array, given
  # a bridge that adds to_ca), as the core binary operators take it; other
  # objects are returned as they are, for the operator to accept or refuse.
  def operand(other)
    if !other.is_a?(CArray) && other.respond_to?(:to_ca) &&
       CArray.memory_view_available?(other)
      other.to_ca
    else
      other
    end
  end

  # How a refusal names an operand: a Face by its class, any other array as
  # a CArray (a lazy expression's node classes are not the user's), anything
  # else by its class.
  def operand_name(x)
    ( x.is_a?(CArray) && !x.face? ) ? "CArray" : x.class.to_s
  end

  # A single value an operator meets an array with, as a one-cell array
  # marked scalar (a CScalar) of its kind, or nil when it is not one: a
  # duration -- a CATimedelta::Element, or a String that reads as one
  # ("3 days") -- or an instant -- a CATime::Element, a Time, a Date, or any
  # other String.  An instant that lands on the +unit+ grid is given in that
  # unit, so a day array minus "2024-01-02" answers in days.
  def scalar_operand(x, unit)
    case x
    when CATimedelta::Element
      CATimedelta.wrap(CScalar.int64 { x.value }, unit: x.unit)
    when String
      res = begin
              CATime::Resolution.parse(x)
            rescue ArgumentError
              nil
            end
      return CATimedelta.wrap(CScalar.int64 { res.count }, unit: res.base) if res
      scalar_instant(CATime::Literal.exact_instant(x), unit)
    when CATime::Element
      CATime.wrap(CScalar.int64 { x.value }, unit: x.unit)
    when Time, Date
      scalar_instant(CATime::Literal.exact_instant(x), unit)
    end
  end

  # A duration String added to or subtracted from a time, as one step of its
  # own resolution: "15 minutes" is one 15-minute step, the duration
  # CArray.int64(1).timedelta(unit: "15 minutes") is, so it lands on a
  # "10 minutes" grid or is refused in the same way.  nil for anything else.
  def step_operand(x)
    return nil unless x.is_a?(String)
    res = begin
            CATime::Resolution.parse(x)
          rescue ArgumentError
            return nil
          end
    CATimedelta.wrap(CScalar.int64 { 1 }, unit: res)
  end

  def scalar_instant(t, unit)
    v = begin
          convert_instant!(t.parent, t.unit, unit)[0]
        rescue ArgumentError
          return CATime.wrap(CScalar.int64 { t.parent[0] }, unit: t.unit)
        end
    CATime.wrap(CScalar.int64 { v }, unit: unit)
  end

  # seconds- (fixed) or months- (calendar) per base tick.
  def base_ratio(base)
    FIXED[base] || CALENDAR[base]
  end

  # Normalize a unit spec (Resolution / Symbol / String) to a Resolution.
  # A bare Symbol / String routes through Resolution.parse (count-1 base).
  def res(u)
    u.is_a?(CATime::Resolution) ? u : CATime::Resolution.parse(u)
  end

  # Greatest common divisor of two positive Rationals (both in lowest terms).
  def rgcd(a, b)
    Rational(a.numerator.gcd(b.numerator), a.denominator.lcm(b.denominator))
  end

  # Whether two units are in the same group (both calendar or both fixed).
  def same_group?(u1, u2)
    CALENDAR.key?(res(u1).base) == CALENDAR.key?(res(u2).base)
  end

  # The common grid two same-group resolutions both convert into exactly: the
  # resolution whose tick is the gcd of the two ticks (finest common base +
  # the whole multiplier).  For equal resolutions this is the resolution
  # itself; for `(1,:D)` & `(1,:h)` it is `(1,:h)`; for `(5,:m)` & `(2,:m)` it
  # is `(1,:m)`.  Both operands are same-group (checked by the caller).
  def common(u1, u2)
    a  = res(u1); b = res(u2)
    fb = GRANULARITY.index(a.base) <= GRANULARITY.index(b.base) ? a.base : b.base
    g  = rgcd(a.tick_ratio, b.tick_ratio)
    CATime::Resolution.new(Integer(g / base_ratio(fb)), fb)
  end
  # Alias of {#common}, used where the caller reads the result as "the finer
  # of the two grids" rather than "the grid they share".
  alias_method :finer, :common
  module_function :finer

  # Common resolution for a time difference (E): same group -> the common
  # grid; cross-group -> the fixed-group resolution (a :M/:Y difference only
  # arises from two calendar operands), coarsened to `(1,:D)` when the fixed
  # side is a week (a week is not calendar-alignable, but both sides convert
  # into days exactly).  :W is the only such coarsening: a fixed resolution
  # whose tick does not tile a day (e.g. "7 hours") is returned as-is, and
  # the calendar side then fails to convert into it, so the subtraction
  # raises downstream rather than being silently coarsened.
  def diff_unit(u1, u2)
    a = res(u1); b = res(u2)
    return common(a, b) if same_group?(a, b)
    fx = CALENDAR.key?(a.base) ? b : a
    fx.base == :W ? CATime::Resolution.new(1, :D) : fx
  end

  # Tick ratio from `from` to `to` (how many `to` ticks per `from` tick), or
  # nil if they are in different groups (not inter-convertible by a fixed
  # ratio).  Folds each resolution's count.
  def ratio(from, to)
    a = res(from); b = res(to)
    return nil unless same_group?(a, b)
    a.tick_ratio / b.tick_ratio
  end

  # Target ticks per source tick for the strict unit-change surface
  # (CATime#to_unit / CATimedelta#to_unit): accepted only when the source tick
  # is a whole multiple of the target tick, so every value re-expresses
  # exactly on the finer grid.  A coarser target (which would round) and a
  # cross-group pair (no fixed ratio at all) both raise -- unlike
  # convert_scale! / convert_instant!, which coarsen when the values happen to
  # allow it, this decides on the units alone.
  def multiple_factor(from, to)
    a = res(from); b = res(to)
    return 1 if a == b
    r = ratio(a, b)
    if r.nil?
      raise ArgumentError,
            "cannot express #{a} in #{b}: calendar units (:Y/:M) and " \
            "fixed-length units (:W/:D/:h/:s/...) have no fixed ratio"
    end
    unless r.denominator == 1
      raise ArgumentError,
            "cannot express #{a} in whole #{b} ticks " \
            "(a #{a} tick is not a whole multiple of a #{b} tick)"
    end
    r.numerator
  end

  # `storage * factor` with a loud overflow guard: widening a wide time range
  # into a fine unit can exceed int64, and a silent wrap would give a wrong
  # instant / duration.  Checks the extremes (they bound every element), then
  # multiplies.  Shared by every coarse->fine conversion (arithmetic,
  # comparison, search).
  #
  # min / max skip masked cells, so a masked cell does not decide the range:
  # it carries no value to convert, and whatever bits sit under the mask are
  # not a time.  They answer UNDEF when there is nothing to bound (empty, or
  # every cell masked), and then there is nothing to guard either.
  def widen(storage, factor)
    return storage if factor == 1
    lo = storage.min
    unless lo == UNDEF
      lim = 2**63 - 1
      [lo, storage.max].each do |x|
        next if (Integer(x) * factor).abs <= lim
        raise RangeError,
              "time unit conversion overflows int64: the time range is " \
              "too wide to widen into this resolution (x#{factor})"
      end
    end
    storage * factor
  end

  # SCALE conversion (durations / timedelta): convert an int64 storage CArray
  # from `from` unit to `to` unit by the fixed ratio.  coarse->fine multiplies;
  # fine->coarse divides only when every value is exact; cross-group ALWAYS
  # raises -- a :M / :Y duration has no fixed ratio to days (a month is
  # calendar-variable), so it genuinely cannot scale to seconds.
  def convert_scale!(storage, from, to, instant: false)
    a = res(from); b = res(to)
    return storage if a == b
    r = ratio(a, b)
    if r.nil?
      raise ArgumentError,
            "cannot scale duration #{a} to #{b}: calendar units " \
            "(:Y/:M) and fixed-length units (:W/:D/:h/:s/...) have no fixed " \
            "ratio (a month / year is calendar-variable)"
    end
    scaled = widen(storage, r.numerator)    # coarse -> fine: lossless multiply
    return scaled if r.denominator == 1
    unless (scaled % r.denominator).eq(0).all
      if instant
        raise ArgumentError,
              "cannot convert times in #{a} to #{b} without loss: " \
              "some are not on the #{b} grid (they would be moved to it)"
      end
      raise ArgumentError,
            "cannot scale duration #{a} to #{b} without loss: " \
            "some values are not a whole multiple of #{b} " \
            "(finer resolution would be truncated)"
    end
    scaled / r.denominator
  end

  # SCALE conversion with truncation: like convert_scale! but a fine->coarse
  # conversion drops the sub-`to` remainder (truncating toward zero) instead of
  # raising.  A duration is a magnitude, so it shrinks toward zero rather than
  # flooring toward the past the way an instant does.  Used by
  # CATimedelta#to_unit and by dt +/- td, where the result keeps the time's
  # unit and a finer duration is truncated to it (a :D time + a 5 h duration
  # is + 0 days; + 30 h is + 1 day).  Cross-group still raises (a calendar
  # duration has no fixed ratio to a fixed unit; dt +/- a month moves the date
  # through shift_months instead).
  def convert_scale_trunc(storage, from, to)
    a = res(from); b = res(to)
    return storage if a == b
    r = ratio(a, b)
    if r.nil?
      raise ArgumentError,
            "cannot scale duration #{a} to #{b}: calendar units " \
            "(:Y/:M) and fixed-length units (:W/:D/:h/:s/...) have no fixed " \
            "ratio (a month / year is calendar-variable)"
    end
    scaled = widen(storage, r.numerator)
    r.denominator == 1 ? scaled : trunc_divide(scaled, r.denominator)
  end

  # A duration brought onto a time's grid for dt +/- td.  A duration finer
  # than the grid is truncated toward zero (a :D time + 5 h is + 0 days), but
  # one whose tick is coarser and not a whole number of grid ticks ("1 day"
  # on a "7 hours" grid, "15 minutes" on a "10 minutes" grid) must land on
  # the grid exactly: cutting it would move the time by part of its own
  # tick, which no rounding of the time asked for.
  def duration_on_grid(storage, from, to)
    r = ratio(res(from), res(to))
    return convert_scale_trunc(storage, from, to) if r.nil? || r <= 1 || r.denominator == 1
    scaled = widen(storage, r.numerator)
    unless (scaled % r.denominator).eq(0).all
      raise ArgumentError,
            "a duration in #{res(from)} does not land on the #{res(to)} grid " \
            "(it is not a whole number of #{res(to)} ticks); convert the time " \
            "to a grid both share first"
    end
    scaled / r.denominator
  end

  # a + b and a - b on int64 storage (b a CArray or an Integer), raising
  # instead of wrapping around when a result leaves int64.  An overflow is a
  # result whose sign differs from both terms of the sum (a and b for +, a
  # and -b for -).
  def checked_add(a, b)
    check_term(b, "+")
    r = a + b
    overflow_raise("+") if ((a ^ r) & (b ^ r)).lt(0).any
    r
  end

  def checked_sub(a, b)
    check_term(b, "-")
    r = a - b
    overflow_raise("-") if ((a ^ b) & (a ^ r)).lt(0).any
    r
  end

  def checked_mul(a, k)
    check_term(k, "*")
    lo = a.min
    unless lo == UNDEF
      [lo, a.max].each do |x|
        overflow_raise("*") unless (INT64_MIN..INT64_MAX).cover?(Integer(x) * k)
      end
    end
    a * k
  end

  def check_term(b, op)
    overflow_raise(op) if b.is_a?(Integer) && !(INT64_MIN..INT64_MAX).cover?(b)
  end

  def overflow_raise(op)
    raise RangeError,
          "time arithmetic overflows int64 (#{op}): the result is outside " \
          "the range of the storage unit; use a coarser unit"
  end

  INT64_MIN = -2**63
  INT64_MAX = 2**63 - 1

  # Truncating integer division of an int64 CArray (toward zero).  CArray
  # `/` floors toward the past, which is what an instant wants; a duration
  # is a magnitude and shrinks toward zero instead.
  def trunc_divide(a, b)
    q = a / b
    q + (q.lt(0) & (a - q * b).ne(0))
  end

  # INSTANT conversion (absolute datetimes): unlike a duration, a time :M
  # value HAS a well-defined instant (the month's first midnight), so a
  # cross-group cast is possible via civil-date algebra even though no fixed
  # ratio exists (a :M time casts to :s, a :M duration cannot).  Same-group
  # falls back to the ratio.
  #   - calendar (:M/:Y) -> fixed (<= :D): always exact (widen to the finer
  #     grid).  :W is rejected (month / year starts are not week-aligned).
  #   - fixed -> calendar: exact only when the instant lands on the calendar
  #     boundary (midnight of the 1st), else raises.
  def convert_instant!(storage, from, to)
    a = res(from); b = res(to)
    return storage if a == b
    return convert_scale!(storage, a, b, instant: true) if ratio(a, b)   # same group
    if CALENDAR.key?(a.base)
      convert_instant_calendar_to_fixed(storage, a, b)   # widen
    else
      convert_instant_fixed_to_calendar(storage, a, b)   # coarsen (exact-or-raise)
    end
  end

  # A time on a fixed grid moved by whole months, as Ruby's Date#>> moves a
  # date: the year and the month move, the day stays unless the new month is
  # shorter (then it is that month's last day), and the time of day stays.
  # The grid has to tile a day, so the result lands on it; on any other grid
  # (:W, "3 days", "7 hours") a month moves a time off its grid, and that
  # raises.  +months+ is an Integer or an int64 CArray of the time's shape.
  def shift_months(storage, from, months)
    rd = ratio(CATime::Resolution.new(1, :D), from)   # ticks of `from` per day
    unless rd && rd.denominator == 1
      raise ArgumentError,
            "cannot move a time on the #{from} grid by months: a day is not a " \
            "whole number of its ticks, so the result would be off the grid"
    end
    n    = rd.numerator
    days = storage / n                                 # floors toward the past
    rest = storage - days * n                          # the time of day, in ticks
    y, m, d = CATime::Civil.civil_from_days(days)
    ord  = y * 12 + (m - 1) + months                   # month ordinal after the move
    ny   = ord / 12
    nm   = ord - ny * 12 + 1
    ones = CArray.int64(*storage.shape) { 1 }
    head = CATime::Civil.days_from_civil(ny, nm, ones)
    ord1 = ord + 1
    ny1  = ord1 / 12
    last = CATime::Civil.days_from_civil(ny1, ord1 - ny1 * 12 + 1, ones) - head
    widen(head + d.pmin(last) - 1, n) + rest
  end

  # Whole months in a calendar duration of +res+: its count of months or of
  # years.
  def months_per_tick(res)
    (res.count * CALENDAR.fetch(res.base)).to_i
  end

  # calendar time (Resolution `from`) -> days since the epoch (int64
  # CArray).  Folds the resolution count (value = count-Y/M buckets).
  def calendar_days_since_epoch(storage, from)
    ones = CArray.int64(*storage.shape) { 1 }
    if from.base == :M
      abs = storage * from.count + 1970 * 12           # absolute month ordinal
      y   = abs / 12
      m   = abs - y * 12 + 1
      CATime::Civil.days_from_civil(y, m, ones)
    else                                               # :Y
      CATime::Civil.days_from_civil(storage * from.count + 1970, ones, ones)
    end
  end

  # calendar time -> fixed-length grid: the widening half of
  # convert_instant!.  Goes through the day count, so the target grid has
  # to tile a day exactly (:W is rejected -- month starts are not
  # week-aligned).  Always exact once that holds.
  def convert_instant_calendar_to_fixed(storage, from, to)
    r = ratio(CATime::Resolution.new(1, :D), to)   # ticks of `to` per day
    unless r.denominator == 1
      raise ArgumentError,
            "cannot convert calendar time #{from} to #{to} " \
            "(a day boundary is not aligned to the #{to} grid)"
    end
    widen(calendar_days_since_epoch(storage, from), r.numerator)
  end

  # Whole days since the epoch (floored) of fixed-length ticks, and the
  # remainder that says whether each instant sits on a day boundary.  A tick
  # need not divide a day, nor be a whole number of days ("7 hours",
  # "36 hours", "7 seconds"): the count is scaled to a grid both share.
  def fixed_storage_days(storage, from)
    rd     = ratio(CATime::Resolution.new(1, :D), from)  # `from` ticks per day
    scaled = widen(storage, rd.denominator)
    n      = rd.numerator
    { days: scaled / n, rest: scaled % n }
  end

  # fixed-length grid -> calendar time: the coarsening half of
  # convert_instant!, exact-or-raise.  Every instant must land on a day
  # boundary and then on the calendar boundary itself (the 1st, and
  # January too for :Y), since a mid-month instant has no :M value.
  def convert_instant_fixed_to_calendar(storage, from, to)
    days = fixed_storage_days(storage, from)
    unless (days[:rest]).eq(0).all
      raise ArgumentError,
            "cannot convert time #{from} to #{to} without loss " \
            "(instant is not on a day boundary)"
    end
    y, m, d = CATime::Civil.civil_from_days(days[:days])
    on_boundary = d.eq(1)
    on_boundary &= m.eq(1) if to.base == :Y
    unless on_boundary.all
      raise ArgumentError,
            "cannot convert time #{from} to #{to} without loss " \
            "(instant is not on a #{to} boundary)"
    end
    ord = to.base == :M ? (y * 12 + (m - 1) - 1970 * 12) : (y - 1970)
    if to.count > 1
      unless (ord % to.count).eq(0).all
        raise ArgumentError,
              "cannot convert time #{from} to #{to} without loss " \
              "(instant is not on a #{to} boundary)"
      end
      ord = ord / to.count
    end
    ord
  end

  # INSTANT conversion that floors instead of raising: the storage-resolution
  # change behind CATime#to_unit.  A coarser target keeps the bucket the
  # instant falls in (floor toward the past, the direction construction and
  # `floor` already use), so no element is rejected for sitting off the
  # target grid -- a resolution change is a cast, not an assertion.  The
  # widening half is untouched and stays exact, and :Y/:M -> :W still raises
  # (a month head is not week-aligned, so widening there would move the
  # instant).
  def convert_instant_floor(storage, from, to)
    a = res(from); b = res(to)
    return storage if a == b
    r = ratio(a, b)
    if r                                                # same group
      scaled = widen(storage, r.numerator)
      r.denominator == 1 ? scaled
                         : scaled / r.denominator
    elsif CALENDAR.key?(a.base)
      convert_instant_calendar_to_fixed(storage, a, b)   # widen, always exact
    else
      convert_instant_fixed_to_calendar_floor(storage, a, b)
    end
  end

  # fixed-length grid -> calendar time, flooring: the instant's own year /
  # month, whatever day and time it carries.  The flooring counterpart of
  # convert_instant_fixed_to_calendar.
  def convert_instant_fixed_to_calendar_floor(storage, from, to)
    y, m, = CATime::Civil.civil_from_days(fixed_storage_days(storage, from)[:days])
    ord = to.base == :M ? (y * 12 + (m - 1) - 1970 * 12) : (y - 1970)
    to.count > 1 ? ord / to.count : ord
  end
end

# A reduction of a time Face takes `fill_value:` as a value of the Face (an
# Element, or what an assignment to the Face accepts), the same as
# `strip_mask` and `[]=` read it.  The reduction runs on the storage, so the
# fill goes in after the result is a Face again: a whole reduction keeps its
# axes for that, so the fill lands in a typed cell, and is then taken out.
# Internal to the time surface: nothing here is part of the public API.
# @api private
module CATime::SurfaceFill

  private

  def with_surface_fill (opts)
    fill = opts[:fill_value]
    return yield(opts) if fill.nil? || fill.equal?(UNDEF)
    o = opts.reject { |k, _| k == :fill_value }
    o[:keep_axis] = true
    r = yield(o)
    kept = nil
    unless opts[:keep_axis]
      axes = opts[:axis].nil? ? (0...ndim).to_a :
               Array(opts[:axis]).map { |a| a < 0 ? a + ndim : a }
      kept = shape.each_with_index.reject { |_, i| axes.include?(i) }.map(&:first)
    end
    surface_fill(r, fill, kept)
  end

  # `kept` is the shape to return to, or nil to keep the reduced axes.
  def surface_fill (r, fill, kept)
    case r
    when Array then r.map { |x| surface_fill(x, fill, kept) }
    when CArray
      r = r.strip_mask(fill) if r.has_mask?
      # Axes in front of the reduced ones (percentile's p axes) stay.
      lead = r.shape[0, r.ndim - ndim]
      if kept.nil?                     then r
      elsif kept.empty? && lead.empty? then r[*Array.new(r.ndim, 0)]
      else                                  r.reshape(*(lead + kept))
      end
    else r
    end
  end

end

# The part of to_comparable the two time Faces share: values written one by
# one (a Ruby Array) and an array that is not of this kind (an object column,
# a string column) are each read as a value of this Face by to_comparable, an
# UNDEF or a masked cell kept masked.  Nil for any other operand, which the Face's own
# to_comparable decides.
# Internal to the time surface: nothing here is part of the public API.
# @api private
module CATime::OperandValues

  # The reference and the operand of a comparison (eq, <, count, search,
  # linear_section, pmax ...) brought to one unit: the operand read in its
  # own unit, then the reference's unit when the operand sits on its grid
  # (the reference is not converted), else the finer unit the two share, as
  # is_in and the set operations meet.  A value that is not of this kind is
  # refused as to_comparable refuses it.  An assignment, which has to land on
  # the reference's grid, reconciles with to_comparable instead.
  #
  # With `lookup: true` (is_in, locate_addr and the joins built on them) a
  # value no cell of this kind can be (foreign_value?: a Float, a Symbol,
  # nil) is a masked cell, which matches nothing, as such a value matches
  # nothing in a numeric array.  An Integer and a String that does not read
  # are refused all the same.
  # @api private
  private def comparable_pair (operand, lookup: false)
    lifted = lift_operand(operand, lookup)
    return [self, lifted] if lifted.unit == unit
    narrowed = lifted.to_unit(unit)
    if narrowed.to_unit(lifted.unit).parent.eq(lifted.parent).all
      return [self, narrowed]
    end
    in_common_unit_with(lifted)
  end

  # @overload pmax(other)
  #   The later time, or the longer duration, of each cell and `other`, cell
  #   by cell: `other` is an array of the same kind and shape, or one value
  #   (for a time a {CATime::Element}, a `Time`, a `Date`, `"2024-01-02"`; for
  #   a duration a {CATimedelta::Element}, `"3 days"`) for every cell.  The
  #   two meet as a comparison does, so the result is in `self`'s unit when
  #   `other` sits on its grid and in the finer unit the two share otherwise.
  #   A masked cell on either side gives a masked cell.
  #   @param other [CATime, CATimedelta, CATime::Element, CATimedelta::Element, Time, Date, String]
  #   @return [CATime, CATimedelta]
  #   @raise [TypeError] when `other` is not of this kind.
  def pmax (other)
    pick_by_order(__callee__, other) { |a, b| a < b }
  end

  # @overload pmin(other)
  #   The earlier time, or the shorter duration; see {#pmax}.
  #   @param other [CATime, CATimedelta, CATime::Element, CATimedelta::Element, Time, Date, String]
  #   @return [CATime, CATimedelta]
  #   @raise [TypeError] when `other` is not of this kind.
  def pmin (other)
    pick_by_order(__callee__, other) { |a, b| a > b }
  end

  # A time or a duration has no NaN, so maximum / minimum (which let a NaN
  # win) are pmax / pmin.
  alias_method :maximum, :pmax
  alias_method :minimum, :pmin

  private

  # `other` where the block says self's cell loses to it, else self's cell.
  # UNDEF is no value to compare with; a masked operand is a masked array.
  def pick_by_order (verb, other)
    raise ArgumentError, "#{verb}: comparison of #{self.class} with UNDEF failed" if UNDEF.equal?(other)
    a, b = comparable_pair(other)
    b = b[0] unless other.is_a?(CArray) || other.is_a?(Array)
    yield(a, b).then_else(b, a)
  end

  # Both branches of a selection in the unit a comparison meets them in, so
  # the finer unit wins whichever branch it is.
  def branches_in_common (x, y)
    other, base = y.is_a?(CArray) && !y.scalar? ? [x, y] : [y, x]
    return [x, y] if other.nil? || UNDEF.equal?(other)
    a, b = base.send(:comparable_pair, other)
    b = b[0] unless other.is_a?(CArray) && !other.scalar?
    base.equal?(y) ? [b, a] : [a, b]
  end

  # The operand as an array of this kind in its own unit: one value read as
  # it is written, an Array or an array of another kind read value by value
  # in the unit they share, an UNDEF or a masked cell kept masked.
  def lift_operand (operand, lookup = false)
    return operand if operand.is_a?(self.class)
    case operand
    when Array
      # A nested Array keeps its shape; reading it row by row would land
      # each row as one value.
      return lift_operand(CA_OBJECT(operand), lookup) if operand.any?(Array)
      lifted = operand.map { |v|
        UNDEF.equal?(v) || (lookup && foreign_value?(v)) ? nil : lift_operand(v, lookup)
      }
      units  = lifted.compact.map(&:unit)
      u = units.empty? ? unit : units.reduce { |a, b| common_unit(a, b) }
      self.class.wrap(CA_INT64(lifted.map { |x| x ? x.to_unit(u).parent[0] : UNDEF }),
                      unit: u)
    when CArray
      lift_operand(operand.to_a.flatten, lookup).reshape(*operand.shape)
    else
      return lift_operand([operand], true) if lookup && foreign_value?(operand)
      lift_value(operand) || to_comparable(operand)
    end
  end

  def reconcile_values (operand)
    to_comparable(lift_operand(operand))
  end

end

class CATime
  include CATime::SurfaceFill
  include CATime::OperandValues
  # @overload new(*shape, unit: :ns)
  #   Allocates a new int64 storage CArray of the given `shape` and
  #   wraps it as a CATime Face with the given `unit`. The
  #   reference epoch is the Unix epoch (1970-01-01 UTC).
  #   @param shape [Array<Integer>] shape of the new CATime.
  #   @param unit [Symbol] resolution unit (`:Y`, `:M`, `:W`, `:D`,
  #     `:h`, `:m`, `:s`, `:ms`, `:us`, `:ns`, ...).
  #   @return [CATime]
  def self.new(*shape, unit: :ns)
    raw = CArray.int64(*shape)
    wrap(raw, unit: unit)
  end

  # @overload wrap(raw, unit: :ns)
  #   Zero-copy Face wrap of an existing int64 CArray.  `unit` is a
  #   {Resolution} (or a Symbol / String it parses from).
  #   @param raw [CArray] int64 storage.
  #   @param unit [Resolution, Symbol, String] tick resolution.
  #   @return [CATime]
  def self.wrap(raw, unit: :ns)
    wrap_storage(raw, unit)
  end

  # Element-return class: a single time element carries both its
  # int64 count and its resolution, so scalar access (ca[i,j]) round-trips
  # through this rather than a bare Integer.
  class Element
    include Comparable

    # @!visibility private
    UNIT_TO_SECONDS = {
      Y:  365.25 * 86400, M: 30.5 * 86400, W: 7 * 86400, D: 86400,
      h: 3600, m: 60, s: 1,
      ms: 1.0e-3, us: 1.0e-6, ns: 1.0e-9,
      ps: 1.0e-12, fs: 1.0e-15, as: 1.0e-18
    }.freeze

    # storage + value/unit accessors + initialize are C-implemented in
    # ext/ca_obj_datetime.c (= TypedData_Make_Struct fast path).
    # Methods below are Ruby-side; they call value/unit which are C accessors.
    #
    # Calendar breakdown is delegated to Ruby Date / Time (the scalar pays one
    # object's cost, unlike the vectorized array accessors), but exactly: a
    # :M / :Y value decodes through Date#next_month / #next_year (NOT the
    # 30.5-day UNIT_TO_SECONDS approximation, which drifts), and a fixed-unit
    # value through an exact Rational-second Time.at.  All UTC.

    EPOCH_JD = 2440588  # Julian Day Number of 1970-01-01

    # @return [Time] the instant this scalar denotes (UTC).  For a calendar
    #   unit this is the first instant (midnight of day 1) of the granule.
    def to_time
      case unit.base
      when :Y then d = epoch_date.next_year(value * unit.count);  Time.utc(d.year, d.month, d.day)
      when :M then d = epoch_date.next_month(value * unit.count); Time.utc(d.year, d.month, d.day)
      else
        Time.at(Rational(value) * unit.tick_ratio, in: 'UTC')  # exact seconds
      end
    end

    # @return [Date] the date this scalar denotes (UTC).  A sub-day unit is
    #   floored to its day.
    def to_date
      case unit.base
      when :Y then epoch_date.next_year(value * unit.count)
      when :M then epoch_date.next_month(value * unit.count)
      when :W then Date.jd(EPOCH_JD + value * unit.count * 7, Date::GREGORIAN)
      when :D then Date.jd(EPOCH_JD + value * unit.count, Date::GREGORIAN)
      else         Date.jd(EPOCH_JD + floor_to_days_since_epoch, Date::GREGORIAN)  # sub-day: floor to day
      end
    end

    # @return [DateTime] the instant this scalar denotes (UTC).
    def to_datetime
      to_time.to_datetime
    end

    # Unit-aware string: coarse units print at their own granularity so the
    # `(value, unit)` pair stays recoverable (a :M scalar is "2024-03", not
    # "2024-03-01T00:00:00Z", which is indistinguishable from a :D).
    # @return [String]
    def to_s
      case unit.base
      when :Y      then signed_past_four_digits(to_date.strftime("%Y"))
      when :M      then signed_past_four_digits(to_date.strftime("%Y-%m"))
      when :W, :D  then signed_past_four_digits(to_date.strftime("%Y-%m-%d"))
      else              signed_past_four_digits(to_time.iso8601(fractional_second_digits))  # :h .. :as (time shown)
      end
    end

    # A year past four digits carries its sign, which is what tells it from a
    # date written without separators when the text is read back.
    private def signed_past_four_digits (text)
      text.start_with?("-") || to_date.year < 10000 ? text : "+#{text}"
    end

    # @return [String] the instant plus its storage unit.
    def inspect
      tag = unit.count == 1 ? "#{value}#{unit.base}" : "#{value} @ #{unit}"
      "#<CATime::Element #{to_s} (#{tag})>"
    end

    # Three-way compare by INSTANT, reconciling a different unit (both are
    # brought to a common unit both reach exactly, via `diff_unit`), so two
    # datetimes are always ordered regardless of unit.  Returns nil for a
    # non-time operand (Time / DateTime are accepted); per the Comparable
    # contract that makes `==` false and `<` raise, so no explicit `==` is
    # defined (Comparable derives it: same instant -> equal, even cross-unit).
    def <=>(other)
      case other
      when Element
        u = CATime::UnitAlgebra.diff_unit(unit, other.unit)
        instant_in(u) <=> other.instant_in(u)
      when Time
        to_time <=> other.getutc
      when (defined?(DateTime) ? DateTime : nil)
        to_time <=> other.to_time.getutc
      when (defined?(Date) ? Date : nil)
        # a Date names the midnight (UTC) that begins it, as it does when an
        # array is compared with it
        to_time.to_r <=> CATime::Literal.epoch_seconds(other)
      end
    rescue ArgumentError
      nil
    end

    # Hash-key identity is unit-strict (mirrors Ruby: 1 == 1.0 but not
    # 1.eql?(1.0)), so a :s and a :ms scalar at the same instant compare `==`
    # yet key a Hash separately.
    def eql?(other)
      other.is_a?(Element) && other.unit == unit && other.value == value
    end

    # @return [Integer] a hash consistent with #eql? (unit-strict).
    def hash
      [value, unit].hash
    end

    # Marshal carries the tick and its resolution.
    private def marshal_dump = [value, unit.count, unit.base]

    private def marshal_load(data)
      v, count, base = data
      initialize(v, CATime::Resolution.new(count, base))
    end

    # @overload +(td)
    #   Returns this instant advanced by a {CATimedelta::Element}.  The time
    #   is the anchor: the result keeps `self`'s unit and the duration is
    #   converted into it, truncated toward zero when finer (a :D time + a
    #   5 h duration is + 0 days; + 30 h is + 1 day) -- the same rule as the
    #   array {CATime#+}.  A month or year duration on a fixed grid moves
    #   the date as Ruby's `Date#>>` does (the day stays unless the month is
    #   shorter, the time of day stays); a fixed duration on a month or year
    #   grid raises, as does a month on a grid a day does not divide.
    #   @param td [CATimedelta::Element]
    #   @return [CATime::Element]
    #   @raise [TypeError, ArgumentError] on a non-timedelta operand, or a
    #     pair that has no answer on self's grid.
    def +(td)
      shifted_by_duration(one_step_of(td), 1)
    end

    # @overload -(other)
    #   Subtracting a {CATimedelta::Element} yields a {CATime::Element}
    #   (same rule as `+`); subtracting another {CATime::Element} yields
    #   the elapsed duration as a {CATimedelta::Element}, in the `diff_unit`
    #   of the two (same group -> finer unit; cross-group -> the fixed unit).
    #   @param other [CATimedelta::Element, CATime::Element]
    #   @return [CATime::Element, CATimedelta::Element]
    def -(other)
      case other
      when Element
        u = CATime::UnitAlgebra.diff_unit(unit, other.unit)
        v = instant_in(u) - other.instant_in(u)
        CATime::UnitAlgebra.check_term(v, "-")
        CATimedelta::Element.new(v, u)
      when CATimedelta::Element, CATimedelta
        shifted_by_duration(other, -1)
      when CATime
        -(other - self)
      when String, Time, Date
        step = other.is_a?(String) ? one_step_of(other) : other
        return shifted_by_duration(step, -1) unless step.equal?(other)
        (CATime.wrap(CA_INT64([value]), unit: unit) - other)[0]
      else
        raise TypeError, "CATime::Element - #{other.class} is not allowed"
      end
    end

    protected

    # This instant's storage value expressed in `to` unit (exact; raises if the
    # instant does not land on `to`'s grid).
    def instant_in(to)
      return value if to == unit
      CATime::UnitAlgebra.convert_instant!(CA_INT64([value]), unit, to)[0]
    end

    private

    # s +/- td: the time is the anchor, so the result keeps self's unit and
    # the duration is converted into it (truncated toward zero when finer; a
    # month or year duration on a fixed grid moves the date by months).
    # Mirrors the array CATime +/-.
    # A String naming a duration ("3 days") as one step of it; anything else
    # as it is.
    def one_step_of(x)
      return x unless x.is_a?(String)
      res = begin
              CATime::Resolution.parse(x)
            rescue ArgumentError
              return x
            end
      CATimedelta::Element.new(1, res)
    end

    def shifted_by_duration(td, sign)
      # An array of durations gives an array of instants, anchored here.
      return sign > 0 ? td + self : (-td) + self if td.is_a?(CATimedelta)
      unless td.is_a?(CATimedelta::Element)
        raise TypeError,
              "CATime::Element #{sign > 0 ? '+' : '-'} #{td.class} is not " \
              "allowed (add / subtract a CATimedelta)"
      end
      if CATime::UnitAlgebra::CALENDAR.key?(td.unit.base) &&
         !CATime::UnitAlgebra::CALENDAR.key?(unit.base)
        # months on a fixed grid move the date as Date#>> does, as the
        # array does
        months = sign * td.value * CATime::UnitAlgebra.months_per_tick(td.unit)
        return Element.new(CATime::UnitAlgebra.shift_months(CA_INT64([value]), unit, months)[0], unit)
      end
      tv = CATime::UnitAlgebra.duration_on_grid(CA_INT64([td.value]), td.unit, unit)[0]
      v = value + sign * tv
      CATime::UnitAlgebra.check_term(v, sign > 0 ? "+" : "-")
      Element.new(v, unit)
    end

    # Base epoch as a Date.  next_month / next_year clamp end-of-month
    # (Jan 31 -> Feb 28), but the base is day 1, so no clamping ever occurs --
    # do not move the base off the first of the month without revisiting.
    def epoch_date
      Date.new(1970, 1, 1, Date::GREGORIAN)  # proleptic Gregorian, matching to_time
    end

    # Days since the epoch for a fixed sub-day unit (floored toward the past).
    def floor_to_days_since_epoch
      sec = Rational(value) * unit.tick_ratio             # exact seconds
      (sec / 86400).floor
    end

    def fractional_second_digits
      case unit.base
      when :ms                then 3
      when :us                then 6
      when :ns, :ps, :fs, :as then 9  # Time caps at nanoseconds; finer is not shown
      else                         0
      end
    end
  end
end

class CATimedelta
  include CATime::SurfaceFill
  include CATime::OperandValues
  # @overload new(*shape, unit: :ns)
  #   Allocates a new int64 storage CArray of the given `shape` and
  #   wraps it as a CATimedelta Face with the given `unit`.
  #   @param shape [Array<Integer>] shape of the new CATimedelta.
  #   @param unit [Symbol] duration unit.
  #   @return [CATimedelta]
  def self.new(*shape, unit: :ns)
    raw = CArray.int64(*shape)
    wrap(raw, unit: unit)
  end

  # @overload wrap(raw, unit: :ns)
  #   Zero-copy Face wrap of an existing int64 CArray as a duration.
  #   @param raw [CArray] int64 storage.
  #   @param unit [CATime::Resolution, Symbol, String] tick resolution.
  #   @return [CATimedelta]
  def self.wrap(raw, unit: :ns)
    wrap_storage(raw, unit)
  end

  # A single duration: an integer tick count plus the resolution those ticks
  # are counted in.  What a scalar read of a {CATimedelta} returns.
  class Element
    include Comparable
    # @!visibility private
    UNIT_TO_SECONDS = CATime::Element::UNIT_TO_SECONDS

    # storage + value/unit accessors + initialize are C-implemented in
    # ext/ca_obj_timedelta.c (= TypedData_Make_Struct fast path).
    # Methods below are Ruby-side; they call value/unit which are C accessors.

    # @return [Rational] the exact duration in seconds.  A :Y / :M duration
    #   has no exact second count (a month / year is calendar-variable), so it
    #   raises rather than silently handing back a 30.5-day approximation --
    #   use {#to_seconds_approx} when an estimate is acceptable.
    #   @raise [ArgumentError] for a :Y / :M unit.
    def to_seconds
      unless CATime::UnitAlgebra::FIXED.key?(unit.base)
        raise ArgumentError,
              "CATimedelta #{unit} has no exact seconds (a :#{unit.base} is " \
              "calendar-variable); use to_seconds_approx for an estimate"
      end
      Rational(value) * unit.tick_ratio                    # exact seconds
    end

    # @return [Float] an approximate duration in seconds, using nominal
    #   lengths (a month = 30.5 days, a year = 365.25 days).  The name makes
    #   the approximation explicit at the call site.
    def to_seconds_approx
      value * unit.count * (UNIT_TO_SECONDS[unit.base] || 1)
    end

    # @return [String] the value followed by its unit.
    def to_s
      unit.count == 1 ? "#{value}#{unit.base}" : "#{value} @ #{unit}"
    end

    # @return [String]
    def inspect
      "#<CATimedelta::Element #{to_s}>"
    end

    # Three-way compare, reconciling a different unit by the fixed ratio.  A
    # cross-group pair (a :M vs a :s duration) has no order -- there is no fixed
    # ratio -- so it returns nil (Comparable then makes `<` raise and `==`
    # false).  No explicit `==` is defined; Comparable derives it.
    def <=>(other)
      return nil unless other.is_a?(Element)
      return nil unless CATime::UnitAlgebra.same_group?(unit, other.unit)
      u = CATime::UnitAlgebra.finer(unit, other.unit)
      duration_in(u) <=> other.duration_in(u)
    rescue ArgumentError
      nil
    end

    def eql?(other)
      other.is_a?(Element) && other.unit == unit && other.value == value
    end

    # @return [Integer] a hash consistent with #eql? (unit-strict).
    def hash
      [value, unit].hash
    end

    # Marshal carries the tick and its resolution.
    private def marshal_dump = [value, unit.count, unit.base]

    private def marshal_load(data)
      v, count, base = data
      initialize(v, CATime::Resolution.new(count, base))
    end

    # @overload +(other)
    #   Returns the sum of two durations, promoting to the finer unit.  A
    #   cross-group operand (a :M + a :s duration) has no fixed relation and
    #   raises.
    #   @param other [CATimedelta::Element]
    #   @return [CATimedelta::Element]
    def +(other) = combined_with_duration(other, 1)

    # @overload -(other)
    #   Returns the difference of two durations (finer unit; cross-group raises).
    #   @param other [CATimedelta::Element]
    #   @return [CATimedelta::Element]
    def -(other) = combined_with_duration(other, -1)

    # @return [CATimedelta::Element] this duration with its sign reversed.
    def -@ = Element.new(-value, unit)

    # @return [CATimedelta::Element] the magnitude of this duration.
    def abs = Element.new(value.abs, unit)

    # @overload coerce(number)
    #   Lets a duration stand on the right of a number, so `2 * d` is `d * 2`.
    #   @param number [Numeric]
    #   @return [Array]
    def coerce (number)
      [LeftFactor.new(number), self]
    end

    # @overload *(n)
    #   Returns this duration scaled by an Integer.
    #   @param n [Integer]
    #   @return [CATimedelta::Element]
    def *(n)
      raise TypeError, "CATimedelta::Element * #{n.class} is not allowed (Integer only)" unless n.is_a?(Integer)
      v = value * n
      CATime::UnitAlgebra.check_term(v, "*")
      Element.new(v, unit)
    end

    # @overload /(other)
    #   By an Integer -> a scaled {CATimedelta::Element}, the quotient
    #   truncated toward zero (a duration is a magnitude, so it shrinks
    #   toward zero -- the same direction {CATimedelta#/} and #to_unit
    #   take, not Ruby Integer division's floor); by another
    #   {CATimedelta::Element} -> their dimensionless ratio as a `Rational`
    #   (both brought to the finer unit; cross-group raises).
    #   @param other [Integer, CATimedelta::Element]
    #   @return [CATimedelta::Element, Rational]
    def /(other)
      case other
      when Integer then Element.new(Rational(value, other).truncate, unit)
      when Element
        u = CATime::UnitAlgebra.finer(unit, other.unit)
        Rational(duration_in(u), other.duration_in(u))
      else
        raise TypeError, "CATimedelta::Element / #{other.class} is not allowed"
      end
    end

    protected

    # This duration's value expressed in `to` unit (exact scale; raises on a
    # cross-group or non-whole conversion).
    def duration_in(to)
      return value if to == unit
      CATime::UnitAlgebra.convert_scale!(CA_INT64([value]), unit, to)[0]
    end

    private

    def combined_with_duration(other, sign)
      # An array gives an array: durations by durations, and instants for a
      # duration added to times (subtracting times from a duration is not
      # defined).
      case other
      when CATimedelta then return sign > 0 ? other + self : -(other - self)
      when CATime      then return other + self if sign > 0
      end
      unless other.is_a?(Element)
        raise TypeError,
              "CATimedelta::Element #{sign > 0 ? '+' : '-'} #{other.class} is not allowed"
      end
      u = CATime::UnitAlgebra.finer(unit, other.unit)
      v = duration_in(u) + sign * other.duration_in(u)
      CATime::UnitAlgebra.check_term(v, sign > 0 ? "+" : "-")
      Element.new(v, u)
    end
  end
end

# ============================================================================
# Ruby surface operators (CATime)
# ============================================================================

class CATime
  # NOTE: for internal ops accessing the storage CArray (= int64), use `parent`
  # directly. `value` is a user-facing canonical method (= mask-strip CARefer
  # view) with a lift hook deployed in the C layer; do not shadow.

  # Sanctioned external accessor that pairs with the existing `unit` reader.
  # An interop bridge (carray-xarray, carray-pycall consumers, etc.) can
  # read out the int64 count + unit without reaching into `parent` (= an
  # internal-contract accessor).  The reference epoch is the implicit Unix
  # epoch (1970-01-01 UTC) baked into the convention at the top of this
  # file and into the C layer's Time.at-based decoding; it is not a
  # per-instance state and therefore is not exposed as an accessor.
  #
  #   ca.ticks               # => CArray (int64), tick counts since 1970-01-01 UTC
  #   ca.unit                # => Symbol (:Y :M :W :D :h :m :s :ms :us :ns ...)
  # @overload ticks
  #   Returns the underlying int64 CArray of tick counts since the
  #   Unix epoch (1970-01-01 UTC) — the k-th tick of this array's
  #   resolution (see §4 of docs/CATime.md).  It is a view of the
  #   storage: writing it (`t.ticks[0] = 5`) writes the time.  A cell of
  #   the time itself takes an instant, not an Integer.
  #   @return [CArray]
  def ticks
    face_storage
  end

  # @overload to_unit(unit)
  #   Returns the same instants re-expressed on the `unit` grid: a new
  #   {CATime} whose storage resolution is `unit`.  Changing the resolution
  #   is a cast, not an assertion -- the same relation `CArray.time` has to
  #   its input:
  #
  #   - **Finer target** (`:D` -> `:h`, `:Y` -> `:M`, `:M` -> `:s`): exact.
  #     Every instant lands on the new grid unchanged.
  #   - **Coarser target** (`:h` -> `:D`, `:D` -> `:M`): each instant floors
  #     to the head of the `unit` tick it falls in -- toward the past, so a
  #     pre-epoch instant floors the same way a post-epoch one does.  Use
  #     {#ceil} / {#round} first to land on a different boundary.
  #
  #   The calendar / fixed-length boundary is crossed by civil-date algebra,
  #   not by a ratio: a `:M` value is a real instant (the month's first
  #   midnight), so `:M` -> `:D` widens exactly and `:D` -> `:M` floors to
  #   the containing month.  `:Y` / `:M` -> `:W` is the one refusal, since a
  #   month head is not week-aligned and widening would move the instant.
  #
  #   A *duration* has no such conversion ({CATimedelta#to_unit} truncates
  #   toward zero and refuses to cross the boundary at all).
  #   @param unit [Resolution, Symbol, String] target resolution.
  #   @return [CATime]
  #   @raise [ArgumentError] on `:Y` / `:M` -> `:W`.
  #   @raise [RangeError] when the widened ticks overflow int64.
  def to_unit(unit)
    to = CATime::Resolution.parse(unit)
    # The conversion hands back the storage itself when the unit does not
    # change; the result is a new array whichever unit is asked for.
    return face_storage.copy.time(unit: to) if to == self.unit
    CATime::UnitAlgebra.convert_instant_floor(face_storage, self.unit, to).time(unit: to)
  end

  # @overload +(other)
  #   Returns `self + other` for a {CATimedelta}: the time is the
  #   anchor, so the result keeps `self`'s unit and the duration is converted
  #   into it (a duration finer than `self`'s unit is truncated to it; a
  #   coarser one that is not a whole number of `self`'s ticks raises).  A
  #   month or year duration on a fixed grid moves each date as Ruby's
  #   `Date#>>` does: the day stays unless the new month is shorter (then it
  #   is that month's last day), and the time of day stays, so
  #   `2024-01-31 + 1 month` is `2024-02-29`.  The grid has to divide a day
  #   into whole ticks; on any other (`:W`, `"3 days"`) a month raises, as a
  #   fixed duration on a month or year grid does.  Adding two datetimes is
  #   ill-defined.  A single duration -- a {CATimedelta::Element} or a String
  #   such as `"3 days"` -- is added to every cell; a String is one step of
  #   its own resolution, so `"15 minutes"` on a `"10 minutes"` grid raises
  #   as `CArray.int64(1).timedelta(unit: "15 minutes")` does.
  #   @param other [CATimedelta, CATimedelta::Element, String]
  #     (or a MemoryView producer whose +to_ca+ gives one, such as an Arrow
  #     duration array)
  #   @return [CATime]
  #   @raise [TypeError] on a non-timedelta operand.
  #   @raise [ArgumentError] when the duration does not land on `self`'s grid.
  #   @raise [RangeError] when a result leaves the range of int64 ticks.
  def +(other)
    given, other = other, CATime::UnitAlgebra.operand(other)
    other = CATime::UnitAlgebra.step_operand(other) ||
            CATime::UnitAlgebra.scalar_operand(other, unit) || other
    case other
    when CATimedelta
      return shifted_by_months(other, 1) if moved_by_months?(other)
      d = CATime::UnitAlgebra.duration_on_grid(other.parent, other.unit, unit)
      d = d[0] if other.scalar?
      CATime::UnitAlgebra.checked_add(face_storage, d).time(unit: unit)
    when CATime
      raise TypeError, "CATime + CATime is ill-defined"
    else
      raise TypeError, "CATime + #{CATime::UnitAlgebra.operand_name(given)} is not allowed: add a duration " \
                       "(a CATimedelta, a CATimedelta::Element or a String such as \"3 days\")"
    end
  end

  # @overload -(other)
  #   Subtracting a {CATimedelta} yields a {CATime} at `self`'s unit (the
  #   duration is converted into it, truncated when finer); subtracting
  #   another {CATime} yields a {CATimedelta} at the finer of the two
  #   units (cross-group falls to the fixed unit).  A single duration (a
  #   {CATimedelta::Element}, `"3 days"`) or time (a {CATime::Element}, a
  #   `Time`, a `Date`, `"2024-01-02"`) is subtracted from every cell.
  #   @param other [CATimedelta, CATime, CATimedelta::Element, CATime::Element, Time, Date, String]
  #     (or a MemoryView producer whose +to_ca+ gives one, such as an Arrow
  #     duration or timestamp array)
  #   @return [CATime, CATimedelta]
  #   @raise [TypeError] on an unsupported operand.
  def -(other)
    given, other = other, CATime::UnitAlgebra.operand(other)
    other = CATime::UnitAlgebra.step_operand(other) ||
            CATime::UnitAlgebra.scalar_operand(other, unit) || other
    case other
    when CATimedelta
      return shifted_by_months(other, -1) if moved_by_months?(other)
      d = CATime::UnitAlgebra.duration_on_grid(other.parent, other.unit, unit)
      d = d[0] if other.scalar?
      CATime::UnitAlgebra.checked_sub(face_storage, d).time(unit: unit)
    when CATime
      u = CATime::UnitAlgebra.diff_unit(unit, other.unit)
      a = CATime::UnitAlgebra.convert_instant!(face_storage, unit, u)
      b = CATime::UnitAlgebra.convert_instant!(other.parent, other.unit, u)
      b = b[0] if other.scalar?
      CATime::UnitAlgebra.checked_sub(a, b).timedelta(unit: u)
    else
      raise TypeError, "CATime - #{CATime::UnitAlgebra.operand_name(given)} is not allowed: subtract a duration " \
                       "(a CATimedelta, a CATimedelta::Element or a String such as \"3 days\") " \
                       "or a time (a CATime, a CATime::Element, a Time, a Date or a String)"
    end
  end

  # The word form of {#+}.
  # @return [CATime]
  alias_method :add, :+
  # The word form of {#-}.
  # @return [CATime, CATimedelta]
  alias_method :sub, :-

  # Whether a duration moves this time by calendar months: a month or year
  # duration on a time whose grid is fixed-length.  A time on a month or year
  # grid adds it as months already, and a fixed duration on a calendar grid
  # is refused by the scale conversion.
  private def moved_by_months? (td)
    CATime::UnitAlgebra::CALENDAR.key?(td.unit.base) &&
      !CATime::UnitAlgebra::CALENDAR.key?(unit.base)
  end

  # self moved by the months of +td+ (+sign+ 1 to add, -1 to subtract), as
  # Ruby's Date#>> moves a date: the day is kept unless the month is shorter.
  private def shifted_by_months (td, sign)
    months = td.parent.int64 * (sign * CATime::UnitAlgebra.months_per_tick(td.unit))
    months = months[0] if td.scalar?
    CATime::UnitAlgebra.shift_months(face_storage, unit, months).time(unit: unit)
  end

  # Element-wise comparison (< <= > >= <=>) rides the core comparison Face
  # gate (ca_face_reconcile_comparison in ext/ca_obj_face.c): the inherited
  # CArray operators descend to storage and reconcile a CATime RHS in a
  # different unit via to_comparable, returning a boolean CArray.  <=> is the
  # base CArray#<=> composed from the (gated) > and <.

  # Element decode convention via the C-layer macro
  # `CA_FACE_STORAGE_TO_ELEMENT_IF_FACE`: no Ruby `[]` override is needed, a
  # scalar auto-decodes on all scalar-return paths such as `ca[i,j,k]` /
  # `ca[k]`.  storage_to_element itself lives in C (ext/ca_obj_datetime.c)
  # so the hot path stays off Ruby method dispatch.  Its write counterpart
  # is element_to_storage (below, surface -> storage on store).

  # @!group Reductions

  # min / max / minmax are order-structure reductions: they ride the core
  # reduce Face gate (ORDERABLE storage descent + output re-lift, see
  # ext/mkkernel.rb face_gate: :relift), so the inherited methods return the
  # Element / CATime shapes directly.  The extremes are actual elements, so
  # they keep the storage unit (no rounding, unlike mean).

  # The centroid / spread / order reductions report on the array's own grid:
  # they run on the storage ticks and round the result back to the nearest
  # tick of `unit`.  A caller who needs a finer answer declares the grid
  # first (`t.to_unit(:ms).mean`) -- the same rule linear_fetch follows.
  # Rounding is to nearest, and a tie goes to the later tick: rounding half
  # away from zero would send a tie later after 1970 and earlier before it,
  # so moving the data by whole days would change the answer.

  # @overload mean(axis: nil, **opts)
  #   Returns the centroid time on `self`'s unit (§8), rounded to the
  #   nearest tick.
  #   @return [Element, CATime]
  def mean(*args, **opts)
    reduce_on_own_grid(:mean, :time, args, opts)
  end

  # @overload median(axis: nil, **opts)
  #   Returns the median time on `self`'s unit (§8).  An odd-count full
  #   reduction is an actual element (exact); the even-count / per-axis
  #   cases interpolate and round to the nearest tick.
  #   @return [Element, CATime]
  def median(*args, **opts)
    reduce_on_own_grid(:median, :time, args, opts)
  end

  # @overload percentile(*p, axis: nil, **opts)
  #   Returns the percentile instants on `self`'s unit, in the shapes the
  #   plain {CArray#percentile} uses: one `p` reduces to a single value
  #   (an {Element}, or a {CATime} with `axis:`), an Array of `p` gives an
  #   Array of those, and several `p` (or a CArray of `p`) one {CATime}
  #   with the `p` axes in front.
  #   @return [Element, CATime, Array<Element>, Array<CATime>]
  def percentile(*args, **opts)
    reduce_on_own_grid(:percentile, :time, args, opts)
  end

  # @overload quantile(axis: nil, **opts)
  #   Returns the five quartile instants `[p0, p25, p50, p75, p100]` on
  #   `self`'s unit (shorthand for `percentile([0, 25, 50, 75, 100])`).
  #   @return [Array<Element>, Array<CATime>]
  def quantile(*args, **opts)
    reduce_on_own_grid(:quantile, :time, args, opts)
  end

  # @overload stddev(axis: nil, **opts)
  #   Returns the spread of the instants as a {CATimedelta} (a duration) on
  #   `self`'s unit.  A spread is not a lattice point, so the rounding costs
  #   more here than for a centroid: on a coarse unit use
  #   `t.to_unit(:h).stddev` when the precision matters (§8).
  #   @return [CATimedelta::Element, CATimedelta]
  def stddev(*args, **opts)
    reduce_on_own_grid(:stddev, :timedelta, args, opts)
  end

  # @overload stddevp(axis: nil, **opts)
  #   Returns the population spread as a {CATimedelta}, in the same shapes
  #   as {#stddev}.
  #   @return [CATimedelta::Element, CATimedelta]
  def stddevp(*args, **opts)
    reduce_on_own_grid(:stddevp, :timedelta, args, opts)
  end

  # @overload sum(*)
  #   Not supported; use {#mean} for a centroid.
  #   @raise [CArray::DataTypeError] always.
  def sum(*)
    raise CArray::DataTypeError, "CATime#sum is ill-defined; use mean for centroid"
  end

  # @overload accumulate(*)
  #   Not supported, for the same reason as {#sum}.
  #   @raise [CArray::DataTypeError] always.
  def accumulate(*); raise CArray::DataTypeError, "CATime#accumulate is ill-defined (a sum of instants)"; end

  # @overload cumsum(*)
  #   Not supported, for the same reason as {#sum}.  The running position
  #   relative to the first instant is `(t - t[0])` cumulated as durations.
  #   @raise [CArray::DataTypeError] always.
  def cumsum(*); raise CArray::DataTypeError, "CATime#cumsum is ill-defined (a sum of instants)"; end

  # @overload prod(*)
  #   Not supported: a product of instants has no meaning.
  #   @raise [CArray::DataTypeError] always.
  def prod(*); raise CArray::DataTypeError, "CATime#prod is ill-defined (a product of instants)"; end

  # @overload cumprod(*)
  #   Not supported, for the same reason as {#prod}.
  #   @raise [CArray::DataTypeError] always.
  def cumprod(*); raise CArray::DataTypeError, "CATime#cumprod is ill-defined (a product of instants)"; end

  # @overload variance(*)
  #   Not supported: the variance of instants has squared-time units, which
  #   no type represents (ill-defined, like {#sum}).  Use {#stddev} for the
  #   spread as a duration.
  #   @raise [CArray::DataTypeError] always.
  def variance(*); raise CArray::DataTypeError, "CATime#variance is ill-defined (squared-time units); use stddev"; end

  # @overload variancep(*)
  #   Not supported, for the same reason as {#variance}.  Use {#stddevp}.
  #   @raise [CArray::DataTypeError] always.
  def variancep(*); raise CArray::DataTypeError, "CATime#variancep is ill-defined (squared-time units); use stddevp"; end
  # @!endgroup

  # sort / partition ride the core sort Face gate (ORDERABLE storage
  # descent + output re-lift): the inherited CArray#sort / #partition
  # return a sorted CATime with the same unit, so no override is
  # needed.

  # @overload to_comparable(operand)
  #   Brings `operand` into `self`'s unit space for a direct storage
  #   comparison (comparison operators / search family / linear_section).
  #   `self` is the reference Face -- always one of our classes -- so it
  #   class-dispatches the operand rather than requiring every operand type
  #   to know every Face (which a core class like Time could not).
  #   CATime is ORDERABLE but not COMPARABLE (an operand may carry a
  #   different unit or shape), so the gate routes the operand through here.
  #
  #   Accepted operands: another {CATime} (unit-rescaled to self),
  #   a {Element} (lifted to a length-1 CATime), and an instant written
  #   outside CArray -- a Ruby `Time`, `Date`, `DateTime`, or a `String` in
  #   the grammar {CArray.time} reads (UTC unless it carries an offset).
  #   Those are read at the precision they carry, not at self's unit, and
  #   then go through the same conversion as a CATime: "2024-01-02 09:00"
  #   against a day-unit array raises rather than matching 2024-01-02.  A
  #   bare Integer / other type raises; descend to `ca.parent` to compare
  #   the hidden storage directly.  An Array of any of these is a 1-D set
  #   of instants (the value set of {#is_in}).
  #
  #   The rescale is an INSTANT conversion (convert_instant!), lossless: a
  #   coarser->finer unit always converts; a finer->coarser unit converts only
  #   when every value lands exactly on the coarser grid, else raises.  Unlike
  #   a duration, a cross-group time cast IS possible via civil-date
  #   algebra (a :M value has a well-defined instant): :M/:Y widen exactly to
  #   :D and finer, and a fixed operand coarsens to :M/:Y only when it sits on
  #   the calendar boundary (:W is the one exception -- month/year starts are
  #   not week-aligned, so :Y/:M <-> :W raises).
  #   @param operand [CATime, CATime::Element, Time, Date, DateTime, String, Array]
  #   @return [CATime] in self's unit.
  #   @raise [TypeError, ArgumentError] on an unreconcilable operand / unit.
  # Returns `[self, other]` in one unit that holds every value of both
  # exactly: the finer grid of two same-group units, or the fixed-length one
  # of a calendar / fixed pair (a month begins on a day).  A lookup between
  # two arrays of different units (is_in, the set operations, locate_addr and
  # the joins on them) meets there, so it does not depend on which array is
  # the receiver.
  # @api private
  private def in_common_unit_with (other)
    return [self, other] if other.unit == unit
    u = CATime::UnitAlgebra.diff_unit(unit, other.unit)
    [to_unit(u), other.to_unit(u)]
  end

  private def common_unit (a, b)
    CATime::UnitAlgebra.diff_unit(a, b)
  end

  # One instant as a length-1 time array in its own unit, or nil.
  private def lift_value (operand)
    case operand
    when CATime::Element
      CATime.wrap(CA_INT64([operand.value]), unit: operand.unit)
    when Time, String, Date
      CATime::Literal.exact_instant(operand)
    end
  end

  # A value no time cell can be: eq, ne, count and search find no cell for
  # it, as a numeric array finds none for nil.  A time, a String (a time
  # written out, which is read and refused when it does not read) and an
  # Integer (the raw ticks, refused with a pointer to #ticks) are asked.
  private def foreign_value? (value)
    case value
    when CATime::Element, CATimedelta::Element, Time, Date, String, Integer, Array, CArray
      false
    else
      true
    end
  end

  private def to_comparable (operand)
    case operand
    when CATime
      return operand if operand.unit == unit
      CATime::UnitAlgebra.convert_instant!(operand.parent, operand.unit, unit)
                           .time(unit: unit)
    when CATime::Element
      lifted = CATime.wrap(CA_INT64([operand.value]), unit: operand.unit)
      to_comparable(lifted)
    when Time, String, Date
      to_comparable(CATime::Literal.exact_instant(operand))
    when Array, CArray
      # A set of instants written one by one (is_in(["2024-01-02", ...])),
      # or an array that is not a time array (an object column of Time
      # values, a string column), read value by value.
      reconcile_values(operand)
    else
      raise TypeError,
            "CATime cannot reconcile #{operand.class} " \
            "(compare #ticks for the raw int64 storage)"
    end
  end

  # @overload element_to_storage(surface)
  #   Write-direction counterpart of storage_to_element (the store hook fired
  #   from rb_ca_obj2ptr): brings a surface value object into this Face's
  #   int64 storage (count in self's unit since the Unix epoch) so a scalar
  #   store round-trips with a fetch.  A {Element} / `Time` / `Date` /
  #   `DateTime` / `String` is reconciled to self's unit via {#to_comparable}
  #   (same lossless discipline: a cross-group unit or a non-exact
  #   finer->coarser cast raises).  An Integer is not an instant and
  #   raises; the raw tick is written through {#ticks}.
  #   @param surface [Element, Time, Date, DateTime, String]
  #   @return [Integer, Object] the storage-domain value, or `surface`
  #     unchanged for a pass-through type.
  #   @raise [TypeError, ArgumentError] on an unreconcilable surface / unit.
  private def element_to_storage (surface)
    case surface
    when Integer
      raise TypeError, "#{CATime::UnitAlgebra.method_called_by_user}: an Integer is not a time; write an instant (a Time, Date, String or CATime::Element), or the raw tick through #ticks"
    when nil
      raise TypeError, "#{CATime::UnitAlgebra.method_called_by_user}: nil is not a value of a time cell; assign UNDEF to mask the cell"
    else
      to_comparable(surface).parent[0]
    end
  end

  # NOTE: search (bsearch / search / bsearch_addr) and linear_section need NO
  # per-method override.  The C kernel gate descends an ORDERABLE Face
  # reference to storage and, for a Face query, calls to_comparable itself to
  # reconcile it -- so declaring ORDERABLE (init flag) and defining
  # to_comparable (above) is the whole contract.  linear_fetch is the one
  # exception: it returns a value rather than a position, so it re-lifts
  # (below).

  # @overload linear_fetch(addr, axis: nil)
  #   Returns the time at the fractional position `addr` on this array's
  #   grid, interpolating between the two bracketing instants.  The inverse
  #   of `linear_section`, and the reason for the override: `linear_fetch`
  #   returns a *value*, so the result is a {CATime} again, whereas
  #   `linear_section` returns a position and stays a plain index.
  #
  #   The result keeps `self`'s unit -- the array's grid is the output grid,
  #   so an instant that lands between two ticks is rounded to the nearest
  #   one.  Widen the grid first when the interpolation needs finer
  #   resolution: `t.to_unit(:ms).linear_fetch(addr)` interpolates on the
  #   millisecond grid.  (Unlike {#mean} / {#median}, which collapse the axis
  #   and therefore have no output grid to preserve, so they refine the
  #   resolution instead.)
  #
  #   An out-of-range `addr` yields UNDEF rather than the NaN that a plain
  #   float axis returns -- int64 storage has no NaN to carry a sentinel.  A
  #   masked `addr` cell stays UNDEF (the kernel's own rule: an undetermined
  #   query gets an undetermined answer).
  #   @param addr [Float, CArray] fractional position(s) into `self`.
  #   @param axis [Integer, nil]
  #   @return [Element, CATime] an {Element} for a scalar `addr`, `nil` when
  #     that single answer is undetermined.
  def linear_fetch (addr, **opts)
    r = face_storage.float64.linear_fetch(addr, **opts)
    case r
    when CArray
      # mask_invalid before the int64 cast: the cast turns a NaN into 0, which
      # would read as the epoch instead of "no answer".
      r.mask_invalid.round.int64.time(unit: unit)
    when Numeric
      # Scalar query.  Out of range -> nil, joining the nil the kernel already
      # returns for a masked scalar query: one "no answer" on this path.
      r.to_f.nan? ? nil : Element.new(r.round, unit)
    else
      r                                   # nil (masked scalar query)
    end
  end

  # ====================================================================
  # pandas .dt.* style field accessors
  # ====================================================================
  #
  # Face-strip semantic: each accessor returns a CArray of Integer / bool
  # (= year / month / etc. are not time, they descend to the storage
  # type), computed directly from the storage int64.
  # ====================================================================

  # @overload to_time
  #   Converts every element to a Ruby `Time` (UTC), returned as an object
  #   CArray.  Array-level counterpart to {Element#to_time}.
  #   @return [CArray]
  def to_time
    if CATime::UnitAlgebra::FIXED.key?(unit.base)
      f = unit.tick_ratio                        # exact seconds / tick (Rational)
      face_storage.convert(:object) {|v| Time.at(v * f, in: 'UTC')}
    else                                         # calendar: exact granule midnight
      (days_since_epoch * 86400).convert(:object) {|v| Time.at(v, in: 'UTC')}
    end
  end

  # @overload to_date
  #   Converts every element to a Ruby `Date` (UTC), returned as an object
  #   CArray.  A sub-day unit floors to its day.  Array-level counterpart to
  #   {Element#to_date}.
  #   @return [CArray]
  def to_date
    # 2440588 = JD of 1970-01-01; proleptic Gregorian to match to_time and the field accessors.
    days_since_epoch.convert(:object) {|d| Date.jd(2440588 + d, Date::GREGORIAN)}
  end

  # @overload to_datetime
  #   Converts every element to a Ruby `DateTime` (UTC offset 0), returned
  #   as an object CArray.
  #   @return [CArray]
  def to_datetime
    to_time.convert(:object) {|t| t.to_datetime}
  end

  # @!group Field accessors
  # Each accessor returns an integer CArray with the requested calendar /
  # clock field extracted from every element (UTC), computed by vectorized
  # civil-date algebra directly on the int64 storage -- no per-cell Time.
  # Exact for every unit, including :M / :Y (where the old Time.at path drifted
  # by using 30.5-day / 365.25-day approximations).  Fields finer than the
  # storage unit collapse to their zero point, and the input mask propagates.
  # @return [CArray]
  def year
    case unit.base
    when :Y then face_storage * unit.count + 1970
    when :M then (face_storage * unit.count + 1970 * 12) / 12
    else CATime::Civil.civil_from_days(days_since_epoch)[0]
    end
  end

  # Calendar month, 1..12.  Every cell is 1 for `:Y` storage, which does not
  # resolve months.
  # @return [CArray] integer.
  def month
    case unit.base
    when :Y then face_storage * 0 + 1
    when :M
      mo = face_storage * unit.count + 1970 * 12
      mo % 12 + 1
    else CATime::Civil.civil_from_days(days_since_epoch)[1]
    end
  end

  # Day of the month, 1..31.  Every cell is 1 for `:Y` / `:M` storage, which
  # does not resolve days.
  # @return [CArray] integer.
  def day
    case unit.base
    when :Y, :M then face_storage * 0 + 1
    else CATime::Civil.civil_from_days(days_since_epoch)[2]
    end
  end

  # Hour of the day, 0..23; 0 when the storage unit is coarser than an hour.
  # @return [CArray] integer.
  def hour;   clock_field(:h); end
  # Minute of the hour, 0..59; 0 when the storage unit is coarser than a minute.
  # @return [CArray] integer.
  def minute; clock_field(:m); end
  # Second of the minute, 0..59; 0 when the storage unit is coarser than a second.
  # @return [CArray] integer.
  def second; clock_field(:s); end

  # Quarter of the year, 1..4 (January to March is 1).  For a fiscal year,
  # count quarters with `timesteps(unit: "3 months", origin:)`.
  # @return [CArray] integer.
  def quarter
    (month - 1) / 3 + 1
  end

  # ISO 8601 week number, 1..53.  A week runs Monday to Sunday and belongs
  # to the year its Thursday is in, so the first days of January can be in
  # the last week of the year before, and the last days of December in
  # week 1 of the next; {#iso_year} is that year.
  # @return [CArray] integer.
  def iso_week
    thursday, year = iso_thursday
    ones = CArray.int64(*shape) { 1 }
    (thursday - CATime::Civil.days_from_civil(year, ones, ones)) / 7 + 1
  end

  # The ISO 8601 year of each time's week (see {#iso_week}): the calendar
  # year except in the few days around New Year whose week is counted in the
  # neighbouring year.
  # @return [CArray] integer.
  def iso_year
    iso_thursday[1]
  end

  # The Thursday of each time's ISO week, in days since the epoch, and the
  # year it falls in.
  private def iso_thursday
    days = days_since_epoch
    iso_weekday = (days + 3) % 7 + 1          # Monday 1 .. Sunday 7; 1970-01-01 is a Thursday
    thursday = days - iso_weekday + 4
    [thursday, CATime::Civil.civil_from_days(thursday)[0]]
  end

  # Number of days in the month, 28..31 (January's for `:Y` storage, which
  # does not resolve months).  `t.day.eq(t.days_in_month)` is the last day of
  # the month.
  # @return [CArray] integer.
  def days_in_month
    y, m, = CATime::Civil.civil_from_days(days_since_epoch)
    ones = CArray.int64(*shape) { 1 }
    ord  = y * 12 + m                     # the next month's ordinal (m is 1..12)
    ny   = ord / 12
    CATime::Civil.days_from_civil(ny, ord - ny * 12 + 1, ones) -
      CATime::Civil.days_from_civil(y, m, ones)
  end

  # Day of the week, Sunday = 0 .. Saturday = 6.
  # @return [CArray] integer.
  def weekday
    # 1970-01-01 is a Thursday (wday 4); Sun=0..Sat=6.
    n = days_since_epoch + 4
    n % 7
  end

  # Day of the year, 1..366.
  # @return [CArray] integer.
  def yday
    d    = days_since_epoch
    y    = CATime::Civil.civil_from_days(d)[0]
    ones = CArray.int64(*shape) { 1 }
    d - CATime::Civil.days_from_civil(y, ones, ones) + 1
  end
  # @!endgroup

  # @overload jd
  #   Returns the Julian Day Number for each element.
  #   @return [CArray]
  def jd
    to_time.convert(:int32) {|t| t.to_date.jd}
  end

  # @overload ajd
  #   Returns the Astronomical Julian Day (float, offset by half a
  #   day) for each element.
  #   @return [CArray]
  def ajd
    to_time.convert(:float64) {|t| t.to_datetime.ajd.to_f}
  end

  # @overload is_leap
  #   Returns a boolean CArray flagging elements that fall in a
  #   leap year (UTC).
  #   @return [CArray]
  def is_leap
    y = year
    ((y % 4).eq(0) & (y % 100).ne(0)) | (y % 400).eq(0)
  end

  # @overload strftime(fmt)
  #   Returns a {CAString} whose elements are the per-cell
  #   `Time#strftime(fmt)` result (UTC).  The input mask propagates.
  #   @param fmt [String] strftime format string.
  #   @return [CAString]
  def strftime(fmt)
    CAString.wrap(to_time.convert(:object) {|t| t.strftime(fmt)})
  end

  private

  # Reduce to `kind` (:time -> CATime, :timedelta -> CATimedelta) on the
  # array's own grid.  The reduction runs on the storage ticks -- for a
  # calendar unit that means the month / year ordinal, so a :M centroid is
  # the centroid of month numbers (a caller wanting the day-space answer
  # writes to_unit(:D) first) -- and the result is rounded back to a tick.
  def reduce_on_own_grid(op, kind, args, opts)
    with_surface_fill(opts) do |o|
      round_and_relift(face_storage.public_send(op, *args, **o), kind)
    end
  end

  # Round-to-nearest onto the storage grid, then wear the Face again.  An
  # Array arrives from the multi-p percentile / quantile shapes; UNDEF and
  # nil (empty or all-masked) pass through untouched.
  def round_and_relift(r, kind)
    case r
    when Numeric
      v = kind == :timedelta ? r.round : (r + 0.5).floor
      kind == :timedelta ? CATimedelta::Element.new(v, unit) : Element.new(v, unit)
    when CArray
      # A cell with no answer arrives masked and the mask survives the cast.
      # NaN does not: it has no int64 image, so a `fill_value: Float::NAN`
      # cell would cast to garbage bits.  mask_invalid turns it into UNDEF,
      # which is what "no answer" means here.
      near = kind == :timedelta ? r.round : (r + 0.5).floor
      iv = near.mask_invalid.int64
      kind == :timedelta ? iv.timedelta(unit: unit) : iv.time(unit: unit)
    when Array
      r.map {|x| round_and_relift(x, kind)}
    else
      r    # UNDEF / nil passthrough (empty or all-masked reduction)
    end
  end

  # inspect's name for the array: the class and the tick, which the storage
  # type name (fixlen[8]) does not tell.
  private def inspect_label
    "#{self.class}[#{unit}]"
  end

  # inspect's cell: the instant as Element#to_s writes it, but with the
  # digits of a second that some cell of the array needs, the same in every
  # cell so that the cells line up; the unit is in the label.
  private def inspect_cell_formatter
    digits = inspect_second_digits
    lambda do |e|
      case e.unit.base
      when :Y, :M, :W, :D then e.to_s
      else                     e.to_time.iso8601(digits)
      end
    end
  end

  # The digits of a second inspect writes: 0, 3, 6 or 9, the fewest that
  # show every present cell exactly (9 at most, as Time holds).
  private def inspect_second_digits
    base_digits = { ms: 3, us: 6, ns: 9, ps: 12, fs: 15, as: 18 }[unit.base]
    return 0 unless base_digits
    count = unit.count
    [0, 3, 6, 9].each do |d|
      break if d >= base_digits
      m = 10**(base_digits - d)
      # ticks * count is a multiple of m when ticks is one of m / gcd(m, count),
      # which does not multiply out of int64.
      return d if (ticks % (m / m.gcd(count))).eq(0).all
    end
    [base_digits, 9].min
  end

end

# ============================================================================
# Ruby surface operators (CATimedelta)
# ============================================================================

class CATimedelta
  # NOTE: internal ops use `parent` directly. `value` is a C-layer canonical
  # method (mask-strip) with a lift hook deployed in the C layer; do not
  # shadow.

  # @overload ticks
  #   Returns the underlying int64 CArray of tick counts — the duration
  #   measured in this array's resolution (see {CATime#ticks}).
  #   @return [CArray]
  def ticks
    face_storage
  end

  # @overload to_unit(unit)
  #   Returns the same durations re-expressed on the `unit` grid: a new
  #   {CATimedelta} whose storage resolution is `unit`.  A finer target is
  #   exact (`:D` -> `:h`); a coarser one drops the sub-`unit` remainder
  #   **toward zero** (`+30 h` -> `+1 D`, `-30 h` -> `-1 D`), the same
  #   truncation `dt + td` already applies.
  #
  #   The direction differs from {CATime#to_unit} on purpose: a time is a
  #   point on an axis, so it floors toward the past; a duration is a
  #   magnitude, so it shrinks toward zero.
  #
  #   A calendar / fixed-length pair always raises -- unlike an instant, a
  #   duration of one month has no length in days.
  #   @param unit [Resolution, Symbol, String] target resolution.
  #   @return [CATimedelta]
  #   @raise [ArgumentError] on a calendar / fixed-length pair.
  #   @raise [RangeError] when the widened ticks overflow int64.
  def to_unit(unit)
    to = CATime::Resolution.parse(unit)
    # As CATime#to_unit: a new array even when the unit does not change.
    return face_storage.copy.timedelta(unit: to) if to == self.unit
    CATime::UnitAlgebra.convert_scale_trunc(face_storage, self.unit, to).timedelta(unit: to)
  end

  # @overload +(other)
  #   Returns `self + other`. A {CATimedelta} operand yields a
  #   {CATimedelta}; a {CATime} operand delegates to
  #   {CATime#+} (commutative).
  #   @param other [CATimedelta, CATime]
  #     (or a MemoryView producer whose +to_ca+ gives one, such as an Arrow
  #     duration or timestamp array)
  #   @return [CATimedelta, CATime]
  #   @raise [TypeError] on incompatible operands.
  def +(other)
    given, other = other, CATime::UnitAlgebra.operand(other)
    other = CATime::UnitAlgebra.scalar_operand(other, unit) || other
    case other
    when CATimedelta
      u = common_duration_unit(other.unit)
      a = CATime::UnitAlgebra.convert_scale!(face_storage, unit, u)
      b = CATime::UnitAlgebra.convert_scale!(other.parent, other.unit, u)
      b = b[0] if other.scalar?
      CATime::UnitAlgebra.checked_add(a, b).timedelta(unit: u)
    when CATime
      return other + self unless other.scalar?   # commutative -> time's unit
      d = CATime::UnitAlgebra.duration_on_grid(face_storage, unit, other.unit)
      CATime::UnitAlgebra.checked_add(d, other.parent[0]).time(unit: other.unit)
    else
      raise TypeError, "CATimedelta + #{CATime::UnitAlgebra.operand_name(given)} is not allowed"
    end
  end

  # @overload -(other)
  #   Returns the difference of two {CATimedelta} at the finer of the two
  #   units (a cross-group pair raises).
  #   @param other [CATimedelta]
  #     (or a MemoryView producer whose +to_ca+ gives one, such as an Arrow
  #     duration array)
  #   @return [CATimedelta]
  #   @raise [TypeError] on a non-timedelta operand.
  def -(other)
    given, other = other, CATime::UnitAlgebra.operand(other)
    other = CATime::UnitAlgebra.scalar_operand(other, unit) || other
    case other
    when CATimedelta
      u = common_duration_unit(other.unit)
      a = CATime::UnitAlgebra.convert_scale!(face_storage, unit, u)
      b = CATime::UnitAlgebra.convert_scale!(other.parent, other.unit, u)
      b = b[0] if other.scalar?
      CATime::UnitAlgebra.checked_sub(a, b).timedelta(unit: u)
    else
      raise TypeError, "CATimedelta - #{CATime::UnitAlgebra.operand_name(given)} is not allowed"
    end
  end

  # @overload abs
  #   Returns the magnitude of each duration as a {CATimedelta} on the same
  #   unit.
  #   @return [CATimedelta]
  def abs
    face_storage.abs.timedelta(unit: unit)
  end

  # @overload -@
  #   Returns each duration with its sign reversed, on the same unit.
  #   @return [CATimedelta]
  def -@
    (-face_storage).timedelta(unit: unit)
  end

  # @overload *(other)
  #   Returns `self` scaled by an Integer.
  #   @param other [Integer]
  #   @return [CATimedelta]
  #   @raise [TypeError] when `other` is not an Integer.
  def *(other)
    case other
    when Integer then CATime::UnitAlgebra.checked_mul(face_storage, other).timedelta(unit: unit)
    else raise TypeError, "CATimedelta * #{CATime::UnitAlgebra.operand_name(other)} is not allowed (Integer only)"
    end
  end

  # @overload /(other)
  #   Returns element-wise division: by Integer yields a
  #   {CATimedelta} (truncated toward zero to the unit), by another
  #   {CATimedelta} their ratio as a float64 CArray (90 s / 60 s is 1.5),
  #   the two brought to a common unit first.
  #   @param other [Integer, CATimedelta]
  #     (or a MemoryView producer whose +to_ca+ gives one, such as an Arrow
  #     duration array)
  #   @return [CATimedelta, CArray]
  #   @raise [TypeError] on incompatible operands.
  def /(other)
    given, other = other, CATime::UnitAlgebra.operand(other)
    other = CATime::UnitAlgebra.scalar_operand(other, unit) || other
    case other
    when Integer
      CATime::UnitAlgebra.trunc_divide(face_storage, other).timedelta(unit: unit)
    when CATimedelta
      # A ratio of durations is a number, not a count of whole ticks: 90 s /
      # 60 s is 1.5.  Both are brought to one unit first, so the ratio does
      # not depend on the units they are held in.
      u = common_duration_unit(other.unit)
      CATime::UnitAlgebra.convert_scale!(face_storage, unit, u).to_type(:float64) /
        CATime::UnitAlgebra.convert_scale!(other.parent, other.unit, u)
    else raise TypeError, "CATimedelta / #{given.class} is not allowed"
    end
  end

  # A number on the left of a duration: only `n * duration` has an answer.
  class LeftFactor
    def initialize (factor)
      @factor = factor
    end

    def * (duration) = duration * @factor

    def method_missing (op, duration, *)
      raise TypeError, "#{@factor.class} #{op} #{duration.class} is not allowed"
    end

    def respond_to_missing? (*) = true
  end
  private_constant :LeftFactor

  # @overload coerce(number)
  #   Lets a duration stand on the right of a number, so `2 * td` is `td * 2`.
  #   @param number [Numeric]
  #   @return [Array]
  def coerce (number)
    number.is_a?(Numeric) ? [LeftFactor.new(number), self] : super
  end

  # @overload to_seconds
  #   Each duration in seconds, exactly, as {Element#to_seconds} answers.
  #   @return [CArray] an object array of Rational.
  #   @raise [ArgumentError] for a :Y / :M unit, which has no exact seconds.
  def to_seconds
    unless CATime::UnitAlgebra::FIXED.key?(unit.base)
      raise ArgumentError,
            "CATimedelta #{unit} has no exact seconds (a :#{unit.base} is " \
            "calendar-variable); use to_seconds_approx for an estimate"
    end
    ratio = unit.tick_ratio
    face_storage.convert(:object) { |v| Rational(v) * ratio }
  end

  # @overload to_seconds_approx
  #   Each duration in seconds by nominal lengths, as
  #   {Element#to_seconds_approx} answers.
  #   @return [CArray] float64.
  def to_seconds_approx
    face_storage.to_type(:float64) * (unit.count * (Element::UNIT_TO_SECONDS[unit.base] || 1))
  end

  # The word form of {#+}.
  # @return [CATimedelta, CATime]
  alias_method :add, :+
  # The word form of {#-}.
  # @return [CATimedelta]
  alias_method :sub, :-
  # The word form of {#*}.
  # @return [CATimedelta]
  alias_method :mul, :*
  # The word form of {#/}.
  # @return [CATimedelta, CArray]
  alias_method :div, :/
  # The word form of {#-@}.
  # @return [CATimedelta]
  alias_method :neg, :-@

  # Element-wise comparison (< <= > >= <=>) rides the core comparison Face
  # gate (ca_face_reconcile_comparison): the inherited CArray operators
  # descend to storage and reconcile a CATimedelta RHS in a different unit
  # via to_comparable, returning a boolean CArray.

  # @!group Reductions

  # @overload sum(*args, **opts)
  #   Returns the sum of durations as a {Element} for full reduction
  #   or as a {CATimedelta} view for per-axis reduction.  The sum is exact:
  #   the unit counts are added in int64, not in float64.
  #   @return [Element, CATimedelta]
  #   @raise [RangeError] if a sum does not fit int64 (for a per-axis
  #     reduction, if any of its cells does not).
  def sum(*args, **opts)
    with_surface_fill(opts) { |o|
      exact_sum_relift(face_storage.accumulate(*args, **o), face_storage.sum(*args, **o))
    }
  end

  # int64 addition is exact modulo 2**64, so the int64 sum is the true sum
  # whenever the true sum fits int64, whatever order the cells were added
  # in.  Whether it fits is read from the float64 sum, whose error is far
  # inside the factor of 2 between 2**62 and 2**63.
  def exact_sum_relift (exact, approx)
    past = case approx
           when Numeric then approx.abs > 2.0**62
           when CArray  then (approx.abs > 2.0**62).any
           else false
           end
    raise RangeError, "sum of durations does not fit int64 (in #{unit})" if past
    case exact
    when Integer then Element.new(exact, unit)
    when CArray  then exact.timedelta(unit: unit)
    else exact
    end
  end
  private :exact_sum_relift

  # @overload accumulate(*args, **opts)
  #   Returns the sum of durations in the storage's integer type (int64),
  #   added without a range check: a sum past int64 wraps.  {#sum} gives
  #   the same answer when it fits and raises RangeError when it does not.
  #   @return [Element, CATimedelta]
  def accumulate(*args, **opts)
    with_surface_fill(opts) { |o| round_and_relift(face_storage.accumulate(*args, **o)) }
  end

  # @overload cumsum(axis: nil)
  #   Returns the running sum of durations as a {CATimedelta} on `self`'s
  #   unit.  A masked cell holds the running sum, as {CArray#cumsum} does.
  #   The running sum is exact: the unit counts are added in int64, as
  #   {#sum} adds them.
  #   @return [CATimedelta]
  #   @raise [RangeError] if any cell of the running sum does not fit int64.
  def cumsum(*args, **opts)
    exact_sum_relift(face_storage.send(:cumsum_in_own_type, *args, **opts),
                     face_storage.cumsum(*args, **opts))
  end

  # @overload prod(*)
  #   Not supported: a product of durations has the units of a power of
  #   time, which no type represents.
  #   @raise [CArray::DataTypeError] always.
  def prod(*); raise CArray::DataTypeError, "CATimedelta#prod is ill-defined (powers of time units)"; end

  # @overload cumprod(*)
  #   Not supported, for the same reason as {#prod}.
  #   @raise [CArray::DataTypeError] always.
  def cumprod(*); raise CArray::DataTypeError, "CATimedelta#cumprod is ill-defined (powers of time units)"; end

  # @overload mean(axis: nil, **opts)
  #   Returns the mean duration rounded to the nearest unit count.
  #   @return [Element, CATimedelta]
  def mean(*args, **opts)
    with_surface_fill(opts) { |o| round_and_relift(face_storage.mean(*args, **o)) }
  end

  # median / percentile / quantile / stddev / stddevp report on this array's
  # own unit, rounded to the nearest tick -- the same rule {CATime} follows.
  # A caller who needs a finer answer declares the grid first
  # (`td.to_unit(:ms).stddev`).

  # @overload median(axis: nil, **opts)
  #   Returns the median duration on `self`'s unit.
  #   @return [Element, CATimedelta]
  def median(*args, **opts)
    with_surface_fill(opts) { |o| round_and_relift(face_storage.median(*args, **o)) }
  end

  # @overload percentile(*p, axis: nil, **opts)
  #   Returns the percentile durations on `self`'s unit, in the shapes the
  #   plain {CArray#percentile} uses (one `p` reduces to a single value,
  #   an Array of `p` gives an Array, and several `p` one {CATimedelta}
  #   with the `p` axes in front).
  #   @return [Element, CATimedelta, Array<Element>, Array<CATimedelta>]
  def percentile(*args, **opts)
    with_surface_fill(opts) { |o| round_and_relift(face_storage.percentile(*args, **o)) }
  end

  # @overload quantile(axis: nil, **opts)
  #   Returns the five quartile durations `[p0, p25, p50, p75, p100]` on
  #   `self`'s unit.
  #   @return [Array<Element>, Array<CATimedelta>]
  def quantile(*args, **opts)
    with_surface_fill(opts) { |o| round_and_relift(face_storage.quantile(*args, **o)) }
  end

  # @overload stddev(axis: nil, **opts)
  #   Returns the spread of the durations on `self`'s unit.  A spread is not
  #   a lattice point, so on a coarse unit use `td.to_unit(:h).stddev` when
  #   the precision matters.
  #   @return [Element, CATimedelta]
  def stddev(*args, **opts)
    with_surface_fill(opts) { |o| round_and_relift(face_storage.stddev(*args, **o)) }
  end

  # @overload stddevp(axis: nil, **opts)
  #   Returns the population spread on `self`'s unit, in the same shapes as
  #   {#stddev}.
  #   @return [Element, CATimedelta]
  def stddevp(*args, **opts)
    with_surface_fill(opts) { |o| round_and_relift(face_storage.stddevp(*args, **o)) }
  end

  def round_and_relift(r)
    case r
    when Numeric then Element.new(r.round, unit)
    when CArray  then r.round.mask_invalid.int64.timedelta(unit: unit)
    when Array   then r.map {|x| round_and_relift(x)}
    else r
    end
  end
  private :round_and_relift

  # @overload variance(*)
  #   Not supported: the variance of durations has squared-time units, which
  #   no type represents -- the same reason {CATime#variance} refuses.  Use
  #   {#stddev} for the spread as a duration.
  #   @raise [CArray::DataTypeError] always.
  def variance(*)
    raise CArray::DataTypeError, "CATimedelta#variance is ill-defined (squared-time units); use stddev"
  end

  # @overload variancep(*)
  #   Not supported, for the same reason as {#variance}.  Use {#stddevp}.
  #   @raise [CArray::DataTypeError] always.
  def variancep(*)
    raise CArray::DataTypeError, "CATimedelta#variancep is ill-defined (squared-time units); use stddevp"
  end

  # min / max / minmax ride the core reduce Face gate (ORDERABLE storage
  # descent + output re-lift); the inherited methods return the Element /
  # CATimedelta shapes directly.
  # @!endgroup

  # sort / partition ride the core sort Face gate (ORDERABLE storage
  # descent + output re-lift); the inherited CArray#sort / #partition
  # return a sorted CATimedelta with the same unit.

  # @overload to_comparable(operand)
  #   Brings `operand` into `self`'s unit space for a direct storage
  #   comparison (see {CATime#to_comparable} for the reference-side
  #   contract).  `self` is the reference Face and class-dispatches the
  #   operand.  Coverage is deliberately narrower than CATime: only
  #   another {CATimedelta} (unit-rescaled to self) and a {Element} (lifted
  #   to a length-1 CATimedelta) are accepted.  `Time` / `DateTime` are
  #   absolute instants, not durations, so they raise -- a Face owns its own
  #   coverage.  Auto-casts to self's unit when lossless (coarser->finer
  #   always; finer->coarser only when every value is exact), otherwise
  #   raises.
  #   @param operand [CATimedelta, CATimedelta::Element]
  #   @return [CATimedelta] in self's unit.
  #   @raise [TypeError, ArgumentError] on an unreconcilable operand / unit.
  # Returns `[self, other]` in one unit, the finer grid of the two, which
  # holds every value of both exactly.  A lookup between two duration
  # arrays of different units meets there, so it does not depend on which
  # array is the receiver.  A calendar and a fixed-length duration have no
  # common unit and raise.
  # @api private
  private def in_common_unit_with (other)
    return [self, other] if other.unit == unit
    unless CATime::UnitAlgebra.same_group?(unit, other.unit)
      raise ArgumentError,
            "cannot compare a #{unit} duration with a #{other.unit} duration: " \
            "a calendar length (months, years) has no fixed length in days"
    end
    u = CATime::UnitAlgebra.finer(unit, other.unit)
    [to_unit(u), other.to_unit(u)]
  end

  private def common_unit (a, b)
    CATime::UnitAlgebra.finer(a, b)
  end

  # One duration as a length-1 duration array in its own unit, or nil.
  private def lift_value (operand)
    case operand
    when CATimedelta::Element
      CATimedelta.wrap(CA_INT64([operand.value]), unit: operand.unit)
    when String
      res = CATime::Resolution.parse(operand)
      CATimedelta.wrap(CA_INT64([res.count]), unit: res.base)
    end
  end

  # A value no time difference cell can be: eq, ne, count and search find
  # no cell for it.  A duration, a String (read as one) and an Integer (the
  # raw ticks) are asked.
  private def foreign_value? (value)
    case value
    when CATimedelta::Element, String, Integer, Array, CArray
      false
    else
      true
    end
  end

  private def to_comparable (operand)
    case operand
    when CATimedelta
      return operand if operand.unit == unit
      CATime::UnitAlgebra.convert_scale!(operand.parent, operand.unit, unit)
                           .timedelta(unit: unit)
    when CATimedelta::Element
      lifted = CATimedelta.wrap(CA_INT64([operand.value]), unit: operand.unit)
      to_comparable(lifted)
    when String
      to_comparable(lift_value(operand))
    when Array, CArray
      # Durations written one by one, or an array that is not a duration
      # array (an object column of elements), read value by value.
      reconcile_values(operand)
    else
      raise TypeError,
            "CATimedelta cannot reconcile #{operand.class} " \
            "(compare #ticks for the raw int64 storage)"
    end
  end

  # @overload element_to_storage(surface)
  #   Write-direction counterpart of storage_to_element: brings a surface
  #   value object into this Face's int64 storage (count in self's unit) so a
  #   scalar store round-trips with a fetch.  A {Element} is reconciled to
  #   self's unit via {#to_comparable} (lossless discipline; a `Time` /
  #   `DateTime` is an absolute instant, not a duration, so it raises there).
  #   A String that names a duration (`"3 days"`) is read as one.  An
  #   Integer is not a duration and raises; the raw tick is written through
  #   {#ticks}.
  #   @param surface [Element, String]
  #   @return [Integer, Object] the storage-domain value, or `surface`
  #     unchanged for a pass-through type.
  #   @raise [TypeError, ArgumentError] on an unreconcilable surface / unit.
  private def element_to_storage (surface)
    case surface
    when Integer
      raise TypeError, "#{CATime::UnitAlgebra.method_called_by_user}: an Integer is not a time difference; write a duration (a String such as \"3 days\" or a CATimedelta::Element), or the raw tick through #ticks"
    when nil
      raise TypeError, "#{CATime::UnitAlgebra.method_called_by_user}: nil is not a value of a time difference cell; assign UNDEF to mask the cell"
    when String
      begin
        to_comparable(surface).parent[0]
      rescue ArgumentError => e
        raise unless e.message.start_with?("invalid unit spec")
        raise ArgumentError, "#{CATime::UnitAlgebra.method_called_by_user}: #{surface.inspect} cannot be read as a time difference"
      end
    else
      to_comparable(surface).parent[0]
    end
  end

  # Search / linear_section need no per-method override: the C kernel gate
  # descends an ORDERABLE Face reference and reconciles a Face query via
  # to_comparable.  See {CATime}.

  # @overload linear_fetch(addr, axis: nil)
  #   Returns the duration at the fractional position `addr` on this array's
  #   grid, interpolating between the two bracketing durations.  Keeps
  #   `self`'s unit and rounds to it (widen the grid with {#to_unit} first
  #   when the interpolation needs finer resolution), which matches {#mean} /
  #   {#sum} -- a duration reduction stays on the grid too.  An out-of-range
  #   `addr` yields UNDEF; see {CATime#linear_fetch} for the full contract.
  #   @param addr [Float, CArray] fractional position(s) into `self`.
  #   @param axis [Integer, nil]
  #   @return [Element, CATimedelta] an {Element} for a scalar `addr`, `nil`
  #     when that single answer is undetermined.
  def linear_fetch (addr, **opts)
    r = face_storage.float64.linear_fetch(addr, **opts)
    case r
    when CArray  then r.mask_invalid.round.int64.timedelta(unit: unit)
    when Numeric then r.to_f.nan? ? nil : Element.new(r.round, unit)
    else r
    end
  end

  private

  # The finer of `self`'s unit and `ou` for a duration + duration / ratio.  A
  # cross-group pair (a month vs a second) has no common duration grid, so it
  # raises rather than mixing calendar and fixed durations.
  def common_duration_unit(ou)
    unless CATime::UnitAlgebra.same_group?(unit, ou)
      raise ArgumentError,
            "cannot combine a #{unit} duration with a #{ou} duration " \
            "across the calendar/fixed boundary"
    end
    CATime::UnitAlgebra.finer(unit, ou)
  end

  # inspect's name for the array: the class and the tick, which the storage
  # type name (fixlen[8]) does not tell.
  private def inspect_label
    "#{self.class}[#{unit}]"
  end

  # inspect's cell: the duration in the base unit of the tick.
  private def inspect_cell_formatter
    lambda { |e| "#{e.value * e.unit.count}#{e.unit.base}" }
  end
end

# Reads a time literal (Time / Date / DateTime / String / element) into
# the pieces the CATime constructors need.  All parsing is UTC (an explicit
# offset is honoured; otherwise UTC) and DateTime-independent (Date._parse +
# a civil-date kernel).  Internal to the time surface: nothing here is part
# of the public API.
# @api private
module CATime::Literal
  module_function

  # Date fields of a String literal, UTC.  Ruby's Date._parse does not read
  # the calendar-grid forms CATime#to_s prints -- "2019-09" comes back as a
  # month of 20 with a zone, and a bare "2019" as a month and a day -- nor an
  # hour alone after the date ("2024-01-01T05", ISO 8601 reduced to the
  # hour), so those are read here and everything else is left to Date._parse.
  # Date._parse passes over what it cannot read, so text with a time after
  # the date that comes back without an hour is refused rather than read as
  # midnight.
  #
  # What Date._parse returns is then checked, because an out-of-range field
  # used to flow into the civil kernel and normalise into a different date:
  # "201909" is a valid YYMMDD to Ruby (2020-19-09, which landed on 2021-07),
  # and "2019-02-31" landed on 2019-03-03.  A missing finer field is not an
  # error -- a year or a year-month names the head of that period.
  # %s and %Q give the seconds since the epoch, not the date's fields;
  # they are spelled out as the UTC date and time they name.
  def epoch_fields(h)
    return h unless h && h[:seconds] && !h[:year]
    t = Time.at(h[:seconds]).utc
    frac = h[:seconds] - h[:seconds].floor
    { year: t.year, mon: t.month, mday: t.day, hour: t.hour, min: t.min,
      sec: t.sec, sec_fraction: frac.zero? ? nil : Rational(frac), leftover: h[:leftover] }.compact
  end

  # Date._parse drops the sign of a year on its own or before a month, a day
  # of the year or a week, and reads a year below 100 as this century's, so
  # those are read here.
  def year_first_fields(spec)
    case spec
    when /\A([-+]\d{4,})\z/                then { year: $1.to_i }
    when /\A([-+]\d{4,})-(\d{1,2})\z/       then { year: $1.to_i, mon: $2.to_i }
    when /\A([-+]?\d{4,})-(\d{3})\z/        then { year: $1.to_i, yday: $2.to_i }
    when /\A([-+]?\d{4,})-W(\d{2})-(\d)\z/  then { cwyear: $1.to_i, cweek: $2.to_i, cwday: $3.to_i }
    end
  end

  def parse_date_fields(spec, format)
    h =
      if format                             then epoch_fields(Date._strptime(spec, format))
      elsif spec =~ /\A(\d{4})-(\d{1,2})\z/ then { year: $1.to_i, mon: $2.to_i }
      elsif spec =~ /\A(\d{4})\z/           then { year: $1.to_i }
      elsif (year_first = year_first_fields(spec)) then year_first
      elsif (hour = hour_only_fields(spec)) then hour
      else                                       Date._parse(spec)
      end
    h = resolve_day_of_year(h, spec) if h
    unless h && h[:year]
      raise ArgumentError, "cannot parse time #{spec.inspect}"
    end
    if !format && !h[:hour] &&
       (spec =~ /\d\s*T\s*\d/ || spec =~ /\A\s*[+-]?\d{4,}[-\/]\d{1,2}[-\/]\d{1,2}\s+\d/)
      raise ArgumentError, "cannot parse time #{spec.inspect}: the time after the date is not read"
    end
    # Text left over after the format is not part of a time in that format.
    if h[:leftover] && !h[:leftover].strip.empty?
      raise ArgumentError,
            "cannot parse time #{spec.inspect}: #{h[:leftover].inspect} is " \
            "left over after #{format.inspect}"
    end
    y, m, d = h[:year], h[:mon] || 1, h[:mday] || 1
    unless (1..12).cover?(m) && Date.valid_date?(y, m, d, Date::GREGORIAN)
      raise ArgumentError,
            "cannot parse time #{spec.inspect}: it reads as year #{y}, " \
            "month #{m}, day #{d}, which is not a date"
    end
    # Hour 24 is the end of the day, 24:00:00, and nothing past it.
    if h[:hour] == 24 && [h[:min], h[:sec], h[:sec_fraction]].any? { |v| v && v != 0 }
      raise ArgumentError,
            "cannot parse time #{spec.inspect}: hour 24 is only 24:00:00"
    end
    # A clock field out of range is refused rather than carried into the
    # next one ("10:75" is not 11:15).  Second 60 is the leap second.
    { hour: 24, min: 59, sec: 60 }.each do |key, top|
      v = h[key]
      next if v.nil? || (0..top).cover?(v)
      raise ArgumentError,
            "cannot parse time #{spec.inspect}: #{key} #{v} is out of range"
    end
    h
  end
  private_class_method :parse_date_fields

  # The month and day of a date written by its day of the year ("2024-015",
  # %j), its ISO week ("2024-W03-1", %G-W%V-%u) or its week of the year
  # (%U / %W with a weekday).  Date._parse and Date._strptime return those
  # fields as they are written; left alone, the date would fall back to
  # January 1.
  def resolve_day_of_year(h, spec)
    return h if h[:mon] || h[:mday]
    date =
      if h[:yday] && h[:year]
        unless Date.valid_ordinal?(h[:year], h[:yday], Date::GREGORIAN)
          raise ArgumentError,
                "cannot parse time #{spec.inspect}: year #{h[:year]} has no day #{h[:yday]}"
        end
        Date.ordinal(h[:year], h[:yday], Date::GREGORIAN)
      elsif h[:cwyear] && h[:cweek]
        wd = h[:cwday] || 1
        unless Date.valid_commercial?(h[:cwyear], h[:cweek], wd, Date::GREGORIAN)
          raise ArgumentError,
                "cannot parse time #{spec.inspect}: ISO year #{h[:cwyear]} " \
                "has no week #{h[:cweek]}, day #{wd}"
        end
        Date.commercial(h[:cwyear], h[:cweek], wd, Date::GREGORIAN)
      elsif h[:year] && (h[:wnum0] || h[:wnum1])
        jan1 = Date.new(h[:year], 1, 1, Date::GREGORIAN)
        wday = h[:wday] || (h[:cwday] && h[:cwday] % 7)
        # Week 1 begins on the first Sunday (%U) or Monday (%W) of the year;
        # the days before it are week 0.
        if h[:wnum0]
          first = jan1 + (7 - jan1.wday) % 7
          d = first + (h[:wnum0] - 1) * 7 + (wday || 0)
        else
          first = jan1 + (8 - jan1.wday) % 7
          d = first + (h[:wnum1] - 1) * 7 + ((wday || 1) + 6) % 7
        end
        unless d.year == h[:year]
          raise ArgumentError,
                "cannot parse time #{spec.inspect}: the week and weekday fall outside #{h[:year]}"
        end
        d
      end
    return h unless date
    h.merge(year: date.year, mon: date.month, mday: date.day)
  end
  private_class_method :resolve_day_of_year

  # "YYYY-MM-DDThh" with an optional zone ("Z", "+hh", "+hhmm", "+hh:mm").
  def hour_only_fields(spec)
    m = /\A(\d{4})-(\d{2})-(\d{2})T(\d{2})(?:(Z)|([+-])(\d{2})(?::?(\d{2}))?)?\z/.match(spec)
    return nil unless m
    h = { year: m[1].to_i, mon: m[2].to_i, mday: m[3].to_i, hour: m[4].to_i }
    raise ArgumentError, "cannot parse time #{spec.inspect}: hour #{h[:hour]}" if h[:hour] > 23
    if m[6]
      oh, om = m[7].to_i, m[8].to_i
      raise ArgumentError, "cannot parse time #{spec.inspect}: offset" if oh > 23 || om > 59
      h[:offset] = (oh * 3600 + om * 60) * (m[6] == "-" ? -1 : 1)
    elsif m[5]
      h[:offset] = 0
    end
    h
  end
  private_class_method :hour_only_fields

  # An instant written outside CArray (Time / Date / DateTime / String) as a
  # length-1 CATime in the coarsest of :s / :ms / :us / :ns that holds it
  # exactly, so a comparison sees the instant it names and not that instant
  # floored onto some other grid.  Finer than a nanosecond raises.
  def exact_instant(spec)
    sec = epoch_seconds(spec)
    [:s, :ms, :us, :ns].each_with_index do |u, k|
      ticks = sec * (10 ** (3 * k))
      if ticks.denominator == 1
        return CATime.wrap(CA_INT64([ticks.to_i]), unit: u)
      end
    end
    raise ArgumentError, "#{spec.inspect} is finer than a nanosecond"
  end

  # Exact Rational seconds since the Unix epoch for a start literal (Time /
  # Date / DateTime / String / element).  UTC default.  An Integer is not
  # an instant and raises, except with a format, which reads its digits.
  def epoch_seconds(spec, format = nil)
    case spec
    when Time     then spec.to_r
    when Integer
      # With a format an Integer is its digits, as CArray.time reads it.
      return epoch_seconds(spec.to_s, format) if format
      raise TypeError, "#{CATime::UnitAlgebra.method_called_by_user}: an Integer is not a time; write an instant (a Time, Date, String or CATime::Element)"
    when CATime::Element
      # A time element is already an instant, so it needs no parsing: a
      # fixed unit counts seconds directly, and a calendar one names the
      # first midnight of its granule (the same instant convert_instant!
      # gives it).  This is what lets floor / ceil / to_unit output feed
      # straight back into time_range / time_series / .time.
      if CATime::UnitAlgebra::FIXED.key?(spec.unit.base)
        Rational(spec.value) * spec.unit.tick_ratio
      else
        Rational(CATime::UnitAlgebra.calendar_days_since_epoch(CA_INT64([spec.value]),
                                             spec.unit)[0] * 86400)
      end
    when String
      h = parse_date_fields(spec, format)
      days = CATime::Civil.days_from_civil_1(h[:year], h[:mon] || 1, h[:mday] || 1)
      sec  = Rational(days * 86400 + (h[:hour] || 0) * 3600 +
                      (h[:min] || 0) * 60 + (h[:sec] || 0))
      sec += h[:sec_fraction] if h[:sec_fraction]
      sec -= h[:offset]       if h[:offset]      # east-of-UTC offset -> UTC
      sec
    else
      if defined?(DateTime) && spec.is_a?(DateTime)
        spec.to_time.to_r
      elsif defined?(Date) && spec.is_a?(Date)
        Rational(CATime::Civil.days_from_civil_1(spec.year, spec.month, spec.day) * 86400)
      else
        raise ArgumentError, "cannot parse time #{spec.class}"
      end
    end
  end

  # [year, month] (UTC) of a start literal, for a calendar-resolution grid.
  def year_month(spec, format = nil)
    case spec
    when Time    then t = spec.utc; [t.year, t.month]
    when Integer
      return year_month(spec.to_s, format) if format
      raise TypeError, "#{CATime::UnitAlgebra.method_called_by_user}: an Integer is not a time; write an instant (a Time, Date, String or CATime::Element)"
    when CATime::Element
      # A calendar element is a month ordinal already, so read it as one
      # rather than going out through Time (which a :Y / :M element would
      # have to re-derive).  Integer / and % floor, so a pre-epoch value
      # lands in the right month.
      case spec.unit.base
      when :M then mo = spec.value * spec.unit.count + 1970 * 12
                   [mo / 12, mo % 12 + 1]
      when :Y then [spec.value * spec.unit.count + 1970, 1]
      else         t = spec.to_time.utc; [t.year, t.month]
      end
    when String
      h = parse_date_fields(spec, format)
      [h[:year], h[:mon] || 1]
    else
      if defined?(DateTime) && spec.is_a?(DateTime)
        t = spec.to_time.utc; [t.year, t.month]
      else
        raise ArgumentError, "cannot parse time #{spec.class}"
      end
    end
  end

  # Tick index of `spec`'s instant on the `res` grid (floor toward the past).
  def tick_index(spec, res, format = nil)
    if CATime::UnitAlgebra::FIXED.key?(res.base)
      (epoch_seconds(spec, format) / res.tick_ratio).floor
    else
      y, m    = year_month(spec, format)
      months  = (y - 1970) * 12 + (m - 1)
      (Rational(months) / res.tick_ratio).floor
    end
  end

  # A format :infer can choose: a strptime format, read strictly (see
  # __strptime_fields__), and what the text carries (:date, :clock, or
  # :fraction of a second).
  TimeFormat = Struct.new(:format, :kind)

  INFER_DATES = %w[%d/%m/%Y %m/%d/%Y %d-%m-%Y %m-%d-%Y %d.%m.%Y %d/%m/%y %m/%d/%y] +
                ["%d %b %Y", "%d-%b-%Y", "%d-%b-%y", "%b %d, %Y", "%b %d %Y", "%Y%m%d"]
  Ractor.make_shareable(INFER_DATES)

  # A space in a format matches any run of spaces, none included.
  INFER_CLOCKS = [
    ["%H:%M", :clock], ["%H:%M:%S", :clock], ["%H:%M:%S.%N", :fraction],
    ["%I:%M %p", :clock], ["%I:%M:%S %p", :clock],
  ].freeze
  Ractor.make_shareable(INFER_CLOCKS)

  # A time after a date: none, or a clock with or without a zone. %z takes
  # an offset, Z, UTC or GMT, not a zone named for a place (some of those
  # names mean different offsets in different places).
  INFER_TIMES = ([["", :date]] +
    INFER_CLOCKS.flat_map { |clock, kind| [[" #{clock}", kind], [" #{clock} %z", kind]] }
  ).freeze
  Ractor.make_shareable(INFER_TIMES)

  # A date written in Japanese, year first ("2024<year>1<month>2<day>"),
  # takes a time in the same markers ("3<hour>4<minute>", "...5<second>")
  # or with colons.
  JA_YEAR, JA_MONTH, JA_DAY = "年", "月", "日"
  JA_HOUR, JA_MINUTE, JA_SECOND = "時", "分", "秒"
  [JA_YEAR, JA_MONTH, JA_DAY, JA_HOUR, JA_MINUTE, JA_SECOND].each { |s| Ractor.make_shareable(s) }
  INFER_JA_TIMES = ([["", :date]] +
    ([["%H#{JA_HOUR}%M#{JA_MINUTE}", :clock],
      ["%H#{JA_HOUR}%M#{JA_MINUTE}%S#{JA_SECOND}", :clock]] + INFER_CLOCKS)
      .map { |clock, kind| [" #{clock}", kind] }).freeze
  Ractor.make_shareable(INFER_JA_TIMES)

  INFER_FORMATS = (
    INFER_DATES.product(INFER_TIMES).map { |date, (time, kind)|
      TimeFormat.new(date + time, kind)
    } +
    INFER_JA_TIMES.map { |time, kind|
      TimeFormat.new("%Y#{JA_YEAR}%m#{JA_MONTH}%d#{JA_DAY}#{time}", kind)
    }
  ).freeze
  Ractor.make_shareable(INFER_FORMATS)
  INFER_FORMAT_STRINGS = INFER_FORMATS.map(&:format).freeze
  Ractor.make_shareable(INFER_FORMAT_STRINGS)

  # The one format of INFER_FORMATS that the text of object array `x` is
  # written in, `first` being its first present cell, as
  # [format, fields, address]: the fields __strptime_fields__ read in it,
  # and the address of the first cell not in it, or nil.
  #
  # The first cell gives the candidates and each later cell drops those it
  # does not fit, until one is left. Each candidate is read over the whole
  # array once, and the candidate a later cell leaves last is the one left:
  # no candidate for the first cell or none left (the last ones dropped by
  # one cell) raises CAFrame::UnreadableColumn, and more than one left at the
  # end raises CAFrame::AmbiguousTimeFormat (CAFrame is its only caller). A cell
  # after the choice that is not in the format is returned for the caller
  # to report.
  def infer_time_format(x, first)
    candidates = CArray.__strptime_fits__(first, INFER_FORMAT_STRINGS)
    if candidates.empty?
      raise CAFrame::UnreadableColumn,
            "cannot infer a time format from #{first.inspect}; " \
            "pass a strptime format, or :mixed to guess at each cell"
    end
    runs = candidates.map do |i|
      fields = x.__strptime_fields__(INFER_FORMATS[i].format, true)
      [INFER_FORMATS[i], fields, fields[7].first || Float::INFINITY]
    end
    last = runs.map(&:last).max
    left = runs.select { |run| run[2] == last }
    if left.size > 1
      if last == Float::INFINITY
        formats = left.map { |run| run[0].format }
        raise CAFrame::AmbiguousTimeFormat.new(
                "#{first.inspect} could be read as " \
                "#{formats.map(&:inspect).join(' or ')}, " \
                "and no cell tells which; pass the format",
                formats: formats)
      end
      raise CAFrame::UnreadableColumn,
            "#{x.flatten[last].inspect} is not in the format of #{first.inspect}; " \
            "pass a strptime format, or :mixed to guess at each cell"
    end
    f, fields, bad = left.first
    [f, fields, bad == Float::INFINITY ? nil : bad]
  end

  # [kind, per] for __time_ticks_from_fields__: ticks of `per` nanoseconds
  # (:fixed) or months (:calendar), or nil when `res` is finer than a
  # nanosecond.
  def tick_kind(res)
    if CATime::UnitAlgebra::FIXED.key?(res.base)
      per = res.tick_ratio * 1_000_000_000
      kind = :fixed
    else
      per = res.tick_ratio
      kind = :calendar
    end
    (per.denominator == 1 && per >= 1) ? [kind, per.to_i] : nil
  end

  # The ticks of every cell of `x` on the `res` grid, as an int64 array of
  # x's shape (missing and, under on_error: :mask, unparseable cells
  # masked), or nil when `res` is finer than a nanosecond. A strptime
  # format that __strptime_fields__ reads is read for the whole array in C;
  # otherwise each String is parsed into fields here. Either way the fields
  # become ticks for the whole array at once, and a cell that is not a
  # String goes through tick_index.
  def ticks_from_cells(x, res, format, on_error)
    kind, per = tick_kind(res)
    return nil unless kind
    if format.is_a?(String)
      text = (x.data_type == CA_OBJECT && !x.face?) ? x : x.to_type(:object)
      fields = text.__strptime_fields__(format, false)
      return ticks_from_fields(fields, x, res, format, on_error) if fields
    end
    cells = x.flatten.to_a
    n = cells.size
    year = Array.new(n, 1970)
    mon = Array.new(n, 1)
    day = Array.new(n, 1)
    sod = Array.new(n, 0)
    frac = Array.new(n, 0)
    off = Array.new(n, 0)
    present = Array.new(n, 0)
    direct = {}
    cells.each_with_index do |s, i|
      next if s.nil? || UNDEF.equal?(s)
      # An Integer is not a parse failure, so on_error: :mask does not mask it.
      raise TypeError, "time: an Integer is not a time; build times from ticks with CArray#time (CA_INT64([...]).time(unit: :s)), or give a format: that reads its digits" if s.is_a?(Integer) && format.nil?
      begin
        if s.is_a?(String)
          h = parse_date_fields(s, format)
          year[i] = h[:year]
          mon[i] = h[:mon] || 1
          day[i] = h[:mday] || 1
          sod[i] = (h[:hour] || 0) * 3600 + (h[:min] || 0) * 60 + (h[:sec] || 0)
          frac[i] = (h[:sec_fraction] * 1_000_000_000).floor if h[:sec_fraction]
          off[i] = h[:offset] if h[:offset]
          present[i] = 1
        else
          direct[i] = tick_index(s, res, format)
        end
      rescue ArgumentError, TypeError
        raise if on_error == :raise
      end
    end
    raw = CArray.__time_ticks_from_fields__(
      CA_INT64(year), CA_INT64(mon), CA_INT64(day), CA_INT64(sod),
      CA_INT64(frac), CA_INT64(off), CA_UINT8(present), kind, per)
    check_ticks_fit(raw, present, present.count(1), res) { cells }
    direct.each { |i, t| raw[i] = t }
    raw.reshape(*x.shape)
  end

  # Ticks from what __strptime_fields__ read; the cells it deferred are
  # read one by one through tick_index.
  def ticks_from_fields(fields, x, res, format, on_error)
    kind, per = tick_kind(res)
    year, mon, day, sod, frac, off, present, unreadable, deferred, = fields
    cells = nil
    if on_error == :raise && !unreadable.empty?
      cells = x.flatten.to_a
      raise ArgumentError, "cannot parse time #{cells[unreadable.first].inspect}"
    end
    raw = CArray.__time_ticks_from_fields__(year, mon, day, sod, frac, off,
                                            present, kind, per)
    check_ticks_fit(raw, present, present.sum, res) { cells ||= x.flatten.to_a }
    unless deferred.empty?
      cells ||= x.flatten.to_a
      deferred.each do |i|
        raw[i] = tick_index(cells[i], res, format)
      rescue ArgumentError, TypeError
        raise if on_error == :raise
      end
    end
    raw.reshape(*x.shape)
  end

  # A tick that does not fit int64 is out of range, not unparseable.
  def check_ticks_fit(raw, present, present_count, res)
    return if raw.count_not_masked >= present_count
    cells = yield
    i = (0...raw.elements).find { |k| present[k] == 1 && UNDEF.equal?(raw[k]) }
    raise RangeError, "time #{cells[i].inspect} does not fit int64 ticks of #{res}"
  end

  # The unit CArray.time reads +x+ in when none is given: the finest any of
  # its values shows (see the unit: of CArray.time), :s when none shows one.
  def unit_shown(x, format)
    cells = x.is_a?(CArray) ? x.flatten.to_a : [x]
    text = cells.select { |v| v.is_a?(String) }
    units = []
    unless text.empty?
      if format
        units << format_unit(format)
      else
        unreadable = []
        _, read = CA_OBJECT(text).__parse_time_text__(nil, unreadable, true)
        units << read if read
        unreadable.each do |i|
          u = text_unit(text[i])
          units << u if u
        end
      end
    end
    cells.each do |v|
      case v
      when CATime::Element then units << v.unit
      when Time then units << CATime::Literal.exact_instant(v).unit
      when Date
        units << (defined?(DateTime) && v.is_a?(DateTime) ? CATime::Literal.exact_instant(v.to_time).unit : :D)
      end
    end
    # A month beside a day is read on the fixed grid both instants reach,
    # as two elements are compared (diff_unit); finer covers one group only.
    units.map { |u| CATime::Resolution.parse(u) }
         .reduce { |a, b| CATime::UnitAlgebra.diff_unit(a, b) } || CATime::Resolution.parse(:s)
  end

  # The unit a String read with Date._parse shows, or nil when it does not
  # read (the reading raises or masks it later).
  def text_unit(str)
    h = Date._parse(str)
    return nil unless h && h[:year]
    return fraction_unit(h[:sec_fraction].denominator) if h[:sec_fraction]
    (h[:hour] || h[:min] || h[:sec]) ? :s : :D
  end

  # The finest field a strptime format writes.
  def format_unit(format)
    if (m = format.match(/%(\d*)([LNQ])/))
      return :ms if m[2] == "L" || m[2] == "Q"
      digits = m[1].empty? ? 9 : m[1].to_i
      return fraction_unit(10 ** digits)
    end
    format.match?(/%[-_0^#]*[sSTHIklMRrXcp]/) ? :s : :D
  end

  def fraction_unit(denominator)
    digits = Math.log10(denominator).ceil
    digits <= 3 ? :ms : digits <= 6 ? :us : :ns
  end

  # +x+ with each Integer replaced by its decimal digits as a String, for a
  # format to read; a masked cell stays masked.
  def integers_as_text(x)
    case x
    when Integer then x.to_s
    when CArray
      return x if x.face? || !(x.integer? || x.data_type == CA_OBJECT)
      text = CArray.object(*x.shape)
      cells = x.flatten.to_a
      cells.each_with_index { |v, i| text[i] = v.is_a?(Integer) ? v.to_s : v }
      text = text.reshape(*x.shape) if x.ndim > 1
      text
    else x
    end
  end

  # Single-literal build for {.time}: a 1-element CATime, honouring
  # the on_error policy (raise, or a masked cell).
  def to_time_array(literal, res, format, on_error)
    raw = CArray.int64(1)
    begin
      raw[0] = tick_index(literal, res, format)
    rescue ArgumentError, TypeError
      raise if on_error == :raise
      raw[0] = UNDEF
    end
    raw.time(unit: res)
  end
end

class CArray
  # Time is stored as an int64 tick index on a grid whose resolution is
  # `unit` (= a {CATime::Resolution}, tick = count * base).  The value
  # is the k-th tick since the Unix epoch (1970-01-01 UTC): e.g. unit
  # `"10 minutes"` value 3 = 1970-01-01T00:30:00Z.  Literals are read by
  # {CATime::Literal} (UTC).

  # @overload time_range(start, last, unit:, step: nil, format: nil)
  #   Returns a {CATime} from `start` to `last` inclusive on the `unit`
  #   grid, spaced `step` apart.  `unit` is the resolution the result is
  #   stored on and `step` is the spacing, so an hourly grid sampled once a
  #   day is `unit: :h, step: "1 day"`.  With no `step` the spacing is one
  #   `unit` tick (consecutive ticks).  Off-grid endpoints floor to their
  #   bucket head (toward the past); the phase is anchored at `start`, and
  #   `last` is a bound rather than a member -- the series stops at the last
  #   step at or before it.
  #   @param start [Time, String, DateTime, CATime::Element] first
  #     instant.  An Integer raises `TypeError` (it is not an instant)
  #     unless `format:` is given, which reads its digits.
  #   @param last [Time, String, DateTime, CATime::Element] last
  #     instant (inclusive).
  #   @param unit [Resolution, Symbol, String] grid resolution (tick).
  #   @param step [Resolution, Symbol, String, nil] spacing between elements
  #     (default: one `unit` tick).  Must be a whole multiple of `unit`.
  #   @param format [String, nil] optional strptime format for String inputs.
  #   @return [CATime]
  #   @raise [ArgumentError] when `step` is not a whole multiple of `unit`
  #     (including a calendar `step` on a fixed-length `unit`, e.g. a month
  #     step on an hour grid -- a month is not a fixed number of hours).
  def self.time_range(start, last, unit:, step: nil, format: nil)
    res    = CATime::Resolution.parse(unit)
    stride = step.nil? ? 1 :
               CATime::UnitAlgebra.multiple_factor(CATime::Resolution.parse(step), res)
    s = CATime::Literal.tick_index(start, res, format)
    e = CATime::Literal.tick_index(last,  res, format)
    n = e < s ? 0 : (e - s) / stride + 1
    CArray.int64(n) {|i| s + i * stride }.time(unit: res)
  end

  # @overload time_series(start, count:, unit:, step: nil, format: nil)
  #   Returns a {CATime} of `count` instants starting at `start` on the
  #   `unit` grid, spaced `step` apart.  `unit` is the resolution the result
  #   is stored on and `step` is the spacing, so an hourly grid sampled once
  #   a day is `unit: :h, step: "1 day"`.  With no `step` the spacing is one
  #   `unit` tick (consecutive ticks, as before).
  #   @param start [Time, String, DateTime, CATime::Element] first
  #     instant.  An Integer raises `TypeError` (it is not an instant)
  #     unless `format:` is given, which reads its digits.
  #   @param count [Integer] number of elements.
  #   @param unit [Resolution, Symbol, String] grid resolution (tick).
  #   @param step [Resolution, Symbol, String, nil] spacing between elements
  #     (default: one `unit` tick).  Must be a whole multiple of `unit`.
  #   @param format [String, nil] optional strptime format for String inputs.
  #   @return [CATime]
  #   @raise [ArgumentError] when `step` is not a whole multiple of `unit`
  #     (including a calendar `step` on a fixed-length `unit`, e.g. a month
  #     step on an hour grid -- a month is not a fixed number of hours).
  def self.time_series(start, count:, unit:, step: nil, format: nil)
    res    = CATime::Resolution.parse(unit)
    stride = step.nil? ? 1 :
               CATime::UnitAlgebra.multiple_factor(CATime::Resolution.parse(step), res)
    s = CATime::Literal.tick_index(start, res, format)
    CArray.int64(count) {|i| s + i * stride }.time(unit: res)
  end

  # @overload time(x, unit: nil, format: nil, on_error: :raise)
  #   Builds a {CATime} on the `unit` grid from time value(s).  `x`
  #   is either a single literal (Time / ISO 8601 String / DateTime /
  #   element) — giving a 1-element result — or a CArray of such
  #   literals — giving a same-shape result parsed per cell.  Parsing is UTC
  #   and DateTime-independent.  An Integer is not a time and raises
  #   `TypeError`; ticks are read by {CArray#time}
  #   (`CA_INT64([0, 10]).time(unit: :m)` is 00:00 and 00:10), and with a
  #   `format:` an Integer is read as its digits.
  #
  #   A value that cannot be parsed raises by default (`on_error: :raise`);
  #   pass `on_error: :mask` to make it an UNDEF cell instead.  A masked /
  #   `nil` input cell is a *missing* value (not a parse failure) and always
  #   becomes UNDEF, regardless of `on_error`.
  #   @param x [Time, String, DateTime, CATime::Element, Array, CArray] a literal, a
  #     Ruby Array of literals, or a CArray of literals.
  #   @param unit [Resolution, Symbol, String, nil] target grid resolution;
  #     by default the finest the values show, so nothing they hold is cut
  #     off: text written to the day is `:D`, to the second `:s`, with a
  #     fraction `:ms` / `:us` / `:ns` by its digits (as
  #     `CAFrame#parse_time` reads text); with a format, the finest field
  #     the format writes; a Time the finest
  #     its value needs; a Date `:D`; an element its own unit.
  #   @param format [String, nil] optional strptime format for String input.
  #     With a format, an Integer is read as its decimal digits
  #     (`CArray.time(20240101, format: "%Y%m%d")`), not as a count of ticks.
  #   @param on_error [:raise, :mask] parse-failure policy (default `:raise`).
  #   @return [CATime] shape `[1]` for a literal, else `x`'s shape.
  #   @raise [ArgumentError] on an unparseable value when `on_error: :raise`.
  #   @raise [TypeError] on an Integer without a `format:`, whatever `on_error:`.
  #
  # @example
  #   CArray.time("2024-06-15", unit: :D)                    # 1-element
  #   CArray.time(%w[2024-01-01 2024-02-01], unit: :D)       # Ruby Array
  #   CArray.time(CA_OBJECT(["2024-01-01", "oops"]), unit: :D, on_error: :mask)
  def self.time(x, unit: nil, format: nil, on_error: :raise)
    unless %i[raise mask].include?(on_error)
      raise ArgumentError, "on_error: must be :raise or :mask (got #{on_error.inspect})"
    end
    x = CA_OBJECT(x) if x.is_a?(Array)   # Ruby Array of literals -> object CArray
    # With a format, an Integer is the digits it is written with (20240101
    # read as "%Y%m%d"), not a count of ticks: a format describes text.
    x = CATime::Literal.integers_as_text(x) if format
    res = unit ? CATime::Resolution.parse(unit) : CATime::Literal.unit_shown(x, format)
    # Without a format, an Integer is not a time: ticks are read by
    # CArray#time, which says that it reads them.
    if format.nil? and (x.is_a?(Integer) or (x.is_a?(CArray) && !x.face? && x.integer?))
      raise TypeError, "time: an Integer is not a time; build times from ticks with CArray#time (CA_INT64([...]).time(unit: :s)), or give a format: that reads its digits"
    end
    unless x.is_a?(CArray)
      return CATime::Literal.to_time_array(x, res, format, on_error)
    end
    raw = CATime::Literal.ticks_from_cells(x, res, format, on_error)
    return raw.time(unit: res) if raw
    raw = CArray.int64(*x.shape)
    x.each_index do |*idx|
      s = x[*idx]
      if s == UNDEF || s.nil?
        raw[*idx] = UNDEF        # missing input -> missing output (no phantom epoch)
        next
      end
      raise TypeError, "time: an Integer is not a time; build times from ticks with CArray#time (CA_INT64([...]).time(unit: :s)), or give a format: that reads its digits" if s.is_a?(Integer) && format.nil?
      begin
        raw[*idx] = CATime::Literal.tick_index(s, res, format)
      rescue ArgumentError, TypeError
        raise if on_error == :raise
        raw[*idx] = UNDEF        # opt-in parse-mask
      end
    end
    raw.time(unit: res)
  end

  # @overload time(unit: :s, origin: nil)
  #   Returns `self` as a {CATime} on the `unit` grid; by default the values
  #   count seconds.  With `origin`
  #   nil, `self`'s int64 values are taken as tick indices already anchored
  #   to the Unix epoch (zero-copy Face wrap).  With `origin` given, `self`'s
  #   indices are relative to `origin` and are rebased to the epoch (a new
  #   int64 array is built; the origin is not stored).
  #   @param unit [Resolution, Symbol, String] grid resolution.
  #   @param origin [Time, String, DateTime, CATime::Element, nil] base instant that
  #     `self`'s indices are counted from (default: the Unix epoch).  It has
  #     to be a point of the `unit` grid.
  #   @return [CATime]
  #   @raise [ArgumentError] when `origin` falls between two ticks of `unit`.
  #   @raise [TypeError] when `origin` is an Integer (it is not an instant).
  #   @note An `int64` receiver is wrapped zero-copy.  A narrower integer type
  #     is widened to `int64` first (a copy); a `Float` / non-integer type
  #     raises (cast it explicitly if the truncation is intended).
  def time(unit: :s, origin: nil)
    res = CATime::Resolution.parse(unit)
    src = as_int64_time_storage
    if origin.nil?
      CATime.wrap(src, unit: res)
    else
      # The origin is a point of the grid: one between two ticks has no
      # index, so it raises rather than moving to the tick before it.
      o = CATime::Timestep.resolve_origin_ticks(origin, res, res)
      CATime::UnitAlgebra.checked_add(src, o).time(unit: res)
    end
  end

  # @overload timedelta(unit: :s)
  #   Returns `self` re-wrapped as a zero-copy {CATimedelta} view
  #   with the given `unit` (by default seconds).
  #   @param unit [Resolution, Symbol, String] duration resolution.
  #   @return [CATimedelta]
  #   @note An `int64` receiver is wrapped zero-copy; a narrower integer type
  #     is widened to `int64` first (a copy); a `Float` / non-integer raises.
  def timedelta(unit: :s)
    CATimedelta.wrap(as_int64_time_storage, unit: unit)
  end

  # Coerce the receiver to the int64 storage a time / timedelta Face needs:
  # int64 passes through (zero-copy), a narrower integer type widens losslessly
  # to int64 (a copy), and any non-integer (Float, boolean, object, ...) raises.
  def as_int64_time_storage
    return self if data_type == CA_INT64
    unless integer?
      raise TypeError,
            "CATime / CATimedelta storage must be int64; a #{data_type} " \
            "array cannot be wrapped (cast it explicitly, e.g. " \
            "arr.int64.time(...), if a lossy conversion is intended)"
    end
    if data_type == CA_UINT64
      hi = max
      if hi != UNDEF && hi > 2**63 - 1
        raise RangeError,
              "CATime / CATimedelta storage is int64; #{hi} does not fit"
      end
    end
    int64
  end
  private :as_int64_time_storage
end

# ============================================================================
# timestep system
#
# Projects an absolute time onto an integer "step index" -- the k-th
# fixed-width bucket of `step` counted from `origin` -- and the inverse /
# rounding / on-grid operators built on it.  All storage-domain int64 and
# vectorized; the crown jewel is that bucketing, matching, and positional
# addressing across differently-scaled series all become integer arithmetic.
#
# Integer path covers: fixed-length step on fixed-length storage, and Y/M
# step on Y/M storage (:M storage already encodes a linear month ordinal, so
# it floor-divides identically).  A Y/M step on sub-day storage takes the
# calendar path, through civil-date algebra.
# ============================================================================

# Places a bucket grid on a storage resolution: resolves a timestep into whole
# storage ticks, resolves an origin into a tick count (or a month ordinal on
# the calendar path), and guards both against int64 overflow.  Internal to the
# time surface: nothing here is part of the public API.
# @api private
module CATime::Timestep
  module_function

  # Base units that are day-or-finer (a period head is representable exactly;
  # the civil path targets these for a calendar bucket).
  SU_LE_DAY = %i[D h m s ms us ns ps fs as].freeze

  # Smallest value an int64 storage tick can hold.
  INT64_MIN = -(2**63)
  # Largest value an int64 storage tick can hold.
  INT64_MAX =  2**63 - 1

  # Raise (rather than let an int64 CArray operand silently wrap) if a
  # Ruby-domain quantity is out of int64 range.  Returns the value on success
  # so it composes inline.
  def check_int64_range(v, what)
    if v < INT64_MIN || v > INT64_MAX
      raise RangeError,
            "time step: #{what} = #{v} overflows int64 " \
            "(the storage unit is too fine for this step / origin / span; " \
            "use a coarser unit)"
    end
    v
  end

  # Return [mul, step_ticks, origin_ticks] (all Integer) for the integer
  # path -- step_ticks and origin_ticks in numerator ticks, the finer of
  # the storage and step grids (see #resolve_timestep_grid).  The calendar path is
  # handled by the caller.
  def resolve_integer_grid(step_res, storage_res, origin)
    mul, step_ticks = resolve_step_scale(step_res, storage_res)
    [mul, step_ticks, resolve_origin_ticks(origin, step_res,
                                            mul == 1 ? storage_res : step_res)]
  end

  # Storage ticks per day of `storage_res` (must be a whole number, else the
  # storage grid does not tile a day -- a calendar bucket is unrepresentable).
  def ticks_per_day(storage_res)
    r = CATime::UnitAlgebra.ratio(CATime::Resolution.new(1, :D), storage_res)
    unless r.denominator == 1
      raise ArgumentError,
            "cannot place a calendar bucket on storage resolution " \
            "#{storage_res} (its tick does not tile a day)"
    end
    check_int64_range(r.numerator, "ticks per day for #{storage_res}")
  end

  # Storage ticks of the bucket head at timestep `k` (int64 CArray) for a
  # calendar bucket: ym0 + k*count months -> day 1 of that month -> ticks.
  def calendar_bucket_head_ticks(k, st, storage_res, origin)
    tpd   = ticks_per_day(storage_res)
    count = st.count * (st.base == :Y ? 12 : 1)
    ym0   = origin_month_ordinal(origin)
    ymk   = ym0 + k * count
    yy    = ymk / 12
    mm    = ymk - yy * 12 + 1
    CATime::Civil.days_from_civil(yy, mm, CArray.int64(*k.shape) { 1 }) * tpd
  end

  # Whether a calendar `origin` is a month head that the ticks of `res`
  # (a :Y / :M resolution) cannot hold: a bucket of N months whose origin
  # is not N months from the epoch, or a year bucket that starts in a month
  # other than January.  Such an origin is answered on month storage.
  def calendar_origin_off_grid?(res, origin)
    return false if origin.nil? or not %i[Y M].include?(res.base)
    y, m = check_calendar_origin(origin, nil)
    ord  = y * 12 + (m - 1) - 1970 * 12
    months = res.count * (res.base == :Y ? 12 : 1)
    ord % months != 0
  end

  # Month ordinal (year*12 + month-1) of origin; day / time ignored.
  # Default (nil) is the epoch month 1970-01.
  def origin_month_ordinal(origin)
    return 1970 * 12 if origin.nil?
    y, m = check_calendar_origin(origin, nil)
    y * 12 + (m - 1)
  end

  # [mul, step_ticks] for the integer path, or :civil (calendar bucket on
  # day-or-finer storage), or raise.  Bucket arithmetic runs in the finer of
  # the two grids, so exactly one of the pair is > 1:
  #   - bucket at or coarser than the storage tick (a :h bucket on :s
  #     storage) -> [1, N]: N storage ticks per bucket.
  #   - bucket finer than the storage tick (a :h bucket on :D storage) ->
  #     [N, 1]: one storage tick spans N buckets exactly, so a timestep is a
  #     plain widening.  This needs the storage tick to be a *whole* multiple
  #     of the bucket tick; a partial multiple ("90 minutes" storage against
  #     an :h bucket) has no integer timestep and raises.
  def resolve_step_scale(step_res, storage_res)
    r = CATime::UnitAlgebra.ratio(step_res, storage_res)  # storage ticks / step tick
    if r
      what = "bucket #{step_res} in ticks of #{storage_res}"
      return [1, check_int64_range(r.numerator, what)] if r.denominator == 1
      return [check_int64_range(r.denominator, what), 1] if r.numerator == 1
    end
    if CATime::UnitAlgebra::CALENDAR.key?(step_res.base) && SU_LE_DAY.include?(storage_res.base)
      return :civil
    end
    raise ArgumentError,
          "cannot express bucket #{step_res} on storage resolution #{storage_res} " \
          "(neither is a whole multiple of the other)"
  end

  # origin -> integer tick count in storage ticks.  Default (nil) is the
  # epoch, except a week bucket defaults to ISO Monday (1970-01-05).  A lossy
  # conversion (origin not landing exactly on the storage grid) raises; an
  # Integer is not an instant and raises TypeError.
  def resolve_origin_ticks(origin, step_res, storage_res)
    if origin.nil?
      if step_res.base == :W && SU_LE_DAY.include?(storage_res.base)
        return check_int64_range(ticks_per_day(storage_res) * 4,
                      "ISO-Monday week origin in ticks of #{storage_res}")
      end
      return 0
    end
    if CATime::UnitAlgebra::FIXED.key?(storage_res.base)
      secs = origin_seconds_exact(origin)
      tick = secs / storage_res.tick_ratio               # Rational
      unless tick.denominator == 1
        raise ArgumentError,
              "origin #{origin.inspect} is not representable losslessly " \
              "in storage resolution #{storage_res} (would truncate the grid phase)"
      end
      check_int64_range(tick.numerator, "origin #{origin.inspect} in ticks of #{storage_res}")
    else                                                 # :Y / :M storage
      y, m = check_calendar_origin(origin, storage_res)
      ord  = storage_res.base == :Y ? (y - 1970) : (y * 12 + (m - 1) - 1970 * 12)
      if storage_res.count > 1
        unless (ord % storage_res.count).zero?
          raise ArgumentError,
                "origin #{origin.inspect} is not on the #{storage_res} grid"
        end
        ord /= storage_res.count
      end
      ord
    end
  end

  # Exact Rational seconds since the Unix epoch for a fixed-storage origin,
  # read as a start literal is (an Integer raises there).
  def origin_seconds_exact(origin)
    CATime::Literal.epoch_seconds(origin)
  end

  # Whether `origin` sits exactly on the head of its month (the 1st at
  # 00:00 UTC).  A calendar grid is addressed by month ordinal, so its
  # bucket heads are month heads and nothing else; an origin anywhere in
  # between names a bucket that does not exist.
  def origin_on_month_head?(origin)
    # A calendar element is a month head by construction, and the shared
    # entry point says so by handing back that midnight -- no branch here
    # has to know it.
    secs = CATime::Literal.epoch_seconds(origin)
    y, m = origin_year_month(origin)
    head = CATime::Civil.days_from_civil(CA_INT64([y]), CA_INT64([m]), CA_INT64([1]))[0]
    secs == head * 86400
  end

  # Raise unless `origin` can be the head of bucket 0 on a calendar grid:
  # it has to be a month head, and a :Y tick starts in January.  The day
  # and time would otherwise be dropped silently -- the same loss a fixed
  # unit already refuses (see resolve_origin_ticks).
  def check_calendar_origin(origin, storage_res)
    return if origin.nil?
    y, m = origin_year_month(origin)
    unless origin_on_month_head?(origin)
      raise ArgumentError,
            "origin #{origin.inspect} is not a month head: a calendar grid " \
            "is addressed by month, so its origin must be the 1st at 00:00"
    end
    if storage_res && storage_res.base == :Y && m != 1
      raise ArgumentError,
            "origin #{origin.inspect} is not on the #{storage_res} grid " \
            "(a #{storage_res} tick starts in January)"
    end
    [y, m]
  end

  # [year, month] of a calendar-storage origin (finer fields ignored).
  def origin_year_month(origin)
    CATime::Literal.year_month(origin)
  end
end

class CATime
  # A tick resolution: `count` ticks of a `base` unit.  The human surface is
  # a String ("3 hours" / "1 month"); a bare Symbol (:h) is the count-1
  # shorthand over the base-unit vocabulary.  It names both a storage tick
  # (= the grid a CATime is stored on) and a coarser bucket for the
  # floor / timesteps family.  Value object: frozen, value-equal, hashable.
  class Resolution
    attr_reader :count, :base

    # Long / abbreviated unit words -> base unit symbol.  Calendar words
    # (ayear etc.) are intentionally dropped (standard calendar only).
    WORDS = {
      "year" => :Y, "years" => :Y, "yr" => :Y, "yrs" => :Y,
      "month" => :M, "months" => :M, "mon" => :M, "mons" => :M,
      "week" => :W, "weeks" => :W,
      "day" => :D, "days" => :D,
      "hour" => :h, "hours" => :h, "hr" => :h, "hrs" => :h,
      "minute" => :m, "minutes" => :m, "min" => :m, "mins" => :m,
      "second" => :s, "seconds" => :s, "sec" => :s, "secs" => :s,
      "millisecond" => :ms, "milliseconds" => :ms, "msec" => :ms, "msecs" => :ms,
      "microsecond" => :us, "microseconds" => :us, "usec" => :us, "usecs" => :us,
      "nanosecond" => :ns, "nanoseconds" => :ns,
      "picosecond" => :ps, "picoseconds" => :ps,
      "femtosecond" => :fs, "femtoseconds" => :fs,
      "attosecond" => :as, "attoseconds" => :as,
    }.freeze

    # Single-letter / short symbols accepted as the count-1 shorthand.  These
    # are the base-unit letters (case-sensitive: :m minute vs :M month).
    SYMBOLS = %i[Y M W D h m s ms us ns ps fs as].freeze

    # Coerces `spec` into a {Resolution}: a Resolution passes through, a base
    # unit Symbol becomes count 1, and a String such as `"10 minutes"` is parsed.
    # @param spec [Resolution, Symbol, String]
    # @return [Resolution]
    # @raise [ArgumentError] when `spec` names no known unit.
    def self.parse(spec)
      case spec
      when Resolution then spec
      when Symbol
        unless SYMBOLS.include?(spec)
          raise ArgumentError, "invalid unit #{spec.inspect} " \
                "(one of #{SYMBOLS.map(&:inspect).join(', ')})"
        end
        new(1, spec)
      when String
        # Strict grammar: "<unit>" (count 1) or "<n> <unit>" (whitespace
        # required -- compact "3h" is rejected).
        m = spec.strip.match(/\A(?:(\d+)\s+)?([A-Za-z]+)\z/)
        unless m && WORDS.key?(m[2].downcase)
          raise ArgumentError, "invalid unit spec #{spec.inspect} " \
                "(use e.g. \"3 hours\" / \"1 month\", or a unit Symbol)"
        end
        new(m[1] ? Integer(m[1]) : 1, WORDS[m[2].downcase])
      else
        raise ArgumentError, "unit spec must be a String / Symbol / Resolution " \
              "(got #{spec.class})"
      end
    end

    def initialize(count, base)
      raise ArgumentError, "unit count must be >= 1 (got #{count})" if count < 1
      # Only integer multiples are well-defined (calendar Y/M bases are
      # month-ordinal linear, so a fractional multiple has no meaning).
      # Resolution.parse always hands in an Integer; a fractional count via
      # a direct `new` is not guarded here.
      @count = count
      @base  = base
      freeze
    end

    # seconds- (fixed base) or months- (calendar base) per tick (Rational).
    def tick_ratio
      count * CATime::UnitAlgebra.base_ratio(base)
    end

    # @return [Boolean] whether `other` is the same count and base unit.
    def ==(other) = other.is_a?(Resolution) && other.count == count && other.base == base
    alias eql? ==
    # @return [Integer] a hash consistent with #==.
    def hash = [count, base].hash
    # @return [String] e.g. `"h"` for a count of 1, `"10 minutes"` otherwise.
    def to_s = count == 1 ? base.to_s : "#{count} #{base}"
    # @return [String]
    def inspect = "#<CATime::Resolution #{count} #{base}>"
  end

  # A tick resolution *and where its ticks are anchored*: the `(unit:,
  # origin:)` pair that {#timesteps}, {#snap} and {.from_timesteps} already
  # take, given a name and a value.
  #
  # {Resolution} says how wide a tick is; Grid says that and where tick 0
  # starts.  A CATime is stored as epoch-anchored int64 either way, so this
  # reifies a calling convention -- it does not add a second time
  # representation, and the reference-time epoch stays out of storage.
  #
  #   g = CATime::Grid.parse("12 hours since 2017-11-30 09:00")
  #   t.snap(unit: g, direction: :floor)     # the pair, passed once
  #   t.timesteps(unit: g)                   # which tick each element falls in
  #   g.at(CA_INT64([0, 1, 2]))        # and back
  #
  # Proleptic Gregorian, UTC.  There is no calendar seam here on purpose: a
  # swappable calendar taxes every operation that touches a time, and the
  # benefit does not follow.
  class Grid

    # udunits' origin-shift operators, all equivalent: the words `since`,
    # `after`, `from`, `ref` (whitespace-separated) and the `@` sign, which
    # needs none ("seconds@1970-01-01").  Generous on input because a
    # `units` attribute is written by whoever wrote the file; {#to_s} only
    # ever emits `since`, which is what CF-conforming files use.
    ORIGIN_SHIFT = /\A(.+?)(?:\s+(?:since|after|from|ref)\s+|\s*@\s*)(.+)\z/i

    # Plural unit words, the spelling {Resolution.parse} reads back.  (Bare
    # Resolution#to_s does not round-trip: it prints "h" / "12 h", and
    # Resolution.parse takes neither.)
    WORD = { Y: "years", M: "months", W: "weeks", D: "days", h: "hours",
             m: "minutes", s: "seconds", ms: "milliseconds",
             us: "microseconds", ns: "nanoseconds", ps: "picoseconds",
             fs: "femtoseconds", as: "attoseconds" }.freeze
    Ractor.make_shareable(WORD)

    # Storage resolutions to fall back on when the unit's own tick cannot
    # hold the origin exactly (a day grid anchored at 12:00 needs seconds).
    FALLBACK_BASES = %i[s ms us ns].freeze

    # @param spec ["<unit> since <instant>", unit spec, Grid]
    # @param origin [Time, String, DateTime, Element, nil] when `spec`
    #   carries no origin-shift clause.
    # @return [Grid]
    def self.parse(spec, origin: nil)
      return spec if spec.is_a?(Grid)
      if spec.is_a?(String) and (fields = ORIGIN_SHIFT.match(spec))
        new(fields[1], fields[2])
      else
        new(spec, origin)
      end
    end

    # Normalizes the two ways a grid reaches a method -- a Grid as
    # `unit:`, or the loose `(unit:, origin:)` pair -- into that pair.
    # A Grid carries its own origin, so `origin:` beside it is refused
    # rather than dropped.  One call at the head of a method is the whole
    # Grid arm.
    # @return [Array(Object, Object)] (unit, origin).
    def self.resolve(unit, origin, name)
      return [unit, origin] unless unit.is_a?(Grid)
      unless origin.nil?
        raise ArgumentError,
              "#{name}: origin: cannot be given with a CATime::Grid, which " \
              "carries its own origin; give it when making the grid " \
              "(CATime::Grid.new(unit, origin))"
      end
      [unit.unit, unit.origin]
    end

    def initialize(unit, origin = nil)
      @unit    = Resolution.parse(unit)
      @origin  = origin
      @storage = resolve_storage
      @origin  = CATime::Literal.to_time_array(origin, @storage, nil, :raise)[0] if origin
      freeze
    end

    # @return [Resolution] the tick this grid counts in.
    attr_reader :unit

    # @return [Element, nil] the instant tick 0 starts at.  nil is the epoch,
    #   which is what every `origin:` keyword already defaults to.
    attr_reader :origin

    # @return [Resolution] the resolution an array on this grid is stored on:
    #   the unit itself, or finer when the origin's phase needs it.  Derived
    #   from (unit, origin) and memoized here, so a grid's identity stays the
    #   (count, unit, origin) triple.
    attr_reader :storage

    # @return [Boolean] whether the unit is a calendar one (:Y / :M), whose
    #   ticks are month ordinals rather than a fixed number of seconds.
    def calendar? = %i[Y M].include?(@unit.base)

    # @return [Integer] storage ticks per unit tick.
    def step_ticks = Integer(@unit.tick_ratio / @storage.tick_ratio)

    # @return [Integer] storage ticks from the epoch to the origin.
    def origin_ticks
      @origin ? Integer(CATime::Literal.epoch_seconds(@origin) / @storage.tick_ratio) : 0
    end

    # Tick indices -> instants: the {CATime.from_timesteps} direction, but
    # answering on {#storage} so a phased origin survives.
    # @param k [CArray, Integer]
    # @return [CATime, Element]
    def at(k)
      return at(CArray.int64(1) { Integer(k) })[0] unless k.is_a?(CArray)
      # A calendar grid counts months, and a week grid with no origin counts
      # from the ISO Monday, as the keyword pair does; neither is a fixed
      # number of storage ticks from the epoch.
      if calendar? or (@unit.base == :W and @origin.nil?)
        return CATime.from_timesteps(k.int64, unit: @unit, origin: @origin)
      end
      (origin_ticks + k.int64 * step_ticks).time(unit: @storage)
    end

    # Instants -> tick indices: the {CATime#timesteps} direction.  Off-grid
    # elements floor toward the past; ask {#on} when that would be a lie.
    # @return [CArray] int64.
    def index(time) = time.timesteps(unit: self)

    # @return [CArray] boolean, flagging elements that land on a tick.
    def on(time) = time.is_righttime(unit: self)

    # @return [Boolean] whether every element lands on a tick.
    def on?(time) = on(time).all

    # A regular series on this grid.
    def range(start, last) = CArray.time_range(start, last, unit: @storage, step: @unit)
    # A regular series on this grid: +count+ elements from +start+, one per
    # tick.
    def series(start, count:) = CArray.time_series(start, count: count, unit: @storage, step: @unit)

    # @return [String] "12 hours since 2017-11-30 09:00:00", which {.parse}
    #   reads back into an equal grid.
    def to_s
      word = WORD.fetch(@unit.base)
      spec = @unit.count == 1 ? word : "#{@unit.count} #{word}"
      @origin ? "#{spec} since #{@origin.to_time.strftime('%Y-%m-%d %H:%M:%S')}" : spec
    end

    # @return [String] the {#to_s} spec, wrapped for the console.
    def inspect = "#<CATime::Grid #{self}>"

    # Two grids are equal when they place ticks in the same places: same
    # timestep, same origin.
    # @return [Boolean]
    def ==(other) = other.is_a?(Grid) && other.unit == @unit && other.to_s == to_s
    alias eql? ==

    # Hashes with {#==}, so a grid works as a Hash key.
    # @return [Integer]
    def hash = [@unit, to_s].hash

    private

    # The coarsest storage holding both the unit's tick and the origin's
    # phase without truncation.  A calendar grid is addressed by month and
    # its origin is a month head: the unit serves when its ticks hold the
    # origin, and months serve when they do not (3 months from February).
    def resolve_storage
      if calendar?
        return CATime::Timestep.calendar_origin_off_grid?(@unit, @origin) ? Resolution.new(1, :M) : @unit
      end
      # With no origin a week counts from the ISO Monday, which the epoch
      # week ticks (Thursdays) cannot hold; days can.
      return Resolution.new(1, :D) if @unit.base == :W and @origin.nil?
      candidates = [@unit, *FALLBACK_BASES.map {|base| Resolution.new(1, base) }]
      candidates.each do |res|
        next unless (@unit.tick_ratio / res.tick_ratio).denominator == 1
        next unless @origin.nil? ||
                    (CATime::Literal.epoch_seconds(@origin) / res.tick_ratio).denominator == 1
        return res
      end
      raise ArgumentError,
            "origin #{@origin.inspect} cannot be held exactly on any storage " \
            "resolution for unit #{@unit}"
    end
  end

  # Rounding rules {#snap} accepts, the same three CArray#snap takes.
  SNAP_DIRECTIONS = %i[round floor ceil].freeze
  private_constant :SNAP_DIRECTIONS

  # The grid this array is stored on: its own tick, anchored at the epoch.
  # `t.timesteps` is `t.timesteps(unit: t.grid)`, which is what the `unit:` default
  # has always meant.
  # @return [Grid]
  def grid
    # A grid with no origin means the default one, which for a week is the
    # ISO Monday; week ticks count from the epoch, so say so.
    unit.base == :W ? Grid.new(unit, "1970-01-01") : Grid.new(unit)
  end

  # @overload timesteps(unit: self.unit, origin: nil)
  #   Returns the integer timestep of every element: the k-th `unit`-wide
  #   bucket counted from `origin` (floor toward the past, so pre-`origin`
  #   elements get a negative index -- a normal value, not masked).  The
  #   result is an int64 CArray; the input mask propagates.  With no `unit`
  #   the bucket is the storage resolution itself, so the result is a copy of
  #   the raw tick indices since the epoch (the same values as
  #   {#ticks}, but a fresh array rather than the live storage).
  #   @param unit [String, Symbol, Resolution] bucket resolution
  #     (default: this array's own storage resolution).
  #   @param origin [Time, String, CATime::Element, DateTime, nil] head of
  #     bucket 0 (default: the Unix epoch, or ISO Monday for a week bucket
  #     -- a week array counts its ticks from the epoch Thursday, so a
  #     week bucket on it is answered on days).
  #     It has to be a bucket head itself: on a calendar grid, the 1st at
  #     00:00.
  #   @return [CArray] int64 timesteps.
  #   @raise [ArgumentError] on a sub-resolution / unrepresentable (unit,
  #     storage-resolution) pair or a lossy origin.
  def timesteps(unit: nil, origin: nil)
    unit, origin = Grid.resolve(unit, origin, "timesteps")
    # No unit means this array's own grid, whose week ticks count from
    # the epoch.
    if unit.nil?
      unit = self.unit
      origin = grid.origin if origin.nil?
    end
    if (days = week_bucket_on_days(unit, origin))
      return days.timesteps(unit: unit, origin: origin)
    end
    g = resolve_timestep_grid(unit, origin)
    return calendar_bucket(:index, g[1], origin) if g[0] == :civil
    su, mul, step_ticks, o = g
    raise_if_int64_overflow(su, mul, o)
    d = storage_ticks_in_numerator_grid(mul) - o
    q = d / step_ticks
    q - (d - q * step_ticks).lt(0)      # floor-div correction (%-independent)
  end

  # @overload floor(unit:, origin: nil)
  #   Returns each element floored to its bucket head (toward the past), as a
  #   {CATime} in the same storage resolution.
  #   @param unit [String, Symbol, Resolution] bucket resolution.
  #   @param origin [Time, String, CATime::Element, DateTime, nil] head of
  #     bucket 0 (default: the Unix epoch, or ISO Monday for a week bucket
  #     -- a week array counts its ticks from the epoch Thursday, so a
  #     week bucket on it is answered on days).
  #     It has to be a bucket head itself: on a calendar grid, the 1st at
  #     00:00.
  #   @return [CATime]
  # @overload snap(unit:, origin: nil, direction: :round)
  #   Returns each element snapped to a point on the bucket grid, as a
  #   {CATime} in the same storage resolution.  This is the time-domain twin
  #   of {CArray#snap}: there, `(step, offset:, direction:)`; here `unit:`
  #   and `origin:`, or a {Grid} (= tick + origin) as `unit:`, and the same
  #   three directions.
  #
  #   `:round` picks the nearest bucket head, ties toward the future;
  #   `:floor` the head at or before; `:ceil` the head at or after.
  #   {#floor}, {#ceil} and {#round} are this method with `direction:` fixed.
  #   @param unit [String, Symbol, Resolution, Grid] bucket resolution.
  #   @param origin [Time, String, CATime::Element, DateTime, nil] head of
  #     bucket 0 (default: the Unix epoch, or ISO Monday for a week bucket
  #     -- a week array counts its ticks from the epoch Thursday, so a
  #     week bucket on it is answered on days).
  #     It has to be a bucket head itself: on a calendar grid, the 1st at
  #     00:00.
  #   @param direction [:round, :floor, :ceil] rounding rule.
  #   @return [CATime]
  def snap(unit: nil, origin: nil, direction: :round)
    unless SNAP_DIRECTIONS.include?(direction)
      raise ArgumentError,
            "snap: direction must be :round / :floor / :ceil " \
            "(got #{direction.inspect})"
    end
    snap_to(unit, origin, direction, "snap")
  end

  # The body of {#snap}, with the name of the method the user called, so
  # floor / ceil / round report themselves.
  private def snap_to(unit, origin, direction, name)
    unit, origin = Grid.resolve(unit, origin, name)
    if (days = week_bucket_on_days(unit, origin))
      return days.send(:snap_to, unit, origin, direction, name)
    end
    g = resolve_timestep_grid(unit, origin)
    return calendar_bucket(direction, g[1], origin) if g[0] == :civil
    su, mul, step_ticks, o = g
    raise_if_int64_overflow(su, mul, o, step_ticks, direction)
    n = storage_ticks_in_numerator_grid(mul)
    d = n - o
    q = d / step_ticks
    q = q - (d - q * step_ticks).lt(0)            # floor bucket
    case direction
    when :ceil
      fl = o + q * step_ticks
      return bucket_head_as_time(fl + step_ticks * n.ne(fl), mul, su)
    when :round
      if mul == 1 and [:M, :Y].include?(su.base)
        # A month or year tick is the start of its month or year, so the
        # nearest head is by the instant, measured in days.
        fl   = o + q * step_ticks
        here = days_since_epoch
        lo   = fl.time(unit: su).send(:days_since_epoch)
        hi   = (fl + step_ticks).time(unit: su).send(:days_since_epoch)
        q    = q + (hi - here).le(here - lo)      # ties -> future
      else
        r = d - q * step_ticks                    # 0 <= r < step_ticks
        q = q + r.ge((step_ticks + 1) / 2)        # ties -> future; no 2*d / 2*r
      end
    end
    bucket_head_as_time(o + q * step_ticks, mul, su)
  end

  # @overload floor(unit:, origin: nil)
  #   {#snap} with `direction: :floor` -- each element at its bucket head
  #   (toward the past), as a {CATime} in the same storage resolution.
  #   @return [CATime]
  def floor(unit: nil, origin: nil)
    snap_to(unit, origin, :floor, "floor")
  end

  # @overload end_of(unit:, origin: nil)
  #   Each element at the last tick of its bucket, on the array's own grid:
  #   the bucket {#floor} gives the head of, one tick before the next head.
  #   A day array's month ends on the month's last day, a second array's at
  #   23:59:59 of it:
  #
  #     CArray.time(%w[2024-02-10 2024-03-31], unit: :D).end_of(unit: :M)
  #     # => 2024-02-29, 2024-03-31
  #
  #   The bucket has to be a whole number of the array's ticks, since its
  #   end is counted on that grid.
  #   @return [CATime]
  #   @raise [ArgumentError] when the bucket is finer than the grid or not a
  #     whole number of its ticks.
  def end_of(unit: nil, origin: nil)
    step, origin = Grid.resolve(unit, origin, "end_of")
    step = CATime::Resolution.parse(step)
    per  = CATime::UnitAlgebra.ratio(step, self.unit)    # ticks of the grid per bucket
    if per && !(per.denominator == 1 && per >= 1)
      raise ArgumentError,
            "end_of: a bucket of #{step} is not a whole number of the #{self.unit} " \
            "grid's ticks, so its last tick is not on the grid"
    end
    head = floor(unit: step, origin: origin)
    # A week bucket on a week array is answered on days (see
    # #week_bucket_on_days); its last tick on this grid is the one its last
    # day falls in.
    if head.unit != self.unit
      last = head + CATimedelta::Element.new(step.count, step.base) -
             CATimedelta::Element.new(1, :D)
      return last.to_unit(self.unit)
    end
    head + CATimedelta::Element.new(step.count, step.base) -
      CATimedelta::Element.new(self.unit.count, self.unit.base)
  end

  # @overload ceil(unit:, origin: nil)
  #   {#snap} with `direction: :ceil` -- each element at the bucket head at
  #   or after it (an element already on a boundary maps to itself).
  #   @return [CATime]
  def ceil(unit: nil, origin: nil)
    snap_to(unit, origin, :ceil, "ceil")
  end

  # @overload round(unit:, origin: nil)
  #   {#snap} with `direction: :round` -- each element at its nearest bucket
  #   head, ties toward the future.  Exact for odd `step_ticks` (no half-tick
  #   loss).  For a calendar bucket the nearest head is by the instant (month
  #   lengths vary), ties toward the future.  A month or year storage tick
  #   stands for the start of its month or year, so a `:M` array rounds as
  #   the same dates on `:D` do: 1889-07 to the year is 1889.
  #   @return [CATime]
  def round(unit: nil, origin: nil)
    snap_to(unit, origin, :round, "round")
  end

  # @overload is_righttime(unit:, origin: nil)
  #   Returns a boolean CArray flagging elements that land exactly on a bucket
  #   head.  Use as an assertion before matching to catch off-grid series (a
  #   timesteps match is "same bucket", not "same instant").
  #   @param unit [String, Symbol, Resolution] bucket resolution.
  #   @param origin [Time, String, CATime::Element, DateTime, nil] head of
  #     bucket 0 (default: the Unix epoch, or ISO Monday for a week bucket
  #     -- a week array counts its ticks from the epoch Thursday, so a
  #     week bucket on it is answered on days).
  #     It has to be a bucket head itself: on a calendar grid, the 1st at
  #     00:00.
  #   @return [CArray] boolean.
  def is_righttime(unit: nil, origin: nil)
    unit, origin = Grid.resolve(unit, origin, "is_righttime")
    if (days = week_bucket_on_days(unit, origin))
      return days.is_righttime(unit: unit, origin: origin)
    end
    g = resolve_timestep_grid(unit, origin)
    return calendar_bucket(:on, g[1], origin) if g[0] == :civil
    su, mul, step_ticks, o = g
    raise_if_int64_overflow(su, mul, o)
    d = storage_ticks_in_numerator_grid(mul) - o
    q = d / step_ticks
    (d - q * step_ticks).eq(0)
  end

  # @overload from_timesteps(k, unit:, origin: nil)
  #   Inverse of {#timesteps}: returns the bucket-head time for timestep
  #   `k`.  Use to relabel a `group_by(timesteps)` result, generate a
  #   regular grid, or as a timesteps round-trip oracle.
  #   A scalar `k` returns a {Element}; a CArray `k` returns a {CATime}.
  #
  #   The result is stored on the `unit` grid, except a week bucket, which
  #   is stored on `:D`.  A week grid counts from the epoch (a Thursday) and
  #   so cannot hold its own bucket head: the head is the ISO Monday, four
  #   days off every week tick.  Days hold it exactly, so a `:W` bucket
  #   answers on the day grid and the round trip against a day-or-finer
  #   series is exact.  `unit:` names the bucket here, the way it does for
  #   {#floor} / {#ceil} -- not the storage the answer lands on.
  #   @param k [Integer, CArray] timestep / timesteps.
  #   @param unit [String, Symbol, Resolution] bucket resolution.
  #   @param origin [Time, String, CATime::Element, DateTime, nil] head of
  #     bucket 0 (default: the Unix epoch, or ISO Monday for a week bucket).
  #     It has to be a bucket head itself: on a calendar grid, the 1st at
  #     00:00.
  #   @return [Element, CATime] on the `unit` grid (`:D` for a week bucket).
  def self.from_timesteps(k, unit: nil, origin: nil)
    # A Grid answers on its own storage, so an origin off the unit grid
    # ("12 hours since ... 09:00") survives; the keyword form keeps the
    # narrower rule it always had, where the origin sits on the unit itself.
    if unit.is_a?(Grid)
      Grid.resolve(unit, origin, "from_timesteps")
      return unit.at(k)
    end
    res = Resolution.parse(unit)
    out = res.base == :W ? Resolution.new(1, :D) : res
    # A calendar origin off the unit's own grid ("3 months since
    # 2024-02-01", a year from March) is one {#timesteps} and {#floor}
    # take; the unit's ticks cannot hold it, so answer on months.
    if CATime::Timestep.calendar_origin_off_grid?(res, origin)
      out = Resolution.new(1, :M)
    end
    kk  = k.is_a?(CArray) ? k.int64 : CArray.int64(1) { Integer(k) }
    _mul, step_ticks, o = CATime::Timestep.resolve_integer_grid(res, out, origin)
    raw = o + kk * step_ticks
    k.is_a?(CArray) ? raw.time(unit: out) : Element.new(raw[0], out)
  end

  private

  # This array on days, when it is stored in weeks and asked for a week
  # bucket whose head its ticks cannot hold; nil otherwise.  Week ticks
  # count from the epoch, a Thursday, while a week bucket with no origin
  # starts on the ISO Monday, as it does on a day array.  Days hold every
  # week head, so the bucket is answered there.
  def week_bucket_on_days(step, origin)
    return nil unless unit.base == :W and step
    return nil unless Resolution.parse(step).base == :W
    unless origin.nil?
      tick = CATime::Timestep.origin_seconds_exact(origin) / unit.tick_ratio
      return nil if tick.denominator == 1
    end
    to_unit(Resolution.new(1, :D))
  end

  # Resolve the grid for an instance: [storage_res, mul, step_ticks,
  # origin_ticks] for the integer path, or [:civil, bucket_res] for the
  # calendar path.  Bucket arithmetic runs in the *numerator* grid -- the
  # finer of the storage tick and the bucket tick -- so `mul` (storage ticks
  # per numerator tick) is 1 for a bucket at or coarser than the storage
  # tick, and the widening factor for a finer bucket.  `origin_ticks` is
  # likewise in numerator ticks.
  def resolve_timestep_grid(step, origin)
    storage_res = unit
    step_res    = Resolution.parse(step)
    scale = CATime::Timestep.resolve_step_scale(step_res, storage_res)
    return [:civil, step_res] if scale == :civil
    mul, step_ticks = scale
    num_res = mul == 1 ? storage_res : step_res
    o = CATime::Timestep.resolve_origin_ticks(origin, step_res, num_res)
    [storage_res, mul, step_ticks, o]
  end

  # Storage ticks lifted into the numerator grid (see {#resolve_timestep_grid}).
  def storage_ticks_in_numerator_grid(mul)
    mul == 1 ? face_storage : CATime::UnitAlgebra.widen(face_storage, mul)
  end

  # A bucket head computed in numerator ticks, back as a {CATime} in the
  # storage resolution.  The division is exact: a numerator grid finer than
  # the storage tick only arises when every element already sits on it, so
  # each head is a whole number of storage ticks.
  def bucket_head_as_time(head, mul, su)
    (mul == 1 ? head : head / mul).time(unit: su)
  end

  # Base units where int64 range is small enough that array-domain arithmetic
  # (parent - o, 2*d) can overflow for a realistic time span; coarser
  # bases cannot, so the range guard is skipped for them (zero cost on the
  # common :s / :h / :D / :M path).
  FINE_UNITS = %i[us ns ps fs as].freeze
  private_constant :FINE_UNITS

  # Raise (rather than silently wrap) if the integer-path arithmetic would
  # overflow int64.  Checks `parent - o`, and -- when `kind` is a bucket op
  # (:floor / :ceil / :round) -- the reconstructed bucket head `o + q*step`,
  # which ceil / round can push up to one step beyond the input range.  Both
  # extremes are computed in the Ruby (bignum) domain from the storage
  # min / max, so the check is O(1) beyond the two reduces.
  #
  # Gated to fine units, where the int64 span is genuinely tight, plus every
  # widened (`mul` > 1) grid, where a coarse storage unit is lifted into a
  # much finer one; a pathological raw value wrapped in a coarse-unit Face is
  # not guarded (the gate is a value-range heuristic, not a proof).
  #
  # min / max skip masked cells, so a masked cell does not decide the range
  # (it carries no time), and answer UNDEF when there is nothing to bound --
  # an empty array, or one whose every cell is masked.
  def raise_if_int64_overflow(su, mul, o, step_ticks = nil, kind = nil)
    return unless mul > 1 or FINE_UNITS.include?(su.base)
    min = face_storage.min
    return if min == UNDEF
    lo  = Integer(min) * mul
    hi  = Integer(face_storage.max) * mul
    chk = ->(v, w) { CATime::Timestep.check_int64_range(v, w) }
    chk.(lo, "ticks in bucket resolution")
    chk.(hi, "ticks in bucket resolution")
    chk.(lo - o, "face_storage - origin")
    chk.(hi - o, "face_storage - origin")
    if kind
      chk.(bucket_head_ticks(lo, o, step_ticks, kind), "bucket head")
      chk.(bucket_head_ticks(hi, o, step_ticks, kind), "bucket head")
    end
  end

  # Ruby-domain (exact bignum) bucket head for a single storage value -- the
  # scalar mirror of the array floor / ceil / round, used only by the overflow
  # guard.  Ruby Integer `/` and `%` floor, so `(v - o) / s` is the floor
  # bucket directly.
  def bucket_head_ticks(v, o, s, kind)
    fq = (v - o) / s
    case kind
    when :floor then o + fq * s
    when :ceil  then h = o + fq * s; v == h ? h : h + s
    when :round then r = (v - o) - fq * s; o + (fq + (r >= (s + 1) / 2 ? 1 : 0)) * s
    end
  end

  # Days since the Unix epoch of the date each element represents (mask
  # propagates).  Calendar units (:Y / :M) resolve to day 1 of their year /
  # month; a week is 7 days; day-or-finer units floor to the day.
  def days_since_epoch
    res = unit
    case res.base
    when :Y
      ones = CArray.int64(*shape) { 1 }
      CATime::Civil.days_from_civil(face_storage * res.count + 1970, ones, ones)
    when :M
      mo = face_storage * res.count + 1970 * 12
      y  = mo / 12
      m  = mo - y * 12 + 1
      CATime::Civil.days_from_civil(y, m, CArray.int64(*shape) { 1 })
    when :W then face_storage * res.count * 7
    when :D then face_storage * res.count
    else                                                   # fixed sub-day storage
      day = CATime::Resolution.new(1, :D)
      r   = CATime::UnitAlgebra.ratio(day, res)          # storage ticks per day
      if r.denominator == 1
        face_storage / r.numerator
      else                                                 # non-day-aligned tick
        tr = res.tick_ratio                                # seconds / tick
        face_storage * tr.numerator / (86400 * tr.denominator)
      end
    end
  end

  # Clock field `fu` (:h / :m / :s): the field-of-its-parent value (hour of
  # day, minute of hour, second of minute).  Computed as the epoch-relative
  # `fu` index of each element modulo its cycle, so a storage tick finer OR
  # coarser than `fu` both resolve exactly (a 10-minute grid gives minute 0 /
  # 10 / 20 / ...; a day grid collapses hour / minute / second to 0).  A
  # calendar-storage element has no intra-day field, so it collapses to 0.
  def clock_field(fu)
    r = CATime::UnitAlgebra.ratio(unit, CATime::Resolution.new(1, fu))  # fu ticks / storage tick
    return face_storage * 0 if r.nil?                            # calendar storage: no clock field
    fi = r.denominator == 1 ? face_storage * r.numerator         # epoch-relative fu index
                            : face_storage * r.numerator / r.denominator
    cycle = fu == :h ? 24 : 60                             # hour 0..23; min/sec 0..59
    fi % cycle
  end

  # Calendar path (Y/M step on day-or-finer storage) via civil-date integer
  # algebra: floor toward the past by month ordinal, no boundary array / no
  # min-max, O(N) branch-free, origin-absolute k (negative pre-origin).  The
  # origin's day / time is ignored (month ordinal only, per the design).
  # `kind`: :index / :floor / :ceil / :round / :on.
  def calendar_bucket(kind, st, origin)
    su    = unit                                           # storage Resolution
    count = st.count * (st.base == :Y ? 12 : 1)            # bucket in months
    ym0   = CATime::Timestep.origin_month_ordinal(origin)
    days  = days_since_epoch                               # count-folded day index
    y, m  = CATime::Civil.civil_from_days(days)
    ym    = y * 12 + (m - 1)
    k     = (ym - ym0) / count
    return k if kind == :index
    head = CATime::Timestep.calendar_bucket_head_ticks(k, st, su, origin)
    return head.time(unit: su) if kind == :floor
    return face_storage.eq(head)          if kind == :on
    head_next = CATime::Timestep.calendar_bucket_head_ticks(k + 1, st, su, origin)
    sel =                                # boolean 0/1: pick head_next?
      case kind
      when :ceil  then face_storage.ne(head)                 # on-boundary keeps head
      when :round then (head_next - face_storage).le(face_storage - head)  # nearest, ties -> future
      end
    (head + (head_next - head) * sel).time(unit: su)
  end

end

# The view-creating method lift hook lives in the C layer (= subclass-
# agnostic): each view-creating C method (rb_ca_transpose / rb_ca_reshape
# / etc.) ends with `if (ca_is_face(ca)) obj = ca_face_lift(obj, self);`,
# so a view of a Face re-lifts to the same Face class. See the relevant C
# source (ext/ca_obj_transpose.c etc.) for details.
