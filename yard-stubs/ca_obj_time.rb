# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for the C-defined readers of CATime, CATimedelta and their
# element classes (ext/ca_obj_time.c, ext/ca_obj_timedelta.c).  The rest
# of these classes is documented at the source in lib/carray/time.rb.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CATime
  # @overload unit
  #   Returns the resolution the instants of this array are counted in.
  #   @return [CATime::Resolution]
  def unit; end

  class Element
    # @overload unit
    #   Returns the resolution this instant is counted in.
    #   @return [CATime::Resolution]
    def unit; end

    # @overload value
    #   Returns the count of {#unit}s from the epoch to this instant.
    #   @return [Integer]
    def value; end
  end
end

class CATimedelta
  # @overload unit
  #   Returns the resolution the durations of this array are counted in.
  #   @return [CATime::Resolution]
  def unit; end

  class Element
    # @overload unit
    #   Returns the resolution this duration is counted in.
    #   @return [CATime::Resolution]
    def unit; end

    # @overload value
    #   Returns the count of {#unit}s in this duration.
    #   @return [Integer]
    def value; end
  end
end
