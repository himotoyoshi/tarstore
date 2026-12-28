require_relative "lib/tarstore/version"

Gem::Specification.new do |spec|
  spec.name    = "tarstore"
  spec.version = TarStore::VERSION
  spec.authors = ["himotoyoshi"]
  spec.email   = ["himotoyoshi@users.noreply.github.com"]

  spec.summary     = "A set of tools to pack many small files into plain tar archives, and to read each file by its path without extracting."
  spec.description = <<~DESC
    tarstore is a set of tools to pack many small files into plain tar
    archives, inside an ordinary directory tree, and to read each file by its
    path without extracting: a command to pack, check and remove the files, a
    Ruby library to read them, a Rack application to serve them over HTTP,
    and a read-only mount for Linux. The tars stay plain: tar xf extracts
    them without tarstore. Pure Ruby, no other gems. For Linux, BSD and macOS.
  DESC
  spec.homepage = "https://github.com/himotoyoshi/tarstore"
  spec.licenses = ["MIT"]
  spec.required_ruby_version = ">= 2.6.0"

  spec.files = Dir[
    "lib/**/*.rb",
    "bin/*",
    "README.md",
    "CHANGELOG.md",
    "docs/*.md",
    "LICENSE",
    "tarstore.gemspec",
  ]
  spec.bindir        = "bin"
  spec.executables   = ["tarstore"]
  spec.require_paths = ["lib"]
end
