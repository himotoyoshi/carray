require "mkmf"

# TEST FIXTURE for rb_ca_call_with_buffer (ca_for_buffer.h, alongside
# carray.h).  Symbols resolve at
# load time from the already-loaded carray_ext.bundle.
$CFLAGS << " -I../../../ext"

if RUBY_PLATFORM =~ /darwin/
  $LDFLAGS << " -undefined dynamic_lookup"
end

create_makefile("with_buffer")
