# spec_ai/test_marshal_stream_class_names.rb
#
# The class names a Marshal stream can carry, which later versions must
# still load.
#
# Marshal writes the class of the object it dumps, and there is no way for
# a class to have another name written in its place.  A view, a mask, a
# wrap and a lazy expression are dumped through _dump and load as a plain
# CArray (a CScalar as a CScalar), so the name is used only to find _load.
# A record array is dumped through marshal_dump and loads with its class.
# Arrays of every other Face refuse Marshal.
#
# NAMES is that promise, from 3.1 on.  A class in it may be renamed or
# merged only if its old name is kept as a constant that answers _load (a
# plain CArray is what _load returns, so the constant needs nothing else).
# A class added to CArray fails test_every_class_is_listed until it is put
# in NAMES or in REFUSED.

require "test/unit"
require "carray"

class TestMarshalStreamClassNames < Test::Unit::TestCase

  NAMES = %w[
    CArray CScalar CAWrap CARecord
    CArray::Mask CArray::MaskOfOperands
    CAView CASource CAStride CAStride::Mask
    CARefer CARefer::Mask CABlock CABlock::Mask
    CARepeat CARepeat::Mask CATranspose CATranspose::Mask
    CAFarray CAFarray::Mask CAField CAField::Mask
    CASelect CASelect::Mask CASelectAxis CASelectAxis::Mask
    CAGrid CAGrid::Mask CARemap CARemap::Mask
    CAWindow CAWindow::Mask CAShift CAShift::Mask
    CATile CATile::Mask CARoll CARoll::Mask
    CAStack CAStack::Mask CAMeld CAMeld::Mask
    CAReduce CAReduce::Mask CAObject CAObject::Mask
    CAFake CAByteSwap CABitarray CABitfield
    CAMonOp CABinOp CATriOp CAMonCmp CABinCmp CALazyMarker
  ].freeze

  # Faces other than a record: Marshal.dump raises, so no stream names them.
  REFUSED = %w[
    CAFace CATime CATimedelta CAString CAFixlenString CAConstString
    CACategorical
  ].freeze

  # The classes carray itself defines, counted in a process that has loaded
  # nothing else: the other test files of this process define subclasses of
  # their own (and load fixtures that do), which are not carray's.
  # CACategorical and CARecord load only when used.
  def carray_class_names
    script = <<~'RUBY'
      require "carray"
      CACategorical
      CARecord
      puts ObjectSpace.each_object(Class)
                      .select { |k| k <= CArray && k.name }
                      .map(&:name)
    RUBY
    inc = $LOAD_PATH.flat_map { |d| ["-I", d] }
    out = IO.popen([RbConfig.ruby, *inc, "-e", script], err: File::NULL, &:read)
    assert_true $?.success?, "the child process failed"
    out.split("\n")
  end

  def test_every_class_is_listed
    live = carray_class_names
    assert_include live, "CArray"
    assert_equal [], (live - NAMES - REFUSED).sort
  end

  def test_every_listed_name_is_a_class
    missing = NAMES.reject { |name|
      Object.const_get(name).is_a?(Class) rescue false
    }
    assert_equal [], missing
  end

  # A stream naming each class in place of CABlock loads as the array the
  # view described: the name is used only to find _load.
  def test_a_stream_naming_any_view_class_loads_as_a_plain_array
    a = CArray.int32(3, 2).seq!
    a[0, 0] = UNDEF
    view = a[0..1, nil]
    stream = Marshal.dump(view)
    written = Marshal.dump(:CABlock).byteslice(2..)
    assert_include stream, written
    bad = []
    (NAMES - %w[CArray CScalar CARecord]).each do |name|
      other = stream.sub(written, Marshal.dump(name.to_sym).byteslice(2..))
      back = Marshal.load(other)
      bad << name unless back.class == CArray && back == view.copy
    rescue => e
      bad << "#{name}: #{e.class}"
    end
    assert_equal [], bad
  end
end
