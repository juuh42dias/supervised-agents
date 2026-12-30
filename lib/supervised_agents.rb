# frozen_string_literal: true

require_relative "supervised_agents/version"
require_relative "supervised_agents/database"
require_relative "supervised_agents/configuration"
require_relative "supervised_agents/actor"
require_relative "supervised_agents/signals"
require_relative "supervised_agents/store"
require_relative "supervised_agents/tools"
require_relative "supervised_agents/tools/web_search"
require_relative "supervised_agents/prompts"
require_relative "supervised_agents/llm"
require_relative "supervised_agents/subagent"
require_relative "supervised_agents/supervisor_agent"
require_relative "supervised_agents/run_supervisor"
require_relative "supervised_agents/runtime"
require_relative "supervised_agents/cli"
require_relative "supervised_agents/railtie" if defined?(Rails::Railtie)

module SupervisedAgents
  # Modelos ActiveRecord e jobs só são carregados quando referenciados (e se
  # ActiveRecord/ActiveJob estiverem disponíveis no processo).
  autoload :Record, "supervised_agents/rails/record"
  autoload :Run, "supervised_agents/rails/run"
  autoload :Agent, "supervised_agents/rails/agent"
  autoload :Context, "supervised_agents/rails/context"
  autoload :Event, "supervised_agents/rails/event"
  autoload :RunJob, "supervised_agents/rails/run_job"
  autoload :ResumeJob, "supervised_agents/rails/resume_job"
  autoload :HousekeepingJob, "supervised_agents/rails/housekeeping_job"
end
