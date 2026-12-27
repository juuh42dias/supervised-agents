# frozen_string_literal: true

require_relative "lib/supervised_agents/version"

Gem::Specification.new do |spec|
  spec.name = "supervised_agents"
  spec.version = SupervisedAgents::VERSION
  spec.authors = ["Juliana Dias"]
  spec.email = ["hello@juliana.dev"]

  spec.summary = "Orquestrador agentico supervisionado com Actor Model, GenServer e SQLite."
  spec.description = <<~DESC
    Mini orquestrador em Ruby para execuções duráveis de agentes: um agente supervisor
    monitora subagentes, reinicia atores que falham (inclusive por sinais Unix) e retoma
    o trabalho a partir do último checkpoint persistido em SQLite.
  DESC
  spec.homepage = "https://github.com/juuh42dias/supervised-agents"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"

  spec.files = Dir["lib/**/*.rb", "bin/*", "README.md", "LICENSE", "docs/**/*.md"]
  spec.bindir = "bin"
  spec.executables = ["supervised-agents"]
  spec.require_paths = ["lib"]

  spec.add_dependency "sqlite3", "~> 2.0"

  spec.add_development_dependency "minitest", "~> 6.0"
  spec.add_development_dependency "rake", "~> 13.0"
end
