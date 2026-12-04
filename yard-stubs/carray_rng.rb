# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for CArray::Rng, defined in ext/carray_random.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray

  # A random number generator with its own state, for `rng:` on
  # {CArray#random!}, {CArray#randomn!} and {CArray#shuffle!}.
  #
  #   r = CArray::Rng.new(seed: 42)
  #   a = CArray.float64(1000).random!(rng: r)
  #   b = CArray.int32(10).random!(1..6, rng: r)   # continues the sequence
  #
  # The generator is xoshiro256++ 1.0 (Blackman and Vigna), with the state
  # made from the seed by splitmix64, as its authors prescribe.  The state
  # is four int64 cells ({#state}).
  #
  # == What a seed repeats
  #
  # For a given seed, {#bits} and {#random} give the same sequence in every
  # version of CArray and on every machine.
  #
  # A fill with `rng:` takes its draws cell by cell in the row-major order
  # of the receiver (for a view, the view's own order), the real part of a
  # complex cell before the imaginary part.  {CArray#random!} and
  # {CArray#shuffle!} use only exact arithmetic on the draws, so the same
  # seed fills the same values on every machine.  From CArray 3.1, a change
  # to these values is named in the CHANGELOG.
  #
  # {#randomn} and {CArray#randomn!} take exactly two draws for each normal
  # value, so the generator is in the same place afterwards everywhere.  The
  # value itself goes through `log`, `sqrt` and `cos`, and may differ
  # between machines in the last place.
  #
  # With a Ruby `Random` as `rng:`, the draws are the ones that Ruby gives.
  # Without `rng:`, a fill draws from Ruby's default generator and cannot
  # be repeated.
  class Rng

    # @overload initialize(generator = :xoshiro256pp, seed: nil)
    #   Makes a generator.  Without `seed:`, one is taken from
    #   `Random.new_seed`, so two generators made this way differ.
    #   @param generator [Symbol] `:xoshiro256pp`, the only one.
    #   @param seed [Integer, nil] any Integer; a negative one or one wider
    #     than 64 bits is reduced to its low 64 bits.
    #   @raise [ArgumentError] for an unknown generator.
    def initialize(generator = :xoshiro256pp, seed: nil); end

    # @overload reset(seed = nil)
    #   Starts the sequence over, from `seed` if given and otherwise from
    #   the seed this generator already has, so `reset` with no argument
    #   repeats a run.  A new seed is kept for later resets.
    #   @param seed [Integer, nil]
    #   @return [self]
    def reset(seed = nil); end

    # @overload random
    #   One draw in `[0.0, 1.0)`: the top 53 bits of the next word,
    #   times 2**-53.  The same draw that {CArray#random!} takes for one
    #   float cell.
    #   @return [Float]
    def random; end

    # @overload randomn
    #   One standard normal value, by Box-Muller from two draws.  The same
    #   value that {CArray#randomn!} writes into one float cell.
    #   @return [Float]
    def randomn; end

    # @overload bits
    #   The next word of the generator, as an unsigned 64-bit Integer.
    #   This is the sequence published by the generator's authors, for
    #   checking this generator against it.
    #   @return [Integer]
    def bits; end

    # @return [Symbol] the generator, `:xoshiro256pp`.
    attr_reader :generator

    # @return [CArray] the state, a CA_INT64 array of four cells.  Draws
    #   advance it in place.
    attr_reader :state

    # @return [Integer] the seed the sequence was started from.
    attr_reader :seed

    # @overload inspect
    #   Returns the generator and the seed as text, without the state.
    #   @return [String]
    def inspect; end
  end
end
