# frozen_string_literal: true

require_relative "test_helper"

class TestEchoActor < SupervisedAgents::Actor
  def init_actor(args)
    @value = args.fetch(:initial, 0)
  end

  def handle_call(message)
    case message
    when :value then @value
    when :boom then raise "boom no call"
    when :sleep then sleep 5
    when Array
      op, operand = message
      raise "op desconhecida" unless op == :add

      @value += operand
    else
      raise "mensagem desconhecida: #{message.inspect}"
    end
  end

  def handle_cast(message)
    case message
    when Array
      op, operand = message
      @value = operand if op == :set
    when :boom then raise "boom no cast"
    when :stop then stop(:normal)
    when :sleep then sleep 5
    end
  end
end

class ActorTest < Minitest::Test
  def teardown
    @actors&.each do |actor|
      actor.interrupt!(SupervisedAgents::Actor::Stopped.new(:shutdown)) if actor.alive?
      actor.join(1)
    end
  end

  def start_actor(**kwargs)
    @actors ||= []
    actor = TestEchoActor.new(**{ name: "echo", args: { initial: 1 } }.merge(kwargs)).start
    @actors << actor
    actor
  end

  def test_call_e_cast_sao_serializados_na_mailbox
    actor = start_actor

    assert_equal 1, actor.call(:value)
    actor.cast([:set, 10])
    assert_equal 10, actor.call(:value)
    assert_equal 7, actor.call([:add, -3])
    assert actor.alive?

    50.times { |i| actor.cast([:set, i]) }
    assert_equal 49, actor.call(:value)

    actor.cast(:stop)
    assert actor.join(1)
    assert_equal :normal, actor.exit_reason
    refute actor.alive?
  end

  def test_crash_em_call_propaga_remote_error_e_dispara_on_exit
    exited = Thread::Queue.new
    actor = start_actor(name: "crash-call", on_exit: ->(a, reason) { exited << [a, reason] })

    error = assert_raises(SupervisedAgents::Actor::RemoteError) { actor.call(:boom) }
    assert_includes error.message, "boom no call"

    assert actor.join(1)
    refute actor.alive?
    actor_ref, reason = Timeout.timeout(1) { exited.pop }
    assert_equal actor, actor_ref
    assert_instance_of RuntimeError, reason
    assert_equal "boom no call", reason.message
  end

  def test_crash_em_cast_encerra_ator_e_on_exit_recebe_excecao
    exited = Thread::Queue.new
    actor = start_actor(name: "crash-cast", on_exit: ->(a, reason) { exited << [a, reason] })

    actor.cast(:boom)
    assert actor.join(1)

    _actor_ref, reason = Timeout.timeout(1) { exited.pop }
    assert_instance_of RuntimeError, reason
    assert_equal "boom no cast", reason.message
    assert_equal reason, actor.exit_reason
  end

  def test_interrupt_encerra_ator_bloqueado
    exited = Thread::Queue.new
    actor = start_actor(name: "sleeper", on_exit: ->(a, reason) { exited << [a, reason] })

    actor.cast(:sleep)
    sleep 0.03
    assert actor.interrupt!(SupervisedAgents::Actor::Stopped.new(:shutdown))
    assert actor.join(1)

    refute actor.alive?
    assert_equal :shutdown, actor.exit_reason
    _actor_ref, reason = Timeout.timeout(1) { exited.pop }
    assert_equal :shutdown, reason
  end

  def test_call_timeout_nao_derruba_ator
    actor = start_actor(name: "timeout")

    assert_raises(SupervisedAgents::Actor::CallTimeout) { actor.call(:sleep, timeout: 0.05) }
    assert actor.alive?
    actor.interrupt!(SupervisedAgents::Actor::Stopped.new(:shutdown))
    assert actor.join(1)
  end

  def test_interrupcao_imediatamente_apos_start_nao_vaza_excecao_e_chama_on_exit
    exited = Thread::Queue.new

    30.times do
      actor = TestEchoActor.new(name: "race", on_exit: ->(a, reason) { exited << [a, reason] }).start
      actor.interrupt!(SupervisedAgents::Actor::Stopped.new(:shutdown))

      assert actor.join(1), "ator deveria terminar após interrupção"
      refute actor.alive?
      actor_ref, reason = Timeout.timeout(1) { exited.pop }
      assert_equal actor, actor_ref
      assert_equal :shutdown, reason
    end
  end

  def test_ator_morto_recusa_call_e_cast
    actor = start_actor(name: "dead")
    actor.cast(:stop)
    assert actor.join(1)

    assert_raises(SupervisedAgents::Actor::DeadActor) { actor.cast(:value) }
    assert_raises(SupervisedAgents::Actor::DeadActor) { actor.call(:value) }
  end
end
