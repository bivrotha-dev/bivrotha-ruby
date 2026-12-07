require_relative "lib/bivrotha"

Gem::Specification.new do |s|
  s.name = "bivrotha"
  s.version = Bivrotha::VERSION
  s.summary = "Server-side Ruby client for sending events to Bivrotha."
  s.authors = ["Bivrotha"]
  s.homepage = "https://bivrotha.com/docs"
  s.license = "Apache-2.0"
  s.required_ruby_version = ">= 3.1"
  s.files = Dir["lib/**/*.rb", "README.md", "LICENSE"]
end
