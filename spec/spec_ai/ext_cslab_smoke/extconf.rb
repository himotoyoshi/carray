require "mkmf"

# TEST FIXTURE for the cslab author surface (ca_call_cslab_*, declared in
# carray.h).  Symbols resolve at
# load time from the already-loaded carray_ext.bundle.
$CFLAGS << " -I../../../ext"

if RUBY_PLATFORM =~ /darwin/
  $LDFLAGS << " -undefined dynamic_lookup"
end

create_makefile("cslab")
