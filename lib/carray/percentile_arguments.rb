# frozen_string_literal: true

# How `percentile` reads its p arguments and how it returns the answers.
# The form the caller writes p in decides the form of the answer:
#
#   percentile(50)            one answer (a value, or a reduced CArray);
#                             a CScalar p is one p too
#   percentile([50, 90])      a Ruby Array with one answer per p
#   percentile(ca)            one CArray of shape ca.shape + answer shape
#   percentile(50, 90)        one CArray of shape [2] + answer shape
#
# CArray#percentile and the iterators that gather their own answers
# (CABlockIterator, CASlabIterator) read and answer through these two
# private class methods, so the rule is written once.
class CArray

  class << self

    private

    # Returns `[pers, form]`: the p values as a flat Ruby Array, and the
    # form the caller used (`:one`, `:array`, or the leading shape of the
    # answer).
    def percentile_arguments (args, name = "percentile")
      if args.empty?
        raise ArgumentError, "#{name}: at least one p value required"
      end
      # A CScalar is one p, as an operator takes it as a scalar.
      args = args.map do |p|
        next p unless p.is_a?(CScalar)
        if p.any_masked?
          raise ArgumentError, "#{name}: p must not have masked elements"
        end
        p[0]
      end
      first = args[0]
      if args.size == 1 && first.is_a?(Array)
        pers, form = first.dup, :array
      elsif args.size == 1 && first.is_a?(CArray)
        if first.any_masked?
          raise ArgumentError, "#{name}: p must not have masked elements"
        end
        pers, form = first.to_a.flatten, first.shape
      else
        if args.any? { |p| p.is_a?(Array) || p.is_a?(CArray) }
          raise ArgumentError,
                "#{name}: give several p values either as separate Numerics " \
                "or as one Array or CArray, not both"
        end
        pers = args.dup
        form = args.size == 1 ? :one : [args.size]
      end
      if pers.empty?
        raise ArgumentError, "#{name}: at least one p value required"
      end
      [pers, form]
    end

    # Returns the answers (one per p, in order) in the given form.  Answers
    # that are single values are put into a CArray of `data_type`; when it
    # is nil, float64 if every answer is a Float or UNDEF, object otherwise.
    def percentile_answer (answers, form, data_type = nil)
      case form
      when :one   then answers[0]
      when :array then answers
      else
        if answers[0].is_a?(CArray)
          shape = form + answers[0].shape
          CArray.stack(answers).reshape(*shape).copy
        else
          data_type ||= answers.all? { |v| v.is_a?(Float) || v.equal?(UNDEF) } ?
                          :float64 : :object
          out = CArray.new(data_type, form)
          answers.each_with_index { |v, i| out[i] = v }
          out
        end
      end
    end

  end

end
