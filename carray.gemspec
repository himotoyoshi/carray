Gem::Specification.new do |s|
  s.name        = "carray"
  s.version     = "3.1.0"
  s.authors      = ["himotoyoshi"]
  s.email       = ["himotoyoshi@users.noreply.github.com"]
  s.summary     = "Multi-dimensional numerical array class for Ruby"
  s.description = <<-HERE
    Ruby/CArray adds multi-dimensional numerical arrays to Ruby. Elements are held
    in a single flat memory block, so whole-array work -- element-wise arithmetic,
    reductions along any axis, sorting, searching -- runs in C. Slicing, transposing,
    reshaping, and selecting by a boolean condition all return views that share
    storage with the original array and can be chained freely; nothing is copied
    until you ask for a copy. Any array, view included, can carry a mask marking
    individual elements as undefined, and arrays are exchanged with other numerical
    libraries without copying through Ruby's MemoryView protocol.
  HERE
  s.homepage    = "https://github.com/himotoyoshi/carray"
  s.license     = "MIT"
  s.platform    = Gem::Platform::RUBY
  s.required_ruby_version = ">= 3.2"
  s.add_dependency "prism", ">= 1.0"
  # Files that ext/extconf.rb writes when the extension is built.  They are
  # left out so that a gem built in a tree that has been compiled holds the
  # same files as one built in a fresh checkout.
  generated = [
    *Dir.glob("ext/carray_kernels*.c"),
    "ext/carray_cast_func.c",
    "ext/carray_config.h",
    "ext/carray_build_flags.h",
  ]
  s.files       = [
    *Dir.glob("lib/**/*.rb"),
    *Dir.glob("yard-stubs/**/*.rb"),
    *(Dir.glob("ext/*.c") - generated),
    *(Dir.glob("ext/*.h") - generated),
    *Dir.glob("ext/*.rb"),
    "LICENSE",
    "README.md",
    "CHANGELOG.md",
    "docs/changelogs/CHANGELOG-3.0.md",
    ".yardopts",
    "carray.gemspec",
  ].select { |f| File.file?(f) }
  # The methods defined in C are documented in yard-stubs/; naming the stubs
  # here lets `ri` find them after a plain `gem install`.
  s.extra_rdoc_files = Dir.glob("yard-stubs/**/*.rb")
  s.extensions  = ["ext/extconf.rb"]
  s.require_paths = ["lib", "ext"]
end
