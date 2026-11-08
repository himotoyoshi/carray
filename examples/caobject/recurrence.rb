#  Standalone example: CAObject-backed lazy recurrence evaluator.
#
#  Run with:
#    ruby -Iext -Ilib examples/caobject/recurrence.rb
#
#  Copy this file into your own project to use the pattern.  Not shipped
#  as part of the CArray gem since 3.0.

require 'carray'

class CARecurrence < CAObject

  #
  # init should be a hash like,
  #  * [0] => 1, [1] => 1 ...
  #  * [0,0] => 1, [0,1] => 2 ...
  #

  def initialize (data, init = {}, &block)
    @value = data
    @flag = CArray.boolean(*data.shape)
    @block = block
    init.each do |idx, val|
      @value[*idx] = val
      @flag[*idx] = 1
    end
    super(data.data_type, data.shape, :bytes => data.bytes, :read_only => true)
  end

  def reset (init = {})
    @flag[] = 0
    init.each do |idx, val|
      @value[*idx] = val
      @flag[*idx] = 1
    end
  end

  private

  def fetch_addr (addr)
    if @flag[addr] == 1
      return @value[addr]
    else
      idx = addr2index(addr)
      val = @block[@value, *idx]
      @value[addr] = val
      @flag[addr] = 1
      return val
    end
  end

  def copy_data (data)
    each_addr do |addr|
      fetch_addr(addr)
    end
    data[] = @value
  end

end

class CArray

  def recurrence! (init = {}, &block)
    lazy = CARecurrence.new(self, init, &block)
    CArray.attach(lazy) {}
    return self
  end

  def recurrence (*argv, &block)
    return self.template.recurrence!(*argv, &block)
  end

end

if __FILE__ == $0

  x = 0.5
  leg = CArray.float32(24).recurrence!([0]=>1, [1]=>x) { |a, i|
    w  = x * a[i-1]
    wy = w - a[i-2]
    wy+w-wy/i
  }

  p leg

end

